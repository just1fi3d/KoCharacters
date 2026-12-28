-- db_codex.lua
-- Manages per-book codex storage using JSON files alongside characters.json

local json           = require("dkjson")
local DataStorage    = require("datastorage")
local util           = require("util")
local logger         = require("logger")
local UtilsCharacter = require("utils_character")
local UtilsShared    = require("utils_shared")

local function readJson(path, default)
    local f = io.open(path, "r")
    if not f then return default end
    local content = f:read("*a"); f:close()
    return json.decode(content) or default
end

local function writeJson(path, data)
    local f = io.open(path, "w")
    if not f then return end
    f:write(json.encode(data)); f:close()
end

local _id_seq = 0
local function generateId()
    _id_seq = _id_seq + 1
    return tostring(os.time()) .. "_" .. tostring(_id_seq)
end

local CodexDB = {}
CodexDB.__index = CodexDB

function CodexDB:bookDir(book_md5)
    local dir = DataStorage:getDataDir() .. "/kocharacters/" .. book_md5
    util.makePath(dir)
    return dir
end

function CodexDB:dbPath(book_md5)
    return self:bookDir(book_md5) .. "/codex.json"
end

function CodexDB:load(book_md5)
    local path     = self:dbPath(book_md5)
    local bak_path = path .. ".bak"

    local function readAndDecode(p)
        local f = io.open(p, "r")
        if not f then return nil end
        local content = f:read("*a"); f:close()
        local data = json.decode(content)
        return data
    end

    local data = readAndDecode(path)
    if not data then
        -- Main file missing or corrupt — try backup
        data = readAndDecode(bak_path)
        if data then
            logger.warn("KoCharacters: codex.json corrupt or missing; recovered from .bak")
            self._backup_warning = true
        else
            return {}
        end
    end

    local needs_save = false
    for _, e in ipairs(data) do
        if not e.id or e.id == "" then
            e.id = generateId()
            needs_save = true
        end
    end
    if needs_save then self:save(book_md5, data) end
    return data
end

function CodexDB:save(book_md5, entries)
    for _, e in ipairs(entries) do
        if not e.id or e.id == "" then e.id = generateId() end
    end
    local path     = self:dbPath(book_md5)
    local bak_path = path .. ".bak"

    -- Promote current file to .bak only if it is valid JSON (never overwrite a good
    -- backup with corrupt data).
    local f_check = io.open(path, "r")
    if f_check then
        local existing = f_check:read("*a"); f_check:close()
        if json.decode(existing) then
            os.rename(path, bak_path)
        end
    end

    local f = io.open(path, "w")
    if not f then return false, "Cannot write to " .. path end
    f:write(json.encode(entries, { indent = true }))
    f:close()
    return true
end

-- Fields a response may rewrite. name, type, id, user_notes, first_seen_page,
-- first_appearance_quote and unlocked are set once and never taken from a response.
local SYNTHESIS_FIELDS = { description = "string", significance = "string" }

local function overlayEntry(record, incoming, page_num, taken)
    UtilsShared.overlayFields(record, incoming, SYNTHESIS_FIELDS)
    record.aliases           = UtilsShared.addAliases(record.aliases, incoming.aliases, taken)
    record.known_connections = UtilsShared.mergeConnections(record.known_connections, incoming.known_connections)
    if not record.first_appearance_quote or record.first_appearance_quote == "" then
        record.first_appearance_quote = incoming.first_appearance_quote
    end
    if page_num then record.last_seen_page = page_num end
    record.seen_pages = UtilsShared.addSeenPage(record.seen_pages, page_num)
end

-- taken(lower_alias) predicate: true when a character already goes by that name.
local function takenByCharacter(characters)
    local names = UtilsShared.indexByName(characters or {})
    return function(low) return names[low] ~= nil end
end

-- Upsert entries the reader chose to track ("Track in codex", "Move to codex").
-- Page enrichment must use applyEnrichment instead, which never creates entries.
-- characters: optional character records; their names and aliases are rejected as aliases.
-- Returns: merged list, count of newly added
function CodexDB:merge(book_md5, new_entries, page_num, characters)
    local taken       = takenByCharacter(characters)
    local existing    = self:load(book_md5)
    local name_to_idx = UtilsShared.indexByName(existing)

    local added = 0
    local changed = false
    for _, e in ipairs(new_entries) do
        if type(e.name) == "string" and e.name ~= "" then
            local idx = name_to_idx[e.name:lower()]
            if idx then
                overlayEntry(existing[idx], e, page_num, taken)
            else
                e.id      = generateId()
                e.aliases = UtilsShared.addAliases(nil, e.aliases, taken)
                if page_num then
                    e.last_seen_page  = page_num
                    e.first_seen_page = e.first_seen_page or page_num
                end
                e.seen_pages = UtilsShared.addSeenPage(nil, page_num)
                table.insert(existing, e)
                name_to_idx[e.name:lower()] = #existing
                added = added + 1
            end
            changed = true
        end
    end

    if changed then self:save(book_md5, existing) end
    return existing, added
end

-- Comparable form of what the reader sees of an entry, to tell real updates from echoes.
local function contentOf(e)
    return json.encode({ e.type or "", e.description or "", e.significance or "",
        e.aliases or {}, e.known_connections or {} })
end

-- Apply a page-enrichment response to the entries that were sent with the request.
-- Anything else in the response is ignored: Gemini sometimes promotes a name from
-- known_connections to an entry of its own.
-- Every requested entry is recorded as seen on the page, whether or not the page had
-- anything new to say about it.
-- characters: character records; their names and aliases are rejected as codex aliases.
-- Returns: array of the names of entries that were updated
function CodexDB:applyEnrichment(book_md5, requested, updated, page_num, characters)
    local existing    = self:load(book_md5)
    local name_to_idx = UtilsShared.indexByName(existing)
    local taken       = takenByCharacter(characters)

    local requested_idx = {}
    for _, e in ipairs(requested) do
        local idx = name_to_idx[(e.name or ""):lower()]
        if idx then
            requested_idx[idx] = true
            local record = existing[idx]
            if page_num then record.last_seen_page = page_num end
            record.seen_pages = UtilsShared.addSeenPage(record.seen_pages, page_num)
        end
    end

    local names = {}
    for _, e in ipairs(updated or {}) do
        local idx = type(e.name) == "string" and name_to_idx[e.name:lower()]
        if idx and requested_idx[idx] then
            local before = contentOf(existing[idx])
            overlayEntry(existing[idx], e, page_num, taken)
            if contentOf(existing[idx]) ~= before then table.insert(names, existing[idx].name) end
        end
    end

    if next(requested_idx) then self:save(book_md5, existing) end
    return names
end

-- Update a single entry in place, looked up by original name
function CodexDB:updateEntry(book_md5, original_name, updated_entry)
    local entries = self:load(book_md5)
    for i, e in ipairs(entries) do
        if e.name == original_name then
            updated_entry.id = updated_entry.id or e.id
            entries[i] = updated_entry
            local ok, err = self:save(book_md5, entries)
            if not ok then
                logger.warn("KoCharacters: CodexDB:updateEntry save failed: " .. tostring(err))
                return false
            end
            return true
        end
    end
    return false
end

function CodexDB:deleteEntry(book_md5, name)
    local entries = self:load(book_md5)
    local new_list = {}
    for _, e in ipairs(entries) do
        if e.name ~= name then table.insert(new_list, e) end
    end
    self:save(book_md5, new_list)
end

-- Returns the matching entry (or nil) for a name or alias — used by the highlight dialog
function CodexDB:findByName(book_md5, name_or_alias)
    local lower = name_or_alias:lower()
    for _, e in ipairs(self:load(book_md5)) do
        if e.name and e.name:lower() == lower then return e end
        for _, alias in ipairs(e.aliases or {}) do
            if alias:lower() == lower then return e end
        end
    end
    return nil
end

-- Returns true if the name/alias is already tracked
function CodexDB:isNameKnown(book_md5, name_or_alias)
    return self:findByName(book_md5, name_or_alias) ~= nil
end

-- Word-boundary match: single-word terms use frontier patterns to avoid substring false
-- positives (e.g. alias "resonant" matching "dissonant"). Multi-word terms fall back to
-- plain substring since frontier patterns don't span spaces reliably.
local function termInText(lower_term, lower_text)
    if lower_term:find("%s") then
        return lower_text:find(lower_term, 1, true) ~= nil
    end
    local escaped = lower_term:gsub("([%(%)%.%%%+%-%*%?%[%^%$])", "%%%1")
    return lower_text:find("%f[%w]" .. escaped .. "%f[%W]") ~= nil
end

-- Returns entries whose name or any alias appears in page_text (case-insensitive, word-boundary)
function CodexDB:getEntriesForPage(book_md5, page_text)
    local lower_text = page_text:lower()
    local matched = {}
    for _, e in ipairs(self:load(book_md5)) do
        local found = false
        if e.name and termInText(e.name:lower(), lower_text) then
            found = true
        end
        if not found then
            for _, alias in ipairs(e.aliases or {}) do
                if alias ~= "" and termInText(alias:lower(), lower_text) then
                    found = true
                    break
                end
            end
        end
        if found then table.insert(matched, e) end
    end
    return matched
end

function CodexDB:clear(book_md5)
    os.remove(self:dbPath(book_md5))
end

-- ---------------------------------------------------------------------------
-- Pending pages (pages that failed to enrich due to network/API error)
-- ---------------------------------------------------------------------------
function CodexDB:pendingPagesPath(book_md5)
    return self:bookDir(book_md5) .. "/codex_pending_pages.json"
end

function CodexDB:loadPendingPages(book_md5)
    return readJson(self:pendingPagesPath(book_md5), {})
end

function CodexDB:pendingPageCount(book_md5)
    return #self:loadPendingPages(book_md5)
end

function CodexDB:markPagePending(book_md5, page_num)
    local pages = self:loadPendingPages(book_md5)
    for _, p in ipairs(pages) do if p == page_num then return end end
    table.insert(pages, page_num)
    writeJson(self:pendingPagesPath(book_md5), pages)
end

function CodexDB:removePendingPage(book_md5, page_num)
    local pages = self:loadPendingPages(book_md5)
    local new_list = {}
    for _, p in ipairs(pages) do if p ~= page_num then table.insert(new_list, p) end end
    if #new_list == 0 then
        os.remove(self:pendingPagesPath(book_md5))
    else
        writeJson(self:pendingPagesPath(book_md5), new_list)
    end
end

function CodexDB:clearPendingPages(book_md5)
    os.remove(self:pendingPagesPath(book_md5))
end

-- Expand partial names in known_connections to full character names where unambiguous,
-- then collapse any resulting duplicates for the same character via mergeConnections.
-- E.g. "Crowther (handler)" → "Jan Crowther (handler)"; "Ferron (member)" alongside
-- "Kaine Ferron (observer)" → "Kaine Ferron (member, observer)".
-- characters: array of character records from CharacterDB:load()
function CodexDB:normalizeConnections(book_md5, characters)
    if not characters or #characters == 0 then return end
    local entries = self:load(book_md5)
    if #entries == 0 then return end

    local exact_names, alias_to_canonical = UtilsShared.buildNameMaps(characters)

    local changed = false
    for _, entry in ipairs(entries) do
        if entry.known_connections then
            local new_conns = {}
            for _, conn in ipairs(entry.known_connections) do
                local name_part, rel_part = conn:match("^(.-)%s*%((.-)%)%s*$")
                if name_part and rel_part then
                    name_part = name_part:match("^%s*(.-)%s*$")
                    local name_lower = name_part:lower()
                    local full_name
                    if exact_names[name_lower] then
                        full_name = name_part
                    elseif alias_to_canonical[name_lower] then
                        full_name = alias_to_canonical[name_lower]
                        changed = true
                    else
                        full_name = UtilsShared.expandPartialName(name_lower, characters) or name_part
                        if full_name ~= name_part then changed = true end
                    end
                    table.insert(new_conns, full_name .. " (" .. rel_part .. ")")
                else
                    table.insert(new_conns, conn)
                end
            end
            -- Collapse any duplicates introduced by expansion (e.g. "Ferron (x)" and
            -- "Kaine Ferron (y)" both mapping to "Kaine Ferron" after expansion)
            local merged = UtilsShared.mergeConnections(new_conns, {})
            if #merged ~= #new_conns then changed = true end
            entry.known_connections = merged
        end
    end

    if changed then self:save(book_md5, entries) end
end

return CodexDB
