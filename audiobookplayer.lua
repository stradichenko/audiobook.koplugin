--[[--
AudiobookPlayer -- Full-screen overlay widget for standalone audio playback.
Designed for e-ink: large tap targets, minimal refreshes, no images.

Layout:
  [☰]         Title        [spd] [▼] [✕]
  +---------------------------+
  |       Cover art           |
  +---------------------------+
        Chapter / metadata
           3:24 / 12:45
  [======== progress bar =====]
  [⏴30] [⏮] [⏸] [⏭] [30⏵]

Minimized: a small bottom bar with restore + play/pause + title

@module koplugin.audiobook.audiobookplayer
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local ProgressWidget = require("ui/widget/progresswidget")
local RenderText = require("ui/rendertext")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Screen = Device.screen
local logger = require("logger")
local _ = require("audiobook_gettext")
local T = require("ffi/util").template

local AudiobookPlayer = InputContainer:extend{
    plugin = nil,
    is_playing = true,
    progress = 0,
    current_time_str = "0:00 / 0:00",
    title = "",
    chapter_title = "",
    output_name = "",
    cover_image_path = nil,
    playback_speed = 1.0,
    -- Plugin chrome: the TTS PlaybackBar:_isOverlayActive must not treat this
    -- mini bar as a menu/dialog (and vice versa).
    _plugin_chrome = true,
    -- Time display mode: "book" = position-in-book, "chapter" = position-in-chapter
    _time_display_mode = "book",
    _current_chapter_start = 0,
    _current_chapter_end = 0,
    _sleep_timer_remaining = 0,
    _sleep_timer_active = false,
    -- Callbacks
    on_play_pause = nil,
    on_skip_back = nil,
    on_skip_forward = nil,
    on_fix_audio = nil,
    show_fix_audio = false,
    -- When true, mini bar sits above KOReader's bottom status bar.
    keep_reader_status_bars = false,
    on_prev_chapter = nil,
    on_next_chapter = nil,
    on_seek = nil,
    on_close = nil,
    on_minimize = nil,
    on_chapter_list = nil,
    on_speed = nil,
    on_shuffle = nil,
    show_shuffle = false,
    shuffle_active = false,
    on_loop = nil,
    show_loop = false,
    loop_active = false,
    on_volume = nil,
    volume_pct = 100,
    on_sleep_timer_set = nil,
    on_sleep_timer_cancel = nil,
    on_refocus = nil,
    -- TTS read-along: same chrome as aligned overlay, but speed/sleep on the
    -- mini bar instead of SMIL sync-offset nudges, plus a settings picker.
    tts_mode = false,
    on_tts_settings = nil,
    -- Optional player chrome.  large_mini_bar (off by default): a taller
    -- mini bar with bigger tap targets
    -- (_buildLargeMiniBar).  lines_mode (off by default): the full-screen
    -- read-along player shows the narration line by line (previous /
    -- current / next sentence, see setLines) in place of the cover, plus a
    -- sync row.
    large_mini_bar = false,
    overlay_mode = false,
    has_sentences = false,
    lines_mode = false,
    -- TTS read-along only: hide_tts_progress_bar drops the scrubber row from
    -- the full player (the widget still exists for the scrub/seek code).
    show_progress = true,
    -- Reference to the underlying ReaderUI or FileManager widget for event
    -- forwarding when minimized (since UIManager only dispatches to the top
    -- widget, we must manually forward events to the UI below).
    ui_widget = nil,
}

-- Read JPEG width/height from file headers without loading the image.
local function _jpegDimensions(path)
    local f = io.open(path, "rb")
    if not f then return nil, nil end
    local data = f:read(2)
    if data ~= "\xff\xd8" then
        f:close()
        return nil, nil
    end
    while true do
        local marker = f:read(2)
        if not marker then break end
        if marker:byte(1) ~= 0xFF then
            f:close()
            return nil, nil
        end
        local mtype = marker:byte(2)
        while mtype == 0xFF do
            local b = f:read(1)
            if not b then f:close(); return nil, nil end
            mtype = b:byte(1)
        end
        if mtype == 0xD9 then break end -- EOI
        -- markers without payload
        if mtype == 0xD8 or mtype == 0x01 then
            -- continue
        elseif mtype >= 0xD0 and mtype <= 0xD9 then
            -- continue
        else
            local len_b = f:read(2)
            if not len_b or #len_b < 2 then break end
            local len = len_b:byte(1) * 256 + len_b:byte(2)
            -- SOF0 / SOF1 / SOF2 contain dimensions
            if mtype == 0xC0 or mtype == 0xC1 or mtype == 0xC2 then
                local sof = f:read(5)
                if sof and #sof == 5 then
                    local h = sof:byte(2) * 256 + sof:byte(3)
                    local w = sof:byte(4) * 256 + sof:byte(5)
                    f:close()
                    return w, h
                end
                break
            else
                if len > 2 then
                    f:seek("cur", len - 2)
                end
            end
        end
    end
    f:close()
    return nil, nil
end

function AudiobookPlayer:_isEink()
    return Device.hasEinkScreen and Device:hasEinkScreen()
end

--- Sit above KOReader's footer when the user asked to keep it, or when the
--- footer is a real page chrome (Overlap status bar off). Otherwise the mini
--- player paints on top of the progress bar and e-ink ghosts a second bar.
function AudiobookPlayer:_shouldSitAboveFooter()
    if self.keep_reader_status_bars then return true end
    local ui = self.ui_widget or (self.plugin and self.plugin.ui)
    local view = ui and ui.view
    if not (view and view.footer_visible and view.footer) then return false end
    return not view.footer.reclaim_height
end

function AudiobookPlayer:init()
    self.width = Screen:getWidth()
    self.height = Screen:getHeight()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self._minimized = false
    -- Do not claim the whole screen / footer while the mini player is up —
    -- otherwise ReaderFooter may skip updates ("lost" status bar).
    self.covers_fullscreen = false
    self.covers_footer = not self:_shouldSitAboveFooter()
    self._return_hint_active = false
    self._rotation_mode = Screen:getRotationMode()
    self:setupUI()
end

function AudiobookPlayer:setupUI()
    local button_size = Screen:scaleBySize(56)
    local spacing = Size.padding.large

    -- ── Top row: chapter list | title | speed | minimize | close ──
    self.chapter_list_button = Button:new{
        text = "☰",
        width = button_size,
        height = button_size,
        text_font_size = 20,
        callback = function() self:onChapterList() end,
        bordersize = 0,
        show_parent = self,
    }

    self.sleep_timer_button = Button:new{
        text = "⏲",
        width = button_size,
        height = button_size,
        text_font_size = 20,
        callback = function() self:onSleepTimer() end,
        bordersize = 0,
        show_parent = self,
    }

    self.speed_button = Button:new{
        text = self:_speedText(),
        width = button_size,
        height = button_size,
        text_font_size = 14,
        callback = function() self:onSpeed() end,
        bordersize = 0,
        show_parent = self,
    }

    self.minimize_button = Button:new{
        text = "▼",
        width = button_size,
        height = button_size,
        text_font_size = 20,
        callback = function() self:onMinimize() end,
        bordersize = 0,
        show_parent = self,
    }

    self.close_button = Button:new{
        text = "✕",
        width = button_size,
        height = button_size,
        text_font_size = 22,
        callback = function() self:onClose() end,
        bordersize = 0,
        show_parent = self,
    }

    self.shuffle_button = Button:new{
        text = "⇄",
        width = button_size,
        height = button_size,
        text_font_size = 20,
        callback = function() self:onShuffle() end,
        bordersize = self.shuffle_active and Size.border.default or 0,
        radius = Screen:scaleBySize(4),
        show_parent = self,
    }

    self.loop_button = Button:new{
        text = "⟳",
        width = button_size,
        height = button_size,
        text_font_size = 20,
        callback = function() self:onLoop() end,
        bordersize = self.loop_active and Size.border.default or 0,
        radius = Screen:scaleBySize(4),
        show_parent = self,
    }

    -- Kindle AirPods: reconnect A2DP when the stream goes silent mid-play.
    self.fix_audio_button = Button:new{
        text = _("BT"),
        width = button_size,
        height = button_size,
        text_font_size = 14,
        callback = function() self:onFixAudio() end,
        bordersize = 0,
        show_parent = self,
    }

    -- Count visible buttons for title width calculation
    local visible_buttons = 5 -- chapter_list, sleep_timer, speed, minimize, close
    if self.show_shuffle then visible_buttons = visible_buttons + 1 end
    if self.show_loop then visible_buttons = visible_buttons + 1 end
    if self.show_fix_audio then visible_buttons = visible_buttons + 1 end
    if self.tts_mode then visible_buttons = visible_buttons + 1 end
    self.title_widget = TextWidget:new{
        text = self.title or _("Audiobook"),
        face = Font:getFace("cfont", 18),
        max_width = self.width - button_size * visible_buttons - spacing * visible_buttons,
        truncate_left = true,
    }

    -- Build top row left-to-right explicitly
    local top_row_items = {
        align = "center",
        self.chapter_list_button,
        HorizontalSpan:new{ width = spacing },
        self.sleep_timer_button,
        HorizontalSpan:new{ width = math.floor(spacing / 2) },
    }
    if self.show_shuffle then
        table.insert(top_row_items, self.shuffle_button)
        table.insert(top_row_items, HorizontalSpan:new{ width = math.floor(spacing / 2) })
    end
    if self.show_loop then
        table.insert(top_row_items, self.loop_button)
        table.insert(top_row_items, HorizontalSpan:new{ width = math.floor(spacing / 2) })
    end
    if self.show_fix_audio then
        table.insert(top_row_items, self.fix_audio_button)
        table.insert(top_row_items, HorizontalSpan:new{ width = math.floor(spacing / 2) })
    end
    table.insert(top_row_items, CenterContainer:new{
        dimen = Geom:new{ w = self.title_widget:getSize().w, h = button_size },
        self.title_widget,
    })
    table.insert(top_row_items, HorizontalSpan:new{ width = spacing })
    table.insert(top_row_items, self.speed_button)
    table.insert(top_row_items, HorizontalSpan:new{ width = math.floor(spacing / 2) })
    if self.tts_mode then
        self.settings_button = Button:new{
            text = "⚙",
            width = button_size,
            height = button_size,
            text_font_size = 20,
            callback = function() self:onTtsSettings() end,
            bordersize = 0,
            show_parent = self,
        }
        table.insert(top_row_items, self.settings_button)
        table.insert(top_row_items, HorizontalSpan:new{ width = math.floor(spacing / 2) })
    end
    table.insert(top_row_items, self.minimize_button)
    table.insert(top_row_items, HorizontalSpan:new{ width = math.floor(spacing / 2) })
    table.insert(top_row_items, self.close_button)
    local top_row = HorizontalGroup:new(top_row_items)

    -- ── Cover art placeholder ──
    -- Compute cover frame size dynamically based on the actual image aspect ratio.
    -- The frame is sized to match the image shape, capped at 45% of screen height.
    local padding = Size.padding.small
    local max_cover_h = math.floor(math.min(self.width, self.height) * 0.45)
    local img_w, img_h = nil, nil
    if self.cover_image_path then
        img_w, img_h = _jpegDimensions(self.cover_image_path)
    end
    if img_w and img_h and img_w > 0 and img_h > 0 then
        local avail_w = self.width - padding * 2
        local scale = math.min(avail_w / img_w, max_cover_h / img_h)
        self._cover_width = math.floor(img_w * scale)
        self._cover_height = math.floor(img_h * scale)
    else
        -- Fallback: use a generous square-ish frame when no image is available
        self._cover_width = math.floor(self.width * 0.6)
        self._cover_height = math.min(self._cover_width, max_cover_h)
    end
    if self.lines_mode then
        local is_wide = self.width > self.height
        self._cover_width = self.width - spacing * 4
        -- Portrait also carries the sync row, so leave it room.
        self._cover_height = is_wide and max_cover_h or math.floor(self.height * 0.38)
        self.cover_frame = self:_buildLinesFrame()
    else
        self._line_slots = nil
        self.cover_frame = self:_buildCoverFrame()
    end

    -- ── Metadata under cover ──
    self.chapter_widget = TextWidget:new{
        text = self.chapter_title or "",
        face = Font:getFace("cfont", 16),
        max_width = self.width - spacing * 4,
        truncate_left = true,
    }

    -- Multi-line filename: wrap into up to 2 lines so long filenames are readable.
    self.output_widget = self:_buildOutputWidget(self.output_name or "")

    -- ── Time display ──
    self.time_widget = TextWidget:new{
        text = self.current_time_str or "0:00 / 0:00",
        face = Font:getFace("cfont", 18),
        max_width = self.width - spacing * 4,
    }

    -- ── Progress bar ──
    local bar_height = Screen:scaleBySize(10)
    self.progress_bar = ProgressWidget:new{
        width = self.width - spacing * 4,
        height = bar_height,
        percentage = self.progress / 100,
        fillcolor = Blitbuffer.COLOR_BLACK,
        bgcolor = Blitbuffer.COLOR_LIGHT_GRAY,
        bordersize = 0,
        margin_h = 0,
        margin_v = 0,
        radius = Screen:scaleBySize(5),
    }

    self._scrubber_touch_height = Screen:scaleBySize(40)
    self._scrubber_dragging = false
    self._scrubber_drag_pct = nil

    -- ── Playback controls: all same size ──
    self.skip_back_button = Button:new{
        text = self:_skipBackLabel(false),
        width = button_size,
        height = button_size,
        text_font_size = 13,
        callback = function() self:onSkipBack() end,
        bordersize = Size.border.thin,
        radius = Screen:scaleBySize(6),
        show_parent = self,
    }

    self.prev_chapter_button = Button:new{
        text = "⏮",
        width = button_size,
        height = button_size,
        text_font_size = 18,
        callback = function() self:onPrevChapter() end,
        bordersize = Size.border.thin,
        radius = Screen:scaleBySize(6),
        show_parent = self,
    }

    self.play_pause_button = Button:new{
        text = self.is_playing and "⏸" or "▶",
        width = button_size,
        height = button_size,
        text_font_size = 28,
        callback = function() self:onPlayPause() end,
        bordersize = Size.border.thin,
        radius = Screen:scaleBySize(6),
        show_parent = self,
    }

    self.next_chapter_button = Button:new{
        text = "⏭",
        width = button_size,
        height = button_size,
        text_font_size = 18,
        callback = function() self:onNextChapter() end,
        bordersize = Size.border.thin,
        radius = Screen:scaleBySize(6),
        show_parent = self,
    }

    self.skip_forward_button = Button:new{
        text = self:_skipForwardLabel(false),
        width = button_size,
        height = button_size,
        text_font_size = 13,
        callback = function() self:onSkipForward() end,
        bordersize = Size.border.thin,
        radius = Screen:scaleBySize(6),
        show_parent = self,
    }

    -- ── Volume controls (used in both orientations) ──
    self.volume_widget = TextWidget:new{
        text = self:_volumeText(),
        face = Font:getFace("cfont", 16),
    }
    self.vol_minus_button = Button:new{
        text = "−",
        width = button_size,
        height = button_size,
        text_font_size = 24,
        callback = function() self:_applyVolume(-10) end,
        bordersize = Size.border.thin,
        radius = Screen:scaleBySize(6),
        show_parent = self,
    }
    self.vol_plus_button = Button:new{
        text = "+",
        width = button_size,
        height = button_size,
        text_font_size = 24,
        callback = function() self:_applyVolume(10) end,
        bordersize = Size.border.thin,
        radius = Screen:scaleBySize(6),
        show_parent = self,
    }

    local is_landscape = self.width > self.height
    -- Line-by-line view: sync adjusters, same job as the mini bar's − / +.
    local sync_row
    if self.lines_mode and self.on_sync_nudge and not is_landscape then
        self.sync_widget = TextWidget:new{
            text = self:_syncText(),
            face = Font:getFace("cfont", 16),
        }
        local function syncButton(text, delta)
            return Button:new{
                text = text,
                width = button_size,
                height = button_size,
                text_font_size = 24,
                callback = function() self:_nudgeSync(delta) end,
                bordersize = Size.border.thin,
                radius = Screen:scaleBySize(6),
                show_parent = self,
            }
        end
        self.sync_minus_button = syncButton("−", -100)
        self.sync_plus_button = syncButton("+", 100)
        self._sync_label_box = CenterContainer:new{
            dimen = Geom:new{ w = button_size * 3, h = button_size },
            self.sync_widget,
        }
        sync_row = HorizontalGroup:new{
            align = "center",
            self.sync_minus_button,
            HorizontalSpan:new{ width = spacing },
            self._sync_label_box,
            HorizontalSpan:new{ width = spacing },
            self.sync_plus_button,
        }
    else
        self.sync_widget, self.sync_minus_button, self.sync_plus_button = nil, nil, nil
        self._sync_label_box = nil
    end

    local control_row, volume_row
    if is_landscape then
        -- Landscape: single row [-] [<30] [<<] [play] [>>] [30>] [+] [90%]
        -- Transport/volume buttons are centered on the full screen width;
        -- the percentage label sits at the right edge and does not shift the center.
        local inner_span = math.floor(spacing / 2)
        local button_group_w = button_size * 7
            + inner_span * 2
            + spacing * 6
        local vol_w = self.volume_widget:getSize().w
        local right_span = spacing
        local left_span = math.max(0, math.floor((self.width - button_group_w) / 2))
        local mid_span = math.max(0, self.width - left_span - button_group_w - vol_w - right_span)
        control_row = HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = left_span },
            self.vol_minus_button,
            HorizontalSpan:new{ width = inner_span },
            self.skip_back_button,
            HorizontalSpan:new{ width = spacing },
            self.prev_chapter_button,
            HorizontalSpan:new{ width = spacing * 2 },
            self.play_pause_button,
            HorizontalSpan:new{ width = spacing * 2 },
            self.next_chapter_button,
            HorizontalSpan:new{ width = spacing },
            self.skip_forward_button,
            HorizontalSpan:new{ width = inner_span },
            self.vol_plus_button,
            HorizontalSpan:new{ width = mid_span },
            self.volume_widget,
            HorizontalSpan:new{ width = right_span },
        }
    else
        -- Portrait: separate transport and volume rows
        control_row = HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = spacing },
            self.skip_back_button,
            HorizontalSpan:new{ width = spacing },
            self.prev_chapter_button,
            HorizontalSpan:new{ width = spacing * 2 },
            self.play_pause_button,
            HorizontalSpan:new{ width = spacing * 2 },
            self.next_chapter_button,
            HorizontalSpan:new{ width = spacing },
            self.skip_forward_button,
            HorizontalSpan:new{ width = spacing },
        }
        volume_row = HorizontalGroup:new{
            align = "center",
            self.vol_minus_button,
            HorizontalSpan:new{ width = spacing * 2 },
            CenterContainer:new{
                dimen = Geom:new{ w = button_size * 2, h = button_size },
                self.volume_widget,
            },
            HorizontalSpan:new{ width = spacing * 2 },
            self.vol_plus_button,
        }
    end

    -- ── Assemble full layout ──
    local content = VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = Size.padding.small },
        top_row,
        VerticalSpan:new{ width = self.height * 0.025 },
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = self._cover_height },
            self.cover_frame,
        },
        VerticalSpan:new{ width = self.height * 0.015 },
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = self.chapter_widget:getSize().h },
            self.chapter_widget,
        },
        VerticalSpan:new{ width = math.floor(self.height * 0.006) },
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = self.output_widget:getSize().h },
            self.output_widget,
        },
        VerticalSpan:new{ width = self.height * 0.015 },
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = self.time_widget:getSize().h },
            self.time_widget,
        },
    }
    -- In TTS read-along the sentence highlight already shows position, so
    -- hide_tts_progress_bar (show_progress = false) drops the scrubber row.
    -- The widget always exists (scrub/seek code references it); it is simply
    -- not in the visible tree, same convention as PlaybackBar.
    if not (self.tts_mode and self.show_progress == false) then
        table.insert(content, VerticalSpan:new{ width = spacing })
        table.insert(content, CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = bar_height + self._scrubber_touch_height },
            self.progress_bar,
        })
    end
    table.insert(content, VerticalSpan:new{ width = self.height * 0.025 })
    table.insert(content, CenterContainer:new{
        dimen = Geom:new{ w = self.width, h = button_size },
        control_row,
    })
    if not is_landscape then
        table.insert(content,
            VerticalSpan:new{ width = self.height * 0.02 })
        table.insert(content,
            CenterContainer:new{
                dimen = Geom:new{ w = self.width, h = button_size },
                volume_row,
            })
    end
    if sync_row then
        table.insert(content,
            VerticalSpan:new{ width = self.height * 0.02 })
        table.insert(content,
            CenterContainer:new{
                dimen = Geom:new{ w = self.width, h = button_size },
                sync_row,
            })
    end
    table.insert(content, VerticalSpan:new{ width = Size.padding.small })

    -- Match the reader's configured background color so the player blends with
    -- the user's theme instead of forcing pure white.
    local bg_color = self:_getThemeBackground()
    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        background = bg_color,
        bordersize = 0,
        padding = 0,
        content,
    }

    self.dimen = self[1]:getSize()
    self.dimen.x = 0
    self.dimen.y = 0

    -- ── Mini-player bar (shown when minimized) ──
    if self.large_mini_bar then
        self:_buildLargeMiniBar()
    else
        self:_buildClassicMiniBar()
    end

    -- EPUB read-along mode: stay on the book page (highlights + page
    -- follow are the UI) with only the mini bar for transport control,
    -- instead of covering the text with the full-screen player.
    if self.start_minimized then
        self:_applyMinimizedGeometry()
        self:_updateMiniWidgets()
    end

    -- TTS: seed the center line with the first context item.  The cycler
    -- itself starts in show(), once the widget is visible.
    if self.tts_mode then
        local lines = self:_ttsInfoLines()
        if #lines > 0 then
            self._tts_info_idx = 1
            if self._mini_title then
                self:_fitMiniTitle(lines[1])
            end
        end
    end
end

--- Bottom inset so the mini player can sit above KOReader's status/progress bar.
--- MediaSync also reflows page margins by this chrome height + mini bar so
--- book text never renders underneath the player.
function AudiobookPlayer:_statusBarInset()
    if not self:_shouldSitAboveFooter() then return 0 end
    local ui = self.ui_widget or (self.plugin and self.plugin.ui)
    local view = ui and ui.view
    if not view or not view.footer_visible or not view.footer then return 0 end
    local ok, h = pcall(function() return view.footer:getHeight() end)
    if ok and type(h) == "number" and h > 0 then return h end
    ok, h = pcall(function()
        local d = view.footer.dimen
        return d and d.h or 0
    end)
    if ok and type(h) == "number" and h > 0 then return h end
    -- Last resort: typical status+progress stack on PW11-class screens.
    return Screen:scaleBySize(36)
end

function AudiobookPlayer:_miniBarY()
    return self.height - self._mini_height - self:_statusBarInset()
end

--- The reader's status bar was shown or hidden: sit above it, or drop to
--- the very bottom. Without this the bar kept the place it was built in,
--- covering the status bar or leaving a gap under itself.
function AudiobookPlayer:onFooterChanged()
    if not (self.visible and self._minimized) then return end
    self.covers_footer = not self:_shouldSitAboveFooter()
    local y = self:_miniBarY()
    if self.dimen.y == y then return end
    local old = Geom:new{ x = 0, y = self.dimen.y, w = self.width, h = self._mini_height }
    self.dimen.y = y
    local new = Geom:new{ x = 0, y = y, w = self.width, h = self._mini_height }
    UIManager:setDirty("all", function() return "ui", old:combine(new) end)
end

function AudiobookPlayer:_applyMinimizedGeometry()
    self._minimized = true
    self.covers_fullscreen = false
    self.covers_footer = not self:_shouldSitAboveFooter()
    self.dimen.h = self._mini_height
    self.dimen.y = self:_miniBarY()
    -- Gesture actions while minimized (issue #138).
    --
    -- The Dispatcher runs most gesture actions with UIManager:sendEvent,
    -- which hands the event to the topmost non-toast window and, if that
    -- one declines, only to LOWER windows flagged is_always_active. While
    -- minimized this bar is the topmost window and it declines non-gesture
    -- events on purpose, so every Dispatcher action was dropped.
    --
    -- The flag has to go on the READER, not on this bar: the loop marks the
    -- topmost widget as already checked before calling it, so a flag on the
    -- bar is never consulted for a lower window's benefit. ReaderUI is the
    -- window below, and flagging it is KOReader's own mechanism for this
    -- case ("widgets that ... listen to Dispatcher events", uimanager.lua).
    -- The bar still sees each event first and declines it; a dialog stacked
    -- between the two also still gets its turn before the reader.
    --
    -- Cleared on restore/hide so ordinary reading has no always-active
    -- widget attached to it.
    local ui = self.ui_widget
    if ui and ui ~= self then
        -- rawget: the flag is a plain field, and reading through any
        -- metatable would save a default value instead of nil and then
        -- "restore" that on clear.
        self._marked_always_active = rawget(ui, "is_always_active")
        self._marked_always_active_set = true
        ui.is_always_active = true
    end
end

--- Undo the always-active flag _applyMinimizedGeometry put on the reader.
-- Restores whatever value the reader had, so a host that already used the
-- flag for its own purpose is left as it was.
function AudiobookPlayer:_clearAlwaysActiveBelow()
    local ui = self.ui_widget
    if not ui or ui == self or not self._marked_always_active_set then
        return
    end
    ui.is_always_active = rawget(self, "_marked_always_active")
    self._marked_always_active = nil
    self._marked_always_active_set = nil
end

-- Callback handlers
function AudiobookPlayer:onPlayPause()
    if self.on_play_pause then self.on_play_pause() end
end

function AudiobookPlayer:onSkipBack()
    if self.on_skip_back then self.on_skip_back() end
end

function AudiobookPlayer:onSkipForward()
    if self.on_skip_forward then self.on_skip_forward() end
end

function AudiobookPlayer:onPrevChapter()
    if self.on_prev_chapter then self.on_prev_chapter() end
end

function AudiobookPlayer:onNextChapter()
    if self.on_next_chapter then self.on_next_chapter() end
end

function AudiobookPlayer:onClose()
    if self.on_close then self.on_close() end
end

function AudiobookPlayer:onMinimize()
    self._scrubber_dragging = false
    self._scrubber_drag_pct = nil
    self:_updateMiniWidgets()
    -- Shrink dimen to only cover the mini bar area at the bottom
    -- so touch events pass through to the rest of the screen.
    self:_applyMinimizedGeometry()
    logger.warn("AudiobookPlayer: minimized, dimen=",
        self.dimen.x, self.dimen.y, self.dimen.w, self.dimen.h)
    -- Full refresh to erase the full-screen player image and redraw only the
    -- mini bar, avoiding a ghost of the full player controls on e-ink.
    UIManager:setDirty("all", "full")
    if self.on_minimize then self.on_minimize() end
end

function AudiobookPlayer:_restore()
    -- TTS read-along has no full-screen player: the mini bar is the whole UI.
    if self.tts_mode then return end
    -- The nudge box is positioned relative to the mini bar; drop it instead
    -- of leaving it floating over the expanded player.
    self:_closeSyncOverlay()
    self:_clearAlwaysActiveBelow()
    self._minimized = false
    -- A hold in progress cannot outlive the bar it started on.
    self._hold_on_bar = nil
    self._scrubber_dragging = false
    self._scrubber_drag_pct = nil
    -- Full-screen player covers the book (and status bars) while expanded.
    self.covers_fullscreen = true
    self.covers_footer = true
    -- Restore dimen to full screen so we receive all events again
    self.dimen.h = self.height
    self.dimen.y = 0
    UIManager:setDirty("all", "full")
end

function AudiobookPlayer:onChapterList()
    if not self.on_chapter_list then return end
    local cb = self.on_chapter_list
    -- Boox crashes when a second top-level dialog is stacked on the fullscreen
    -- player (covers_fullscreen + OpenGL).  Collapse to the mini bar first,
    -- then open the chapter picker on the next tick.
    if not self._minimized then
        pcall(function() self:onMinimize() end)
    end
    UIManager:scheduleIn(0.25, function()
        local ok, err = pcall(cb)
        if not ok then
            logger.err("AudiobookPlayer: chapter list failed:", err)
            local DL = package.loaded["audiobook_debuglog"]
            if DL and DL.log then
                pcall(DL.log, DL, "player: onChapterList failed:", tostring(err))
            end
            UIManager:show(require("ui/widget/infomessage"):new{
                text = _("Could not open chapter list.") .. "\n" .. tostring(err),
                timeout = 6,
            })
        end
    end)
end

function AudiobookPlayer:onShuffle()
    if self.on_shuffle then self.on_shuffle() end
end

function AudiobookPlayer:onLoop()
    if self.on_loop then self.on_loop() end
end

function AudiobookPlayer:onFixAudio()
    if self.on_fix_audio then self.on_fix_audio() end
end

function AudiobookPlayer:onSeek(pct)
    if self.on_seek then self.on_seek(pct) end
end

function AudiobookPlayer:onSpeed()
    local ButtonDialog = require("ui/widget/buttondialog")
    local min_speed = self.tts_mode and 0.25 or 0.5
    local max_speed = self.tts_mode and 2.0 or 3.0
    local presets = { 0.8, 1.0, 1.25, 1.5, 1.75, 2.0 }
    local player = self
    local current = self.playback_speed or 1.0

    local function closeDialog()
        if player._speed_dialog then
            UIManager:close(player._speed_dialog)
            player._speed_dialog = nil
        end
    end

    local function refreshDialog()
        local dialog = player._speed_dialog
        if not dialog then return end
        local value = dialog:getButtonById("speed_value")
        if value then value:setText(player:_speedText(), value.width) end
        local slower_10 = dialog:getButtonById("speed_slower_10")
        if slower_10 then
            slower_10:enableDisable(current >= min_speed + 0.1 - 0.001)
        end
        local slower_05 = dialog:getButtonById("speed_slower_05")
        if slower_05 then
            slower_05:enableDisable(current >= min_speed + 0.05 - 0.001)
        end
        local faster_05 = dialog:getButtonById("speed_faster_05")
        if faster_05 then
            faster_05:enableDisable(current <= max_speed - 0.05 + 0.001)
        end
        local faster_10 = dialog:getButtonById("speed_faster_10")
        if faster_10 then
            faster_10:enableDisable(current <= max_speed - 0.1 + 0.001)
        end
        for _, preset in ipairs(presets) do
            local button = dialog:getButtonById("speed_preset_" .. tostring(preset))
            if button then
                local text = (math.abs(current - preset) < 0.01 and "✓ " or "")
                    .. string.format("%g×", preset)
                button:setText(text, button.width)
            end
        end
        UIManager:setDirty(dialog, "ui")
    end

    local function applySpeed(speed, keep_open)
        speed = math.max(min_speed, math.min(max_speed,
            tonumber(speed) or 1.0))
        speed = math.floor(speed * 100 + 0.5) / 100
        if not keep_open then closeDialog() end
        current = speed
        if player.on_speed then player.on_speed(speed) end
        if keep_open then refreshDialog() end
    end

    local function adjustSpeed(delta)
        applySpeed(current + delta, true)
    end

    local preset_buttons = {}
    for _, speed in ipairs(presets) do
        local preset_speed = speed
        table.insert(preset_buttons, {
            id = "speed_preset_" .. tostring(preset_speed),
            text = (math.abs(current - preset_speed) < 0.01 and "✓ " or "")
                .. string.format("%g×", preset_speed),
            callback = function() applySpeed(preset_speed, false) end,
        })
    end

    self._speed_dialog = ButtonDialog:new{
        title = _("Playback speed"),
        _plugin_chrome = true,
        buttons = {
            {
                {
                    id = "speed_slower_10",
                    text = "− 0.1",
                    enabled = current >= min_speed + 0.1 - 0.001,
                    callback = function()
                        adjustSpeed(-0.1)
                    end,
                },
                {
                    id = "speed_slower_05",
                    text = "− 0.05",
                    enabled = current >= min_speed + 0.05 - 0.001,
                    callback = function()
                        adjustSpeed(-0.05)
                    end,
                },
                { id = "speed_value", text = self:_speedText(), enabled = false },
                {
                    id = "speed_faster_05",
                    text = "+ 0.05",
                    enabled = current <= max_speed - 0.05 + 0.001,
                    callback = function()
                        adjustSpeed(0.05)
                    end,
                },
                {
                    id = "speed_faster_10",
                    text = "+ 0.1",
                    enabled = current <= max_speed - 0.1 + 0.001,
                    callback = function()
                        adjustSpeed(0.1)
                    end,
                },
            },
            preset_buttons,
            {
                {
                    text = _("Close"),
                    callback = closeDialog,
                },
            },
        },
    }
    UIManager:show(self._speed_dialog)
end

function AudiobookPlayer:onTtsSettings()
    if self.on_tts_settings then self.on_tts_settings() end
end

-- UI update helpers
function AudiobookPlayer:setPlaying(is_playing)
    -- Always push the icon/text even when the boolean is unchanged: on Boox
    -- the mini-bar dirty region sometimes misses the first toggle.
    self.is_playing = is_playing and true or false
    local txt = self.is_playing and "⏸" or "▶"
    if self.play_pause_button then
        self.play_pause_button:setText(txt, self.play_pause_button.width)
    end
    if self._mini_play_pause then
        self._mini_play_pause:setText(txt, self._mini_play_pause.width)
    end
    if self._minimized then
        self:_dirtyChrome(self._mini_play_pause and self._mini_play_pause.dimen)
    else
        self:_dirtyChrome(self.play_pause_button and self.play_pause_button.dimen)
    end
end

--- Refresh a rectangle. Never fall back to the whole mini bar for a clock
--- tick: that full-bar repaint every second is what made e-ink flash the
--- entire chrome (and ghost a second bar over KOReader's footer).
function AudiobookPlayer:_dirtyChrome(region)
    local mode = self:_isEink() and "fast" or "ui"
    if not (region and region.w and region.h and region.w > 0 and region.h > 0) then
        if self._minimized then
            region = self:_miniTimeDirtyRegion()
        else
            UIManager:setDirty(self, mode)
            return
        end
    end
    UIManager:setDirty(self, function()
        return mode, region
    end)
end

--- Tight screen rect around the elapsed/total label (the only 1 Hz change).
function AudiobookPlayer:_miniTimeDirtyRegion()
    local t = self._mini_time
    if t and t.dimen and t.dimen.w and t.dimen.w > 0 then
        local d = t.dimen
        local pad = 2
        -- Large bar: the clock's row across the whole centre box, so a
        -- longer time is never clipped to the previous text's width.
        local box = self.large_mini_bar and self._mini_center_box
            and self._mini_center_box.dimen
        if box and box.w and box.w > 0 and box.x then
            return Geom:new{
                x = math.max(0, box.x),
                y = math.max(0, d.y - pad),
                w = box.w,
                h = d.h + pad * 2,
            }
        end
        return Geom:new{
            x = math.max(0, d.x - pad),
            y = math.max(0, d.y - pad),
            w = d.w + pad * 2,
            h = d.h + pad * 2,
        }
    end
    local y = self:_miniBarY()
    local h = math.max(12, math.floor(self._mini_height * 0.42))
    local w = math.min(Screen:scaleBySize(180), self.width)
    return Geom:new{
        x = math.floor((self.width - w) / 2),
        y = y + self._mini_height - h - 2,
        w = w,
        h = h,
    }
end

--- Show a loading line (e.g. "Loading 12 / 73") where the clock sits, so
--- the book stays readable while the audiobook loads. nil clears it.
function AudiobookPlayer:setLoadingText(text)
    if text == self._loading_text then return end
    self._loading_text = text
    self.current_time_str = text or ""
    if self.time_widget then self.time_widget:setText(self.current_time_str) end
    if self._mini_time then
        -- The loading line is wider than the clock it replaces: fit it with
        -- the same helper so the large bar shrinks it instead of clipping.
        self:_fitMiniTime(self.current_time_str)
    else
        self:_miniTextChanged()
    end
    -- The text changes width: repaint the whole bar, not the old clock rect.
    UIManager:setDirty(self, self:_isEink() and "fast" or "ui")
end

function AudiobookPlayer:updateTimeDisplay(current_sec, total_sec, force)
    -- Pollers must not overwrite the loading line with 0:00 / 0:00.
    if self._loading_text then return end
    local text
    if self._time_display_mode == "chapter" and self._current_chapter_end > self._current_chapter_start then
        local chapter_pos = math.max(0, current_sec - self._current_chapter_start)
        local chapter_dur = self._current_chapter_end - self._current_chapter_start
        text = self:_formatTime(chapter_pos) .. " / " .. self:_formatTime(chapter_dur)
    else
        text = self:_formatTime(current_sec) .. " / " .. self:_formatTime(total_sec)
    end
    if text == self.current_time_str and not force then return end
    self.current_time_str = text
    self.time_widget:setText(text)
    if self._mini_time then
        self:_fitMiniTime(text)
    end
    if self._minimized then
        if self._mini_time then
            self:_dirtyChrome(self:_miniTimeDirtyRegion())
        end
    else
        self:_dirtyChrome(self.time_widget and self.time_widget.dimen)
    end
end

function AudiobookPlayer:updateProgress(progress, force)
    -- Suppress poller updates while user is dragging the scrubber
    if self._scrubber_dragging then return end
    if progress == self.progress and not force then return end
    self.progress = progress
    self.progress_bar:setPercentage(progress / 100)
    -- The mini chrome has no scrubber: the ticking clock IS the progress
    -- display. Dirtying the whole bar here repainted all of it every 1%.
    if self._minimized then return end
    self:_dirtyChrome(self.progress_bar and self.progress_bar.dimen)
end

function AudiobookPlayer:updateChapterTitle(title)
    if title and title ~= self.chapter_title then
        self.chapter_title = title
        if self.chapter_widget then
            self.chapter_widget:setText(title)
        end
        -- Mini bar prefers chapter_title for read-aloud (see _updateMiniWidgets).
        if self._mini_title then
            self:_updateMiniWidgets()
        end
        if self._minimized then
            self:_dirtyChrome(self._mini_title and self._mini_title.dimen
                or self:_miniTimeDirtyRegion())
        else
            self:_dirtyChrome(self.chapter_widget and self.chapter_widget.dimen)
        end
    end
end

function AudiobookPlayer:_formatSleepTimerText(remaining_seconds, active)
    if not active or remaining_seconds <= 0 then
        return "⏲"
    end
    return "⏲✓"
end

function AudiobookPlayer:_formatSleepTimerRemaining(remaining_seconds)
    local m = math.floor(remaining_seconds / 60)
    local s = remaining_seconds % 60
    if m >= 60 then
        local h = math.floor(m / 60)
        m = m % 60
        return T(_("%1 h %2 min %3 s"), h, m, s)
    end
    return T(_("%1 min %2 s"), m, s)
end

function AudiobookPlayer:updateSleepTimer(remaining_seconds, active)
    self._sleep_timer_remaining = remaining_seconds or 0
    self._sleep_timer_active = active and remaining_seconds > 0
    local text = self:_formatSleepTimerText(self._sleep_timer_remaining, self._sleep_timer_active)
    if self.sleep_timer_button then
        self.sleep_timer_button:setText(text, self.sleep_timer_button.width)
    end
    UIManager:setDirty(self, function()
        if self._minimized then
            return "ui", self.dimen
        end
        if self.sleep_timer_button and self.sleep_timer_button.dimen then
            return "ui", self.sleep_timer_button.dimen
        end
        return "ui", self.dimen
    end)
end

function AudiobookPlayer:onSleepTimer()
    if self._sleep_timer_active then
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = T(_("Sleep timer active.\nTime remaining: %1\n\nCancel the timer?"), self:_formatSleepTimerRemaining(self._sleep_timer_remaining)),
            ok_text = _("Cancel"),
            cancel_text = _("Keep"),
            ok_callback = function()
                if self.on_sleep_timer_cancel then
                    self.on_sleep_timer_cancel()
                end
                self:updateSleepTimer(0, false)
            end,
        })
    else
        -- Let the plugin show a single hours+minutes picker (DateTimeWidget
        -- when available, sequential SpinWidget fallback).
        if self.plugin and self.plugin._showSleepTimerDialog then
            self.plugin:_showSleepTimerDialog(nil, function(total_minutes)
                if total_minutes and total_minutes > 0 and self.on_sleep_timer_set then
                    self.on_sleep_timer_set(total_minutes)
                    self:updateSleepTimer(total_minutes * 60, true)
                end
            end)
        else
            -- Fallback for unusual plugin states: use a single SpinWidget in minutes.
            local SpinWidget = require("ui/widget/spinwidget")
            UIManager:show(SpinWidget:new{
                title_text = _("Sleep timer"),
                info_text = _("Select minutes."),
                value = 15,
                value_min = 1,
                value_max = 180,
                value_step = 5,
                value_hold_step = 15,
                ok_text = _("Set"),
                callback = function(spin)
                    local total = spin.value
                    if total > 0 and self.on_sleep_timer_set then
                        self.on_sleep_timer_set(total)
                        self:updateSleepTimer(total * 60, true)
                    end
                end,
            })
        end
    end
end

function AudiobookPlayer:onRefocus()
    logger.warn("ABP: onRefocus called, on_refocus=", self.on_refocus and "set" or "nil")
    if self.on_refocus then
        self.on_refocus()
    end
    return true
end

function AudiobookPlayer:setCurrentChapter(chapter)
    if chapter then
        self._current_chapter_start = chapter.start_time or 0
        self._current_chapter_end = chapter.end_time or 0
    else
        self._current_chapter_start = 0
        self._current_chapter_end = 0
    end
end

function AudiobookPlayer:setTitle(title)
    self.title = title or _("Audiobook")
    if self.title_widget then
        self.title_widget:setText(self.title)
        UIManager:setDirty(self, function()
            return "ui", self.title_widget.dimen
        end)
    end
end

function AudiobookPlayer:setShuffleActive(active)
    if self.shuffle_button then
        self.shuffle_button.bordersize = active and Size.border.default or 0
        self.shuffle_button:init()
        UIManager:setDirty(self, function()
            return "ui", self.shuffle_button.dimen
        end)
    end
end

function AudiobookPlayer:setLoopActive(active)
    if self.loop_button then
        self.loop_button.bordersize = active and Size.border.default or 0
        self.loop_button:init()
        UIManager:setDirty(self, function()
            return "ui", self.loop_button.dimen
        end)
    end
end

function AudiobookPlayer:_buildOutputWidget(name)
    local max_w = self.width - Size.padding.small * 4
    local face = Font:getFace("cfont", 12)
    -- Simple word-wrap: split into up to 2 lines at word boundaries.
    local lines = {}
    if name and name ~= "" then
        local words = {}
        for w in name:gmatch("%S+") do
            table.insert(words, w)
        end
        local line1, line2 = "", ""
        for i, w in ipairs(words) do
            local test = line1 .. (line1 ~= "" and " " or "") .. w
            local tw = RenderText:sizeUtf8Text(0, max_w, face, test, true).x
            if tw <= max_w then
                line1 = test
            else
                -- remaining words go to line 2
                line2 = table.concat(words, " ", i)
                break
            end
        end
        if line1 ~= "" then table.insert(lines, line1) end
        if line2 ~= "" then
            local tw = RenderText:sizeUtf8Text(0, max_w, face, line2, true).x
            if tw > max_w then
                -- Truncate with ellipsis if still too long
                line2 = line2:sub(1, math.floor(#line2 * 0.8)) .. "…"
            end
            table.insert(lines, line2)
        end
    end
    if #lines == 0 then
        lines = { name or "" }
    end
    local widgets = {}
    for _, line in ipairs(lines) do
        table.insert(widgets, TextWidget:new{
            text = line,
            face = face,
            max_width = max_w,
        })
    end
    local vg = VerticalGroup:new{ align = "center" }
    for _, w in ipairs(widgets) do
        table.insert(vg, w)
    end
    return vg
end

function AudiobookPlayer:updateOutputName(name)
    if name and name ~= self.output_name then
        self.output_name = name
        self.output_widget = self:_buildOutputWidget(name)
        if self._minimized then
            self:_updateMiniWidgets()
            UIManager:setDirty(self, function()
                return "ui", self.dimen
            end)
        else
            UIManager:setDirty(self, function()
                return "ui", self.output_widget and self.output_widget.dimen or self.dimen
            end)
        end
    end
end

function AudiobookPlayer:_buildCoverFrame()
    local cover_height = self._cover_height or math.floor(math.min(self.width, self.height) * 0.32)
    local cover_width = self._cover_width or math.floor(cover_height * 0.75)

    -- Cache cover frames by path + dimensions so rotation does not re-decode and
    -- re-scale the image every time.
    local cache_key = string.format("%s|%dx%d", self.cover_image_path or "", cover_width, cover_height)
    if self._cover_frame_cache and self._cover_frame_cache[cache_key] then
        return self._cover_frame_cache[cache_key]
    end

    local frame
    if self.cover_image_path then
        local padding = Size.padding.small
        local max_w = cover_width - padding * 2
        local max_h = cover_height - padding * 2

        -- Let ImageWidget auto-scale the image to fit inside max_w x max_h
        -- without cropping.  scale_factor = 0 uses math.min so the entire
        -- image is visible, centered with blank space on the shorter side.
        local scale_factor = 0

        local function try_image(path)
            local widget = ImageWidget:new{
                file = path,
                width = max_w,
                height = max_h,
                scale_factor = scale_factor,
            }
            -- Force an early render so image-cache exhaustion is caught here
            -- instead of during the widget paint cycle (which would crash).
            widget:getSize()
            return widget
        end

        local ok, image_widget = pcall(try_image, self.cover_image_path)

        -- If the full-size cover exhausted KOReader's image cache, try a
        -- small thumbnail generated by ffmpeg (fits in ~200 kB vs ~4 MB).
        if not ok or not image_widget then
            local thumb_path = self.cover_image_path .. ".thumb.jpg"
            local ffmpeg_cmd = string.format(
                '"plugins/audiobook.koplugin/bin/ffmpeg" -y -i "%s" -vf "scale=300:-1" -q:v 2 -f image2 -vframes 1 "%s" 2>/dev/null',
                self.cover_image_path:gsub('"', '\\"'),
                thumb_path:gsub('"', '\\"')
            )
            os.execute(ffmpeg_cmd)
            local f = io.open(thumb_path, "r")
            if f then
                f:close()
                ok, image_widget = pcall(try_image, thumb_path)
            end
        end

        if ok and image_widget then
            frame = FrameContainer:new{
                width = cover_width,
                height = cover_height,
                background = self:_getThemeBackground(),
                bordersize = 0,
                padding = 0,
                CenterContainer:new{
                    dimen = Geom:new{ w = cover_width, h = cover_height },
                    image_widget,
                },
            }
        end
    end

    if not frame then
        -- Fallback: placeholder inside a framed box that blends with the theme
        local inner_widget = TextWidget:new{
            text = "♪",
            face = Font:getFace("cfont", 36),
        }
        frame = FrameContainer:new{
            width = cover_width,
            height = cover_height,
            background = self:_getThemeBackground(),
            bordersize = Size.border.thin,
            radius = Screen:scaleBySize(4),
            padding = 0,
            CenterContainer:new{
                dimen = Geom:new{ w = cover_width, h = cover_height },
                inner_widget,
            },
        }
    end

    if not self._cover_frame_cache then self._cover_frame_cache = {} end
    self._cover_frame_cache[cache_key] = frame
    return frame
end

-- ── Arrangeable large bar ───────────────────────────────────────────
-- Default order, left to right. "title" stands for the title and clock:
-- buttons before it sit on its left, buttons after it on its right. ✕
-- always stays last. Each bar shows only the buttons that apply to it
-- (sync for read-along, speed and settings for TTS). Labels are for the
-- arrange list.
AudiobookPlayer.BAR_ITEMS = {
    { id = "skip_back",    label = function() return _("Rewind / previous sentence") end },
    { id = "play",         label = function() return _("Play / pause") end },
    { id = "skip_forward", label = function() return _("Forward / next sentence") end },
    { id = "chapters",     label = function() return _("Chapters") end },
    { id = "vol_down",     label = function() return _("Volume down") end },
    { id = "vol_up",       label = function() return _("Volume up") end },
    { id = "title",        label = function() return _("— Title and time —") end },
    { id = "sync_minus",   label = function() return _("Sync earlier") end },
    { id = "sync_plus",    label = function() return _("Sync later") end },
    { id = "speed",        label = function() return _("Speed (text-to-speech)") end },
    { id = "settings",     label = function() return _("Settings (text-to-speech)") end },
    { id = "refocus",      label = function() return _("Go to the line being read") end },
}

--- Whether bar item `id` is shown given the saved `bar_hidden_buttons` map.
--- Play/pause always remains visible so playback can never be stranded.
function AudiobookPlayer.isBarButtonVisible(hidden, id)
    if id == "play" then return true end
    return not (type(hidden) == "table" and hidden[id] == true)
end

function AudiobookPlayer:_isBarButtonVisible(id)
    local p = self.plugin
    local hidden = p and p.getSetting and p:getSetting("bar_hidden_buttons", nil)
    return AudiobookPlayer.isBarButtonVisible(hidden, id)
end

function AudiobookPlayer:_isSentenceSkipMode()
    if self.tts_mode then return true end
    if self.overlay_mode or self.has_sentences then
        local p = self.plugin
        if p and p.getSetting and p:getSetting("readalong_skip_mode", "time") == "sentence" then
            return true
        end
    end
    return false
end

function AudiobookPlayer:_skipBackLabel(_mini)
    if self:_isSentenceSkipMode() then
        return "⏴S"
    end
    local p = self.plugin
    local secs = (p and p.getSetting and tonumber(p:getSetting("skip_back_seconds", 30))) or 30
    secs = math.max(1, math.floor(secs))
    return "⏴" .. tostring(secs)
end

function AudiobookPlayer:_skipForwardLabel(_mini)
    if self:_isSentenceSkipMode() then
        return "S⏵"
    end
    local p = self.plugin
    local secs = (p and p.getSetting and tonumber(p:getSetting("skip_forward_seconds", 30))) or 30
    secs = math.max(1, math.floor(secs))
    return tostring(secs) .. "⏵"
end

--- The saved bar order (ids), with every known id present. Ids the saved
--- list lacks (buttons added in a later version) keep their default side.
function AudiobookPlayer.barOrder(saved)
    local items = AudiobookPlayer.BAR_ITEMS
    local seq, seen, known = {}, {}, {}
    for _i, it in ipairs(items) do known[it.id] = true end
    if type(saved) == "table" then
        for _i, id in ipairs(saved) do
            if known[id] and not seen[id] then
                table.insert(seq, id)
                seen[id] = true
            end
        end
    end
    local title_pos
    for i, id in ipairs(seq) do if id == "title" then title_pos = i end end
    local before_title = true
    for _i, it in ipairs(items) do
        if it.id == "title" then before_title = false end
        if not seen[it.id] then
            if before_title and title_pos then
                table.insert(seq, title_pos, it.id)
                title_pos = title_pos + 1
            else
                table.insert(seq, it.id)
                if it.id == "title" then title_pos = #seq end
            end
            seen[it.id] = true
        end
    end
    return seq
end

function AudiobookPlayer:_barOrder()
    local p = self.plugin
    return AudiobookPlayer.barOrder(p and p.getSetting and p:getSetting("bar_button_order", nil))
end

--- Split the buttons present (by id) into the lists left and right of the
--- title, in the saved order.
function AudiobookPlayer:_orderBar(by_id)
    local left, right = {}, {}
    local side = left
    for _i, id in ipairs(self:_barOrder()) do
        if id == "title" then
            side = right
        elseif by_id[id] and self:_isBarButtonVisible(id) then
            table.insert(side, by_id[id])
        end
    end
    return left, right
end

--- Lay the mini bar out again after its order, visibility, or skip settings changed.
function AudiobookPlayer:refreshLayout()
    if self.skip_back_button then
        self.skip_back_button:setText(self:_skipBackLabel(false), self.skip_back_button.width)
    end
    if self.skip_forward_button then
        self.skip_forward_button:setText(self:_skipForwardLabel(false), self.skip_forward_button.width)
    end
    local builder = self.large_mini_bar and self._buildLargeMiniBar or self._buildClassicMiniBar
    local ok, err = pcall(builder, self)
    if not ok then
        logger.warn("AudiobookPlayer: bar rebuild failed:", err)
        return
    end
    self:_updateMiniWidgets()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

--- Remember the bar's centre stack (title over clock). It places each line
--- once, from that line's width at the time, so a line whose text changes is
--- drawn from the old place: a clock that started empty ran from the middle
--- and was cut off under the buttons. Place the lines again on a change.
function AudiobookPlayer:_keepMiniCenter(stack)
    self._mini_center_stack = stack
    return stack
end

function AudiobookPlayer:_miniTextChanged()
    local stack = self._mini_center_stack
    if stack and stack.resetLayout then stack:resetLayout() end
end

-- ── Large bar text that always fits ─────────────────────────────────
-- Font sizes tried, largest first. The title wraps onto two lines at the
-- smallest size before anything is cut; the clock line only shrinks.
local MINI_TITLE_SIZES = { 15, 14, 13, 12 }
local MINI_TIME_SIZES = { 12, 11, 10 }

--- Largest size in `sizes` at which `text` fits `max_w` on one line.
-- @return size, fits
local function fitSize(text, sizes, max_w)
    for _i, size in ipairs(sizes) do
        local probe = TextWidget:new{ text = text, face = Font:getFace("cfont", size) }
        local w = probe:getSize().w
        probe:free()
        if w <= max_w then return size, true end
    end
    return sizes[#sizes], false
end

--- The bar's title line: chapter, else track or book, else the return cue.
function AudiobookPlayer:_miniTitleText()
    if self._return_hint_active then
        return _("Return to read-aloud")
    end
    local track = self.chapter_title
    if not track or track == "" then
        track = self.output_name
    end
    if not track or track == "" then
        track = self.title or _("Audiobook")
    end
    return track
end

--- Title widget for the large bar: one line at the largest size that fits,
--- else two lines at the smallest (ellipsis only past two lines).
function AudiobookPlayer:_fittedMiniTitle(text, max_w)
    local size, fits = fitSize(text, MINI_TITLE_SIZES, max_w)
    if fits or self.tts_mode then
        -- TTS cycles short info lines through this widget: stay one line.
        return TextWidget:new{
            text = text,
            face = Font:getFace("cfont", size),
            max_width = max_w,
            truncate_left = false,
        }
    end
    local face = Font:getFace("cfont", size)
    local box = TextBoxWidget:new{
        text = text, face = face, width = max_w, alignment = "center",
    }
    local lh = box.line_height_px
    if lh and box:getSize().h > lh * 2 then
        box:free()
        box = TextBoxWidget:new{
            text = text, face = face, width = max_w, alignment = "center",
            height = lh * 2, height_overflow_show_ellipsis = true,
        }
    end
    return box
end

--- Set a one-line title (TTS info, or a title that fitted on one line) so
--- it still fits: shrink the font for longer text.
function AudiobookPlayer:_fitMiniTitle(text)
    local t = self._mini_title
    if not t then return end
    text = text or ""
    local max_w = self.large_mini_bar and self._mini_center_w
    if max_w and not t.line_height_px and self._mini_title_fit_text ~= text then
        self._mini_title_fit_text = text
        t.face = Font:getFace("cfont", (fitSize(text, MINI_TITLE_SIZES, max_w)))
    end
    t:setText(text)
    self:_miniTextChanged()
end

--- Set the clock line so it always fits. Re-fitted only when the text's
--- length changes, so the ticking clock is not measured every second.
function AudiobookPlayer:_fitMiniTime(text)
    local t = self._mini_time
    if not t then return end
    text = text or ""
    local max_w = self.large_mini_bar and self._mini_center_w
    if max_w and self._mini_time_fit_key ~= #text then
        self._mini_time_fit_key = #text
        t.face = Font:getFace("cfont", (fitSize(text, MINI_TIME_SIZES, max_w)))
    end
    t:setText(text)
    self:_miniTextChanged()
end

--- Optional large mini bar (large_mini_bar).  Sized for fingers on e-ink:
--- a tall strip, buttons that answer to their whole column
--- (_isTapOnMiniButton), a wide outlined play/pause as the anchor, and a
--- single rule on top instead of a boxed frame.  Carries the same buttons
--- as the classic bar and sets the same self._mini_* fields; keep the button
--- set in sync with the classic builder in setupUI when either changes.
function AudiobookPlayer:_clearMiniButtonRefs()
    self._mini_play_pause = nil
    self._mini_skip_back = nil
    self._mini_skip_forward = nil
    self._mini_chapters = nil
    self._mini_vol_minus = nil
    self._mini_vol_plus = nil
    self._mini_sync_minus = nil
    self._mini_sync_plus = nil
    self._mini_speed = nil
    self._mini_settings = nil
    self._mini_refocus = nil
    self._mini_close = nil
    self._mini_title = nil
    self._mini_time = nil
    self._mini_center_box = nil
end

--- Classic compact mini bar (default when large_mini_bar is off).
--- Respects bar_hidden_buttons and bar_button_order just like the large bar.
function AudiobookPlayer:_buildClassicMiniBar()
    self:_clearMiniButtonRefs()
    self._mini_height = Screen:scaleBySize(44)
    local spacing = Size.padding.default
    local show_title = self:_isBarButtonVisible("title")

    -- Count visible buttons so narrow screens shrink gracefully when many
    -- buttons are enabled.
    local n_buttons = 2 -- play + close
    if self.on_skip_back and self:_isBarButtonVisible("skip_back") then n_buttons = n_buttons + 1 end
    if self.on_skip_forward and self:_isBarButtonVisible("skip_forward") then n_buttons = n_buttons + 1 end
    if self.on_chapter_list and self:_isBarButtonVisible("chapters") then n_buttons = n_buttons + 1 end
    if not self.tts_mode and self.on_volume then
        if self:_isBarButtonVisible("vol_down") then n_buttons = n_buttons + 1 end
        if self:_isBarButtonVisible("vol_up") then n_buttons = n_buttons + 1 end
    end
    if self.tts_mode then
        if self:_isBarButtonVisible("speed") then n_buttons = n_buttons + 1 end
        if self:_isBarButtonVisible("settings") then n_buttons = n_buttons + 1 end
    elseif self.on_sync_nudge then
        if self:_isBarButtonVisible("sync_minus") then n_buttons = n_buttons + 1 end
        if self:_isBarButtonVisible("sync_plus") then n_buttons = n_buttons + 1 end
    end
    if self.on_refocus and self:_isBarButtonVisible("refocus") then n_buttons = n_buttons + 1 end

    local min_title_w = show_title and math.max(Screen:scaleBySize(110), math.floor(self.width * 0.20)) or 0
    local n_gaps = n_buttons + (show_title and 3 or 2)
    local max_btn = self._mini_height - 20
    local budget = self.width - min_title_w - spacing * n_gaps
    local mini_btn_size = math.max(Screen:scaleBySize(22), math.min(max_btn, math.floor(budget / math.max(1, n_buttons))))
    local skip_btn_w = math.max(mini_btn_size, Screen:scaleBySize(36))

    local function miniButton(text, font_size, callback, w)
        return Button:new{
            text = text,
            width = w or mini_btn_size,
            height = mini_btn_size,
            text_font_size = font_size,
            callback = callback,
            bordersize = 0,
            show_parent = self,
        }
    end

    self._mini_play_pause = miniButton(self.is_playing and "⏸" or "▶", 18, function() self:onPlayPause() end)
    self._mini_close = miniButton("✕", 16, function() self:onClose() end)

    if self.on_skip_back and self:_isBarButtonVisible("skip_back") then
        self._mini_skip_back = miniButton(self:_skipBackLabel(true), 11, function() self:onSkipBack() end, skip_btn_w)
    end
    if self.on_skip_forward and self:_isBarButtonVisible("skip_forward") then
        self._mini_skip_forward = miniButton(self:_skipForwardLabel(true), 11, function() self:onSkipForward() end, skip_btn_w)
    end
    if self.on_refocus and self:_isBarButtonVisible("refocus") then
        self._mini_refocus = miniButton("○", 18, function() self:onRefocus() end)
    end
    if self.on_chapter_list and self:_isBarButtonVisible("chapters") then
        self._mini_chapters = miniButton("☰", 16, function() self:onChapterList() end)
    end
    if self.tts_mode then
        if self:_isBarButtonVisible("speed") then
            self._mini_speed = miniButton(self:_speedText(), 11, function() self:onSpeed() end)
        end
        if self:_isBarButtonVisible("settings") then
            self._mini_settings = miniButton("⚙", 16, function() self:onTtsSettings() end)
        end
    elseif self.on_sync_nudge then
        if self:_isBarButtonVisible("sync_minus") then
            self._mini_sync_minus = miniButton("−", 16, function() self:_nudgeSync(-100) end)
        end
        if self:_isBarButtonVisible("sync_plus") then
            self._mini_sync_plus = miniButton("+", 16, function() self:_nudgeSync(100) end)
        end
    end
    if not self.tts_mode and self.on_volume then
        if self:_isBarButtonVisible("vol_down") then
            self._mini_vol_minus = miniButton("♪−", 13, function() self:_applyVolume(-10) end)
        end
        if self:_isBarButtonVisible("vol_up") then
            self._mini_vol_plus = miniButton("♪+", 13, function() self:_applyVolume(10) end)
        end
    end

    local by_id = {
        skip_back = self._mini_skip_back,
        play = self._mini_play_pause,
        skip_forward = self._mini_skip_forward,
        chapters = self._mini_chapters,
        vol_down = self._mini_vol_minus,
        vol_up = self._mini_vol_plus,
        sync_minus = self._mini_sync_minus,
        sync_plus = self._mini_sync_plus,
        speed = self._mini_speed,
        settings = self._mini_settings,
        refocus = self._mini_refocus,
    }
    local left_buttons, right_buttons = self:_orderBar(by_id)

    local function width_of(w) return w and w:getSize().w or 0 end
    local used = spacing * (#left_buttons + #right_buttons + 3) + width_of(self._mini_close)
    for _i, b in ipairs(left_buttons) do used = used + width_of(b) end
    for _i, b in ipairs(right_buttons) do used = used + width_of(b) end
    local center_max_width = math.max(0, self.width - used - Size.border.thin * 2)
    self._mini_center_w = center_max_width

    local row_items = { align = "center", HorizontalSpan:new{ width = spacing } }
    local function add(w)
        table.insert(row_items, w)
        table.insert(row_items, HorizontalSpan:new{ width = spacing })
    end
    for _i, b in ipairs(left_buttons) do add(b) end

    if show_title then
        self._mini_title = TextWidget:new{
            text = self:_miniTitleText(),
            face = Font:getFace("cfont", 13),
            max_width = center_max_width,
            truncate_left = false,
        }
        local mini_center
        if self.tts_mode then
            self._mini_time = nil
            mini_center = VerticalGroup:new{
                align = "center",
                self._mini_title,
            }
        else
            self._mini_time = TextWidget:new{
                text = self.current_time_str or "",
                face = Font:getFace("cfont", 11),
                max_width = center_max_width,
            }
            mini_center = VerticalGroup:new{
                align = "center",
                self._mini_title,
                self._mini_time,
            }
        end
        self._mini_center_box = CenterContainer:new{
            dimen = Geom:new{ w = center_max_width, h = self._mini_height },
            self:_keepMiniCenter(mini_center),
        }
        add(self._mini_center_box)
    elseif center_max_width > 0 then
        table.insert(row_items, HorizontalSpan:new{ width = center_max_width })
    end

    for _i, b in ipairs(right_buttons) do add(b) end
    add(self._mini_close)
    local mini_row = HorizontalGroup:new(row_items)

    self._mini_bar = FrameContainer:new{
        width = self.width,
        height = self._mini_height,
        background = self:_getThemeBackground(),
        bordersize = Size.border.thin,
        padding = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = self._mini_height - Size.border.thin * 2 },
            mini_row,
        },
    }
end

function AudiobookPlayer:_buildLargeMiniBar()
    self:_clearMiniButtonRefs()
    self._mini_height = Screen:scaleBySize(64)
    local rule_h = Size.line.thick
    local inner_h = self._mini_height - rule_h
    local gap = Size.padding.large
    self._mini_hit_slop = math.floor(gap / 2)
    local show_title = self:_isBarButtonVisible("title")

    -- Count the buttons this bar will carry so they can shrink together on
    -- narrow screens instead of squeezing the title to nothing.
    local n_buttons = 1 -- close (play is counted separately via play_ratio)
    if self.on_skip_back and self:_isBarButtonVisible("skip_back") then n_buttons = n_buttons + 1 end
    if self.on_skip_forward and self:_isBarButtonVisible("skip_forward") then n_buttons = n_buttons + 1 end
    if self.on_refocus and self:_isBarButtonVisible("refocus") then n_buttons = n_buttons + 1 end
    if self.on_chapter_list and self:_isBarButtonVisible("chapters") then n_buttons = n_buttons + 1 end
    if self.tts_mode then
        if self:_isBarButtonVisible("speed") then n_buttons = n_buttons + 1 end
        if self:_isBarButtonVisible("settings") then n_buttons = n_buttons + 1 end
    elseif self.on_sync_nudge then
        if self:_isBarButtonVisible("sync_minus") then n_buttons = n_buttons + 1 end
        if self:_isBarButtonVisible("sync_plus") then n_buttons = n_buttons + 1 end
    end
    if not self.tts_mode and self.on_volume then
        if self:_isBarButtonVisible("vol_down") then n_buttons = n_buttons + 1 end
        if self:_isBarButtonVisible("vol_up") then n_buttons = n_buttons + 1 end
    end
    local play_ratio = 1.5
    local n_gaps = n_buttons + (show_title and 4 or 3) -- between items, around the title and separator
    -- Keep the title readable: sizing the buttons from 84% of the width left
    -- only about 175 px for it on a 1072-px screen, so long chapter names
    -- truncated hard. Reserve a minimum title width first and size the
    -- buttons from what remains.
    local min_title_w = show_title and math.max(Screen:scaleBySize(150), math.floor(self.width * 0.26)) or 0
    local budget = self.width - min_title_w - Size.line.medium - gap * n_gaps
    local mini_btn_size = math.max(Screen:scaleBySize(28), math.min(
        inner_h - Screen:scaleBySize(8),
        math.floor(budget / (n_buttons + play_ratio))))
    local play_w = math.floor(mini_btn_size * play_ratio)

    local function miniButton(text, font_size, callback, w)
        return Button:new{
            text = text,
            width = w or mini_btn_size,
            height = mini_btn_size,
            text_font_size = font_size,
            callback = callback,
            bordersize = 0,
            show_parent = self,
        }
    end

    self._mini_play_pause = Button:new{
        text = self.is_playing and "⏸" or "▶",
        width = play_w,
        -- Button draws its border and padding outside this height; take them
        -- off so the outline keeps clear of the bar's edges.
        height = mini_btn_size - (Size.border.thick + Size.padding.button) * 2,
        text_font_size = 26,
        callback = function() self:onPlayPause() end,
        bordersize = Size.border.thick,
        radius = Screen:scaleBySize(10),
        show_parent = self,
    }

    self._mini_close = miniButton("✕", 20, function() self:onClose() end)

    if self.on_skip_back and self:_isBarButtonVisible("skip_back") then
        local w = math.max(mini_btn_size, Screen:scaleBySize(44))
        self._mini_skip_back = miniButton(self:_skipBackLabel(true), 14, function() self:onSkipBack() end, w)
    end
    if self.on_skip_forward and self:_isBarButtonVisible("skip_forward") then
        local w = math.max(mini_btn_size, Screen:scaleBySize(44))
        self._mini_skip_forward = miniButton(self:_skipForwardLabel(true), 14, function() self:onSkipForward() end, w)
    end

    if self.on_refocus and self:_isBarButtonVisible("refocus") then
        self._mini_refocus = miniButton("○", 22, function() self:onRefocus() end)
    end

    -- Chapter list on the mini bar (overlay): avoids expanding the fullscreen
    -- player just to tap ☰, which was crashing on Boox.
    if self.on_chapter_list and self:_isBarButtonVisible("chapters") then
        self._mini_chapters = miniButton("☰", 22, function() self:onChapterList() end)
    end

    -- Read-along: sync-offset nudges.  TTS: speed and the settings gear.
    if self.tts_mode then
        if self:_isBarButtonVisible("speed") then
            self._mini_speed = miniButton(self:_speedText(), 15, function() self:onSpeed() end)
        end
        if self:_isBarButtonVisible("settings") then
            self._mini_settings = miniButton("⚙", 22, function() self:onTtsSettings() end)
        end
    elseif self.on_sync_nudge then
        if self:_isBarButtonVisible("sync_minus") then
            self._mini_sync_minus = miniButton("−", 22, function() self:_nudgeSync(-100) end)
        end
        if self:_isBarButtonVisible("sync_plus") then
            self._mini_sync_plus = miniButton("+", 22, function() self:_nudgeSync(100) end)
        end
    end

    -- Volume nudge buttons (♪− / ♪+).  These belong to audiobook and music
    -- playback; TTS reaches volume from its settings gear instead, so its
    -- mini bar stays uncluttered.
    if not self.tts_mode and self.on_volume then
        if self:_isBarButtonVisible("vol_down") then
            self._mini_vol_minus = miniButton("♪−", 17, function() self:_applyVolume(-10) end)
        end
        if self:_isBarButtonVisible("vol_up") then
            self._mini_vol_plus = miniButton("♪+", 17, function() self:_applyVolume(10) end)
        end
    end

    -- The saved order (General settings > Arrange the bar's buttons): which
    -- side of the title each button sits on, and in what order. Only the
    -- buttons this bar carries (and that are not hidden) take part.
    local by_id = {
        skip_back = self._mini_skip_back,
        play = self._mini_play_pause,
        skip_forward = self._mini_skip_forward,
        chapters = self._mini_chapters,
        vol_down = self._mini_vol_minus,
        vol_up = self._mini_vol_plus,
        sync_minus = self._mini_sync_minus,
        sync_plus = self._mini_sync_plus,
        speed = self._mini_speed,
        settings = self._mini_settings,
        refocus = self._mini_refocus,
    }
    local left_buttons, right_buttons = self:_orderBar(by_id)

    -- Whatever width the buttons leave goes to the centered title stack.
    -- Measured from the buttons as built, so it stays right whatever they
    -- carry.
    local function width_of(w) return w and w:getSize().w or 0 end
    local used = gap * (#left_buttons + #right_buttons + (show_title and 4 or 3))
        + Size.line.medium + width_of(self._mini_close)
    for _i, b in ipairs(left_buttons) do used = used + width_of(b) end
    for _i, b in ipairs(right_buttons) do used = used + width_of(b) end
    local center_max_width = math.max(0, self.width - used)
    -- Later text on the bar (clock, chapter changes) is fitted to this.
    self._mini_center_w = center_max_width

    local row_items = { align = "center", HorizontalSpan:new{ width = gap } }
    local function add(w)
        table.insert(row_items, w)
        table.insert(row_items, HorizontalSpan:new{ width = gap })
    end
    for _i, b in ipairs(left_buttons) do add(b) end

    if show_title then
        -- Create the centered title stack now that side buttons have reserved
        -- their full width, so the text cannot overlap the volume/sync buttons.
        -- TTS carries no time on the bar: read-along has no meaningful clock
        -- (there is no audio timeline, only sentences), so the line is dropped.
        -- Title and clock are sized to fit instead of being cut off.
        local title_text = self:_miniTitleText()
        self._mini_title_built_text = title_text
        self._mini_title_fit_text = title_text
        self._mini_time_fit_key = nil
        self._mini_title = self:_fittedMiniTitle(title_text, center_max_width)
        local mini_center
        if self.tts_mode then
            self._mini_time = nil
            mini_center = VerticalGroup:new{
                align = "center",
                self._mini_title,
            }
        else
            -- Sized for the clock's shape ("88:88 / 88:88", with hours when the
            -- current text has them), so ticking never needs a bigger font box.
            local shape = self.current_time_str and self.current_time_str ~= ""
                and (self.current_time_str:gsub("%d", "8")) or ""
            if #shape < #"88:88 / 88:88" then shape = "88:88 / 88:88" end
            self._mini_time = TextWidget:new{
                text = self.current_time_str or "",
                face = Font:getFace("cfont", (fitSize(shape, MINI_TIME_SIZES, center_max_width))),
                max_width = center_max_width,
            }
            self._mini_time_fit_key = #(self.current_time_str or "")
            mini_center = VerticalGroup:new{
                align = "center",
                self._mini_title,
                VerticalSpan:new{ width = Size.span.vertical_default },
                self._mini_time,
            }
        end
        -- Kept so the clock's repaint covers the whole centre width (see
        -- _miniTimeDirtyRegion).
        self._mini_center_box = CenterContainer:new{
            dimen = Geom:new{ w = center_max_width, h = inner_h },
            self:_keepMiniCenter(mini_center),
        }
        add(self._mini_center_box)
    elseif center_max_width > 0 then
        table.insert(row_items, HorizontalSpan:new{ width = center_max_width })
    end

    for _i, b in ipairs(right_buttons) do add(b) end
    -- A short divider keeps ✕ apart from the buttons used while listening.
    add(LineWidget:new{
        dimen = Geom:new{ w = Size.line.medium, h = math.floor(mini_btn_size * 0.6) },
        background = Blitbuffer.COLOR_GRAY,
    })
    add(self._mini_close)
    local mini_row = HorizontalGroup:new(row_items)

    self._mini_bar = FrameContainer:new{
        width = self.width,
        height = self._mini_height,
        background = self:_getThemeBackground(),
        bordersize = 0,
        padding = 0,
        VerticalGroup:new{
            LineWidget:new{
                dimen = Geom:new{ w = self.width, h = rule_h },
                background = Blitbuffer.COLOR_BLACK,
            },
            CenterContainer:new{
                dimen = Geom:new{ w = self.width, h = inner_h },
                mini_row,
            },
        },
    }
end

--- Large mini bar: buttons answer to their whole column.  The caller has
--- already checked the tap is on the bar, so any x within the button (plus
--- half the gap beside it) counts, even when the finger lands above or below.
function AudiobookPlayer:_isTapOnMiniButton(pos, widget)
    if not self.large_mini_bar then
        return self:_isTapOnWidget(pos, widget)
    end
    if not widget or not widget.dimen then return false end
    local d = widget.dimen
    local slop = self._mini_hit_slop or 0
    return pos.x >= d.x - slop and pos.x <= d.x + d.w + slop
end

function AudiobookPlayer:_syncText(offset_ms)
    if not offset_ms then
        local p = self.plugin
        offset_ms = (p and p.getSetting and p:getSetting("smil_sync_offset_ms", 0)) or 0
    end
    return string.format("Sync %+.1f s", offset_ms / 1000)
end

--- Shift the read-along highlight timing by delta_ms.  Minimized: the new
--- value shows in an overlay above the bar.  Full screen (line-by-line
--- view): the label between the sync buttons updates in place.
function AudiobookPlayer:_nudgeSync(delta_ms)
    if not self.on_sync_nudge then return end
    local v = self.on_sync_nudge(delta_ms)
    if not v then return end
    if self.sync_widget then
        self.sync_widget:setText(self:_syncText(v))
    end
    if self._minimized then
        local ok, err = pcall(self._showSyncOverlay, self, v)
        if not ok then logger.err("AudiobookPlayer: sync overlay failed:", err) end
    elseif self._sync_label_box then
        UIManager:setDirty(self, function()
            return "fast", self._sync_label_box.dimen
        end)
    end
end

--- One wrapped, centered line of the line-by-line view.  Text taller than
--- its slot is cut with an ellipsis rather than spilling into its neighbours.
function AudiobookPlayer:_makeLineWidget(i, text)
    local spec = self._line_specs[i]
    local function build(height)
        return TextBoxWidget:new{
            text = text or "",
            face = Font:getFace("cfont", spec.size),
            bold = spec.bold,
            fgcolor = spec.color,
            bgcolor = self:_getThemeBackground(),
            width = self._cover_width,
            alignment = "center",
            height = height,
            height_adjust = height and true or false,
            height_overflow_show_ellipsis = height and true or false,
        }
    end
    local w = build(nil)
    if w:getSize().h > spec.h then
        w:free()
        w = build(spec.h)
    end
    return w
end

--- Line-by-line view: the sentence being narrated, large and bold, with the
--- previous and next sentences in gray above and below it.
function AudiobookPlayer:_buildLinesFrame()
    local h = self._cover_height
    local gap = Size.padding.large
    local side_h = math.floor(h * 0.22)
    self._line_specs = {
        { size = 17, color = Blitbuffer.COLOR_DARK_GRAY, h = side_h },
        { size = 26, bold = true, color = Blitbuffer.COLOR_BLACK, h = h - side_h * 2 - gap * 2 },
        { size = 17, color = Blitbuffer.COLOR_DARK_GRAY, h = side_h },
    }
    local lines = self._lines or {}
    self._line_slots = {}
    local group = VerticalGroup:new{ align = "center" }
    for i = 1, 3 do
        self._line_slots[i] = CenterContainer:new{
            dimen = Geom:new{ w = self._cover_width, h = self._line_specs[i].h },
            self:_makeLineWidget(i, lines[i]),
        }
        if i > 1 then
            table.insert(group, VerticalSpan:new{ width = gap })
        end
        table.insert(group, self._line_slots[i])
    end
    return FrameContainer:new{
        background = self:_getThemeBackground(),
        bordersize = 0,
        padding = 0,
        group,
    }
end

--- Show the narration's previous, current and next sentence (lines_mode).
function AudiobookPlayer:setLines(prev, cur, nxt)
    local lines = { prev or "", cur or "", nxt or "" }
    local old = self._lines
    if old and old[1] == lines[1] and old[2] == lines[2] and old[3] == lines[3] then return end
    self._lines = lines
    if not self._line_slots then return end
    for i = 1, 3 do
        if not old or old[i] ~= lines[i] then
            local slot = self._line_slots[i]
            local stale = slot[1]
            slot[1] = self:_makeLineWidget(i, lines[i])
            if stale and stale.free then stale:free() end
        end
    end
    if self.visible and not self._minimized and not self.suppressed then
        UIManager:setDirty(self, function()
            return "ui", self.cover_frame and self.cover_frame.dimen or nil
        end)
    end
end

function AudiobookPlayer:setCoverImage(path)
    self.cover_image_path = path
    self._cover_frame_cache = nil
    -- Rebuild the cover frame widget
    if self.cover_frame then
        self.cover_frame = self:_buildCoverFrame()
        -- Rebuild the main layout with the new cover frame
        self:setupUI()
        -- Restore other state
        if self.chapter_title and self.chapter_title ~= "" then
            self.chapter_widget:setText(self.chapter_title)
        end
        if self.output_name and self.output_name ~= "" then
            self.output_widget = self:_buildOutputWidget(self.output_name)
        end
        self.time_widget:setText(self.current_time_str or "0:00 / 0:00")
        self.progress_bar:setPercentage((self.progress or 0) / 100)
        self.play_pause_button:setText(self.is_playing and "⏸" or "▶", self.play_pause_button.width)
        self.speed_button:setText(self:_speedText(), self.speed_button.width)
        UIManager:setDirty(self, "ui")
    end
end

function AudiobookPlayer:updateSpeed(speed)
    speed = tonumber(speed) or 1.0
    self.playback_speed = speed
    if self.speed_button then
        self.speed_button:setText(self:_speedText(), self.speed_button.width)
    end
    if self._mini_speed then
        self._mini_speed:setText(self:_speedText(), self._mini_speed.width)
    end
    UIManager:setDirty(self, function()
        if self._minimized then
            return "ui", self.dimen
        end
        if self.speed_button and self.speed_button.dimen then
            return "ui", self.speed_button.dimen
        end
        return "ui"
    end)
end

function AudiobookPlayer:_volumeText()
    return string.format("♪ %d%%", self.volume_pct or 100)
end

--- Nudge the volume by delta percent.  The on-screen value updates instantly;
--- non-Android backends debounce the apply (pipeline restart).  Android uses
--- MediaPlayer.setVolume live, so apply immediately for responsive ♪ buttons.
function AudiobookPlayer:_applyVolume(delta)
    local pct = (self.volume_pct or 100) + delta
    if pct < 0 then pct = 0 end
    if pct > 100 then pct = 100 end
    if pct == self.volume_pct then return end
    self.volume_pct = pct

    if self.volume_widget then
        self.volume_widget:setText(self:_volumeText())
    end
    -- When minimized, flash the level in the mini time slot (the volume row
    -- itself is off-screen).  While expanded the volume widget shows it.
    if self._minimized and self._mini_time then
        self:_fitMiniTime(string.format("vol %d%%", pct))
    end
    UIManager:setDirty(self, function()
        if self._minimized then return "ui", self.dimen end
        return "ui", self.volume_widget and self.volume_widget.dimen or nil
    end)

    local Device = require("device")
    local live = Device.isAndroid and Device:isAndroid()
    if live then
        if self._vol_apply_timer then
            UIManager:unschedule(self._vol_apply_timer)
            self._vol_apply_timer = nil
        end
        if self.on_volume then self.on_volume(self.volume_pct) end
        return
    end

    if self._vol_apply_timer then
        UIManager:unschedule(self._vol_apply_timer)
    end
    self._vol_apply_timer = UIManager:scheduleIn(0.6, function()
        self._vol_apply_timer = nil
        if self.on_volume then self.on_volume(self.volume_pct) end
    end)
end

--- External sync of the displayed volume (e.g. when restored from settings).
function AudiobookPlayer:updateVolume(pct)
    pct = tonumber(pct)
    if not pct then return end
    self.volume_pct = pct
    if self.volume_widget then
        self.volume_widget:setText(self:_volumeText())
        UIManager:setDirty(self, function()
            return "ui", self.volume_widget.dimen
        end)
    end
end

function AudiobookPlayer:_speedText()
    local s = self.playback_speed or 1.0
    if s == 1.0 then return "1×" end
    if s == math.floor(s) then return string.format("%d×", s) end
    return string.format("%.2f×", s):gsub("0×", "×"):gsub("%.(%d)0×", ".%1×")
end

function AudiobookPlayer:_formatTime(seconds)
    seconds = math.floor(seconds or 0)
    local mins = math.floor(seconds / 60)
    local secs = seconds % 60
    if mins >= 60 then
        local hours = math.floor(mins / 60)
        mins = mins % 60
        return string.format("%d:%02d:%02d", hours, mins, secs)
    end
    return string.format("%d:%02d", mins, secs)
end

-- Return the reader's configured background color so the overlay matches the
-- user's theme (white, sepia, dark, etc.) instead of forcing pure white.
-- KOReader widgets must manually invert for night mode; the framebuffer does
-- not do it automatically.
function AudiobookPlayer:_getThemeBackground()
    local bg_color

    -- Try ReaderUI's current page background first
    if self.plugin and self.plugin.ui and self.plugin.ui.view then
        local view = self.plugin.ui.view
        if view.page_bgcolor then
            bg_color = view.page_bgcolor
        end
    end

    if not bg_color then
        local ok, defaults = pcall(require, "defaults")
        if ok and defaults and defaults.readSetting then
            local bg_val = defaults:readSetting("DBACKGROUND_COLOR")
            if bg_val then
                bg_color = Blitbuffer.gray(bg_val * (1 / 15))
            end
        end
    end

    if not bg_color then
        bg_color = Blitbuffer.COLOR_WHITE
    end

    -- Night mode: invert the grayscale value so white becomes black.
    -- KOReader uses 8-bit e-ink colors where 0x00 = white and 0xFF = black.
    if Screen.night_mode then
        local gray_val = (type(bg_color) == "number") and bg_color or (bg_color.a or 0)
        bg_color = Blitbuffer.gray(0xFF - gray_val)
    end

    return bg_color
end

function AudiobookPlayer:_xToPercentage(x)
    if not self.progress_bar or not self.progress_bar.dimen then return nil end
    local bar_left = self.progress_bar.dimen.x
    local bar_width = self.progress_bar.dimen.w
    if not bar_left or not bar_width or bar_width <= 0 then return nil end
    local pct = (x - bar_left) / bar_width
    return math.max(0, math.min(1, pct))
end

function AudiobookPlayer:_updateScrubberPreview(x)
    local pct = self:_xToPercentage(x)
    if not pct then return end
    self._scrubber_drag_pct = pct
    self.progress_bar:setPercentage(pct)
    -- Use "fast" mode for drag updates: it refreshes the entire widget
    -- region more thoroughly than "ui", which reduces ghosting on e-ink
    -- screens during rapid scrubber movements.
    UIManager:setDirty(self, "fast")
end

function AudiobookPlayer:_updateMiniWidgets()
    -- Read-aloud: show the live SMIL chapter title. Fall back to output_name
    -- (track/book) when no chapter is known yet.
    -- When browsing away from the audio page, the title becomes a clear
    -- "Return to read-aloud" cue (tapping the bar centers on the sentence).
    local track = self:_miniTitleText()
    -- Large bar: its title is sized (one or two lines) when built, so new
    -- text means building it again. Chapter changes are rare; the clock
    -- does not come through here.
    if self.large_mini_bar and not self.tts_mode and self._mini_title
            and self._mini_title_built_text ~= track and not self._rebuilding_mini then
        self._rebuilding_mini = true
        local ok, err = pcall(self._buildLargeMiniBar, self)
        self._rebuilding_mini = nil
        if not ok then logger.warn("AudiobookPlayer: bar rebuild failed:", err) end
        if self._minimized then
            UIManager:setDirty(self, function() return "ui", self.dimen end)
        end
    end
    -- TTS owns its center line through the context cycler (see
    -- _scheduleTtsInfo); do not clobber it with the chapter/track name.
    if self._mini_title and not self.tts_mode and self._mini_title_built_text ~= track then
        self:_fitMiniTitle(track)
    end
    if self._mini_time then
        self:_fitMiniTime(self.current_time_str or "")
    end
    if self._mini_play_pause then
        local txt = self.is_playing and "⏸" or "▶"
        self._mini_play_pause:setText(txt, self._mini_play_pause.width)
    end
    if self._mini_speed then
        self._mini_speed:setText(self:_speedText(), self._mini_speed.width)
    end
    if self._mini_refocus then
        -- Make the existing ○ control more obvious while the hint is active.
        local label = self._return_hint_active and "◎" or "○"
        self._mini_refocus:setText(label, self._mini_refocus.width)
    end
end

--- TTS context lines for the mini bar center, shown one at a time.
-- Read-along has no clock and no meaningful track title, so the center line
-- carries what is actually in effect: engine, voice, speed, volume.
function AudiobookPlayer:_ttsInfoLines()
    local p = self.plugin
    if not p or not p.getSetting then return {} end
    local lines = {}
    local engine = p.tts_engine
    local backend = engine and engine.backend or nil
    local engine_names = {
        espeak = "espeak-ng",
        piper = "Piper",
        sanotts = "sanoTTS",
        ["sanotts-jp"] = "sanoTTS-jp",
        pico = "Pico TTS",
        flite = "Flite",
        festival = "Festival",
        android = _("System TTS"),
        ["platform-native"] = _("Native voice"),
    }
    if backend then
        lines[#lines + 1] = engine_names[backend] or backend
    end

    local voice
    if backend == "piper" then
        voice = p:getSetting("piper_model_label", "")
    elseif backend == "android" then
        voice = p:getSetting("android_tts_voice_label", "")
    elseif backend == "sanotts" then
        -- The sanoTTS voice is chosen by name; tts_voice_label belongs to the
        -- espeak backend and would name an unrelated language here.  Prefer
        -- the live engine state, then the persisted setting, and map the name
        -- to its display label.
        local name = (engine and engine.sanotts_voice_name)
            or p:getSetting("sanotts_voice", nil) or "amy"
        voice = name
        if engine and engine.listSanottsVoices then
            local ok, voices = pcall(function() return engine:listSanottsVoices() end)
            if ok and voices then
                for _, v in ipairs(voices) do
                    if v.name == name then
                        -- The full label carries a size and a comment
                        -- ("kristin (English light, less accurate)") that the
                        -- narrow bar would clip; the name alone identifies it.
                        voice = (v.label or name):match("^([^%(]+)") or name
                        voice = voice:gsub("%s+$", "")
                        break
                    end
                end
            end
        end
    elseif backend == "sanotts-jp" then
        -- Single bring-your-own-weights voice: there is no espeak label to
        -- show, and printing one would be wrong.
        voice = nil
    elseif backend == "espeak" and p:getSetting("tts_mbrola_voice", "") ~= "" then
        -- MBROLA rides on the espeak backend, but tts_voice_label names the
        -- last plain espeak voice (stale and unrelated here); the MBROLA
        -- picker stores its own label.
        voice = p:getSetting("tts_mbrola_voice_label", "")
    else
        voice = p:getSetting("tts_voice_label", "")
    end
    if voice and voice ~= "" then
        lines[#lines + 1] = voice
    end

    lines[#lines + 1] = string.format("%s %sx", _("Speed"),
        tostring(p:getSetting("speech_rate", 1.0)))
    lines[#lines + 1] = string.format("%s %d%%", _("Volume"),
        math.floor((p:getSetting("speech_volume", 1.0) or 1.0) * 100))
    return lines
end

--- Advance the TTS center line to the next context item, on a timer.
-- The bar is narrow, so the items cycle instead of being clipped.
function AudiobookPlayer:_scheduleTtsInfo()
    if not (self.tts_mode and self._tts_info_active and self.visible) then return end
    UIManager:scheduleIn(3.5, function()
        if not (self.tts_mode and self._tts_info_active and self.visible) then return end
        local lines = self:_ttsInfoLines()
        if #lines == 0 then
            self:_scheduleTtsInfo()
            return
        end
        self._tts_info_idx = ((self._tts_info_idx or 0) % #lines) + 1
        if self._mini_title then
            self:_fitMiniTitle(lines[self._tts_info_idx])
        end
        UIManager:setDirty(self, function()
            return "ui", self._minimized and self.dimen or nil
        end)
        self:_scheduleTtsInfo()
    end)
end

--- Toggle Readest-style "return to read-aloud" cue on the mini bar.
-- When active, tapping the mini bar (outside transport buttons) refocuses
-- instead of expanding the full player.
function AudiobookPlayer:setReturnHint(active)
    active = not not active
    if self._return_hint_active == active then return end
    self._return_hint_active = active
    if self._minimized then
        self:_updateMiniWidgets()
        UIManager:setDirty(self, function()
            return "ui", self.dimen
        end)
    end
end

-- Show / hide
function AudiobookPlayer:show()
    self.visible = true
    -- If setupUI already minimized us (read-along mode), keep it minimized
    -- and avoid a disruptive full-screen flash.
    UIManager:show(self, self._minimized and "ui" or "full")
    if self.tts_mode then
        self._tts_info_active = true
        self:_scheduleTtsInfo()
    end
end

function AudiobookPlayer:hide()
    self.visible = false
    self:_clearAlwaysActiveBelow()
    self._minimized = false
    self._hold_on_bar = nil
    -- Stop the TTS context cycler so it does not keep a timer alive (and
    -- touch a widget that is being torn down).
    self._tts_info_active = false
    self:_closeSyncOverlay()
    UIManager:close(self)
    UIManager:setDirty("all", "full")
end

function AudiobookPlayer:isVisible()
    return self.visible
end

-- Event handling
function AudiobookPlayer:handleEvent(event)
    -- Rotation support: KOReader dispatches SetRotationMode first, then
    -- SetDimensions.  On Kobo the framebuffer size never changes, so we
    -- track rotation mode and swap width/height ourselves.
    -- Rotation handling: UIManager:sendEvent only reaches the top widget.
    -- We must let ReaderUI handle rotation FIRST (it checks old Screen mode),
    -- then rotate Screen, then rebuild ourselves.  Order is critical:
    -- 1) ReaderUI sees old mode -> does full re-layout
    -- 2) Screen rotates atomically
    -- 3) Our widget rebuilds for the new orientation
    if event.handler == "onSetRotationMode" then
        local new_mode = event.args and event.args[1]
        logger.warn("ABP onSetRotationMode event, mode=", new_mode,
            "current=", self._rotation_mode)
        -- Hide our widget before the underlying UI rotates so the user never
        -- sees the old layout stretched into the new orientation.
        if self.visible then
            UIManager:close(self)
        end
        -- Let ReaderUI/FileManager do its rotation handling while Screen
        -- still reports the old mode (ReaderUI compares old vs new).
        if self.ui_widget then
            self.ui_widget:handleEvent(event)
        end
        -- Rotate the display atomically
        Screen:setRotationMode(new_mode)
        UIManager:onRotation()
        -- Rebuild and show for the new orientation now that Screen is updated.
        if self.visible then
            self:onSetDimensions(nil, new_mode)
        end
        return false
    end
    if event.handler == "onSetDimensions" then
        local size = event.args and event.args[1]
        return self:onSetDimensions(size)
    end

    -- Suppressed (TTS paused_only mode while playing): the bar renders
    -- nothing, so it must never dispatch taps to invisible buttons.  Mirror
    -- PlaybackBar's suppressed behavior: any tap is a tap-to-pause, every
    -- other gesture goes to the underlying UI.
    if self.suppressed then
        local arg1 = event.args and event.args[1]
        local ges = type(arg1) == "table" and arg1 or nil
        if ges and ges.ges == "tap" then
            self:onPlayPause()
            return true
        end
        if self._minimized and ges then
            return self:_dispatchGestureBelow(event)
        end
        return false
    end

    -- When minimized, handle taps on the mini bar; forward ALL other gestures
    -- to the underlying UI widget (ReaderUI/FileManager) so the user can
    -- interact with menus, swipe pages, pull down the top bar, etc.
    if self._minimized then
        local arg1 = event.args and event.args[1]
        local is_gesture = event.handler == "onGesture" or (type(arg1) == "table" and arg1.ges)
        if is_gesture then
            local ges = type(arg1) == "table" and arg1 or nil
            if ges and self.plugin and self.plugin.session_recorder then
                self.plugin.session_recorder:recordGesture(ges, "audiobookplayer")
            end
            -- A hold that started on the bar is ours up to the lift, even if
            -- the finger drifts off it: passed below, the hold selected the
            -- nearest word and the lift opened a dictionary lookup.
            if ges and self._hold_on_bar
                    and (ges.ges == "hold_pan" or ges.ges == "hold_release") then
                if ges.ges == "hold_release" then self._hold_on_bar = nil end
                return true
            end
            if ges and ges.pos then
                local mini_y = self:_miniBarY()
                local on_bar = ges.pos.y >= mini_y
                    and ges.pos.y < mini_y + self._mini_height
                if ges.ges == "hold" then
                    self._hold_on_bar = on_bar or nil
                end
                -- With double tap enabled in the reader, two quick taps arrive
                -- as one double_tap; count it as two presses of a sync
                -- button and as one press of anything else, never as a
                -- gesture for the book underneath.
                local is_double = ges.ges == "double_tap"
                if on_bar and is_double then
                    local dbl_btns = {
                        self._mini_sync_minus, self._mini_sync_plus,
                        self._mini_skip_back, self._mini_skip_forward,
                    }
                    for i = 1, 4 do
                        local b = dbl_btns[i]
                        if b and self:_isTapOnMiniButton(ges.pos, b) then
                            b.callback()
                            b.callback()
                            return true
                        end
                    end
                end
                if on_bar and (ges.ges == "tap" or is_double) then
                    -- Tap on play/pause button?
                    if self:_isTapOnMiniButton(ges.pos, self._mini_play_pause) then
                        self:onPlayPause()
                        return true
                    end
                    -- Tap on rewind / forward buttons?
                    if self._mini_skip_back
                        and self:_isTapOnMiniButton(ges.pos, self._mini_skip_back) then
                        self:onSkipBack()
                        return true
                    end
                    if self._mini_skip_forward
                        and self:_isTapOnMiniButton(ges.pos, self._mini_skip_forward) then
                        self:onSkipForward()
                        return true
                    end
                    -- Tap on chapter list (mini ☰)?
                    if self._mini_chapters
                        and self:_isTapOnMiniButton(ges.pos, self._mini_chapters) then
                        if self._mini_chapters.callback then
                            self._mini_chapters.callback()
                        end
                        return true
                    end
                    -- Tap on close button?
                    if self:_isTapOnMiniButton(ges.pos, self._mini_close) then
                        self:onClose()
                        return true
                    end
                    -- Tap on the read-along sync-nudge buttons?  These only
                    -- exist on the mini bar (read-along is always minimized),
                    -- so without handling them here the tap would fall through
                    -- to _restore() and the buttons would appear dead.  Invoke
                    -- the same callback the Button carries.
                    if self._mini_sync_minus
                        and self:_isTapOnMiniButton(ges.pos, self._mini_sync_minus) then
                        if self._mini_sync_minus.callback then
                            self._mini_sync_minus.callback()
                        end
                        return true
                    end
                    if self._mini_sync_plus
                        and self:_isTapOnMiniButton(ges.pos, self._mini_sync_plus) then
                        if self._mini_sync_plus.callback then
                            self._mini_sync_plus.callback()
                        end
                        return true
                    end
                    -- Volume buttons (audiobook / music mini bar).
                    if self._mini_vol_minus
                        and self:_isTapOnMiniButton(ges.pos, self._mini_vol_minus) then
                        if self._mini_vol_minus.callback then
                            self._mini_vol_minus.callback()
                        end
                        return true
                    end
                    if self._mini_vol_plus
                        and self:_isTapOnMiniButton(ges.pos, self._mini_vol_plus) then
                        if self._mini_vol_plus.callback then
                            self._mini_vol_plus.callback()
                        end
                        return true
                    end
                    -- TTS mini bar: speed and settings occupy the sync-nudge
                    -- slot (TTS has no sync offset).
                    if self._mini_speed
                        and self:_isTapOnMiniButton(ges.pos, self._mini_speed) then
                        self:onSpeed()
                        return true
                    end
                    if self._mini_settings
                        and self:_isTapOnMiniButton(ges.pos, self._mini_settings) then
                        self:onTtsSettings()
                        return true
                    end
                    -- Tap on the refocus button?
                    if self._mini_refocus
                        and self:_isTapOnMiniButton(ges.pos, self._mini_refocus) then
                        logger.warn("ABP: refocus button tapped")
                        if self._mini_refocus.callback then
                            logger.warn("ABP: invoking refocus callback")
                            self._mini_refocus.callback()
                        else
                            logger.warn("ABP: refocus button has no callback")
                        end
                        return true
                    end
                    -- While browsing away from the narration page, a tap on
                    -- the unused mini-bar area means "return to read-aloud"
                    -- (same as ○), not "expand full player".
                    if self._return_hint_active and self.on_refocus then
                        logger.warn("ABP: return-hint bar tap -> refocus")
                        self:onRefocus()
                        return true
                    end
                    -- TTS has no full-screen player: a tap on empty bar space
                    -- does nothing.  Audiobook / music expand to the player.
                    if not self.tts_mode then
                        self:_restore()
                    end
                    return true
                end
                -- Any other hold on the bar stops here: below the bar it
                -- would select a word of the book.
                if on_bar and ges.ges == "hold" then return true end
                -- Gesture outside mini bar (or non-tap on bar) -> deliver
                -- below the bar, interleaved widgets first (see helper).
                return self:_dispatchGestureBelow(event)
            end
        end
        -- Non-gesture events pass through
        return false
    end

    local arg1 = event.args and event.args[1]
    if event.handler == "onGesture" or (type(arg1) == "table" and arg1.ges) then
        local ges = type(arg1) == "table" and arg1 or nil
        if ges and self.plugin and self.plugin.session_recorder then
            self.plugin.session_recorder:recordGesture(ges, "audiobookplayer")
        end
        if not ges then return false end

        -- DEBUG: log every gesture we receive
        logger.warn("ABP gesture:", ges.ges,
            "pos=", ges.pos and (tostring(ges.pos.x) .. "," .. tostring(ges.pos.y)) or "nil",
            "minimized=", self._minimized,
            "dragging=", self._scrubber_dragging)

        -- Let hold pass through unconditionally.
        -- Swipe is treated as a release when we're in the middle of a drag.
        if ges.ges == "hold" then
            return false
        end
        if ges.ges == "swipe" and self._scrubber_dragging then
            -- Gesture detector sometimes emits swipe instead of pan_release.
            -- Treat it as a release and perform the seek.
            logger.warn("ABP swipe while dragging -> seek")
            self._scrubber_dragging = false
            if self._scrubber_drag_pct and self.on_seek then
                self:onSeek(self._scrubber_drag_pct)
                self._scrubber_drag_pct = nil
            end
            return true
        end

        -- Pan / hold_pan on progress bar: visual drag preview
        -- NOTE: hold_pan is what KOReader emits for press-and-drag on e-ink.
        -- pan is what KOReader emits for quick drags (move > PAN_THRESHOLD while down).
        if (ges.ges == "pan" or ges.ges == "hold_pan") and ges.pos then
            if self.progress_bar and self.progress_bar.dimen then
                local bar_y = self.progress_bar.dimen.y
                local bar_h = self.progress_bar.dimen.h
                local in_zone = ges.pos.y >= bar_y - self._scrubber_touch_height / 2
                    and ges.pos.y <= bar_y + bar_h + self._scrubber_touch_height / 2
                logger.warn("ABP pan/hold_pan bar_y=", bar_y, "bar_h=", bar_h,
                    "touch_h=", self._scrubber_touch_height,
                    "in_zone=", in_zone, "dragging=", self._scrubber_dragging)
                if in_zone then
                    self:_updateScrubberPreview(ges.pos.x)
                    self._scrubber_dragging = true
                    return true
                end
            else
                logger.warn("ABP pan/hold_pan NO progress_bar.dimen")
            end
        end

        -- Pan release / hold release on progress bar: perform seek
        if (ges.ges == "pan_release" or ges.ges == "hold_release")
            and self._scrubber_dragging then
            self._scrubber_dragging = false
            if self._scrubber_drag_pct and self.on_seek then
                self:onSeek(self._scrubber_drag_pct)
                self._scrubber_drag_pct = nil
            end
            return true
        end

        -- Tap handling
        -- Two quick presses of a sync button arrive as one double_tap.
        if ges.ges == "double_tap" and ges.pos then
            for _i, b in ipairs{ self.sync_minus_button, self.sync_plus_button } do
                if self:_isTapOnWidget(ges.pos, b) then
                    b.callback()
                    b.callback()
                    return true
                end
            end
        end

        if ges.ges == "tap" and ges.pos then
            -- If we were dragging and got a tap instead of pan_release, complete the seek
            -- only if the tap is on or near the progress bar.  Otherwise cancel the drag.
            if self._scrubber_dragging then
                local on_bar = false
                if self.progress_bar and self.progress_bar.dimen then
                    local bar_y = self.progress_bar.dimen.y
                    local bar_h = self.progress_bar.dimen.h
                    on_bar = ges.pos.y >= bar_y - self._scrubber_touch_height
                        and ges.pos.y <= bar_y + bar_h + self._scrubber_touch_height
                end
                if on_bar then
                    self._scrubber_dragging = false
                    local pct = self:_xToPercentage(ges.pos.x)
                    if pct and self.on_seek then
                        self:onSeek(pct)
                        self._scrubber_drag_pct = nil
                    end
                    return true
                else
                    -- Cancel the stale drag
                    self._scrubber_dragging = false
                    self._scrubber_drag_pct = nil
                end
            end

            -- Check if tap is inside any button
            local buttons = {
                self.play_pause_button, self.skip_back_button, self.skip_forward_button,
                self.prev_chapter_button, self.next_chapter_button,
                self.speed_button, self.close_button, self.minimize_button,
                self.chapter_list_button, self.sleep_timer_button,
                self.vol_minus_button, self.vol_plus_button,
                self.settings_button,
            }
            if self.sync_minus_button then
                table.insert(buttons, self.sync_minus_button)
                table.insert(buttons, self.sync_plus_button)
            end
            if self.show_shuffle and self.shuffle_button then
                table.insert(buttons, self.shuffle_button)
            end
            if self.show_loop and self.loop_button then
                table.insert(buttons, self.loop_button)
            end
            for _, btn in ipairs(buttons) do
                if self:_isTapOnWidget(ges.pos, btn) then
                    return InputContainer.handleEvent(self, event)
                end
            end

            -- Check time widget tap (toggle book/chapter time display)
            if self.time_widget and self.time_widget.dimen then
                if self:_isTapOnWidget(ges.pos, self.time_widget) then
                    self._time_display_mode = (self._time_display_mode == "book")
                        and "chapter" or "book"
                    -- Force a time refresh on next poller tick by clearing cached string
                    self.current_time_str = nil
                    return true
                end
            end

            -- Check progress bar area (tap to seek)
            if self.progress_bar and self.progress_bar.dimen then
                local bar_y = self.progress_bar.dimen.y
                local bar_h = self.progress_bar.dimen.h
                if ges.pos.y >= bar_y - self._scrubber_touch_height / 2
                    and ges.pos.y <= bar_y + bar_h + self._scrubber_touch_height / 2 then
                    local pct = self:_xToPercentage(ges.pos.x)
                    if pct then
                        self:onSeek(pct)
                        return true
                    end
                end
            end

            -- Tap outside any control: do nothing (only X closes)
            return true
        end
    end

    return InputContainer.handleEvent(self, event)
end

-- Deliver a gesture the bar did not consume: first to any widgets stacked
-- between this bar and the reader (a ButtonDialog shown at read-aloud
-- start, say), then to the reader.  KOReader's own dispatcher only hands
-- unconsumed gestures to *active* sub-widgets of lower widgets, so without
-- this pass a plain dialog between us and ReaderUI would never see a tap.
function AudiobookPlayer:_dispatchGestureBelow(event)
    local UIManager = require("ui/uimanager")
    local stack = UIManager._window_stack
    local below = {}
    local seen_self = false
    for j = #stack, 1, -1 do
        local w = stack[j].widget
        if seen_self then
            if w == self.ui_widget then break end
            below[#below + 1] = w
        elseif w == self then
            seen_self = true
        end
    end
    for _, w in ipairs(below) do
        if w.handleEvent and w:handleEvent(event) then
            return true
        end
    end
    if self.ui_widget then
        return self.ui_widget:handleEvent(event)
    end
    return false
end

function AudiobookPlayer:_isTapOnWidget(pos, widget)
    if not widget or not widget.dimen then return false end
    local d = widget.dimen
    return pos.x >= d.x and pos.x <= d.x + d.w
        and pos.y >= d.y and pos.y <= d.y + d.h
end

function AudiobookPlayer:_doRebuild(new_w, new_h)
    -- Preserve state across the rebuild
    local was_minimized = self._minimized
    local was_playing = self.is_playing
    local title = self.title
    local chapter = self.chapter_title
    local output = self.output_name
    local progress = self.progress
    local time_str = self.current_time_str
    local speed = self.playback_speed
    local cover_path = self.cover_image_path
    -- Re-derive dimensions from the (potentially rotated) screen
    self.width = new_w
    self.height = new_h
    self._rotation_mode = Screen:getRotationMode()
    -- Its rectangle belongs to the old geometry; reopen on the next nudge.
    self:_closeSyncOverlay()
    -- Rebuild the UI tree with new dimensions
    self:setupUI()
    -- Restore state into the fresh widgets
    self.is_playing = was_playing
    self.title = title
    self.chapter_title = chapter
    self.output_name = output
    self.progress = progress
    self.current_time_str = time_str
    self.playback_speed = speed
    self.cover_image_path = cover_path
    self.play_pause_button:setText(was_playing and "⏸" or "▶", self.play_pause_button.width)
    if chapter and chapter ~= "" then self.chapter_widget:setText(chapter) end
    if output and output ~= "" then self.output_widget = self:_buildOutputWidget(output) end
    self.time_widget:setText(time_str or "0:00 / 0:00")
    self.progress_bar:setPercentage((progress or 0) / 100)
    self.speed_button:setText(self:_speedText(), self.speed_button.width)
    if self.sleep_timer_button then
        self.sleep_timer_button:setText(
            self:_formatSleepTimerText(self._sleep_timer_remaining, self._sleep_timer_active),
            self.sleep_timer_button.width)
    end
    self:_updateMiniWidgets()
    -- Position at the correct coordinates for the new dimensions
    self.visible = true
    if was_minimized then
        self:_applyMinimizedGeometry()
    else
        self._minimized = false
        self.covers_fullscreen = true
        self.covers_footer = true
        self.dimen.h = self.height
        self.dimen.y = 0
    end
end

-- Handle rotation mode change.  On Kobo the framebuffer size is fixed
-- (1264x1680) and the hardware rotates the display; we must rebuild
-- with the SAME dimensions so the framebuffer content is rotated
-- Handle screen dimension changes (e.g. after device rotation).
-- We close and re-show the widget so UIManager registers the new
-- x, y coordinates, matching how PlaybackBar handles rotation.
function AudiobookPlayer:onSetDimensions(size, rotation_mode)
    if not self.visible then return end
    -- Kobo framebuffer is fixed at 1264x1680.  Standalone widgets never see
    -- updated Screen dimensions after rotation, so we derive logical size
    -- from the rotation mode passed in (or from the event that triggered us).
    local rot = rotation_mode or Screen:getRotationMode()
    local new_w, new_h
    if size and size.w and size.h then
        new_w = size.w
        new_h = size.h
    elseif rot == 1 or rot == 3 then
        new_w = 1680
        new_h = 1264
    else
        new_w = 1264
        new_h = 1680
    end
    logger.warn("AudiobookPlayer: onSetDimensions, size=",
        size and (size.w .. "x" .. size.h) or "nil",
        "rot=", rot, "using=", new_w, "x", new_h,
        "screen=", Screen:getWidth(), "x", Screen:getHeight())
    -- Remove from UIManager so old coordinates are discarded
    UIManager:close(self)
    self:_doRebuild(new_w, new_h)
    -- Re-show at the correct position — this registers the new x,y with
    -- UIManager so paintTo receives the right coordinates.
    UIManager:show(self, "ui")
    UIManager:setDirty(self, "ui")
    return true
end

function AudiobookPlayer:onCloseWidget()
    -- Never leave the reader flagged always-active after the bar is gone.
    self:_clearAlwaysActiveBelow()
    -- Dismiss the speed picker if the player is closed while it is open.
    if self._speed_dialog then
        UIManager:close(self._speed_dialog)
        self._speed_dialog = nil
    end
    self:_closeSyncOverlay()
end

--- Read-along sync nudges: show the new offset in a box just above the mini
--- bar for a couple of seconds.  The time line under the title only held it
--- until the next clock tick, too brief to read on e-ink.  The box is a toast,
--- so taps (including further nudges) pass straight through it.
local SYNC_OVERLAY_SECONDS = 2.5

function AudiobookPlayer:_showSyncOverlay(offset_ms)
    local text = string.format("Sync %+.1f s", offset_ms / 1000)
    if self._sync_overlay then
        self._sync_overlay_text:setText(text)
        UIManager:setDirty(self._sync_overlay, function()
            return "fast", self._sync_overlay_rect
        end)
    else
        local face = Font:getFace("cfont", 22)
        self._sync_overlay_text = TextWidget:new{ text = text, face = face }
        -- Fixed width from a label wide enough for offsets past 100 s, so
        -- updates repaint in place without spilling out of the box.
        local w = TextWidget:new{ text = "Sync +000.0 s", face = face }:getSize().w
        local frame = FrameContainer:new{
            toast = true,
            _plugin_chrome = true,
            background = Blitbuffer.COLOR_WHITE,
            bordersize = Size.border.thick,
            radius = Screen:scaleBySize(10),
            padding = Size.padding.large,
            padding_left = Size.padding.large * 2,
            padding_right = Size.padding.large * 2,
            CenterContainer:new{
                dimen = Geom:new{ w = w, h = self._sync_overlay_text:getSize().h },
                self._sync_overlay_text,
            },
        }
        local size = frame:getSize()
        local x = math.floor((self.width - size.w) / 2)
        local y = math.max(0, self:_miniBarY() - size.h - Screen:scaleBySize(12))
        self._sync_overlay = frame
        self._sync_overlay_rect = Geom:new{ x = x, y = y, w = size.w, h = size.h }
        UIManager:show(frame, "fast", self._sync_overlay_rect, x, y)
    end
    if self._sync_overlay_timer then
        UIManager:unschedule(self._sync_overlay_timer)
    end
    self._sync_overlay_timer = function() self:_closeSyncOverlay() end
    UIManager:scheduleIn(SYNC_OVERLAY_SECONDS, self._sync_overlay_timer)
end

function AudiobookPlayer:_closeSyncOverlay()
    if self._sync_overlay_timer then
        UIManager:unschedule(self._sync_overlay_timer)
        self._sync_overlay_timer = nil
    end
    if self._sync_overlay then
        UIManager:close(self._sync_overlay, "ui", self._sync_overlay_rect)
        self._sync_overlay = nil
        self._sync_overlay_text = nil
    end
end

-- Compatibility with SyncController's PlaybackBar API.
function AudiobookPlayer:updatePlayState(is_playing)
    self:setPlaying(is_playing)
end

function AudiobookPlayer:updateCurrentWord(word)
    -- TTS shows a cycling context line (engine, voice, speed, volume) in the
    -- mini bar rather than the word being spoken: the highlight already shows
    -- the word on the page, and overwriting the bar with each word was noise.
    if self.tts_mode then return end
    if word and word ~= "" then
        self:updateChapterTitle(word)
    end
end

function AudiobookPlayer:setSuppressed(suppressed)
    suppressed = suppressed and true or false
    if self.suppressed == suppressed then return end
    self.suppressed = suppressed
    UIManager:setDirty("all", "ui")
end

function AudiobookPlayer:isSuppressed()
    return self.suppressed and true or false
end

--- Extra window-stack widgets (menus/dialogs) besides this chrome.
function AudiobookPlayer:_isOverlayActive()
    local stack = UIManager._window_stack
    if not stack then return false end
    local non_toast = 0
    for i = 1, #stack do
        local w = stack[i].widget
        if w ~= self and not w.toast and not w._plugin_chrome then
            non_toast = non_toast + 1
            if non_toast > 1 then
                return true
            end
        end
    end
    return false
end

function AudiobookPlayer:paintTo(bb, x, y)
    if not self.visible or self.suppressed then return end
    if self._minimized then
        -- Draw only the mini player bar at bottom (optionally above status bar).
        -- UIManager's window.y for this widget is always 0 (set when first shown),
        -- so we must add the bottom offset ourselves.
        if self._mini_bar and self._mini_bar.paintTo then
            self._mini_bar:paintTo(bb, x or 0, (y or 0) + self:_miniBarY())
        end
        return
    end
    if self[1] and self[1].paintTo then
        self[1]:paintTo(bb, x or 0, y or 0)
    end
end

return AudiobookPlayer
