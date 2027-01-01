#!/usr/bin/env luajit
-- Pins the post-start seek rule (main.lua, issue #146): the extra seek 0.8 s
-- after "Play aligned audiobook from here" must be skipped when playback is
-- already running from the requested position, including at faster speeds,
-- and must still fire when the backend ignored the start position.
-- Run from the repo root: luajit dev/test_post_start_seek.lua

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

-- Same arithmetic as the callback in main.lua (started_at read BEFORE
-- getPosition(), window scaled by the speed).
local function shouldSeek(start_position, seek_offset_at_fire, pos_after, speed)
    local started_at = seek_offset_at_fire
    local window = 0.8 * speed + 1.0
    if (pos_after >= start_position - 0.5 and pos_after <= start_position + window)
        or math.abs(started_at - start_position) < 0.25 then
        return false
    end
    return true
end

ok(shouldSeek(7737.76, 7737.76, 7740.30, 1.85) == false,
    "a healthy 1.85x start does not seek again")
ok(shouldSeek(7737.76, 7737.76, 7739.24, 1.85) == false,
    "the 0.8 s of audio at 1.85x stays inside the window")
ok(shouldSeek(7737.76, 7737.76, 7738.60, 1.0) == false,
    "a healthy 1x start does not seek again")
ok(shouldSeek(1000, 1000, 1050, 1.0) == false,
    "a late but plausible position is tolerated")
ok(shouldSeek(1000, 0, 12, 1.0) == true,
    "a backend that ignored the start position is seeked")
ok(shouldSeek(1000, 0, 1002, 3.0) == false,
    "a fast start within the scaled window is not seeked again")
ok(shouldSeek(1000, 0, 1040, 3.0) == true,
    "a fast start long past the scaled window is seeked")
ok(shouldSeek(1000, 1000.1, 1020, 1.0) == false,
    "the remembered start offset still suppresses the seek")
-- A skip right after starting leaves the window; the seek then restores the
-- start position, which is the pre-existing behavior for a real deviation.
ok(shouldSeek(1000, 0, 970, 1.0) == true,
    "a position far from the start still triggers the seek")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
