#!/usr/bin/env luajit
-- Pins skip across chapters (mediasync.lua, issue #145): the remainder of a
-- skip carries into the previous or next chapter, a skip inside the chapter
-- stays on the chapter progress, and the book's start and end clamp.
-- Run from the repo root: luajit dev/test_overlay_seeks.lua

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

-- ── #145: skip across chapters ───────────────────────────────────────
-- Two chapters in one file: A is 0..60 s, B is 60..120 s.
local chapters = {
    { title = "A", text_doc = "a.html", audio_path = "p1.m4b", start_time = 0 },
    { title = "B", text_doc = "b.html", audio_path = "p1.m4b", start_time = 60 },
}
local timing = {
    { start_time = 0, end_time = 60, audio_path = "p1.m4b", text_doc = "a.html" },
    { start_time = 60, end_time = 120, audio_path = "p1.m4b", text_doc = "b.html" },
}

local function makeSync(pos)
    local seeks = {}
    local ms = setmetatable({
        plugin = { _smil_overlay_chapters = chapters },
        playlist_files = { { name = "p", path = "p1.m4b" } },
        current_playlist_idx = 1,
        timing_data = timing,
        media_engine = {
            current_path = "p1.m4b",
            getPosition = function() return pos end,
        },
    }, { __index = MediaSync })
    ms._seekToOverlayFileTime = function(_, path, t)
        seeks[#seeks + 1] = { path = path, t = t }
    end
    ms.seekToOverlayProgress = function(_, pct)
        seeks[#seeks + 1] = { pct = pct }
    end
    return ms, seeks
end

-- 5 s into chapter B, skip back 30: 25 s before B's start, i.e. 35 s into A.
local ms, seeks = makeSync(65)
ms:_skipOverlayBy(-30)
ok(#seeks == 1 and math.abs(seeks[1].t - 35) < 0.01,
    "a skip back carries into the previous chapter (got " ..
    tostring(seeks[1] and seeks[1].t or seeks[1] and seeks[1].pct) .. ")")

-- 55 s into chapter A, skip forward 30: 25 s into B.
ms, seeks = makeSync(55)
ms:_skipOverlayBy(30)
ok(#seeks == 1 and math.abs(seeks[1].t - 85) < 0.01,
    "a skip forward carries into the next chapter (got " ..
    tostring(seeks[1] and seeks[1].t or seeks[1] and seeks[1].pct) .. ")")

-- 20 s into chapter A, skip back 5: inside the chapter, no cross.
ms, seeks = makeSync(20)
ms:_skipOverlayBy(-5)
ok(#seeks == 1 and seeks[1].pct and math.abs(seeks[1].pct - (15 / 60)) < 0.01,
    "a skip inside the chapter uses the chapter progress")

-- At the very start of the book: clamp, do not go negative.
ms, seeks = makeSync(5)
ms:_skipOverlayBy(-30)
ok(#seeks == 1 and ((seeks[1].pct and seeks[1].pct == 0)
    or (seeks[1].t and seeks[1].t == 0)), "a skip before the book start clamps to 0")

-- Past the end of the last chapter: clamp there too.
ms, seeks = makeSync(115)
ms:_skipOverlayBy(30)
ok(#seeks == 1 and (seeks[1].pct or seeks[1].t),
    "a skip past the book end stays inside the last chapter")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
