-- utils_character.lua
-- Pure utility functions for character data: duplicate detection and display formatting.
-- No I/O, no UI, no shared state. Safe to require from any module.

local UtilsNotes  = require("utils_notes")
local UtilsShared = require("utils_shared")

local UtilsCharacter = {}

-- "p.126: Was found unconscious" (page numbers are dropped when the book is repaginated)
local function eventText(e) return (e.page and "p." .. e.page .. ": " or "") .. e.text end

-- The view of a character record that goes into a prompt.
-- with_notes: include the hidden notes, recent events and page count (extraction only)
function UtilsCharacter.promptProfile(c, with_notes)
    local p = {
        name = c.name, aliases = c.aliases, identity_tags = c.identity_tags,
        occupation = c.occupation, first_appearance_quote = c.first_appearance_quote,
        physical_description = c.physical_description, personality = c.personality,
        background = c.background, defining_moments = c.defining_moments,
        role = c.role, relationships = c.relationships,
    }
    if with_notes then
        p.pages_seen = #(c.seen_pages or {})
        p.notes      = UtilsNotes.forPrompt(c.obs_notes)
        p.recent_events = {}
        for i, e in ipairs(c.recent_events or {}) do p.recent_events[i] = eventText(e) end
    end
    return p
end

-- Find a character in a list by name or alias match.
-- Exact matches are tried first across the whole list; partial (bidirectional substring)
-- matches are the fallback. This prevents a shared surname alias (e.g. "Ferron" for
-- Kaine Ferron) from matching before the full-name character (Atreus Ferron).
-- target_lower must already be lowercased.
function UtilsCharacter.findByPartialName(characters, target_lower)
    for _, c in ipairs(characters) do
        if (c.name or ""):lower() == target_lower then return c end
        for _, alias in ipairs(c.aliases or {}) do
            if alias:lower() == target_lower then return c end
        end
    end
    for _, c in ipairs(characters) do
        local cname = (c.name or ""):lower()
        if cname:find(target_lower, 1, true) or target_lower:find(cname, 1, true) then
            return c
        end
        for _, alias in ipairs(c.aliases or {}) do
            local al = alias:lower()
            if al:find(target_lower, 1, true) or target_lower:find(al, 1, true) then
                return c
            end
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Duplicate detection
-- ---------------------------------------------------------------------------

-- Order-independent key for a pair of names, used to look up pairs the user
-- has marked as distinct ("Add as new" / "Keep separate").
function UtilsCharacter.pairKey(a, b)
    a, b = (a or ""):lower(), (b or ""):lower()
    if b < a then a, b = b, a end
    return a .. "\n" .. b
end

function UtilsCharacter.levenshtein(a, b)
    a, b = a:lower(), b:lower()
    local la, lb = #a, #b
    if la == 0 then return lb end
    if lb == 0 then return la end
    local prev = {}
    for j = 0, lb do prev[j] = j end
    for i = 1, la do
        local curr = { [0] = i }
        for j = 1, lb do
            local cost = (a:sub(i, i) == b:sub(j, j)) and 0 or 1
            curr[j] = math.min(curr[j-1] + 1, prev[j] + 1, prev[j-1] + cost)
        end
        prev = curr
    end
    return prev[lb]
end

-- Locative/patronymic particles: everything after one of these in a name is a
-- place or ancestor reference, not a personal name ("Burnet di Corte",
-- "Garin of Lower Corte", "Devin d'Asoli bar Garin").
local NAME_PARTICLES = {
    ["of"] = true, ["the"] = true, ["from"] = true,
    ["di"] = true, ["de"] = true, ["del"] = true, ["della"] = true,
    ["da"] = true, ["du"] = true, ["la"] = true, ["le"] = true,
    ["van"] = true, ["von"] = true, ["der"] = true, ["den"] = true,
    ["bar"] = true, ["ben"] = true, ["ibn"] = true,
}

-- Honorifics, ranks and kinship/clerical titles. These are not part of a
-- personal name: "Duke Carl" and "Duke John" share only a rank, so the title
-- must not count as a shared name word. They still let "Doctor Bob" match
-- "Bob Hammond" once the title is peeled off.
local TITLES = {}
for t in ([[doctor dr mr mrs ms miss mister madam madame sir ser dame lord lady
    duke duchess count countess baron baroness earl marquis marchioness viscount
    king queen prince princess emperor empress tsar sultan emir
    captain capt commander general colonel major lieutenant sergeant corporal
    admiral marshal chief inspector detective officer constable judge magistrate
    professor prof reverend rev father mother brother sister uncle aunt
    master mistress saint st elder abbot abbess bishop archbishop cardinal pope
    priest chancellor warden don]]):gmatch("%S+") do
    TITLES[t] = true
end

-- Word tokens of a lowercased name, up to (not including) the first particle,
-- with honorifics removed. An apostrophe contraction ("d'Astibar", ASCII or
-- typographic) is a particle fused to its locative surname — it stops the scan
-- the same way "di" would. Trailing periods ("Dr.") are ignored.
local function coreWords(low)
    local words = {}
    for w in low:gmatch("%S+") do
        w = w:gsub("%.+$", "")
        if NAME_PARTICLES[w] or w:match("^%a'") or w:match("^%a\226\128\153") then break end
        if w ~= "" then table.insert(words, w) end
    end
    -- Only LEADING titles are honorifics, and a name's last word is never
    -- stripped: "Jack Bishop" keeps "bishop", a lone "Bishop" stays "bishop".
    local first = 1
    while first < #words and TITLES[words[first]] do first = first + 1 end
    local core = {}
    for i = first, #words do table.insert(core, words[i]) end
    return core
end

-- Word tokens of ≥4 chars from coreWords, as a set.
local function significantWords(low)
    local words = {}
    for _, w in ipairs(coreWords(low)) do
        if #w >= 4 then words[w] = true end
    end
    return words
end

-- Name with leading honorifics removed, other words (and particles) kept.
local function stripLeadingTitles(low)
    local toks = {}
    for w in low:gmatch("%S+") do table.insert(toks, w) end
    local first = 1
    while first < #toks and TITLES[(toks[first]:gsub("%.+$", ""))] do first = first + 1 end
    return table.concat(toks, " ", first)
end

-- True when every core word of the shorter name appears in the longer one
-- ("bob" ⊂ "bob hammond"), allowing short given names that the ≥4-char
-- shared-word rule misses. Every word of the shorter core must be ≥3 chars.
local function coreWordsContained(a_low, b_low)
    local wa, wb = coreWords(a_low), coreWords(b_low)
    if #wa == 0 or #wb == 0 then return false end
    if #wa > #wb then wa, wb = wb, wa end
    local set = {}
    for _, w in ipairs(wb) do set[w] = true end
    for _, w in ipairs(wa) do
        if #w < 3 or not set[w] then return false end
    end
    return true
end

-- True when both names have a given name and a surname and the given names clearly
-- differ: "Bessie Weasel" and "Angie Weasel" are relatives, not one person.
local function haveDifferentGivenNames(a_low, b_low)
    local wa, wb = coreWords(a_low), coreWords(b_low)
    if #wa < 2 or #wb < 2 or coreWordsContained(a_low, b_low) then return false end
    return UtilsCharacter.levenshtein(wa[1], wb[1]) > 2
end

-- Returns true when two already-lowercased names share a personal-name word
-- token of ≥4 chars. "Kaine Ferron" / "Ferron" → true (shared word), but
-- "Kaine Ferron" / "Atreus Ferron" → false (different given names).
-- "Temper" / "Temperance" → false. "Burnet di Corte" / "Garin of Lower Corte"
-- and "Catriana d'Astibar" / "Tomasso d'Astibar bar Sandre" → false: the
-- shared word is locative, and two characters sharing a home region are not
-- duplicates.
local function sharesSignificantWord(a_low, b_low)
    if haveDifferentGivenNames(a_low, b_low) then return false end
    local wa = significantWords(a_low)
    for w in pairs(significantWords(b_low)) do
        if wa[w] then return true end
    end
    return false
end

-- Placeholder convention for characters encountered before their name is known
-- (see DEFAULT_UNNAMED_MATCH_PROMPT in gemini_client.lua), e.g. "Unnamed Girl",
-- "Unnamed Soldier".
function UtilsCharacter.isUnnamedPlaceholder(low)
    return low:match("^unnamed%f[%A]") ~= nil
end

-- Drop aliases that describe rather than name someone ("the old Duke", "the bright
-- twin"). "the Hound" stays: everything after the article is capitalised.
function UtilsCharacter.dropDescriptiveAliases(aliases)
    local result = {}
    for _, alias in ipairs(aliases) do
        local descriptive = false
        for word in (alias:match("^[Tt]he%s+(.+)$") or ""):gmatch("%S+") do
            if word:match("^%l") and word ~= "of" and word ~= "the" then descriptive = true end
        end
        if not descriptive then table.insert(result, alias) end
    end
    return result
end

local ROLE_RANK = { minor = 1, supporting = 2, antagonist = 3, protagonist = 3 }

-- A role may be promoted or corrected sideways, never demoted.
function UtilsCharacter.mergeRole(current, incoming)
    local rank = ROLE_RANK[(incoming or ""):lower()]
    if not rank or (ROLE_RANK[(current or ""):lower()] or 0) > rank then return current or incoming end
    return incoming
end

-- Apply one cleaned profile to its record, in place. Cleanup output is authoritative:
-- lists replace the saved ones (a union would resurrect the duplicates it just merged)
-- and personality may come back empty when nothing in it was a real trait. A promoted
-- name keeps the old one as an alias.
function UtilsCharacter.applyCleanup(record, cleaned)
    local old_name = record.name
    if type(cleaned.aliases) == "table" then record.aliases = cleaned.aliases end
    if type(cleaned.name) == "string" and cleaned.name ~= "" and cleaned.name ~= old_name then
        local aliases = { old_name }
        for _, a in ipairs(record.aliases or {}) do
            if a ~= "" and a ~= cleaned.name and a ~= old_name then table.insert(aliases, a) end
        end
        record.name, record.aliases = cleaned.name, aliases
    end
    UtilsShared.overlayFields(record, cleaned, { physical_description = "string", background = "string" })
    if not record.role_chosen then record.role = UtilsCharacter.mergeRole(record.role, cleaned.role) end
    if type(cleaned.personality) == "string" then record.personality = cleaned.personality end
    for _, field in ipairs({ "relationships", "identity_tags" }) do
        if type(cleaned[field]) == "table" then record[field] = cleaned[field] end
    end
    if type(cleaned.defining_moments) == "table" and #cleaned.defining_moments > 0 then
        record.defining_moments = cleaned.defining_moments
    end
    record.needs_cleanup, record.tag_misses, record.background_misses = nil, nil, nil
end

-- Apply a batch cleanup response to the loaded records, in place. A profile is matched
-- by name, or by alias when cleanup promoted a fuller name. Returns true if any matched.
function UtilsCharacter.applyCleanupBatch(records, cleaned)
    local index   = UtilsShared.indexByName(records)
    local changed = false
    for _, profile in ipairs(cleaned) do
        local record = type(profile) == "table" and type(profile.name) == "string"
            and records[index[profile.name:lower()]]
        if record then
            UtilsCharacter.applyCleanup(record, profile)
            changed = true
        end
    end
    return changed
end

-- Name plus what identifies the character, for telling Gemini who is known without
-- sending the whole profile: "Mary Vane (Steward; House Vane)".
function UtilsCharacter.nameWithIdentity(c)
    local parts = {}
    if c.occupation and c.occupation ~= "" then table.insert(parts, c.occupation) end
    for i, tag in ipairs(c.identity_tags or {}) do
        if i <= 3 then table.insert(parts, tag) end
    end
    if #parts == 0 then return c.name end
    return c.name .. " (" .. table.concat(parts, "; ") .. ")"
end

local ABBREVIATIONS = {}
for a in ("dr mr mrs ms st prof capt sgt lt jr sr col gen maj cmdr adm rev hon fr mt mme mlle messrs"):gmatch("%a+") do ABBREVIATIONS[a] = true end

-- Split text into sentences. "Dr. Smith" and "J. Smith" do not end one.
local function splitSentences(text)
    local sentences, open = {}, ""
    text = text:gsub("([%.!?]);%s*", "%1 ")   -- merging two texts leaves ".;" between them
    for piece in (text .. " "):gmatch("(.-[%.!?][\"')]*)%s+") do
        open = open == "" and piece or open .. " " .. piece
        local word = piece:match("(%a+)%.$")
        if not word or (#word > 1 and not ABBREVIATIONS[word:lower()]) then
            table.insert(sentences, open)
            open = ""
        end
    end
    local tail = (open .. " " .. (text .. " "):gsub(".*[%.!?][\"')]*%s", "")):gsub("^%s+", ""):gsub("%s+$", "")
    if tail:find("%w") then table.insert(sentences, tail) end
    return sentences
end

-- What is left of a "currently ..." sentence once that statement is taken out, or nil.
local function withoutCurrently(sentence)
    local at, stop = sentence:lower():find("%f[%a]currently%f[%A]%s*")
    if not at then return sentence end
    local function wordCount(s) return select(2, s:gsub("%S+", "")) end
    local before, after = sentence:sub(1, at - 1), sentence:sub(stop + 1)
    -- "is currently the heir" is a status, not a passing situation
    if before:find("%f[%a][iwa]%a+ $") and after:find("^[Tt]he%s") or after:find("^an?%s") and before ~= "" then
        return before .. after
    end
    if not before:find("%w") then
        -- "Currently a captain, she was raised by her aunt."
        local rest = after:match("^[^,]+,%s*(.+)$")
        return rest and wordCount(rest) >= 4 and rest:sub(1, 1):upper() .. rest:sub(2) or nil
    end
    -- cut at the last place before "currently" where a new clause starts
    for _, boundary in ipairs({ ";", ",?%s+who%f[%A]", ",?%s+but%f[%A]", ",?%s+and%f[%A]", "," }) do
        local lead, clause = before:match("^(.*%w[%)\"']?)" .. boundary .. "(.*)$")
        if lead and wordCount(clause) <= 3 and wordCount(lead) >= 4 then return lead .. "." end
    end
    return nil
end

-- Remove "currently ..." statements from a background. They go stale unnoticed, and the
-- last-seen line already says what somebody was doing.
function UtilsCharacter.dropPassingSituations(background)
    local kept = {}
    for _, sentence in ipairs(splitSentences(background)) do
        local rest = withoutCurrently(sentence)
        if rest then table.insert(kept, rest) end
    end
    return table.concat(kept, " ")
end

-- A model sometimes gives one person's text to somebody else in the same response. Text
-- given to two people is trusted for neither: it is blanked, and blanks never erase saved text.
-- savedFor(name) returns the saved record; somebody with nothing saved keeps what they got.
function UtilsCharacter.dropCopiedText(characters, savedFor)
    for _, field in ipairs({ "personality", "physical_description", "background" }) do
        local uses = {}
        for _, c in ipairs(characters) do
            local text = c[field]
            if text and text ~= "" then uses[text] = (uses[text] or 0) + 1 end
        end
        for _, c in ipairs(characters) do
            local saved = (uses[c[field]] or 0) > 1 and savedFor(c.name)
            if saved and (saved[field] or "") ~= "" then c[field] = "" end
        end
    end
end

-- The first `max` sentences of a text.
function UtilsCharacter.capSentences(text, max)
    local sentences = splitSentences(text)
    if #sentences <= max then return text end
    return table.concat(sentences, " ", 1, max)
end

local KEPT_SHARE = 0.5   -- a sentence survives when the new text has half its details

-- "She is waiting for work", "He is held in the tower": an update may end these.
local function isOngoing(sentence)
    local low = sentence:lower()
    for _, verb in ipairs({ "is", "are" }) do
        for word in low:gmatch("%f[%a]" .. verb .. "%f[%A]%s+(%a+)") do
            if word:find("ing$") or word == "held" or word == "imprisoned" or word == "still" or word == "now" then return true end
        end
    end
    return false
end

-- Keep one update from silently losing history: a saved sentence whose details are mostly
-- gone from the new text is put back where it stood. When the next update leaves it out
-- as well, it goes; so a correction or a rewording costs one page, not a permanent echo.
-- misses: set of the sentences put back last time
-- Returns the text and the new set (nil when empty).
function UtilsCharacter.guardBackground(saved, new, misses)
    local text, restored = splitSentences(new), {}
    for i, sentence in ipairs(splitSentences(saved or "")) do
        if not isOngoing(sentence) and not (misses and misses[sentence])
            and UtilsNotes.coverage(sentence, new) < KEPT_SHARE then
            table.insert(text, math.min(i, #text + 1), sentence)
            restored[sentence] = true
        end
    end
    return table.concat(text, " "), next(restored) and restored or nil
end

-- Identity tags after an update. A tag the update leaves out goes only when the next
-- update leaves it out too: one page often shows just one side of a person.
-- misses: set of lowercased tags the previous update left out
-- Returns the new list and the new set (nil when empty).
local function plainQuotes(text) return (text:gsub("\226\128\153", "'")) end
function UtilsCharacter.mergeTags(saved, new, misses)
    if type(new) ~= "table" or #new == 0 then return saved, misses end
    local tags, missed = {}, {}
    for _, tag in ipairs(new) do table.insert(tags, tag) end
    local function isCovered(tag)
        for _, t in ipairs(new) do if UtilsNotes.coverage(plainQuotes(tag), plainQuotes(t)) == 1 then return true end end
        return false
    end
    for _, tag in ipairs(saved or {}) do
        local low = tag:lower()
        if not isCovered(tag) and not (misses and misses[low]) then
            table.insert(tags, tag)
            missed[low] = true
        end
    end
    return tags, next(missed) and missed or nil
end

local MAX_EVENTS = 8

-- Add what somebody did on a page to their recent events, kept in page order (pages can
-- arrive late). One event per page; the oldest drop off.
function UtilsCharacter.addEvent(events, text, page)
    text = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if not text:find("%w") then return events end
    events = UtilsCharacter.unionEvents(events, page and { { text = text, page = page } })
    if not page then   -- no number to sort by, but it has only just happened
        events = events or {}
        table.insert(events, { text = text })
        if #events > MAX_EVENTS then table.remove(events, 1) end
    end
    return events
end

-- Combine two event lists; for the same page the second list wins.
function UtilsCharacter.unionEvents(a, b)
    local list, by_page = {}, {}
    for _, events in ipairs({ a or {}, b or {} }) do
        for _, e in ipairs(events) do
            local at = e.page and by_page[e.page]
            if at then list[at] = e
            else
                table.insert(list, e)
                if e.page then by_page[e.page] = #list end
            end
        end
    end
    -- insertion sort: stable, and an event whose page is unknown stays the oldest
    for i = 2, #list do
        local e, j = list[i], i - 1
        while j > 0 and (list[j].page or 0) > (e.page or 0) do list[j + 1], j = list[j], j - 1 end
        list[j + 1] = e
    end
    while #list > MAX_EVENTS do table.remove(list, 1) end
    return #list > 0 and list or nil
end

-- "Last seen p.126: Was found unconscious", or nil when no event is recorded.
function UtilsCharacter.lastSeenText(c)
    local e = c.recent_events and c.recent_events[#c.recent_events]
    if not e then return nil end
    return "Last seen" .. (e.page and " p." .. e.page or "") .. ": " .. e.text
end

local LEAD_MIN_PAGES  = 30     -- recorded pages of the book before anyone is called the lead
local MANY_PAGES      = 15     -- a character on this many pages is clearly not incidental
local LEAD_SHARE      = 0.5    -- of all recorded pages: a lead by that alone
local CO_LEAD_SHARE   = 0.25   -- a book with several leads: this share of all pages ...
local CO_LEAD_OF_MOST = 0.6    -- ... and this share of the most-seen character's pages

-- Set roles that page counts settle: who the book follows, and that nobody seen often
-- stays "minor". Early pages can mislead (a prologue, a first chapter's cast), so a
-- "protagonist" given here (role_counted) is worked out afresh each time. A role from the
-- model is never lowered; an antagonist or a role the reader chose is left alone.
local RAISABLE = { [""] = true, unknown = true, minor = true, supporting = true }
function UtilsCharacter.settleRoles(characters)
    local pages, total, most = {}, 0, 0
    for _, c in ipairs(characters) do
        most = math.max(most, #(c.seen_pages or {}))
        for _, p in ipairs(c.seen_pages or {}) do
            if not pages[p] then pages[p], total = true, total + 1 end
        end
    end
    for _, c in ipairs(characters) do
        if c.role_counted and c.role ~= "protagonist" then c.role_counted = nil end
        if (RAISABLE[c.role or ""] or c.role_counted) and not c.role_chosen then
            local n = #(c.seen_pages or {})
            local leads = total >= LEAD_MIN_PAGES and n >= MANY_PAGES and (n >= total * LEAD_SHARE
                or n >= total * CO_LEAD_SHARE and n >= most * CO_LEAD_OF_MOST)
            if leads then c.role, c.role_counted = "protagonist", true
            elseif c.role_counted then c.role, c.role_counted = "supporting", nil
            elseif c.role == "minor" and n >= MANY_PAGES then c.role = "supporting" end
        end
    end
end

-- The role to take from a response. "protagonist" from a single page is a guess, so it
-- counts only for someone already seen often, compared with the most-seen character.
function UtilsCharacter.checkedRole(role, record, characters)
    if role ~= "protagonist" then return role end
    local n, most = #(record.seen_pages or {}), 0
    for _, c in ipairs(characters) do most = math.max(most, #(c.seen_pages or {})) end
    return n >= MANY_PAGES and n >= most * LEAD_SHARE and role or "supporting"
end

-- Split records into "Unnamed ..." placeholders and named characters.
-- Returns: unnamed array, named array
function UtilsCharacter.splitPlaceholders(characters)
    local unnamed, named = {}, {}
    for _, c in ipairs(characters) do
        local is_placeholder = UtilsCharacter.isUnnamedPlaceholder((c.name or ""):lower())
        table.insert(is_placeholder and unnamed or named, c)
    end
    return unnamed, named
end

-- Words that fit many people, so sharing them does not suggest one person.
local COMMON_DETAILS = {}
for w in ([[that this with from have been were their them they about into over under very more most
    other than then when while what which some like also only just being always often appears seems
    look looks looking described wears wearing worn hand hands skin face hair eyes voice body head
    build tall short small large older younger young person woman girl years deep dark pale
    clothes clothing dressed unnamed unknown]]):gmatch("%S+") do
    COMMON_DETAILS[w] = true
end

-- The specific details of a profile as a set of words: looks, personality, occupation,
-- and the first name of each person they are connected to.
local function profileDetails(c)
    local set = {}
    local function add(text)
        for w in (text or ""):lower():gmatch("[%a\128-\255]+") do
            if #w >= 4 and not COMMON_DETAILS[w] then set[(w:gsub("s$", ""))] = true end
        end
    end
    add(c.physical_description); add(c.personality); add(c.occupation)
    for _, entry in ipairs(c.relationships or {}) do add(entry:match("^%s*(%S+)")) end
    return set
end

-- "Unnamed Teens" stands for several people and can never be one named character.
local function isGroupPlaceholder(name)
    local head = name:lower():gsub("%s+with%s.*$", ""):gsub("%s+in%s.*$", ""):gsub("%s+of%s.*$", "")
    return head:find("%sand%s") ~= nil or head:find("[^s]s$") ~= nil or head:find("%f[%a]pair$") ~= nil
        or head:find("men$") ~= nil or head:find("children$") ~= nil or head:find("people$") ~= nil
end

local function isConnectedTo(c, name)
    for _, entry in ipairs(c.relationships or {}) do
        if entry:lower():find(name:lower(), 1, true) == 1 then return true end
    end
    return false
end

local MIN_SHARED_DETAILS = 2

-- Keep only the proposed placeholder matches worth asking the reader about. A model
-- given a list of people tends to pair up whoever is left, so a match also needs at
-- least two details that both profiles have and almost nobody else does.
-- groups: array of { keep, absorb, reason }; returns the same shape.
function UtilsCharacter.vetUnnamedMatches(groups, characters, distinct_pairs)
    local unnamed, named = UtilsCharacter.splitPlaceholders(characters)
    local placeholders, by_name, details, holders = {}, {}, {}, {}
    for _, c in ipairs(unnamed) do placeholders[c.name] = c end
    for _, c in ipairs(named)   do by_name[c.name] = c end
    for _, c in ipairs(characters) do
        details[c] = profileDetails(c)
        for w in pairs(details[c]) do holders[w] = (holders[w] or 0) + 1 end
    end
    local function sharesDetails(a, b)
        local shared = 0
        for w in pairs(details[a]) do
            if details[b][w] and holders[w] <= 3 then shared = shared + 1 end
        end
        return shared >= MIN_SHARED_DETAILS
    end

    local vetted = {}
    for _, g in ipairs(type(groups) == "table" and groups or {}) do
        local keep = type(g) == "table" and by_name[g.keep]
        local absorb = {}
        for _, name in ipairs(keep and type(g.absorb) == "table" and g.absorb or {}) do
            local c = placeholders[name]
            if c and not (distinct_pairs or {})[UtilsCharacter.pairKey(name, g.keep)]
                and not isGroupPlaceholder(name)
                and not isConnectedTo(c, g.keep) and not isConnectedTo(keep, name)
                and sharesDetails(c, keep) then
                table.insert(absorb, name)
                placeholders[name] = nil   -- one match per placeholder
            end
        end
        if #absorb > 0 then table.insert(vetted, { keep = g.keep, absorb = absorb, reason = g.reason }) end
    end
    return vetted
end

-- Returns true when two already-lowercased names are similar enough to be duplicates.
-- Both names must be at least 4 characters; exact matches are not considered similar
-- (they are intentional updates, not conflicts).
function UtilsCharacter.namesAreSimilar(a_low, b_low)
    if #a_low < 4 or #b_low < 4 then return false end
    if a_low == b_low then return false end
    -- Two different unnamed placeholders (e.g. "Unnamed Girl" vs "Unnamed Soldier")
    -- are never the same person as far as this fast heuristic is concerned — they
    -- only share the generic "Unnamed" token, which would otherwise always trip
    -- sharesSignificantWord() below and spam a conflict prompt on every new unnamed
    -- character. Mirrors the AI-powered unnamed-match prompt's own rule: "Never
    -- match two unnamed characters together."
    if UtilsCharacter.isUnnamedPlaceholder(a_low) and UtilsCharacter.isUnnamedPlaceholder(b_low) then return false end
    -- Compare with honorifics removed so a shared rank ("Duke Carl"/"Duke John")
    -- is neither close in edit distance nor a shared name word.
    local a_core, b_core = stripLeadingTitles(a_low), stripLeadingTitles(b_low)
    if #a_core >= 4 and #b_core >= 4 and a_core ~= b_core then
        local dist      = UtilsCharacter.levenshtein(a_core, b_core)
        local threshold = math.min(#a_core, #b_core) <= 6 and 1 or 2
        if dist <= threshold then return true end
    end
    return sharesSignificantWord(a_low, b_low) or coreWordsContained(a_low, b_low)
end

-- One-word titles: an alias like "Warden" says what a placeholder is, not who.
local TITLES = {}
for w in ([[warden captain princess prince king queen lord lady sir master mistress doctor
    father mother brother sister uncle aunt priest teacher marshal general]]):gmatch("%S+") do TITLES[w] = true end

-- A response often keeps a placeholder's name and files the newly revealed real name
-- under aliases. Swap the two, so the record is renamed when it is merged. Names that
-- already belong to somebody are left alone: that is for the reader to confirm.
local function promoteRevealedNames(existing, incoming)
    local index = UtilsShared.indexByName(existing)
    for _, c in ipairs(incoming) do
        if UtilsCharacter.isUnnamedPlaceholder((c.name or ""):lower()) then
            for i, alias in ipairs(c.aliases or {}) do
                local low = alias:lower()
                local owner = existing[index[low]]
                if alias:match("^%u") and not alias:find("%s%l") and not TITLES[low]
                    and not UtilsCharacter.isUnnamedPlaceholder(low)
                    and (not owner or owner.name:lower() == c.name:lower()) then
                    c.name, c.aliases[i] = alias, c.name
                    break
                end
            end
        end
    end
end

-- Rewrite incoming characters whose name is a known ALIAS of an existing
-- character (not its canonical name) to use the canonical name, keeping the
-- incoming spelling and the existing aliases as aliases. merge() replaces a
-- record wholesale, so without this an alias hit would rename the character
-- to the alias and drop its aliases. Mutates and returns `incoming`.
function UtilsCharacter.canonicalizeAliasHits(existing, incoming)
    promoteRevealedNames(existing, incoming)
    local by_name, by_alias = {}, {}
    for _, ex_c in ipairs(existing) do
        by_name[(ex_c.name or ""):lower()] = true
        for _, al in ipairs(ex_c.aliases or {}) do
            if al ~= "" and not by_alias[al:lower()] then by_alias[al:lower()] = ex_c end
        end
    end
    for _, c in ipairs(incoming) do
        local low = (c.name or ""):lower()
        local ex_c = by_alias[low]
        -- A real name found on a placeholder is kept, so the merge renames the placeholder
        local reveals_name = ex_c and UtilsCharacter.isUnnamedPlaceholder((ex_c.name or ""):lower())
            and not UtilsCharacter.isUnnamedPlaceholder(low) and not TITLES[low]
        if ex_c and not by_name[low] and not reveals_name then
            local aliases, seen = {}, {}
            local function add(a)
                if a and a ~= "" and a:lower() ~= (ex_c.name or ""):lower() and not seen[a:lower()] then
                    seen[a:lower()] = true
                    table.insert(aliases, a)
                end
            end
            for _, a in ipairs(ex_c.aliases or {}) do add(a) end
            for _, a in ipairs(c.aliases or {}) do add(a) end
            add(c.name)
            c.name    = ex_c.name
            c.aliases = aliases
        end
    end
    return incoming
end

-- Compare incoming (new) characters against an existing list; return conflict pairs.
-- Exact name matches are intentional updates handled by merge() — skip them here.
-- distinct_pairs (optional): set of pairKey() strings the user has marked as
-- different people; matching pairs are never reported again.
function UtilsCharacter.findIncomingConflicts(existing, incoming, distinct_pairs)
    distinct_pairs = distinct_pairs or {}
    -- Every existing name AND alias: an incoming name that already identifies a
    -- tracked character is an update (merge() resolves it by name/alias), never a
    -- conflict. Without this, "Duke John" keeps prompting against the similar
    -- "Duke Carl" on every page even though "Duke John" is already tracked, and a
    -- name the user already confirmed as an alias keeps re-prompting.
    local known = {}
    for _, ex_c in ipairs(existing) do
        known[(ex_c.name or ""):lower()] = true
        for _, al in ipairs(ex_c.aliases or {}) do
            if al ~= "" then known[al:lower()] = true end
        end
    end
    local conflicts = {}
    for _, new_c in ipairs(incoming) do
        local new_low = (new_c.name or ""):lower()
        if not known[new_low] then
        for _, ex_c in ipairs(existing) do
            local ex_low = (ex_c.name or ""):lower()
            if UtilsCharacter.namesAreSimilar(new_low, ex_low)
                and not distinct_pairs[UtilsCharacter.pairKey(new_low, ex_low)] then
                table.insert(conflicts, { new_char = new_c, existing_char = ex_c })
                break
            end
        end
        end
    end
    return conflicts
end

-- Collapse near-duplicate names within a single incoming batch before DB insertion.
-- Merges the second into the first (fills in missing fields), returns deduped list.
-- distinct_pairs (optional): set of pairKey() strings; those pairs are never collapsed.
-- known_names: optional set of lowercase names already in the DB. Two of those are
-- separate people however alike their names are, e.g. relatives sharing a surname.
function UtilsCharacter.deduplicateIncoming(chars, distinct_pairs, known_names)
    if #chars < 2 then return chars end
    distinct_pairs = distinct_pairs or {}
    known_names    = known_names or {}
    local removed = {}
    for i = 1, #chars do
        if not removed[i] then
            local a     = chars[i]
            local a_low = (a.name or ""):lower()
            for j = i + 1, #chars do
                if not removed[j] then
                    local b     = chars[j]
                    local b_low = (b.name or ""):lower()
                    if UtilsCharacter.namesAreSimilar(a_low, b_low)
                        and not (known_names[a_low] and known_names[b_low])
                        and not distinct_pairs[UtilsCharacter.pairKey(a_low, b_low)] then
                        if (a.role == nil or a.role == "") and b.role and b.role ~= "" then
                            a.role = b.role
                        end
                        if (a.physical_description == nil or a.physical_description == "")
                            and b.physical_description and b.physical_description ~= "" then
                            a.physical_description = b.physical_description
                        end
                        if (a.personality == nil or a.personality == "")
                            and b.personality and b.personality ~= "" then
                            a.personality = b.personality
                        end
                        if (a.event or "") == "" then a.event = b.event end
                        -- Keep the dropped name as an alias so the collapse is
                        -- never silently lossy — it still underlines and still
                        -- matches on later extractions.
                        if b.name and b.name ~= "" and b.name ~= a.name then
                            a.aliases = a.aliases or {}
                            local present = false
                            for _, al in ipairs(a.aliases) do
                                if al == b.name then present = true; break end
                            end
                            if not present then table.insert(a.aliases, b.name) end
                        end
                        removed[j] = true
                    end
                end
            end
        end
    end
    local result = {}
    for i, c in ipairs(chars) do
        if not removed[i] then table.insert(result, c) end
    end
    return result
end

-- Check within an existing DB list for near-duplicate pairs.
-- Used by checkAndWarnDuplicates before manual extraction actions.
-- distinct_pairs (optional): set of pairKey() strings; those pairs are never reported.
function UtilsCharacter.findDuplicatePairs(characters, distinct_pairs)
    distinct_pairs = distinct_pairs or {}
    local pairs_found = {}
    for i = 1, #characters do
        for j = i + 1, #characters do
            local a_low = (characters[i].name or ""):lower()
            local b_low = (characters[j].name or ""):lower()
            if UtilsCharacter.namesAreSimilar(a_low, b_low)
                and not distinct_pairs[UtilsCharacter.pairKey(a_low, b_low)] then
                table.insert(pairs_found, { characters[i].name or "", characters[j].name or "" })
            end
        end
    end
    return pairs_found
end

-- ---------------------------------------------------------------------------
-- Character display formatting
-- ---------------------------------------------------------------------------

-- Returns a plain-text multi-line string for TextViewer display.
function UtilsCharacter.formatText(c)
    local lines = {}

    table.insert(lines, "NAME")
    table.insert(lines, c.name or "Unknown")

    if c.aliases and #c.aliases > 0 then
        table.insert(lines, "")
        table.insert(lines, "ALIASES")
        table.insert(lines, table.concat(c.aliases, ", "))
    end

    if c.role and c.role ~= "" then
        table.insert(lines, "")
        table.insert(lines, "ROLE")
        table.insert(lines, c.role)
    end

    if c.occupation and c.occupation ~= "" then
        table.insert(lines, "")
        table.insert(lines, "OCCUPATION")
        table.insert(lines, c.occupation)
    end

    if c.identity_tags and #c.identity_tags > 0 then
        table.insert(lines, "")
        table.insert(lines, "IDENTITY")
        table.insert(lines, table.concat(c.identity_tags, ", "))
    end

    if c.background and c.background ~= "" then
        table.insert(lines, "")
        table.insert(lines, "BACKGROUND")
        table.insert(lines, c.background)
    end

    local last_seen = UtilsCharacter.lastSeenText(c)
    if last_seen then
        table.insert(lines, "")
        table.insert(lines, last_seen)
    end

    if c.defining_moments and #c.defining_moments > 0 then
        table.insert(lines, "")
        table.insert(lines, "DEFINING MOMENTS")
        for _, m in ipairs(c.defining_moments) do
            table.insert(lines, "• " .. m)
        end
    end

    if c.physical_description and c.physical_description ~= "" then
        table.insert(lines, "")
        table.insert(lines, "APPEARANCE")
        table.insert(lines, c.physical_description)
    end

    if c.personality and c.personality ~= "" then
        table.insert(lines, "")
        table.insert(lines, "PERSONALITY")
        table.insert(lines, c.personality)
    end

    if c.relationships and #c.relationships > 0 then
        table.insert(lines, "")
        table.insert(lines, "RELATIONSHIPS")
        table.insert(lines, table.concat(c.relationships, "\n"))
    end

    if c.first_appearance_quote and c.first_appearance_quote ~= "" then
        table.insert(lines, "")
        local seen_label = "FIRST SEEN"
        if c.first_seen_page then
            seen_label = seen_label .. " (page " .. c.first_seen_page .. ")"
        end
        table.insert(lines, seen_label)
        table.insert(lines, '"' .. c.first_appearance_quote .. '"')
    end

    if c.user_notes and c.user_notes ~= "" then
        table.insert(lines, "")
        table.insert(lines, "NOTES")
        table.insert(lines, c.user_notes)
    end

    local display_page = c.last_seen_page or c.source_page
    if display_page then
        table.insert(lines, "")
        table.insert(lines, "LAST UPDATED")
        table.insert(lines, "Page " .. display_page)
    end

    return table.concat(lines, "\n")
end

-- Linkifies plain text: wraps known entity names in <a href> tags.
-- specs: array of {name, scheme, target}, sorted longest-first by caller.
-- esc_fn: HTML escaper applied to both href targets and display text.
local function linkifyText(text, specs, esc_fn)
    if not text or text == "" or not specs or #specs == 0 then
        return esc_fn(text or "")
    end
    local segments = {{ text = text, linked = false }}
    for _, spec in ipairs(specs) do
        if #spec.name >= 3 then
            local name_lower = spec.name:lower()
            local new_segs = {}
            for _, seg in ipairs(segments) do
                if seg.linked then
                    new_segs[#new_segs+1] = seg
                else
                    local s       = seg.text
                    local s_lower = s:lower()
                    local pos, emit = 1, 1
                    while true do
                        local si, ei = s_lower:find(name_lower, pos, true)
                        if not si then
                            if emit <= #s then
                                new_segs[#new_segs+1] = { text = s:sub(emit), linked = false }
                            end
                            break
                        end
                        local before = si > 1  and s:sub(si-1, si-1) or " "
                        local after  = ei < #s and s:sub(ei+1, ei+1) or " "
                        if not before:match("[%a%d_%-]") and not after:match("[%a%d_%-]") then
                            if si > emit then
                                new_segs[#new_segs+1] = { text = s:sub(emit, si-1), linked = false }
                            end
                            new_segs[#new_segs+1] = {
                                text   = s:sub(si, ei),
                                linked = true,
                                scheme = spec.scheme,
                                target = spec.target,
                            }
                            pos = ei + 1; emit = ei + 1
                        else
                            pos = si + 1
                        end
                    end
                end
            end
            segments = new_segs
        end
    end
    local parts = {}
    for _, seg in ipairs(segments) do
        if seg.linked then
            parts[#parts+1] = '<a href="' .. seg.scheme .. ':' .. esc_fn(seg.target) .. '">'
                .. esc_fn(seg.text) .. '</a>'
        else
            parts[#parts+1] = esc_fn(seg.text)
        end
    end
    return table.concat(parts)
end

-- Returns (css_string, html_body_string) for ScrollHtmlWidget display.
-- portrait_path — absolute path to portrait image, or nil
-- container_w   — widget container width in pixels
-- opts.link_specs    — array of {name, scheme, target} sorted longest-first; wraps names in links
-- opts.codex_entries — array of {name, type} for an inline "Codex" section
function UtilsCharacter.formatHTML(char, portrait_path, container_w, opts)
    opts = opts or {}
    local link_specs    = opts.link_specs    or {}
    local codex_entries = opts.codex_entries or {}

    local function esc(s)
        s = tostring(s or "")
        s = s:gsub("&",  "&amp;")
        s = s:gsub("<",  "&lt;")
        s = s:gsub(">",  "&gt;")
        s = s:gsub('"',  "&quot;")
        return s
    end

    local function linkify(text)
        return linkifyText(text, link_specs, esc)
    end

    local css = table.concat({
        "@page{margin:0;}",
        "html,body{margin:0;padding:0;}",
        "body{font-family:Georgia,serif;padding:12px 14px;background:#fff;color:#111;line-height:1.3;}",
        "table{border-collapse:collapse;border-spacing:0;width:100%;}",
        "td{padding:0;vertical-align:top;}",
        "img.portrait{display:block;width:100%;height:auto;border-radius:3px;}",
        "h1{font-size:1.45em;color:#000;margin:0 0 3px;font-weight:bold;}",
        ".role{color:#444;font-style:italic;margin:0;font-size:0.87em;}",
        ".section{margin-top:16px;padding-top:12px;border-top:1px solid #ccc;}",
        ".label{font-size:0.76em;text-transform:uppercase;letter-spacing:.09em;color:#333;font-weight:bold;margin:0 0 5px;}",
        "p{margin:0;font-size:0.87em;text-align:justify;}",
        "ul{margin:4px 0 0 0;padding-left:36px;font-size:0.87em;}",
        "ul li{margin-bottom:3px;}",
        ".quote{border-left:2px solid #888;padding-left:10px;color:#444;font-style:italic;}",
        ".foot{font-size:.72em;color:#aaa;margin-top:16px;}",
        "a{color:#333;text-decoration:underline;}",
    })

    local p = {}

    local name_html = '<h1>' .. esc(char.name or "Unknown") .. '</h1>'
    local role_html = ""
    if char.role and char.role ~= "" and char.role ~= "unknown" then
        role_html = '<p class="role">' .. esc(char.role) .. '</p>'
    end

    local aliases_html = ""
    if char.aliases and #char.aliases > 0 then
        local styled_items = {}
        for _, a in ipairs(char.aliases) do
            styled_items[#styled_items+1] =
                '<li style="font-family:Georgia,serif;">' .. esc(a) .. '</li>'
        end
        aliases_html = '<div style="margin-top:8px;font-family:Georgia,serif;">'
            .. '<div class="label">Also known as</div><ul>'
            .. table.concat(styled_items) .. '</ul></div>'
    end

    p[#p+1] = name_html
    p[#p+1] = role_html
    if portrait_path then
        local body_w = (container_w or 300) - 28  -- subtract body padding (14px each side)
        local img_w  = math.floor(body_w * 0.4)
        local text_w = body_w - img_w - 12
        p[#p+1] = '<div style="display:table;width:' .. body_w .. 'px;">'
        p[#p+1] = '<div style="display:table-row;">'
        p[#p+1] = '<div style="display:table-cell;width:' .. img_w
            .. 'px;vertical-align:top;padding-right:8px;"><img width="' .. (img_w-8)
            .. '" src="' .. portrait_path .. '"></div>'
        p[#p+1] = '<div style="display:table-cell;width:' .. text_w
            .. 'px;vertical-align:top;font-family:Georgia,serif;">' .. aliases_html .. '</div>'
        p[#p+1] = '</div></div>'
    else
        p[#p+1] = aliases_html
    end

    if char.identity_tags and #char.identity_tags > 0 then
        local items = {}
        for _, t in ipairs(char.identity_tags) do
            items[#items+1] = '<li>' .. linkify(t) .. '</li>'
        end
        p[#p+1] = '<div class="section"><div class="label">Identity</div><ul>'
            .. table.concat(items) .. '</ul></div>'
    end
    if char.background and char.background ~= "" then
        p[#p+1] = '<div class="section"><div class="label">Background</div><p>'
            .. linkify(char.background) .. '</p></div>'
    end
    local last_seen = UtilsCharacter.lastSeenText(char)
    if last_seen then
        p[#p+1] = '<p style="margin-top:8px;font-style:italic;">' .. linkify(last_seen) .. '</p>'
    end
    if char.defining_moments and #char.defining_moments > 0 then
        local items = {}
        for _, m in ipairs(char.defining_moments) do
            items[#items+1] = '<li>' .. linkify(m) .. '</li>'
        end
        p[#p+1] = '<div class="section"><div class="label">Defining Moments</div><ul>'
            .. table.concat(items) .. '</ul></div>'
    end
    if char.physical_description and char.physical_description ~= "" then
        p[#p+1] = '<div class="section"><div class="label">Appearance</div><p>'
            .. linkify(char.physical_description) .. '</p></div>'
    end
    if char.personality and char.personality ~= "" then
        p[#p+1] = '<div class="section"><div class="label">Personality</div><p>'
            .. linkify(char.personality) .. '</p></div>'
    end
    if char.relationships and #char.relationships > 0 then
        local items = {}
        for _, r in ipairs(char.relationships) do
            local rel_name, rel_type = r:match("^(.-)%s*%((.-)%)%s*$")
            if rel_name and rel_name ~= "" then
                items[#items+1] = '<li><a href="char:' .. esc(rel_name) .. '">'
                    .. esc(rel_name) .. '</a> (' .. esc(rel_type) .. ')</li>'
            else
                items[#items+1] = '<li>' .. esc(r) .. '</li>'
            end
        end
        p[#p+1] = '<div class="section"><div class="label">Relationships</div><ul>'
            .. table.concat(items) .. '</ul></div>'
    end
    if #codex_entries > 0 then
        local items = {}
        for _, ce in ipairs(codex_entries) do
            local label = esc(ce.name or "?")
            if ce.type and ce.type ~= "" and ce.type ~= "unknown" then
                label = label .. ' <span style="color:#666;font-size:0.9em;">[' .. esc(ce.type) .. ']</span>'
            end
            items[#items+1] = '<li><a href="codex:' .. esc(ce.name or "") .. '">' .. label .. '</a></li>'
        end
        p[#p+1] = '<div class="section"><div class="label">Codex</div><ul>'
            .. table.concat(items) .. '</ul></div>'
    end
    if char.first_appearance_quote and char.first_appearance_quote ~= "" then
        local seen_label = "First seen"
        if char.first_seen_page then
            seen_label = seen_label .. " (page " .. tostring(char.first_seen_page) .. ")"
        end
        p[#p+1] = '<div class="section"><div class="label">' .. seen_label
            .. '</div><p class="quote">&ldquo;' .. esc(char.first_appearance_quote)
            .. '&rdquo;</p></div>'
    end
    if char.user_notes and char.user_notes ~= "" then
        p[#p+1] = '<div class="section"><div class="label">My notes</div>'
            .. '<p style="white-space:pre-wrap;">' .. esc(char.user_notes) .. '</p></div>'
    end
    local display_page = char.last_seen_page or char.source_page
    if display_page then
        p[#p+1] = '<p class="foot">Last updated: page ' .. tostring(display_page) .. '</p>'
    end

    return css, table.concat(p)
end

-- Words in placeholder names ("Unnamed Man with Red Beard") that say nothing about who
-- is on the page; matching them would send that profile with almost every request.
local GENERIC_NAME_WORDS = { unnamed = true, with = true, from = true }

-- Returns true if character c is mentioned in text_lower.
-- Checks full name, aliases, and individual name tokens (≥4 chars) with word boundaries,
-- so "Marino" matches a page that says "Marino" even when the full name is "Helena Marino".
function UtilsCharacter.isInText(c, text_lower)
    local function wordFind(pattern)
        local pos = 1
        while true do
            local si, ei = text_lower:find(pattern, pos, true)
            if not si then return false end
            local before = si > 1           and text_lower:sub(si-1, si-1) or " "
            local after  = ei < #text_lower and text_lower:sub(ei+1, ei+1) or " "
            if not before:match("[%a%d_%-]") and not after:match("[%a%d_%-]") then return true end
            pos = si + 1
        end
    end
    local name_lower = (c.name or ""):lower()
    if wordFind(name_lower) then return true end
    for _, alias in ipairs(c.aliases or {}) do
        if alias ~= "" and wordFind(alias:lower()) then return true end
    end
    for token in name_lower:gmatch("%S+") do
        if #token >= 4 and not GENERIC_NAME_WORDS[token] and wordFind(token) then return true end
    end
    return false
end

return UtilsCharacter
