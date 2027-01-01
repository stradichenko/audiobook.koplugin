#!/usr/bin/env luajit
-- Pins MediaSync:toggleBar (mediasync.lua): hide and show the read-along bar
-- without touching playback, and keep the bar and its strip away across
-- starts while hidden.
-- Run from the repo root: luajit dev/test_bar_toggle.lua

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

local MediaSync = dofile("mediasync.lua")

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

local published, reserved, released, restored

--- Engine with the chrome-building calls recorded instead of built.
local function makeSync(opts)
    opts = opts or {}
    published, reserved, released, restored = nil, 0, 0, 0
    local ms = setmetatable({
        STATE = MediaSync.STATE,
        state = opts.state or MediaSync.STATE.PLAYING,
        overlay_mode = opts.overlay ~= false,
        _bar_hidden = opts.hidden,
        plugin = {
            getSetting = function(_, _key, default) return default end,
            _restoreAlignedOverlaySession = function() restored = restored + 1 end,
        },
    }, { __index = MediaSync })
    ms.playback_bar = opts.bar
    ms.showPlaybackBar = function()
        if not ms._bar_hidden then ms.playback_bar = { visible = true } end
    end
    ms._reserveMiniBarSpace = function() reserved = reserved + 1 end
    ms._releaseMiniBarSpace = function() released = released + 1 end
    ms._publishPlayState = function(_, playing) published = playing end
    ms._refreshPlaybackTimeUi = function() end
    return ms
end

-- Same instance, real chrome functions, for the hidden-state guards.
local function makeReal(opts)
    local ms = makeSync(opts)
    ms.showPlaybackBar = nil
    ms._reserveMiniBarSpace = nil
    ms._releaseMiniBarSpace = nil
    ms.plugin.ui = { rolling = {} }
    return ms
end

-- Hiding: bar torn down, strip released, audio untouched.
local bar = { hidden = false }
function bar:hide() self.hidden = true end
local ms = makeSync({ bar = bar })
ok(ms:toggleBar() == true, "toggle hides the bar")
ok(bar.hidden == true and ms.playback_bar == nil, "bar is hidden and dropped")
ok(released == 1 and ms._bar_hidden == true, "strip released and hidden flag set")
ok(ms.state == MediaSync.STATE.PLAYING, "playback state untouched")

-- Showing: re-arm the chrome and publish the real state again.
ms = makeSync({ hidden = true })
ok(ms:toggleBar() == true, "toggle shows the bar")
ok(ms._bar_hidden == false, "hidden flag cleared")
ok(restored == 1, "show re-arms the overlay chrome")
ok(published == true, "show publishes playing")

-- A stopped session shows the bar but keeps the paused state.
ms = makeSync({ hidden = true, state = MediaSync.STATE.STOPPED })
ms:toggleBar()
ok(published == false, "show publishes paused when stopped")

-- The hidden flag keeps later starts from rebuilding the bar.
ms = makeReal()
ms._bar_hidden = true
ms.playback_bar = { isVisible = function() return true end }
local refreshed = 0
ms._refreshPlaybackBarTitles = function() refreshed = refreshed + 1 end
ms:showPlaybackBar()
ok(refreshed == 0, "hidden bar is not rebuilt")

-- ... and from reserving the strip over the book.
ms = makeReal()
ms._bar_hidden = true
local ensured = 0
ms.plugin._ensureAudiobookChromeMargins = function() ensured = ensured + 1 end
ms:_reserveMiniBarSpace()
ok(ensured == 0, "hidden bar does not reserve the strip")

-- Standalone audiobooks keep their own player.
ms = makeSync({ overlay = false })
ok(ms:toggleBar() == false, "standalone audiobook is left alone")
ok(ms._bar_hidden == nil, "standalone audiobook sets no hidden flag")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
