#!/usr/bin/env luajit
-- Unit tests for Android/high-DPI mini-bar margin scaling & locked-margin preservation:
--   1. MediaSync:_unscalePx inverts Screen:scaleBySize rather than dividing by DPI/167,
--      and the direct (no-bar) path uses the same inverse
--   2. MediaSync:_miniBarPixelHeight & Audiobook:_audiobookMiniBarPixelHeight respect large_mini_bar
--   3. Audiobook:onDocSettingsLoad upgrades stale 32 -> 46 (classic) / 66 (large),
--      preserves larger user-chosen bottom margins, and shrinks cleanly when switching
--      from large bar back to classic bar
--   4. MediaSync:_persistLockedOverlayMargin preserves a larger user-chosen margin on close,
--      and never invents a bar inset from the live margin
--
-- Run from the repo root: luajit dev/test_overlay_margins.lua

local function stub()
    local s = {}
    return setmetatable(s, {
        __index = function() return stub() end,
        __call = function() return stub() end,
    })
end

-- Realistic 1080p Android phone (1080 / 600 = 1.8, 440 DPI, no Screen.unscaleBySize).
local android_screen = {
    getWidth = function() return 1080 end,
    getHeight = function() return 2400 end,
    getDPI = function() return 440 end,
    scaleBySize = function(_self, px)
        return math.ceil(px * 1.8)
    end,
}

local fake_device = {
    screen = android_screen,
    isAndroid = function() return true end,
}

package.preload["device"] = function() return fake_device end
package.preload["audiobook_gettext"] = function()
    return function(s) return s end
end
package.preload["ui/widget/container/widgetcontainer"] = function()
    local WC = {}
    function WC:extend(t)
        return setmetatable(t or {}, { __index = self })
    end
    return WC
end
table.insert(package.loaders, 2, function()
    return function() return stub() end
end)

local MediaSync = dofile("mediasync.lua")
local Audiobook = dofile("main.lua")

local failures = 0
local function check(name, cond, detail)
    if not cond then
        failures = failures + 1
        print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
    else
        print("ok   " .. name)
    end
end

local function makeDocSettings(initial)
    local store = {}
    for k, v in pairs(initial or {}) do store[k] = v end
    return {
        _store = store,
        readSetting = function(_self, k) return store[k] end,
        saveSetting = function(_self, k, v) store[k] = v end,
        delSetting = function(_self, k) store[k] = nil end,
        flush = function() end,
    }
end

local function makePlugin(settings)
    local p = setmetatable({
        _settings = settings or {},
    }, { __index = Audiobook })
    function p:getSetting(k, default)
        if self._settings[k] ~= nil then return self._settings[k] end
        return default
    end
    p.media_sync = setmetatable({
        plugin = p,
    }, { __index = MediaSync })
    return p
end

-- ── 1. _unscalePx on Android 1080p / 440 DPI ─────────────────────────
do
    local p = makePlugin({ large_mini_bar = false })
    local ms = p.media_sync

    local classic_px = android_screen:scaleBySize(44) -- 80 px
    local large_px = android_screen:scaleBySize(64)   -- 116 px
    check("classic bar px is 80", classic_px == 80, classic_px)
    check("_unscalePx(80) == 44 (not 30)", ms:_unscalePx(classic_px) == 44, ms:_unscalePx(classic_px))
    check("_unscalePx(116) == 64", ms:_unscalePx(large_px) == 64, ms:_unscalePx(large_px))
    check("_unscalePx(0) == 0", ms:_unscalePx(0) == 0, ms:_unscalePx(0))
    check("_defaultOverlayBottomUnscaled classic == 46", p:_defaultOverlayBottomUnscaled() == 46, p:_defaultOverlayBottomUnscaled())

    p._settings.large_mini_bar = true
    check("_miniBarPixelHeight large == 116", ms:_miniBarPixelHeight() == 116, ms:_miniBarPixelHeight())
    check("_audiobookMiniBarPixelHeight large == 116", p:_audiobookMiniBarPixelHeight() == 116, p:_audiobookMiniBarPixelHeight())
    check("_defaultOverlayBottomUnscaled large == 66", p:_defaultOverlayBottomUnscaled() == 66, p:_defaultOverlayBottomUnscaled())
end

-- ── 2. onDocSettingsLoad: stale 32 upgrade, user margin preservation, large->classic shrink ──
do
    local p = makePlugin({
        lock_koreader_page_margins = true,
        keep_media_overlay_bar = true,
        large_mini_bar = false,
    })

    -- Case A: Stale 32 saved from previous DPI-bugged build -> upgraded to 46
    local ds = makeDocSettings({
        audiobook_overlay_margin_locked = true,
        audiobook_overlay_bottom = 32,
        copt_b_page_margin = 32,
    })
    local doc = { file = "book.epub", configurable = { b_page_margin = 32 } }
    p:onDocSettingsLoad(ds, doc)
    check("stale 32 copt upgraded to 46", ds:readSetting("copt_b_page_margin") == 46, ds:readSetting("copt_b_page_margin"))
    check("stale 32 overlay_bottom upgraded to 46", ds:readSetting("audiobook_overlay_bottom") == 46, ds:readSetting("audiobook_overlay_bottom"))
    check("stale 32 configurable upgraded to 46", doc.configurable.b_page_margin == 46, doc.configurable.b_page_margin)

    -- Case B: User manually sets a larger bottom margin (55) -> preserved across repeated opens
    ds:saveSetting("copt_b_page_margin", 55)
    doc.configurable.b_page_margin = 55
    p:onDocSettingsLoad(ds, doc)
    check("user margin 55 preserved on open 1", ds:readSetting("copt_b_page_margin") == 55, ds:readSetting("copt_b_page_margin"))
    check("bar inset stays 46 on open 1", ds:readSetting("audiobook_overlay_bottom") == 46, ds:readSetting("audiobook_overlay_bottom"))
    p:onDocSettingsLoad(ds, doc)
    check("user margin 55 preserved on open 2", ds:readSetting("copt_b_page_margin") == 55, ds:readSetting("copt_b_page_margin"))

    -- Case C: Closing document with _persistLockedOverlayMargin preserves 55
    p.ui = {
        doc_settings = ds,
        typeset = { unscaled_margins = { 10, 10, 10, 55 } },
        document = doc,
    }
    p.media_sync:_persistLockedOverlayMargin()
    check("close-persist keeps user margin 55", ds:readSetting("copt_b_page_margin") == 55, ds:readSetting("copt_b_page_margin"))
    check("close-persist keeps bar inset 46", ds:readSetting("audiobook_overlay_bottom") == 46, ds:readSetting("audiobook_overlay_bottom"))

    -- Case D: Switching to large_mini_bar upgrades 46 -> 66, and switching back shrinks 66 -> 46
    local ds2 = makeDocSettings({
        audiobook_overlay_margin_locked = true,
        audiobook_overlay_bottom = 46,
        copt_b_page_margin = 46,
    })
    local doc2 = { file = "book2.epub", configurable = { b_page_margin = 46 } }
    p._settings.large_mini_bar = true
    p:onDocSettingsLoad(ds2, doc2)
    check("large_mini_bar upgrades copt to 66", ds2:readSetting("copt_b_page_margin") == 66, ds2:readSetting("copt_b_page_margin"))
    check("large_mini_bar saves inset 66", ds2:readSetting("audiobook_overlay_bottom") == 66, ds2:readSetting("audiobook_overlay_bottom"))

    p._settings.large_mini_bar = false
    p:onDocSettingsLoad(ds2, doc2)
    check("classic bar shrinks uncustomized 66 back to 46", ds2:readSetting("copt_b_page_margin") == 46, ds2:readSetting("copt_b_page_margin"))
    check("classic bar updates inset to 46", ds2:readSetting("audiobook_overlay_bottom") == 46, ds2:readSetting("audiobook_overlay_bottom"))
end

-- ── 3. The direct path (no bar mounted yet) uses the same inverse ────
do
    local p = makePlugin({ large_mini_bar = false })
    -- No overlay method yet: _defaultOverlayBottomUnscaled takes the
    -- direct path, which must agree with the media path's numbers.
    p.media_sync._overlayBarExtraUnscaled = nil
    local got = p:_defaultOverlayBottomUnscaled()
    check("direct-path inset classic == 46", got == 46, got)
    check("direct-path inverse matches the media path",
        p:_unscalePx(android_screen:scaleBySize(44)) == 44,
        p:_unscalePx(android_screen:scaleBySize(44)))

    p._settings.large_mini_bar = true
    local got_large = p:_defaultOverlayBottomUnscaled()
    check("direct-path inset large == 66", got_large == 66, got_large)
end

-- ── 4. Close-persist never invents a bar inset from the live margin ──
do
    local p = makePlugin({ lock_koreader_page_margins = true, large_mini_bar = false })
    local ds = makeDocSettings({
        audiobook_overlay_margin_locked = true,
        copt_b_page_margin = 55, -- user's own larger margin, no inset recorded
    })
    p.ui = {
        doc_settings = ds,
        typeset = { unscaled_margins = { 10, 10, 10, 55 } },
        document = { file = "book3.epub", configurable = { b_page_margin = 55 } },
    }
    p.media_sync = setmetatable({ plugin = p }, { __index = MediaSync })
    p.media_sync:_persistLockedOverlayMargin()
    check("close-persist leaves the missing inset missing",
        ds:readSetting("audiobook_overlay_bottom") == nil,
        ds:readSetting("audiobook_overlay_bottom"))
    check("close-persist keeps the user margin", ds:readSetting("copt_b_page_margin") == 55,
        ds:readSetting("copt_b_page_margin"))
end

if failures > 0 then
    print(failures .. " failure(s)")
    os.exit(1)
end
print("all passed")
