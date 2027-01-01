#!/usr/bin/env luajit
-- Pins the embedded-narration resume realign (mediasync.lua): a resume after
-- the reader moved to another page starts from that page, while a same-page
-- resume keeps the normal pause mark and auto-rewind, and an auto-resume
-- (menu or dictionary closing) never realigns.
-- Run from the repo root: luajit dev/test_page_realign.lua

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
local shown = {}
package.preload["ui/uimanager"] = function()
    return {
        show = function(_, w) shown[#shown + 1] = w end,
        scheduleIn = function() end,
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

local page, started, resumed, seeks
local function makeSync(opts)
    opts = opts or {}
    page = opts.page or 10
    started, resumed, seeks = nil, 0, {}
    local doc = {
        getXPointer = function() return "xp" end,
        getPageFromXPointer = function() return page end,
    }
    local plugin = {
        ui = { document = doc, view = { state = { page = page } } },
        getSetting = function(_, key, default)
            if key == "auto_rewind_on_resume" then return opts.rewind or 0 end
            return default
        end,
        startMediaPlayback = function(_, o) started = o or {} end,
    }
    local engine = {
        BACKENDS = { ANDROID = "android" },
        backend = "ffmpeg_pipe",
        current_path = "part1.mp4",
        is_paused = false,
        _paused_position = 25,
        _seek_offset = 0,
        getPosition = function(self) return self._paused_position end,
        getDuration = function() return 300 end,
        seek = function(self, secs, mode)
            seeks[#seeks + 1] = { secs = secs, mode = mode }
            self._paused_position = secs
            self._seek_offset = secs
            return true
        end,
        pause = function(self) self.is_paused = true end,
        resume = function(self) self.is_paused = false; resumed = resumed + 1 end,
    }
    local ms = setmetatable({
        STATE = MediaSync.STATE,
        state = MediaSync.STATE.PLAYING,
        overlay_mode = opts.overlay ~= false,
        plugin = plugin,
        media_engine = engine,
        _chain_generation = 1,
        _publishPlayState = function() end,
        _refreshPlaybackTimeUi = function() end,
        _startSyncLoop = function() end,
        _startPositionPoller = function() end,
        _updateHighlightAtTime = function() end,
    }, { __index = MediaSync })
    return ms
end

-- Same page: normal resume, no realign.
local ms = makeSync({ page = 10 })
ms:pause()
ms:resume()
ok(started == nil, "same page does not realign")
ok(resumed == 1, "same page resumes the engine")

-- Reader turned pages while paused: start from the new page.
ms = makeSync({ page = 10 })
ms:pause()
page = 12
ms:resume()
ok(started and started.from_page == true, "changed page starts from the visible page")
ok(resumed == 0, "changed page does not resume the old mark")

-- Auto-resume (menu/dictionary) never realigns.
ms = makeSync({ page = 10 })
ms:pause(true)
page = 12
ms:resume(true)
ok(started == nil, "auto-resume does not realign")
ok(resumed == 1, "auto-resume resumes the engine")

-- Standalone audiobooks have no page to realign to.
ms = makeSync({ page = 10, overlay = false })
ms:pause()
page = 12
ms:resume()
ok(started == nil, "standalone audiobook does not realign")
ok(resumed == 1, "standalone audiobook resumes the engine")

-- Same page still honours auto-rewind (the setting is not disabled for
-- embedded narration).
ms = makeSync({ page = 10, rewind = 5 })
ms:pause()
ms:resume()
ok(#seeks == 1 and seeks[1].secs == 20 and seeks[1].mode == "absolute",
    "same page keeps auto-rewind")

-- A speed the output refuses (issue #141): the bar shows the rate that is
-- playing and a message explains the change.
local function makeSpeedSync(applied)
    local bar_speed
    local mspeed = setmetatable({
        STATE = MediaSync.STATE,
        media_engine = { setSpeed = function(_, _s) return applied end },
        playback_bar = { updateSpeed = function(_, s) bar_speed = s end },
    }, { __index = MediaSync })
    return mspeed, function() return bar_speed end
end

shown = {}
local mspeed, bar_speed = makeSpeedSync(1.5)
mspeed:setSpeed(2.0)
ok(bar_speed() == 1.5, "bar shows the rate that is playing")
ok(#shown == 1, "a refused speed shows a message")

shown = {}
mspeed, bar_speed = makeSpeedSync(1.5)
mspeed:setSpeed(1.5)
ok(bar_speed() == 1.5 and #shown == 0, "an applied speed is silent")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
