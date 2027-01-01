#!/usr/bin/env luajit
-- Pins pinOverlayChrome (mediasync.lua): re-pinning the bar during playback
-- must publish the running state and reserve the strip regardless of the
-- "Keep the audiobook bar" setting.
-- Run from the repo root: luajit dev/test_pin_chrome.lua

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

local published, reserved
local function makeSync(state)
    published, reserved = nil, 0
    local ms = setmetatable({
        STATE = MediaSync.STATE,
        state = state,
        overlay_mode = true,
        plugin = {
            getSetting = function(_, key, default)
                if key == "keep_media_overlay_bar" then return false end
                return default
            end,
        },
    }, { __index = MediaSync })
    ms.showPlaybackBar = function() end
    ms._reserveMiniBarSpace = function() reserved = reserved + 1 end
    ms._publishPlayState = function(_, playing) published = playing end
    ms._refreshPlaybackTimeUi = function() end
    return ms
end

-- Re-pinning during playback must not mark the session paused.
local ms = makeSync(MediaSync.STATE.PLAYING)
ms:pinOverlayChrome()
ok(published == true, "pin publishes playing during playback")
ok(reserved == 1, "pin reserves the strip with keep-bar off")

-- The prepare path (book open) still arms the bar as paused.
ms = makeSync(MediaSync.STATE.STOPPED)
ms:pinOverlayChrome()
ok(published == false, "pin publishes paused when stopped")
ok(reserved == 1, "stopped pin still reserves the visible bar's strip")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
