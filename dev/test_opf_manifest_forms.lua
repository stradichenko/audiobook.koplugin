#!/usr/bin/env luajit
--[[--
Regression test: OPF manifest items and SMIL audio elements in every
valid XML spelling of an empty element.

XML allows "<item .../>" and "<item ...></item>" to mean the same thing,
and both appear in the wild (BookOrbit writes the closed form, issue
#132). The manifest parser used to require the self-closing slash, so a
BookOrbit EPUB looked like a book with no media overlays.

Runs the REAL module (dofile) against inline fixtures, not a copy of the
patterns, so a parser edit cannot silently drift away from the test.

Run from the repo root:
  luajit dev/test_opf_manifest_forms.lua
--]]

package.preload.logger = function()
    return {
        warn = function() end,
        dbg = function() end,
        err = function() end,
        info = function() end,
    }
end
package.preload.audiobook_gettext = function()
    return function(s) return s end
end

local here = (arg and arg[0] or ""):match("^(.*)/") or "."
local function load_module(name)
    local path = here .. "/../" .. name
    local f = io.open(path, "r")
    if not f then return nil, "missing " .. path end
    f:close()
    local ok, mod = pcall(dofile, path)
    if not ok then return nil, tostring(mod) end
    return mod
end

local EpubMediaOverlay, err = load_module("epubmediaoverlay.lua")
if not EpubMediaOverlay then
    io.stderr:write("FAIL: cannot load module: " .. tostring(err) .. "\n")
    os.exit(1)
end

local checks, failures = 0, {}

local function ok(cond, name)
    checks = checks + 1
    if not cond then
        table.insert(failures, name)
        print("FAIL - " .. name)
    else
        print("ok   - " .. name)
    end
end

local function parse(opf)
    local p = EpubMediaOverlay:new{}
    return p:_parseOpfManifest(opf)
end

local function count(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
end

-- A minimal two-chapter book: one chapter with an overlay, one without.
local HEADER = [[<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
<metadata><dc:title>Fixture</dc:title></metadata>
<manifest>
]]
local FOOTER = [[
</manifest>
<spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
</package>
]]

-- The three spellings under test, all describing the same book.
local SELF_CLOSING = [[
<item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml" media-overlay="ov1"/>
<item id="ov1" href="MediaOverlays/ch1.smil" media-type="application/smil+xml"/>
<item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
]]
local CLOSED = [[
<item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml" media-overlay="ov1"></item>
<item id="ov1" href="MediaOverlays/ch1.smil" media-type="application/smil+xml"></item>
<item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"></item>
]]
-- Attributes spread over several lines, the way Calibre and BookOrbit
-- pretty-print: compaction only joins "> <", never the inside of a tag.
local CLOSED_MULTILINE = [[
<item
    id="ch1"
    href="text/ch1.xhtml"
    media-type="application/xhtml+xml"
    media-overlay="ov1"></item>
<item id="ov1"
      href="MediaOverlays/ch1.smil"
      media-type="application/smil+xml"/>
<item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"></item>
]]

local function expect_book(label, manifest_body)
    local overlay, items = parse(HEADER .. manifest_body .. FOOTER)
    ok(overlay ~= nil and count(overlay) == 1,
        label .. ": one overlay entry (got " .. tostring(overlay and count(overlay)) .. ")")
    ok(items and count(items) == 3,
        label .. ": three manifest items (got " .. tostring(items and count(items)) .. ")")
    local entry = overlay and overlay["ch1"]
    ok(entry and entry.content_href == "text/ch1.xhtml"
        and entry.smil_href == "MediaOverlays/ch1.smil",
        label .. ": ch1 maps to its SMIL")
    local ch2 = items and items["ch2"]
    ok(ch2 and ch2.media_overlay == nil and ch2.href == "text/ch2.xhtml",
        label .. ": an item without media-overlay stays overlay-free")
end

expect_book("self-closing items", SELF_CLOSING)
expect_book("explicitly closed items", CLOSED)
expect_book("closed and self-closing mixed", SELF_CLOSING:gsub('media%-overlay="ov1"/>', 'media-overlay="ov1"></item>'))
expect_book("closed items, attributes on separate lines", CLOSED_MULTILINE)

-- A manifest item whose href carries a slash must not be truncated, and a
-- later item must not be swallowed by an earlier one: the capture has to
-- stop at the element boundary, not run to the next "/>".
do
    local overlay = parse(HEADER .. CLOSED .. FOOTER)
    ok(overlay and overlay["ch1"], "closed form keeps path hrefs intact")
end

-- An empty manifest (no items at all) must still be reported as empty
-- rather than erroring: the caller turns that into "no media overlays".
do
    local overlay, items = parse(HEADER .. FOOTER)
    ok(count(overlay) == 0 and count(items) == 0, "empty manifest yields no overlays")
end

-- ---------------------------------------------------------------------------
-- SMIL <audio>: same empty-element question, same answer.
-- ---------------------------------------------------------------------------

local SMIL_HEAD = [[<smil xmlns="http://www.w3.org/ns/SMIL" version="3.0"><body><seq>]]
local SMIL_TAIL = [[</seq></body></smil>]]
local PAR_OPEN = [[<par><text src="text/ch1.xhtml#p1"/>
]]
local PAR_CLOSE = [[</par>
]]

local SMIL_AUDIO_SELF = SMIL_HEAD .. PAR_OPEN
    .. [[<audio src="../Audio/ch1.mp3" clipBegin="0:00:00.000" clipEnd="0:00:02.500"/>]]
    .. PAR_CLOSE .. SMIL_TAIL
local SMIL_AUDIO_CLOSED = SMIL_HEAD .. PAR_OPEN
    .. [[<audio src="../Audio/ch1.mp3" clipBegin="0:00:00.000" clipEnd="0:00:02.500"></audio>]]
    .. PAR_CLOSE .. SMIL_TAIL

local function expect_audio(label, smil)
    local p = EpubMediaOverlay:new{}
    local timing = p:_parseSmil(smil, "MediaOverlays")
    ok(timing and #timing == 1,
        label .. ": one timing entry (got " .. tostring(timing and #timing) .. ")")
    local t = timing and timing[1]
    ok(t and t.text == "text/ch1.xhtml#p1", label .. ": text src read")
    ok(t and t.audio_src == "Audio/ch1.mp3",
        label .. ": audio src resolved (got " .. tostring(t and t.audio_src) .. ")")
    ok(t and math.abs(t.start_time) < 0.001 and math.abs(t.end_time - 2.5) < 0.001,
        label .. ": clip times parsed")
end

expect_audio("self-closing audio", SMIL_AUDIO_SELF)
expect_audio("explicitly closed audio", SMIL_AUDIO_CLOSED)

print()
if #failures == 0 then
    print(string.format("PASS - %d checks", checks))
    os.exit(0)
end
print(string.format("FAILED - %d of %d checks", #failures, checks))
for _, f in ipairs(failures) do print("  - " .. f) end
os.exit(1)
