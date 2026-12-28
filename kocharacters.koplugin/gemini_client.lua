-- gemini_client.lua
-- Handles all communication with the AI provider of the chosen model (Google Gemini or
-- Anthropic Claude). One model serves characters and codex alike.

local json  = require("dkjson")
local https = require("ssl.https")
local ltn12 = require("ltn12")

local UtilsCharacter = require("utils_character")
local UtilsShared    = require("utils_shared")

local GeminiClient = {}
GeminiClient.__index = GeminiClient

local API_MODELS_BASE = "https://generativelanguage.googleapis.com/v1beta/models/"
local ANTHROPIC_URL   = "https://api.anthropic.com/v1/messages"

-- thinking: "budget" = Gemini 2.5 models use thinkingBudget (integer tokens)
--           "level"  = Gemini 3.x models use thinkingLevel ("low" etc.)
--           "effort" = Claude models; always the "low" effort level
--           false    = no thinking support; thinkingConfig omitted
-- provider: "anthropic" for Claude models; Gemini when absent
GeminiClient.MODELS = {
    {
        id           = "gemini-3.5-flash-lite",
        name         = "3.5 Flash-Lite",
        description  = "Latest Flash-Lite, better quality than 3.1 at similar speed. Free tier available (input/output free) — check aistudio.google.com/rate-limit for your account's exact RPM/TPM/RPD. Paid tier: $0.30/$2.50 per 1M tokens.",
        input_price  = 0.30,
        output_price = 2.50,
        free_tier    = true,
        preview      = false,
        thinking     = "level",
    },
    {
        id           = "gemini-3.1-flash-lite",
        name         = "3.1 Flash-Lite",
        description  = "Best free-tier option: 11 RPM / 52K TPM / 105 RPD, input and output free. Paid tier: $0.25/$1.50 per 1M tokens, 4K RPM / 4M TPM / 150K RPD.",
        input_price  = 0.25,
        output_price = 1.50,
        free_tier    = true,
        preview      = false,
        thinking     = false,
    },
    {
        id           = "gemini-2.5-flash-lite-preview-09-2025",
        name         = "2.5 Flash-Lite (preview)",
        description  = "Free tier available (input/output free). Preview capacity limits may cause 503 errors. Paid: $0.10/$0.40 per 1M tokens, unlimited RPD.",
        input_price  = 0.100,
        output_price = 0.400,
        free_tier    = true,
        preview      = true,
        thinking     = false,
    },
    {
        id           = "gemini-2.5-flash-lite",
        name         = "2.5 Flash-Lite",
        description  = "Stable GA model. Free tier available (input/output free). Paid: $0.10/$0.40 per 1M tokens, unlimited RPD. Cheapest per-token paid option.",
        input_price  = 0.100,
        output_price = 0.400,
        free_tier    = true,
        preview      = false,
        thinking     = false,
    },
    {
        id           = "gemini-2.5-flash",
        name         = "2.5 Flash",
        description  = "Stable model with hybrid reasoning — much lower risk of 503 errors than any preview. Noticeably better personality synthesis and relationship nuance than Flash-Lite. Requires a billing-enabled API key.",
        input_price  = 0.150,
        output_price = 1.250,
        free_tier    = false,
        preview      = false,
        thinking     = "budget",
    },
    {
        id           = "gemini-3-flash-preview",
        name         = "3 Flash",
        description  = "Frontier intelligence at Flash speed. Better personality and background synthesis and relationship nuance than Flash-Lite. Preview capacity limits may cause 503 errors. Paid tier only.",
        input_price  = 0.250,
        output_price = 1.500,
        free_tier    = false,
        preview      = true,
        thinking     = "level",
    },
    {
        id           = "gemini-3.1-pro-preview",
        name         = "3.1 Pro",
        description  = "Maximum quality across all character fields. Best for complex fiction with large casts. Preview capacity limits may cause 503 errors. Paid tier only.",
        input_price  = 1.000,
        output_price = 6.000,
        free_tier    = false,
        preview      = true,
        thinking     = "level",
    },
    {
        id           = "claude-haiku-5-5",
        name         = "Claude Haiku 5.5",
        description  = "Anthropic's small, fast model. Needs an Anthropic API key (platform.claude.com) with credit; there is no free tier. The thinking budget setting does not apply to it.",
        input_price  = 0.10,
        output_price = 0.50,
        free_tier    = false,
        preview      = false,
        thinking     = "effort",
        provider     = "anthropic",
    },
}
GeminiClient.DEFAULT_MODEL = GeminiClient.MODELS[1].id

-- Safe placeholder substitution (handles % in values correctly)
local function sub(s, placeholder, value)
    return (s:gsub(placeholder, function() return value end))
end

-- Only fields a prompt needs are sent: page lists would swell every request, and
-- the reader's own notes are private.
local function encodeProfiles(characters, with_notes)
    local out = {}
    for _, c in ipairs(characters) do
        table.insert(out, UtilsCharacter.promptProfile(c, with_notes))
    end
    return json.encode(out)
end

-- Past this many bytes a codex description is flagged so the next update condenses it
GeminiClient.CODEX_MAX_DESCRIPTION = 1200

local function encodeCodexEntries(entries)
    local out = {}
    for _, e in ipairs(entries) do
        table.insert(out, {
            name = e.name, type = e.type, description = e.description,
            significance = e.significance, known_connections = e.known_connections,
            aliases = e.aliases, first_appearance_quote = e.first_appearance_quote,
            over_length = #(e.description or "") > GeminiClient.CODEX_MAX_DESCRIPTION or nil,
        })
    end
    return json.encode(out)
end

-- Extract token usage from a parsed Gemini response
local function extractUsage(parsed)
    local m, u = parsed.usageMetadata, parsed.usage
    if m then
        return {
            prompt_tokens = m.promptTokenCount     or 0,
            output_tokens = m.candidatesTokenCount or 0,
            total_tokens  = m.totalTokenCount      or 0,
        }
    elseif u then
        local input, output = u.input_tokens or 0, u.output_tokens or 0
        return { prompt_tokens = input, output_tokens = output, total_tokens = input + output }
    end
end

-- ---------------------------------------------------------------------------
-- Rules shared by the extraction, re-analyze and cleanup prompts. Examples must stay
-- generic: nothing here may be specific to one book.
-- ---------------------------------------------------------------------------

local RULE_EVIDENCE = [[
- Every detail you write must be stated or directly shown in the passage, or already be in the existing profile. Never fill a gap with something plausible. A short or empty field is correct when the book has given little; do not pad it.
- Check whose detail it is before writing it. When two people talk or look at each other, "her arms" or "his eyes" may belong to either one; if you cannot tell whose it is, leave it out.
- Keep the book's own distinctive details and plain wording. Prefer "has a missing front tooth and a whistle in his speech" to "has a distinctive appearance". Avoid stock phrases that would fit anyone ("maintains a composed demeanor", "exhibits a commanding presence", "possesses an air of").]]

local RULE_PERSONALITY = [[
- For personality: record only what the book gives evidence for. What this person says, how they treat others, and how they act under pressure are evidence. Their looks, job, rank, or mere presence are NOT: a mild smile does not make someone mild, a soldier is not automatically disciplined. If the passage shows only those and there is no confirmed behaviour note to add, leave personality as it is, or empty.
    One moment is not a trait. Behaviour seen once goes in new_notes (see below), not here. Something may be written here as a trait only if (a) it is already in the existing personality and says something specific (drop existing stock phrases), (b) it is a stored note marked "confirmed": true, or (c) the passage itself says it is habitual, or the narrator or another character describes the person that way ("he had always been a coward"). Wording such as "prone to", "tends to", or "is known for" claims a habit and needs the same evidence.
    Test each sentence: would it still be true of them in a chapter where none of this passage happens? What they feel, want, or do in this scene fails that test, even for the character whose viewpoint it is; leave it out.
    Length follows evidence: one supported trait is one short sentence, and three sentences is the most a well-established character gets. Say it concretely ("teases her students but never lets them quit") rather than with stacked adjectives. Do not list scenes. Situation, status, and history belong in background.]]

local RULE_PHYSICAL = [[
- For physical_description: what the book says this person looks and sounds like: age, build, height, face, hair, eyes, skin, voice, lasting marks. Physical features may be recorded the first time they are mentioned. If the existing description is missing a feature this passage states, add it; never drop a distinctive detail to make the text shorter. At most 5 sentences.
    If the book gives a strong overall impression of someone's looks (strikingly beautiful, frightening, easily overlooked), record it, and say whose view it is when it is one character's opinion. Do not add an impression the book does not give.
    Leave clothing and accessories out unless they are part of how the person looks throughout: only when (a) already in the existing description, (b) a stored clothing note is marked "confirmed": true, or (c) the passage itself says it is habitual, a uniform, or something they are known for. What someone is wearing in the scene where they are described is NOT habitual, however striking it is or however much space the book gives it: it goes in new_notes, or is ignored. Never write "always", "usually", or "rarely without" unless the book says so. At most two items of clothing or accessories in total.
    Do not infer looks from personality or actions, and do not put behaviour, mood, or a momentary pose or expression here (a lasting stoop, limp, or bearing belongs). Leave out states that will pass (fresh wounds, bruises, dirt, tiredness, blood).]]

local RULE_BACKGROUND = [[
- For background: a compact biography: origin and backstory first, then the key turns of their story so far. At most 5 sentences (~110 words). Preserve the meaning of the existing origin and backstory (compress if needed, never drop it).
    "recent_events" in an existing profile lists what this person did or went through on earlier pages. Use it to see what has mattered over several pages, not only in this passage. When background is empty and there are three or more recent events, counting this passage, write one, even if this passage adds nothing: who this person is first, then the one or two events that mattered most. Do not copy the list out; the reader sees the latest event separately, and small daily actions never belong here.
    When the passage reveals new history, or clearly establishes a lasting change in where they live or are held, position, allegiance, or condition (not a room they are passing through), you MUST work it in. When this passage or recent_events show that something background describes as going on is over, say how it ended. Do not guess: if someone escapes and the text does not say where they went, write that they escaped.
    Write every sentence so it stays true if the character is not seen again for a hundred pages: "She came to the capital to stand trial", not "She is walking to the courthouse". Never write "currently"; what they are doing in this scene goes in event. Leave out a sentence that would fit the rest of the cast equally well ("She is staying at the castle with the others"). Most passages add nothing to anybody's background.
    A death always goes in, however it is shown: if the passage mentions someone's corpse, body, or funeral, they are dead, and the last sentence must say so ("She died in the fire").
    Never invent backstory, and never record goals, fears, or personality here. Use an empty string if nothing is known.]]

local RULE_EVENT = [[
- For event: the most important thing this person did or went through in this passage, as one past-tense sentence of under 20 words that names the other people involved ("Refused the captain's offer and walked out"). It must happen in the passage itself, to this person: use an empty string when they are only mentioned, remembered, or talked about.]]

local RULE_RELATIONSHIPS = [[
- For relationships: format each entry as "Name (relationship type)", one entry per person, using the exact name from the existing profiles ("Amanda Clarke (ally)", never "Amanda (ally)"). The label says what the OTHER person is to this character: in Tom's profile, "Mary (aunt)" means Mary is Tom's aunt. Check the direction before writing it. Be specific ("employer", "younger brother", "rival"). Replace a vague label such as "acquaintance" once the book gives a specific one, and do not list someone merely for being in the same room.]]

local RULE_OCCUPATION = [[
- For occupation: the role, title, or profession as the book gives it. Add who or what they serve only when the title is unclear without it ("Steward" of whom?). Do not leave it blank just because identity_tags covers it, but never guess one.]]

local RULE_DEFINING_MOMENTS = [[
- For defining_moments: only a "One-Way Door" event, one after which the character's status, body, or knowledge is permanently altered.
    Include: death, permanent injury, exile or promotion, taking on or losing a major role or office, joining or leaving a faction, discovering a plot-critical secret.
    Exclude: failed attempts that change nothing, combat without consequence, travel, dialogue, temporary moods, unconsciousness, and any event whose permanent outcome an existing entry already captures. The test is the outcome: a second exile is not a new entry if the outcast status is already recorded, but an injury to a different body part or a new secret is.
    One sentence each, past tense, saying what happened and to whom. Never remove, rewrite, or consolidate existing entries; copy them verbatim. A death is always an entry, including when the passage only shows the body.]]

local RULE_ROLE = [[
- For role: "protagonist", "antagonist", "supporting", or "minor". Judge it from the whole profile, not only this passage. A character the book as a whole follows is "protagonist"; one passage from someone's viewpoint is not enough. Use "minor" only for someone who has played an incidental part so far. Promote a character whose part has grown (pages_seen shows how many pages they have appeared on); never demote one.]]

local RULE_NOTES = [[
- Notes are how habits are told apart from one-offs, because you only see one passage at a time. An existing profile may contain "notes": observations from earlier pages, each with an id.
    seen_notes: stored notes that THIS passage shows again (same behaviour, or same clothing or accessory), each with the exact words from the passage that show it: {"id": 3, "quote": "humming over the stolen letter"}. Check every note separately; most passages show none of them. Empty array if none.
    new_notes: things this passage shows that might turn out to be typical but are not yet established: {"kind": "behaviour", "note": "hums while reading other people's letters"} or {"kind": "clothing", "note": "wears a red wool scarf"}. Word each one so it could be recognised in a different scene, under 15 words. At most 2 per character, and only when it would tell the reader something about them. Do not repeat a stored note, or anything already in the profile. Empty array if none.
    A note marked "confirmed": true has been seen in separate scenes: work it into personality or physical_description if it is not there already. Never write an unconfirmed note into any other field.]]

local RULE_MATURE = [[
- Do not sanitize, euphemize, or omit mature facts the text establishes. A character's sexuality, prejudices, abuse committed or suffered, disownments, and killings they order or carry out are profile-relevant facts; record them plainly in the appropriate fields ("his father had his lover executed", not "a compromising incident occurred").]]

local RULE_ALIASES = [[
- For aliases: names and nicknames this character is actually called. Before adding one, check who is being addressed: when A calls B by a nickname, it belongs to B, not A. Never add an insult used once, a group's name, or a name belonging to another character.
    When the primary name has several parts and the text uses the given name alone ("Eleanor Vance" is called "Eleanor"), include that given name; never do this for descriptors ("Unnamed", "Shepherd") or particles.
    When the book uses fuller formal versions of a name built from patronymic, toponymic, or particle elements ("Aldric d'Maren bar Corvin", "Aldric of York"), add that exact form. Do not build aliases from one-off descriptive phrases ("the man from the harbour").]]

local RULE_IDENTITY_TAGS = [[
- For identity_tags: core "what they are" markers: faction membership, social class, formal status, and demonstrated abilities. Named ability classifications belong here ("Healer", "Shapeshifter"). Only include what the text explicitly establishes; never infer from personality. Update if a new identity is revealed or a faction is joined or left. Do not duplicate occupation.]]

local FIELD_RULES = table.concat({
    RULE_EVIDENCE, RULE_ALIASES, RULE_PERSONALITY, RULE_PHYSICAL, RULE_BACKGROUND, RULE_EVENT,
    RULE_OCCUPATION, RULE_IDENTITY_TAGS, RULE_DEFINING_MOMENTS, RULE_RELATIONSHIPS,
    RULE_ROLE, RULE_NOTES, RULE_MATURE,
}, "\n")

local FIELD_HANDLING = [[
   - Preserve: name, first_appearance_quote, and every existing value in aliases, identity_tags, and defining_moments. You may add to them, but a character behaving differently in this passage is no reason to remove anything. Remove an identity tag only when the passage says it is no longer true.
   - Update when the passage gives reason to: occupation, role, relationships.
   - Rewrite as one unified text, never by appending a sentence: personality, physical_description, background. Start from the existing text, keep everything in it that is specific, and work in what is new. If it contains fragments joined by "; ", merge them. Never put the same statement in two fields. If neither the passage nor a confirmed note adds anything to a field, copy that field unchanged; the one exception is an empty background, which recent_events alone can fill.]]

-- One profile as it appears in the extraction and re-analyze output formats
local PROFILE_FORMAT = [[
{
      "name": "Full name or best available name",
      "aliases": ["names and nicknames they are called"],
      "identity_tags": ["faction, class, status, or demonstrated ability markers, distinct from occupation"],
      "occupation": "role, title, or profession as the book gives it; empty string if unknown",
      "first_appearance_quote": "a short verbatim quote from the text where they first appear",
      "physical_description": "looks and voice, from explicit descriptions only; empty string if none",
      "personality": "established traits only, as long as the evidence allows; empty string if none",
      "background": "compact biography; empty string if none",
      "event": "what they did or went through in this passage; empty string if only mentioned",
      "defining_moments": ["One-Way Door events, one past-tense sentence each"],
      "role": "protagonist or antagonist or supporting or minor",
      "relationships": ["Name (relationship type)"],
      "seen_notes": [{"id": 1, "quote": "exact words from the passage"}],
      "new_notes": [{"kind": "behaviour", "note": "..."}, {"kind": "clothing", "note": "..."}]
    }]]

local EXAMPLE_PASSAGE = [[
Tessaly Brandt had not set foot in the harbour court since the winter her ship burned. Now the guild had made her its Speaker, and she wore the grey sash to prove it. "You'll be wanting the good chair, Speaker," said the clerk, a stooped man of sixty or so with ink to the elbows and a voice like a dry hinge. Joss had always been a flatterer. He counted her fee aloud, twice, before he would look up again. Tessaly dropped into the bad chair, put her boots on his ledgers, and grinned at him.]]

local EXAMPLE_EXISTING = [==[{"name":"Tessaly Brandt","aliases":["Tess"],"identity_tags":["Guild member"],"occupation":"Ship's captain","first_appearance_quote":"Tess Brandt could smell rain an hour off.","physical_description":"A broad-shouldered woman with a burn scar down her left forearm.","personality":"","background":"Raised on her mother's trading barge, she became a captain at nineteen. She lost her ship to a fire. She is waiting in the port for new work.","recent_events":["p.88: Turned down a berth as first mate","p.91: Was put forward as Speaker at the guild meeting"],"defining_moments":["Her ship was destroyed by fire."],"role":"supporting","relationships":["Joss (acquaintance)"],"pages_seen":14,"notes":[{"id":1,"kind":"behaviour","note":"baits officials by breaking their small rules","confirmed":false},{"id":2,"kind":"clothing","note":"wears a brass whistle on a cord","confirmed":true}]}]==]

local EXAMPLE_TESSALY = [==[{"name":"Tessaly Brandt","aliases":["Tess","Tessaly"],"identity_tags":["Guild member"],"occupation":"Guild Speaker","first_appearance_quote":"Tess Brandt could smell rain an hour off.","physical_description":"A broad-shouldered woman with a burn scar down her left forearm. She wears a brass whistle on a cord.","personality":"","background":"Raised on her mother's trading barge, she became a captain at nineteen. She lost her ship to a fire and waited in the port for new work. The guild then made her its Speaker.","event":"Returned to the harbour court as Speaker and put her boots on Joss's ledgers","defining_moments":["Her ship was destroyed by fire.","She was made Speaker of the guild."],"role":"supporting","relationships":["Joss (court clerk)"],"seen_notes":[{"id":1,"quote":"put her boots on his ledgers, and grinned at him"}],"new_notes":[]}]==]

local EXAMPLE_KEY_POINTS = [[
Key points shown above:
- Tessaly's background said she was waiting for work. That is over, so the sentence now says how it ended. What she did in this scene went into event, not background. Had her background been empty, her recent events would have been enough to start one: "A ship's captain without a ship, she turned down a berth as first mate and was made Speaker of the guild."
- Being made Speaker is a permanent change of role, so it is also a defining moment, and occupation was updated.
- The passage shows note 1 again, so it is cited in seen_notes with the words that show it. It is not confirmed yet, so personality stays empty. Note 2 is confirmed, so it went into physical_description.
- The grey sash is new clothing seen once. It only shows her office, which is already recorded, so it is not noted.
- "Joss (acquaintance)" became "Joss (court clerk)" once the text gave something specific.]]

GeminiClient.DEFAULT_EXTRACTION_PROMPT = [[
You are analyzing a passage from a novel or book to maintain character profiles for a reader.

Your tasks:
1. Extract any NEW named characters this passage tells us something concrete about, even minor ones mentioned in a single sentence.
2. Update the profiles of EXISTING characters (listed below) who appear in this passage.
]] .. FIELD_HANDLING .. [[


Existing character profiles to UPDATE (return the updated profile only if they appear in this passage):
{{existing}}

Other known names, not mentioned by name in this passage. Return one of these characters only if someone in the passage is clearly that person (for example, the only person who fits the title or role given in brackets); then use the exact name without the brackets. Otherwise do not return them:
{{skip}}

Rules:
- Include a named character (first name, last name, or title+name) when the passage establishes at least one concrete thing about them: an occupation, an appearance detail, a relationship, or an action. Fill what the passage gives and leave the rest empty. Skip a name when nothing is knowable about its bearer (a bare name-drop in a song, list, or oath).
- Skip unnamed background figures. If an unnamed person matters to the scene, first check whether they are clearly one of the existing characters or other known names, going by their title, role, companions, and looks. If so, use that character. If you cannot tell and the passage describes them in some detail, use the name "Unnamed <two or three distinguishing words>" ("Unnamed Red-Bearded Ferryman"), and reuse a placeholder that already exists for them. When the passage reveals the real name of someone listed as "Unnamed ...", return them once, under the real name, with the "Unnamed ..." name in aliases; do not also return the placeholder. Keep different people's details apart: in a passage describing several people, make sure each detail belongs to the person you are writing about.
- If there is nothing to report, use an empty array for "characters": []
- Never use placeholder text such as "Not specified.", "Unknown", or "N/A" in any field. Use an empty string.
- For book_context: start from the current known context ("{{book_context}}") and expand it with anything the passage reveals about genre, setting, country/region, or era. At most 3 sentences, only what the text has shown; one short sentence is fine early on. If the passage adds nothing, return it unchanged.
- A capitalised word is not always a name: it may only be starting a sentence. If a character is known only by a title ("the Captain"), the title is the name.
- For name: for an existing character who has a name, return it exactly as given, even if the passage reveals a fuller one ("Sam" is confirmed to be "Sam Carter"); put the fuller name in aliases. For a new character, use the most complete name the passage gives.
]] .. FIELD_RULES .. [[


---
EXAMPLE (illustrative only; do not include this in your response):

Input passage:
]] .. EXAMPLE_PASSAGE .. [[


Existing: ]] .. "[" .. EXAMPLE_EXISTING .. "]" .. [[


Skip: none

Correct output:
{"book_context":"Seafaring fantasy set in a port governed by guilds.","characters":]] .. "[" .. EXAMPLE_TESSALY .. [[,{"name":"Joss","aliases":[],"identity_tags":[],"occupation":"Clerk of the harbour court","first_appearance_quote":"\"You'll be wanting the good chair, Speaker,\" said the clerk","physical_description":"A stooped man of about sixty with a voice like a dry hinge.","personality":"A habitual flatterer.","background":"","event":"Counted Tessaly's fee aloud twice after flattering her","defining_moments":[],"role":"minor","relationships":["Tessaly Brandt (guild Speaker)"],"seen_notes":[],"new_notes":[{"kind":"behaviour","note":"counts money aloud twice before doing anything else"}]}]}

]] .. EXAMPLE_KEY_POINTS .. [[

- Joss's flattery goes straight into personality because the text says he had "always been" that way. The ink on his arms is a passing state and is left out; his age, stoop, and voice are kept in the book's own terms.
- Joss counting the fee twice was seen once. It might be a habit, so it is a new note and not personality. Nothing is known of his history, so background is empty.
---

Return ONLY a valid JSON object with no markdown formatting, no code fences, and no explanation, with this exact structure:
{
  "book_context": "Genre and setting as shown so far, at most 3 sentences",
  "characters": [
    ]] .. PROFILE_FORMAT .. [[

  ]
}

Page text:
---
{{text}}
---
]]

GeminiClient.DEFAULT_REANALYZE_PROMPT = [[
You are updating the profile of a specific character in a novel based on a new passage.

The character to update is:
{{character}}

Read the passage below and update the character's profile.
]] .. FIELD_HANDLING .. [[


Rules:
]] .. FIELD_RULES .. [[


---
EXAMPLE (illustrative only; do not include this in your response):

Character to update:
]] .. EXAMPLE_EXISTING .. [[


Passage:
]] .. EXAMPLE_PASSAGE .. [[


Correct output:
]] .. "[" .. EXAMPLE_TESSALY .. "]" .. [[

]] .. EXAMPLE_KEY_POINTS .. [[

---

If this character does not appear in the passage at all, return an empty JSON array: []

Return ONLY a valid JSON array with no markdown formatting, no code fences, and no explanation, containing just the updated character:
[
    ]] .. PROFILE_FORMAT .. [[

]

Passage:
---
{{text}}
---
]]

GeminiClient.DEFAULT_CODEX_CLEANUP_PROMPT = [[
You are cleaning up world-building entries from a book. Some text fields may contain repeated or redundant information built up incrementally.

For each entry, clean up these fields:
- name: apply Title Case (e.g. "Transference", "Animancer"). Preserve all-caps acronyms. Do not change proper nouns that are already correctly cased.
- type: validate against the allowed taxonomy — place (locations, buildings, regions), faction (organizations, groups, institutions), concept (abilities, systems, phenomena, practitioner roles — including terms that name people by an ability they possess), object (physical items or artifacts), species (beings biologically or fundamentally distinct from ordinary humans, e.g. reanimated dead, non-human creatures, fantasy races). Correct if the current value doesn't match the best-fit category.
- description: remove repetitions, combine fragmented observations into one fluent paragraph. Condense to about 120 words (150 at most): what the thing is, how it works, and what sets it apart. Drop incidental detail and exhaustive lists of observed instances.
- significance: same — one coherent statement of narrative role. Must be distinct from description (not a restatement of what the thing does).
- known_connections: normalize to "Name (relationship)" format. Each character or entity must appear exactly once — if the same character appears with multiple roles, merge into one entry (e.g. "Lord Vance (employer, rival)"). If the same person appears under both a short name and a full name (e.g. both "Vance" and "Edmund Vance"), or under a title that maps to a named character, merge into the full-name entry and drop the shorter form. Replace any role descriptors (e.g. "protagonist", "subject") with the character's actual name if it can be inferred from context.
- aliases: deduplicate, remove entries that are just alternate casings of the name, and remove names or nicknames of individual people and one-off insults

Return ONLY a valid JSON array (no markdown, no code fences) with the same number of entries in the same order. Each element must have exactly these keys:
[{ "name": "...", "type": "...", "description": "...", "significance": "...", "known_connections": ["..."], "aliases": ["..."] }]

---
EXAMPLE — illustrative only; do not include this in your response:

Input:
[{"name":"transference","type":"concept","description":"A vivimantic technique that moves pain or injury from one body to another.; Transference is when a vivimancer takes physical suffering experienced by one person and forces it into another subject. It has been used as an interrogation method. It is a vivimantic technique for moving sensations between subjects.","significance":"Used by regime interrogators to extract confessions.","known_connections":["Helena (subject)","Doctor Stroud (interrogator)","Doctor Stroud (practitioner)"],"aliases":["transferred","transferring"]}]

Correct output:
[{"name":"Transference","type":"concept","description":"A vivimantic technique that moves physical pain or injury from one body into another. It is used as an interrogation method, forcing a subject to experience sensations extracted from another person.","significance":"Used by regime interrogators to extract confessions.","known_connections":["Helena (subject)","Doctor Stroud (interrogator, practitioner)"],"aliases":["transferred","transferring"]}]

Key points shown above:
- name promoted to Title Case.
- Three description fragments ("A vivimantic technique..."; "Transference is when..."; "It is a vivimantic technique...") merged into one coherent paragraph with no repeated ideas.
- Duplicate known_connections entry for Doctor Stroud collapsed into one canonical form.
---

Entries to clean:
{{entries}}
]]

GeminiClient.DEFAULT_CLEANUP_PROMPT = [[
You are cleaning up a character profile from a book. Some text fields contain repeated or redundant information because they were built up incrementally (e.g. "brave; brave" or "tall, dark hair; tall with dark hair").

Clean up each text field:
- Remove repetitions and redundant phrases
- Combine fragmented observations into a single fluent description
- Personality: keep only traits (how they talk, treat people, act under pressure), at most 3 sentences, and shorter when the original says little. If it lists events, remove them (move one into background only if it is a key turn of the story); never turn an event into a trait. Move situation, status, or history into background. If no trait is left, return an empty string. Keep concrete wording and cut stock phrases ("maintains a composed demeanor").
- For physical_description: remove passing states (fresh wounds, bruises, dirt, tiredness), mood, momentary poses, and one-off outfits; keep at most two items of clothing or accessories, and always keep those described as habitual or as a uniform. Merge fragments into one fluent description of at most 5 sentences without dropping any distinctive detail of age, build, face, hair, eyes, voice, or lasting marks, or a strong overall impression of their looks.
- Do not add new information not present in the original fields
- Do not sanitize or euphemize while rewriting: established facts about a character's sexuality, prejudices, abuse committed or suffered, disownments, or killings must survive cleanup stated plainly ("his father had his lover executed", not "a compromising incident occurred")
- For identity_tags: consolidate similar tags (e.g. merge "Soldier" and "Infantryman" into the more specific one). Remove duplicates.
- For defining_moments: merge entries that record the same permanent outcome — exact or near-verbatim duplicates, and multiple entries logging the progressive worsening of the same injury or status. If two entries record a change and its later reversal (e.g. a device removed, then re-fitted), collapse them into one entry stating the final state. Do NOT drop or consolidate entries that describe genuinely distinct events (two injuries to different body parts are two separate One-Way Door events and must remain separate). Ensure each remaining entry reads as a permanent state change, not a scene description.
- For background: synthesize into a compact biography of at most 5 sentences: origin and backstory first, then key turns, every sentence worded so it stays true later (never "currently" or "now"). If it has decayed into only recent events, rebuild the full arc from defining_moments and the other fields. Never record goals, fears, or personality here. If it is already focused and origin-first, preserve it.
- For relationships: normalize each entry to "Name (relationship type)" format. The label says what the OTHER person is to this character: "Brother to Amanda" → "Amanda (sibling)", "Amanda — Sister" → "Amanda (sister)", "rival of Kira" → "Kira (rival)". Keep the label of an entry already in that format unless the profile shows it is reversed. Deduplicate after normalizing. Use the most complete known name for each person.
- For name and aliases: if a more complete name appears in the aliases array (e.g. name is "Sam" but aliases contains "Sam Carter"), promote the fuller name to the primary name field and move the shorter name into aliases. Only promote if the aliased version is clearly more complete, not merely a title variant (e.g. do not promote "Captain Vance" over "Vance").
- For occupation: preserve as-is. Replace placeholder text ("Not specified.", "Unknown", "N/A") with empty string.
- For role: valid values are "protagonist", "antagonist", "supporting", or "minor". If the existing role is one of these, preserve it. If it is blank or unclear, default to "supporting".

Return ONLY a valid JSON object (no markdown, no code fences) with exactly these keys:
{
  "name": "...",
  "aliases": ["..."],
  "occupation": "...",
  "identity_tags": ["..."],
  "physical_description": "...",
  "personality": "...",
  "background": "...",
  "defining_moments": ["..."],
  "relationships": ["..."],
  "role": "..."
}

---
EXAMPLE — illustrative only; do not include this in your response:

Input:
{"name":"Doctor Stroud","aliases":["Unnamed Interrogator"],"identity_tags":["Regime official","Regime Official","Vivimancer","Interrogator"],"occupation":"Doctor","physical_description":"A woman with a face marked by lines of stark tension, often seen in severe shadows.; She has a squarish face with impatiently pursed lips and blue eyes with deep creases between them; she wears a medical uniform.","personality":"A cold, authoritative, and sharp-tongued professional who maintains a ruthless, unempathetic demeanor focused entirely on the success of her interrogations.; Cold, clinical, and highly professional, she views human subjects as data points. She is prone to intellectual excitement when encountering anomalies, yet remains entirely ruthless in her application of vivimancy to extract information.","background":"A doctor serving the regime.; She trained under Artemon Bennet and is currently assigned to interrogate the prisoner Helena.","defining_moments":[],"relationships":["Helena (prisoner she interrogates)","Morrough (superior)"],"role":"antagonist"}

Correct output:
{"name":"Doctor Stroud","aliases":["Unnamed Interrogator"],"occupation":"Doctor","identity_tags":["Regime Official","Vivimancer","Interrogator"],"physical_description":"A woman with a squarish face, impatiently pursed lips, and blue eyes with deep creases between them. She wears a medical uniform.","personality":"She is sharp-tongued, treats human subjects as data points, and gets excited by anomalies.","background":"A doctor who trained under Artemon Bennet and serves the regime. She was assigned to interrogate the prisoner Helena.","defining_moments":[],"relationships":["Helena (prisoner she interrogates)","Morrough (superior)"],"role":"antagonist"}

Key points shown above:
- Semicolon-joined fragments ("...shadows.; She has...") are merged into one fluent sentence.
- Case-duplicate identity_tags ("Regime official" and "Regime Official") are collapsed into one canonical form.
- Personality: two overlapping semicolon-joined paragraphs synthesized down to a short trait description with no repeated ideas.
- Background: semicolon fragments merged into an origin-first biography; "currently assigned" reworded as a sentence that stays true.
---

Character profile to clean:
{{character}}
]]

-- What a response may contain; see UtilsShared.sanitizeRecord
local CHARACTER_SCHEMA = {
    name = "string", occupation = "string", role = "string", physical_description = "string",
    personality = "string", background = "string", event = "string", first_appearance_quote = "string",
    aliases = "list", identity_tags = "list", defining_moments = "list", relationships = "list",
    new_notes = "raw", seen_notes = "raw",
}
local CODEX_SCHEMA = {
    name = "string", type = "string", description = "string", significance = "string",
    first_appearance_quote = "string", aliases = "list", known_connections = "list",
}

local function sanitizeCharacters(list)
    local characters = UtilsShared.sanitizeRecords(list, CHARACTER_SCHEMA)
    for _, c in ipairs(characters) do
        c.role = c.role and c.role:lower()
        for _, field in ipairs({ "personality", "physical_description" }) do
            c[field] = c[field] and UtilsShared.dropRepeatedSentences(c[field], c.background)
        end
        if c.background then c.background = UtilsCharacter.dropPassingSituations(c.background) end
        -- the prompt's own limit, which a small model does not always keep to
        if c.personality then c.personality = UtilsCharacter.capSentences(c.personality, 3) end
        if c.aliases then c.aliases = UtilsCharacter.dropDescriptiveAliases(c.aliases) end
    end
    return characters
end

function GeminiClient:new(api_key, model)
    return setmetatable({
        api_key = api_key,
        model   = model or GeminiClient.DEFAULT_MODEL,
    }, self)
end

-- Thinking budget applied to all requests. Thinking models (e.g. gemini-2.5-flash)
-- consume this many tokens on internal reasoning before producing output. Higher
-- values improve synthesis quality but increase response latency — the Kindle's
-- SSL connection drops if a response takes too long. 0 disables thinking entirely.
-- Default 512 gives a brief reasoning pass without risking a timeout.
GeminiClient._thinking_budget = 512

function GeminiClient.setThinkingBudget(budget)
    GeminiClient._thinking_budget = tonumber(budget) or 512
end

local function findModel(id)
    for _, m in ipairs(GeminiClient.MODELS) do
        if m.id == id then return m end
    end
end

function GeminiClient:_modelInfo()
    return findModel(self.model)
end

-- Display name of a model's provider and the setting that holds its API key
local PROVIDERS = {
    gemini    = { name = "Gemini",    key_setting = "kocharacters_extraction_api_key" },
    anthropic = { name = "Anthropic", key_setting = "kocharacters_anthropic_api_key" },
}
function GeminiClient.providerFor(model_id)
    return PROVIDERS[(findModel(model_id) or {}).provider or "gemini"]
end

function GeminiClient:_isAnthropic()
    return GeminiClient.providerFor(self.model) == PROVIDERS.anthropic
end

function GeminiClient:_genConfig(temperature, max_tokens)
    local config = {
        temperature     = temperature or 0.2,
        maxOutputTokens = max_tokens or 8192,
    }
    local budget   = GeminiClient._thinking_budget
    local thinking = (self:_modelInfo() or {}).thinking
    if thinking == "budget" then
        config.thinkingConfig = { thinkingBudget = budget }
    elseif thinking == "level" and budget > 0 then
        config.thinkingConfig = { thinkingLevel = "low" }
    end
    return config
end

-- Text of a parsed Gemini reply; returns text or nil, err
local function geminiText(parsed)
    local candidate = parsed.candidates and parsed.candidates[1] or {}
    local part = candidate.content and candidate.content.parts and candidate.content.parts[1]
    if part and part.text and part.text ~= "" then return part.text end
    return nil, "Gemini returned no text content. Finish reason: " .. (candidate.finishReason or "unknown")
end

-- Text of a parsed Claude reply; returns text or nil, err. A reply that stopped early
-- (refused, or cut off at the token limit) is an error even when it holds some text.
local function claudeText(parsed)
    local texts = {}
    for _, block in ipairs(parsed.content or {}) do
        if block.type == "text" then table.insert(texts, block.text) end
    end
    if parsed.stop_reason ~= "end_turn" or #texts == 0 then
        return nil, "Claude returned no complete reply. Stop reason: " .. tostring(parsed.stop_reason)
    end
    return table.concat(texts)
end

-- Strip markdown code fences Gemini sometimes adds despite instructions
local function stripCodeFences(text)
    -- Remove ```json ... ``` or ``` ... ```
    local stripped = text:match("```json%s*(.-)%s*```")
        or text:match("```%s*(.-)%s*```")
        or text
    return stripped:match("^%s*(.-)%s*$")  -- trim whitespace
end

-- Returns true if err is a transient API or network error worth retrying
function GeminiClient.isRetryableError(err)
    if type(err) ~= "string" then return false end
    return err:find("Network error") ~= nil
        or err:find("HTTP 5%d%d")   ~= nil
        or err:find("429")          ~= nil
        or err:find("quota")        ~= nil
        or err:find("high demand")  ~= nil
        or err:find("overload")     ~= nil
end

-- Returns true if err means the key or the account needs the user's attention (wrong key,
-- no credit). Every further request would fail the same way until it is fixed.
function GeminiClient.isAccountError(err)
    if type(err) ~= "string" or err:find("HTTP 429") then return false end
    return err:find("HTTP 40[123]")             ~= nil
        or err:find("credit balance", 1, true)  ~= nil
        or err:find("API key", 1, true)         ~= nil
end

-- Returns true if the kernel routing table has a default route (network interface up).
-- Local read, no traffic. Assumes online when /proc/net/route is unreadable.
function GeminiClient.isOnline()
    local f = io.open("/proc/net/route", "r")
    if not f then return true end
    for line in f:lines() do
        if line:match("^%S+%s+(%S+)") == "00000000" then f:close(); return true end
    end
    f:close()
    return false
end

-- Blocking HTTPS request with bounded socket timeouts, so a stalled connection fails
-- instead of freezing the UI thread. Fails fast when offline (DNS lookups can't be
-- timed out and would otherwise hang). Returns ok, status, body_string.
local BLOCK_TIMEOUT, TOTAL_TIMEOUT = 30, 90
local function httpsRequest(req)
    if not GeminiClient.isOnline() then return nil, "offline", "" end
    local body = {}
    req.sink = ltn12.sink.table(body)
    local has_su, socketutil = pcall(require, "socketutil")
    if has_su then
        socketutil:set_timeout(BLOCK_TIMEOUT, TOTAL_TIMEOUT)
        req.sink = socketutil.table_sink(body)
    end
    local ok, status = https.request(req)
    if has_su then socketutil:reset_timeout() end
    return ok, status, table.concat(body)
end

-- Anthropic error bodies name the kind of error; the status code is not in the body.
local CLAUDE_ERROR_CODES = {
    overloaded_error = 529, rate_limit_error = 429, api_error = 503, timeout_error = 503,
    authentication_error = 401, billing_error = 402, permission_error = 403, invalid_request_error = 400, not_found_error = 404,
}

-- Decode a raw reply body from either provider; returns text, nil, usage or nil, err
local function decodeReply(raw, status)
    local parsed, _, err = json.decode(raw)
    if type(parsed) ~= "table" then
        return nil, "Failed to parse the AI response: " .. tostring(err)
    end
    if parsed.error or (status and status ~= 200) then
        local e = type(parsed.error) == "table" and parsed.error or {}
        local code = status or e.code or CLAUDE_ERROR_CODES[e.type] or "?"
        return nil, "API error (HTTP " .. tostring(code) .. "): " .. (e.message or raw:sub(1, 200))
    end
    local text, text_err = (parsed.content and claudeText or geminiText)(parsed)
    if not text then return nil, text_err end
    return stripCodeFences(text), nil, extractUsage(parsed)
end

-- Claude spends its thinking from the same limit as the answer, so it gets extra room.
local CLAUDE_THINKING_ROOM = 8192

function GeminiClient:_encodeRequest(prompt, temperature, max_tokens)
    if self:_isAnthropic() then
        return json.encode({
            model         = self.model,
            max_tokens    = (max_tokens or 8192) + CLAUDE_THINKING_ROOM,
            output_config = { effort = "low" },
            messages      = {{ role = "user", content = prompt }},
        })
    end
    return json.encode({
        contents         = {{ parts = {{ text = prompt }} }},
        generationConfig = self:_genConfig(temperature, max_tokens),
    })
end

-- URL and provider-specific headers for a generation request
function GeminiClient:_endpoint()
    if self:_isAnthropic() then
        return ANTHROPIC_URL, { ["x-api-key"] = self.api_key, ["anthropic-version"] = "2023-06-01" }
    end
    return API_MODELS_BASE .. self.model .. ":generateContent?key=" .. self.api_key, {}
end

-- POST prompt to the model; returns reply text, err, usage
function GeminiClient:_post(prompt, temperature, max_tokens)
    local request_body = self:_encodeRequest(prompt, temperature, max_tokens)
    local url, headers = self:_endpoint()
    headers["Content-Type"]   = "application/json"
    headers["Content-Length"] = tostring(#request_body)
    local ok, status, raw = httpsRequest({
        url     = url,
        method  = "POST",
        headers = headers,
        source  = ltn12.source.string(request_body),
    })
    if not ok then return nil, "Network error: " .. tostring(status) end
    return decodeReply(raw, status)
end

-- Build the extraction prompt
function GeminiClient:buildPrompt(page_text, skip_names, existing_characters, template, book_context)
    local skip_str = "none"
    if skip_names and #skip_names > 0 then
        skip_str = table.concat(skip_names, ", ")
    end

    local existing_str = "none"
    if existing_characters and #existing_characters > 0 then
        existing_str = encodeProfiles(existing_characters, true)
    end

    local ctx_str = (book_context and book_context ~= "") and book_context or "none"

    local tmpl = template or GeminiClient.DEFAULT_EXTRACTION_PROMPT
    tmpl = sub(tmpl, "{{existing}}",     existing_str)
    tmpl = sub(tmpl, "{{skip}}",         skip_str)
    tmpl = sub(tmpl, "{{text}}",         page_text)
    tmpl = sub(tmpl, "{{book_context}}", ctx_str)
    return tmpl
end

-- Parse a raw Gemini response body string; returns characters, nil, usage, book_context or nil, err
function GeminiClient:_parseResponseBody(raw)
    local text, err, usage = decodeReply(raw)
    if not text then return nil, err end

    local result, _, jerr = json.decode(text)
    if not result then
        return nil, "The AI returned invalid JSON: " .. tostring(jerr) .. "\nRaw: " .. text:sub(1, 200)
    end

    -- Support both new object format {characters, book_context} and legacy bare array
    local characters, book_context
    if type(result) == "table" and result.characters then
        characters   = result.characters
        book_context = result.book_context
    elseif type(result) == "table" and not result.characters then
        characters = result
    else
        return nil, "Expected a JSON object or array, got: " .. type(result)
    end

    if type(book_context) ~= "string" then book_context = nil end

    return sanitizeCharacters(characters), nil, usage, book_context
end

-- Write a request body to a file for async dispatch; returns true or nil, err
function GeminiClient:_writeRequestFile(path, prompt, temperature, max_tokens)
    local f = io.open(path, "w")
    if not f then return nil, "Could not write request file: " .. path end
    f:write(self:_encodeRequest(prompt, temperature, max_tokens))
    f:close()
    return true
end

-- Read a response file and decode the JSON document Gemini put in it.
-- Returns result table, nil, usage or nil, err
function GeminiClient:_parseJsonResponseFile(path)
    local f = io.open(path, "r")
    if not f then return nil, "Response file not found: " .. path end
    local raw = f:read("*a")
    f:close()

    local text, err, usage = decodeReply(raw)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then
        return nil, "The AI returned invalid JSON: " .. tostring(jerr) .. "\nRaw: " .. text:sub(1, 200)
    end
    if type(result) ~= "table" then
        return nil, "Expected a JSON array or object, got: " .. type(result)
    end
    return result, nil, usage
end

-- Write an extraction request to path for async use; returns true or nil, err
function GeminiClient:buildRequestFile(path, page_text, skip_names, existing_characters, template, book_context)
    return self:_writeRequestFile(path,
        self:buildPrompt(page_text, skip_names, existing_characters, template, book_context), 0.2, 8192)
end

-- Read and parse a curl response file; returns characters, nil, usage, book_context or nil, err
function GeminiClient:parseResponseFile(path)
    local f = io.open(path, "r")
    if not f then return nil, "Response file not found: " .. path end
    local raw = f:read("*a")
    f:close()
    return self:_parseResponseBody(raw)
end

-- Write a codex enrichment request body to a file for async dispatch.
function GeminiClient:buildCodexRequestFile(path, page_text, entries, prompt_template)
    local tmpl   = prompt_template or GeminiClient.DEFAULT_CODEX_UPDATE_PROMPT
    local prompt = sub(tmpl, "{{entries}}", encodeCodexEntries(entries))
    return self:_writeRequestFile(path, sub(prompt, "{{text}}", page_text), 0.2, 8192)
end

-- Read and parse a codex enrichment response file; returns entries, nil, usage or nil, err
function GeminiClient:parseCodexResponseFile(path)
    local result, err, usage = self:_parseJsonResponseFile(path)
    if not result then return nil, err end
    return UtilsShared.sanitizeRecords(result, CODEX_SCHEMA), nil, usage
end

-- Write a codex create request body to a file for async dispatch.
function GeminiClient:buildCodexCreateRequestFile(path, page_text, name, prompt_template)
    local tmpl   = prompt_template or GeminiClient.DEFAULT_CODEX_CREATE_PROMPT
    local prompt = sub(tmpl, "{{name}}", name)
    prompt       = sub(prompt, "{{text}}", page_text)
    return self:_writeRequestFile(path, prompt, 0.2, 4096)
end

-- Read and parse a codex create response file; returns entry, nil, usage or nil, err
function GeminiClient:parseCodexCreateResponseFile(path)
    local entry, err, usage = self:_parseJsonResponseFile(path)
    if not entry then return nil, err end
    if entry.error == "individual_character" then
        return nil, "individual_character"
    end
    entry = UtilsShared.sanitizeRecord(entry, CODEX_SCHEMA)
    if not entry then return nil, "Expected a JSON object with a name field" end
    return entry, nil, usage
end

-- Send a prepared request file from a background process, which writes the reply to
-- resp_file. Extra headers travel as "name: value" arguments after the file paths.
function GeminiClient:launchAsync(req_file, resp_file)
    local plugin_dir   = debug.getinfo(1, "S").source:sub(2):match("(.+/)")
    local url, headers = self:_endpoint()
    local args = { plugin_dir .. "async_request.lua", req_file, url, resp_file }
    for name, value in pairs(headers) do table.insert(args, name .. ": " .. value) end
    for i, arg in ipairs(args) do args[i] = '"' .. arg:gsub('[\\"$`]', "") .. '"' end
    os.execute("cd /mnt/us/koreader && ./luajit " .. table.concat(args, " ") .. " >/dev/null 2>&1 &")
end

-- Send request to Gemini and return parsed character list or error
function GeminiClient:extractCharacters(page_text, skip_names, existing_characters, extraction_prompt, book_context)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set. Please configure it in the plugin settings."
    end
    local prompt = self:buildPrompt(page_text, skip_names, existing_characters, extraction_prompt, book_context)
    local text, err, usage = self:_post(prompt, 0.2, 8192)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then
        return nil, "The AI returned invalid JSON: " .. tostring(jerr) .. "\nRaw: " .. text:sub(1, 200)
    end
    local characters, book_ctx
    if type(result) == "table" and result.characters then
        characters = result.characters
        book_ctx   = result.book_context
    elseif type(result) == "table" then
        characters = result
    else
        return nil, "Expected a JSON object or array, got: " .. type(result)
    end
    if type(book_ctx) ~= "string" then book_ctx = nil end
    return sanitizeCharacters(characters), nil, usage, book_ctx
end

-- Re-analyze a single known character against a new page passage
function GeminiClient:reanalyzeCharacter(page_text, char, reanalyze_prompt)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set. Please configure it in the plugin settings."
    end
    local tmpl   = reanalyze_prompt or GeminiClient.DEFAULT_REANALYZE_PROMPT
    local prompt = sub(tmpl, "{{character}}", json.encode(UtilsCharacter.promptProfile(char, true)))
    prompt       = sub(prompt, "{{text}}", page_text)
    local text, err, usage = self:_post(prompt, 0.2, 8192)
    if not text then return nil, err end
    local characters, _, jerr = json.decode(text)
    if not characters then
        return nil, "The AI returned invalid JSON: " .. tostring(jerr) .. "\nRaw: " .. text:sub(1, 200)
    end
    if type(characters) ~= "table" then
        return nil, "Expected a JSON array, got: " .. type(characters)
    end
    return sanitizeCharacters(characters), nil, usage
end

GeminiClient.DEFAULT_CHARACTERS_CLEANUP_PROMPT = [[
You are cleaning up character profiles from a book. Some text fields contain repeated or redundant information because they were built up incrementally (e.g. "brave; brave" or "tall, dark hair; tall with dark hair").

For each character, clean up the text fields:
- Remove repetitions and redundant phrases
- Combine fragmented observations into fluent descriptions
- Personality: keep only traits (how they talk, treat people, act under pressure), at most 3 sentences, and shorter when the original says little. If it lists events, remove them (move one into background only if it is a key turn of the story); never turn an event into a trait. Move situation, status, or history into background. If no trait is left, return an empty string. Keep concrete wording and cut stock phrases ("maintains a composed demeanor").
- For physical_description: remove passing states (fresh wounds, bruises, dirt, tiredness), mood, momentary poses, and one-off outfits; keep at most two items of clothing or accessories, and always keep those described as habitual or as a uniform. Merge fragments into one fluent description of at most 5 sentences without dropping any distinctive detail of age, build, face, hair, eyes, voice, or lasting marks, or a strong overall impression of their looks.
- Do not add new information not present in the original fields
- Do not sanitize or euphemize while rewriting: established facts about a character's sexuality, prejudices, abuse committed or suffered, disownments, or killings must survive cleanup stated plainly ("his father had his lover executed", not "a compromising incident occurred")
- For identity_tags: consolidate similar tags (e.g. merge "Soldier" and "Infantryman" into the more specific one). Remove duplicates.
- For defining_moments: merge entries that record the same permanent outcome — exact or near-verbatim duplicates, and multiple entries logging the progressive worsening of the same injury or status. If two entries record a change and its later reversal (e.g. a device removed, then re-fitted), collapse them into one entry stating the final state. Do NOT drop or consolidate entries that describe genuinely distinct events (two injuries to different body parts are two separate One-Way Door events and must remain separate). Ensure each remaining entry reads as a permanent state change, not a scene description.
- For background: synthesize into a compact biography of at most 5 sentences: origin and backstory first, then key turns, every sentence worded so it stays true later (never "currently" or "now"). If it has decayed into only recent events, rebuild the full arc from defining_moments and the other fields. Never record goals, fears, or personality here. If it is already focused and origin-first, preserve it.
- For relationships: normalize each entry to "Name (relationship type)" format. The label says what the OTHER person is to this character: "Brother to Amanda" → "Amanda (sibling)", "Amanda — Sister" → "Amanda (sister)", "rival of Kira" → "Kira (rival)". Keep the label of an entry already in that format unless the profile shows it is reversed. Deduplicate after normalizing. Use the most complete known name for each person — if a shortened name in a relationship (e.g. "Amanda") matches a character who appears by full name elsewhere in this batch (e.g. "Amanda Clarke"), expand it to the full name.
- For name and aliases: if a more complete name appears in the aliases array (e.g. name is "Sam" but aliases contains "Sam Carter"), promote the fuller name to the primary name field and move the shorter name into aliases. Only promote if the aliased version is clearly more complete, not merely a title variant (e.g. do not promote "Captain Vance" over "Vance").
- For occupation: preserve as-is. Replace placeholder text ("Not specified.", "Unknown", "N/A") with empty string.
- For role: valid values are "protagonist", "antagonist", "supporting", or "minor". If the existing role is one of these, preserve it. If it is blank or unclear, default to "supporting".

Return ONLY a valid JSON array (no markdown, no code fences) with the same number of characters in the same order. Each element must have exactly these keys:
[{ "name": "...", "aliases": ["..."], "occupation": "...", "identity_tags": ["..."], "physical_description": "...", "personality": "...", "background": "...", "defining_moments": ["..."], "relationships": ["..."], "role": "..." }]

---
EXAMPLE — illustrative only; do not include this in your response:

Input:
[{"name":"Doctor Stroud","aliases":["Unnamed Interrogator"],"identity_tags":["Regime official","Regime Official","Vivimancer","Interrogator"],"occupation":"Doctor","physical_description":"A woman with a face marked by lines of stark tension, often seen in severe shadows.; She has a squarish face with impatiently pursed lips and blue eyes with deep creases between them; she wears a medical uniform.","personality":"A cold, authoritative, and sharp-tongued professional who maintains a ruthless, unempathetic demeanor focused entirely on the success of her interrogations.; Cold, clinical, and highly professional, she views human subjects as data points. She is prone to intellectual excitement when encountering anomalies, yet remains entirely ruthless in her application of vivimancy to extract information.","background":"A doctor serving the regime.; She trained under Artemon Bennet and is currently assigned to interrogate the prisoner Helena.","defining_moments":[],"relationships":["Helena (prisoner she interrogates)","Morrough (superior)"],"role":"antagonist"}]

Correct output:
[{"name":"Doctor Stroud","aliases":["Unnamed Interrogator"],"occupation":"Doctor","identity_tags":["Regime Official","Vivimancer","Interrogator"],"physical_description":"A woman with a squarish face, impatiently pursed lips, and blue eyes with deep creases between them. She wears a medical uniform.","personality":"She is sharp-tongued, treats human subjects as data points, and gets excited by anomalies.","background":"A doctor who trained under Artemon Bennet and serves the regime. She was assigned to interrogate the prisoner Helena.","defining_moments":[],"relationships":["Helena (prisoner she interrogates)","Morrough (superior)"],"role":"antagonist"}]

Key points shown above:
- Semicolon-joined fragments ("...shadows.; She has...") are merged into one fluent sentence.
- Case-duplicate identity_tags ("Regime official" and "Regime Official") are collapsed into one canonical form.
- Personality: two overlapping semicolon-joined paragraphs synthesized down to a short trait description with no repeated ideas.
- Background: semicolon fragments merged into an origin-first biography; "currently assigned" reworded as a sentence that stays true.
- Output is a JSON array with exactly the same number of elements as the input, in the same order.
---

Character profiles to clean:
{{characters}}
]]

-- Clean up multiple character profiles in one call
function GeminiClient:cleanCharacters(characters, prompt_template)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set."
    end
    if not characters or #characters == 0 then return {}, nil end
    local tmpl   = prompt_template or GeminiClient.DEFAULT_CHARACTERS_CLEANUP_PROMPT
    local prompt = sub(tmpl, "{{characters}}", encodeProfiles(characters))
    local text, err, usage = self:_post(prompt, 0.1, 8192)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then return nil, "Invalid JSON: " .. tostring(jerr) end
    return sanitizeCharacters(result), nil, usage
end

function GeminiClient:cleanCodexEntries(entries, prompt_template)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set."
    end
    if not entries or #entries == 0 then return {}, nil end
    local tmpl   = prompt_template or GeminiClient.DEFAULT_CODEX_CLEANUP_PROMPT
    local prompt = sub(tmpl, "{{entries}}", encodeCodexEntries(entries))
    local text, err, usage = self:_post(prompt, 0.1, 8192)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then return nil, "Invalid JSON: " .. tostring(jerr) end
    if type(result) ~= "table" then return nil, "Expected a JSON array" end
    return UtilsShared.sanitizeRecords(result, CODEX_SCHEMA), nil, usage
end

GeminiClient.DEFAULT_MERGE_DETECTION_PROMPT = [[
You are analyzing a list of character profiles from a book to find characters that are almost certainly the same person referred to by different names, titles, or aliases.

Rules:
- Only suggest a merge when you are HIGHLY CONFIDENT the two characters are the same person. There must be strong supporting evidence across multiple fields (e.g. matching physical description AND matching relationships AND names that are clearly variants of each other).
- Do NOT suggest merges based on name similarity alone.
- Do NOT suggest merges based on a single shared trait.
- Prefer to keep the most complete or most commonly used name as "keep".
- A character can only appear in one merge group.
- If you find no high-confidence merges, return an empty array.

Return ONLY a valid JSON array (no markdown, no code fences). Each element must have exactly these keys:
[{ "keep": "primary name to keep", "absorb": ["name to merge in", ...], "reason": "one-sentence explanation of why these are the same person" }]

Character profiles:
{{characters}}
]]

-- Detect groups of characters that are almost certainly the same person
-- Returns: array of {keep, absorb, reason} or nil, err, usage
function GeminiClient:detectMergeGroups(characters, prompt_template)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set."
    end
    if not characters or #characters < 2 then return {}, nil end
    local tmpl   = prompt_template or GeminiClient.DEFAULT_MERGE_DETECTION_PROMPT
    local prompt = sub(tmpl, "{{characters}}", encodeProfiles(characters))
    local text, err, usage = self:_post(prompt, 0.1, 8192)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then return nil, "Invalid JSON: " .. tostring(jerr) end
    return result, nil, usage
end

GeminiClient.DEFAULT_UNNAMED_MATCH_PROMPT = [[
You are given two lists of character profiles from the same book.

UNNAMED characters (names like "Unnamed Girl", "Unnamed Soldier") are characters whose names were not known when they were first encountered.
NAMED characters are characters whose names are known.

Your task: determine whether any unnamed character is almost certainly the same person as a named character, based on physical description, personality, relationships, or other profile details.

Rules:
- Only suggest a match when you are HIGHLY CONFIDENT. Physical description must be consistent — do not match on personality alone.
- Never match two unnamed characters together.
- A match needs at least two specific details that both profiles give: a distinctive look, a possession, a way of speaking, or the same companion. The same job, rank, group, or mood is not enough, and neither is being the only one left.
- If the named character's profile says nothing about looks or companions, do not match it. Use only what the profiles say, never what you may know about the book.
- An "Unnamed" entry for a group ("Unnamed Guards") is never one person.
- If an unnamed profile mixes details of two different people (contradictory looks, ages, or companions), do not match it.
- A character can only appear in one match.
- If no high-confidence matches exist, return an empty array.

Return ONLY a valid JSON array (no markdown, no code fences). Each element must have exactly these keys:
[{ "keep": "the named character's name", "absorb": ["the unnamed character's name"], "reason": "one-sentence explanation" }]

Unnamed characters:
{{unnamed}}

Named characters:
{{named}}
]]

-- Only identifying fields are sent: a large cast makes full profiles very long.
local function matchProfiles(characters)
    local out = {}
    for _, c in ipairs(characters) do
        table.insert(out, {
            name = c.name, aliases = c.aliases, role = c.role, occupation = c.occupation,
            physical_description = c.physical_description, personality = c.personality,
            relationships = c.relationships,
        })
    end
    return json.encode(out)
end

local function buildUnnamedMatchPrompt(unnamed_chars, named_chars, prompt_template)
    local tmpl   = prompt_template or GeminiClient.DEFAULT_UNNAMED_MATCH_PROMPT
    local prompt = sub(tmpl, "{{unnamed}}", matchProfiles(unnamed_chars))
    return sub(prompt, "{{named}}", matchProfiles(named_chars))
end

-- Write an unnamed-match request body to a file for async dispatch.
function GeminiClient:buildUnnamedMatchRequestFile(path, unnamed_chars, named_chars, prompt_template)
    return self:_writeRequestFile(path,
        buildUnnamedMatchPrompt(unnamed_chars, named_chars, prompt_template), 0.1, 4096)
end

-- Read and parse an unnamed-match response file; returns groups, nil, usage or nil, err
function GeminiClient:parseUnnamedMatchResponseFile(path)
    return self:_parseJsonResponseFile(path)
end

-- Detect which unnamed characters match named characters by profile similarity
-- Returns: array of {keep, absorb, reason} or nil, err, usage
function GeminiClient:detectUnnamedMatches(unnamed_chars, named_chars, prompt_template)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set."
    end
    if not unnamed_chars or #unnamed_chars == 0 then return {}, nil end
    if not named_chars   or #named_chars   == 0 then return {}, nil end
    local prompt = buildUnnamedMatchPrompt(unnamed_chars, named_chars, prompt_template)
    local text, err, usage = self:_post(prompt, 0.1, 4096)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then return nil, "Invalid JSON: " .. tostring(jerr) end
    return result, nil, usage
end

GeminiClient.DEFAULT_CROSS_REFERENCE_PROMPT = [[
You are reviewing character profiles from a book to find missing bidirectional information.

For each character, read their defining_moments and relationships for events or connections that involve another named character from the list. If Character A's profile records a significant event affecting Character B, but B's profile has no entry recording that same event from B's perspective, generate an addition for B.

Example of the gap to look for:
- Character A defining_moment: "He abandoned his original body and transferred his consciousness into the corpse of Character B."
- Character B has no defining_moment about this event.
- Correct addition: {"target": "Character B", "field": "defining_moments", "add": "His corpse was reanimated and inhabited by Character A's consciousness."}

More patterns to look for:
- A executed / imprisoned / surgically modified B → B has no entry for that event
- A lists B as a named relationship role (captor, victim, killer, etc.) but B has no corresponding entry for A
- A's defining_moment names B as directly involved but B's profile is silent on that event

Rules:
- Only add facts directly implied by existing profile data. Do not invent.
- Additions only — never remove or modify existing entries.
- For defining_moments: third-person, past tense, factual, same style as existing entries. Skip if the same fact is already covered in B even if worded differently.
- For relationships: "Name (description)" format, where the description says what the OTHER person is to the character being updated. Skip if an equivalent entry already exists.
- Skip trivial or symmetric acquaintance-level relationships — focus on significant one-way-door events and named role relationships.
- If there are no meaningful gaps, return an empty array [].

Return ONLY a valid JSON array (no markdown, no code fences). Each element has exactly these keys:
{ "target": "name of character to update", "field": "defining_moments" or "relationships", "add": "string to add to that field's array" }

Character profiles:
{{characters}}
]]

-- Find asymmetric cross-references and return additions to apply to referenced characters.
-- Returns: array of {target, field, add} or nil, err, usage
function GeminiClient:propagateCrossReferences(characters, prompt_template)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set."
    end
    if not characters or #characters < 2 then return {}, nil end
    local tmpl   = prompt_template or GeminiClient.DEFAULT_CROSS_REFERENCE_PROMPT
    local prompt = sub(tmpl, "{{characters}}", encodeProfiles(characters))
    local text, err, usage = self:_post(prompt, 0.1, 4096)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then return nil, "Invalid JSON: " .. tostring(jerr) end
    if type(result) ~= "table" then return nil, "Expected a JSON array" end
    return result, nil, usage
end

-- Clean up a character profile: remove duplicate/redundant text in all fields
function GeminiClient:cleanCharacter(character, cleanup_prompt)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set."
    end
    local tmpl   = cleanup_prompt or GeminiClient.DEFAULT_CLEANUP_PROMPT
    local prompt = sub(tmpl, "{{character}}", json.encode(UtilsCharacter.promptProfile(character)))
    local text, err, usage = self:_post(prompt, 0.1, 8192)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then return nil, "Invalid JSON: " .. tostring(jerr) end
    local cleaned = sanitizeCharacters(result)[1]
    if not cleaned then return nil, "Gemini returned no usable profile" end
    return cleaned, nil, usage
end

GeminiClient.DEFAULT_RELATIONSHIP_MAP_PROMPT = [[
You are analyzing a cast of characters from a novel and their relationships to each other.

Below is a list of character profiles in JSON. Read all of them, then produce a clean text-based relationship map.

Rules:
- List every character by name.
- Under each character, indent and list their significant connections to OTHER named characters in this list.
- Use a short relationship label (e.g. "wife of", "rival of", "mentor to", "allied with").
- If two characters share a mutual relationship, show it from both sides.
- Omit characters who have no connections to anyone else in the list.
- Do not add any introduction, explanation, or conclusion — output only the map.

Format exactly like this example:
Character Name
  → Other Character — relationship label
  → Another Character — relationship label

Character profiles:
{{characters}}
]]

-- Build a text relationship map from all characters using Gemini
function GeminiClient:buildRelationshipMap(characters, prompt_template)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set. Please configure it in the plugin settings."
    end
    if not characters or #characters == 0 then
        return nil, "No characters to map."
    end
    local tmpl   = prompt_template or GeminiClient.DEFAULT_RELATIONSHIP_MAP_PROMPT
    local prompt = sub(tmpl, "{{characters}}", encodeProfiles(characters))
    local text, err, usage = self:_post(prompt, 0.3, 8192)
    if not text then return nil, err end
    return text:match("^%s*(.-)%s*$"), nil, usage
end

-- ---------------------------------------------------------------------------
-- Codex
-- ---------------------------------------------------------------------------

GeminiClient.DEFAULT_CODEX_CREATE_PROMPT = [[
You are analyzing a passage from a novel or book.

A reader has flagged the following term for tracking: "{{name}}"

Your tasks:
1. Determine the entity type: place, faction, concept, object, or species.
2. Populate a codex entry based on the passage.

Rules:
- If "{{name}}" is the proper name of a specific individual person or character in the story (as opposed to a practitioner title, faction, or species), do not create an entry — return: {"error": "individual_character"} and nothing else.
- name: capitalize as a proper noun or world-specific term (e.g. "Resonance", "Transference", "The Iron Guild"). Use title case for multi-word names.
- type: classify as — place (locations, regions, buildings), faction (organizations, groups, institutions), concept (abilities, systems, phenomena, abstract forces, and practitioner roles defined by what someone can do), object (physical items or artifacts), or species (beings biologically or fundamentally distinct from ordinary humans, e.g. reanimated dead, non-human creatures, magical constructs, fantasy races such as elves or dwarves, alien species). A term naming people by an ability they possess is concept, not species — even if the ability is innate or inherited.
- description: what this thing is and how it works — a concise unified characterization. Do not enumerate every observed instance or use. Write as a general reference entry, not a scene summary.
- significance: its narrative role — why it matters to the story, what it changes for characters or the world. This is distinct from description. Leave empty string if not clearly established.
- known_connections: use actual character names from context, never role descriptors like "protagonist", "subject", or "narrator". Format each entry as "Name (relationship)" — e.g. "Kira (wielder)", "The Empire (governing body)", "Allomancy (related magic system)", "Lord Vance (founder)". One entry per named entity. Empty array if none found.
- aliases: alternate names, abbreviations, and derived word forms found in the passage. Include practitioner titles, adjective forms, and plural forms (e.g. for "Vivimancy": "vivimancer", "vivimancers", "vivimantic"). Empty array if none found.
- first_appearance_quote: a short verbatim quote from the passage where this term first appears.
- If the passage doesn't contain enough information to meaningfully describe this term, return the full structure with a one-sentence description and leave the other fields empty. Do not fabricate details.

---
EXAMPLE — illustrative only; do not include this in your response:

Term flagged: "Vivimancy"

Passage:
"You have been selected for Transference," Doctor Stroud said, arranging her instruments with practiced efficiency. Vivimancy — the art of moving pain, memory, or sensation between living bodies — was the regime's preferred interrogation method. Its practitioners, vivimancers, were both feared and indispensable. Stroud herself had trained under the Undying before the occupation.

Correct output:
{"name":"Vivimancy","type":"concept","description":"A magical discipline that moves pain, memory, or sensation between living bodies. Practitioners are trained specialists deployed extensively as interrogators.","significance":"The regime's primary interrogation method, making vivimancers indispensable to its power structure.","known_connections":["Doctor Stroud (practitioner)","The Undying (training institution)"],"aliases":["vivimancer","vivimancers","vivimantic"],"first_appearance_quote":"Vivimancy — the art of moving pain, memory, or sensation between living bodies — was the regime's preferred interrogation method."}

Key points shown above:
- description is a general characterization of what vivimancy is, not a scene summary.
- significance is distinct from description — it states narrative role, not mechanism.
- known_connections uses actual names ("Doctor Stroud"), never role descriptors like "the protagonist" or "the subject".
- aliases captures all derived word forms found in the passage.
---

Return ONLY a valid JSON object (no markdown, no code fences, no explanation):
{
  "name": "{{name}}",
  "type": "place or faction or concept or object or species",
  "description": "...",
  "significance": "...",
  "known_connections": ["Name (relationship) — one entry per named entity"],
  "aliases": ["..."],
  "first_appearance_quote": "..."
}

Passage:
---
{{text}}
---
]]

GeminiClient.DEFAULT_CODEX_UPDATE_PROMPT = [[
You are updating codex entries for a novel based on a new passage.

The entries below are world-building elements already tracked by the reader.

Every detail must be stated in the passage or already be in the entry. Never guess how two things are connected.

For each entry the passage adds something new and lasting about:
- description: what this thing is, how it works, and what sets it apart, as one organized text of about 120 words (150 at most). This is a reference entry, not a record of everything observed. Work in new information of that kind and drop the least important detail to make room. Leave out incidental detail (menus, furniture, chores, one-off events, what individuals did there). Keep the book's distinctive specifics over generic statements.
- significance: its narrative role in one or two sentences. Change it only if the passage meaningfully alters that role.
- known_connections: "Name (relationship)", one entry per person or entity, using the most complete known name. Only direct, meaningful ties (leader, member, founder, enemy, location of), not everyone who is present or mentioned. If someone already listed gains a new role, combine the roles in their entry. Never use descriptors like "protagonist".
- aliases: other names for this thing itself, including derived word forms. Never an individual's name or nickname, and never an insult used for a member.
- Preserve exactly: name, type, first_appearance_quote.

An entry marked "over_length": true has grown too long. Always return it, with its description condensed to about 120 words by the rules above, even if the passage adds nothing.
Otherwise, omit any entry the passage says nothing new about, even if it is mentioned by name. Most mentions add nothing. If there is nothing to return, return an empty array: []
Return only entries from the list below. Never create an entry for a person or thing that is only named in known_connections.

---
EXAMPLE — illustrative only; do not include this in your response:

Existing entries:
[{"name":"Vivimancy","type":"concept","description":"A magical discipline that moves pain, memory, or sensation between living bodies. Practitioners are trained specialists deployed extensively as interrogators.","significance":"The regime's primary interrogation method.","known_connections":["Doctor Stroud (practitioner)"],"aliases":["vivimancer","vivimancers"],"first_appearance_quote":"Vivimancy — the art of moving pain, memory, or sensation between living bodies."},{"name":"The Academy","type":"faction","description":"The institution that trains and licenses practitioners.","significance":"Decides who may practise.","known_connections":[],"aliases":[],"first_appearance_quote":"The Academy had refused her twice."}]

Passage:
Helena had not known vivimancy could transfer skill as well as suffering. That was what Morrough had done — taken ten years of a cellist's muscle memory and pressed it into her hands overnight. Vivimantic transference of ability was considered experimental even within the Academy.

Correct output:
[{"name":"Vivimancy","type":"concept","description":"A magical discipline that moves pain, memory, sensation, or learned physical skill between living bodies. Practitioners are trained specialists; more experimental applications include the transference of ability.","significance":"The regime's primary interrogation method.","known_connections":["Doctor Stroud (practitioner)","Morrough (practitioner)"],"aliases":["vivimancer","vivimancers","vivimantic"],"first_appearance_quote":"Vivimancy — the art of moving pain, memory, or sensation between living bodies."}]

Key points shown above:
- description is a fresh synthesis — not the old text with a sentence appended.
- The Academy is mentioned, but nothing new is said about it, so it is not returned.
- significance is unchanged: a new use does not alter its role in the story.
- known_connections extended with new entries; no duplicates.
- aliases extended with "vivimantic" found in this passage.
- first_appearance_quote preserved exactly.
---

Return ONLY a valid JSON array (no markdown, no code fences) containing only the entries that changed:
[
  {
    "name": "...",
    "type": "place or faction or concept or object or species",
    "description": "...",
    "significance": "...",
    "known_connections": ["Name (relationship) — one entry per named entity"],
    "aliases": ["..."],
    "first_appearance_quote": "..."
  }
]

Existing entries to check:
{{entries}}

Passage:
---
{{text}}
---
]]

-- Create a new codex entry from a highlighted term.
-- Returns: entry table or nil, err, usage
function GeminiClient:createCodexEntry(page_text, name, prompt_template)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set. Please configure it in the plugin settings."
    end
    local tmpl   = prompt_template or GeminiClient.DEFAULT_CODEX_CREATE_PROMPT
    local prompt = sub(tmpl, "{{name}}", name)
    prompt       = sub(prompt, "{{text}}", page_text)
    local text, err, usage = self:_post(prompt, 0.2, 4096)
    if not text then return nil, err end
    local entry, _, jerr = json.decode(text)
    if not entry then
        return nil, "The AI returned invalid JSON: " .. tostring(jerr) .. "\nRaw: " .. text:sub(1, 200)
    end
    if type(entry) ~= "table" or type(entry.name) ~= "string" then
        return nil, "Expected a JSON object with a name field"
    end
    return entry, nil, usage
end

-- Enrich a batch of existing codex entries against a page passage.
-- Returns: array of updated entries (only those found in the passage), nil, usage
-- or nil, err
function GeminiClient:enrichCodexEntries(page_text, entries, prompt_template)
    if not self.api_key or self.api_key == "" then
        return nil, "API key is not set. Please configure it in the plugin settings."
    end
    if not entries or #entries == 0 then return {}, nil end
    local tmpl   = prompt_template or GeminiClient.DEFAULT_CODEX_UPDATE_PROMPT
    local prompt = sub(tmpl, "{{entries}}", encodeCodexEntries(entries))
    prompt       = sub(prompt, "{{text}}", page_text)
    local text, err, usage = self:_post(prompt, 0.2, 8192)
    if not text then return nil, err end
    local result, _, jerr = json.decode(text)
    if not result then
        return nil, "The AI returned invalid JSON: " .. tostring(jerr) .. "\nRaw: " .. text:sub(1, 200)
    end
    if type(result) ~= "table" then
        return nil, "Expected a JSON array, got: " .. type(result)
    end
    return UtilsShared.sanitizeRecords(result, CODEX_SCHEMA), nil, usage
end

-- Fetch model metadata from the Gemini models endpoint
function GeminiClient:fetchModelInfo()
    local url = API_MODELS_BASE .. self.model .. "?key=" .. self.api_key
    local ok, status, raw = httpsRequest({
        url     = url,
        method  = "GET",
        headers = { ["Content-Type"] = "application/json" },
    })
    if not ok then
        return nil, "Network error: " .. tostring(status)
    end
    local parsed = json.decode(raw)
    if not parsed then
        return nil, "Failed to parse response"
    end
    if status ~= 200 then
        local detail = parsed.error and parsed.error.message or raw:sub(1, 200)
        return nil, "API error (HTTP " .. tostring(status) .. "): " .. detail
    end
    return parsed, nil
end

-- Image models for portraits and codex pictures; the first is the default.
GeminiClient.IMAGE_MODELS = {
    { id = "gemini-nano-banana-3",         name = "Gemini Nano Banana 3" },
    { id = "gemini-3.1-flash-lite-image",  name = "Gemini 3.1 Flash Lite Image" },
}

-- The saved model if it is still offered, else the default (Google retired the Imagen models).
function GeminiClient.imageModel(saved)
    for _, m in ipairs(GeminiClient.IMAGE_MODELS) do if m.id == saved then return m end end
    return GeminiClient.IMAGE_MODELS[1]
end

-- One square picture. Returns { url, headers, body }.
function GeminiClient.buildImageRequest(prompt, model_id, api_key)
    return {
        url     = "https://generativelanguage.googleapis.com/v1beta/interactions",
        headers = {
            ["Content-Type"]   = "application/json",
            ["x-goog-api-key"] = api_key,
            ["Api-Revision"]   = "2026-05-20",
        },
        body    = json.encode({
            model           = model_id,
            input           = { { type = "text", text = prompt } },
            response_format = { type = "image", mime_type = "image/png", aspect_ratio = "1:1", image_size = "1K" },
            store           = false,
        }),
    }
end

-- Returns the base64 picture, or nil and a message for the reader.
function GeminiClient.parseImageResponse(raw)
    local ok, parsed = pcall(json.decode, raw or "")
    if not ok or type(parsed) ~= "table" then
        return nil, "unreadable response: " .. tostring(raw or ""):sub(1, 200)
    end
    if parsed.error then
        return nil, type(parsed.error) == "table" and parsed.error.message or tostring(parsed.error)
    end
    local said = {}
    for _, step in ipairs(type(parsed.steps) == "table" and parsed.steps or {}) do
        if step.type == "model_output" then
            for _, part in ipairs(type(step.content) == "table" and step.content or {}) do
                if part.type == "image" and type(part.data) == "string" and part.data ~= "" then return part.data end
                if part.type == "text" and type(part.text) == "string" then table.insert(said, part.text) end
            end
        end
    end
    -- a refusal comes back as words, or as nothing but a status
    local reason = #said > 0 and table.concat(said, " "):sub(1, 300) or "status " .. tostring(parsed.status)
    return nil, "no picture was made (" .. reason .. ")"
end

return GeminiClient
