-- utils_shared.lua
-- Pure utility functions shared across character and codex modules.
-- No I/O, no UI, no shared state. Safe to require from any module.

local UtilsShared = {}

-- Union two arrays of strings, preserving order and deduplicating by value.
function UtilsShared.unionArrays(a, b)
    local seen = {}
    local result = {}
    for _, v in ipairs(a or {}) do
        if v ~= "" and not seen[v] then seen[v] = true; table.insert(result, v) end
    end
    for _, v in ipairs(b or {}) do
        if v ~= "" and not seen[v] then seen[v] = true; table.insert(result, v) end
    end
    return result
end

-- Merge two known_connections arrays, deduplicating by character name.
-- For the same character name (case-insensitive), roles are unioned in insertion order.
-- Entries that don't match "Name (roles)" format are deduplicated by exact string.
function UtilsShared.mergeConnections(a, b)
    local ordered_keys = {}
    local name_map     = {}
    local verbatim     = {}
    local verbatim_set = {}

    local function add(entry)
        if type(entry) ~= "string" or entry == "" then return end
        local name, roles_str = entry:match("^(.-)%s*%((.+)%)%s*$")
        if not name then
            if not verbatim_set[entry] then
                verbatim_set[entry] = true
                table.insert(verbatim, entry)
            end
            return
        end
        name = name:match("^%s*(.-)%s*$")
        local key = name:lower()
        if not name_map[key] then
            name_map[key] = { name = name, role_order = {}, role_set = {} }
            table.insert(ordered_keys, key)
        end
        local rec = name_map[key]
        for role in (roles_str .. ","):gmatch("([^,]+),") do
            role = role:match("^%s*(.-)%s*$")
            if role ~= "" and not rec.role_set[role] then
                rec.role_set[role] = true
                table.insert(rec.role_order, role)
            end
        end
    end

    for _, v in ipairs(a or {}) do add(v) end
    for _, v in ipairs(b or {}) do add(v) end

    local result = {}
    for _, key in ipairs(ordered_keys) do
        local rec = name_map[key]
        if #rec.role_order > 0 then
            table.insert(result, rec.name .. " (" .. table.concat(rec.role_order, ", ") .. ")")
        else
            table.insert(result, rec.name)
        end
    end
    for _, v in ipairs(verbatim) do table.insert(result, v) end
    return result
end

-- Relationship labels that say nothing beyond "they have met".
local VAGUE_RELATIONS = {
    [""] = true,
    ["acquaintance"] = true, ["associate"] = true, ["known"] = true,
    ["unknown"] = true, ["contact"] = true,
}

-- Split "Name (label)" into trimmed name and label; returns nil when it doesn't match.
function UtilsShared.splitRelation(entry)
    if type(entry) ~= "string" then return nil end
    local name, label = entry:match("^%s*(.-)%s*%((.-)%)%s*$")
    if not name or name == "" then return nil end
    return name, label
end

-- Merge "Name (label)" lists, one entry per name (case-insensitive), in first-seen
-- order. Later lists win, except that a vague label never replaces a specific one.
-- Entries that don't match the format are deduplicated by exact string.
function UtilsShared.mergeRelations(...)
    local order, by_key = {}, {}
    for i = 1, select("#", ...) do   -- not ipairs: an absent list must not end the loop
        for _, entry in ipairs(select(i, ...) or {}) do
            if type(entry) == "string" and entry ~= "" then
                local name, label = UtilsShared.splitRelation(entry)
                local key = name and name:lower() or entry
                local prev = by_key[key]
                if not prev then
                    table.insert(order, key)
                    by_key[key] = { entry = entry, vague = VAGUE_RELATIONS[(label or ""):lower()] }
                elseif name then
                    local vague = VAGUE_RELATIONS[label:lower()]
                    if prev.vague or not vague then
                        by_key[key] = { entry = entry, vague = vague }
                    end
                end
            end
        end
    end
    local result = {}
    for _, key in ipairs(order) do table.insert(result, by_key[key].entry) end
    return result
end

-- Build a lowercase name/alias -> index lookup. Primary names always win over
-- aliases, and the first holder of an alias keeps it.
function UtilsShared.indexByName(records)
    local idx = {}
    for i, r in ipairs(records) do
        if r.name and r.name ~= "" then idx[r.name:lower()] = i end
    end
    for i, r in ipairs(records) do
        for _, alias in ipairs(r.aliases or {}) do
            local low = alias:lower()
            if low ~= "" and not idx[low] then idx[low] = i end
        end
    end
    return idx
end

-- Union `incoming` aliases into `current`, rejecting any that `taken(lower)` says
-- belong to someone else. Aliases already in `current` are always kept.
function UtilsShared.addAliases(current, incoming, taken)
    local allowed = {}
    for _, a in ipairs(incoming or {}) do
        if type(a) == "string" and not taken(a:lower()) then table.insert(allowed, a) end
    end
    return UtilsShared.unionArrays(current, allowed)
end

-- Remove from `text` every sentence that also appears word for word in `other`. A small
-- model sometimes fills two fields of a profile with the same statements.
function UtilsShared.dropRepeatedSentences(text, other)
    if not other or other == "" then return text end
    local kept = {}
    for sentence in (text .. " "):gmatch("(.-[%.!?])%s+") do
        if not other:find(sentence, 1, true) then table.insert(kept, sentence) end
    end
    local tail = text:match("[^%.!?]+$")   -- a last fragment without a full stop
    if tail and tail:find("%w") and not other:find(tail, 1, true) then
        table.insert(kept, (tail:gsub("^%s+", "")))
    end
    return table.concat(kept, " ")
end

-- Reduce one record from a Gemini response to the fields in `schema`, dropping values
-- of the wrong type and blank or non-string list items. Returns nil when it has no name.
-- schema: map of field name -> "string", "list" (of strings) or "raw" (any table)
function UtilsShared.sanitizeRecord(raw, schema)
    if type(raw) ~= "table" or type(raw.name) ~= "string" or not raw.name:find("%S") then return nil end
    local clean = {}
    for field, kind in pairs(schema) do
        local v = raw[field]
        if kind == "string" and type(v) == "string" then
            clean[field] = v
        elseif kind == "raw" and type(v) == "table" then
            clean[field] = v
        elseif kind == "list" and type(v) == "table" then
            clean[field] = {}
            for _, item in ipairs(v) do
                if type(item) == "string" and item:find("%S") then table.insert(clean[field], item) end
            end
        end
    end
    return clean
end

-- Sanitize a whole response. A lone object where an array was asked for is accepted.
function UtilsShared.sanitizeRecords(list, schema)
    if type(list) ~= "table" then return {} end
    if list.name then list = { list } end
    local result = {}
    for _, raw in ipairs(list) do
        local clean = UtilsShared.sanitizeRecord(raw, schema)
        if clean then table.insert(result, clean) end
    end
    return result
end

-- Copy `fields` from incoming onto record. Blank or wrongly-typed values are ignored,
-- so an incomplete response can never erase saved data.
-- fields: map of field name -> expected Lua type ("string" or "table")
function UtilsShared.overlayFields(record, incoming, fields)
    for field, ftype in pairs(fields) do
        local v = incoming[field]
        local blank = (ftype == "table" and type(v) == "table" and #v == 0)
            or (type(v) == "string" and not v:find("%S"))
        if type(v) == ftype and not blank then
            record[field] = v
        end
    end
end

-- Build two lookup tables from a characters array:
--   exact_names:      primary name lower  → true
--   alias_to_canonical: alias lower       → primary name (string)
-- Aliases that match a primary name exactly are skipped (no-op redirect).
function UtilsShared.buildNameMaps(characters)
    local exact_names        = {}
    local alias_to_canonical = {}
    for _, c in ipairs(characters) do
        local primary = c.name or ""
        if primary ~= "" then exact_names[primary:lower()] = true end
    end
    for _, c in ipairs(characters) do
        local primary = c.name or ""
        if primary ~= "" then
            for _, alias in ipairs(c.aliases or {}) do
                local al = alias:lower()
                if alias ~= "" and not exact_names[al] and not alias_to_canonical[al] then
                    alias_to_canonical[al] = primary
                end
            end
        end
    end
    return exact_names, alias_to_canonical
end

-- Given a lowercase partial name, return the single unambiguous full character name
-- where partial_lower is a whole word within the full name, or nil if zero or
-- multiple candidates match. Only checks names, not aliases (aliases are valid
-- exact references and are left unchanged by callers before this is tried).
function UtilsShared.expandPartialName(partial_lower, characters)
    local candidates = {}
    local seen = {}
    for _, c in ipairs(characters) do
        local full = c.name or ""
        if full == "" then
        elseif full:lower() == partial_lower then
            -- exact match — not a partial
        else
            for word in full:lower():gmatch("%S+") do
                if word == partial_lower then
                    if not seen[full] then
                        seen[full] = true
                        table.insert(candidates, full)
                    end
                    break
                end
            end
        end
    end
    return #candidates == 1 and candidates[1] or nil
end

-- Append a page number to a seen_pages array (deduped, sorted). Returns the array.
function UtilsShared.addSeenPage(pages, page_num)
    if not page_num then return pages or {} end
    pages = pages or {}
    for _, p in ipairs(pages) do
        if p == page_num then return pages end
    end
    table.insert(pages, page_num)
    table.sort(pages)
    return pages
end

-- Returns true if page_num is present in a seen_pages array.
function UtilsShared.hasSeenPage(pages, page_num)
    if not pages or not page_num then return false end
    for _, p in ipairs(pages) do
        if p == page_num then return true end
    end
    return false
end

return UtilsShared
