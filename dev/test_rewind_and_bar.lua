#!/usr/bin/env luajit
-- Unit tests for:
--   1. Auto-rewind on resume (same-file, clamped to 0, cross-part overlay)
--   2. Configurable rewind/forward button amounts and labels
--   3. Read-along (Storyteller / EPUB 3 Media Overlay) previous/next sentence
--      navigation including cross-part boundaries
--   4. Configurable status bar button visibility
--
-- Run from the repo root: luajit dev/test_rewind_and_bar.lua

local function stub()
    local s = {}
    return setmetatable(s, {
        __index = function() return stub() end,
        __call = function() return stub() end,
    })
end
table.insert(package.loaders, 2, function(name)
    return function() return stub() end
end)
package.preload["audiobook_gettext"] = function()
    return function(s) return s end
end

local ABP = dofile("audiobookplayer.lua")
local MediaSync = dofile("mediasync.lua")

local failures = 0
local function check(name, cond, detail)
    if not cond then
        failures = failures + 1
        print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
    else
        print("ok   " .. name)
    end
end

local function makePlugin(settings)
    return {
        getSetting = function(_self, key, default)
            if settings[key] ~= nil then return settings[key] end
            return default
        end,
    }
end

-- ── 1. AudiobookPlayer skip labels & visibility ──────────────────────
do
    local p = setmetatable({
        plugin = makePlugin({
            skip_back_seconds = 10,
            skip_forward_seconds = 15,
            readalong_skip_mode = "time",
        }),
        tts_mode = false,
        overlay_mode = true,
        has_sentences = true,
    }, { __index = ABP })

    check("label: time mode mini back", p:_skipBackLabel(true) == "⏴10", p:_skipBackLabel(true))
    check("label: time mode mini fwd", p:_skipForwardLabel(true) == "15⏵", p:_skipForwardLabel(true))
    check("label: time mode full back", p:_skipBackLabel(false) == "⏴10", p:_skipBackLabel(false))
    check("label: time mode full fwd", p:_skipForwardLabel(false) == "15⏵", p:_skipForwardLabel(false))

    local p_sent = setmetatable({
        plugin = makePlugin({
            skip_back_seconds = 10,
            skip_forward_seconds = 15,
            readalong_skip_mode = "sentence",
        }),
        tts_mode = false,
        overlay_mode = true,
        has_sentences = true,
    }, { __index = ABP })

    check("label: sentence mode mini back", p_sent:_skipBackLabel(true) == "⏴S", p_sent:_skipBackLabel(true))
    check("label: sentence mode mini fwd", p_sent:_skipForwardLabel(true) == "S⏵", p_sent:_skipForwardLabel(true))
    check("label: sentence mode full back", p_sent:_skipBackLabel(false) == "⏴S", p_sent:_skipBackLabel(false))
    check("label: sentence mode full fwd", p_sent:_skipForwardLabel(false) == "S⏵", p_sent:_skipForwardLabel(false))

    -- Standalone audiobook ignores readalong_skip_mode="sentence"
    local p_audio = setmetatable({
        plugin = makePlugin({
            skip_back_seconds = 12,
            skip_forward_seconds = 20,
            readalong_skip_mode = "sentence",
        }),
        tts_mode = false,
        overlay_mode = false,
        has_sentences = false,
    }, { __index = ABP })
    check("label: standalone audiobook uses seconds", p_audio:_skipBackLabel(true) == "⏴12", p_audio:_skipBackLabel(true))
    check("label: standalone audiobook fwd uses seconds", p_audio:_skipForwardLabel(true) == "20⏵", p_audio:_skipForwardLabel(true))

    -- Visibility helper
    check("vis: default visible", ABP.isBarButtonVisible(nil, "skip_back") == true)
    check("vis: hidden skip_back", ABP.isBarButtonVisible({ skip_back = true }, "skip_back") == false)
    check("vis: play always visible", ABP.isBarButtonVisible({ play = true }, "play") == true)
    check("vis: title can be hidden", ABP.isBarButtonVisible({ title = true }, "title") == false)
end

-- ── 2. Auto-rewind on resume ─────────────────────────────────────────
local function makeMediaSync(settings, extra)
    local seeks = {}
    local resumed = 0
    local highlighted = {}
    local engine = {
        BACKENDS = { ANDROID = "android", FFMPEG_PIPE = "ffmpeg_pipe" },
        backend = "ffmpeg_pipe",
        _paused_position = 25,
        _seek_offset = 0,
        getPosition = function(self) return self._paused_position end,
        getDuration = function() return 300 end,
        seek = function(self, secs, mode)
            table.insert(seeks, { secs = secs, mode = mode })
            if mode == "absolute" then
                self._paused_position = secs
                self._seek_offset = secs
            else
                self._paused_position = math.max(0, self._paused_position + secs)
            end
            return true
        end,
        resume = function() resumed = resumed + 1 end,
    }
    local ms = setmetatable({
        STATE = MediaSync.STATE,
        state = MediaSync.STATE.PAUSED,
        plugin = makePlugin(settings),
        media_engine = engine,
        _chain_generation = 1,
        _publishPlayState = function() end,
        _refreshPlaybackTimeUi = function() end,
        _startSyncLoop = function() end,
        _startPositionPoller = function() end,
        _updateHighlightAtTime = function(_self, pos) table.insert(highlighted, pos) end,
    }, { __index = MediaSync })
    if extra then
        for k, v in pairs(extra) do ms[k] = v end
    end
    return ms, seeks, function() return resumed end, highlighted
end

do
    -- Disabled (0 s): no seek on resume
    local ms, seeks, getResumed = makeMediaSync({ auto_rewind_on_resume = 0 })
    ms:resume()
    check("auto-rewind off: no seek", #seeks == 0, #seeks)
    check("auto-rewind off: resumed", getResumed() == 1, getResumed())

    -- 5 s rewind from 25 s -> seeks to 20 s then resumes
    local ms2, seeks2, getResumed2, hl2 = makeMediaSync({ auto_rewind_on_resume = 5 })
    ms2:resume()
    check("auto-rewind 5s: seeked once", #seeks2 == 1 and seeks2[1].secs == 20 and seeks2[1].mode == "absolute",
        seeks2[1] and seeks2[1].secs)
    check("auto-rewind 5s: resumed", getResumed2() == 1)
    check("auto-rewind 5s: highlight updated to 20", hl2[1] == 20, hl2[1])

    -- Clamp at 0 when paused position < rewind
    local ms3, seeks3 = makeMediaSync({ auto_rewind_on_resume = 10 })
    ms3.media_engine._paused_position = 4
    ms3:resume()
    check("auto-rewind clamp 0", #seeks3 == 1 and seeks3[1].secs == 0, seeks3[1] and seeks3[1].secs)

    -- Cross-part overlay auto-rewind when resume_pos < rewind
    local overlay_skips = {}
    local ms4, seeks4, getResumed4 = makeMediaSync({ auto_rewind_on_resume = 10 }, {
        overlay_mode = true,
        _overlayChapterProgress = function() return 120, 600 end,
        _skipOverlayBy = function(_self, delta)
            table.insert(overlay_skips, delta)
            return true
        end,
    })
    ms4.media_engine._paused_position = 3
    ms4:resume()
    check("auto-rewind cross-part overlay", #overlay_skips == 1 and overlay_skips[1] == -10, overlay_skips[1])
    check("auto-rewind cross-part sets PLAYING", ms4.state == MediaSync.STATE.PLAYING)
    check("auto-rewind cross-part skips redundant engine:resume", getResumed4() == 0)
end

-- ── 3. Read-along sentence navigation & cross-part jumps ─────────────
do
    local file_jumps = {}
    local plugin = makePlugin({
        skip_back_seconds = 15,
        skip_forward_seconds = 20,
        readalong_skip_mode = "sentence",
    })
    plugin._smil_by_file = {
        ["part1.mp4"] = { timing = {
            { start_time = 0, end_time = 5, text = "p1 s1" },
            { start_time = 5, end_time = 10, text = "p1 s2" },
        } },
        ["part2.mp4"] = { timing = {
            { start_time = 0, end_time = 4, text = "p2 s1" },
            { start_time = 4, end_time = 9, text = "p2 s2" },
            { start_time = 9, end_time = 14, text = "p2 s3" },
        } },
        ["part3.mp4"] = { timing = {
            { start_time = 0.5, end_time = 6, text = "p3 s1" },
        } },
    }
    local ms, seeks, _getRes, hl = makeMediaSync({}, {
        plugin = plugin,
        overlay_mode = true,
        playlist_files = {
            { name = "Part 1", path = "part1.mp4" },
            { name = "Part 2", path = "part2.mp4" },
            { name = "Part 3", path = "part3.mp4" },
        },
        current_playlist_idx = 2,
        timing_data = plugin._smil_by_file["part2.mp4"].timing,
        _current_sentence_idx = 2,
        _seekToOverlayFileTime = function(_self, path, t)
            table.insert(file_jumps, { path = path, t = t })
        end,
    })

    check("isReadAlongSentenceSkip true", ms:isReadAlongSentenceSkip() == true)
    check("getSkipBackSeconds 15", ms:getSkipBackSeconds() == 15)
    check("getSkipForwardSeconds 20", ms:getSkipForwardSeconds() == 20)

    -- Next sentence within part2: idx 2 -> idx 3 (start_time = 9)
    ms:nextSentence()
    check("nextSentence within part", seeks[#seeks].secs == 9, seeks[#seeks].secs)
    check("nextSentence highlights immediately", hl[#hl] == 9, hl[#hl])

    -- Next sentence past end of part2 -> jumps to part3 first sentence (0.5)
    ms._current_sentence_idx = 3
    ms:nextSentence()
    check("nextSentence crosses to next part",
        #file_jumps == 1 and file_jumps[1].path == "part3.mp4" and file_jumps[1].t == 0.5,
        file_jumps[1] and (file_jumps[1].path .. "@" .. tostring(file_jumps[1].t)))

    -- Prev sentence before start of part2 -> jumps to part1 last sentence (5)
    ms._current_sentence_idx = 1
    ms:prevSentence()
    check("prevSentence crosses to prev part",
        #file_jumps == 2 and file_jumps[2].path == "part1.mp4" and file_jumps[2].t == 5,
        file_jumps[2] and (file_jumps[2].path .. "@" .. tostring(file_jumps[2].t)))
end


-- ── 4. MediaSync pause_on_menu (overlay / dictionary auto-pause) ─────
do
    -- User-initiated pause must NOT be overridden by auto-resume
    local ms, _s, getRes = makeMediaSync({ auto_rewind_on_resume = 0 })
    ms.state = MediaSync.STATE.PLAYING
    ms:pause(false) -- manual pause
    check("manual pause sets _user_paused", ms._user_paused == true)
    ms:resume(true) -- auto-resume should be ignored
    check("auto-resume ignored after manual pause", ms.state == MediaSync.STATE.PAUSED and getRes() == 0)
    ms:resume(false) -- manual resume succeeds
    check("manual resume clears _user_paused", ms.state == MediaSync.STATE.PLAYING and ms._user_paused == false)

    -- Auto-pause (menu/dictionary) DOES allow auto-resume
    local ms2, _s2, getRes2 = makeMediaSync({ auto_rewind_on_resume = 0 })
    ms2.state = MediaSync.STATE.PLAYING
    ms2:pause(true) -- auto pause
    check("auto pause does not set _user_paused", not ms2._user_paused)
    ms2:resume(true) -- auto resume succeeds
    check("auto-resume works after auto-pause", ms2.state == MediaSync.STATE.PLAYING and getRes2() == 1)
end

if failures > 0 then
    print(failures .. " failure(s)")
    os.exit(1)
end
print("all passed")
