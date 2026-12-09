-- Scripted visual tour for layout review (BANANA_TOUR=<output dir>).
--
-- Walks a seeded run through every major game state (menu, blind select, hand, scoring, cash out, shop,
-- booster packs, selected Joker / consumable, overlays, game over) and writes one PNG per state, so layout
-- changes can be judged on real rendered frames instead of guesses. Inert unless BANANA_TOUR is set; it never
-- runs on a normal launch.

local M = {}

local st = {
    enabled = false,
    dir = nil,
    step = 1,
    t = 0,        -- seconds since the current step started
    acted = false,
    waiting_shot = false,
    shots = 0,
    errors = 0,
}

local function log(msg)
    io.stderr:write("[tour] " .. tostring(msg) .. "\n")
end

local function G_() return _G.G end

local function in_state(name)
    local G = G_()
    return G and G.STATES and G.STATE == G.STATES[name] and G.STATE_COMPLETE ~= nil
end

local function add_card(area, set, key)
    local G = G_()
    local c = _G.create_card(set, area, nil, nil, nil, nil, key)
    c:add_to_deck()
    area:emplace(c)
    if G.GAME and set == "Joker" then c:set_edition(nil, true) end
    return c
end

local function open_pack(key)
    local G = G_()
    if not G.shop_booster then return end
    local card = G.shop_booster.cards[1]
    if card then
        card:set_ability(G.P_CENTERS[key])
    else
        -- the shop's two packs are used up by the earlier steps: stock another, as the shop does
        card = _G.Card(G.shop_booster.T.x, G.shop_booster.T.y, G.CARD_W * 1.27, G.CARD_H * 1.27, G.P_CARDS.empty,
            G.P_CENTERS[key], { bypass_discovery_center = true, bypass_discovery_ui = true })
        _G.create_shop_card_ui(card, "Booster", G.shop_booster)
        G.shop_booster:emplace(card)
    end
    G.GAME.dollars = math.max(G.GAME.dollars or 0, 50)
    G.FUNCS.use_card({ config = { ref_table = card } })
end

local function highlight_hand(n)
    local G = G_()
    if not G.hand or not G.hand.cards then return end
    G.hand:unhighlight_all()
    for i = 1, math.min(n, #G.hand.cards) do
        G.hand:add_to_highlighted(G.hand.cards[i], true)
    end
end

-- Each step: act (once), wait until cond() (if any, up to timeout), then delay seconds, then shot (if named).
local steps = {
    { cond = function() return in_state("SPLASH") or in_state("MENU") end, timeout = 20 },
    { act = function() if G_().STATE == G_().STATES.SPLASH then G_().FUNCS.go_to_menu() end end,
      cond = function() return in_state("MENU") end, delay = 3.5, shot = "01-main-menu" },
    { act = function() G_().FUNCS.profile_select({ config = {} }) end, delay = 1.5, shot = "01b-profile-select" },
    { act = function() G_().FUNCS.exit_overlay_menu(); G_().FUNCS.settings({ config = {} }) end, delay = 1.5, shot = "01c-settings" },
    { act = function() G_().FUNCS.exit_overlay_menu(); G_().FUNCS.your_collection({ config = {} }) end, delay = 1.5, shot = "01d-collection" },
    { act = function() G_().FUNCS.your_collection_jokers({ config = {} }) end, delay = 1.5, shot = "01e-collection-jokers" },
    { act = function() G_().FUNCS.exit_overlay_menu(); G_().FUNCS.setup_run({ config = {} }) end, delay = 1.5, shot = "01f-deck-select" },
    { act = function() G_().FUNCS.exit_overlay_menu(); G_().FUNCS.start_run(nil, { stake = 1, seed = "BANANA1" }) end,
      cond = function() return in_state("BLIND_SELECT") end, delay = 3.0, shot = "02-blind-select" },
    { act = function()
          local G = G_()
          G.GAME.dollars = 60
          G.FUNCS.select_blind({ config = { ref_table = G.P_BLINDS[G.GAME.round_resets.blind_choices[G.GAME.blind_on_deck]] } })
      end,
      cond = function() return in_state("SELECTING_HAND") end, delay = 2.5, shot = "03-hand" },
    { act = function() highlight_hand(5) end, delay = 1.2, shot = "04-hand-selected" },
    { act = function()
          local G = G_()
          G.GAME.blind.chips = 1
          G.FUNCS.play_cards_from_highlighted()
      end, delay = 1.6, shot = "05-scoring" },
    { cond = function() return in_state("ROUND_EVAL") end, timeout = 30, delay = 12.0, shot = "06-round-eval" },
    { act = function() G_().FUNCS.cash_out({ config = {} }) end,
      cond = function() return in_state("SHOP") end, delay = 2.5, shot = "07-shop" },
    { act = function()
          local G = G_()
          for _, k in ipairs({ "j_joker", "j_greedy_joker", "j_blueprint", "j_cavendish", "j_hanging_chad" }) do
              add_card(G.jokers, "Joker", k)
          end
          add_card(G.consumeables, "Tarot", "c_magician")
          add_card(G.consumeables, "Planet", "c_jupiter")
          G.GAME.dollars = 99
      end, delay = 2.0, shot = "08-shop-inventory" },
    { act = function() open_pack("p_arcana_normal_1") end,
      cond = function() return in_state("TAROT_PACK") end, timeout = 10, delay = 5.0, shot = "09-arcana-pack" },
    { act = function() G_().FUNCS.skip_booster() end,
      cond = function() return in_state("SHOP") end, timeout = 10, delay = 1.5 },
    { act = function() open_pack("p_buffoon_normal_1") end,
      cond = function() return in_state("BUFFOON_PACK") end, timeout = 10, delay = 5.0, shot = "10-buffoon-pack" },
    { act = function() G_().FUNCS.skip_booster() end,
      cond = function() return in_state("SHOP") end, timeout = 10, delay = 1.5 },
    { act = function() open_pack("p_standard_normal_1") end,
      cond = function() return in_state("STANDARD_PACK") end, timeout = 10, delay = 3.0, shot = "11-standard-pack" },
    { act = function() G_().FUNCS.skip_booster() end,
      cond = function() return in_state("SHOP") end, timeout = 10, delay = 1.5 },
    { act = function() G_().FUNCS.toggle_shop() end,
      cond = function() return in_state("BLIND_SELECT") end, delay = 3.0, shot = "12-blind-select-inventory" },
    { act = function()
          local G = G_()
          G.FUNCS.select_blind({ config = { ref_table = G.P_BLINDS[G.GAME.round_resets.blind_choices[G.GAME.blind_on_deck]] } })
      end,
      cond = function() return in_state("SELECTING_HAND") end, delay = 2.5, shot = "13-hand-inventory" },
    { act = function()
          local G = G_()
          G.jokers:add_to_highlighted(G.jokers.cards[3])
          G.jokers.cards[3]:hover()
      end, delay = 1.2, shot = "14-joker-selected" },
    { act = function()
          local G = G_()
          G.jokers:unhighlight_all()
          G.jokers.cards[3]:stop_hover()
          G.consumeables:add_to_highlighted(G.consumeables.cards[1])
          G.consumeables.cards[1]:hover()
      end, delay = 1.2, shot = "15-consumable-selected" },
    { act = function()
          local G = G_()
          G.consumeables.cards[1]:stop_hover()
          G.consumeables:unhighlight_all()
          G.hand.cards[1]:hover()
      end, delay = 1.0, shot = "16-hand-card-hover" },
    { act = function()
          G_().hand.cards[1]:stop_hover()
          G_().FUNCS.options()
      end, delay = 1.5, shot = "17-options" },
    { act = function() G_().FUNCS.exit_overlay_menu(); G_().FUNCS.run_info() end, delay = 1.5, shot = "18-run-info" },
    { act = function() G_().FUNCS.exit_overlay_menu(); G_().FUNCS.deck_info() end, delay = 1.5, shot = "19-deck-view" },
    { act = function()
          local G = G_()
          G.FUNCS.exit_overlay_menu()
          G.GAME.blind.chips = 1e300
          G.GAME.current_round.hands_left = 1
          highlight_hand(1)
          G.FUNCS.play_cards_from_highlighted()
      end,
      cond = function() return in_state("GAME_OVER") end, timeout = 40, delay = 3.5, shot = "20-game-over" },
    { act = function() love.event.quit(0) end, delay = 30 },
}

function M.init()
    local dir = os.getenv("BANANA_TOUR")
    if not dir or dir == "" then return end
    st.enabled = true
    st.dir = dir
    os.execute("mkdir -p '" .. dir:gsub("'", "") .. "'")
    log("writing shots to " .. dir)
    -- SDL's offscreen driver on a PC reports a 1024x768 desktop and Balatro's borderless mode snaps to it; the
    -- handheld's stacked surface reports 1024x1536. Size the window as the handheld would.
    local want_h = tonumber(os.getenv("BANANA_TOUR_H"))
    if want_h and love.graphics.getHeight() ~= want_h then
        love.window.updateMode(love.graphics.getWidth(), want_h, { fullscreen = false, resizable = false })
        love.resize(love.graphics.getWidth(), love.graphics.getHeight())
    end
    local G = G_()
    if G and G.SETTINGS then
        G.SETTINGS.tutorial_complete = true
        G.SETTINGS.tutorial_progress = nil
    end
    log("window " .. love.graphics.getWidth() .. "x" .. love.graphics.getHeight())
end

local function take_shot(name)
    st.waiting_shot = true
    local path = st.dir .. "/" .. name .. ".png"
    love.graphics.captureScreenshot(function(img)
        local ok, err = pcall(function()
            local data = img:encode("png")
            local f = assert(io.open(path, "wb"))
            f:write(data:getString())
            f:close()
        end)
        if ok then st.shots = st.shots + 1; log("shot " .. name) else log("shot failed " .. tostring(err)) end
        st.waiting_shot = false
    end)
end

local function advance()
    st.step = st.step + 1
    st.t = 0
    st.acted = false
    st.cond_t = nil
end

function M.on_update(dt)
    if not st.enabled or st.waiting_shot then return end
    local s = steps[st.step]
    if not s then return end
    st.t = st.t + (dt or 0)
    if not st.acted then
        st.acted = true
        if s.act then
            local ok, err = pcall(s.act)
            if not ok then st.errors = st.errors + 1; log("step " .. st.step .. " act error: " .. tostring(err)) end
        end
        return
    end
    if s.cond and not st.cond_t then
        local ok, res = pcall(s.cond)
        if ok and res then
            st.cond_t = st.t
        elseif st.t > (s.timeout or 15) then
            log("step " .. st.step .. " timed out waiting (" .. tostring(s.shot) .. ")")
            st.cond_t = st.t
        else
            return
        end
    end
    local since = st.t - (st.cond_t or 0)
    if since < (s.delay or 0) then return end
    if s.shot then take_shot(s.shot) end
    advance()
end

return M
