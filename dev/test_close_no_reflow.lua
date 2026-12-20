#!/usr/bin/env luajit
--[[--
Regression test for issue #139: releasing the bar's margin reservation while
the document is closing must not re-render.

ReaderUI:onClose sends CloseDocument, the plugin drops the chrome and used
to restore the user margins with SetPageMargins. With partial renderings
enabled that schedules a delayed re-render, which finishes after
UIManager:close sent FlushSettings; ReaderAnnotation.updatePageNumbers then
runs against the closed document and crashes KOReader
("attempt to index field '_document' (a boolean value)"). The restore is
also pointless on close: ReaderTypeset.unscaled_margins and the copt_*
sidecar settings keep the user's margins, so the next open typesets right
without it.

Run from the repo root: luajit dev/test_close_no_reflow.lua
--]]

local function stub()
    return setmetatable({}, {
        __index = function() return stub() end,
        __call = function() return stub() end,
    })
end

package.preload["audiobook_gettext"] = function()
    return function(s) return s end
end
package.preload["device"] = function()
    return { isAndroid = function() return false end, screen = stub() }
end
package.preload["ui/widget/container/widgetcontainer"] = function()
    local WC = {}
    function WC:extend(t)
        return setmetatable(t or {}, { __index = self })
    end
    return WC
end
package.preload["ui/uimanager"] = function()
    return { scheduleIn = function() end, unschedule = function() end,
             getTime = function() return 0 end, nextTick = function() end }
end
package.preload["ui/event"] = function()
    return { new = function(_, name) return { name = name } end }
end
table.insert(package.loaders, 2, function()
    return function() return stub() end
end)

local Audiobook = dofile("main.lua")
-- Module-level upvalues (UIManager, Device, Utils, Timing) are assigned by
-- init() Phase 1.  Run init on a bare instance so they are set; the phase
-- that loads the real submodules is skipped because there is no ui, which
-- leaves _init_ok false and _initSubmodules unrun.
do
    local boot = setmetatable({ path = "./" }, { __index = Audiobook })
    function boot:getSetting() return nil end
    pcall(function() boot:init() end)
end

local failures = 0
local function check(name, cond, detail)
    if not cond then
        failures = failures + 1
        print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
    else
        print("ok   " .. name)
    end
end

--- Plugin stand-in with the fields the release path reads: a live (unlocked)
--- inset, a typeset with the user's margins, and an event recorder.
local function makePlugin(opts)
    opts = opts or {}
    local events = {}
    local p = setmetatable({
        _settings = {},
        _audiobook_chrome_margins_applied = opts.applied ~= false,
        media_sync = {
            _persistBottomMargin = function() end,
        },
    }, { __index = Audiobook })
    function p:getSetting(k, default)
        if self._settings[k] ~= nil then return self._settings[k] end
        return default
    end
    function p:_shouldLockKoreaderMargins() return opts.locked == true end
    p.ui = {
        document = { getXPointer = function() return "xp" end },
        rolling = {},
        typeset = { unscaled_margins = { 15, 15, 15, 15 } },
        doc_settings = {
            readSetting = function(_self, k)
                if k == "audiobook_overlay_orig_bottom" then return nil end
                return nil
            end,
            delSetting = function() end,
            flush = function() end,
        },
        handleEvent = function(_self, ev)
            events[#events + 1] = ev and ev.name or "?"
        end,
    }
    return p, events
end

-- 1. Normal release (not closing) still restores the margins live.
do
    local p, events = makePlugin()
    p:_releaseAudiobookChromeMargins()
    local saw = false
    for _, e in ipairs(events) do if e == "SetPageMargins" then saw = true end end
    check("live restore still re-renders when not closing", saw,
        table.concat(events, ","))
    check("live restore clears the applied flag",
        p._audiobook_chrome_margins_applied == false)
end

-- 2. Release during a document close must not touch the page layout.
do
    local p, events = makePlugin()
    p._closing_document = true
    p:_releaseAudiobookChromeMargins()
    check("closing release sends no page event", #events == 0,
        table.concat(events, ","))
    check("closing release still clears the applied flag",
        p._audiobook_chrome_margins_applied == false)
end

-- 3. The flag is set by both close handlers and cleared when a document
--    opens again, so a reused plugin instance restores margins normally.
do
    local p, events = makePlugin()
    p._init_ok = false
    p.media_sync.stop = function() end
    p:onCloseDocument()
    check("onCloseDocument sets the closing flag", p._closing_document == true)
    p:_releaseAudiobookChromeMargins()
    check("no reflow after onCloseDocument", #events == 0,
        table.concat(events, ","))

    local p2 = makePlugin()
    p2._init_ok = false
    p2.media_sync.stop = function() end
    p2:onCloseWidget()
    check("onCloseWidget sets the closing flag", p2._closing_document == true)

    -- onReaderReady returns early without media_sync settings, but clears
    -- the flag before any other work.
    local p3, events3 = makePlugin()
    p3._closing_document = true
    p3._init_ok = false
    p3:onReaderReady()
    check("onReaderReady clears the closing flag", p3._closing_document == false)
    p3:_releaseAudiobookChromeMargins()
    local saw = false
    for _, e in ipairs(events3) do if e == "SetPageMargins" then saw = true end end
    check("restore re-renders again after a reopen", saw,
        table.concat(events3, ","))
end

-- 4. Locked insets stay on close regardless (Storyteller/TTS path).
do
    local p, events = makePlugin({ locked = true })
    p._closing_document = true
    p:_releaseAudiobookChromeMargins()
    check("locked inset: no reflow on close", #events == 0)
end

print()
if failures == 0 then
    print("PASS")
    os.exit(0)
end
print(string.format("FAILED - %d checks", failures))
os.exit(1)
