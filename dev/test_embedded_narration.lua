#!/usr/bin/env luajit
-- Pins the embedded-narration gesture and the silent-preparation path
-- (main.lua):
--   * the gesture plays/pauses only embedded narration, never TTS;
--   * a stopped session starts at the visible page (from_page);
--   * arming the bar on book open neither saves a new position nor moves
--     the reader;
--   * a page with no narration still falls back to the next narrated
--     document before giving up.
-- Run from the repo root: luajit dev/test_embedded_narration.lua

local function stub()
    return setmetatable({}, {
        __index = function() return stub() end,
        __call = function() return stub() end,
    })
end

package.preload["ui/widget/container/widgetcontainer"] = function()
    local WC = {}
    function WC:extend(o)
        o = o or {}
        return setmetatable(o, { __index = self })
    end
    return WC
end
package.preload["logger"] = function()
    local t = {}
    for _, name in ipairs({ "warn", "dbg", "err", "info" }) do t[name] = function() end end
    return t
end
package.preload["audiobook_gettext"] = function()
    return function(s) return s end
end
package.preload["libs/libkoreader-lfs"] = function()
    return { attributes = function() return nil end }
end
table.insert(package.loaders, 2, function()
    return function() return stub() end
end)

local Audiobook = dofile("main.lua")

-- Module-level upvalues (UIManager, InfoMessage) are assigned by init();
-- point the ones under test at recorders instead.
local shown = {}
local function setUpvalue(fn, name, value)
    for i = 1, 80 do
        local n = debug.getupvalue(fn, i)
        if not n then return false end
        if n == name then debug.setupvalue(fn, i, value); return true end
    end
    return false
end
local scheduled = {}
local ui_stub = {
    show = function(_, o) shown[#shown + 1] = o end,
    scheduleIn = function(_, _delay, fn) scheduled[#scheduled + 1] = fn end,
    nextTick = function() end,
    close = function() end,
}
for _, fn in ipairs({
        Audiobook.onAudiobookToggleEmbedded,
        Audiobook.onAudiobookToggleBar,
        Audiobook.on_media_speed_recovered,
        Audiobook._startSmilPlayback,
    }) do
    setUpvalue(fn, "UIManager", ui_stub)
    setUpvalue(fn, "InfoMessage", { new = function(_, o) return o end })
end
setUpvalue(Audiobook.on_media_speed_recovered, "T", function(text, ...)
    local args = { ... }
    return (text:gsub("%%(%d+)", function(n) return tostring(args[tonumber(n)] or "") end))
end)

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

-- ── Gesture handler ──────────────────────────────────────────────────
local calls
local function makeSync(state, overlay)
    return {
        STATE = { STOPPED = "stopped", PLAYING = "playing", PAUSED = "paused" },
        state = state,
        overlay_mode = overlay,
        isPlaying = function(self) return self.state == "playing" end,
        isPaused = function(self) return self.state == "paused" end,
    }
end
local function makePlugin(sync, opts)
    opts = opts or {}
    local p = setmetatable({
        _init_ok = true,
        media_sync = sync,
        ui = opts.ui or { document = {}, rolling = {} },
    }, { __index = Audiobook })
    function p:_hasMediaOverlays() return opts.overlays == true end
    function p:pauseReadAlong() calls.pause = (calls.pause or 0) + 1 end
    function p:resumeReadAlong() calls.resume = (calls.resume or 0) + 1 end
    function p:startMediaPlayback(o) calls.start = o or {} end
    return p
end

calls = {}
makePlugin(makeSync("playing", true), { overlays = true }):onAudiobookToggleEmbedded()
ok(calls.pause == 1 and calls.resume == nil and calls.start == nil,
    "gesture pauses embedded narration")

calls = {}
makePlugin(makeSync("paused", true), { overlays = true }):onAudiobookToggleEmbedded()
ok(calls.resume == 1 and calls.pause == nil and calls.start == nil,
    "gesture resumes embedded narration")

calls = {}
makePlugin(makeSync("stopped", true), { overlays = true }):onAudiobookToggleEmbedded()
ok(calls.start and calls.start.from_page == true,
    "gesture starts a stopped session from the visible page")

calls = {}
shown = {}
makePlugin(makeSync("stopped", false), { overlays = false }):onAudiobookToggleEmbedded()
ok(calls.start == nil and #shown == 1, "gesture refuses a book without narration")
ok(shown[1] and tostring(shown[1].text):find("embedded narration", 1, true) ~= nil,
    "gesture explains why nothing started")

calls = {}
makePlugin(makeSync("playing", false), { overlays = false }):onAudiobookToggleEmbedded()
ok(calls.pause == nil and calls.resume == nil and calls.start == nil,
    "gesture leaves a standalone audiobook alone")

-- ── Silent preparation and the no-narration fallback ────────────────
local function makeSmilPlugin(opts)
    local rec = { saved = 0, navigated = 0, refreshed = 0, started = nil }
    local doc = {
        getXPointer = function() return opts.xpointer or "DocFragment[1]" end,
        getPageFromXPointer = function() return 1 end,
        getNormalizedXPointer = function(_, id) return "#" .. id end,
    }
    local p = setmetatable({
        ui = { document = doc, rolling = {} },
        _smil_doc_path = "/books/a.epub",
        _smil_parser = { _spine_hrefs = opts.spine or {}, _chapter_titles = {} },
        _smil_timing_data = opts.timing,
        _smil_epub_fp = "1:1",
        media_sync = {
            overlay_mode = true,
            start = function(_, first, _timing, _chapters, _cover, _playlist, _orig, start_position, o)
                rec.started = {
                    first = first,
                    start_position = start_position,
                    prepare_only = o and o.prepare_only,
                }
                return true
            end,
            navigateToSentenceEntry = function() rec.navigated = rec.navigated + 1 end,
            navigateToSentenceAtTime = function() rec.navigated = rec.navigated + 1 end,
            _refreshPlaybackTimeUi = function() rec.refreshed = rec.refreshed + 1 end,
            pinOverlayChrome = function() end,
        },
    }, { __index = Audiobook })
    function p:_saveAlignedPosition() rec.saved = rec.saved + 1 end
    function p:_getSavedAlignedPosition() return opts.saved_pos, nil, opts.saved_audio, nil end
    function p:_resumeEntryFromSave() return opts.saved_entry end
    function p:_entryOnCurrentPage() return opts.page_entry end
    function p:_ensureBtMediaControl() end
    function p:_hideReturnToReadAloudButton() end
    return p, rec
end

local audio = "/books/a/p1.mp3"
local timing = {
    { audio_path = audio, text_doc = "a.html", fragment_id = "f1", start_time = 0, end_time = 10 },
    { audio_path = audio, text_doc = "b.html", fragment_id = "f2", start_time = 10, end_time = 20 },
}

-- Book open arms at the saved mark without saving or moving the reader.
shown = {}
local p, rec = makeSmilPlugin({
    timing = timing,
    spine = { "front.html", "a.html", "b.html" },
    saved_pos = 120,
    saved_audio = audio,
    saved_entry = { audio_path = audio, text_doc = "b.html", fragment_id = "f2", start_time = 120, end_time = 130 },
})
p:_startSmilPlayback("/books/a.epub", nil, true, { prepare_only = true })
ok(rec.started and rec.started.prepare_only == true, "prepare arms the bar")
ok(rec.started and rec.started.start_position == 120, "prepare arms at the saved mark")
ok(rec.saved == 0, "prepare does not overwrite the saved position")
ok(rec.navigated == 0, "prepare does not move the reader")
ok(rec.refreshed >= 1, "prepare paints the armed time")
ok(#shown == 0, "prepare shows no message")

-- A page with no narration scans forward to the next narrated document.
shown = {}
p, rec = makeSmilPlugin({
    timing = timing,
    spine = { "front.html", "a.html", "b.html" },
    xpointer = "DocFragment[1]",
    page_entry = nil,
})
p:_startSmilPlayback("/books/a.epub", nil, false)
ok(rec.started and rec.started.start_position == 0, "front matter starts at the next narrated document")
ok(#shown == 0, "front matter shows no message")

-- Nothing narrated here or after it: say so instead of starting at 0:00.
shown = {}
p, rec = makeSmilPlugin({
    timing = timing,
    spine = { "front.html" },
    xpointer = "DocFragment[1]",
    page_entry = nil,
})
p:_startSmilPlayback("/books/a.epub", nil, false)
ok(rec.started == nil, "no narration does not start playback")
ok(#shown == 1 and tostring(shown[1].text):find("No narration located", 1, true) ~= nil,
    "no narration explains the page has none")

-- ── Bar toggle gesture and the relayout refocus ──────────────────────
local function makeTogglePlugin(overlays)
    local p = setmetatable({
        _init_ok = true,
        ui = { document = {}, rolling = {} },
        media_sync = { toggleBar = function() calls.toggled = true end },
    }, { __index = Audiobook })
    function p:_hasMediaOverlays() return overlays end
    function p:_scheduleRefocusAfterChromeRelayout() calls.refocus_scheduled = true end
    return p
end

calls = {}
makeTogglePlugin(true):onAudiobookToggleBar()
ok(calls.toggled == true and calls.refocus_scheduled == true,
    "bar toggle toggles and schedules the refocus")

calls = {}
makeTogglePlugin(false):onAudiobookToggleBar()
ok(calls.toggled == nil, "bar toggle ignores books without narration")

-- The Android recovery report (issue #141) updates the bar and says the rate.
shown = {}
local bar_speed
local rp = setmetatable({
    media_sync = { playback_bar = {
        updateSpeed = function(_, s) bar_speed = s end,
    } },
}, { __index = Audiobook })
rp:on_media_speed_recovered(2.0, 1.5)
ok(bar_speed == 1.5, "recovery report shows the rate in use")
ok(#shown == 1 and tostring(shown[1].text):find("Playing at 1.50", 1, true) ~= nil,
    "recovery report explains the change")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
