-- db_character.lua
-- Manages per-book character storage using JSON files in the history directory

local json           = require("dkjson")
local DataStorage    = require("datastorage")
local util           = require("util")
local logger         = require("logger")
local UtilsCharacter = require("utils_character")
local UtilsShared    = require("utils_shared")
local UtilsNotes     = require("utils_notes")

local _id_seq = 0
local function generateId()
    _id_seq = _id_seq + 1
    return tostring(os.time()) .. "_" .. tostring(_id_seq)
end

local function readJson(path, default)
    local f = io.open(path, "r")
    if not f then return default end
    local content = f:read("*a"); f:close()
    return json.decode(content) or default
end

local function writeJson(path, data)
    local f = io.open(path, "w")
    if f then f:write(json.encode(data)); f:close()
    else logger.warn("KoCharacters: could not write to " .. path) end
end

-- Merge two text fields: skip if one already contains the other (case-insensitive)
local function mergeText(a, b)
    if not a or a == "" then return b or "" end
    if not b or b == "" then return a end
    if a == b then return a end
    local al, bl = a:lower(), b:lower()
    if al:find(bl, 1, true) then return a end
    if bl:find(al, 1, true) then return b end
    return a .. "; " .. b
end

local CharacterDB = {}
CharacterDB.__index = CharacterDB

-- Return (and create) the per-book directory
function CharacterDB:bookDir(book_md5)
    local dir = DataStorage:getDataDir() .. "/kocharacters/" .. book_md5
    util.makePath(dir)
    return dir
end

-- Return the path to the JSON file for a given book
function CharacterDB:dbPath(book_md5)
    return self:bookDir(book_md5) .. "/characters.json"
end

-- Load the character list for a book (returns empty table if none saved)
function CharacterDB:load(book_md5)
    local path     = self:dbPath(book_md5)
    local bak_path = path .. ".bak"

    local function readAndDecode(p)
        local f = io.open(p, "r")
        if not f then return nil end
        local content = f:read("*a"); f:close()
        return json.decode(content)
    end

    local data = readAndDecode(path)
    if not data then
        -- Main file missing or corrupt — try backup
        data = readAndDecode(bak_path)
        if data then
            logger.warn("KoCharacters: characters.json corrupt or missing; recovered from .bak")
            self._backup_warning = true
        else
            return {}
        end
    end
    -- Backfill missing IDs and seen_pages (one-time migration for existing DBs)
    local needs_save = false
    for _, c in ipairs(data) do
        if not c.id or c.id == "" then
            c.id = generateId()
            needs_save = true
        end
        if not c.seen_pages and c.first_seen_page then
            c.seen_pages = { c.first_seen_page }
            needs_save = true
        end
    end
    if needs_save then self:save(book_md5, data) end
    return data
end

-- Save the full character list for a book
function CharacterDB:save(book_md5, characters)
    -- Safety net: ensure every character has an ID before persisting
    for _, c in ipairs(characters) do
        if not c.id or c.id == "" then
            c.id = generateId()
        end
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
    if not f then
        return false, "Cannot write to " .. path
    end
    f:write(json.encode(characters, { indent = true }))
    f:close()
    return true
end

-- Expand partial names in relationships to full character names where unambiguous,
-- then deduplicate by name. Operates in place on the characters array.
local function normalizeRelationships(characters)
    local exact_names, alias_to_canonical = UtilsShared.buildNameMaps(characters)
    for _, c in ipairs(characters) do
        if c.relationships then
            local norm = {}
            for _, r in ipairs(c.relationships) do
                local name_part, rel_part = UtilsShared.splitRelation(r)
                if name_part then
                    local name_lower = name_part:lower()
                    local full_name
                    if exact_names[name_lower] then
                        full_name = name_part
                    elseif alias_to_canonical[name_lower] then
                        full_name = alias_to_canonical[name_lower]
                    else
                        full_name = UtilsShared.expandPartialName(name_lower, characters) or name_part
                    end
                    if full_name:lower() ~= (c.name or ""):lower() then   -- nobody is their own sister
                        table.insert(norm, full_name .. " (" .. rel_part .. ")")
                    end
                elseif r ~= "" then
                    table.insert(norm, r)
                end
            end
            -- Expansion can leave two entries for one person; keep the specific label
            c.relationships = UtilsShared.mergeRelations(norm)
        end
    end
end

-- Profile fields an extraction response may set. Everything else on a record (id,
-- user_notes, seen_pages, unlocked, needs_cleanup, ...) belongs to the plugin and is
-- never taken from, or lost to, a response.
local SYNTHESIS_FIELDS = {
    occupation = "string", physical_description = "string", personality = "string",
    background = "string",
}

-- Returns a taken(lower_alias) predicate: true when the alias is the name or alias
-- of a character other than `owner`.
local function aliasTaken(characters, owner)
    local others = {}
    for _, c in ipairs(characters) do
        if c ~= owner then table.insert(others, c) end
    end
    local idx = UtilsShared.indexByName(others)
    return function(low) return idx[low] ~= nil end
end

-- was_sent: whether the record's own notes were part of the request
local function applyNotes(record, incoming, page_num, was_sent)
    record.obs_notes = UtilsNotes.apply(record.obs_notes, incoming.new_notes,
        incoming.seen_notes, page_num, incoming.notes_chapter, was_sent)
end

-- When a page reveals who a placeholder is, Gemini returns the real name with the
-- placeholder's name as an alias. Returns the index of that placeholder, or nil.
local function placeholderFor(existing, incoming)
    if UtilsCharacter.isUnnamedPlaceholder(incoming.name:lower()) then return nil end
    for _, alias in ipairs(incoming.aliases or {}) do
        for i, c in ipairs(existing) do
            if c.name:lower() == alias:lower() and UtilsCharacter.isUnnamedPlaceholder(alias:lower()) then return i end
        end
    end
end

-- Merge new characters into the existing DB.
-- A match (by name or alias) is updated on top of the saved record, so anything the
-- response omits or leaves blank is kept; new names are appended.
-- Returns: merged list, count of newly added
function CharacterDB:merge(book_md5, new_characters, page_num)
    local existing    = self:load(book_md5)
    local name_to_idx = UtilsShared.indexByName(existing)

    local added = 0
    local changed = false
    local pending_aliases = {}
    UtilsCharacter.dropCopiedText(new_characters, function(name)
        return type(name) == "string" and existing[name_to_idx[name:lower()]]
    end)
    for _, c in ipairs(new_characters) do
        if type(c.name) == "string" and c.name ~= "" then
            local idx = name_to_idx[c.name:lower()] or placeholderFor(existing, c)
            local record
            if idx then
                record = existing[idx]
                if UtilsCharacter.isUnnamedPlaceholder(record.name:lower()) then
                    record.name = c.name
                    name_to_idx[c.name:lower()] = idx
                end
                local saved_background = record.background
                UtilsShared.overlayFields(record, c, SYNTHESIS_FIELDS)
                if record.background then
                    local saved = UtilsCharacter.dropPassingSituations(saved_background or "")
                    if record.background ~= saved_background then
                        record.background, record.background_misses =
                            UtilsCharacter.guardBackground(saved, record.background, record.background_misses)
                    elseif saved ~= "" then
                        record.background = saved
                    end
                end
                record.identity_tags, record.tag_misses =
                    UtilsCharacter.mergeTags(record.identity_tags, c.identity_tags, record.tag_misses)
                if not record.role_chosen then
                    record.role = UtilsCharacter.mergeRole(record.role,
                        UtilsCharacter.checkedRole(c.role, record, existing))
                end
                record.relationships    = UtilsShared.mergeRelations(record.relationships, c.relationships)
                record.defining_moments = UtilsShared.unionArrays(record.defining_moments, c.defining_moments)
                if not record.first_appearance_quote or record.first_appearance_quote == "" then
                    record.first_appearance_quote = c.first_appearance_quote
                end
                record.first_seen_page = record.first_seen_page or page_num
                if page_num then record.last_seen_page = page_num end
                if c.unlocked then record.unlocked = true end
            else
                record = {}
                for k, v in pairs(c) do record[k] = v end
                record.new_notes, record.seen_notes, record.notes_chapter, record.event = nil, nil, nil, nil
                record.role      = UtilsCharacter.checkedRole(c.role, {}, existing)
                record.id        = generateId()
                record.aliases   = {}
                record.obs_notes = nil
                record.seen_pages = nil
                if page_num then record.first_seen_page = page_num; record.last_seen_page = page_num end
                table.insert(existing, record)
                name_to_idx[c.name:lower()] = #existing
                added = added + 1
            end
            record.seen_pages = UtilsShared.addSeenPage(record.seen_pages, page_num)
            applyNotes(record, c, page_num, idx ~= nil)
            record.recent_events = UtilsCharacter.addEvent(record.recent_events, c.event, page_num)
            local aliases = {}
            for _, a in ipairs(c.aliases or {}) do
                if not UtilsCharacter.isUnnamedPlaceholder(a:lower()) then table.insert(aliases, a) end
            end
            table.insert(pending_aliases, { record = record, aliases = aliases })
            changed = true
        end
    end

    -- Aliases last, once every name in this batch is known: an alias that already
    -- identifies somebody else is dropped (e.g. a nickname A uses for B landing on A).
    for _, p in ipairs(pending_aliases) do
        p.record.aliases = UtilsShared.addAliases(
            p.record.aliases, p.aliases, aliasTaken(existing, p.record))
    end

    if changed then
        UtilsCharacter.settleRoles(existing)
        normalizeRelationships(existing)
        self:save(book_md5, existing)
    end

    return existing, added
end

-- Return a flat list of known character names for the Claude prompt
function CharacterDB:getKnownNames(book_md5)
    local characters = self:load(book_md5)
    local names = {}
    for _, c in ipairs(characters) do
        table.insert(names, c.name)
        if c.aliases then
            for _, alias in ipairs(c.aliases) do
                table.insert(names, alias)
            end
        end
    end
    return names
end

-- Exact name/alias lookup (case-insensitive); mirrors CodexDB:findByName
function CharacterDB:findByName(book_md5, name_or_alias)
    local lower = name_or_alias:lower()
    for _, c in ipairs(self:load(book_md5)) do
        if c.name and c.name:lower() == lower then return c end
        for _, alias in ipairs(c.aliases or {}) do
            if alias:lower() == lower then return c end
        end
    end
    return nil
end

-- Merge source character into target: combines fields, removes source
function CharacterDB:mergeCharacters(book_md5, source_name, target_name)
    if source_name == target_name then return false end
    local characters = self:load(book_md5)
    local source, target, source_idx = nil, nil, nil
    for i, c in ipairs(characters) do
        if c.name == source_name then source = c; source_idx = i end
        if c.name == target_name then target = c end
    end
    if not source or not target or not source_idx then return false end

    -- Aliases: union of both, plus the source name itself
    local alias_set = {}
    for _, a in ipairs(target.aliases or {}) do if a ~= "" then alias_set[a] = true end end
    for _, a in ipairs(source.aliases or {}) do if a ~= "" then alias_set[a] = true end end
    alias_set[source_name] = true  -- source name becomes an alias of target
    local merged_aliases = {}
    for a in pairs(alias_set) do table.insert(merged_aliases, a) end


    -- Relationships: union by person, target's label preferred unless it is vague
    local merged_rels = UtilsShared.mergeRelations(source.relationships or {}, target.relationships or {})

    -- identity_tags: union of both
    local tag_set = {}
    for _, t in ipairs(target.identity_tags or {}) do if t ~= "" then tag_set[t] = true end end
    for _, t in ipairs(source.identity_tags or {}) do if t ~= "" then tag_set[t] = true end end
    local merged_tags = {}
    for t in pairs(tag_set) do table.insert(merged_tags, t) end

    -- defining_moments: union of both (append-only, preserve all distinct events)
    local merged_moments = UtilsShared.unionArrays(target.defining_moments, source.defining_moments)

    -- seen_pages: sorted union of both
    local seen_set, merged_seen = {}, {}
    for _, p in ipairs(target.seen_pages or {}) do
        if not seen_set[p] then seen_set[p] = true; table.insert(merged_seen, p) end
    end
    for _, p in ipairs(source.seen_pages or {}) do
        if not seen_set[p] then seen_set[p] = true; table.insert(merged_seen, p) end
    end
    table.sort(merged_seen)

    -- First appearance quote: keep target's if set
    local quote = target.first_appearance_quote or ""
    if quote == "" then quote = source.first_appearance_quote or "" end

    local notes_a = target.user_notes or ""
    local notes_b = source.user_notes or ""
    local merged_notes = notes_a ~= "" and notes_b ~= "" and (notes_a .. "\n" .. notes_b)
                      or notes_a ~= "" and notes_a
                      or notes_b ~= "" and notes_b
                      or nil

    target.aliases                = merged_aliases
    target.identity_tags          = merged_tags
    target.physical_description   = mergeText(target.physical_description, source.physical_description)
    target.personality            = mergeText(target.personality, source.personality)
    target.background             = mergeText(target.background, source.background)
    target.defining_moments       = merged_moments
    target.seen_pages             = merged_seen
    target.relationships          = merged_rels
    if not target.role_chosen then
        -- stays a counted role only if neither record was called a protagonist by the model
        local function given(c) return c.role == "protagonist" and not c.role_counted end
        local counted = (target.role_counted or source.role_counted) and not given(target) and not given(source)
        target.role = UtilsCharacter.mergeRole(target.role, source.role) or "unknown"
        target.role_counted = counted or nil
    end
    target.first_appearance_quote = quote
    target.user_notes             = merged_notes
    target.obs_notes              = UtilsNotes.union(target.obs_notes, source.obs_notes)
    target.recent_events          = UtilsCharacter.unionEvents(source.recent_events, target.recent_events)
    target.first_seen_page        = math.min(target.first_seen_page or math.huge, source.first_seen_page or math.huge)
    if target.first_seen_page == math.huge then target.first_seen_page = nil end
    target.last_seen_page         = math.max(target.last_seen_page or 0, source.last_seen_page or 0)
    if target.last_seen_page == 0 then target.last_seen_page = nil end
    target.needs_cleanup          = true
    target.unlocked               = target.unlocked or source.unlocked
    if not target.occupation or target.occupation == "" then target.occupation = source.occupation end

    table.remove(characters, source_idx)
    UtilsCharacter.settleRoles(characters)
    local ok, err = self:save(book_md5, characters)
    if not ok then
        logger.warn("KoCharacters: mergeCharacters save failed: " .. tostring(err))
        return false
    end
    return true
end

-- Enrich an existing character with data from an external profile (not in DB)
-- The external name becomes an alias; all fields are merged.
-- batch: the other characters in the same response; their names cannot become aliases
function CharacterDB:enrichCharacter(book_md5, existing_name, extra, page_num, batch)
    local characters = self:load(book_md5)
    for _, c in ipairs(characters) do
        if c.name == existing_name then
            local alias_set = {}
            for _, a in ipairs(c.aliases   or {}) do if a ~= "" then alias_set[a] = true end end
            local taken = aliasTaken(characters, c)
            local batch_names = {}
            for _, other in ipairs(batch or {}) do
                if other ~= extra and other.name then batch_names[other.name:lower()] = true end
            end
            for _, a in ipairs(extra.aliases or {}) do
                if a ~= "" and not taken(a:lower()) and not batch_names[a:lower()] then alias_set[a] = true end
            end
            if extra.name and extra.name ~= existing_name then alias_set[extra.name] = true end
            local merged_aliases = {}
            for a in pairs(alias_set) do table.insert(merged_aliases, a) end


            local merged_rels = UtilsShared.mergeRelations(c.relationships, extra.relationships)

            -- identity_tags: union
            local tag_set = {}
            for _, t in ipairs(c.identity_tags    or {}) do if t ~= "" then tag_set[t] = true end end
            for _, t in ipairs(extra.identity_tags or {}) do if t ~= "" then tag_set[t] = true end end
            local merged_tags = {}
            for t in pairs(tag_set) do table.insert(merged_tags, t) end

            -- defining_moments: append incoming to existing (never overwrite)
            local merged_moments = UtilsShared.unionArrays(c.defining_moments, extra.defining_moments)

            c.aliases              = merged_aliases
            c.identity_tags        = merged_tags
            c.physical_description = mergeText(c.physical_description, extra.physical_description)
            c.personality          = mergeText(c.personality,          extra.personality)
            -- each side on its own: joined text without a full stop would read as one sentence
            local lasting          = mergeText(UtilsCharacter.dropPassingSituations(c.background or ""),
                                               UtilsCharacter.dropPassingSituations(extra.background or ""))
            c.background           = lasting ~= "" and lasting or mergeText(c.background, extra.background)
            c.defining_moments     = merged_moments
            c.relationships        = merged_rels
            if not c.role_chosen then
                c.role = UtilsCharacter.mergeRole(c.role, UtilsCharacter.checkedRole(extra.role, c, characters))
            end
            if (not c.first_appearance_quote or c.first_appearance_quote == "") and extra.first_appearance_quote then
                c.first_appearance_quote = extra.first_appearance_quote
            end
            if page_num then c.last_seen_page = page_num end
            c.seen_pages    = UtilsShared.addSeenPage(c.seen_pages, page_num)
            applyNotes(c, extra, page_num, false)
            c.recent_events = UtilsCharacter.addEvent(c.recent_events, extra.event, page_num)
            UtilsCharacter.settleRoles(characters)
            c.needs_cleanup = true

            local ok, err = self:save(book_md5, characters)
            if not ok then
                logger.warn("KoCharacters: enrichCharacter save failed: " .. tostring(err))
                return false
            end
            return true
        end
    end
    return false
end

-- Update a character record in place, looked up by original_name
function CharacterDB:updateCharacter(book_md5, original_name, updated_char)
    local characters = self:load(book_md5)
    for i, c in ipairs(characters) do
        if c.name == original_name then
            updated_char.id = updated_char.id or c.id  -- preserve ID across updates
            characters[i] = updated_char
            local ok, err = self:save(book_md5, characters)
            if not ok then
                logger.warn("KoCharacters: updateCharacter save failed: " .. tostring(err))
                return false
            end
            return true
        end
    end
    return false
end

-- Delete a single character by name from a book's database
function CharacterDB:deleteCharacter(book_md5, name)
    local characters = self:load(book_md5)
    local new_list = {}
    for _, c in ipairs(characters) do
        if c.name ~= name then
            table.insert(new_list, c)
        end
    end
    self:save(book_md5, new_list)
end

-- Delete the database for a book
function CharacterDB:clear(book_md5)
    local path = self:dbPath(book_md5)
    os.remove(path)
end

-- ---------------------------------------------------------------------------
-- Scanned pages tracking
-- ---------------------------------------------------------------------------
function CharacterDB:scannedPath(book_md5)
    return self:bookDir(book_md5) .. "/scanned.json"
end

-- Internal: load raw scanned data.
-- New format: { page_count = N, pages = [...] }
-- Old format (plain array): migrated transparently on next write.
-- Returns: set (keyed by page num), stored_page_count (or nil)
function CharacterDB:_loadScannedData(book_md5)
    local path = self:scannedPath(book_md5)
    local f = io.open(path, "r")
    if not f then return {}, nil end
    local content = f:read("*a")
    f:close()
    local data = json.decode(content) or {}
    if data.pages then
        local set = {}
        for _, p in ipairs(data.pages) do set[p] = true end
        return set, data.page_count
    else
        local set = {}
        for _, p in ipairs(data) do set[p] = true end
        return set, nil
    end
end

-- Internal: persist scanned set + page_count
function CharacterDB:_saveScannedData(book_md5, set, page_count)
    local list = {}
    for p in pairs(set) do table.insert(list, p) end
    local path = self:scannedPath(book_md5)
    local f = io.open(path, "w")
    if f then
        f:write(json.encode({ page_count = page_count, pages = list }))
        f:close()
    else
        logger.warn("KoCharacters: could not write scanned pages to " .. path)
    end
end

-- Returns a set (table keyed by page number) of already-scanned pages
function CharacterDB:loadScannedPages(book_md5)
    local set, _ = self:_loadScannedData(book_md5)
    return set
end

-- Returns the page count stored alongside the scanned list, or nil if not yet recorded
function CharacterDB:getScannedPageCount(book_md5)
    local _, count = self:_loadScannedData(book_md5)
    return count
end

-- Persist the current document page count alongside the scanned list
function CharacterDB:saveScannedPageCount(book_md5, page_count)
    local set, _ = self:_loadScannedData(book_md5)
    self:_saveScannedData(book_md5, set, page_count)
end

function CharacterDB:isPageScanned(book_md5, page_num)
    return self:loadScannedPages(book_md5)[page_num] == true
end

function CharacterDB:markPageScanned(book_md5, page_num)
    local set, count = self:_loadScannedData(book_md5)
    if set[page_num] then return end
    set[page_num] = true
    self:_saveScannedData(book_md5, set, count)
end

-- Mark a range of pages as scanned in one file write
function CharacterDB:markPagesScanned(book_md5, from_page, to_page)
    local set, count = self:_loadScannedData(book_md5)
    for p = from_page, to_page do set[p] = true end
    self:_saveScannedData(book_md5, set, count)
end

function CharacterDB:clearScannedPages(book_md5)
    os.remove(self:scannedPath(book_md5))
end

-- Called when the book is repaginated and stored page numbers no longer line up.
-- Drops unconfirmed observation notes (rescanning the same scene at a new page number
-- would otherwise count as a second sighting), the pages of recent events, and the
-- unnamed-check chapter marker.
function CharacterDB:clearPageAnchors(book_md5)
    os.remove(self:unnamedCheckPath(book_md5))
    local characters, changed = self:load(book_md5), false
    for _, c in ipairs(characters) do
        for _, e in ipairs(c.recent_events or {}) do e.page, changed = nil, true end
        if c.obs_notes then
            local kept = {}
            for _, n in ipairs(c.obs_notes) do if n.confirmed then table.insert(kept, n) end end
            if #kept ~= #c.obs_notes then
                c.obs_notes = #kept > 0 and kept or nil
                changed = true
            end
        end
    end
    if changed then self:save(book_md5, characters) end
end

-- ---------------------------------------------------------------------------
-- Unnamed-placeholder check marker: the chapter the last check ran for
-- ---------------------------------------------------------------------------
function CharacterDB:unnamedCheckPath(book_md5)
    return self:bookDir(book_md5) .. "/unnamed_check.json"
end

-- Start pages of the chapters the unnamed check has covered, as a set.
-- Returns nil when it has never run for this book.
function CharacterDB:loadUnnamedCheckedChapters(book_md5)
    local chapters = readJson(self:unnamedCheckPath(book_md5), {}).chapters
    if not chapters then return nil end
    local set = {}
    for _, chapter in ipairs(chapters) do set[chapter] = true end
    return set
end

function CharacterDB:markUnnamedChecked(book_md5, chapter)
    local chapters = {}
    for done in pairs(self:loadUnnamedCheckedChapters(book_md5) or {}) do
        if done ~= chapter then table.insert(chapters, done) end
    end
    table.insert(chapters, chapter)
    writeJson(self:unnamedCheckPath(book_md5), { chapters = chapters })
end

-- ---------------------------------------------------------------------------
-- Pending cleanup flag
-- ---------------------------------------------------------------------------
function CharacterDB:pendingCleanupPath(book_md5)
    return self:bookDir(book_md5) .. "/pending_cleanup"
end

function CharacterDB:markPendingCleanup(book_md5)
    local f = io.open(self:pendingCleanupPath(book_md5), "w")
    if f then f:close() end
end

function CharacterDB:hasPendingCleanup(book_md5)
    local f = io.open(self:pendingCleanupPath(book_md5), "r")
    if f then f:close(); return true end
    return false
end

function CharacterDB:clearPendingCleanup(book_md5)
    os.remove(self:pendingCleanupPath(book_md5))
end

-- ---------------------------------------------------------------------------
-- Pending pages (pages that failed to scan due to network error)
-- ---------------------------------------------------------------------------
function CharacterDB:pendingPagesPath(book_md5)
    return self:bookDir(book_md5) .. "/pending_pages.json"
end

function CharacterDB:loadPendingPages(book_md5)
    return readJson(self:pendingPagesPath(book_md5), {})
end

function CharacterDB:hasPendingPages(book_md5)
    return #self:loadPendingPages(book_md5) > 0
end

function CharacterDB:markPagePending(book_md5, page_num)
    local pages = self:loadPendingPages(book_md5)
    for _, p in ipairs(pages) do if p == page_num then return end end
    table.insert(pages, page_num)
    writeJson(self:pendingPagesPath(book_md5), pages)
end

-- Remove a list of page numbers from the pending list
function CharacterDB:removePendingPages(book_md5, pages_to_remove)
    if not pages_to_remove or #pages_to_remove == 0 then return end
    local remove_set = {}
    for _, p in ipairs(pages_to_remove) do remove_set[p] = true end
    local pages = self:loadPendingPages(book_md5)
    local new_list = {}
    for _, p in ipairs(pages) do if not remove_set[p] then table.insert(new_list, p) end end
    if #new_list == 0 then
        os.remove(self:pendingPagesPath(book_md5))
    else
        writeJson(self:pendingPagesPath(book_md5), new_list)
    end
end

function CharacterDB:clearPendingPages(book_md5)
    os.remove(self:pendingPagesPath(book_md5))
end

-- ---------------------------------------------------------------------------
-- Distinct pairs (name pairs the user has confirmed are different people;
-- suppresses future duplicate/conflict prompts for those pairs)
-- ---------------------------------------------------------------------------
function CharacterDB:distinctPairsPath(book_md5)
    return self:bookDir(book_md5) .. "/distinct_pairs.json"
end

-- Returns a set keyed by UtilsCharacter.pairKey for direct lookup
function CharacterDB:loadDistinctPairs(book_md5)
    local pairs_list = readJson(self:distinctPairsPath(book_md5), {})
    local set = {}
    for _, p in ipairs(pairs_list) do
        if type(p) == "table" and p[1] and p[2] then
            set[UtilsCharacter.pairKey(p[1], p[2])] = true
        end
    end
    return set
end

function CharacterDB:markDistinctPair(book_md5, name_a, name_b)
    if not name_a or not name_b or name_a == "" or name_b == "" then return end
    local key = UtilsCharacter.pairKey(name_a, name_b)
    local pairs_list = readJson(self:distinctPairsPath(book_md5), {})
    for _, p in ipairs(pairs_list) do
        if type(p) == "table" and UtilsCharacter.pairKey(p[1], p[2]) == key then return end
    end
    table.insert(pairs_list, { name_a, name_b })
    writeJson(self:distinctPairsPath(book_md5), pairs_list)
end

-- ---------------------------------------------------------------------------
-- Book context (auto-built genre/era/setting summary)
-- ---------------------------------------------------------------------------
function CharacterDB:bookContextPath(book_md5)
    return self:bookDir(book_md5) .. "/book_context.txt"
end

function CharacterDB:loadBookContext(book_md5)
    local path = self:bookContextPath(book_md5)
    local f = io.open(path, "r")
    if not f then return "" end
    local content = f:read("*a")
    f:close()
    return content or ""
end

function CharacterDB:saveBookContext(book_md5, context)
    local path = self:bookContextPath(book_md5)
    local f = io.open(path, "w")
    if f then f:write(context); f:close()
    else logger.warn("KoCharacters: could not write book context to " .. path) end
end

return CharacterDB
