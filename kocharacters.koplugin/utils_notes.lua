-- utils_notes.lua
-- Hidden per-character observation notes. Pure logic: no I/O, no UI, no shared state.
--
-- Gemini sees one page at a time, so it cannot tell a habit from a one-off. When a
-- page shows clothing or behaviour that MIGHT be typical of a character, Gemini
-- returns a short note instead of writing it into the profile. Notes are stored on the
-- character record and sent back whenever the character appears again; Gemini only
-- reports which notes a page shows again, and the counting is done here. A note seen
-- in a separate scene becomes confirmed, and only confirmed notes may enter the profile.
--
-- Stored note: { id, kind, text, page, chapter, confirmed, offered }

local UtilsNotes = {}

-- A repeat sighting confirms a note only in a different chapter or this many pages
-- away, so one long scene cannot confirm itself.
UtilsNotes.MIN_PAGE_GAP    = 10
UtilsNotes.MAX_UNCONFIRMED = 10
-- A confirmed note is sent this many times, giving Gemini chances to fold it into
-- the profile, and is then dropped.
UtilsNotes.MAX_OFFERS      = 3

local MAX_TEXT_LEN = 200
local KINDS = { clothing = "clothing", behaviour = "behaviour", behavior = "behaviour" }

-- Words that carry no detail; two notes sharing only these are different observations.
local FILLER = {}
for w in ([[a an the and or of in on at to with by from as is are be has have had he she
    they it his her hers their its him them always often usually sometimes wears wearing
    wore worn carries carrying]]):gmatch("%S+") do FILLER[w] = true end

local function detailWords(text)
    local words, count = {}, 0
    for w in text:lower():gmatch("[%w\128-\255]+") do
        if not FILLER[w] and not words[w] then
            words[w] = true
            count = count + 1
        end
    end
    return words, count
end

-- Share (0 to 1) of the details in text a that text b also gives.
function UtilsNotes.coverage(a, b)
    local wa, na = detailWords(a)
    if na == 0 then return 1 end
    local wb, shared = detailWords(b), 0
    for w in pairs(wa) do if wb[w] then shared = shared + 1 end end
    return shared / na
end

-- True when two note texts are near-identical wordings of the same observation.
local function sameObservation(a, b)
    local wa, na = detailWords(a)
    local wb, nb = detailWords(b)
    if na == 0 or nb == 0 then return a:lower() == b:lower() end
    local shared = 0
    for w in pairs(wa) do if wb[w] then shared = shared + 1 end end
    return shared / (na + nb - shared) >= 0.5 and (shared >= 2 or na == nb)
end

local function isSeparateScene(note, page, chapter)
    if not page or not note.page then return false end
    if chapter and note.chapter and chapter ~= note.chapter then return true end
    return math.abs(page - note.page) >= UtilsNotes.MIN_PAGE_GAP
end

local function nextId(notes)
    local max = 0
    for _, n in ipairs(notes) do if (n.id or 0) > max then max = n.id end end
    return max + 1
end

-- Drop the oldest unconfirmed notes beyond the cap. Notes are kept in arrival order.
local function trim(notes)
    local excess = -UtilsNotes.MAX_UNCONFIRMED
    for _, n in ipairs(notes) do if not n.confirmed then excess = excess + 1 end end
    local kept = {}
    for _, n in ipairs(notes) do
        if excess > 0 and not n.confirmed then excess = excess - 1
        else table.insert(kept, n) end
    end
    return kept
end

-- The view of the notes that goes into a prompt, or nil when there are none.
function UtilsNotes.forPrompt(notes)
    if type(notes) ~= "table" or #notes == 0 then return nil end
    local out = {}
    for _, n in ipairs(notes) do
        table.insert(out, { id = n.id, kind = n.kind, note = n.text, confirmed = n.confirmed == true })
    end
    return out
end

-- Reduce text to lowercase words so quotes compare regardless of punctuation and quote style.
local function plainWords(text)
    text = text:lower():gsub("\226\128.", " "):gsub("\194\160", " "):gsub("[^%w\128-\255]+", " ")
    return (" " .. text .. " "):gsub("%s+", " ")
end

-- Ids of the cited notes whose quote really is in the passage. A model asked only for
-- ids tends to cite every note it was given, which would turn one-offs into habits.
-- seen_notes: array of { id, quote } from a response
function UtilsNotes.verifiedIds(seen_notes, passage)
    local ids = {}
    local haystack = plainWords(passage or "")
    for _, s in ipairs(type(seen_notes) == "table" and seen_notes or {}) do
        if type(s) == "table" and tonumber(s.id) and type(s.quote) == "string" then
            local quote = plainWords(s.quote)
            local _, spaces = quote:gsub(" ", "")
            if spaces >= 3 and haystack:find(quote, 1, true) then table.insert(ids, tonumber(s.id)) end
        end
    end
    return ids
end

-- Fold one Gemini response for a character into its stored notes.
-- new_notes:  array of { kind, note } observations made on this page
-- seen_notes: array of ids of stored notes this page shows again
-- offered:    true when the stored notes were part of the request
-- Returns the updated notes array (the input is not modified), or nil when empty.
function UtilsNotes.apply(notes, new_notes, seen_notes, page, chapter, offered)
    local result = {}
    for _, n in ipairs(type(notes) == "table" and notes or {}) do
        local copy = {}
        for k, v in pairs(n) do copy[k] = v end
        if copy.confirmed and offered then copy.offered = (copy.offered or 0) + 1 end
        if not (copy.confirmed and (copy.offered or 0) >= UtilsNotes.MAX_OFFERS) then
            table.insert(result, copy)
        end
    end

    local function sighted(note)
        if not note.confirmed and isSeparateScene(note, page, chapter) then
            note.confirmed = true
            note.offered   = 0
        end
    end

    for _, id in ipairs(type(seen_notes) == "table" and seen_notes or {}) do
        for _, n in ipairs(result) do
            if n.id == tonumber(id) then sighted(n) end
        end
    end

    for _, new in ipairs(type(new_notes) == "table" and new_notes or {}) do
        local text = type(new) == "table" and new.note
        if type(text) == "string" and text:match("%S") and #text <= MAX_TEXT_LEN and KINDS[new.kind] then
            local kind = KINDS[new.kind]
            -- Gemini sometimes restates a stored note instead of citing its id
            local match
            for _, n in ipairs(result) do
                if n.kind == kind and sameObservation(n.text, text) then match = n; break end
            end
            if match then
                sighted(match)
            elseif page then
                table.insert(result, {
                    id = nextId(result), kind = kind, text = text,
                    page = page, chapter = chapter,
                })
            end
        end
    end

    result = trim(result)
    return #result > 0 and result or nil
end

-- Combine the notes of two records being merged, renumbering the second set.
function UtilsNotes.union(a, b)
    local result = {}
    local function byPage(x, y)
        if (x.page or 0) ~= (y.page or 0) then return (x.page or 0) < (y.page or 0) end
        return x.id < y.id
    end
    for _, list in ipairs({ a or {}, b or {} }) do
        for _, n in ipairs(list) do
            local copy = {}
            for k, v in pairs(n) do copy[k] = v end
            copy.id = nextId(result)
            table.insert(result, copy)
        end
    end
    table.sort(result, byPage)   -- trim drops from the front, so oldest first
    result = trim(result)
    return #result > 0 and result or nil
end

return UtilsNotes
