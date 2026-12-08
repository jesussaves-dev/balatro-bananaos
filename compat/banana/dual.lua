-- Native BananaOS Dual-Screen & Touchscreen Integration for Balatro (Phase 2)
--
-- Target surface: BananaOS zero-copy GBM stacked dual-panel (1024 x 1536):
--   Top screen    (0, 0,   1024, 768) -> Tile Y [0.0,  16.5] : Inventory & Scoring
--     - G.HUD + G.HUD_blind (Left sidebar: Blind req, Round Score, Chips x Mult,
--       Hands, Discards, Money $, Ante, Round, Run Info, Options)
--     - G.jokers & G.consumeables (Top-right row, selectable & reorderable)
--     - G.play (Center-right scoring playfield, right below Jokers & beside Chips x Mult)
--     - Contextual card descriptions & effects (open top-screen zone, never clipped by hinge)
--     - G.HUD_tags (Bottom-right of top screen)
--     - Main Menu logo & floating Ace (G.SPLASH_LOGO, G.title_top)
--
--   Bottom screen (0, 768, 1024, 768) -> Tile Y [16.5, 33.0] : Touch Gameplay
--     - Contextual Top-Card Control Strip (top edge of bottom touchscreen):
--         Direct touch pills for Jokers & Consumables on the top screen, plus
--         [USE], [SELL $X], [<-], [->], [X] and quick [RUN INFO] / [OPTIONS].
--         Enables full touch selection, reordering, selling, and consumable targeting
--         without a top-panel touchscreen.
--     - Enlarged G.hand (1.24x scale across 16.2 tiles of bottom width) + G.deck
--     - G.buttons (Play Hand, Sort Rank/Suit, Discard)
--     - G.shop, G.blind_select, G.round_eval, G.booster_pack (with fanned hand above)
--     - G.MAIN_MENU_UI, G.PROFILE_BUTTON, and all G.OVERLAY_MENU modals
--
-- Single-screen fallback: when display.get_layout().mode ~= "dual", this module is a no-op.

local display = require("banana.display")

local M = {}

local cfg = {
    enabled = false,
    half_res_bg = true,      -- Render swirling background shader at 512x768 (4x fewer frag invocations)
    bypass_crt_when_off = true, -- Skip redundant 1024x1536 CRT shader pass when CRT == 0 & bloom <= 1
    hand_card_scale = 1.24,  -- Enlarged playing hand card scale (default Balatro is 0.95 -> +30.5% linear)
    default_card_scale = 0.95,
}

-- Unified tile geometry (computed on resize; defaults for 1024x1536 at 46.545 px/tile)
local geom = {
    total_w_px = 1024,
    total_h_px = 1536,
    panel_h_px = 768,
    top_h_tiles = 16.5,
    bot_y_tiles = 16.5,
    bot_h_tiles = 16.5,
    total_h_tiles = 33.0,
    px_per_tile = 46.54545,
}

-- Reusable scratch state (zero per-frame allocations)
local bar_buttons = {}
local bar_button_count = 0
local bar_rect = { x = 0, y = 772, w = 1024, h = 68 }
local bg_canvas = nil
local bg_canvas_w = 0
local bg_canvas_h = 0
local card_action_arg = { config = { ref_table = nil } }

-- Touch bridge state (handles both SDL mouse-synthesized touch and raw love.touch)
local touch_state = {
    active_id = nil,
    x = 0,
    y = 0,
    mouse_touch_seen = false,
    bar_captured = false,
    total_presses = 0,
    total_bar_taps = 0,
}

-- Cached state for hooks
local hooks_installed = false
local crt_bypass_active = false
local orig_set_shader_fn = nil

function M.configure(opts)
    opts = opts or {}
    local l = display.get_layout()
    cfg.enabled = (l.mode == "dual")
    if opts.half_res_bg ~= nil then cfg.half_res_bg = not not opts.half_res_bg end
    if opts.bypass_crt_when_off ~= nil then cfg.bypass_crt_when_off = not not opts.bypass_crt_when_off end
    if opts.hand_card_scale then cfg.hand_card_scale = tonumber(opts.hand_card_scale) or 1.24 end
end

function M.is_enabled()
    return cfg.enabled
end

function M.get_geometry()
    return geom
end

function M.get_stats()
    return {
        enabled = cfg.enabled,
        half_res_bg = cfg.half_res_bg,
        bypass_crt_when_off = cfg.bypass_crt_when_off,
        touch_presses = touch_state.total_presses,
        bar_taps = touch_state.total_bar_taps,
    }
end

-- Update tile geometry from pixel dimensions (1024x1536)
local function update_geometry(w, h, px_per_tile)
    geom.total_w_px = w
    geom.total_h_px = h
    geom.panel_h_px = math.floor(h * 0.5)
    geom.px_per_tile = px_per_tile
    geom.top_h_tiles = geom.panel_h_px / px_per_tile
    geom.bot_y_tiles = geom.top_h_tiles
    geom.bot_h_tiles = (h - geom.panel_h_px) / px_per_tile
    geom.total_h_tiles = h / px_per_tile

    -- Contextual top-card bar sits at the very top of the bottom touchscreen
    bar_rect.x = 12
    bar_rect.y = geom.panel_h_px + 6
    bar_rect.w = w - 24
    bar_rect.h = 64
end

-- Create or update the virtual bottom-screen center anchor (G.BANANA_BOTTOM_ATTACH)
local function sync_bottom_attach(G)
    if not G or not G.ROOM or not _G.Moveable then return end
    local attach_y = geom.bot_y_tiles + (geom.bot_h_tiles - G.TILE_H) * 0.5
    if not G.BANANA_BOTTOM_ATTACH then
        G.BANANA_BOTTOM_ATTACH = _G.Moveable(0, attach_y, G.TILE_W, G.TILE_H)
        G.BANANA_BOTTOM_ATTACH.container = G.ROOM
    else
        G.BANANA_BOTTOM_ATTACH.T.x = 0
        G.BANANA_BOTTOM_ATTACH.T.y = attach_y
        G.BANANA_BOTTOM_ATTACH.T.w = G.TILE_W
        G.BANANA_BOTTOM_ATTACH.T.h = G.TILE_H
        G.BANANA_BOTTOM_ATTACH.container = G.ROOM
    end
    if G.BANANA_BOTTOM_ATTACH.hard_set_VT then
        G.BANANA_BOTTOM_ATTACH:hard_set_VT()
    end
end

-- Dual-screen replacement for love.resize(w, h)
function M.on_resize(w, h)
    local G = _G.G
    if not G or not G.window_prev then return end

    -- Do NOT clamp h = w/1 (main.lua:325) in stacked dual-screen mode!
    G.TILESCALE = G.window_prev.orig_scale * w / G.window_prev.w
    local px_per_tile = G.TILESIZE * G.TILESCALE
    update_geometry(w, h, px_per_tile)

    if G.ROOM then
        G.ROOM.T.w = G.TILE_W
        G.ROOM.T.h = G.TILE_H
        G.ROOM.T.x = G.ROOM_PADDING_W
        -- Anchor G.ROOM vertically at the top of the top panel so tile Y=0 is top of top panel
        -- and G.ROOM_ATTACH is centered vertically within the top 768px panel.
        G.ROOM.T.y = 0

        G.ROOM_ATTACH.T.x = 0
        G.ROOM_ATTACH.T.y = (geom.top_h_tiles - G.TILE_H) * 0.5
        G.ROOM_ATTACH.T.w = G.TILE_W
        G.ROOM_ATTACH.T.h = G.TILE_H
        if G.ROOM_ATTACH.hard_set_VT then G.ROOM_ATTACH:hard_set_VT() end

        G.ROOM_ORIG = {
            x = G.ROOM.T.x,
            y = G.ROOM.T.y,
            r = G.ROOM.T.r,
        }

        sync_bottom_attach(G)

        if G.buttons then G.buttons:recalculate() end
        if G.HUD then G.HUD:recalculate() end
    end

    G.WINDOWTRANS = {
        x = 0,
        y = 0,
        w = G.TILE_W + 2 * G.ROOM_PADDING_W,
        h = geom.total_h_tiles,
        real_window_w = w,
        real_window_h = h,
    }

    G.CANV_SCALE = 1
    if love and love.graphics and love.graphics.newCanvas then
        G.CANVAS = love.graphics.newCanvas(w, h, { type = "2d", readable = true })
        G.CANVAS:setFilter("linear", "linear")
    end
end

-- Check if current state is a booster pack that fans the playing hand
local function is_hand_pack_state(G)
    local st = G.STATE
    local S = G.STATES
    return st == S.TAROT_PACK or st == S.SPECTRAL_PACK or st == S.PLANET_PACK
end

local function is_any_pack_state(G)
    local st = G.STATE
    local S = G.STATES
    return st == S.TAROT_PACK or st == S.SPECTRAL_PACK or st == S.PLANET_PACK
        or st == S.STANDARD_PACK or st == S.BUFFOON_PACK or st == S.SMODS_BOOSTER_OPENED
end

-- Dual-screen positions for all CardAreas
local function apply_screen_positions(G)
    if not G then return end
    sync_bottom_attach(G)

    if G.STAGE == G.STAGES.RUN then
        -- TOP SCREEN: Jokers, Consumables, Scoring Playfield
        if G.jokers then
            G.jokers.T.x = 4.55
            G.jokers.T.y = 0.55
            G.jokers:hard_set_VT()
        end
        if G.consumeables and G.jokers then
            G.consumeables.T.x = G.jokers.T.x + G.jokers.T.w + 0.25
            G.consumeables.T.y = 0.55
            G.consumeables:hard_set_VT()
        end
        if G.play and G.jokers then
            local right_area_x = 4.55
            local right_area_w = G.TILE_W - right_area_x
            G.play.T.x = right_area_x + (right_area_w - G.play.T.w) * 0.5
            G.play.T.y = 6.2
            G.play:hard_set_VT()
        end
        if G.discard then
            G.discard.T.x = G.TILE_W + 6.0
            G.discard.T.y = 6.2
            G.discard:hard_set_VT()
        end

        -- BOTTOM SCREEN: Enlarged Playing Hand (full width) & Deck
        if G.hand then
            G.hand.T.w = 16.2
            G.hand.T.x = 0.35
            G.hand.T.y = geom.bot_y_tiles + 10.0
            G.hand:hard_set_VT()
        end
        if G.deck then
            G.deck.T.x = G.TILE_W - G.deck.T.w - 0.15
            G.deck.T.y = geom.bot_y_tiles + 7.2
            G.deck:hard_set_VT()
        end
    elseif G.STAGE == G.STAGES.MAIN_MENU then
        if G.title_top then
            G.title_top.T.x = G.TILE_W * 0.5 - G.title_top.T.w * 0.5
            G.title_top.T.y = geom.top_h_tiles * 0.5 - G.title_top.T.h * 0.5 - 0.8
            G.title_top:hard_set_VT()
        end
    end
end

-- Desired Y for G.hand on the bottom touchscreen per game state
local function desired_hand_y(G)
    local st = G.STATE
    local S = G.STATES
    if not G.deck_preview and (st == S.SELECTING_HAND or st == S.DRAW_TO_HAND or st == S.HAND_PLAYED or st == S.PLAY_TAROT) then
        -- Spacious center of bottom touchscreen: bar at 16.6..18.1, hand at 22.4..25.6, buttons at 27.6..31.8
        return geom.bot_y_tiles + 6.1
    elseif is_hand_pack_state(G) then
        -- cardarea.lua:444 fans hand cards to G.hand.T.y - 1.8*card.T.h (~4.95 tiles above G.hand.T.y)
        -- Setting hand.T.y = bot_y + 10.2 puts fanned cards at bot_y + 5.25 (cleanly below bar, above booster pack)
        return geom.bot_y_tiles + 10.2
    else
        -- Tucked near bottom during SHOP / BLIND_SELECT / ROUND_EVAL / deck_preview
        return geom.bot_y_tiles + 12.6
    end
end

-- Update enlarged hand card scales cleanly (zero allocations)
local function sync_hand_card_scales(G)
    if not G or not G.hand or not G.hand.cards then return end
    local enlarge = (not is_any_pack_state(G)) and (not G.deck_preview)
    local target_scale = enlarge and cfg.hand_card_scale or cfg.default_card_scale
    local cards = G.hand.cards
    for i = 1, #cards do
        local c = cards[i]
        if c and c.T and c.T.scale ~= target_scale then
            c.T.scale = target_scale
        end
    end
    -- Restore standard scale on cards that moved to G.play or G.discard
    if G.play and G.play.cards then
        local pcards = G.play.cards
        for i = 1, #pcards do
            local c = pcards[i]
            if c and c.T and c.T.scale ~= cfg.default_card_scale then
                c.T.scale = cfg.default_card_scale
            end
        end
    end
end

-- Keep all state UIBoxes, menus, overlays, and background cleanly positioned across the two panels
local function sync_state_uiboxes(G)
    if not G then return end
    sync_bottom_attach(G)

    -- Expand background shader sprite to cover both stacked panels (33 tiles tall)
    if G.SPLASH_BACK and G.SPLASH_BACK.T then
        if G.SPLASH_BACK.T.h < 50 then
            G.SPLASH_BACK.T.w = G.TILE_W + 60
            G.SPLASH_BACK.T.h = 58
            G.SPLASH_BACK:set_alignment({
                major = G.ROOM,
                type = "cm",
                bond = "Strong",
                offset = { x = 0, y = geom.top_h_tiles * 0.5 },
            })
        end
    end

    -- Main menu controls on bottom touchscreen; logo stays on top screen
    if G.MAIN_MENU_UI and G.BANANA_BOTTOM_ATTACH and G.MAIN_MENU_UI.alignment then
        if G.MAIN_MENU_UI.alignment.major ~= G.BANANA_BOTTOM_ATTACH then
            G.MAIN_MENU_UI.alignment.major = G.BANANA_BOTTOM_ATTACH
            G.MAIN_MENU_UI.alignment.type = "cm"
            G.MAIN_MENU_UI.alignment.offset.x = 0
            G.MAIN_MENU_UI.alignment.offset.y = 0
            G.MAIN_MENU_UI:recalculate()
        end
    end
    if G.PROFILE_BUTTON and G.BANANA_BOTTOM_ATTACH and G.PROFILE_BUTTON.alignment then
        if G.PROFILE_BUTTON.alignment.major ~= G.BANANA_BOTTOM_ATTACH then
            G.PROFILE_BUTTON.alignment.major = G.BANANA_BOTTOM_ATTACH
            G.PROFILE_BUTTON.alignment.type = "bli"
            G.PROFILE_BUTTON.alignment.offset.x = 0
            G.PROFILE_BUTTON.alignment.offset.y = 0.8
            G.PROFILE_BUTTON:recalculate()
        end
    end

    -- All overlays (Options, Run Info, Collection, Deck View, New Run, Game Over) on bottom touchscreen
    if G.OVERLAY_MENU and G.BANANA_BOTTOM_ATTACH and G.OVERLAY_MENU.alignment then
        if G.OVERLAY_MENU.alignment.major ~= G.BANANA_BOTTOM_ATTACH then
            G.OVERLAY_MENU.alignment.major = G.BANANA_BOTTOM_ATTACH
            G.OVERLAY_MENU.alignment.type = "cm"
            G.OVERLAY_MENU:recalculate()
        end
    end

    -- G.buttons (Play Hand / Sort / Discard) centered below enlarged hand on bottom touchscreen
    if G.buttons and G.buttons.alignment and G.hand then
        G.buttons.alignment.offset.x = (G.TILE_W * 0.5) - (G.hand.T.x + G.hand.T.w * 0.5)
        G.buttons.alignment.offset.y = 0.95
    end

    -- G.shop centered on bottom touchscreen (below contextual Joker/Consumable bar)
    if G.shop and G.shop.alignment and G.BANANA_BOTTOM_ATTACH then
        if G.shop.alignment.major ~= G.BANANA_BOTTOM_ATTACH then
            G.shop.alignment.major = G.BANANA_BOTTOM_ATTACH
            G.shop.alignment.type = "cm"
            G.shop.alignment.offset.x = 0
            G.shop.alignment.offset.y = 0.9
        elseif G.shop.alignment.offset.y < 0 then
            -- Override Balatro's -5.3 ease target (which assumed G.hand major)
            G.shop.alignment.offset.y = 0.9
            G.shop.alignment.offset.x = 0
        end
    end

    -- G.blind_select centered on bottom touchscreen
    if G.blind_select and G.blind_select.alignment and G.BANANA_BOTTOM_ATTACH then
        if G.blind_select.alignment.major ~= G.BANANA_BOTTOM_ATTACH then
            G.blind_select.alignment.major = G.BANANA_BOTTOM_ATTACH
            G.blind_select.alignment.type = "cm"
            G.blind_select.alignment.offset.x = 0
            G.blind_select.alignment.offset.y = 0.7
        elseif math.abs(G.blind_select.alignment.offset.y - 0.7) > 0.1 and G.blind_select.alignment.offset.y < 15 then
            G.blind_select.alignment.offset.y = 0.7
            G.blind_select.alignment.offset.x = 0
        end
    end

    -- G.round_eval (Cash Out) centered on bottom touchscreen
    if G.round_eval and G.round_eval.alignment and G.BANANA_BOTTOM_ATTACH then
        if G.round_eval.alignment.major ~= G.BANANA_BOTTOM_ATTACH then
            G.round_eval.alignment.major = G.BANANA_BOTTOM_ATTACH
            G.round_eval.alignment.type = "cm"
            G.round_eval.alignment.offset.x = 0
            G.round_eval.alignment.offset.y = 0.6
        elseif G.round_eval.alignment.offset.y < 0 then
            G.round_eval.alignment.offset.y = 0.6
            G.round_eval.alignment.offset.x = 0
        end
    end

    -- G.booster_pack on bottom touchscreen (lower half when hand is fanned above it)
    if G.booster_pack and G.booster_pack.alignment and G.BANANA_BOTTOM_ATTACH then
        local pack_y_off = is_hand_pack_state(G) and 2.5 or 0.7
        if G.booster_pack.alignment.major ~= G.BANANA_BOTTOM_ATTACH then
            G.booster_pack.alignment.major = G.BANANA_BOTTOM_ATTACH
            G.booster_pack.alignment.type = "cm"
            G.booster_pack.alignment.offset.x = 0
            G.booster_pack.alignment.offset.y = pack_y_off
        elseif G.booster_pack.alignment.offset.y < 0 then
            G.booster_pack.alignment.offset.y = pack_y_off
            G.booster_pack.alignment.offset.x = 0
        end
    end

    -- Deck preview above hand on bottom touchscreen (keep below contextual bar)
    if G.deck_preview and G.deck_preview.alignment and G.BANANA_BOTTOM_ATTACH then
        if G.deck_preview.alignment.major ~= G.BANANA_BOTTOM_ATTACH then
            G.deck_preview.alignment.major = G.BANANA_BOTTOM_ATTACH
            G.deck_preview.alignment.type = "cm"
            G.deck_preview.alignment.offset.x = 0
            G.deck_preview.alignment.offset.y = 0.5
        end
    end

    -- Keep G.HUD_tags cleanly on the bottom-right of the TOP screen
    if G.HUD_tags and G.HUD_tags[1] and G.HUD_tags[1].alignment then
        G.HUD_tags[1].alignment.major = G.ROOM_ATTACH
    end
end

-- Clamp any active popup (h_popup) so it never gets sliced across the physical hinge (y = 16.5)
local function clamp_popups_to_panel(G)
    if not G or not G.I or not G.I.POPUP then return end
    local hinge = geom.top_h_tiles
    local margin = 0.25
    for _, pop in pairs(G.I.POPUP) do
        if pop and pop.T and pop.VT then
            local cy = pop.T.y + pop.T.h * 0.5
            local top_y = pop.T.y
            local bot_y = pop.T.y + pop.T.h
            if cy < hinge then
                -- Belongs on TOP panel: keep inside [0.2, hinge - margin]
                if bot_y > hinge - margin then
                    pop.T.y = hinge - margin - pop.T.h
                    pop.VT.y = pop.T.y
                end
                if pop.T.y < margin then
                    pop.T.y = margin
                    pop.VT.y = pop.T.y
                end
            else
                -- Belongs on BOTTOM panel: keep inside [hinge + 1.5, total_h - margin]
                local min_bot = hinge + 1.55
                if top_y < min_bot then
                    pop.T.y = min_bot
                    pop.VT.y = pop.T.y
                end
                if pop.T.y + pop.T.h > geom.total_h_tiles - margin then
                    pop.T.y = geom.total_h_tiles - margin - pop.T.h
                    pop.VT.y = pop.T.y
                end
            end
        end
    end
end

-- Find the currently highlighted Joker or Consumable on the top screen
local function get_selected_top_card(G)
    if not G then return nil, nil, 0 end
    if G.jokers and G.jokers.highlighted and G.jokers.highlighted[1] then
        local card = G.jokers.highlighted[1]
        for i = 1, #G.jokers.cards do
            if G.jokers.cards[i] == card then return card, "joker", i end
        end
        return card, "joker", 0
    end
    if G.consumeables and G.consumeables.highlighted and G.consumeables.highlighted[1] then
        local card = G.consumeables.highlighted[1]
        for i = 1, #G.consumeables.cards do
            if G.consumeables.cards[i] == card then return card, "consumeable", i end
        end
        return card, "consumeable", 0
    end
    return nil, nil, 0
end

-- Helper: select/highlight a top-screen card from the bottom touchscreen bar
local function select_top_card(G, area, card)
    if not G or not area or not card then return end
    -- Unhighlight the other top area so only one top card is selected at a time
    if area == G.jokers and G.consumeables and G.consumeables.unhighlight_all then
        G.consumeables:unhighlight_all()
    elseif area == G.consumeables and G.jokers and G.jokers.unhighlight_all then
        G.jokers:unhighlight_all()
    end
    if card.highlighted then
        area:remove_from_highlighted(card)
        if card.stop_hover then card:stop_hover() end
    else
        area:unhighlight_all()
        area:add_to_highlighted(card)
        if card.hover then card:hover() end
    end
end

-- Reorder a card left (-1) or right (+1) inside G.jokers or G.consumeables
local function move_top_card(area, idx, dir)
    if not area or not area.cards then return end
    local n = #area.cards
    local target = idx + dir
    if idx < 1 or idx > n or target < 1 or target > n then return end
    local card = area.cards[idx]
    local other = area.cards[target]
    if (card and card.pinned) or (other and other.pinned) then return end
    area.cards[idx], area.cards[target] = other, card
    if _G.play_sound then pcall(_G.play_sound, "cardSlide1") end
end

-- Add a button to the reusable bar_buttons array (zero table allocation after warm-up)
local function push_bar_btn(x, y, w, h, label, bg_r, bg_g, bg_b, enabled, kind, ref, idx)
    bar_button_count = bar_button_count + 1
    local b = bar_buttons[bar_button_count]
    if not b then
        b = {}
        bar_buttons[bar_button_count] = b
    end
    b.x, b.y, b.w, b.h = x, y, w, h
    b.label = label
    b.r, b.g, b.b = bg_r, bg_g, bg_b
    b.enabled = enabled
    b.kind = kind
    b.ref = ref
    b.idx = idx
end

local function short_card_label(card, prefix, idx)
    local name = card and card.ability and card.ability.name
    if type(name) == "string" and #name > 0 then
        if #name > 9 then return name:sub(1, 8) .. "." end
        return name
    end
    return prefix .. tostring(idx)
end

-- Rebuild the contextual top-card control strip layout (called in draw, zero allocations)
local function layout_top_card_bar(G)
    bar_button_count = 0
    if not G or G.STAGE ~= G.STAGES.RUN or G.OVERLAY_MENU then return end

    local bx = bar_rect.x + 8
    local by = bar_rect.y + 8
    local bh = bar_rect.h - 16
    local gap = 6

    local sel_card, sel_kind, sel_idx = get_selected_top_card(G)

    -- Left: Joker quick-select pills
    local jcards = (G.jokers and G.jokers.cards) or nil
    local jcount = jcards and #jcards or 0
    local max_j_w = 340
    if jcount > 0 then
        local pw = math.min(78, math.floor((max_j_w - (jcount - 1) * gap) / jcount))
        if pw < 38 then pw = 38 end
        for i = 1, jcount do
            local c = jcards[i]
            local is_sel = (c == sel_card)
            local lbl = (pw >= 62) and short_card_label(c, "J", i) or ("J" .. tostring(i))
            push_bar_btn(bx, by, pw, bh, lbl,
                is_sel and 0.96 or 0.22,
                is_sel and 0.68 or 0.27,
                is_sel and 0.14 or 0.32,
                true, "select_joker", c, i)
            bx = bx + pw + gap
        end
    else
        push_bar_btn(bx, by, 96, bh, "Jokers 0", 0.16, 0.19, 0.23, false, "noop", nil, 0)
        bx = bx + 96 + gap
    end

    bx = bx + 6

    -- Middle: Consumable quick-select pills
    local ccards = (G.consumeables and G.consumeables.cards) or nil
    local ccount = ccards and #ccards or 0
    if ccount > 0 then
        local pw = math.min(82, math.floor((180 - (ccount - 1) * gap) / ccount))
        if pw < 44 then pw = 44 end
        for i = 1, ccount do
            local c = ccards[i]
            local is_sel = (c == sel_card)
            local lbl = (pw >= 66) and short_card_label(c, "C", i) or ("C" .. tostring(i))
            push_bar_btn(bx, by, pw, bh, lbl,
                is_sel and 0.62 or 0.30,
                is_sel and 0.32 or 0.22,
                is_sel and 0.85 or 0.44,
                true, "select_consumeable", c, i)
            bx = bx + pw + gap
        end
    else
        push_bar_btn(bx, by, 96, bh, "Items 0", 0.16, 0.19, 0.23, false, "noop", nil, 0)
        bx = bx + 96 + gap
    end

    -- Right-aligned contextual actions
    local rx = bar_rect.x + bar_rect.w - 8

    if sel_card then
        -- Deselect [X]
        local xw = 46
        rx = rx - xw
        push_bar_btn(rx, by, xw, bh, "X", 0.40, 0.22, 0.24, true, "deselect", sel_card, sel_idx)
        rx = rx - gap

        -- Sell button (if sellable)
        local can_sell = (not sel_card.ability or not sel_card.ability.eternal) and (sel_card.sell_cost ~= nil)
        local sw = 98
        rx = rx - sw
        local sell_lbl = "SELL $" .. tostring(sel_card.sell_cost or 0)
        push_bar_btn(rx, by, sw, bh, sell_lbl,
            can_sell and 0.18 or 0.22,
            can_sell and 0.62 or 0.22,
            can_sell and 0.36 or 0.24,
            can_sell, "sell", sel_card, sel_idx)
        rx = rx - gap

        -- Use button (for Consumables)
        if sel_kind == "consumeable" then
            local can_use = false
            if sel_card.can_use_consumeable then
                local ok, res = pcall(sel_card.can_use_consumeable, sel_card, true)
                can_use = ok and not not res
            end
            local uw = 86
            rx = rx - uw
            push_bar_btn(rx, by, uw, bh, "USE",
                can_use and 0.90 or 0.25,
                can_use and 0.30 or 0.25,
                can_use and 0.24 or 0.28,
                can_use, "use", sel_card, sel_idx)
            rx = rx - gap
        end

        -- Reorder [<] [>] buttons
        local area = (sel_kind == "joker") and G.jokers or G.consumeables
        local n = (area and area.cards) and #area.cards or 0
        local mw = 46
        rx = rx - mw
        push_bar_btn(rx, by, mw, bh, ">",
            sel_idx < n and 0.24 or 0.18,
            sel_idx < n and 0.46 or 0.20,
            sel_idx < n and 0.72 or 0.24,
            sel_idx < n, "move_right", area, sel_idx)
        rx = rx - gap
        rx = rx - mw
        push_bar_btn(rx, by, mw, bh, "<",
            sel_idx > 1 and 0.24 or 0.18,
            sel_idx > 1 and 0.46 or 0.20,
            sel_idx > 1 and 0.72 or 0.24,
            sel_idx > 1, "move_left", area, sel_idx)
    else
        -- No top card selected: quick touch access to Options and Run Info
        local ow = 104
        rx = rx - ow
        push_bar_btn(rx, by, ow, bh, "OPTIONS", 0.85, 0.56, 0.18, true, "options", nil, 0)
        rx = rx - gap
        local rw = 110
        rx = rx - rw
        push_bar_btn(rx, by, rw, bh, "RUN INFO", 0.84, 0.26, 0.24, true, "run_info", nil, 0)
    end
end

-- Execute a tap on the contextual top-card control strip; returns true if consumed
function M.handle_bar_tap(px, py)
    local G = _G.G
    if not cfg.enabled or not G or G.STAGE ~= G.STAGES.RUN or G.OVERLAY_MENU then
        return false
    end
    if py < bar_rect.y or py > bar_rect.y + bar_rect.h then
        return false
    end

    layout_top_card_bar(G)
    for i = 1, bar_button_count do
        local b = bar_buttons[i]
        if px >= b.x and px <= b.x + b.w and py >= b.y and py <= b.y + b.h then
            touch_state.total_bar_taps = touch_state.total_bar_taps + 1
            if not b.enabled then return true end
            if b.kind == "select_joker" then
                select_top_card(G, G.jokers, b.ref)
            elseif b.kind == "select_consumeable" then
                select_top_card(G, G.consumeables, b.ref)
            elseif b.kind == "deselect" then
                if G.jokers and G.jokers.unhighlight_all then G.jokers:unhighlight_all() end
                if G.consumeables and G.consumeables.unhighlight_all then G.consumeables:unhighlight_all() end
                if b.ref and b.ref.stop_hover then b.ref:stop_hover() end
            elseif b.kind == "move_left" then
                move_top_card(b.ref, b.idx, -1)
            elseif b.kind == "move_right" then
                move_top_card(b.ref, b.idx, 1)
            elseif b.kind == "sell" and G.FUNCS and G.FUNCS.sell_card then
                card_action_arg.config.ref_table = b.ref
                card_action_arg.config.button = "sell_card"
                pcall(G.FUNCS.sell_card, card_action_arg)
            elseif b.kind == "use" and G.FUNCS and G.FUNCS.use_card then
                card_action_arg.config.ref_table = b.ref
                card_action_arg.config.button = "use_card"
                pcall(G.FUNCS.use_card, card_action_arg)
            elseif b.kind == "run_info" and G.FUNCS and G.FUNCS.run_info then
                pcall(G.FUNCS.run_info)
            elseif b.kind == "options" and G.FUNCS and G.FUNCS.options then
                pcall(G.FUNCS.options)
            end
            return true
        end
    end
    return true -- Consume dead-space taps inside the bar strip so they don't mis-tap cards
end

-- Draw the contextual top-card control strip on the bottom touchscreen (zero allocations)
function M.draw_overlay()
    local G = _G.G
    if not cfg.enabled or not G or G.STAGE ~= G.STAGES.RUN or G.OVERLAY_MENU then
        return
    end
    if not love or not love.graphics then return end

    layout_top_card_bar(G)
    if bar_button_count == 0 then return end

    love.graphics.push("all")
    love.graphics.origin()
    love.graphics.setShader()

    -- Subtle dark translucent strip matching Balatro's HUD chrome
    love.graphics.setColor(0.09, 0.12, 0.15, 0.88)
    love.graphics.rectangle("fill", bar_rect.x, bar_rect.y, bar_rect.w, bar_rect.h, 10, 10)
    love.graphics.setColor(0.32, 0.39, 0.45, 0.75)
    love.graphics.setLineWidth(2)
    love.graphics.rectangle("line", bar_rect.x, bar_rect.y, bar_rect.w, bar_rect.h, 10, 10)

    local font = (G.LANG and G.LANG.font and G.LANG.font.FONT) or love.graphics.getFont()
    if font then love.graphics.setFont(font) end

    for i = 1, bar_button_count do
        local b = bar_buttons[i]
        -- Button shadow
        love.graphics.setColor(0, 0, 0, 0.35)
        love.graphics.rectangle("fill", b.x, b.y + 3, b.w, b.h, 8, 8)
        -- Button body
        love.graphics.setColor(b.r, b.g, b.b, b.enabled and 0.96 or 0.55)
        love.graphics.rectangle("fill", b.x, b.y, b.w, b.h, 8, 8)
        -- Label
        love.graphics.setColor(1, 1, 1, b.enabled and 1.0 or 0.50)
        local fh = font and font:getHeight() or 14
        local scale = 0.55
        if fh > 0 then
            scale = math.min(0.65, 22 / fh)
        end
        local ty = b.y + (b.h - fh * scale) * 0.5
        love.graphics.printf(b.label, b.x + 2, ty, (b.w - 4) / scale, "center", 0, scale, scale)
    end

    love.graphics.pop()
end

-- Poll raw love.touch as a zero-allocation fallback in case SDL_VIDEODRIVER=offscreen
-- delivers SDL_FINGER* events without synthetic SDL_MOUSE* events
local function poll_raw_touch(G)
    if not love or not love.touch or not love.touch.getTouches or not G or not G.CONTROLLER then
        return
    end
    local touches = love.touch.getTouches()
    local first_id = touches and touches[1] or nil
    if first_id then
        local tx, ty = love.touch.getPosition(first_id)
        if tx and ty then
            touch_state.x = tx
            touch_state.y = ty
            if touch_state.active_id ~= first_id then
                touch_state.active_id = first_id
                if not touch_state.mouse_touch_seen then
                    touch_state.total_presses = touch_state.total_presses + 1
                    G.CONTROLLER:set_HID_flags("touch")
                    G.CONTROLLER.cursor_position.x = tx
                    G.CONTROLLER.cursor_position.y = ty
                    if M.handle_bar_tap(tx, ty) then
                        touch_state.bar_captured = true
                    else
                        touch_state.bar_captured = false
                        G.CONTROLLER:queue_L_cursor_press(tx, ty)
                    end
                end
            else
                -- Dragging: keep cursor synced to active finger
                G.CONTROLLER.cursor_position.x = tx
                G.CONTROLLER.cursor_position.y = ty
            end
        end
    elseif touch_state.active_id ~= nil then
        local was_bar = touch_state.bar_captured
        local was_mouse = touch_state.mouse_touch_seen
        touch_state.active_id = nil
        touch_state.bar_captured = false
        touch_state.mouse_touch_seen = false
        if not was_bar and not was_mouse then
            G.CONTROLLER:L_cursor_release(touch_state.x, touch_state.y)
        end
    end
end

-- Hook Controller class before G:start_up()
function M.hook_controller(Controller)
    if not cfg.enabled or not Controller then return end
    if Controller._banana_dual_hooked then return end
    Controller._banana_dual_hooked = true

    -- Lift G.ROOM Y bounds cull from G.TILE_H (11.5) to full dual-screen height (33.0)
    if type(Controller.get_cursor_collision) == "function" then
        local orig_coll = Controller.get_cursor_collision
        Controller.get_cursor_collision = function(self, cursor_trans)
            local G = _G.G
            if G and cfg.enabled then
                local saved_h = G.TILE_H
                G.TILE_H = geom.total_h_tiles
                local res = orig_coll(self, cursor_trans)
                G.TILE_H = saved_h
                return res
            end
            return orig_coll(self, cursor_trans)
        end
    end

    -- Keep cursor position synced with active raw touch if mouse_getPosition lags under offscreen driver
    if type(Controller.set_cursor_position) == "function" then
        local orig_pos = Controller.set_cursor_position
        Controller.set_cursor_position = function(self)
            orig_pos(self)
            if cfg.enabled and touch_state.active_id ~= nil and self.HID and self.HID.touch then
                local G = _G.G
                local scale = (G and G.TILESCALE and G.TILESIZE) and (G.TILESCALE * G.TILESIZE) or geom.px_per_tile
                self.cursor_position.x = touch_state.x
                self.cursor_position.y = touch_state.y
                if G and G.CURSOR and G.CURSOR.T then
                    G.CURSOR.T.x = touch_state.x / scale
                    G.CURSOR.T.y = touch_state.y / scale
                    if G.CURSOR.VT then
                        G.CURSOR.VT.x = G.CURSOR.T.x
                        G.CURSOR.VT.y = G.CURSOR.T.y
                    end
                end
            end
        end
    end
end

-- Install runtime hooks (called after love.load when mode == "dual")
function M.install_hooks()
    if not cfg.enabled or hooks_installed then return end
    hooks_installed = true

    -- 1. Replace love.resize with dual-screen resize (no portrait clamp)
    if love then
        love.resize = function(w, h)
            M.on_resize(w, h)
        end
        if love.graphics and love.graphics.getDimensions then
            local w, h = love.graphics.getDimensions()
            if w and h and h > w then
                M.on_resize(w, h)
            end
        end
    end

    -- 2. Hook set_screen_positions()
    if type(_G.set_screen_positions) == "function" then
        local orig_set_pos = _G.set_screen_positions
        _G.set_screen_positions = function(...)
            local res = orig_set_pos(...)
            apply_screen_positions(_G.G)
            return res
        end
    end

    -- 3. Hook CardArea:move(dt) so G.hand eases to bottom-screen Y targets
    if _G.CardArea and type(_G.CardArea.move) == "function" then
        local orig_ca_move = _G.CardArea.move
        _G.CardArea.move = function(self, dt)
            local G = _G.G
            if G and self == G.hand then
                local dy = desired_hand_y(G)
                local alpha = math.min(1, 15 * (G.real_dt or dt or 0.016))
                G.hand.T.y = alpha * dy + (1 - alpha) * G.hand.T.y
                if math.abs(dy - G.hand.T.y) < 0.01 then G.hand.T.y = dy end
                if _G.Moveable and _G.Moveable.move then
                    _G.Moveable.move(self, dt)
                end
                if self.align_cards then self:align_cards() end
                return
            end
            return orig_ca_move(self, dt)
        end
    end

    -- 4. Hook Card:align_h_popup() so top cards open downward on top screen and
    --    bottom hand cards stay cleanly below the hinge
    if _G.Card and type(_G.Card.align_h_popup) == "function" then
        local orig_align_popup = _G.Card.align_h_popup
        _G.Card.align_h_popup = function(self)
            local res = orig_align_popup(self)
            local G = _G.G
            if res and G and self.area then
                if self.area == G.jokers or self.area == G.consumeables then
                    res.type = "bm"
                elseif self.area == G.hand then
                    res.type = "tm"
                end
            end
            return res
        end
    end

    -- 5. Hook love.mousepressed / mousereleased so bar taps are intercepted cleanly
    if love and type(love.mousepressed) == "function" then
        local orig_mp = love.mousepressed
        love.mousepressed = function(x, y, button, touch)
            if button == 1 then
                touch_state.total_presses = touch_state.total_presses + 1
                if touch then touch_state.mouse_touch_seen = true end
                if M.handle_bar_tap(x, y) then
                    touch_state.bar_captured = true
                    return
                end
                touch_state.bar_captured = false
            end
            return orig_mp(x, y, button, touch)
        end
    end
    if love and type(love.mousereleased) == "function" then
        local orig_mr = love.mousereleased
        love.mousereleased = function(x, y, button)
            if button == 1 and touch_state.bar_captured then
                touch_state.bar_captured = false
                touch_state.mouse_touch_seen = false
                return
            end
            return orig_mr(x, y, button)
        end
    end

    -- 6. Install zero-allocation CRT shader bypass wrapper once
    if love and love.graphics and type(love.graphics.setShader) == "function" and not orig_set_shader_fn then
        orig_set_shader_fn = love.graphics.setShader
        love.graphics.setShader = function(sh)
            if crt_bypass_active and _G.G and _G.G.SHADERS and sh == _G.G.SHADERS["CRT"] then
                return orig_set_shader_fn()
            end
            return orig_set_shader_fn(sh)
        end
    end

    -- 7. Hook Game:draw() for half-res background + CRT bypass when CRT==0 + bar overlay
    if _G.Game and type(_G.Game.draw) == "function" then
        local orig_draw = _G.Game.draw
        _G.Game.draw = function(self)
            local G = _G.G

            -- Wrap G.SPLASH_BACK once to render at half-res (512x768) if enabled
            if cfg.half_res_bg and G and G.SPLASH_BACK and not G.SPLASH_BACK._banana_halfres_wrapped then
                local real_back = G.SPLASH_BACK
                real_back._banana_halfres_wrapped = true
                local orig_back_draw = real_back.draw
                real_back.draw = function(back_self)
                    if cfg.half_res_bg and love and love.graphics and love.graphics.newCanvas then
                        local target_w = math.max(256, math.floor(geom.total_w_px * 0.5))
                        local target_h = math.max(256, math.floor(geom.total_h_px * 0.5))
                        if not bg_canvas or bg_canvas_w ~= target_w or bg_canvas_h ~= target_h then
                            bg_canvas = love.graphics.newCanvas(target_w, target_h)
                            bg_canvas:setFilter("linear", "linear")
                            bg_canvas_w = target_w
                            bg_canvas_h = target_h
                        end
                        local prev_c = love.graphics.getCanvas()
                        love.graphics.setCanvas(bg_canvas)
                        love.graphics.push()
                        love.graphics.origin()
                        love.graphics.scale(0.5, 0.5)
                        love.graphics.clear(0, 0, 0, 1)
                        back_self:translate_container()
                        orig_back_draw(back_self)
                        love.graphics.pop()
                        love.graphics.setCanvas(prev_c)
                        love.graphics.push()
                        love.graphics.origin()
                        love.graphics.setShader()
                        love.graphics.setColor(1, 1, 1, 1)
                        love.graphics.draw(bg_canvas, 0, 0, 0, 2, 2)
                        love.graphics.pop()
                        return
                    end
                    return orig_back_draw(back_self)
                end
            end

            -- Bypass heavy CRT fragment shader blit when CRT == 0 & bloom <= 1 (zero allocation)
            crt_bypass_active = cfg.bypass_crt_when_off and G ~= nil and G.SETTINGS ~= nil
                and G.SETTINGS.GRAPHICS ~= nil
                and (G.SETTINGS.GRAPHICS.crt or 0) == 0
                and (G.SETTINGS.GRAPHICS.bloom or 1) <= 1
            orig_draw(self)
            crt_bypass_active = false

            -- Draw contextual top-card bar on bottom touchscreen
            M.draw_overlay()
        end
    end

    -- Apply positions immediately if already in a stage
    if _G.G then
        apply_screen_positions(_G.G)
    end
end

-- Per-frame update (zero allocations)
function M.on_update(dt)
    if not cfg.enabled then return end
    local G = _G.G
    if not G then return end
    sync_state_uiboxes(G)
    sync_hand_card_scales(G)
    clamp_popups_to_panel(G)
    poll_raw_touch(G)
end

return M
