#!/usr/bin/env luajit
-- Pins the headset next/previous setting (main.lua, issue #145): by default
-- the buttons jump chapters as before, and with the setting on they move by
-- the same amount as the skip buttons.
-- Run from the repo root: luajit dev/test_headset_buttons.lua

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
table.insert(package.loaders, 2, function()
    return function() return stub() end
end)

local Audiobook = dofile("main.lua")

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

-- ── The selection state ──────────────────────────────────────────────
local function makePlugin(hold_pos, opts)
    opts = opts or {}
    local cue, cleared = 0, 0
    local ms = {
        STATE = { PLAYING = "playing", PAUSED = "paused", STOPPED = "stopped" },
        state = opts.state or "playing",
        overlay_mode = true,
        timing_data = { [7] = { text = "a sentence", start_time = 10, end_time = 20 } },
        _current_sentence_idx = 7,
        media_engine = { getPosition = function() return opts.pos or 15 end },
        clearSentenceHighlight = function() cleared = cleared + 1 end,
    }
    ms._sentencePageBreakFraction = function() return opts.brk end
    local p = setmetatable({
        _init_ok = true,
        media_sync = ms,
        ui = {
            highlight = {
                hold_pos = hold_pos,
                clear = function(this)
                    -- Mirrors ReaderHighlight: clear() drops the selection, and
                    -- a stale delayed clear returns early with hold_pos set.
                    if this.hold_pos == "stale" then return end
                    this.hold_pos = nil
                end,
            },
        },
        _readaloud_browsing_away = opts.browsing or false,
    }, { __index = Audiobook })
    function p:_currentAudioSentenceVisible() return opts.visible == true end
    function p:_showReturnToReadAloudButton() cue = cue + 1 end
    return p, function() return cue, cleared end
end

local p = makePlugin("here")
ok(p:_selectionActive() == true, "an open selection is detected")
p.ui.highlight.hold_pos = nil
ok(p:_selectionActive() == false, "a closed selection is not")

-- ── Closing a selection ──────────────────────────────────────────────
-- Narration already past the page break: stay, show the cue.
local p1, counters = makePlugin("here", { pos = 18, brk = 0.3, visible = true })
p1._sel_hold = true
p1:_installSelectionHold()
p1.ui.highlight:clear()
local cue, cleared = counters()
ok(cue == 1, "a selection closed past the page end shows the return cue")
ok(cleared == 1, "its underline is cleared")
ok(p1._readaloud_browsing_away == true, "the view stays where the reader left it")
ok(p1._sel_hold == false, "the hold is released")

-- Narration still on the page: carry on following.
local p2, counters2 = makePlugin("here", { pos = 12, brk = 0.9, visible = true })
p2._sel_hold = true
p2:_installSelectionHold()
p2.ui.highlight:clear()
local cue2 = counters2()
ok(cue2 == 0, "a selection closed on the narration keeps following")
ok(p2._readaloud_browsing_away == false, "no browsing-away is set")

-- A stale delayed clear leaves the new selection alone.
local p3, counters3 = makePlugin("stale", { pos = 18, brk = 0.3, visible = true })
p3._sel_hold = true
p3:_installSelectionHold()
p3.ui.highlight:clear()
local cue3 = counters3()
ok(cue3 == 0, "a stale clear does not end the new selection")
ok(p3._sel_hold == true, "the new selection still holds the page")

-- A stopped session has nothing to settle.
local p4, counters4 = makePlugin("here", { state = "stopped" })
p4._sel_hold = true
p4:_installSelectionHold()
p4.ui.highlight:clear()
ok(counters4() == 0 and p4._sel_hold == false, "a stopped session just releases the hold")

-- ── Page updates under a selection ───────────────────────────────────
local p5 = makePlugin("here")
p5:_handlePageTurnFollow()
ok(p5._sel_hold == true, "a page update under a selection starts the hold")
ok(p5._readaloud_browsing_away == false, "it does not count as browsing away")

local p6 = makePlugin(nil)
p6._sel_hold = true
p6:_handlePageTurnFollow()
ok(p6._readaloud_browsing_away == false, "page updates during the hold are ignored")

-- ── Headset next/previous setting (issue #145) ──────────────────────
local function makeHeadset(setting)
    local calls = {}
    local ms = {
        STATE = { PLAYING = "playing", PAUSED = "paused", STOPPED = "stopped" },
        state = "playing",
        skipForward = function() calls[#calls + 1] = "skip_fwd" end,
        skipBack = function() calls[#calls + 1] = "skip_back" end,
        nextChapter = function() calls[#calls + 1] = "next_ch" end,
        prevChapter = function() calls[#calls + 1] = "prev_ch" end,
    }
    local hp = setmetatable({ _init_ok = true, media_sync = ms }, { __index = Audiobook })
    function hp:getSetting(key, default)
        if key == "headset_next_prev" then return setting or default end
        return default
    end
    return hp, calls
end

local hp, calls = makeHeadset()
hp:onMediaNext()
hp:onMediaPrev()
ok(calls[1] == "next_ch" and calls[2] == "prev_ch",
    "by default headset next/previous jump chapters")

hp, calls = makeHeadset("skip")
hp:onMediaNext()
hp:onMediaPrev()
ok(calls[1] == "skip_fwd" and calls[2] == "skip_back",
    "with the setting on they act like the skip buttons")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
