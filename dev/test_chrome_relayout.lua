#!/usr/bin/env luajit
-- Pins Audiobook:_scheduleRefocusAfterChromeRelayout (main.lua): a chrome
-- margin reflow must not read as a manual page turn, and the view goes back
-- to the narration only when the sentence left the page.
-- Run from the repo root: luajit dev/test_chrome_relayout.lua

local function stub()
    return setmetatable({}, {
        __index = function() return stub() end,
        __call = function() return stub() end,
    })
end

package.preload["ui/widget/container/widgetcontainer"] = function()
    local WC = {}
    function WC:extend(o)
        o = o or {}
        return setmetatable(o, { __index = self })
    end
    return WC
end
package.preload["logger"] = function()
    local t = {}
    for _, name in ipairs({ "warn", "dbg", "err", "info" }) do t[name] = function() end end
    return t
end
package.preload["audiobook_gettext"] = function()
    return function(s) return s end
end
table.insert(package.loaders, 2, function()
    return function() return stub() end
end)

local Audiobook = dofile("main.lua")

local scheduled = {}
local function setUpvalue(fn, name, value)
    for i = 1, 80 do
        local n = debug.getupvalue(fn, i)
        if not n then return false end
        if n == name then debug.setupvalue(fn, i, value); return true end
    end
    return false
end
setUpvalue(Audiobook._scheduleRefocusAfterChromeRelayout, "UIManager", {
    scheduleIn = function(_, _delay, fn) scheduled[#scheduled + 1] = fn end,
})
setUpvalue(Audiobook._scheduleRefocusAfterChromeRelayout, "Time", {
    now = function() return 100 end,
    s = function(x) return x end,
})

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

local refocused
local function makePlugin(state, browsing, visible)
    refocused = 0
    local ms = {
        STATE = { PLAYING = "playing", PAUSED = "paused", STOPPED = "stopped" },
        state = state,
        overlay_mode = true,
        refocusToCurrentSentence = function() refocused = refocused + 1 end,
    }
    local p = setmetatable({
        _init_ok = true,
        media_sync = ms,
        ui = { document = {}, rolling = {} },
        _readaloud_browsing_away = browsing,
        _page_turn_follow_deadline = nil,
    }, { __index = Audiobook })
    function p:_currentAudioSentenceVisible() return visible end
    function p:_hideReturnToReadAloudButton() end
    return p
end

local function run_scheduled()
    local pending = scheduled
    scheduled = {}
    for _, fn in ipairs(pending) do fn() end
    return #pending
end

scheduled = {}
local p = makePlugin("playing", false, false)
p:_scheduleRefocusAfterChromeRelayout()
ok(p._page_turn_follow_deadline == 101.2, "relayout suppresses the page-turn handler")
ok(#scheduled == 1, "relayout schedules one refocus")
run_scheduled()
ok(refocused == 1, "off-page sentence is refocused")

scheduled = {}
p = makePlugin("playing", false, true)
p:_scheduleRefocusAfterChromeRelayout()
run_scheduled()
ok(refocused == 0, "on-page sentence is left alone")

scheduled = {}
p = makePlugin("playing", true, false)
p:_scheduleRefocusAfterChromeRelayout()
ok(#scheduled == 0 and p._page_turn_follow_deadline == nil,
    "browsing away is not refocused")

scheduled = {}
p = makePlugin("stopped", false, false)
p:_scheduleRefocusAfterChromeRelayout()
ok(#scheduled == 0, "stopped session is not refocused")

scheduled = {}
p = makePlugin("paused", false, false)
p:_scheduleRefocusAfterChromeRelayout()
ok(#scheduled == 1, "paused session refocuses after a relayout")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
