#!/usr/bin/env luajit
-- Pins the Android dead-player recovery (issue #141):
--   * the startup grace never locks the wall clock over a dead player;
--   * resume() refuses a dead player so the engine restarts it;
--   * the engine halves the excess above 1x and restarts at the same position,
--     keeping the requested speed as the playback setting;
--   * a refused live speed is not kept.
-- Run from the repo root: luajit dev/test_android_speed_recovery.lua

local function stub()
    return setmetatable({}, {
        __index = function() return stub() end,
        __call = function() return stub() end,
    })
end

package.preload["logger"] = function()
    local t = {}
    for _, name in ipairs({ "warn", "dbg", "err", "info" }) do t[name] = function() end end
    return t
end
package.preload["device"] = function()
    return { isAndroid = function() return true end, screen = stub() }
end
package.preload["audiobook_gettext"] = function()
    return function(s) return s end
end
local now = 0
package.preload["ui/time"] = function()
    return { to_ms = function(x) return x * 1000 end, s = function(x) return x end }
end
package.preload["ui/uimanager"] = function()
    return {
        getTime = function() return now end,
        scheduleIn = function(_, _delay, fn) return fn end,
        unschedule = function() end,
    }
end
table.insert(package.loaders, 2, function()
    return function() return stub() end
end)

local AndroidPlayer = dofile("androidplayer.lua")
-- mediaengine derives its plugin root from the chunk name; loadstring with
-- an @ name makes that resolve to the current directory.
local mf = assert(io.open("mediaengine.lua", "r"))
local msrc = mf:read("*a")
mf:close()
local MediaEngine = assert(loadstring(msrc, "@./mediaengine.lua"))()

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

-- ── The startup grace ────────────────────────────────────────────────
local function makePlayer(mp_playing)
    local p = setmetatable({
        _mp_ref = {},
        _method = { isPlaying = {} },
        _android = {
            app = { activity = { vm = {} } },
            jni = { context = function(_, _vm, fn) return fn({ env = { stub() } }) end },
        },
        _start_seek_ms = 1000,
        -- now = 1 s, so the start is 350 ms old: the grace window.
        _wall_start = 0.65,
        _paused = false,
    }, { __index = AndroidPlayer })
    function p:_queryMpIsPlaying() return mp_playing end
    function p:_reanchorWallToMs(pos) self._wall_start = 1; self._start_seek_ms = pos end
    return p
end

local p = makePlayer(false)
now = 1
ok(p:_tryLockWallClock(nil) == false, "dead player does not lock the wall clock")
ok(p._dead == true, "dead player is marked dead")
ok(p:isPlaying() == false, "dead player does not report playing")
ok(p:resume() == false, "dead player refuses resume")

p = makePlayer(true)
ok(p:_tryLockWallClock(nil) == true, "a slow start still locks after the grace")
ok(not p._dead, "a slow start is not marked dead")

-- ── The engine restart ───────────────────────────────────────────────
local restarts, notified
local function makeEngine(speed)
    restarts, notified = {}, {}
    local e = setmetatable({
        _playback_speed = speed,
        _seek_offset = 6308.56,
        play_generation = 3,
        current_path = "/books/a.m4b",
        is_playing = true,
        _android_player = {
            lastKnownPositionMs = function() return 6308560 end,
            stop = function() end,
            _dead = true,
        },
        plugin = {
            setSetting = function() end,
            on_media_speed_recovered = function(_, req, act)
                notified[#notified + 1] = { requested = req, actual = act }
            end,
        },
    }, { __index = MediaEngine })
    function e:play()
        restarts[#restarts + 1] = {
            speed = self._playback_speed,
            seek = self._seek_offset,
        }
        return true
    end
    return e
end

local e = makeEngine(2.0)
e:_androidRecoverDeadPlayer(3)
ok(#restarts == 1, "2x restarts once")
ok(restarts[1].speed == 1.5, "2x restarts at 1.5x (excess halved)")
ok(math.abs(restarts[1].seek - 6308.56) < 0.01, "restart keeps the position")
ok(#notified == 1 and notified[1].requested == 2.0 and notified[1].actual == 1.5,
    "recovery is reported once")

e = makeEngine(3.0)
e:_androidRecoverDeadPlayer(3)
ok(restarts[1].speed == 2.0, "3x restarts at 2x")
e = makeEngine(1.4)
e:_androidRecoverDeadPlayer(3)
ok(restarts[1].speed == 1.2, "1.4x restarts at 1.2x")

-- No excess left to remove: fail instead of restarting forever.
e = makeEngine(1.0)
local failed
e._on_fail = function(err) failed = err end
e:_androidRecoverDeadPlayer(3)
ok(#restarts == 0 and failed == "android playback failed to start",
    "1x does not retry")

-- A stale generation must not restart anything.
e = makeEngine(2.0)
e:_androidRecoverDeadPlayer(99)
ok(#restarts == 0, "stale generation does not restart")

-- ── A refused live speed is not kept ─────────────────────────────────
local player = setmetatable({
    _speed = 1.0,
    _playing = true,
    _wall_start = 0,
    _paused = false,
    _mp_ref = {},
    _android = {
        app = { activity = { vm = {} } },
        jni = { context = function(_, _vm, fn) return fn({ env = stub() }) end },
    },
    _method = { start = {} },
}, { __index = AndroidPlayer })
function player:_wallPositionMs() return 1000 end
function player:_reanchorWallToMs() end
function player:_applySpeedEnv() return false end
local kept = player:setSpeed(2.0)
ok(kept == 1.0, "a refused live speed keeps the old rate")
ok(player._speed == 1.0, "wall clock stays on the rate that is playing")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
