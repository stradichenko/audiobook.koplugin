#!/usr/bin/env luajit
-- Pins the Kindle ffmpeg-stream playback-speed path (mediaengine.lua).
-- Run from the repo root: luajit dev/test_kindle_speed_position.lua
--
-- The Kindle system-gst pipeline feeds mixersink from bundled-ffmpeg output.
-- Three things have to line up for a speed change to both take effect and
-- keep the highlight on the narrator:
--   * the decode carries atempo/volume before adelay/apad (adelay and apad
--     must stay in the output timeline so the BT lead-in keeps its length),
--   * ffmpeg's -progress out_time is the OUTPUT timeline, so getPosition()
--     scales it back to book seconds with the rate the running stream was
--     spawned at (setSpeed has already stored the new rate by then),
--   * position_latency_s is in the same book-second unit.

local scheduled = {}

package.preload["device"] = function() return {} end
package.preload["logger"] = function()
    local t = {}
    for _, name in ipairs({ "warn", "dbg", "err", "info" }) do
        t[name] = function() end
    end
    return t
end
package.preload["ui/time"] = function()
    return { to_ms = function(x) return x * 1000 end, s = function(x) return x end }
end
package.preload["audiobook_gettext"] = function()
    return function(s) return s end
end
package.preload["ui/uimanager"] = function()
    return {
        getTime = function() return 0 end,
        scheduleIn = function(_, _, fn)
            scheduled[#scheduled + 1] = fn
        end,
        unschedule = function() end,
        show = function() end,
    }
end

local here = (arg and arg[0]):gsub("[^/]+$", "")
local MediaEngine = dofile(here .. "../mediaengine.lua")

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

-- An engine parked on the Kindle system-gst backend.  _spawnTracked captures
-- the command instead of running it.
local spawned
local function engine(rate, volume, seek)
    local E = setmetatable({
        backend = MediaEngine.BACKENDS.KINDLE_GST_PLAY,
        current_path = "/books/x.m4b",
        play_generation = 7,
        _playback_speed = rate,
        _volume = volume,
        _seek_offset = seek,
        _getTempDir = function() return "/tmp" end,
        _findFfmpeg = function() return "/usr/bin/ffmpeg" end,
        _killOrphanKindleGstPipelines = function() end,
        _isAppleAirPodsHeadset = function() return false end,
        _kindleA2dpRouteUp = function() return true end,
        _startA2dpWatchdog = function() end,
        _spawnTracked = function(_, cmd)
            spawned = cmd
            return true
        end,
        commandExists = function(_, cmd) return cmd == "gst-launch-1.0" end,
    }, { __index = MediaEngine })
    MediaEngine._takeMusicFocusOnce = function() end
    MediaEngine._clearMusicFocusFlag = function() end
    return E
end

-- 1. Speed + volume go in front of adelay/apad.
local E = engine(1.5, 0.5, 100)
ok(E:_playSystemGstLaunchFfmpeg(7) == true, "ffmpeg pipeline launches")
ok(spawned and spawned:find("%-af atempo=1%.500,volume=0%.500,adelay=500:all=1,apad=pad_dur=1%.0"),
    "atempo and volume precede adelay/apad")
ok(spawned and spawned:find("%-ss 100%.000"), "seek is the book position")
ok(E._progress_stream_rate == 1.5, "running stream rate recorded")
ok(E.position_latency_s == 2.7 * 1.5, "latency scaled into book seconds")
ok(E._progress_adelay_s == 0.5, "adelay kept in output seconds")

-- 2. Unity speed/volume: the command is the pre-speed one.
E = engine(1.0, 1.0, 100)
E:_playSystemGstLaunchFfmpeg(7)
ok(spawned and spawned:find("%-af adelay=500:all=1,apad=pad_dur=1%.0"),
    "no filter chain at 1x")
ok(spawned and not spawned:find("atempo"), "no atempo at 1x")
ok(E._progress_stream_rate == 1.0, "1x stream rate recorded")
ok(E.position_latency_s == 2.7, "latency unscaled at 1x")

-- 3. Speeds above 2x chain two atempo stages.
E = engine(2.4, 1.0, 0)
E:_playSystemGstLaunchFfmpeg(7)
ok(spawned and spawned:find("%-af atempo=2%.0,atempo=1%.200,adelay="),
    "2.4x chains atempo stages before adelay")

-- 4. Position: out_time is the output timeline, so book seconds are
--    (out_time - adelay) * rate on top of the seek offset.
local function position(rate, out_time_text)
    local path = os.tmpname()
    local f = assert(io.open(path, "w"))
    f:write("progress=continue\nout_time=" .. out_time_text .. "\nprogress=continue\n")
    f:close()
    local P = engine(rate, 1.0, 100)
    P.is_playing = true
    P.is_paused = false
    P._waiting_for_bt = false
    P._use_progress_position = true
    P._progress_file = path
    P._progress_adelay_s = 0.5
    P._progress_stream_rate = rate
    local pos = P:getPosition()
    os.remove(path)
    return pos
end

ok(math.abs(position(1.5, "00:00:12.500000") - (100 + 12.0 * 1.5)) < 0.001,
    "1.5x converts output time to book seconds")
ok(math.abs(position(1.0, "00:00:12.500000") - (100 + 12.0)) < 0.001,
    "1x leaves the position unchanged")
ok(math.abs(position(0.5, "00:00:12.500000") - (100 + 12.0 * 0.5)) < 0.001,
    "0.5x converts output time to book seconds")
ok(math.abs(position(2.0, "00:00:00.200000") - 100) < 0.001,
    "lead-in silence holds at the seek offset")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
