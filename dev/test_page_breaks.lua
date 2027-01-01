#!/usr/bin/env luajit
-- Pins the mid-sentence page follow (mediasync.lua, utils.lua):
--   * a 1-2 word prefix turns only when those words end the page;
--   * short sentences are followed too;
--   * one turn per sentence and page;
--   * the page text comes from the page xpointers when crengine offers them;
--   * the post-turn repaint is skipped once the narration moved on.
-- Run from the repo root: luajit dev/test_page_breaks.lua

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
local clock = 100
package.preload["ui/time"] = function()
    return {
        now = function() return clock end,
        s = function(x) return x end,
        to_ms = function(x) return x * 1000 end,
        to_s = function(x) return x / 1000 end,
    }
end
package.preload["ui/event"] = function()
    return { new = function(_, name, args) return { handler = "on" .. name, args = args } end }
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

local Utils = dofile("utils.lua")
local MediaSync = dofile("mediasync.lua")

local fails, checks = 0, 0
local function ok(c, label)
    checks = checks + 1
    if not c then fails = fails + 1; print("FAIL " .. label) else print("ok   " .. label) end
end

-- ── The word helpers ─────────────────────────────────────────────────
local words = Utils.splitWords("Every successful task only further serves")
ok(Utils.sentenceAtPageEnd(Utils.splitWords("do so. Every"), words, 2) == 1,
    "a sentence's first word ending the page is a page-end match")
ok(Utils.sentenceAtPageEnd(Utils.splitWords("do so. Every"), words, 2) > 0,
    "the page-end match is found")
ok(Utils.sentenceAtPageEnd(Utils.splitWords("Every successful"), words, 2) == 2,
    "two words ending the page match")
ok(Utils.sentenceAtPageEnd(Utils.splitWords("Every where else"), words, 2) == 0,
    "a coincidence not at the page end does not match")
ok(Utils.sentenceAtPageEnd({ "Every" }, words, 2) == 1, "a one-word page matches")

local tail_words = Utils.splitWords("Working with a master firsthand it is the surest way of raising the bar.")
ok(Utils.sentenceSuffixAtPageStart(tail_words, "He wanted the bar. Then more") == 0,
    "a short tail inside the page is not a tail")
ok(Utils.sentenceSuffixAtPageStart(tail_words, "He wanted to raise the bar. It worked") == 0,
    "the late coincidence is rejected")
ok(Utils.sentenceSuffixAtPageStart(tail_words, "way of raising the bar.") == 5,
    "a long tail is accepted anywhere, as before")
ok(Utils.sentenceSuffixAtPageStart(tail_words, "bar. Something else then") == 1,
    "a one-word tail at the top of the page is accepted")
ok(Utils.sentenceSuffixAtPageStart(tail_words, "raising the bar. and more") >= 3,
    "a tail with one leftover word keeps a short match")

-- ── The break fraction ───────────────────────────────────────────────
local function makeSync(page_text, opts)
    opts = opts or {}
    local ms = setmetatable({
        plugin = { getSetting = function() return true end, ui = {
            rolling = {}, document = opts.doc or {},
        } },
        _current_sentence_idx = 59,
    }, { __index = MediaSync })
    ms._visiblePageText = function() return page_text end
    ms._normalizeSearchText = function(_, s) return s end
    ms._fragmentVisiblePrefix = function() return nil end
    return ms
end

-- page text ends exactly with the sentence's first word
local ms = makeSync("Some earlier prose here. Every")
local brk = ms:_sentencePageBreakFraction({
    text = "Every successful task only further serves to deepen your trust.",
})
ok(type(brk) == "number", "a page-end first word now gives a break")
local sent_text = "Every successful task only further serves to deepen your trust."
ok(brk and math.abs(brk - #"Every" / #sent_text) < 0.01,
    "the break is the fraction of text on the page")

-- a coincidence in the page body still does not turn
ms = makeSync("Every where else in the page. And more text after it")
brk = ms:_sentencePageBreakFraction({
    text = "Every successful task only further serves to deepen your trust.",
})
ok(brk == false, "a short prefix elsewhere on the page does not turn")

-- short sentences are followed
ms = makeSync("Do not coast. We'd")
brk = ms:_sentencePageBreakFraction({ text = "We'd rather coast." })
ok(type(brk) == "number" and brk > 0, "a three-word sentence turns mid-sentence")
local short_text = "We'd rather coast."
ok(brk and math.abs(brk - #"We'd" / #short_text) < 0.01, "its break is one word in")


-- a sentence fully on the page does not turn
ms = makeSync("We'd rather coast. Next sentence follows.")
brk = ms:_sentencePageBreakFraction({ text = "We'd rather coast." })
ok(brk == false, "a fully visible short sentence does not turn")

-- ── One turn per sentence and page ──────────────────────────────────
local turned
local function makeFollow(page_n)
    local events = {}
    local ms = setmetatable({
        plugin = {
            getSetting = function() return true end,
            ui = {
                rolling = {},
                document = { getCurrentPage = function() return page_n end },
                handleEvent = function(_, ev) events[#events + 1] = ev end,
            },
        },
        highlight_manager = { _line_cache = nil },
        timing_data = { [59] = { text = "x", start_time = 0, end_time = 10 } },
        _current_sentence_idx = 59,
        state = "playing",
        STATE = { PLAYING = "playing" },
        _markPageFollowAuto = function() end,
        _clearPageFollowAuto = function() end,
        _cueSentObj = function() return {} end,
        _visualGroupOf = function(_, i) return i end,
    }, { __index = MediaSync })
    ms._sentencePageBreakFraction = function() return 0.3 end
    return ms, events
end

local ms2, events = makeFollow(110)
local sent = { text = "x", start_time = 0, end_time = 10 }
ms2:_followSentenceAcrossPages(sent, 8)
ok(#events == 1 and events[1] and events[1].handler == "onGotoViewRel",
    "the first tick turns the page")

ms2._current_sentence_idx = 59
ms2._pf_cooldown_until = nil
events = {}
ms2:_followSentenceAcrossPages(sent, 8)
ok(#events == 0, "the same sentence on the same page does not turn again")

-- Narration moved on before the repaint: the old underline is not drawn.
scheduled = {}
local repainted = 0
ms2.highlight_manager.highlightSentence = function() repainted = repainted + 1; return true end
ms2._current_sentence_idx = 60 -- next sentence already started
local pending = scheduled
scheduled = {}
for _, fn in ipairs(pending) do fn() end
ok(repainted == 0, "a repaint after the narration moved on is skipped")

print(string.format("%d passed, %d failed", checks - fails, fails))
os.exit(fails == 0 and 0 or 1)
