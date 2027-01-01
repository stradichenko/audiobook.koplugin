#!/usr/bin/env luajit
-- Pins the duration fallback (mediasync.lua, issue #144): when the probe
-- fails, the duration is the LAST timing entry's end_time, which is the end
-- of the file, not the first sentence's seconds.
-- Run from the repo root: luajit dev/test_duration_fallback.lua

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
package.preload["ui/time"] = function()
    return {
        now = function() return 100 end,
        s = function(x) return x end,
        to_ms = function(x) return x * 1000 end,
        to_s = function(x) return x / 1000 end,
    }
end

local scheduled = {}
package.preload["ui/uimanager"] = function()
    return {
        show = function() end,
        scheduleIn = function(_, _d, fn) scheduled[#scheduled + 1] = fn end,
        unschedule = function() end,
        getTime = function() return 0 end,
        nextTick = function() end,
    }
end

local MediaSync = dofile("mediasync.lua")

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

-- ── #144: duration fallback ──────────────────────────────────────────
-- start() with a working engine: the duration probe returned nil, so the
-- fallback must pick the last timing entry's end (the file's end), not the
-- first sentence's 17 s.
local played = false
local engine = {
    load = function() return true end,
    current_duration = 0,
    probeDuration = function() return nil end,
    setVolume = function() end,
    play = function() played = true; return true end,
    getPosition = function() return 0 end,
    getDuration = function() return 0 end,
    isPlaying = function() return true end,
    isPaused = function() return false end,
    setSpeed = function() end,
    position_latency_s = 0,
}
local ms2 = setmetatable({
    plugin = { getSetting = function() return 100 end },
    STATE = MediaSync.STATE,
    state = MediaSync.STATE.STOPPED,
    media_engine = engine,
    _chain_generation = 1,
}, { __index = MediaSync })
ms2.showPlaybackBar = function() end
ms2._refreshPlaybackTimeUi = function() end
ms2._reserveMiniBarSpace = function() end
ms2._publishPlayState = function() end
ms2._startSyncLoop = function() end
ms2._startPositionPoller = function() end
local ok_start = ms2:start("p1.m4b", {
    { start_time = 0, end_time = 17.26, audio_path = "p1.m4b" },
    { start_time = 17.26, end_time = 7200, audio_path = "p1.m4b" },
}, {}, nil, { { name = "p", path = "p1.m4b" } }, "p1.m4b", 0, {})
ok(ok_start == true, "start accepts a timing slice")
ok(engine.current_duration == 7200,
    "the duration falls back to the last entry, not the first sentence (got " ..
    tostring(engine.current_duration) .. ")")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
