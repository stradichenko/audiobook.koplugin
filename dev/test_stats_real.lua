#!/usr/bin/env luajit
--[[--
Behavioural test for the read-along statistics forward (issues #126, #133).

`dev/test_stats_follow.lua` checks the plugin's own gating against a fake
statistics object.  This runs the REAL ReaderStatistics:onPageUpdate from
KOReader (fetched to /tmp/ko-stats/statistics.lua) against a minimal
stand-in for its instance, so the check is about what the statistics
plugin actually does with our forwarded pages: does it count time, does
it count pages, does it respect its own guards, and does a forward while
reading is paused stay pending instead of being lost.

Run from the repo root:
  luajit dev/test_stats_real.lua [path/to/statistics.lua]
--]]

local stats_path = arg and arg[1] or "/tmp/ko-stats/statistics.lua"
local f = io.open(stats_path, "r")
if not f then
    -- Not vendored (KOReader is GPL and the file is large): fetch it with
    --   curl -sL -o /tmp/ko-stats/statistics.lua \
    --     https://raw.githubusercontent.com/koreader/koreader/master/plugins/statistics.koplugin/main.lua
    print("SKIP - statistics.lua not found at " .. stats_path)
    os.exit(0)
end
f:close()

local checks, failures = 0, {}
local function ok(cond, name)
    checks = checks + 1
    if cond then
        print("ok   - " .. name)
    else
        table.insert(failures, name)
        print("FAIL - " .. name)
    end
end

-- The statistics plugin pulls in KOReader UI modules at load time; stub them
-- so only the page-accounting method under test is real.
local function stub(name, tbl)
    package.preload[name] = function() return tbl end
end
local noop = function() end
stub("logger", setmetatable({ dbg = noop, warn = noop, err = noop, info = noop },
    { __index = function() return noop end }))
stub("ui/uimanager", { tickAfterNext = noop, scheduleIn = noop, nextTick = noop })
stub("ui/time", { now = function() return 0 end, to_ms = noop, since = noop })
stub("ui/widget/infomessage", { new = function() return {} end })
stub("ui/widget/confirmbox", { new = function() return {} end })
stub("ui/widget/inputdialog", { new = function() return {} end })
stub("ui/widget/menu", { new = function() return {} end })
stub("ui/widget/textviewer", { new = function() return {} end })
stub("ui/widget/titlebar", { new = function() return {} end })
stub("ui/widget/buttondialog", { new = function() return {} end })
stub("ui/widget/notification", { new = function() return {} end })
stub("gettext", function(s) return s end)
stub("ffi/util", { template = function(s) return s end,
    joinPath = function(a, b) return a .. "/" .. b end })
stub("util", { trim = function(s) return s end, splitFilePathName = function(p) return p end })
stub("datastorage", { getSettingsDir = function() return "/tmp" end })
stub("docsettings", { hasSidecar = function() return false end,
    getSidecarDir = function() return "/tmp" end })
stub("languagesupport", { getLanguageName = function() return "en" end,
    getLanguage = function() return "en" end })
stub("luadata", { orderedEncode = noop, unorderedEncode = noop })
stub("device", { hasKeys = function() return false end, isTouchDevice = function() return true end })
stub("ui/event", { new = function(_, name) return { name = name } end })
stub("ui/elements/confirmbox", { new = function() return {} end })
stub("random", {})

-- Load the real method by source extraction rather than dofile: the plugin
-- module builds a WidgetContainer subclass and touches UI machinery at load
-- time, while the page accounting is a flat top-level function.
local src = io.open(stats_path, "r"):read("*a")
local start = src:find("function ReaderStatistics:onPageUpdate%(")
if not start then
    io.stderr:write("FAIL: onPageUpdate not found in " .. stats_path .. "\n")
    os.exit(1)
end
-- KOReader writes top-level functions with their closing "end" in column 0.
local stop = src:find("\nend\n", start, true)
if not stop then
    io.stderr:write("FAIL: unterminated onPageUpdate in " .. stats_path .. "\n")
    os.exit(1)
end
local fn_src = src:sub(start, stop - 1)
local body = fn_src:gsub(
    "^function ReaderStatistics:onPageUpdate%([^)]*%)", "", 1)
-- The real body closes over the module's locals; supply them explicitly.
local okc, fn = pcall(loadstring,
    "local logger, UIManager = ...\n"
    .. "local MAX_PAGETURNS_BEFORE_FLUSH = 50\n"
    .. "return function(self, pageno)" .. body .. " end")
if not okc or type(fn) ~= "function" then
    io.stderr:write("FAIL: cannot compile extracted onPageUpdate: " ..
        tostring(fn) .. "\n")
    os.exit(1)
end
local test_logger = { dbg = noop, warn = noop, err = noop, info = noop }
local test_uimanager = { tickAfterNext = noop, scheduleIn = noop }
local ReaderStatistics = { onPageUpdate = fn(test_logger, test_uimanager) }

--- Fresh fake statistics instance with the fields onPageUpdate touches.
local function newStats(opts)
    opts = opts or {}
    return {
        settings = {
            is_enabled = opts.enabled ~= false,
            min_sec = opts.min_sec or 5,
            max_sec = opts.max_sec or 120,
        },
        is_doc = true,
        is_doc_not_frozen = opts.frozen ~= true,
        curr_page = nil,
        pageturn_count = 0,
        page_stat = {},
        mem_read_time = 0,
        mem_read_pages = 0,
        book_read_pages = 0,
        book_read_time = 0,
        avg_time = 0,
        isEnabledAndNotFrozen = function(self)
            return self.settings.is_enabled and self.is_doc_not_frozen
        end,
        insertDB = function() end,
        onPageUpdate = ReaderStatistics.onPageUpdate,
    }
end

-- Time is os.time() inside the real function, so drive it with a fake clock.
local fake_now = 1000
local real_os_time = os.time
os.time = function() return fake_now end

local function turn(stats, page, seconds)
    if seconds then fake_now = fake_now + seconds end
    stats:onPageUpdate(page)
end

-- 1. A normal read-along: pages forwarded every 30 s must count pages and time.
do
    local s = newStats()
    turn(s, 1, 0)                       -- first page, seeds a timestamp
    turn(s, 2, 30)
    turn(s, 3, 30)
    turn(s, 4, 30)
    ok(s.mem_read_pages == 3, "three page turns counted (" .. s.mem_read_pages .. ")")
    ok(s.mem_read_time == 90, "90 s of reading time counted (" .. s.mem_read_time .. ")")
    ok(s.curr_page == 4, "current page tracks the forwards")
end

-- 2. A page the plugin never leaves (no turn) gets no time until the next turn.
do
    local s = newStats()
    turn(s, 1, 0)
    ok(s.mem_read_time == 0, "no time before the first turn")
end

-- 3. Duplicate forward of the same page is ignored (the plugin's own
--    de-duplication is belt and braces; statistics also ignores it).
do
    local s = newStats()
    turn(s, 1, 0)
    turn(s, 2, 30)
    turn(s, 2, 30)
    ok(s.mem_read_pages == 1, "repeated page does not count twice (" ..
        s.mem_read_pages .. ")")
    ok(s.mem_read_time == 30, "repeated page adds no time (" .. s.mem_read_time .. ")")
end

-- 4. Reading paused: the forward is remembered, not counted, and is applied
--    when reading resumes.  This is the case a TTS session can hit if the
--    screensaver or a menu pause lands mid-turn.
do
    local s = newStats()
    turn(s, 1, 0)
    s._reading_paused_ts = fake_now
    turn(s, 2, 30)
    ok(s.mem_read_pages == 0, "paused: nothing counted yet")
    ok(s._reading_paused_curr_page == 2, "paused: page remembered for resume")
    s._reading_paused_ts = nil
    s:onPageUpdate(s._reading_paused_curr_page or 2)
    ok(s._reading_paused_curr_page == 2, "resume path can replay the pending page")
end

-- 5. Disabled or frozen statistics ignore forwards (the plugin must not be
--    the one bypassing that).
do
    local s = newStats{ enabled = false }
    turn(s, 1, 0)
    turn(s, 2, 30)
    ok(s.mem_read_pages == 0 and s.curr_page == nil, "disabled: forwards ignored")
    local fz = newStats{ frozen = true }
    turn(fz, 1, 0)
    turn(fz, 2, 30)
    ok(fz.mem_read_pages == 0 and fz.curr_page == nil, "frozen: forwards ignored")
end

-- 6. Long page stays above max_sec are capped, not dropped (a page shown for
--    ten minutes still counts the cap, which is what a slow reader expects).
do
    local s = newStats()
    turn(s, 1, 0)
    turn(s, 2, 600)
    ok(s.mem_read_time == s.settings.max_sec,
        "over-long page capped at max_sec (" .. s.mem_read_time .. ")")
    ok(s.mem_read_pages == 1, "over-long page still counted as read")
end

-- 7. A page under min_sec counts neither time nor a read page.
do
    local s = newStats()
    turn(s, 1, 0)
    turn(s, 2, 2)
    ok(s.mem_read_time == 0, "under min_sec adds no time (" .. s.mem_read_time .. ")")
    ok(s.mem_read_pages == 0, "under min_sec does not count a page (" ..
        s.mem_read_pages .. ")")
end

os.time = real_os_time

print()
if #failures == 0 then
    print(string.format("PASS - %d checks", checks))
    os.exit(0)
end
print(string.format("FAILED - %d of %d checks", #failures, checks))
for _, n in ipairs(failures) do print("  - " .. n) end
os.exit(1)
