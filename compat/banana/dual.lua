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
    top_touch = false,       -- true on original RG DS (both panels touch): top-panel taps are swallowed+counted, never actuated invisibly
    half_res_bg = true,      -- Render swirling background shader at 512x768 (4x fewer frag invocations)
    bypass_crt_when_off = true, -- Skip redundant 1024x1536 CRT shader pass when CRT == 0 & bloom <= 1
    hand_card_scale = 1.5,   -- Enlarged playing hand card scale (default Balatro is 0.95 -> +58% linear)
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
local bg_canvas = nil
local bg_canvas_w = 0
local bg_canvas_h = 0
-- Touch bridge state (handles both SDL mouse-synthesized touch and raw love.touch)
local touch_state = {
    active_id = nil,
    x = 0,
    y = 0,
    mouse_touch_seen = false,
    total_presses = 0,
    top_swallowed = 0,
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
    if opts.hand_card_scale then cfg.hand_card_scale = tonumber(opts.hand_card_scale) or 1.5 end
    if opts.top_touch ~= nil then cfg.top_touch = not not opts.top_touch end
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
        top_touch_swallowed = touch_state.top_swallowed,
        strip_rebuilds = M.get_strip_rebuilds and M.get_strip_rebuilds() or 0,
    }
end

-- Update tile geometry from pixel dimensions (1024x1536)
local function update_geometry(w, h, px_per_tile)
    geom.total_w_px = w
    geom.total_h_px = h
    geom.panel_h_px = math.floor(h * 0.5)
    geom.px_per_tile = px_per_tile
    geom.strip_h_tiles = math.max(0.72, 34 / px_per_tile)
    geom.top_h_tiles = geom.panel_h_px / px_per_tile
    geom.bot_y_tiles = geom.top_h_tiles
    geom.bot_h_tiles = (h - geom.panel_h_px) / px_per_tile
    geom.total_h_tiles = h / px_per_tile
end

-- Create or update the virtual bottom-screen center anchor (G.BANANA_BOTTOM_ATTACH)
local function sync_bottom_attach(G)
    if not G or not G.ROOM or not _G.Moveable then return end
    -- The whole bottom screen, for things placed against its edges (touch strip, profile button, main menu)
    if not G.BANANA_BOTTOM_PANEL or G.BANANA_BOTTOM_PANEL.REMOVED then
        G.BANANA_BOTTOM_PANEL = _G.Moveable(0, geom.bot_y_tiles, G.TILE_W, geom.bot_h_tiles)
    end
    local bp = G.BANANA_BOTTOM_PANEL
    bp.container = G.ROOM
    bp.T.x, bp.T.y, bp.T.w, bp.T.h = 0, geom.bot_y_tiles, G.TILE_W, geom.bot_h_tiles
    if bp.VT then bp.VT.x, bp.VT.y, bp.VT.w, bp.VT.h = bp.T.x, bp.T.y, bp.T.w, bp.T.h end
    local attach_y = geom.bot_y_tiles + (geom.bot_h_tiles - G.TILE_H) * 0.5
    if not G.BANANA_BOTTOM_ATTACH or G.BANANA_BOTTOM_ATTACH.REMOVED then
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

-- Layout constants, in tiles, tuned on rendered screenshots of every state (tools/visual-tour.sh).
local L = {
    -- Top screen: inventory and scoring
    jokers_y = 0.55,
    joker_k = 1.45,            -- Jokers drawn 1.45x on the dashboard (the top screen has the room for them)
    consumeable_k = 1.2,       -- consumables, in the top screen's bottom row beside the deck
    play_y = 6.3,
    deck_bottom_gap = 0.7,     -- deck sits in the top screen's bottom-right corner, above the hinge
    -- Bottom screen: the touch strip, the hand, its buttons, and the panels that rise from below
    bar_gap = 0.12,            -- strip's top edge below the hinge
    hand_y = 4.6,              -- hand's top below the hinge while choosing cards
    hand_pack_y = 7.6,         -- Tarot/Spectral/Planet packs fan the hand 1.8 card heights above G.hand.T.y
    hand_pack_k = 1.25,        -- the fanned hand's size in those packs
    hand_away_y = 18.5,        -- hand parked below the bottom screen in the shop, blind select and cash out
    shop_k = 1.24,             -- shop scaled to fill the bottom touchscreen cleanly
    shop_top = 2.6,            -- top edge below the hinge (no 30-tile lower-screen tail)
    blind_k = 1.24,            -- blind select cards scaled for thumb readability
    blind_top = 2.8,
    eval_top = 2.5,            -- cash out grows downwards row by row without overflowing
    pack_k = 1.6,              -- booster pack cards drawn 1.6x
    pack_top = 3.1,            -- booster pack chooser centered cleanly when no hand is fanned
    pack_top_with_hand = 6.4,  -- booster pack chooser below the fanned hand
    buttons_scale = 1.75,      -- Play Hand / Sort / Discard enlarged for the thumb
    buttons_gap = 0.7,
    -- Menus & overlays on the bottom touchscreen
    menu_profile_k = 1.35,
    options_k = 1.28,
    settings_k = 1.20,
    profile_k = 1.26,
    collection_k = 1.24,
    collection_cards_k = 1.18,
    run_setup_k = 1.22,
    run_info_k = 1.20,
    game_over_k = 1.16,
}

-- Rest offsets Balatro gives each panel once it has slid in (game.lua update_shop, update_round_eval,
-- booster packs). The panels are re-anchored to a proxy placed so that this rest offset lands where the dual
-- layout wants it: Balatro keeps animating the offset (slide in from below, slide out) and keeps waiting on
-- it (update_round_eval only evaluates the round once offset.y == -7.8), and both still work.
local REST = { shop = -5.3, round_eval = -7.8, booster_pack = -2.2 }

local proxies = {}

local function live(m)
    return m and not m.REMOVED
end

local function get_proxy(G, key)
    local p = proxies[key]
    if not live(p) then
        p = _G.Moveable(0, 0, G.TILE_W, 0)
        proxies[key] = p
    end
    p.container = G.ROOM
    return p
end

-- Re-anchor a Balatro UIBox to a proxy so that, at its rest offset, its top edge sits at top_y (tiles).
-- Uses set_alignment (which sets role.major); writing alignment.major alone moves nothing.
local function place_panel(G, box, key, rest, top_y)
    if not live(box) or not box.alignment then return end
    if rest == nil then
        if box._banana_rest == nil then box._banana_rest = box.alignment.offset.y end
        rest = box._banana_rest
    end
    local p = get_proxy(G, key)
    p.T.x, p.T.w, p.T.h = 0, G.TILE_W, 0
    p.T.y = top_y - rest
    p.VT.x, p.VT.y, p.VT.w, p.VT.h = p.T.x, p.T.y, p.T.w, p.T.h
    if box.role.major ~= p or box.alignment.type ~= "tmi" then
        box:set_alignment({ major = p, type = "tmi", bond = "Weak" })
        box.alignment.offset.x = 0
        box.alignment.prev_type = nil
        box.alignment.prev_offset = box.alignment.prev_offset or {}
        box.alignment.prev_offset.y = nil
    end
end

-- Re-anchor a UIBox with a fixed alignment type and offset to a given major (main menu, profile, overlays).
local function anchor_box(box, major, atype, ox, oy)
    if not live(box) or not box.alignment or not major then return end
    if box.role.major ~= major or box.alignment.type ~= atype then
        box:set_alignment({ major = major, type = atype, bond = "Weak", offset = { x = ox, y = oy } })
        box.alignment.prev_type = nil
    end
end

-- Multiply the sizes in a UI definition tree (panels built for a 11.5-tile room get a 16.5-tile screen).
-- Skips huge backdrop dimensions (>= 40 tiles, e.g. generic_options' 5x dim layer).
local SCALE_KEYS = { "minw", "minh", "maxw", "maxh", "padding" }
local function scale_def(node, k)
    if type(node) ~= "table" then return node end
    local c = node.config
    local UIT = _G.G and _G.G.UIT
    if c then
        for i = 1, #SCALE_KEYS do
            local key = SCALE_KEYS[i]
            local v = c[key]
            if type(v) == "number" and v < 40 then c[key] = v * k end
        end
        if UIT and node.n == UIT.T and type(c.scale) == "number" then c.scale = c.scale * k end
        if UIT and node.n == UIT.B then
            if type(c.w) == "number" and c.w < 40 then c.w = c.w * k end
            if type(c.h) == "number" and c.h < 40 then c.h = c.h * k end
        end
    end
    if node.nodes then
        for i = 1, #node.nodes do scale_def(node.nodes[i], k) end
    end
    return node
end
M._scale_def = scale_def

-- Guard against double-scaling when a parent UI builder synchronously calls a child/tab builder.
local scale_depth = 0
local function call_scaled_def(orig, k, ...)
    if not cfg.enabled or scale_depth > 0 then
        return orig(...)
    end
    scale_depth = scale_depth + 1
    local ok, res = pcall(orig, ...)
    scale_depth = scale_depth - 1
    if not ok then error(res, 0) end
    if type(res) == "table" then scale_def(res, k) end
    return res
end

local function apply_screen_positions(G)
    if not G then return end
    sync_bottom_attach(G)

    if G.STAGE == G.STAGES.RUN then
        -- TOP SCREEN: Jokers and consumables along the top, the scoring row in the middle, the deck bottom-right
        -- Cards are drawn at k times their size (T.scale, about their centre) while CardArea:align_cards spaces
        -- them by (T.w - card_w): the areas are widened so that five Jokers / two consumables at k don't overlap,
        -- and placed by their drawn edges.
        local right_x, right_w = 4.55, G.TILE_W + 0.9 - 4.55
        local cw = G.CARD_W or 2.05
        if G.jokers then
            local k = L.joker_k
            G.jokers.T.w = cw * (1 + 4 * k)
            G.jokers.T.h = (G.CARD_H or 2.8) * k
            local vis_w = G.jokers.T.w + cw * (k - 1)
            G.jokers.T.x = right_x + (right_w - vis_w) * 0.5 + cw * (k - 1) * 0.5
            G.jokers.T.y = L.jokers_y
            G.jokers:hard_set_VT()
        end
        if G.consumeables and G.deck then
            local k = L.consumeable_k
            G.consumeables.T.w = cw * (1 + k) + 0.2
            G.consumeables.T.h = (G.CARD_H or 2.8) * k
            local deck_x = G.TILE_W - G.deck.T.w - 0.15
            G.consumeables.T.x = deck_x - 0.6 - G.consumeables.T.w - cw * (k - 1) * 0.5
            G.consumeables.T.y = geom.top_h_tiles - G.consumeables.T.h - L.deck_bottom_gap
            G.consumeables:hard_set_VT()
        end
        if G.play then
            local right_area_x = 4.55
            local right_area_w = G.TILE_W - right_area_x
            G.play.T.x = right_area_x + (right_area_w - G.play.T.w) * 0.5
            G.play.T.y = L.play_y
            G.play:hard_set_VT()
        end
        if G.deck then
            G.deck.T.x = G.TILE_W - G.deck.T.w - 0.15
            G.deck.T.y = geom.top_h_tiles - G.deck.T.h - L.deck_bottom_gap
            G.deck:hard_set_VT()
        end
        if G.discard then
            G.discard.T.x = G.TILE_W + 6.0
            G.discard.T.y = L.play_y
            G.discard:hard_set_VT()
        end

        -- BOTTOM SCREEN: the hand across the whole width (the deck moved up, so nothing shares its row)
        if G.hand then
            G.hand.T.w = G.TILE_W - 0.4
            G.hand.T.x = 0.2
            G.hand.T.y = geom.bot_y_tiles + L.hand_away_y
            G.hand:hard_set_VT()
        end
    elseif G.STAGE == G.STAGES.MAIN_MENU then
        if G.title_top then
            G.title_top.T.x = G.TILE_W * 0.5 - G.title_top.T.w * 0.5
            G.title_top.T.y = geom.top_h_tiles * 0.5 - G.title_top.T.h * 0.5
            G.title_top:hard_set_VT()
        end
    end
end

-- Desired Y for G.hand on the bottom touchscreen per game state
local function desired_hand_y(G)
    local st = G.STATE
    local S = G.STATES
    if not G.deck_preview and (st == S.SELECTING_HAND or st == S.DRAW_TO_HAND or st == S.HAND_PLAYED
        or st == S.PLAY_TAROT or st == S.NEW_ROUND) then
        return geom.bot_y_tiles + L.hand_y
    elseif is_hand_pack_state(G) then
        -- cardarea.lua fans hand cards to G.hand.T.y - 1.8*card.T.h, i.e. about 5 tiles above G.hand.T.y
        return geom.bot_y_tiles + L.hand_pack_y
    else
        return geom.bot_y_tiles + L.hand_away_y
    end
end

-- Update enlarged hand card scales cleanly (zero allocations)
local function scale_area(area, k, cw)
    if not area or area.REMOVED or not area.cards then return end
    local want = cfg.default_card_scale * k
    local cs = area.cards
    local base_w = cw or 2.0488
    for i = 1, #cs do
        local c = cs[i]
        if c and c.T then
            -- Cards constructed while G.CARD_W was already scaled (e.g. page 1 of Collection) keep default scale;
            -- cards constructed at vanilla G.CARD_W (hand, Jokers, shop, packs, page 2+ of Collection) get scaled.
            local target = (c.T.w and c.T.w > base_w * 1.05 and k > 1) and cfg.default_card_scale or want
            if c.T.scale ~= target then c.T.scale = target end
        end
    end
end

-- Keep shop price tags clear of the top edge of enlarged shop cards (especially tall booster packs).
local function nudge_shop_prices(area)
    if not area or area.REMOVED or not area.cards then return end
    local cs = area.cards
    for i = 1, #cs do
        local c = cs[i]
        if c and not c._banana_price_nudged and c.T and c.children and c.children.price and c.children.price.alignment then
            local s = c.T.scale or cfg.default_card_scale
            if s > cfg.default_card_scale + 0.01 then
                local over = (s - cfg.default_card_scale) * (c.T.h or 2.75) * 0.55
                local off = c.children.price.alignment.offset
                if off then
                    off.y = (off.y or 0) - over
                    c._banana_price_nudged = true
                end
            end
        end
    end
end

local function sync_hand_card_scales(G)
    if not G then return end
    local cw = G.CARD_W or 2.0488
    -- Collection card grids (can be opened from Main Menu or Run)
    if G.your_collection then
        for i = 1, #G.your_collection do
            local area = G.your_collection[i]
            if area and area._banana_k then scale_area(area, area._banana_k, cw) end
        end
    end
    if not G.hand or not G.hand.cards then return end
    local target_scale = cfg.default_card_scale
    if G.deck_preview then
        target_scale = cfg.default_card_scale
    elseif is_hand_pack_state(G) then
        target_scale = cfg.default_card_scale * L.hand_pack_k
    elseif not is_any_pack_state(G) then
        target_scale = cfg.hand_card_scale
    end
    local cards = G.hand.cards
    for i = 1, #cards do
        local c = cards[i]
        if c and c.T and c.T.scale ~= target_scale then
            c.T.scale = target_scale
        end
    end
    if G.STAGE == G.STAGES.RUN then
        scale_area(G.jokers, L.joker_k, cw)
        scale_area(G.consumeables, L.consumeable_k, cw)
        if G.pack_cards and G.pack_cards._banana_k then
            scale_area(G.pack_cards, G.pack_cards._banana_k, cw)
        end
        if G.shop_jokers and G.shop_jokers._banana_k then
            scale_area(G.shop_jokers, G.shop_jokers._banana_k, cw)
            nudge_shop_prices(G.shop_jokers)
        end
        if G.shop_vouchers and G.shop_vouchers._banana_k then
            scale_area(G.shop_vouchers, G.shop_vouchers._banana_k, cw)
            nudge_shop_prices(G.shop_vouchers)
        end
        if G.shop_booster and G.shop_booster._banana_k then
            scale_area(G.shop_booster, G.shop_booster._banana_k, cw)
            nudge_shop_prices(G.shop_booster)
        end
    end
    -- Restore standard scale on cards that moved to G.play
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

-- Draw a UIBox clipped to the top screen (the HUD sidebar is built to run off the bottom of a single screen;
-- here that would put its empty lower half on the bottom screen, so it ends flush at the hinge).
local function clip_to_top(box)
    if not live(box) or box._banana_clipped then return end
    box._banana_clipped = true
    local orig = box.draw
    box.draw = function(self, ...)
        local sx, sy, sw, sh = love.graphics.getScissor()
        love.graphics.intersectScissor(0, 0, geom.total_w_px, geom.panel_h_px)
        orig(self, ...)
        if sx then love.graphics.setScissor(sx, sy, sw, sh) else love.graphics.setScissor() end
    end
end

-------------------------------------------------------------------------------------------------------------
-- Touch strip: Jokers and consumables live on the top screen, which has no touch panel. The strip at the top of
-- the bottom screen lists them (coloured by rarity and card set, as Balatro colours them) and offers what the
-- game would offer on the card itself: move, use, sell. It is a Balatro UIBox, so it uses the game's font,
-- colours, shadows, hover and press sounds, and is reachable with the D-pad.
-------------------------------------------------------------------------------------------------------------
local bar = {
    box = nil,
    -- signature of what the strip shows; it is rebuilt only when one of these changes
    jn = -1, cn = -1, jlim = -1, clim = -1, order = -1, sel = false, can_use = nil, sell = -1, dollars = -1,
    use_t = 0,
    rebuilds = 0,
}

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

local function select_top_card(G, area, card)
    if not G or not area or not card then return end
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

local card_action_arg = { config = { ref_table = nil } }

-- Perform a strip action (also the unit tests' entry point)
function M.bar_action(kind, card, idx)
    local G = _G.G
    if not G then return false end
    if kind == "select_joker" then
        select_top_card(G, G.jokers, card)
    elseif kind == "select_consumeable" then
        select_top_card(G, G.consumeables, card)
    elseif kind == "deselect" then
        if G.jokers and G.jokers.unhighlight_all then G.jokers:unhighlight_all() end
        if G.consumeables and G.consumeables.unhighlight_all then G.consumeables:unhighlight_all() end
        if card and card.stop_hover then card:stop_hover() end
    elseif kind == "move_left" or kind == "move_right" then
        local area = (card and card.area) or nil
        local _, _, i = get_selected_top_card(G)
        move_top_card(area, idx or i, kind == "move_left" and -1 or 1)
    elseif kind == "sell" and G.FUNCS and G.FUNCS.sell_card then
        card_action_arg.config.ref_table = card
        card_action_arg.config.button = "sell_card"
        pcall(G.FUNCS.sell_card, card_action_arg)
    elseif kind == "use" and G.FUNCS and G.FUNCS.use_card then
        card_action_arg.config.ref_table = card
        card_action_arg.config.button = "use_card"
        pcall(G.FUNCS.use_card, card_action_arg)
    elseif kind == "run_info" and G.FUNCS and G.FUNCS.run_info then
        pcall(G.FUNCS.run_info)
    elseif kind == "options" and G.FUNCS and G.FUNCS.options then
        pcall(G.FUNCS.options)
    elseif kind == "deck" and G.FUNCS and G.FUNCS.deck_info then
        pcall(G.FUNCS.deck_info)
    else
        return false
    end
    bar.jn = -1 -- force a rebuild so the strip shows the new selection at once
    return true
end

local function card_name(card)
    local c = card and card.config and card.config.center
    if c and _G.localize then
        local ok, s = pcall(_G.localize, { type = "name_text", key = c.key, set = c.set })
        if ok and type(s) == "string" and s ~= "" and s ~= "ERROR" then return s end
    end
    return (card and card.ability and card.ability.name) or "?"
end

local function joker_colour(G, card)
    local r = card and card.config and card.config.center and card.config.center.rarity
    return (G.C.RARITY and G.C.RARITY[r]) or G.C.BLUE
end

local function consumeable_colour(G, card)
    local set = card and card.ability and card.ability.set
    return (G.C.SECONDARY_SET and G.C.SECONDARY_SET[set]) or G.C.PURPLE
end

local function strip_button(G, label, colour, kind, card, idx, w, h, enabled, selected, text_scale)
    return { n = G.UIT.C, config = {
        align = "cm", minw = w, maxw = w, minh = h, r = 0.1, padding = 0.04,
        colour = enabled and colour or G.C.UI.BACKGROUND_INACTIVE,
        hover = enabled or nil, shadow = true,
        button = enabled and "banana_strip" or nil,
        banana = { kind = kind, card = card, idx = idx },
        outline = selected and 1.6 or nil, outline_colour = selected and G.C.WHITE or nil,
    }, nodes = {
        { n = G.UIT.R, config = { align = "cm", maxw = w - 0.16 }, nodes = {
            { n = G.UIT.T, config = { text = label, scale = text_scale or 0.36,
                colour = enabled and G.C.UI.TEXT_LIGHT or G.C.UI.TEXT_INACTIVE, shadow = true } },
        } },
    } }
end

local function strip_group(G, title, nodes, minw)
    return { n = G.UIT.C, config = { align = "cm", padding = 0.05, r = 0.1, colour = G.C.DYN_UI.BOSS_DARK, minw = minw }, nodes = {
        { n = G.UIT.R, config = { align = "cm" }, nodes = {
            { n = G.UIT.T, config = { text = title, scale = 0.28, colour = G.C.UI.TEXT_LIGHT, shadow = true } },
        } },
        { n = G.UIT.R, config = { align = "cm", padding = 0.05 }, nodes = nodes },
    } }
end

local STRIP_H = 0.72
local STRIP_W = 20.6

-- Touch targets have a physical floor (~34px) regardless of panel size: on the
-- RG DS (640x960, ~29px/tile) the Plus-tuned 0.72 tiles would be only ~21px tall.
local function strip_h_tiles()
    return geom.strip_h_tiles or STRIP_H
end

local function build_strip_def(G, can_use)
    local SH = strip_h_tiles()
    local sel_card, sel_kind, sel_idx = get_selected_top_card(G)
    local jcards = G.jokers.cards
    local ccards = G.consumeables and G.consumeables.cards or {}
    local loc = _G.localize or function(k) return k end

    local actions_w = sel_card and (sel_kind == "consumeable" and 6.2 or 4.6) or 6.2
    local cons_w = 3.9
    local jok_w = STRIP_W - actions_w - cons_w - 0.6

    -- Jokers
    local jn = #jcards
    local jnodes = {}
    if jn == 0 then
        jnodes[1] = { n = G.UIT.C, config = { align = "cm", minw = jok_w - 0.3, minh = SH }, nodes = {
            { n = G.UIT.T, config = { text = "-", scale = 0.36, colour = G.C.UI.TEXT_INACTIVE } } } }
    else
        local w = math.min(2.4, (jok_w - 0.25 - 0.08 * (jn - 1)) / jn)
        for i = 1, jn do
            local c = jcards[i]
            jnodes[#jnodes + 1] = strip_button(G, w >= 1.25 and card_name(c) or tostring(i), joker_colour(G, c),
                "select_joker", c, i, w, SH, true, c == sel_card, w >= 1.25 and 0.3 or 0.36)
        end
    end
    local jlim = (G.jokers.config and G.jokers.config.card_limit) or jn
    -- Consumables
    local cn = #ccards
    local cnodes = {}
    if cn == 0 then
        cnodes[1] = { n = G.UIT.C, config = { align = "cm", minw = cons_w - 0.3, minh = SH }, nodes = {
            { n = G.UIT.T, config = { text = "-", scale = 0.36, colour = G.C.UI.TEXT_INACTIVE } } } }
    else
        local w = math.min(1.9, (cons_w - 0.25 - 0.08 * (cn - 1)) / cn)
        for i = 1, cn do
            local c = ccards[i]
            cnodes[#cnodes + 1] = strip_button(G, w >= 1.25 and card_name(c) or tostring(i), consumeable_colour(G, c),
                "select_consumeable", c, i, w, SH, true, c == sel_card, w >= 1.25 and 0.3 or 0.36)
        end
    end
    local clim = (G.consumeables and G.consumeables.config and G.consumeables.config.card_limit) or cn

    -- Actions: what Balatro shows on a selected card, or quick access to the HUD's buttons
    local anodes = {}
    if sel_card then
        local area = sel_card.area
        local n = (area and area.cards) and #area.cards or 0
        local pill_w = math.max(0.8, 34 / (geom.px_per_tile or 46.5))
        anodes[#anodes + 1] = strip_button(G, "<", G.C.BLUE, "move_left", sel_card, sel_idx, pill_w, SH, sel_idx > 1, false, 0.45)
        anodes[#anodes + 1] = strip_button(G, ">", G.C.BLUE, "move_right", sel_card, sel_idx, pill_w, SH, sel_idx < n, false, 0.45)
        if sel_kind == "consumeable" then
            anodes[#anodes + 1] = strip_button(G, loc("b_use"), G.C.RED, "use", sel_card, sel_idx, 1.5, SH, can_use, false)
        end
        local can_sell = not (sel_card.ability and sel_card.ability.eternal)
        if sel_card.can_sell_card then
            local ok, r = pcall(sel_card.can_sell_card, sel_card)
            if ok then can_sell = r end
        end
        anodes[#anodes + 1] = strip_button(G, loc("b_sell") .. " $" .. tostring(sel_card.sell_cost or 0), G.C.GREEN,
            "sell", sel_card, sel_idx, 1.75, SH, not not can_sell, false)
    else
        anodes[#anodes + 1] = strip_button(G, loc("b_run_info_1") .. " " .. loc("b_run_info_2"), G.C.RED, "run_info", nil, 0, 2.0, SH, true, false, 0.32)
        anodes[#anodes + 1] = strip_button(G, loc("b_deck"), G.C.BLUE, "deck", nil, 0, 1.6, SH, true, false, 0.32)
        anodes[#anodes + 1] = strip_button(G, loc("b_options"), G.C.ORANGE, "options", nil, 0, 2.0, SH, true, false, 0.32)
    end

    return { n = G.UIT.ROOT, config = { align = "cm", colour = G.C.DYN_UI.MAIN, emboss = 0.05, r = 0.1, padding = 0.08, minw = STRIP_W }, nodes = {
        strip_group(G, loc("b_jokers") .. "  " .. jn .. "/" .. jlim, jnodes, jok_w),
        { n = G.UIT.C, config = { minw = 0.08 }, nodes = {} },
        strip_group(G, loc("b_stat_consumables") .. "  " .. cn .. "/" .. clim, cnodes, cons_w),
        { n = G.UIT.C, config = { minw = 0.08 }, nodes = {} },
        { n = G.UIT.C, config = { align = "cm", padding = 0.05, r = 0.1, colour = G.C.DYN_UI.BOSS_DARK, minw = actions_w, minh = SH + 0.42 }, nodes = {
            { n = G.UIT.R, config = { align = "cm", padding = 0.04 }, nodes = anodes },
        } },
    } }
end

local function strip_wanted(G)
    if not G or G.STAGE ~= G.STAGES.RUN or G.OVERLAY_MENU or not G.jokers or not G.jokers.cards then return false end
    local st, S = G.STATE, G.STATES
    if st == S.GAME_OVER or st == S.SPLASH or st == S.MENU then return false end
    return true
end

local function order_hash(cards)
    local h = 0
    for i = 1, #cards do
        local id = cards[i].sort_id or cards[i].ID or i
        h = (h * 31 + id * i) % 1000003
    end
    return h
end

local function sync_strip(G, dt)
    if not G.UIT or not _G.UIBox then return end
    if not strip_wanted(G) then
        if live(bar.box) then bar.box:remove() end
        bar.box = nil
        bar.jn = -1
        return
    end
    local sel_card, sel_kind = get_selected_top_card(G)
    local can_use = nil
    if sel_kind == "consumeable" then
        bar.use_t = bar.use_t - (dt or 0)
        if bar.use_t <= 0 or bar.sel ~= sel_card then
            bar.use_t = 0.15
            local ok, res = pcall(sel_card.can_use_consumeable, sel_card, true)
            bar.last_can_use = ok and not not res
        end
        can_use = bar.last_can_use
    end
    local ccards = G.consumeables and G.consumeables.cards or {}
    local jn, cn = #G.jokers.cards, #ccards
    local jlim = G.jokers.config and G.jokers.config.card_limit or 0
    local clim = G.consumeables and G.consumeables.config and G.consumeables.config.card_limit or 0
    local order = (order_hash(G.jokers.cards) * 7 + order_hash(ccards)) % 1000003
    local sell = sel_card and sel_card.sell_cost or -1
    if live(bar.box) and bar.jn == jn and bar.cn == cn and bar.jlim == jlim and bar.clim == clim
        and bar.order == order and bar.sel == (sel_card or false) and bar.can_use == can_use and bar.sell == sell then
        return
    end
    bar.jn, bar.cn, bar.jlim, bar.clim, bar.order = jn, cn, jlim, clim, order
    bar.sel, bar.can_use, bar.sell = sel_card or false, can_use, sell

    local first = not live(bar.box)
    if live(bar.box) then bar.box:remove() end
    bar.box = _G.UIBox({
        definition = build_strip_def(G, can_use),
        config = { align = "tmi", offset = { x = 0, y = L.bar_gap }, major = G.BANANA_BOTTOM_PANEL, bond = first and "Strong" or "Weak" },
    })
    bar.rebuilds = bar.rebuilds + 1
end

function M.get_strip()
    return bar.box
end

function M.get_strip_rebuilds()
    return bar.rebuilds
end

-------------------------------------------------------------------------------------------------------------
-- Keep all state UIBoxes, menus, overlays, and background positioned across the two panels
-------------------------------------------------------------------------------------------------------------
local function sync_state_uiboxes(G, dt)
    if not G then return end
    sync_bottom_attach(G)
    local bot = geom.bot_y_tiles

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

    -- Main menu: logo and card on the top screen, bold 2-row menu and centered profile pill on the bottom screen
    anchor_box(G.MAIN_MENU_UI, G.BANANA_BOTTOM_PANEL, "cm", 0, -0.75)
    anchor_box(G.PROFILE_BUTTON, G.BANANA_BOTTOM_PANEL, "bmi", 0, -0.85)

    -- The HUD sidebar ends at the hinge
    clip_to_top(G.HUD)

    -- Panels rising from below, all on the bottom screen under the touch strip
    place_panel(G, G.shop, "shop", REST.shop, bot + L.shop_top)
    place_panel(G, G.blind_select, "blind_select", nil, bot + L.blind_top)
    place_panel(G, G.round_eval, "round_eval", REST.round_eval, bot + L.eval_top)
    if G.booster_pack then
        place_panel(G, G.booster_pack, "booster_pack", REST.booster_pack,
            bot + (is_hand_pack_state(G) and L.pack_top_with_hand or L.pack_top))
    end

    -- Play Hand / Sort / Discard under the enlarged hand (the cards grow about their centre)
    if live(G.buttons) and G.buttons.alignment and G.hand then
        local grow = (cfg.hand_card_scale / cfg.default_card_scale - 1) * G.hand.T.h * 0.5
        G.buttons.alignment.offset.x = (G.TILE_W * 0.5) - (G.hand.T.x + G.hand.T.w * 0.5)
        G.buttons.alignment.offset.y = L.buttons_gap + grow
    end

    sync_strip(G, dt)
end

-- Keep popups (card descriptions) on one screen: never sliced by the hinge, never under the touch strip
local function clamp_popups_to_panel(G)
    if not G or not G.I or not G.I.POPUP then return end
    local hinge = geom.top_h_tiles
    local margin = 0.25
    local strip_bottom = hinge + 1.55
    if live(bar.box) and bar.box.T then strip_bottom = bar.box.T.y + bar.box.T.h + 0.1 end
    for _, pop in pairs(G.I.POPUP) do
        if pop and pop.T and pop.VT then
            local cy = pop.T.y + pop.T.h * 0.5
            if cy < hinge then
                if pop.T.y + pop.T.h > hinge - margin then
                    pop.T.y = hinge - margin - pop.T.h
                    pop.VT.y = pop.T.y
                end
                if pop.T.y < margin then
                    pop.T.y = margin
                    pop.VT.y = pop.T.y
                end
            else
                if pop.T.y < strip_bottom then
                    pop.T.y = strip_bottom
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

-- Poll raw love.touch as a zero-allocation fallback in case SDL_VIDEODRIVER=offscreen
-- delivers SDL_FINGER* events without synthetic SDL_MOUSE* events
local function poll_raw_touch(G)
    if not love or not love.touch or not love.touch.getTouches or not G or not G.CONTROLLER then
        return
    end
    local touches = love.touch.getTouches()
    if touches and touches[1] then
        -- Follow the primary finger by ID: if it lifts while another finger
        -- remains down, hand over without re-pressing (single-pointer game).
        local id = touch_state.active_id
        local present = false
        for i = 1, #touches do
            if touches[i] == id then present = true break end
        end
        if not present then id = touches[1] end
        local tx, ty = love.touch.getPosition(id)
        if tx and ty then
            -- Original RG DS: the top panel is also a touchscreen, but top-screen
            -- cards have no use_button here (the bottom strip owns them). Swallow
            -- top-panel taps instead of actuating cards invisibly under the finger.
            if cfg.top_touch and ty < geom.panel_h_px then
                if touch_state.active_id ~= id then
                    touch_state.top_swallowed = touch_state.top_swallowed + 1
                    touch_state.active_id = id
                end
                return
            end
            touch_state.x = tx
            touch_state.y = ty
            if touch_state.active_id ~= id then
                local was_active = touch_state.active_id ~= nil
                touch_state.active_id = id
                if not was_active and not touch_state.mouse_touch_seen then
                    touch_state.total_presses = touch_state.total_presses + 1
                    G.CONTROLLER:set_HID_flags("touch")
                    G.CONTROLLER.cursor_position.x = tx
                    G.CONTROLLER.cursor_position.y = ty
                    G.CONTROLLER:queue_L_cursor_press(tx, ty)
                end
            else
                -- Dragging: keep cursor synced to active finger
                G.CONTROLLER.cursor_position.x = tx
                G.CONTROLLER.cursor_position.y = ty
            end
        end
    elseif touch_state.active_id ~= nil then
        local was_mouse = touch_state.mouse_touch_seen
        touch_state.active_id = nil
        touch_state.mouse_touch_seen = false
        if not was_mouse then
            G.CONTROLLER:L_cursor_release(touch_state.x, touch_state.y)
        end
    end
end

-- Hook Controller class before G:start_up()
-- Run fn with G.ROOM.T.h raised to the stacked surface's height, then restore it (also when fn errors).
function M.with_tall_room(fn, ...)
    local G = _G.G
    if not (cfg.enabled and G and G.ROOM and G.ROOM.T) then return fn(...) end
    local saved = G.ROOM.T.h
    G.ROOM.T.h = geom.total_h_tiles
    local ok, a, b = pcall(fn, ...)
    G.ROOM.T.h = saved
    if not ok then error(a, 0) end
    return a, b
end

-- Tutorial anchoring (regression fix, fh_4 soft-lock): stock tutorial_info attaches
-- Jimbo to each step's major (e.g. G.hand at cl offset -1.5 for fh_4/fh_5/fh_6). In
-- dual layout G.hand lives on the bottom screen and fans off the left edge, so
-- Jimbo's Next button landed at x≈-3.4 tiles: outside process_registry's x>-2 cull
-- and unreachable by controller focus navigation or touch. The original PortMaster
-- copy re-anchored every tutorial step to the room centre (small_screen.lua);
-- re-anchor to the TOP screen's ROOM_ATTACH here instead (ROOM_ATTACH is centred
-- on the top panel by on_resize). Highlights/snap_to/listen are untouched.
local function tutorial_anchor(G)
    local ra = G and G.ROOM_ATTACH
    if not ra or not ra.T then return nil end
    return {
        attach = { major = ra, type = 'cm', offset = { x = 0, y = 1.05 }, bond = 'Weak' },
        -- centre of ROOM_ATTACH itself (not G.TILE_W/TILE_H, which with_tall_room lifts elsewhere)
        pos = { x = ra.T.x + ra.T.w * 0.5, y = ra.T.y + ra.T.h * 0.5 + 1.05 },
    }
end
M._tutorial_anchor = tutorial_anchor

function M._install_tutorial_hooks()
    if type(_G.tutorial_info) == "function" and not _G._banana_tutorial_wrapped then
        _G._banana_tutorial_wrapped = true
        local orig_tutorial_info = _G.tutorial_info
        _G.tutorial_info = function(args)
            if cfg.enabled and args and _G.G then
                local a = tutorial_anchor(_G.G)
                if a then args.attach = a.attach; args.pos = a.pos end
            end
            return orig_tutorial_info(args)
        end
    end
    -- Stock fires the shop tutorial part only when G.shop.VT.y < 5 (top-screen shop on
    -- the stock layout); in dual layout the shop lives on the bottom screen, so the
    -- part would never fire. Fire it under the same conditions minus the layout check.
    if _G.G and _G.G.FUNCS and type(_G.G.FUNCS.tutorial_controller) == "function"
        and not _G.G.FUNCS._banana_tutctl_wrapped then
        _G.G.FUNCS._banana_tutctl_wrapped = true
        local orig_ctl = _G.G.FUNCS.tutorial_controller
        _G.G.FUNCS.tutorial_controller = function()
            orig_ctl()
            local G = _G.G
            if cfg.enabled and G and not G.F_SKIP_TUTORIAL and G.SETTINGS and not G.SETTINGS.paused
                and not G.SETTINGS.tutorial_complete and G.STATE == G.STATES.SHOP and G.shop
                and G.SETTINGS.tutorial_progress
                and not G.SETTINGS.tutorial_progress.completed_parts['shop_1']
                and not G.OVERLAY_TUTORIAL then
                -- Stock's VT.y < 5 gate also waits out the shop ease-in, during which the
                -- shop cards are emplaced (game.lua update_shop). Firing before cards[2]
                -- exists bakes nil into s_2's static highlight table (state_events.lua);
                -- the card then never gets its focused draw and stays unfocusable.
                if G.shop_jokers and G.shop_jokers.cards and G.shop_jokers.cards[2] then
                    G.SETTINGS.tutorial_progress.section = 'shop'
                    G.FUNCS.tutorial_part('shop_1')
                    G.SETTINGS.tutorial_progress.completed_parts['shop_1'] = true
                    G.SETTINGS.tutorial_progress.forced_voucher = nil
                    if G.save_progress then G:save_progress() end
                end
            end
        end
    end
    if _G.Card_Character and type(_G.Card_Character.add_speech_bubble) == "function"
        and not _G.Card_Character._banana_speech_wrapped then
        _G.Card_Character._banana_speech_wrapped = true
        local orig_bubble = _G.Card_Character.add_speech_bubble
        _G.Card_Character.add_speech_bubble = function(self, ...)
            local res = orig_bubble(self, ...)
            if cfg.enabled and self.children and self.children.speech_bubble then
                self.children.speech_bubble:set_alignment({ lr_clamp = true })
            end
            return res
        end
    end
end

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

    -- Balatro culls registry clicks (button shortcuts) and gamepad focus to G.ROOM.T.h (11.5 tiles): on the
    -- stacked surface every bottom-screen button sits below that, so A/B shortcuts and the D-pad could not reach
    -- them. Lift ROOM.T.h to the full surface for these two calls only.
    for _, name in ipairs({ "process_registry", "is_node_focusable" }) do
        local orig = Controller[name]
        if type(orig) == "function" then
            Controller[name] = function(self, ...)
                return M.with_tall_room(orig, self, ...)
            end
        end
    end

    -- Start skips the current tutorial section (original PortMaster behaviour;
    -- stock has no controller binding that activates the tutorial Skip button).
    if type(Controller.button_press_update) == "function" then
        local orig_press = Controller.button_press_update
        Controller.button_press_update = function(self, button, dt)
            local G = _G.G
            if cfg.enabled and button == 'start' and not self.locks.frame and not self.frame_buttonpress and G and G.OVERLAY_TUTORIAL
                and G.FUNCS and type(G.FUNCS.skip_tutorial_section) == "function" then
                self.frame_buttonpress = true
                G.FUNCS.skip_tutorial_section()
                return
            end
            return orig_press(self, button, dt)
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

-- Zero-allocation scratch rect for enlarged card hitboxes
local scaled_ct = { x = 0, y = 0, w = 0, h = 0, r = 0 }

-- Hook Card:collides_with_point so enlarged cards (hand 1.5x, Jokers 1.45x, consumables 1.2x,
-- shop 1.24x, packs 1.6x, collection grids) have touch/cursor hitboxes matching their drawn bounds.
function M._install_card_hitbox_hook(CardClass)
    if not CardClass or CardClass._banana_hitbox_hooked then return end
    local orig = CardClass.collides_with_point
    if type(orig) ~= "function" then return end
    CardClass._banana_hitbox_hooked = true
    CardClass.collides_with_point = function(self, point)
        if cfg.enabled and self.VT then
            local s = self.VT.scale
            if s and s > 1.01 then
                local T = self.CT or self.T
                if T and T.w and T.h then
                    local sw = T.w * s
                    local sh = T.h * s
                    scaled_ct.x = T.x + (T.w - sw) * 0.5
                    scaled_ct.y = T.y + (T.h - sh) * 0.5
                    scaled_ct.w = sw
                    scaled_ct.h = sh
                    scaled_ct.r = T.r or 0
                    local saved = self.CT
                    self.CT = scaled_ct
                    local hit = orig(self, point)
                    self.CT = saved
                    return hit
                end
            end
        end
        return orig(self, point)
    end
end

-- Build a balanced 2-row handheld main menu for the bottom touchscreen using Balatro's native buttons.
local function build_handheld_main_menu(G)
    local loc = _G.localize or function(k) return k end
    local btn = _G.UIBox_button
    local lang_sprite = nil
    if not G.F_ENGLISH_ONLY and _G.Sprite and G.ASSET_ATLAS and G.ASSET_ATLAS["icons"] then
        lang_sprite = _G.Sprite(0, 0, 0.78, 0.78, G.ASSET_ATLAS["icons"], { x = 2, y = 0 })
        if lang_sprite.states and lang_sprite.states.drag then lang_sprite.states.drag.can = false end
    end

    local row2_nodes = {
        btn({
            button = "options",
            colour = G.C.ORANGE,
            minw = 4.9,
            minh = 1.65,
            label = { loc("b_options_cap") },
            scale = 0.64,
            col = true,
        }),
    }
    if G.F_QUIT_BUTTON then
        row2_nodes[#row2_nodes + 1] = { n = G.UIT.C, config = { align = "cm", minw = 0.22 }, nodes = {} }
        row2_nodes[#row2_nodes + 1] = btn({
            button = "quit",
            colour = G.C.RED,
            minw = 4.9,
            minh = 1.65,
            label = { loc("b_quit_cap") },
            scale = 0.64,
            col = true,
        })
    end
    if not G.F_ENGLISH_ONLY then
        row2_nodes[#row2_nodes + 1] = { n = G.UIT.C, config = { align = "cm", minw = 0.22 }, nodes = {} }
        row2_nodes[#row2_nodes + 1] = {
            n = G.UIT.C,
            config = {
                align = "cm",
                padding = 0.16,
                minw = 4.9,
                minh = 1.65,
                r = 0.1,
                hover = true,
                colour = _G.mix_colours and _G.mix_colours(G.C.WHITE, G.C.GREY, 0.2) or G.C.GREY,
                button = "language_selection",
                shadow = true,
            },
            nodes = {
                lang_sprite and { n = G.UIT.O, config = { object = lang_sprite } } or nil,
                lang_sprite and { n = G.UIT.B, config = { w = 0.12, h = 0.1 } } or nil,
                {
                    n = G.UIT.T,
                    config = {
                        text = (G.LANG and G.LANG.label) or "English",
                        scale = 0.54,
                        colour = G.C.UI.TEXT_LIGHT,
                        shadow = true,
                    },
                },
            },
        }
    end

    return {
        n = G.UIT.ROOT,
        config = { align = "cm", colour = G.C.CLEAR },
        nodes = {
            {
                n = G.UIT.C,
                config = { align = "cm", padding = 0.24, r = 0.14, emboss = 0.1, colour = G.C.L_BLACK, mid = true },
                nodes = {
                    {
                        n = G.UIT.R,
                        config = { align = "cm", padding = 0.14 },
                        nodes = {
                            btn({
                                id = "main_menu_play",
                                button = (G.SETTINGS and not G.SETTINGS.tutorial_complete) and "start_run" or "setup_run",
                                colour = G.C.BLUE,
                                minw = 7.6,
                                minh = 2.35,
                                label = { loc("b_play_cap") },
                                scale = 1.05,
                                col = true,
                                focus_args = { snap_to = true },
                            }),
                            { n = G.UIT.C, config = { align = "cm", minw = 0.26 }, nodes = {} },
                            btn({
                                id = "collection_button",
                                button = "your_collection",
                                colour = G.C.PALE_GREEN,
                                minw = 7.6,
                                minh = 2.35,
                                label = { loc("b_collection_cap") },
                                scale = 0.82,
                                col = true,
                            }),
                        },
                    },
                    { n = G.UIT.R, config = { align = "cm", padding = 0.14 }, nodes = row2_nodes },
                },
            },
        },
    }
end

-- Install runtime hooks (called after love.load when mode == "dual")
function M.install_hooks()
    if not cfg.enabled or hooks_installed then return end
    hooks_installed = true

    -- 0. Eliminate vanilla's 30-tile lower-screen tail on vertical dynamic containers
    --    (Shop, Blind Select, Round Eval, Booster Pack banners) so panels end cleanly with rounded borders.
    if type(_G.UIBox_dyn_container) == "function" and not _G._banana_dyn_wrapped then
        _G._banana_dyn_wrapped = true
        local orig_dyn = _G.UIBox_dyn_container
        _G.UIBox_dyn_container = function(inner_table, horizontal, colour_override, background_override, flipped, padding)
            local def = orig_dyn(inner_table, horizontal, colour_override, background_override, flipped, padding)
            if cfg.enabled and not horizontal and def and def.nodes and def.nodes[1] and def.nodes[1].nodes
                and def.nodes[1].nodes[1] and def.nodes[1].nodes[1].config then
                local inner_cfg = def.nodes[1].nodes[1].config
                if inner_cfg.minh and inner_cfg.minh >= 20 then
                    inner_cfg.minh = 0
                    if not inner_cfg.padding or inner_cfg.padding < 0.12 then
                        inner_cfg.padding = 0.12
                    end
                end
            end
            return def
        end
    end

    -- 0b. Main Menu & Profile Button redesigned for the bottom touchscreen
    if type(_G.create_UIBox_main_menu_buttons) == "function" and not _G._banana_main_menu_wrapped then
        _G._banana_main_menu_wrapped = true
        local orig_menu = _G.create_UIBox_main_menu_buttons
        _G.create_UIBox_main_menu_buttons = function(...)
            if cfg.enabled and _G.G and _G.UIBox_button then
                return build_handheld_main_menu(_G.G)
            end
            return orig_menu(...)
        end
    end
    if type(_G.create_UIBox_profile_button) == "function" and not _G._banana_profile_btn_wrapped then
        _G._banana_profile_btn_wrapped = true
        local orig_prof_btn = _G.create_UIBox_profile_button
        _G.create_UIBox_profile_button = function(...)
            return call_scaled_def(orig_prof_btn, L.menu_profile_k, ...)
        end
    end

    -- 0c. Blind Select: trim each card's inner minh from 10 to 7.8 and scale uniformly for the bottom screen
    if type(_G.create_UIBox_blind_choice) == "function" and not _G._banana_blind_choice_wrapped then
        _G._banana_blind_choice_wrapped = true
        local orig_bc = _G.create_UIBox_blind_choice
        _G.create_UIBox_blind_choice = function(btype, run_info, ...)
            if cfg.enabled and not run_info then
                local def = orig_bc(btype, run_info, ...)
                if def and def.config and type(def.config.minh) == "number" and def.config.minh >= 9 then
                    def.config.minh = 7.8
                end
                scale_def(def, L.blind_k)
                return def
            end
            return orig_bc(btype, run_info, ...)
        end
    end

    -- 0d. Shop: scale shop card areas and buttons cleanly to fill the bottom touchscreen
    if _G.G and _G.G.UIDEF and type(_G.G.UIDEF.shop) == "function" and not _G.G.UIDEF._banana_shop_wrapped then
        _G.G.UIDEF._banana_shop_wrapped = true
        local orig_shop = _G.G.UIDEF.shop
        _G.G.UIDEF.shop = function(...)
            if not cfg.enabled then return orig_shop(...) end
            local G = _G.G
            local cw, ch = G.CARD_W, G.CARD_H
            G.CARD_W, G.CARD_H = cw * L.shop_k, ch * L.shop_k
            local ok, res = pcall(orig_shop, ...)
            G.CARD_W, G.CARD_H = cw, ch
            if not ok then error(res, 0) end
            if G.shop_jokers then G.shop_jokers._banana_k = L.shop_k end
            if G.shop_vouchers then G.shop_vouchers._banana_k = L.shop_k end
            if G.shop_booster then G.shop_booster._banana_k = L.shop_k end
            if type(res) == "table" then scale_def(res, L.shop_k) end
            return res
        end
    end

    -- 0e. Overlays & menus: scale to fill the bottom touchscreen comfortably without clipping
    local global_overlays = {
        create_UIBox_options = L.options_k,
        create_UIBox_settings = L.settings_k,
        create_UIBox_your_collection = L.collection_k,
        create_UIBox_game_over = L.game_over_k,
        create_UIBox_current_hands = L.run_info_k,
    }
    for name, k in pairs(global_overlays) do
        local orig = _G[name]
        if type(orig) == "function" then
            _G[name] = function(...)
                return call_scaled_def(orig, k, ...)
            end
        end
    end
    if _G.G and _G.G.UIDEF then
        local uidef_overlays = {
            profile_select = L.profile_k,
            profile_option = L.profile_k,
            settings_tab = L.settings_k,
            run_setup = L.run_setup_k,
            run_setup_option = L.run_setup_k,
            run_info = L.run_info_k,
            current_blinds = L.run_info_k,
            used_vouchers = L.run_info_k,
            current_stake = L.run_info_k,
        }
        for name, k in pairs(uidef_overlays) do
            local orig = _G.G.UIDEF[name]
            if type(orig) == "function" then
                _G.G.UIDEF[name] = function(...)
                    return call_scaled_def(orig, k, ...)
                end
            end
        end
    end

    -- 0f. Collection card grids: scale CardAreas and cards together so cards fill the grid crisply
    for _, name in ipairs({
        "create_UIBox_your_collection_jokers",
        "create_UIBox_your_collection_tarots",
        "create_UIBox_your_collection_planets",
        "create_UIBox_your_collection_spectrals",
        "create_UIBox_your_collection_boosters",
        "create_UIBox_your_collection_vouchers",
        "create_UIBox_your_collection_decks",
    }) do
        local orig = _G[name]
        if type(orig) == "function" then
            _G[name] = function(...)
                if not cfg.enabled then return orig(...) end
                local G = _G.G
                local k = L.collection_cards_k
                local cw, ch = G.CARD_W, G.CARD_H
                G.CARD_W, G.CARD_H = cw * k, ch * k
                local ok, res = pcall(orig, ...)
                G.CARD_W, G.CARD_H = cw, ch
                if not ok then error(res, 0) end
                if G.your_collection then
                    for i = 1, #G.your_collection do
                        if G.your_collection[i] then G.your_collection[i]._banana_k = k end
                    end
                end
                if type(res) == "table" then scale_def(res, k) end
                return res
            end
        end
    end

    -- Booster pack choosers are built around G.CARD_W / G.CARD_H: building them with both scaled makes the pack
    -- area and its UIBox L.pack_k times larger, and sync_hand_card_scales draws the cards to fill it.
    for _, name in ipairs({ "create_UIBox_arcana_pack", "create_UIBox_spectral_pack", "create_UIBox_standard_pack",
        "create_UIBox_buffoon_pack", "create_UIBox_celestial_pack" }) do
        local orig = _G[name]
        if type(orig) == "function" then
            _G[name] = function(...)
                local G = _G.G
                local cw, ch = G.CARD_W, G.CARD_H
                G.CARD_W, G.CARD_H = cw * L.pack_k, ch * L.pack_k
                local ok, res = pcall(orig, ...)
                G.CARD_W, G.CARD_H = cw, ch
                if not ok then error(res, 0) end
                if G.pack_cards then G.pack_cards._banana_k = L.pack_k end
                return res
            end
        end
    end

    -- Enlarged card/Joker hitboxes matching drawn bounds + clean Card:highlight button placement
    if _G.Card then
        M._install_card_hitbox_hook(_G.Card)
        if type(_G.Card.highlight) == "function" and not _G.Card._banana_hl_wrapped then
            _G.Card._banana_hl_wrapped = true
            local orig_hl = _G.Card.highlight
            _G.Card.highlight = function(self, is_highlighted)
                local res = orig_hl(self, is_highlighted)
                local G = _G.G
                if cfg.enabled and G and self.children and self.children.use_button then
                    if self.area == G.jokers or self.area == G.consumeables then
                        -- Top-screen cards are operated via the bottom touch strip; hide the side badge that
                        -- clips behind adjacent enlarged cards on the top dashboard.
                        self.children.use_button:remove()
                        self.children.use_button = nil
                    elseif self.area == G.pack_cards and self.children.use_button.alignment then
                        -- Offset USE/SELECT below the enlarged pack card's drawn bottom edge.
                        local over = math.max(0, (self.T.scale or 1) - 1) * (self.T.h or 0) * 0.5
                        self.children.use_button.alignment.offset.y = 0.65 + over
                    end
                end
                return res
            end
        end
    end

    -- Booster packs emplace their cards only once G.pack_cards has eased above G.ROOM.T.h (card.lua, the event
    -- after open): with the pack area on the bottom screen that never happens and the pack soft-locks with no
    -- cards. Events run with ROOM.T.h lifted to the full surface.
    if _G.EventManager and type(_G.EventManager.update) == "function" and not _G.EventManager._banana_tall then
        _G.EventManager._banana_tall = true
        local orig_ev = _G.EventManager.update
        _G.EventManager.update = function(self, ...)
            return M.with_tall_room(orig_ev, self, ...)
        end
    end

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

    -- 4. Hook Card:align_h_popup(): Jokers (top row) open their description downwards, consumables (bottom row of
    --    the top screen) and hand cards upwards, so none crosses the hinge. These cards are drawn larger than their
    --    T box (T.scale above 1), so the popup is moved out by the overhang or it covers the card's edge.
    if _G.Card and type(_G.Card.align_h_popup) == "function" then
        local orig_align_popup = _G.Card.align_h_popup
        _G.Card.align_h_popup = function(self)
            local res = orig_align_popup(self)
            local G = _G.G
            if res and G and self.area then
                local dir
                if self.area == G.jokers then
                    dir = "bm"
                elseif self.area == G.consumeables or self.area == G.hand then
                    dir = "tm"
                end
                if dir then
                    res.type = dir
                    res.offset = res.offset or { x = 0, y = 0 }
                    res.offset.x = 0
                    local over = math.max(0, (self.T.scale or 1) - 1) * self.T.h * 0.5
                    if dir == "bm" then
                        res.offset.y = math.max(res.offset.y or 0, 0.12) + over
                    else
                        res.offset.y = math.min(res.offset.y or 0, -0.08) - over
                    end
                end
            end
            return res
        end
    end

    -- 5. Count presses and note SDL's touch-synthesised mouse events (so the raw touch poll doesn't press twice)
    if love and type(love.mousepressed) == "function" then
        local orig_mp = love.mousepressed
        love.mousepressed = function(x, y, button, touch)
            if button == 1 then
                touch_state.total_presses = touch_state.total_presses + 1
                if touch then touch_state.mouse_touch_seen = true end
            end
            return orig_mp(x, y, button, touch)
        end
    end

    -- 5b. Strip buttons, overlays on the touch screen, larger Play/Discard row
    if _G.G and _G.G.FUNCS then
        local G = _G.G
        G.FUNCS.banana_strip = function(e)
            local a = e and e.config and e.config.banana
            if a then M.bar_action(a.kind, a.card, a.idx) end
        end
        -- Options, Run Info, Collection, deck view, game over, new run: Balatro anchors overlays to
        -- G.ROOM_ATTACH (the top screen here); they want touch, so they open on the bottom screen.
        if type(G.FUNCS.overlay_menu) == "function" and not G.FUNCS._banana_overlay_wrapped then
            G.FUNCS._banana_overlay_wrapped = true
            local orig_overlay = G.FUNCS.overlay_menu
            G.FUNCS.overlay_menu = function(args)
                if cfg.enabled and args and _G.G.BANANA_BOTTOM_ATTACH then
                    args.config = args.config or {}
                    if not args.config.major or args.config.major == _G.G.ROOM_ATTACH then
                        args.config.major = _G.G.BANANA_BOTTOM_ATTACH
                    end
                end
                return orig_overlay(args)
            end
        end
    end
    if type(_G.create_UIBox_buttons) == "function" and not _G._banana_buttons_wrapped then
        _G._banana_buttons_wrapped = true
        local orig_buttons = _G.create_UIBox_buttons
        _G.create_UIBox_buttons = function(...)
            local def = orig_buttons(...)
            if cfg.enabled then scale_def(def, L.buttons_scale) end
            return def
        end
    end

    -- 5c. Tutorial: re-anchor Jimbo to the top screen (fh_4 soft-lock fix; cf. tutorial_anchor)
    M._install_tutorial_hooks()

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

        end
    end

    -- Apply positions immediately if already in a stage
    if _G.G then
        apply_screen_positions(_G.G)
    end
end

-- Splash-state Joker card spawns at ROOM centre, which is the hinge in dual
-- mode. Lift splash cards (once each, flagged) to top-panel centre.
local function lift_splash_cards(G)
    if G.STATE ~= G.STATES.SPLASH or not G.I or not G.I.CARD then return end
    local want_cy = geom.top_h_tiles * 0.5
    for _, card in ipairs(G.I.CARD) do
        -- vortex cards ease T.y from their spawn ring to ROOM centre on their
        -- own; lifting them would flatten the swirl onto one line. Only the
        -- hero splash card (no .vortex) gets lifted.
        if card.T and not card.vortex and not card._banana_splash_lifted then
            card._banana_splash_lifted = true
            card.T.y = want_cy - card.T.h * 0.5
            if card.VT then card.VT.y = card.T.y end
        end
    end
end

-- Per-frame update (zero allocations)
function M.on_update(dt)
    if not cfg.enabled then return end
    local G = _G.G
    if not G then return end
    lift_splash_cards(G)
    sync_state_uiboxes(G, dt)
    sync_hand_card_scales(G)
    clamp_popups_to_panel(G)
    poll_raw_touch(G)
end

return M
