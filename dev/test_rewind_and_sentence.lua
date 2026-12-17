#!/usr/bin/env luajit
-- Unit tests for Batch 1 of PR 136:
--   1. Configurable rewind/forward amounts and their labels
--   2. Auto-rewind on user resume: same-file, clamped, cross-part
--   3. Auto-resume after a menu/dictionary must NOT rewind
--   4. Read-along previous/next sentence, including cross-part boundaries
--   5. MediaSync pause-on-menu: user pause is not overridden
--
-- Run from the repo root: luajit dev/test_rewind_and_sentence.lua

local function stub()
    local s = {}
    return setmetatable(s, {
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

-- ── 1. Skip labels ───────────────────────────────────────────────────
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

    check("label: time mode back", p:_skipBackLabel() == "⏴10", p:_skipBackLabel())
    check("label: time mode forward", p:_skipForwardLabel() == "15⏵", p:_skipForwardLabel())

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
    check("label: sentence mode back", p_sent:_skipBackLabel() == "⏴S", p_sent:_skipBackLabel())
    check("label: sentence mode forward", p_sent:_skipForwardLabel() == "S⏵", p_sent:_skipForwardLabel())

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
    check("label: standalone audiobook keeps seconds", p_audio:_skipBackLabel() == "⏴12",
        p_audio:_skipBackLabel())
    check("label: standalone audiobook forward keeps seconds", p_audio:_skipForwardLabel() == "20⏵",
        p_audio:_skipForwardLabel())
end

-- ── 2. Auto-rewind on user resume ────────────────────────────────────
local function makeMediaSync(settings, extra)
    local seeks = {}
    local resumed = 0
    local highlighted = {}
    local engine = {
        BACKENDS = { ANDROID = "android", FFMPEG_PIPE = "ffmpeg_pipe" },
        backend = "ffmpeg_pipe",
        current_path = "part1.mp4",
        is_paused = false,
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
        pause = function(self) self.is_paused = true end,
        resume = function(self) self.is_paused = false; resumed = resumed + 1 end,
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
    local ms, seeks, getResumed = makeMediaSync({ auto_rewind_on_resume = 0 })
    ms:resume()
    check("rewind off: no seek", #seeks == 0, #seeks)
    check("rewind off: resumed", getResumed() == 1, getResumed())

    local ms2, seeks2, getResumed2, hl2 = makeMediaSync({ auto_rewind_on_resume = 5 })
    ms2:resume()
    check("rewind 5s: seeks to 20 absolute", #seeks2 == 1 and seeks2[1].secs == 20
        and seeks2[1].mode == "absolute", seeks2[1] and seeks2[1].secs)
    check("rewind 5s: resumed", getResumed2() == 1)
    check("rewind 5s: highlight at 20", hl2[1] == 20, hl2[1])

    local ms3, seeks3 = makeMediaSync({ auto_rewind_on_resume = 10 })
    ms3.media_engine._paused_position = 4
    ms3:resume()
    check("rewind clamps at 0", #seeks3 == 1 and seeks3[1].secs == 0, seeks3[1] and seeks3[1].secs)
end

-- ── 3. Auto-resume must not rewind ───────────────────────────────────
do
    local ms, seeks, getResumed = makeMediaSync({ auto_rewind_on_resume = 30 })
    ms.state = MediaSync.STATE.PLAYING
    ms:pause(true)               -- menu or dictionary opens
    check("auto-pause does not set user_paused", not ms._user_paused)
    ms:resume(true)              -- it closes
    check("auto-resume: no rewind seek", #seeks == 0, #seeks)
    check("auto-resume: engine resumed", getResumed() == 1, getResumed())
end

-- ── 4. Cross-part rewinds ────────────────────────────────────────────
do
    -- Same-file target (the chapter starts in this part): the skip only
    -- seeks, so the engine must be resumed explicitly.
    local resumed_engine = 0
    local ms, seeks, getResumed = makeMediaSync({ auto_rewind_on_resume = 10 }, {
        overlay_mode = true,
        _overlayChapterProgress = function() return 3, 600 end,
        _skipOverlayBy = function(self, delta)
            -- Same file, engine stays paused after the seek.
            self.media_engine.is_paused = true
            self.media_engine._paused_position = 0
            return true
        end,
    })
    local engine = ms.media_engine
    engine._paused_position = 3
    engine.is_paused = true
    local orig_resume = engine.resume
    engine.resume = function(self) resumed_engine = resumed_engine + 1; orig_resume(self) end
    ms:resume()
    check("same-file cross rewind resumes the engine", resumed_engine == 1, resumed_engine)
    check("same-file cross rewind leaves state PLAYING", ms.state == MediaSync.STATE.PLAYING)

    -- Cross-file target: _playAudioFile starts the new part, so no extra
    -- resume is needed and must not be issued.
    local ms2, _s2 = makeMediaSync({ auto_rewind_on_resume = 10 }, {
        overlay_mode = true,
        _overlayChapterProgress = function() return 120, 600 end,
        _skipOverlayBy = function(self, delta)
            self.media_engine.current_path = "part0.mp4"
            self.media_engine.is_paused = false
            return true
        end,
    })
    local engine2 = ms2.media_engine
    engine2._paused_position = 3
    engine2.is_paused = true
    local resumed2 = 0
    local orig_resume2 = engine2.resume
    engine2.resume = function(self) resumed2 = resumed2 + 1; orig_resume2(self) end
    ms2:resume()
    check("cross-file rewind does not double-resume", resumed2 == 0, resumed2)
    check("cross-file rewind leaves state PLAYING", ms2.state == MediaSync.STATE.PLAYING)
end

-- ── 5. Read-along sentence navigation ────────────────────────────────
do
    local file_jumps = {}
    local plugin = makePlugin({
        skip_back_seconds = 15,
        skip_forward_seconds = 20,
        readalong_skip_mode = "sentence",
    })
    plugin._smil_by_file = {
        ["part1.mp4"] = { timing = {
            { start_time = 0, end_time = 5 }, { start_time = 5, end_time = 10 },
        } },
        ["part2.mp4"] = { timing = {
            { start_time = 0, end_time = 4 }, { start_time = 4, end_time = 9 },
            { start_time = 9, end_time = 14 },
        } },
        ["part3.mp4"] = { timing = { { start_time = 0.5, end_time = 6 } } },
    }
    local ms, seeks, _r, hl = makeMediaSync({}, {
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

    check("isReadAlongSentenceSkip", ms:isReadAlongSentenceSkip() == true)
    check("getSkipBackSeconds", ms:getSkipBackSeconds() == 15)
    check("getSkipForwardSeconds", ms:getSkipForwardSeconds() == 20)

    ms:nextSentence()
    check("next sentence within part seeks to 9", seeks[#seeks].secs == 9, seeks[#seeks].secs)
    check("next sentence highlights immediately", hl[#hl] == 9, hl[#hl])

    ms._current_sentence_idx = 3
    ms:nextSentence()
    check("next crosses to next part", #file_jumps == 1 and file_jumps[1].path == "part3.mp4"
        and file_jumps[1].t == 0.5, file_jumps[1] and (file_jumps[1].path .. "@" .. file_jumps[1].t))

    ms._current_sentence_idx = 1
    ms:prevSentence()
    check("prev crosses to prev part", #file_jumps == 2 and file_jumps[2].path == "part1.mp4"
        and file_jumps[2].t == 5, file_jumps[2] and (file_jumps[2].path .. "@" .. file_jumps[2].t))
end

-- ── 6. Pause-on-menu flags ───────────────────────────────────────────
do
    local ms, _s, getRes = makeMediaSync({ auto_rewind_on_resume = 0 })
    ms.state = MediaSync.STATE.PLAYING
    ms:pause(false)              -- manual pause
    check("manual pause sets user_paused", ms._user_paused == true)
    ms:resume(true)              -- menu close must not override it
    check("auto-resume ignored after manual pause",
        ms.state == MediaSync.STATE.PAUSED and getRes() == 0)
    ms:resume(false)
    check("manual resume clears user_paused",
        ms.state == MediaSync.STATE.PLAYING and ms._user_paused == false)

    local ms2, _s2, getRes2 = makeMediaSync({ auto_rewind_on_resume = 0 })
    ms2.state = MediaSync.STATE.PLAYING
    ms2:pause(true)
    check("auto pause does not set user_paused", not ms2._user_paused)
    ms2:resume(true)
    check("auto-resume works after auto-pause",
        ms2.state == MediaSync.STATE.PLAYING and getRes2() == 1)
end

if failures > 0 then
    print(failures .. " failure(s)")
    os.exit(1)
end
print("all passed")
