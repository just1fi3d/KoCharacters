-- extraction.lua
-- KoCharacters: auto-extract queue, chapter scan, manual extract, pending pages

local UIManager   = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox  = require("ui/widget/confirmbox")
local TextViewer  = require("ui/widget/textviewer")
local Menu        = require("ui/widget/menu")
local Screen      = require("device").screen
local logger      = require("logger")
local _           = require("gettext")

local GeminiClient   = require("gemini_client")
local UtilsCharacter = require("utils_character")
local UtilsShared    = require("utils_shared")
local EpubReader     = require("epub_reader")
local UtilsNotes     = require("utils_notes")

local Extraction = {}
Extraction.__index = Extraction

-- Words in placeholder names ("Unnamed Man with Red Beard") that say nothing about who
-- is on the page; matching them would send that profile with almost every request.
local GENERIC_NAME_WORDS = { unnamed = true, with = true, from = true }

-- Returns true if character c is mentioned in text_lower.
-- Checks full name, aliases, and individual name tokens (≥4 chars) with word boundaries,
-- so "Marino" matches a page that says "Marino" even when the full name is "Helena Marino".
local function charInText(c, text_lower)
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

-- Returns true if the screensaver is currently up (device asleep/suspended showing
-- the cover). KOReader sets this global flag while the screensaver widget is shown.
-- Toasts must not repaint over it: a plugged-in device stays awake enough to keep
-- polling for async results in the background, and an unconditional forceRePaint
-- flashes the e-ink and leaves the screensaver darker than its normal render.
local function isScreenSaverActive()
    local Device = require("device")
    return Device.screen_saver_mode == true
end

-- deps:
--   db            (value)    — DBCharacter instance
--   ui            (value)    — plugin's self.ui (live reference; .document/.view populated later)
--   get_api_key              (function) — returns current Gemini API key string
--   get_model                (function) — returns current Gemini model ID string
--   get_prompt               (function) — returns current extraction prompt string
--   get_codex_update_prompt  (function) — returns current codex update prompt string
--   get_book_id   (function) — returns current book ID or nil
--   record_usage  (function) — records API usage stats
--   show_msg      (function) — shows an InfoMessage toast
--   append_log    (function) — appends a line to the book's activity log
--   on_conflicts  (function) — handleIncomingConflicts callback (ui_character, injected to break circular dep)
--   get_characters_cleanup_prompt (function) — returns current batch cleanup prompt string
--   get_unnamed_match_prompt (function) — returns current unnamed-match prompt string
--   on_unnamed_matches (function) — asks the reader about proposed placeholder merges (same reason)
--   check_warn_duplicates (function) — checkAndWarnDuplicates callback (same reason)
function Extraction.new(deps)
    local self = setmetatable({}, Extraction)
    -- Static values
    self.db       = deps.db
    self.db_codex = deps.db_codex
    self.ui       = deps.ui
    -- Mutable/behavioural deps
    self._get_api_key              = deps.get_api_key
    self._get_model                = deps.get_model
    self._get_prompt               = deps.get_prompt
    self._get_codex_update_prompt  = deps.get_codex_update_prompt
    self._get_auto_extract         = deps.get_auto_extract
    self._set_auto_extract         = deps.set_auto_extract
    self._get_book_id              = deps.get_book_id
    self._record_usage    = deps.record_usage
    self._show_msg        = deps.show_msg
    self._append_log      = deps.append_log
    self._on_conflicts    = deps.on_conflicts
    self._check_warn_dups = deps.check_warn_duplicates
    self._get_characters_cleanup_prompt = deps.get_characters_cleanup_prompt
    self._get_unnamed_match_prompt = deps.get_unnamed_match_prompt
    self._on_unnamed_matches       = deps.on_unnamed_matches
    self._on_data_changed = deps.on_data_changed or function() end
    -- Extraction state
    self._auto_extracting  = false
    self._pending_extract  = nil
    self._extract_queue    = {}
    self._extract_running  = false
    self._poll_timer       = nil
    self._curl_req_file    = nil
    self._curl_resp_file   = nil
    -- Page-count cache for scanned-history invalidation
    self._cached_page_count     = nil
    -- In-memory set of pages where codex enrichment hit a non-retryable error this session.
    -- Prevents hammering the API on pages that returned a hard error.
    self._codex_error_pages     = {}
    -- Pages where codex enrichment hit a retryable API error and had entries to match.
    -- Drained (re-enqueued) after the next successful codex call.
    self._codex_pending         = {}
    -- Indicator widget state
    self._scan_indicator        = nil
    self._count_indicator       = nil
    self._count_indicator_timer = nil
    return self
end

function Extraction:_getCurrentPage()
    local page
    pcall(function() page = self.ui.view.state.page end)
    return page
end

-- ---------------------------------------------------------------------------
-- Scan indicators
-- ---------------------------------------------------------------------------

function Extraction:showScanIndicator()
    if G_reader_settings:readSetting("kocharacters_scan_indicator") == false then return end
    if isScreenSaverActive() then return end
    if self._scan_indicator then return end
    local FrameContainer = require("ui/widget/container/framecontainer")
    local ImageWidget    = require("ui/widget/imagewidget")
    local Blitbuffer     = require("ffi/blitbuffer")
    local icon_path      = debug.getinfo(1, "S").source:sub(2):match("(.+/)") .. "assets/scanning.svg"
    self._scan_indicator = FrameContainer:new{
        toast      = true,
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding    = 4,
        ImageWidget:new{
            file   = icon_path,
            width  = 40,
            height = 40,
        },
    }
    UIManager:show(self._scan_indicator)
    UIManager:setDirty(self._scan_indicator, "fast")
    UIManager:forceRePaint()
end

function Extraction:hideScanIndicator()
    if self._scan_indicator then
        UIManager:close(self._scan_indicator)
        self._scan_indicator = nil
        UIManager:setDirty(nil, "fast")
        UIManager:forceRePaint()
    end
end

function Extraction:showExtractedCount(count, pageno)
    local level = G_reader_settings:readSetting("kocharacters_toast_level") or "full"
    if level == "off" or level == "errors" then return end
    if isScreenSaverActive() then return end
    if self._count_indicator then
        UIManager:close(self._count_indicator)
        if self._count_indicator_timer then
            UIManager:unschedule(self._count_indicator_timer)
        end
    end
    local FrameContainer  = require("ui/widget/container/framecontainer")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local ImageWidget     = require("ui/widget/imagewidget")
    local TextWidget      = require("ui/widget/textwidget")
    local Font            = require("ui/font")
    local Blitbuffer      = require("ffi/blitbuffer")
    local plugin_dir      = debug.getinfo(1, "S").source:sub(2):match("(.+/)")
    self._count_indicator = FrameContainer:new{
        toast      = true,
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding    = 4,
        HorizontalGroup:new{
            ImageWidget:new{
                file   = plugin_dir .. "assets/characters.svg",
                width  = 40,
                height = 40,
            },
            TextWidget:new{
                text = (level == "full" and pageno) and ("p" .. pageno .. ":" .. count) or tostring(count),
                face = Font:getFace("cfont", 20),
            },
        },
    }
    UIManager:show(self._count_indicator)
    UIManager:setDirty(self._count_indicator, "fast")
    UIManager:forceRePaint()
    self._count_indicator_timer = function()
        self._count_indicator_timer = nil
        if self._count_indicator then
            UIManager:close(self._count_indicator)
            UIManager:setDirty(nil, "fast")
            UIManager:forceRePaint()
            self._count_indicator = nil
        end
    end
    UIManager:scheduleIn(4, self._count_indicator_timer)
end

function Extraction:showExtractError(is_network)
    local level = G_reader_settings:readSetting("kocharacters_toast_level") or "full"
    if level == "off" then return end
    if isScreenSaverActive() then return end
    if self._count_indicator then
        UIManager:close(self._count_indicator)
        if self._count_indicator_timer then
            UIManager:unschedule(self._count_indicator_timer)
        end
    end
    local FrameContainer  = require("ui/widget/container/framecontainer")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local TextWidget      = require("ui/widget/textwidget")
    local Font            = require("ui/font")
    local Blitbuffer      = require("ffi/blitbuffer")
    self._count_indicator = FrameContainer:new{
        toast      = true,
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding    = 4,
        HorizontalGroup:new{
            TextWidget:new{
                text = is_network and "⚠ No network" or "⚠ API busy",
                face = Font:getFace("cfont", 20),
            },
        },
    }
    UIManager:show(self._count_indicator)
    UIManager:setDirty(self._count_indicator, "fast")
    UIManager:forceRePaint()
    self._count_indicator_timer = function()
        self._count_indicator_timer = nil
        if self._count_indicator then
            UIManager:close(self._count_indicator)
            UIManager:setDirty(nil, "fast")
            UIManager:forceRePaint()
            self._count_indicator = nil
        end
    end
    UIManager:scheduleIn(4, self._count_indicator_timer)
end

function Extraction:showCodexExtractedCount(count, pageno)
    local level = G_reader_settings:readSetting("kocharacters_toast_level") or "full"
    if level == "off" or level == "errors" then return end
    if isScreenSaverActive() then return end
    if self._count_indicator then
        UIManager:close(self._count_indicator)
        if self._count_indicator_timer then
            UIManager:unschedule(self._count_indicator_timer)
        end
    end
    local FrameContainer = require("ui/widget/container/framecontainer")
    local TextWidget     = require("ui/widget/textwidget")
    local Font           = require("ui/font")
    local Blitbuffer     = require("ffi/blitbuffer")
    self._count_indicator = FrameContainer:new{
        toast      = true,
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding    = 4,
        TextWidget:new{
            text = (level == "full" and pageno) and ("\u{25C8} p" .. pageno .. ":" .. count) or ("\u{25C8} " .. tostring(count)),
            face = Font:getFace("cfont", 20),
        },
    }
    UIManager:show(self._count_indicator)
    UIManager:setDirty(self._count_indicator, "fast")
    UIManager:forceRePaint()
    self._count_indicator_timer = function()
        self._count_indicator_timer = nil
        if self._count_indicator then
            UIManager:close(self._count_indicator)
            UIManager:setDirty(nil, "fast")
            UIManager:forceRePaint()
            self._count_indicator = nil
        end
    end
    UIManager:scheduleIn(4, self._count_indicator_timer)
end

-- ---------------------------------------------------------------------------
-- Scanned-history invalidation
-- ---------------------------------------------------------------------------

-- Checks whether the document's page count has changed since it was last recorded
-- (e.g. font size / margin adjustment causes re-render with different pagination).
-- If so, wipes the stale scanned list so auto-extract resumes on all pages.
-- Caches the last-seen count so the file system is only touched when the count changes.
function Extraction:_checkAndInvalidateScannedPages(book_id)
    local total_pages
    pcall(function() total_pages = self.ui.document:getPageCount() end)
    if not total_pages then return end

    if self._cached_page_count == total_pages then return end
    self._cached_page_count = total_pages

    local stored_count = self.db:getScannedPageCount(book_id)
    if stored_count ~= nil and stored_count ~= total_pages then
        self.db:clearScannedPages(book_id)
        logger.info(string.format(
            "KoCharacters: page count changed (%d → %d), cleared scan history",
            stored_count, total_pages))
        self.db:clearPageAnchors(book_id)
    end
    self.db:saveScannedPageCount(book_id, total_pages)
end

-- ---------------------------------------------------------------------------
-- Page turn debounce
-- ---------------------------------------------------------------------------

function Extraction:onPageChanged(pageno)
    local book_id = self._get_book_id()
    if not book_id then return end
    if not self._get_auto_extract() then return end

    if self._pending_extract then
        UIManager:unschedule(self._pending_extract)
        self._pending_extract = nil
    end

    if self._auto_extracting then return end

    self:_checkAndInvalidateScannedPages(book_id)

    local char_scanned = self.db:isPageScanned(book_id, pageno)
    if char_scanned then
        if self._codex_error_pages[pageno] then return end
        if #self.db_codex:load(book_id) == 0 then return end
    end

    -- Re-render the indicator so it survives the e-ink page-turn refresh
    if self._extract_running and self._scan_indicator then
        UIManager:setDirty(self._scan_indicator, "fast")
    end

    local delay = G_reader_settings:readSetting("kocharacters_auto_extract_delay") or 10
    self._pending_extract = function()
        self._pending_extract = nil
        if self:_getCurrentPage() ~= pageno then return end
        self:_enqueuePageJobs(pageno, char_scanned)
    end
    UIManager:scheduleIn(delay, self._pending_extract)
end

-- ---------------------------------------------------------------------------
-- Reader lifecycle events
-- ---------------------------------------------------------------------------

function Extraction:onReaderReady()
    local book_id = self._get_book_id()
    if not book_id then return end

    self:_checkAndInvalidateScannedPages(book_id)

    -- Only prompt once per book per session
    local greeted = G_reader_settings:readSetting("kocharacters_greeted_books") or {}
    if greeted[book_id] then return end
    greeted[book_id] = true
    G_reader_settings:saveSetting("kocharacters_greeted_books", greeted)

    local auto_on = self._get_auto_extract() and true or false
    local msg, ok_text, cancel_text
    if auto_on then
        msg         = "KoCharacters: auto-extract is ON for this book.\nKeep it enabled?"
        ok_text     = "Keep ON"
        cancel_text = "Turn OFF"
    else
        msg         = "KoCharacters: auto-extract is OFF.\nEnable it for this book?"
        ok_text     = "Enable"
        cancel_text = "Keep OFF"
    end

    local book_id_ref = book_id
    UIManager:show(ConfirmBox:new{
        text            = msg,
        ok_text         = ok_text,
        cancel_text     = cancel_text,
        ok_callback     = function()
            self._set_auto_extract(book_id_ref, true)
        end,
        cancel_callback = function()
            self._set_auto_extract(book_id_ref, false)
        end,
    })
end

function Extraction:cleanup()
    if self._poll_timer then
        UIManager:unschedule(self._poll_timer)
        self._poll_timer = nil
    end
    if self._curl_req_file  then os.remove(self._curl_req_file);  self._curl_req_file  = nil end
    if self._curl_resp_file then os.remove(self._curl_resp_file); self._curl_resp_file = nil end
    self._extract_queue     = {}
    self._extract_running   = false
    self._codex_error_pages = {}
    self._codex_pending     = {}
end

-- ---------------------------------------------------------------------------
-- Async queue
-- ---------------------------------------------------------------------------

-- Backfill (pending-page drain) sends several pages per request so a return
-- from offline costs a handful of API calls instead of one per page.
local BACKFILL_BATCH_PAGES = 4
-- Pause after a multi-page job before the next one starts, so a long backlog
-- neither hammers the API nor keeps the device's CPU busy back to back.
local BACKFILL_PACE_SECONDS = 4

-- Pages a queued job covers (single-page jobs carry `pageno`, batches `pages`).
local function jobPages(job)
    return job.pages or { job.pageno }
end

local function queueHasPage(queue, job_type, pageno)
    for _, job in ipairs(queue) do
        if job.type == job_type then
            for _, p in ipairs(jobPages(job)) do
                if p == pageno then return true end
            end
        end
    end
    return false
end

-- Group sorted page numbers into batch jobs of up to BACKFILL_BATCH_PAGES pages.
-- Pages must be close together to share a request (a gap of more than a few
-- pages means different text, so a new batch starts).
local function enqueueBatches(queue, job_type, pageset)
    local pages = {}
    for pageno in pairs(pageset) do table.insert(pages, pageno) end
    table.sort(pages)
    local batch
    for _, pageno in ipairs(pages) do
        if not batch or #batch >= BACKFILL_BATCH_PAGES or pageno - batch[#batch] > BACKFILL_BATCH_PAGES then
            batch = {}
            table.insert(queue, { type = job_type, pages = batch, batch = true })
        end
        table.insert(batch, pageno)
    end
end

-- char_scanned: true if the character page-scan is already done (codex-only job)
function Extraction:_enqueuePageJobs(pageno, char_scanned)
    local book_id = self._get_book_id()
    if not book_id then return end

    local has_char  = queueHasPage(self._extract_queue, "character", pageno)
    local has_codex = queueHasPage(self._extract_queue, "codex", pageno)

    if not char_scanned and not has_char then
        -- Character job also runs codex enrichment on the same page text
        table.insert(self._extract_queue, { type = "character", pageno = pageno })
    elseif char_scanned and not has_codex then
        table.insert(self._extract_queue, { type = "codex", pageno = pageno })
    end

    if not self._extract_running then
        self:_processNextInQueue()
    end
end

function Extraction:_processNextInQueue()
    if #self._extract_queue == 0 then
        self._extract_running = false
        self:hideScanIndicator()
        return
    end

    local api_key = self._get_api_key()
    if api_key == "" then
        self._extract_queue   = {}
        self._extract_running = false
        self:hideScanIndicator()
        return
    end

    self._extract_running = true
    local job     = table.remove(self._extract_queue, 1)
    local book_id = self._get_book_id()
    if not book_id then self:_processNextInQueue(); return end

    if job.type == "character" then
        self:_processCharacterJob(job, book_id)
    elseif job.type == "codex" then
        self:_processCodexJob(job, book_id)
    elseif job.type == "unnamed" then
        self:_processUnnamedJob(job, book_id)
    else
        self:_processNextInQueue()
    end
end

-- Split known characters into on-page profiles (to update) vs a skip list,
-- and append codex entry names to the skip list: an entity tracked in the
-- codex (deity, place, concept) must not also be returned as a character —
-- two entries silently splitting each new fact between them is worse than
-- either home alone. A name that already exists as a character stays on the
-- character side. To track a codex entity as a character, convert it via
-- "Move to characters" in the codex entry viewer.
function Extraction:_buildSkipLists(book_id, text_lower)
    local skip_names, chars_in_text = {}, {}
    local char_names = {}
    for _, c in ipairs(self.db:load(book_id)) do
        char_names[(c.name or ""):lower()] = true
        if charInText(c, text_lower) then table.insert(chars_in_text, c)
        else table.insert(skip_names, UtilsCharacter.nameWithIdentity(c)) end
    end
    for _, e in ipairs(self.db_codex:load(book_id)) do
        if e.name and e.name ~= "" and not char_names[e.name:lower()] then
            table.insert(skip_names, e.name)
        end
    end
    return skip_names, chars_in_text
end

-- Advance the queue after a job; multi-page (backfill) jobs pause first.
function Extraction:_finishJob(job)
    if job.batch and #self._extract_queue > 0 then
        local self_ref = self
        UIManager:scheduleIn(BACKFILL_PACE_SECONDS, function() self_ref:_processNextInQueue() end)
    else
        self:_processNextInQueue()
    end
end

-- Request and response file paths for one launch. Never reused: a worker outlives a
-- timeout or a closed book, and its late reply must not be read as somebody else's.
function Extraction:_newTempFiles()
    self._launch_count = (self._launch_count or 0) + 1
    local base = require("datastorage"):getDataDir() .. "/kocharacters/.async_"
    local id   = os.time() .. "_" .. self._launch_count .. ".json"
    return base .. "req_" .. id, base .. "resp_" .. id
end

-- Send a prepared request file through the background worker and poll for the reply.
-- Exactly one of the callbacks fires: on_response(size) with the reply waiting in
-- resp_file (the caller parses and removes it), or on_timeout() with both files gone.
function Extraction:_launchRequest(client, req_file, resp_file, timeout, on_response, on_timeout)
    self._curl_req_file, self._curl_resp_file = req_file, resp_file
    local plugin_dir = debug.getinfo(1, "S").source:sub(2):match("(.+/)")
    os.execute(string.format(
        'cd /mnt/us/koreader && ./luajit "%s" "%s" "%s" "%s" >/dev/null 2>&1 &',
        plugin_dir .. "async_request.lua", req_file, client:asyncExtractUrl(), resp_file))

    local started = os.time()
    local function poll()
        self._poll_timer = nil
        if os.time() - started > timeout then
            os.remove(req_file)
            os.remove(resp_file)
            on_timeout()
            return
        end
        local f = io.open(resp_file, "r")
        local size = f and f:seek("end") or 0
        if f then f:close() end
        if size == 0 then
            self._poll_timer = poll
            UIManager:scheduleIn(1.5, poll)
            return
        end
        os.remove(req_file)
        on_response(size)
    end
    self._poll_timer = poll
    UIManager:scheduleIn(1.5, poll)
end

-- Page number the chapter containing pageno starts on; identifies the chapter.
function Extraction:_chapterOf(pageno)
    return (EpubReader.getChapterRange(self.ui.document, pageno))
end

-- Prepare the observation notes in a response for storage: tag them with the chapter
-- they came from and keep only repeat sightings the passage backs up.
function Extraction:_prepareNotes(characters, pageno, passage)
    local chapter = self:_chapterOf(pageno)
    for _, c in ipairs(characters or {}) do
        c.notes_chapter = chapter
        c.seen_notes    = UtilsNotes.verifiedIds(c.seen_notes, passage)
    end
end

function Extraction:_processCharacterJob(job, book_id)
    -- A job covers one page, or several for a backfill batch. Pages already
    -- scanned (by an earlier queue item or chapter scan) are dropped.
    local pages, texts = {}, {}
    for _, p in ipairs(jobPages(job)) do
        if self.db:isPageScanned(book_id, p) then
            self.db:removePendingPages(book_id, { p })
        else
            local text = EpubReader.getPageText(self.ui.document, p)
            if not text or #text < 20 then
                self.db:markPageScanned(book_id, p)
            else
                table.insert(pages, p)
                table.insert(texts, text)
            end
        end
    end
    if #pages == 0 then
        self:_processNextInQueue()
        return
    end
    local first_page = pages[1]
    local pageno     = pages[#pages]   -- page attributed to merged data and logs
    local page_label = (#pages > 1) and ("pp." .. first_page .. "-" .. pageno) or ("p." .. pageno)
    local page_text  = table.concat(texts, "\n---\n")
    local function markPending()
        for _, p in ipairs(pages) do self.db:markPagePending(book_id, p) end
    end
    local function markScanned()
        for _, p in ipairs(pages) do self.db:markPageScanned(book_id, p) end
    end
    -- A batch that fails permanently is split into single-page jobs so one bad
    -- response (e.g. truncated JSON from the larger request) cannot skip every page.
    local function splitOrSkip()
        if #pages > 1 then
            for i = #pages, 1, -1 do
                table.insert(self._extract_queue, 1, { type = "character", pageno = pages[i] })
            end
            return
        end
        markScanned()
    end

    local skip_names, chars_in_text = self:_buildSkipLists(book_id, page_text:lower())

    self._curl_req_file, self._curl_resp_file = self:_newTempFiles()

    local api_key    = self._get_api_key()
    local client     = GeminiClient:new(api_key, self._get_model())
    local ok, build_err = client:buildRequestFile(
        self._curl_req_file, page_text, skip_names, chars_in_text,
        self._get_prompt(), self.db:loadBookContext(book_id))

    if not ok then
        logger.warn("KoCharacters: async buildRequestFile failed: " .. tostring(build_err))
        splitOrSkip()
        self:_finishJob(job)
        return
    end

    if not GeminiClient.isOnline() then
        os.remove(self._curl_req_file)
        markPending()
        logger.info("KoCharacters: offline — " .. page_label .. " queued as pending")
        self:_processNextInQueue()
        return
    end

    logger.info("KoCharacters: async launch page=" .. tostring(pageno))
    self:showScanIndicator()

    local poll_timeout = (#pages > 1) and 60 or 35
    local page_ref     = pageno
    local book_ref     = book_id
    local resp_file    = self._curl_resp_file
    local self_ref     = self

    local function onTimeout()
        logger.warn("KoCharacters: async poll timeout for page " .. tostring(page_ref))
        markPending()
        self_ref:showExtractError()
        self_ref._append_log(book_ref, "Auto-extract " .. page_label .. ": timed out — will retry")
        self_ref:_finishJob(job)
    end

    local function onResponse(size)
        logger.info("KoCharacters: async response ready " .. page_label .. " size=" .. tostring(size))
        local characters, api_err, usage, book_context = client:parseResponseFile(resp_file)
        os.remove(resp_file)

        if api_err then
            logger.warn("KoCharacters: async api_err page=" .. tostring(page_ref) .. ": " .. tostring(api_err))
            local is_retryable = GeminiClient.isRetryableError(api_err)
            local err_str = tostring(api_err):sub(1, 120)
            if is_retryable then
                local retries = (job.retries or 0)
                if retries < 2 then
                    local delay = 8 * (2 ^ retries)
                    job.retries = retries + 1
                    table.insert(self_ref._extract_queue, 1, job)
                    self_ref._append_log(book_ref, "Auto-extract " .. page_label .. ": API busy — retry " .. job.retries .. "/2 in " .. delay .. "s")
                    UIManager:scheduleIn(delay, function() self_ref:_processNextInQueue() end)
                else
                    markPending()
                    self_ref:showExtractError(tostring(api_err):find("Network error") ~= nil)
                    self_ref._append_log(book_ref, "Auto-extract " .. page_label .. ": API busy — max retries, marked pending (" .. err_str .. ")")
                    self_ref:_finishJob(job)
                end
            else
                splitOrSkip()
                self_ref._append_log(book_ref, "Auto-extract " .. page_label .. ": API error — skipped (" .. err_str .. ")")
                self_ref:_finishJob(job)
            end
            return
        end

        if usage then self_ref._record_usage(usage) end
        if book_context and book_context ~= "" then
            self_ref.db:saveBookContext(book_ref, book_context)
        end

        local function finishPage()
            self_ref:_runCodexEnrichment(book_ref, page_ref, page_text, function()
                self_ref:_drainCharacterPending(book_ref)
                self_ref:_queueUnnamedCheck(book_ref, page_ref)
                self_ref:_finishJob(job)
            end, nil, pages)
        end

        self_ref:_prepareNotes(characters, page_ref, page_text)
        markScanned()
        self_ref.db:removePendingPages(book_ref, pages)

        if not characters or #characters == 0 then
            self_ref:showExtractedCount(0, page_ref)
            finishPage()
            return
        end

        self_ref._on_conflicts(book_ref, characters, function(resolved)
            if #resolved > 0 then
                self_ref.db:merge(book_ref, resolved, page_ref)
                self_ref._on_data_changed()
            end
            local _names = {}
            for _, c in ipairs(characters) do table.insert(_names, c.name or "?") end
            self_ref._append_log(book_ref, "Auto-extract " .. page_label .. ": " .. #characters .. " character(s) found (" .. table.concat(_names, ", ") .. ")")
            self_ref:showExtractedCount(#characters, page_ref)
            finishPage()
        end, page_ref, true)
    end

    self:_launchRequest(client, self._curl_req_file, resp_file, poll_timeout, onResponse, onTimeout)
end

-- ---------------------------------------------------------------------------
-- Unnamed-placeholder check: once per chapter, off the UI thread
-- ---------------------------------------------------------------------------

-- Queue a check when reading enters a chapter no check has covered. The first chapter
-- seen is only recorded: there is nothing earlier to match against.
function Extraction:_queueUnnamedCheck(book_id, pageno)
    local chapter = self:_chapterOf(pageno)
    if not chapter then return end
    local checked = self.db:loadUnnamedCheckedChapters(book_id)
    if not checked then
        self.db:markUnnamedChecked(book_id, chapter)
    elseif not checked[chapter] then
        for _, job in ipairs(self._extract_queue) do
            if job.type == "unnamed" then return end
        end
        table.insert(self._extract_queue, { type = "unnamed", chapter = chapter })
    end
end

-- Asks Gemini whether any "Unnamed ..." placeholder is a now-named character. Silent
-- unless there is a likely match. On failure the marker is left alone, so the check
-- runs again after the next page.
function Extraction:_processUnnamedJob(job, book_id)
    local unnamed, named = UtilsCharacter.splitPlaceholders(self.db:load(book_id))
    local function done(completed)
        if completed then self.db:markUnnamedChecked(book_id, job.chapter) end
        self:_finishJob(job)
    end
    if #unnamed == 0 or #named == 0 then return done(true) end
    if isScreenSaverActive() or not GeminiClient.isOnline() then return done(false) end

    local req_file, resp_file = self:_newTempFiles()
    local client = GeminiClient:new(self._get_api_key(), self._get_model())
    local ok, build_err = client:buildUnnamedMatchRequestFile(
        req_file, unnamed, named, self._get_unnamed_match_prompt())
    if not ok then
        logger.warn("KoCharacters: unnamed check request failed: " .. tostring(build_err))
        return done(false)
    end

    self:_launchRequest(client, req_file, resp_file, 60, function()
        local groups, err, usage = client:parseUnnamedMatchResponseFile(resp_file)
        os.remove(resp_file)
        if err then
            logger.warn("KoCharacters: unnamed check failed: " .. tostring(err))
            -- A permanent error would otherwise repeat on every page
            return done(not GeminiClient.isRetryableError(err))
        end
        if usage then self._record_usage(usage) end
        -- Don't draw a dialog over the screensaver; ask again after the next page
        if #groups > 0 and isScreenSaverActive() then return done(false) end
        self._on_unnamed_matches(book_id, groups, function() done(true) end)
    end, function()
        logger.warn("KoCharacters: unnamed check timed out")
        done(false)
    end)
end

function Extraction:_processCodexJob(job, book_id)
    local pages, texts = {}, {}
    for _, p in ipairs(jobPages(job)) do
        local text = EpubReader.getPageText(self.ui.document, p)
        if text and #text >= 20 then
            table.insert(pages, p)
            table.insert(texts, text)
        else
            self.db_codex:removePendingPage(book_id, p)
        end
    end
    if #pages == 0 then
        self:_finishJob(job)
        return
    end
    self:_runCodexEnrichment(book_id, pages[#pages], table.concat(texts, "\n---\n"), function()
        self:_finishJob(job)
    end, nil, pages)
end

-- Async codex enrichment — spawns a subprocess and polls, then calls on_done when finished.
-- retries tracks how many times this page has already been retried (default 0, max 2).
-- pages (optional): every page whose text is in page_text (batch); pageno is the last.
function Extraction:_runCodexEnrichment(book_id, pageno, page_text, on_done, retries, pages)
    pages = pages or { pageno }
    local function markCodexPending()
        for _, p in ipairs(pages) do
            self._codex_pending[p] = true
            self.db_codex:markPagePending(book_id, p)
        end
    end
    local function clearCodexPending()
        for _, p in ipairs(pages) do
            self._codex_pending[p] = nil
            self.db_codex:removePendingPage(book_id, p)
        end
    end
    -- Permanent failure: a batch is retried page by page; a single page is given up on.
    local function markCodexError()
        if #pages > 1 then
            for i = #pages, 1, -1 do
                table.insert(self._extract_queue, 1, { type = "codex", pageno = pages[i] })
            end
        else
            self._codex_error_pages[pageno] = true
            clearCodexPending()
        end
    end
    if self._codex_error_pages[pageno] then
        clearCodexPending()
        if on_done then on_done() end
        return
    end

    local all_entries = self.db_codex:getEntriesForPage(book_id, page_text)
    local entries = {}
    for _, e in ipairs(all_entries) do
        if not UtilsShared.hasSeenPage(e.seen_pages, pageno) then
            table.insert(entries, e)
        end
    end
    if #entries == 0 then
        clearCodexPending()
        if on_done then on_done() end
        return
    end

    self:showScanIndicator()

    local api_key     = self._get_api_key()
    local client      = GeminiClient:new(api_key, self._get_model())
    local req_file, resp_file = self:_newTempFiles()

    local ok, build_err = client:buildCodexRequestFile(req_file, page_text, entries,
        self._get_codex_update_prompt and self._get_codex_update_prompt())
    if not ok then
        logger.warn("KoCharacters: codex buildRequestFile failed: " .. tostring(build_err))
        markCodexError()
        if on_done then on_done() end
        return
    end

    if not GeminiClient.isOnline() then
        os.remove(req_file)
        self:hideScanIndicator()
        markCodexPending()
        logger.info("KoCharacters: offline — codex page " .. tostring(pageno) .. " queued as pending")
        if on_done then on_done() end
        return
    end

    -- On disk as pending until the reply is stored, so closing the book loses nothing
    for _, p in ipairs(pages) do self.db_codex:markPagePending(book_id, p) end
    logger.info("KoCharacters: codex async launch page=" .. tostring(pageno))

    local poll_timeout = (#pages > 1) and 60 or 35
    local self_ref     = self

    local function onTimeout()
        logger.warn("KoCharacters: codex poll timeout page=" .. tostring(pageno))
        markCodexPending()
        self_ref:showExtractError()
        self_ref._append_log(book_id, "Codex auto-enrich p." .. pageno .. ": timed out — will retry")
        if on_done then on_done() end
    end

    local function onResponse()
        local updated, api_err, usage = client:parseCodexResponseFile(resp_file)
        os.remove(resp_file)

        if api_err then
            local is_retryable = GeminiClient.isRetryableError(api_err)
            local err_str = tostring(api_err):sub(1, 120)
            if is_retryable then
                local r = retries or 0
                if r < 2 then
                    local delay = 8 * (2 ^ r)
                    self_ref._append_log(book_id, "Codex auto-enrich p." .. pageno .. ": API busy — retry " .. (r + 1) .. "/2 in " .. delay .. "s")
                    UIManager:scheduleIn(delay, function()
                        self_ref:_runCodexEnrichment(book_id, pageno, page_text, on_done, r + 1, pages)
                    end)
                else
                    markCodexPending()
                    self_ref:showExtractError(tostring(api_err):find("Network error") ~= nil)
                    self_ref._append_log(book_id, "Codex auto-enrich p." .. pageno .. ": API busy — max retries, marked pending (" .. err_str .. ")")
                    if on_done then on_done() end
                end
            else
                markCodexError()
                self_ref._append_log(book_id, "Codex auto-enrich p." .. pageno .. ": API error — skipped (" .. err_str .. ")")
                if on_done then on_done() end
            end
            return
        end

        if usage then self_ref._record_usage(usage) end
        clearCodexPending()
        local names = self_ref:_applyCodexUpdates(book_id, entries, updated, pageno)
        if #names > 0 then
            self_ref:showCodexExtractedCount(#names, pageno)
            self_ref._append_log(book_id, "Codex auto-enrich p." .. pageno .. ": " .. #names .. " updated (" .. table.concat(names, ", ") .. ")")
        end
        self_ref:_drainCodexPending(book_id)
        if on_done then on_done() end
    end

    self:_launchRequest(client, req_file, resp_file, poll_timeout, onResponse, onTimeout)
end

-- Store an enrichment response for the entries that were requested.
-- Returns the names of the entries that changed.
function Extraction:_applyCodexUpdates(book_id, requested, updated, pageno)
    local characters = self.db:load(book_id)
    local names = self.db_codex:applyEnrichment(book_id, requested, updated, pageno, characters)
    if #names > 0 then self.db_codex:normalizeConnections(book_id, characters) end
    return names
end

-- Re-enqueue character pages that were marked pending (offline or API busy).
-- Called after a successful character extraction while the API is demonstrably reachable.
function Extraction:_drainCharacterPending(book_id)
    local wanted = {}
    for _, pageno in ipairs(self.db:loadPendingPages(book_id)) do
        if not queueHasPage(self._extract_queue, "character", pageno) then
            wanted[pageno] = true
        end
    end
    enqueueBatches(self._extract_queue, "character", wanted)
end

-- Re-enqueue codex pages that had a retryable error. Merges in-memory and on-disk pending
-- sets so pages survive a restart. Called after a successful codex response.
function Extraction:_drainCodexPending(book_id)
    local seen = {}
    local pending = {}
    for pageno in pairs(self._codex_pending) do
        seen[pageno] = true
        table.insert(pending, pageno)
    end
    if book_id then
        for _, pageno in ipairs(self.db_codex:loadPendingPages(book_id)) do
            if not seen[pageno] then table.insert(pending, pageno) end
        end
    end
    if #pending == 0 then return end
    self._codex_pending = {}
    local wanted = {}
    for _, pageno in ipairs(pending) do
        if not self._codex_error_pages[pageno]
            and not queueHasPage(self._extract_queue, "codex", pageno) then
            wanted[pageno] = true
        end
    end
    enqueueBatches(self._extract_queue, "codex", wanted)
end

-- ---------------------------------------------------------------------------
-- Sync extraction (legacy path — currently unused, kept for reference)
-- ---------------------------------------------------------------------------

function Extraction:autoExtract(page_num)
    if self._auto_extracting then return end
    local api_key = self._get_api_key()
    if api_key == "" then return end
    local book_id = self._get_book_id()
    if not book_id then return end

    local page_text, err = EpubReader.getPageText(self.ui.document, page_num)
    if not page_text then
        logger.warn("KoCharacters: autoExtract getText failed: " .. tostring(err))
        if page_num then self.db:markPageScanned(book_id, page_num) end
        return
    end

    self._auto_extracting = true
    self:showScanIndicator()

    local skip_names, chars_in_text = self:_buildSkipLists(book_id, page_text:lower())

    local client = GeminiClient:new(api_key, self._get_model())
    local characters, api_err, usage, book_context
    local ok, call_err = pcall(function()
        characters, api_err, usage, book_context = client:extractCharacters(
            page_text, skip_names, chars_in_text, self._get_prompt(),
            self.db:loadBookContext(book_id))
    end)
    if ok and not api_err then self._record_usage(usage) end
    if ok and book_context and book_context ~= "" then
        self.db:saveBookContext(book_id, book_context)
    end

    if not ok or api_err then
        self:hideScanIndicator()
        self._auto_extracting = false
        local is_network = not ok or (type(api_err) == "string" and api_err:find("Network error"))
        if is_network then
            if page_num then self.db:markPagePending(book_id, page_num) end
        else
            if page_num then self.db:markPageScanned(book_id, page_num) end
        end
        return
    end

    if page_num then self.db:markPageScanned(book_id, page_num) end

    if not characters or #characters == 0 then
        self:hideScanIndicator()
        self._auto_extracting = false
        return
    end

    local cur_page = page_num or self:_getCurrentPage()
    self:_prepareNotes(characters, cur_page, page_text)
    self._on_conflicts(book_id, characters, function(resolved)
        if #resolved > 0 then
            self.db:merge(book_id, resolved, cur_page)
            self._on_data_changed()
        end
        self:hideScanIndicator()
        self._auto_extracting = false
        self:showExtractedCount(#characters, cur_page)
        self:_drainCharacterPending(book_id)
    end, cur_page, true)
end

-- ---------------------------------------------------------------------------
-- Pending pages
-- ---------------------------------------------------------------------------

-- Enqueue all pending pages for both character and codex into the async queue.
-- Called automatically after a successful extraction (auto-drain), and exposed
-- for the manual "Retry pending pages" menu item.
function Extraction:onScanPendingPages(book_id)
    book_id = book_id or self._get_book_id()
    if not book_id then return end
    local char_count  = #self.db:loadPendingPages(book_id)
    local codex_count = self.db_codex:pendingPageCount(book_id)
    if char_count == 0 and codex_count == 0 then
        self._show_msg("No pending pages.")
        return
    end
    self:_drainCharacterPending(book_id)
    self:_drainCodexPending(book_id)
    if not self._extract_running and #self._extract_queue > 0 then
        self:_processNextInQueue()
    end
    local parts = {}
    if char_count > 0 then parts[#parts+1] = char_count .. " character" end
    if codex_count > 0 then parts[#parts+1] = codex_count .. " codex" end
    self._show_msg("Retrying " .. table.concat(parts, " + ") .. " pending page(s)...")
end

-- ---------------------------------------------------------------------------
-- Manual extract: current page
-- ---------------------------------------------------------------------------

function Extraction:onExtractCurrentPage()
    logger.info("KoCharacters: onExtractCurrentPage called")

    local api_key = self._get_api_key()
    if api_key == "" then
        self._show_msg("No Gemini API key set.\nGo to KoCharacters > Settings.")
        return
    end

    local book_id = self._get_book_id()
    if not book_id then
        self._show_msg("Cannot identify book — is a document open?")
        return
    end

    local self_ref = self
    self._check_warn_dups(book_id, function()
        local page_text, text_err = EpubReader.getPageText(self_ref.ui.document, self_ref:_getCurrentPage())
        if not page_text then
            self_ref._show_msg("Could not read page text:\n" .. tostring(text_err))
            return
        end
        if #page_text < 20 then
            self_ref._show_msg("Page text too short (" .. #page_text .. " chars).\nTry a page with more text.")
            return
        end

        logger.info("KoCharacters: page text length=" .. #page_text .. " preview=" .. page_text:sub(1,150))

        local working_msg = InfoMessage:new{
            text = "Contacting Gemini AI...\nThis may take a few seconds."
        }
        UIManager:show(working_msg)
        UIManager:forceRePaint()

        local skip_names, chars_in_text = self_ref:_buildSkipLists(book_id, page_text:lower())
        logger.info("KoCharacters: chars_in_text=" .. #chars_in_text .. " skip=" .. #skip_names)

        local client = GeminiClient:new(api_key, self._get_model())
        local characters, err, usage, book_context
        local ok, call_err = pcall(function()
            characters, err, usage, book_context = client:extractCharacters(
                page_text, skip_names, chars_in_text, self_ref._get_prompt(),
                self_ref.db:loadBookContext(book_id))
        end)

        UIManager:close(working_msg)
        if ok and not err then self_ref._record_usage(usage) end

        if ok and book_context and book_context ~= "" then
            self_ref.db:saveBookContext(book_id, book_context)
        end

        if not ok then
            logger.warn("KoCharacters: pcall error: " .. tostring(call_err))
            self_ref._show_msg("Plugin error:\n" .. tostring(call_err), 8)
            return
        end
        if err then
            logger.warn("KoCharacters: API error: " .. tostring(err))
            self_ref._show_msg("Gemini error:\n" .. tostring(err), 8)
            return
        end
        if not characters or #characters == 0 then
            self_ref._show_msg("No new characters found on this page.", 3)
            return
        end

        local cur_page = self_ref:_getCurrentPage()
        self_ref:_prepareNotes(characters, cur_page, page_text)
        self_ref.db:markPageScanned(book_id, cur_page)
        self_ref.db:removePendingPages(book_id, { cur_page })
        self_ref._on_conflicts(book_id, characters, function(resolved)
            if #resolved > 0 then
                self_ref.db:merge(book_id, resolved, cur_page)
                self_ref._on_data_changed()
            end
            local _names = {}
            for _, c in ipairs(characters) do table.insert(_names, c.name or "?") end
            self_ref._append_log(book_id, "Manual extract p." .. cur_page .. ": " .. #characters .. " character(s) found (" .. table.concat(_names, ", ") .. ")")
            self_ref:_drainCharacterPending(book_id)
            local parts = { "Extracted " .. #characters .. " character(s):\n" }
            for _, c in ipairs(characters) do
                table.insert(parts, UtilsCharacter.formatText(c))
                table.insert(parts, "")
            end
            UIManager:show(TextViewer:new{
                title  = "Extracted Characters",
                text   = table.concat(parts, "\n"),
                width  = math.floor(Screen:getWidth() * 0.9),
                height = math.floor(Screen:getHeight() * 0.85),
            })
        end)
    end)
end

-- ---------------------------------------------------------------------------
-- Chapter scan
-- ---------------------------------------------------------------------------

function Extraction:onScanChapter()
    logger.info("KoCharacters: onScanChapter called")

    local api_key = self._get_api_key()
    if api_key == "" then
        self._show_msg("No Gemini API key set.\nGo to KoCharacters > Settings.")
        return
    end

    local book_id = self._get_book_id()
    if not book_id then
        self._show_msg("Cannot identify book — is a document open?")
        return
    end

    local start_page, end_page, range_err = EpubReader.getChapterRange(self.ui.document, self:_getCurrentPage())
    if range_err then
        self._show_msg("Could not determine chapter range:\n" .. tostring(range_err))
        return
    end

    local page_count = end_page - start_page + 1
    local scanned    = self.db:loadScannedPages(book_id)
    local unscanned  = 0
    for p = start_page, end_page do if not scanned[p] then unscanned = unscanned + 1 end end
    local skip_note  = unscanned < page_count
        and "\n(" .. (page_count - unscanned) .. " already-scanned page(s) will be skipped)" or ""

    local self_ref = self
    UIManager:show(ConfirmBox:new{
        text    = "Scan chapter from page " .. start_page .. " to " .. end_page
                  .. " (" .. unscanned .. "/" .. page_count .. " page(s) to scan)?" .. skip_note,
        ok_text = "Scan",
        ok_callback = function()
            self_ref._check_warn_dups(book_id, function()
                self_ref:doChapterScan(book_id, start_page, end_page)
            end)
        end,
    })
end

function Extraction:onScanSpecificChapter()
    logger.info("KoCharacters: onScanSpecificChapter called")

    local api_key = self._get_api_key()
    if api_key == "" then
        self._show_msg("No Gemini API key set.\nGo to KoCharacters > Settings.")
        return
    end

    local book_id = self._get_book_id()
    if not book_id then
        self._show_msg("Cannot identify book — is a document open?")
        return
    end

    local doc = self.ui and self.ui.document
    if not doc then
        self._show_msg("No document open.")
        return
    end

    local ok_toc, toc = pcall(function() return doc:getToc() end)
    if not ok_toc or type(toc) ~= "table" or #toc == 0 then
        self._show_msg("No table of contents found in this book.")
        return
    end

    local total_pages
    pcall(function() total_pages = doc:getPageCount() end)
    total_pages = total_pages or 9999

    -- Build chapter list with page ranges
    local chapters = {}
    for i, entry in ipairs(toc) do
        local start_p    = tonumber(entry.page) or 1
        local next_entry = toc[i + 1]
        local end_p
        if next_entry then
            end_p = math.max(start_p, (tonumber(next_entry.page) or start_p + 1) - 1)
        else
            end_p = total_pages
        end
        table.insert(chapters, {
            title   = entry.title or ("Chapter " .. i),
            start_p = start_p,
            end_p   = end_p,
        })
    end

    local scanned  = self.db:loadScannedPages(book_id)
    local self_ref = self
    local items    = {}
    for _, ch in ipairs(chapters) do
        local ch_ref    = ch
        local ch_total  = ch_ref.end_p - ch_ref.start_p + 1
        local scanned_count = 0
        for p = ch_ref.start_p, ch_ref.end_p do
            if scanned[p] then scanned_count = scanned_count + 1 end
        end
        local scan_label = ""
        if scanned_count == ch_total then
            scan_label = " [✓ done]"
        elseif scanned_count > 0 then
            scan_label = " [~ " .. scanned_count .. "/" .. ch_total .. " pages]"
        end
        table.insert(items, {
            text = ch_ref.title .. "  (pp. " .. ch_ref.start_p .. "–" .. ch_ref.end_p .. ")" .. scan_label,
            callback = function()
                local page_count = ch_ref.end_p - ch_ref.start_p + 1
                local ch_scanned = self_ref.db:loadScannedPages(book_id)
                local unscanned  = 0
                for p = ch_ref.start_p, ch_ref.end_p do if not ch_scanned[p] then unscanned = unscanned + 1 end end
                local skip_note  = unscanned < page_count
                    and "\n(" .. (page_count - unscanned) .. " already-scanned page(s) will be skipped)" or ""
                UIManager:show(ConfirmBox:new{
                    text    = 'Scan "' .. ch_ref.title .. '"\n'
                              .. "Pages " .. ch_ref.start_p .. "–" .. ch_ref.end_p
                              .. " (" .. unscanned .. "/" .. page_count .. " page(s) to scan)?" .. skip_note,
                    ok_text = "Scan",
                    ok_callback = function()
                        self_ref._check_warn_dups(book_id, function()
                            self_ref:doChapterScan(book_id, ch_ref.start_p, ch_ref.end_p)
                        end)
                    end,
                })
            end,
        })
    end

    UIManager:show(Menu:new{
        title       = "Select Chapter to Scan",
        item_table  = items,
        width       = Screen:getWidth(),
        show_parent = self.ui,
    })
end

function Extraction:doChapterScan(book_id, start_page, end_page)
    local PAGES_PER_BATCH = 4

    local client         = GeminiClient:new(self._get_api_key(), self._get_model())
    local scanned        = self.db:loadScannedPages(book_id)
    local page_count     = end_page - start_page + 1
    local total_batches  = math.ceil(page_count / PAGES_PER_BATCH)
    local total_found    = 0
    local enriched_names = {}
    local progress_msg
    local self_ref       = self

    local function doCleanup()
        if progress_msg then UIManager:close(progress_msg); progress_msg = nil end

        local enriched_list = {}
        for _, c in ipairs(self_ref.db:load(book_id)) do
            if enriched_names[c.name] then table.insert(enriched_list, c) end
        end
        if #enriched_list > 0 then
            local enriched_name_strs = {}
            for _, ec in ipairs(enriched_list) do table.insert(enriched_name_strs, ec.name or "?") end
            local cleanup_msg = InfoMessage:new{
                text = "Cleaning up " .. #enriched_list .. " enriched character(s)..."
            }
            UIManager:show(cleanup_msg)
            UIManager:forceRePaint()

            local cleaned, cerr, cusage
            local cok, ccall_err = pcall(function()
                cleaned, cerr, cusage = client:cleanCharacters(
                    enriched_list, self_ref._get_characters_cleanup_prompt())
            end)
            UIManager:close(cleanup_msg)
            if cok and not cerr then self_ref._record_usage(cusage) end

            if cok and not cerr and cleaned and type(cleaned) == "table" then
                local all_chars = self_ref.db:load(book_id)
                if UtilsCharacter.applyCleanupBatch(all_chars, cleaned) then self_ref.db:save(book_id, all_chars) end
            else
                logger.warn("KoCharacters: scan cleanup failed: " .. tostring(ccall_err or cerr))
            end
        end

        self_ref.db:clearPendingCleanup(book_id)
        self_ref._append_log(book_id, "Chapter scan pp." .. start_page .. "-" .. end_page .. ": " .. total_found .. " character(s) found")
        self_ref._show_msg(
            "Chapter scan complete.\n"
            .. "Batches: " .. total_batches .. " (" .. page_count .. " pages, " .. PAGES_PER_BATCH .. " per batch)\n"
            .. "Characters found/updated: " .. total_found .. "\n"
            .. "(Codex entries enriched per batch where matched)",
            6
        )
    end

    -- processBatch collects text from up to PAGES_PER_BATCH pages, sends one
    -- API call, then schedules the next batch via UIManager:scheduleIn to keep
    -- the UI responsive.
    local function processBatch(batch_start)
        if batch_start > end_page then
            doCleanup()
            return
        end

        local batch_end = math.min(batch_start + PAGES_PER_BATCH - 1, end_page)
        local batch_num = math.floor((batch_start - start_page) / PAGES_PER_BATCH) + 1

        if progress_msg then UIManager:close(progress_msg) end
        progress_msg = InfoMessage:new{
            text = "Scanning chapter...\nBatch " .. batch_num .. "/" .. total_batches
                   .. " (pages " .. batch_start .. "–" .. batch_end .. ")",
        }
        UIManager:show(progress_msg)
        UIManager:forceRePaint()

        -- Collect text from unscanned pages in this batch
        local texts = {}
        for p = batch_start, batch_end do
            if not scanned[p] then
                local page_text = EpubReader.getPageText(self_ref.ui.document, p)
                if page_text and #page_text >= 20 then
                    table.insert(texts, page_text)
                end
                scanned[p] = true  -- update local set so re-used batches stay consistent
            end
        end

        -- Mark all pages in batch as scanned
        self_ref.db:markPagesScanned(book_id, batch_start, batch_end)

        if #texts == 0 then
            logger.info("KoCharacters: batch " .. batch_num .. " had no readable pages, skipping")
            UIManager:scheduleIn(0.5, function() processBatch(batch_end + 1) end)
            return
        end

        local combined_text  = table.concat(texts, "\n---\n")
        local skip_names, chars_in_text = self_ref:_buildSkipLists(book_id, combined_text:lower())

        local characters, err, usage, book_context
        local ok, call_err = pcall(function()
            characters, err, usage, book_context = client:extractCharacters(
                combined_text, skip_names, chars_in_text, self_ref._get_prompt(),
                self_ref.db:loadBookContext(book_id))
        end)
        if ok and not err then self_ref._record_usage(usage) end

        if ok and book_context and book_context ~= "" then
            self_ref.db:saveBookContext(book_id, book_context)
        end

        if not ok then
            local err_str = tostring(call_err):sub(1, 80)
            logger.warn("KoCharacters: batch " .. batch_num .. " pcall: " .. err_str)
            self_ref._append_log(book_id, "Chapter scan pp." .. batch_start .. "-" .. batch_end .. ": error (" .. err_str .. ")")
        elseif err then
            local err_str = tostring(err):sub(1, 80)
            logger.warn("KoCharacters: batch " .. batch_num .. " api: " .. err_str)
            self_ref._append_log(book_id, "Chapter scan pp." .. batch_start .. "-" .. batch_end .. ": API error (" .. err_str .. ")")
        elseif characters and #characters > 0 then
            self_ref:_prepareNotes(characters, batch_end, combined_text)
            local ex_chars     = self_ref.db:load(book_id)
            UtilsCharacter.canonicalizeAliasHits(ex_chars, characters)
            local ic           = UtilsCharacter.findIncomingConflicts(
                ex_chars, characters, self_ref.db:loadDistinctPairs(book_id))
            local conflict_set = {}
            for _, c in ipairs(ic) do
                conflict_set[(c.new_char.name or ""):lower()] = true
                self_ref.db:enrichCharacter(book_id, c.existing_char.name, c.new_char, batch_end, characters)
                enriched_names[c.existing_char.name] = true
                logger.info("KoCharacters: batch auto-enriched '" .. c.existing_char.name .. "'")
            end
            local remaining = {}
            for _, c in ipairs(characters) do
                if not conflict_set[(c.name or ""):lower()] then table.insert(remaining, c) end
            end
            if #remaining > 0 then
                self_ref.db:merge(book_id, remaining, batch_end)
                self_ref._on_data_changed()
            end
            total_found = total_found + #characters
        end

        -- Codex enrichment for this batch
        local codex_entries = self_ref.db_codex:getEntriesForPage(book_id, combined_text)
        if #codex_entries > 0 then
            local updated, cerr, cusage
            local cok, ccall_err = pcall(function()
                updated, cerr, cusage = client:enrichCodexEntries(
                    combined_text, codex_entries, self_ref._get_codex_update_prompt())
            end)
            if cok and not cerr then self_ref._record_usage(cusage) end
            if cok and not cerr then
                local names = self_ref:_applyCodexUpdates(book_id, codex_entries, updated, batch_end)
                if #names > 0 then
                    self_ref._append_log(book_id, "Chapter scan codex pp." .. batch_start
                        .. "-" .. batch_end .. ": " .. #names .. " updated")
                end
            elseif cerr then
                logger.warn("KoCharacters: chapter scan codex batch " .. batch_num
                    .. ": " .. tostring(cerr))
                self_ref._append_log(book_id, "Chapter scan codex pp." .. batch_start
                    .. "-" .. batch_end .. ": API error (" .. tostring(cerr):sub(1, 80) .. ")")
            end
        end

        UIManager:scheduleIn(3, function() processBatch(batch_end + 1) end)
    end

    processBatch(start_page)
end

return Extraction
