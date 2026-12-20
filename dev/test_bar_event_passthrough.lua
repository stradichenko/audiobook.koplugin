#!/usr/bin/env luajit
--[[--
Regression test for issue #138: gesture actions do nothing while the
read-along mini bar is shown.

The Dispatcher runs most gesture actions through UIManager:sendEvent, which
hands the event to the topmost non-toast window and, if that window declines
it, only to lower windows flagged is_always_active. Minimized, the player bar
IS that topmost window, and it declines non-gesture events, so every
Dispatcher action was dropped. The fix marks the bar is_always_active while
minimized, which is the mechanism KOReader documents for "widgets that ...
listen to Dispatcher events".

This runs KOReader's real sendEvent loop (fetched to /tmp/ko-ui/uimanager.lua)
against fake widgets, so it pins behaviour rather than a call.

Run from the repo root:
  luajit dev/test_bar_event_passthrough.lua [path/to/uimanager.lua]
--]]

local um_path = arg and arg[1] or "/tmp/ko-ui/uimanager.lua"
local f = io.open(um_path, "r")
if not f then
    print("SKIP - uimanager.lua not found at " .. um_path ..
        " (curl it from the koreader repo first)")
    os.exit(0)
end
local src = f:read("*a")
f:close()

local failures, checks = 0, 0
local function check(name, cond)
    checks = checks + 1
    if cond then
        print("ok   - " .. name)
    else
        failures = failures + 1
        print("FAIL - " .. name)
    end
end

--- Extract UIManager:sendEvent from the real source.
local start = src:find("function UIManager:sendEvent%(")
assert(start, "sendEvent not found")
local stop = src:find("\nend\n", start, true)
assert(stop, "unterminated sendEvent")
local fn_src = src:sub(start, stop - 1)
local body = fn_src:gsub("^function UIManager:sendEvent%([^)]*%)", "", 1)
local okc, chunk = pcall(loadstring, "return function(self, event)" .. body .. " end")
assert(okc and type(chunk) == "function", "cannot compile sendEvent: " .. tostring(chunk))
local sendEvent = chunk()

--- Fake window stack entry: records events it was offered and whether it
--- consumed them.
local function widget(name, consume)
    return {
        name = name,
        seen = {},
        handleEvent = function(self, event)
            self.seen[#self.seen + 1] = event.handler
            return consume == true
        end,
    }
end

local function makeUI(stacks)
    local ui = { _window_stack = {} }
    -- push in order: first element is bottom-most
    for _, w in ipairs(stacks) do
        ui._window_stack[#ui._window_stack + 1] = { widget = w }
    end
    return ui
end

local function offered(w, handler)
    for _, h in ipairs(w.seen) do if h == handler then return true end end
    return false
end

-- 1. The reported case, before the fix: bar on top, declines the event,
--    ReaderUI is not active -> the event goes nowhere.
do
    local bar = widget("bar", false)
    local reader = widget("reader", true)
    local ui = makeUI{ reader, bar }
    -- bar.is_always_active is what the fix sets; without it the reader is
    -- never consulted.
    sendEvent(ui, { handler = "GestureOverview" })
    check("unflagged bar drops the action (reader never sees it)",
        not offered(reader, "GestureOverview"))
    check("the bar was still offered the event first",
        offered(bar, "GestureOverview"))
end

-- 2. With the flag on the READER (what the fix does): the bar still sees the
--    event first, declines it, and ReaderUI then handles it.
do
    local bar = widget("bar", false)
    local reader = widget("reader", true)
    reader.is_always_active = true
    local ui = makeUI{ reader, bar }
    sendEvent(ui, { handler = "GestureOverview" })
    check("flagged reader handles the action",
        offered(reader, "GestureOverview"))
    check("bar still gets first refusal",
        offered(bar, "GestureOverview"))
end

-- 2b. The flag on the bar alone does nothing: sendEvent marks the top
--     widget as checked before calling it, so a flag there is never
--     consulted on the reader's behalf.
do
    local bar = widget("bar", false)
    bar.is_always_active = true
    local reader = widget("reader", true)
    local ui = makeUI{ reader, bar }
    sendEvent(ui, { handler = "GestureOverview" })
    check("flagging the bar alone does not reach the reader",
        not offered(reader, "GestureOverview"))
end

-- 3. A bar that consumes the event (its own buttons) stops propagation.
do
    local bar = widget("bar", true)
    bar.is_always_active = true
    local reader = widget("reader", true)
    local ui = makeUI{ reader, bar }
    sendEvent(ui, { handler = "SomeAction" })
    check("consuming bar stops propagation", not offered(reader, "SomeAction"))
end

-- 4. A toast above the bar is skipped, never consumed, and the bar is still
--    the topmost non-toast window.
do
    local toast = widget("toast", false)
    toast.toast = true
    local bar = widget("bar", false)
    local reader = widget("reader", true)
    reader.is_always_active = true
    local ui = makeUI{ reader, bar, toast }
    sendEvent(ui, { handler = "GestureOverview" })
    check("toast seen but not authoritative", offered(toast, "GestureOverview"))
    check("reader handles the action through the toast", offered(reader, "GestureOverview"))
end

-- 5. A dialog stacked between the bar and the reader still gets its turn
--    before the reader when both are flagged.
do
    local dlg = widget("dialog", false)
    local bar = widget("bar", false)
    local reader = widget("reader", true)
    reader.is_always_active = true
    local ui = makeUI{ reader, bar, dlg }
    sendEvent(ui, { handler = "GestureOverview" })
    check("dialog consulted before the reader", offered(dlg, "GestureOverview"))
    check("reader still handles the action", offered(reader, "GestureOverview"))

    local dlg2 = widget("dialog", true)
    local bar2 = widget("bar", false)
    local reader2 = widget("reader", true)
    reader2.is_always_active = true
    local ui2 = makeUI{ reader2, bar2, dlg2 }
    sendEvent(ui2, { handler = "GestureOverview" })
    check("a consuming dialog keeps the event", not offered(reader2, "GestureOverview"))
end

-- 6. The plugin's actual lifecycle: _applyMinimizedGeometry sets the flag,
--    _restore and hide clear it.
do
    local function stub()
        return setmetatable({}, {
            __index = function() return stub() end,
            __call = function() return stub() end,
        })
    end
    table.insert(package.loaders, 2, function()
        return function() return stub() end
    end)
    package.preload["audiobook_gettext"] = function()
        return function(s) return s end
    end
    local ABP = dofile("audiobookplayer.lua")
    local reader = { is_always_active = nil }
    local bar = setmetatable({
        _mini_height = 10,
        height = 100,
        dimen = {},
        ui_widget = reader,
    }, { __index = ABP })
    function bar:_shouldSitAboveFooter() return false end
    function bar:_miniBarY() return 90 end

    bar:_applyMinimizedGeometry()
    check("minimize flags the reader", reader.is_always_active == true)
    check("the bar itself is not flagged", rawget(bar, "is_always_active") == nil)

    -- Every absent field reads as a truthy stub through the loader stub, so
    -- tts_mode must be set on the instance or _restore returns early.
    rawset(bar, "tts_mode", false)
    bar._closeSyncOverlay = function() end
    local ok = pcall(function() bar:_restore() end)
    check("_restore clears the reader flag",
        ok and reader.is_always_active == nil)

    -- A host that already used the flag keeps its own value.
    local host = { is_always_active = true }
    local bar2 = setmetatable({
        _mini_height = 10, height = 100, dimen = {}, ui_widget = host,
    }, { __index = ABP })
    function bar2:_shouldSitAboveFooter() return false end
    function bar2:_miniBarY() return 90 end
    bar2:_applyMinimizedGeometry()
    bar2:_clearAlwaysActiveBelow()
    check("a pre-existing flag value is restored", host.is_always_active == true)
end

print()
if failures == 0 then
    print(string.format("PASS - %d checks", checks))
    os.exit(0)
end
print(string.format("FAILED - %d of %d checks", failures, checks))
os.exit(1)
