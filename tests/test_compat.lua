-- Unit & regression test suite for compat/banana/*
-- Runs on host LuaJIT AND under qemu-aarch64 with love-banana.

package.path = "./compat/?.lua;./compat/?/init.lua;" .. package.path

local passed, failed = 0, 0

local function assert_eq(actual, expected, label)
    if actual == expected then
        passed = passed + 1
    else
        failed = failed + 1
        io.stderr:write(string.format("FAIL [%s]: expected %s, got %s\n",
            label, tostring(expected), tostring(actual)))
    end
end

local function assert_true(cond, label)
    assert_eq(not not cond, true, label)
end

-- 1. Rumble safety tests
local rumble = require("banana.rumble")

rumble.reset_stats()
rumble.configure({ mode = "off" })
do
    local send, l, r = rumble.evaluate(0.8, 0.8, 0.1, 1.0)
    assert_eq(send, false, "rumble off suppresses call")
    assert_eq(l, 0, "rumble off returns 0 left")
    assert_eq(r, 0, "rumble off returns 0 right")
    local G = { SETTINGS = { rumble = 1 } }
    rumble.apply_game_flags(G)
    assert_eq(G.F_RUMBLE, nil, "rumble off keeps G.F_RUMBLE nil")
    assert_eq(G.SETTINGS.rumble, 0, "rumble off sets G.SETTINGS.rumble=0")
end

rumble.reset_stats()
rumble.configure({ mode = "safe", min_interval = 0.15, deadband = 0.05, max_magnitude = 0.8 })
do
    -- Simulate 60 Hz Balatro rumble storm over 0.30 seconds
    local sent_count = 0
    for frame = 0, 18 do
        local t = frame / 60.0
        local mag = 0.6 - frame * 0.01
        local send = rumble.evaluate(mag, mag, nil, t)
        if send then sent_count = sent_count + 1 end
    end
    assert_true(sent_count <= 3, "safe mode coalesces 60Hz storm to <=3 calls in 0.3s (got " .. sent_count .. ")")

    -- Stopping from active -> 0 must be allowed immediately even within min_interval
    local send_stop, sl, sr = rumble.evaluate(0.0, 0.0, nil, 0.31)
    assert_eq(send_stop, true, "safe mode allows immediate stop on active->0")
    assert_eq(sl, 0, "safe mode stop left=0")
    assert_eq(sr, 0, "safe mode stop right=0")

    -- Duplicate 0 -> 0 is suppressed
    local send_dup = rumble.evaluate(0.01, 0.01, nil, 0.50)
    assert_eq(send_dup, false, "safe mode suppresses deadband duplicate zero")
end

-- 2. Memory optimization tests
local memory = require("banana.memory")
memory.configure({ force_1x = true, disable_mipmaps_1x = true })
do
    local startup_seen_scale = nil
    local FakeGame = {}
    function FakeGame:set_globals()
        self.F_HTTP_SCORES = true
        self.F_CRASH_REPORTS = true
        self.SETTINGS = { GRAPHICS = { texture_scaling = 2, shadows = "On" } }
    end
    function FakeGame:load_settings()
        -- Simulate saved settings.jkr with texture_scaling = 2
        self.SETTINGS.GRAPHICS.texture_scaling = 2
    end
    function FakeGame:start_up()
        startup_seen_scale = self.SETTINGS.GRAPHICS.texture_scaling
    end

    memory.hook_game(FakeGame)
    local inst = setmetatable({}, { __index = FakeGame })
    inst:set_globals()
    assert_eq(inst.F_HTTP_SCORES, false, "memory disables F_HTTP_SCORES")
    assert_eq(inst.F_CRASH_REPORTS, false, "memory disables F_CRASH_REPORTS")
    assert_eq(inst.SETTINGS.GRAPHICS.shadows, "Off", "memory defaults shadows Off")

    inst:load_settings()
    assert_eq(inst.SETTINGS.GRAPHICS.texture_scaling, 1, "load_settings overrides saved 2x to 1x")

    inst:start_up()
    assert_eq(startup_seen_scale, 1, "start_up sees 1x BEFORE first atlas load")
end

-- 3. Display & dual-screen layout tests
local display = require("banana.display")
do
    display.configure({ mode = "single", panel_w = 1024, panel_h = 768 })
    local l = display.get_layout()
    assert_eq(l.total_w, 1024, "single layout width 1024")
    assert_eq(l.total_h, 768, "single layout height 768")
    assert_eq(l.bottom, nil, "single layout has no bottom viewport")

    local t = {}
    display.apply_conf(t)
    assert_eq(t.window.width, 1024, "conf width 1024")
    assert_eq(t.window.height, 768, "conf height 768")
    assert_eq(t.modules.physics, false, "conf disables unused physics")
    assert_eq(t.modules.video, false, "conf disables unused video")

    display.configure({ mode = "dual", panel_w = 1024, panel_h = 768 })
    local ld = display.get_layout()
    assert_eq(ld.total_w, 1024, "dual layout width 1024")
    assert_eq(ld.total_h, 1536, "dual layout height 1536")
    local scr_top, tx, ty = display.map_touch(500, 300)
    assert_eq(scr_top, "top", "dual touch maps y<768 to top")
    assert_eq(tx, 500, "dual touch top x")
    assert_eq(ty, 300, "dual touch top y")
    local scr_bot, bx, by = display.map_touch(512, 900)
    assert_eq(scr_bot, "bottom", "dual touch maps y>=768 to bottom")
    assert_eq(bx, 512, "dual touch bottom x")
    assert_eq(by, 132, "dual touch bottom local y = 900 - 768")
end

-- 4. Input board-awareness tests (RG DS Plus 1-stick vs RG DS 2-stick)
local input = require("banana.input")
do
    input.configure({ board = "rgds-plus" })
    assert_eq(input.should_ignore_axis("rightx", 0.9), true, "rgds-plus ignores floating rightx")
    assert_eq(input.should_ignore_axis("righty", -0.9), true, "rgds-plus ignores floating righty")
    assert_eq(input.should_ignore_axis("leftx", 0.8), false, "rgds-plus keeps active leftx")
    assert_eq(input.should_ignore_axis("leftx", 0.1), true, "rgds-plus applies deadzone to leftx")

    input.configure({ board = "rgds" })
    assert_eq(input.should_ignore_axis("rightx", 0.9), false, "original rgds preserves rightx")
    assert_eq(input.should_ignore_axis("righty", -0.9), false, "original rgds preserves righty")

    -- Nintendo layout & button_mapping lockstep tests
    input.configure({ board = "rgds-plus" })
    local icfg = input.get_config()
    assert_eq(icfg.swap_ab, true, "rgds-plus defaults swap_ab=true (Nintendo East=A confirm)")
    assert_eq(icfg.swap_xy, false, "rgds-plus defaults swap_xy=false (SDL positional X/Y)")
    assert_eq(icfg.console_glyphs, "Nintendo", "rgds-plus defaults console_glyphs=Nintendo")

    local sprite_pos = { x = 1, y = 0 }
    local fake_atlas = {}
    local fakeG = {
        button_mapping = {},
        ARGS = {},
        ASSET_ATLAS = { gamepad_ui = fake_atlas },
        I = { SPRITE = { { atlas = fake_atlas, sprite_pos = sprite_pos, set_sprite_pos = function() end } } },
        CONTROLLER = {
            GAMEPAD_CONSOLE = "Xbox",
            get_console_from_gamepad = function(self, name) return "Xbox" end,
        },
    }
    input.apply_game_flags(fakeG)
    assert_eq(fakeG.F_SWAP_AB_BUTTONS, true, "F_SWAP_AB_BUTTONS enabled on rgds-plus")
    assert_eq(fakeG.F_SWAP_AB_PIPS, true, "F_SWAP_AB_PIPS enabled on rgds-plus")
    assert_eq(fakeG.F_SWAP_XY_BUTTONS, false, "F_SWAP_XY_BUTTONS disabled on rgds-plus")
    assert_eq(fakeG.button_mapping.a, "b", "button_mapping maps SDL a (South/B) -> b (Cancel)")
    assert_eq(fakeG.button_mapping.b, "a", "button_mapping maps SDL b (East/A) -> a (Confirm)")
    assert_eq(fakeG.button_mapping.x, nil, "button_mapping preserves SDL x (West/Y) -> x (Play)")
    assert_eq(fakeG.button_mapping.y, nil, "button_mapping preserves SDL y (North/X) -> y (Discard)")
    assert_eq(fakeG.CONTROLLER.GAMEPAD_CONSOLE, "Nintendo", "GAMEPAD_CONSOLE forced to Nintendo")
    assert_eq(sprite_pos.y, 2, "existing gamepad_ui sprites refreshed to Nintendo row y=2")
    assert_eq(fakeG.CONTROLLER:get_console_from_gamepad("retrogame_joypad"), "Nintendo", "retrogame_joypad resolves to Nintendo")

    -- Optional override back to Xbox-style South=Confirm (prompts stay in lockstep)
    input.configure({ board = "rgds-plus", swap_ab = false })
    input.apply_game_flags(fakeG)
    assert_eq(fakeG.F_SWAP_AB_BUTTONS, false, "swap_ab=false clears F_SWAP_AB_BUTTONS")
    assert_eq(fakeG.F_SWAP_AB_PIPS, false, "swap_ab=false clears F_SWAP_AB_PIPS")
    assert_eq(fakeG.button_mapping.a, nil, "swap_ab=false clears button_mapping.a")
    assert_eq(fakeG.button_mapping.b, nil, "swap_ab=false clears button_mapping.b")
end

-- 5. Diagnostics JSON encoding check
local diag = require("banana.diag")
do
    local j = diag._encode_json_flat({ a = 1, b = "hi\"there", ok = true })
    assert_true(j:find('"a":1', 1, true) ~= nil, "json encodes number")
    assert_true(j:find('"ok":true', 1, true) ~= nil, "json encodes bool")
    assert_true(j:find('hi\\"there', 1, true) ~= nil, "json escapes quotes")
end

-- 6. Dual-screen Phase 2 integration tests
local dual = require("banana.dual")
do
    -- Single-screen fallback must keep dual disabled
    display.configure({ mode = "single", panel_w = 1024, panel_h = 768 })
    dual.configure({})
    assert_eq(dual.is_enabled(), false, "dual disabled in single-screen fallback")

    -- Enable dual-screen stacked 1024x1536
    display.configure({ mode = "dual", panel_w = 1024, panel_h = 768 })
    dual.configure({ half_res_bg = true, bypass_crt_when_off = true, hand_card_scale = 1.24 })
    assert_eq(dual.is_enabled(), true, "dual enabled in dual-screen mode")

    -- Mock Moveable & Balatro globals for resize, layout, hit-test, and bar tap tests
    local function make_node(x, y, w, h)
        return {
            T = { x = x or 0, y = y or 0, w = w or 1, h = h or 1, r = 0, scale = 0.95 },
            VT = { x = x or 0, y = y or 0, w = w or 1, h = h or 1, r = 0, scale = 0.95 },
            hard_set_VT = function(self) self.VT.x, self.VT.y = self.T.x, self.T.y end,
            recalculate = function(self) self._recalc = true end,
            set_alignment = function(self, a) self.alignment = a end,
        }
    end
    local function make_area(w, h)
        local a = make_node(0, 0, w, h)
        a.cards = {}
        a.highlighted = {}
        a.unhighlight_all = function(self)
            for _, c in ipairs(self.cards) do c.highlighted = false end
            self.highlighted = {}
        end
        a.add_to_highlighted = function(self, c)
            c.highlighted = true
            self.highlighted = { c }
        end
        a.remove_from_highlighted = function(self, c)
            c.highlighted = false
            self.highlighted = {}
        end
        return a
    end

    _G.Moveable = function(x, y, w, h) return make_node(x, y, w, h) end
    local sold_card, used_card, run_info_called, options_called = nil, nil, false, false
    local j1 = { ability = { name = "Joker" }, sell_cost = 2, T = { scale = 0.95 } }
    local j2 = { ability = { name = "Blueprint" }, sell_cost = 5, T = { scale = 0.95 } }
    local c1 = {
        ability = { name = "The Fool" },
        sell_cost = 1,
        T = { scale = 0.95 },
        can_use_consumeable = function() return true end,
    }
    local h1 = { T = { scale = 0.95 } }
    local p1 = { T = { scale = 1.24 } }

    _G.G = {
        TILESIZE = 20,
        TILESCALE = 3.65,
        TILE_W = 20,
        TILE_H = 11.5,
        ROOM_PADDING_W = 1,
        ROOM_PADDING_H = 0.7,
        CARD_W = 2.0488,
        CARD_H = 2.7512,
        STAGES = { MAIN_MENU = 1, RUN = 2 },
        STAGE = 2,
        STATES = {
            SELECTING_HAND = 1, DRAW_TO_HAND = 2, HAND_PLAYED = 3, PLAY_TAROT = 4,
            SHOP = 5, BLIND_SELECT = 6, ROUND_EVAL = 7,
            TAROT_PACK = 8, SPECTRAL_PACK = 9, PLANET_PACK = 10,
            STANDARD_PACK = 11, BUFFOON_PACK = 12, SMODS_BOOSTER_OPENED = 13,
        },
        STATE = 1,
        window_prev = { w = 1606, h = 941.7, orig_scale = 3.65, orig_ratio = 1606 / 941.7 },
        ROOM = make_node(1, 0.7, 20, 11.5),
        ROOM_ATTACH = make_node(0, 0, 20, 11.5),
        jokers = make_area(10.04, 2.61),
        consumeables = make_area(4.71, 2.61),
        play = make_area(10.86, 2.61),
        hand = make_area(12.29, 2.61),
        deck = make_area(2.25, 2.61),
        discard = make_area(2.05, 2.75),
        shop = make_node(0, 0, 14, 8),
        blind_select = make_node(0, 0, 14, 8),
        OVERLAY_MENU = nil,
        I = { POPUP = {} },
        FUNCS = {
            sell_card = function(e) sold_card = e.config.ref_table end,
            use_card = function(e) used_card = e.config.ref_table end,
            run_info = function() run_info_called = true end,
            options = function() options_called = true end,
        },
    }
    _G.G.jokers.cards = { j1, j2 }
    _G.G.consumeables.cards = { c1 }
    _G.G.hand.cards = { h1 }
    _G.G.play.cards = { p1 }
    _G.G.shop.alignment = { major = _G.G.hand, type = "tmi", offset = { x = 0, y = -5.3 } }
    _G.G.blind_select.alignment = { major = _G.G.hand, type = "bmi", offset = { x = 0, y = -15 } }

    -- Test resize at 1024x1536 (no portrait clamp)
    dual.on_resize(1024, 1536)
    local geom = dual.get_geometry()
    assert_eq(geom.total_w_px, 1024, "dual resize total_w=1024")
    assert_eq(geom.total_h_px, 1536, "dual resize total_h=1536 (not clamped to 1024)")
    assert_true(geom.top_h_tiles > 16.0 and geom.top_h_tiles < 17.0, "top panel height ~16.5 tiles")
    assert_true(_G.G.BANANA_BOTTOM_ATTACH ~= nil, "BANANA_BOTTOM_ATTACH created")
    assert_true(_G.G.BANANA_BOTTOM_ATTACH.T.y > geom.bot_y_tiles, "BANANA_BOTTOM_ATTACH inside bottom screen")

    -- Test Controller bounds cull lifted to full dual height
    local seen_tile_h = nil
    local FakeController = {
        get_cursor_collision = function(self, pt)
            seen_tile_h = _G.G.TILE_H
            return pt.y <= _G.G.TILE_H
        end,
    }
    dual.hook_controller(FakeController)
    assert_eq(FakeController:get_cursor_collision({ x = 10, y = 25 }), true, "bottom-screen cursor passes collision bounds")
    assert_true(seen_tile_h > 32.0, "G.TILE_H expanded to ~33 tiles during collision check")
    assert_eq(_G.G.TILE_H, 11.5, "G.TILE_H restored after collision check")

    -- Test install_hooks + set_screen_positions + on_update
    _G.set_screen_positions = function() end
    dual.install_hooks()
    _G.set_screen_positions()
    assert_true(_G.G.jokers.T.y < geom.top_h_tiles, "jokers placed on top screen")
    assert_true(_G.G.consumeables.T.y < geom.top_h_tiles, "consumeables placed on top screen")
    assert_true(_G.G.play.T.y < geom.top_h_tiles, "play area placed on top screen")
    assert_true(_G.G.hand.T.y > geom.bot_y_tiles, "hand placed on bottom screen")
    assert_eq(_G.G.hand.T.w, 16.2, "hand widened to 16.2 tiles on bottom screen")
    assert_true(_G.G.deck.T.y > geom.bot_y_tiles, "deck placed on bottom screen")

    -- Test popup hinge clamping & enlarged hand card scales & state UIBoxes
    local top_pop = make_node(5, 13.5, 4, 4.0) -- crosses hinge at 16.5
    local bot_pop = make_node(5, 17.0, 4, 3.0) -- overlaps bar strip
    _G.G.I.POPUP = { top_pop, bot_pop }
    dual.on_update(0.016)
    assert_eq(h1.T.scale, 1.24, "hand card enlarged to 1.24x in SELECTING_HAND")
    assert_eq(p1.T.scale, 0.95, "play card restored to 0.95x on top screen")
    assert_eq(_G.G.shop.alignment.major, _G.G.BANANA_BOTTOM_ATTACH, "shop anchored to bottom screen")
    assert_eq(_G.G.blind_select.alignment.major, _G.G.BANANA_BOTTOM_ATTACH, "blind_select anchored to bottom screen")
    assert_true(top_pop.T.y + top_pop.T.h < geom.top_h_tiles, "top popup clamped above hinge")
    assert_true(bot_pop.T.y > geom.top_h_tiles + 1.5, "bottom popup clamped below contextual bar")

    -- Test contextual top-card bar: quick RUN INFO tap, Joker select, reorder, sell, Consumable use
    assert_eq(dual.handle_bar_tap(860, 800), true, "bar consumes RUN INFO tap")
    assert_eq(run_info_called, true, "RUN INFO callback triggered from bar")
    assert_eq(dual.handle_bar_tap(950, 800), true, "bar consumes OPTIONS tap")
    assert_eq(options_called, true, "OPTIONS callback triggered from bar")

    -- Select Joker 1 (leftmost pill)
    assert_eq(dual.handle_bar_tap(45, 800), true, "select Joker 1 pill")
    assert_eq(j1.highlighted, true, "Joker 1 highlighted on top screen")
    -- Reorder Joker 1 right (>) -> now at index 2 (button spans 802..848)
    assert_eq(dual.handle_bar_tap(825, 800), true, "tap move-right on Joker 1")
    assert_eq(_G.G.jokers.cards[2], j1, "Joker 1 reordered to slot 2")
    -- Sell Joker 1 (button spans 854..952)
    assert_eq(dual.handle_bar_tap(900, 800), true, "tap SELL on Joker 1")
    assert_eq(sold_card, j1, "G.FUNCS.sell_card called with Joker 1")

    -- Select Consumable 1 and tap USE (button spans 762..848)
    assert_eq(dual.handle_bar_tap(220, 800), true, "select Consumable 1 pill")
    assert_eq(c1.highlighted, true, "Consumable 1 highlighted on top screen")
    assert_eq(dual.handle_bar_tap(805, 800), true, "tap USE on Consumable 1")
    assert_eq(used_card, c1, "G.FUNCS.use_card called with Consumable 1")

    -- Restore globals cleanly
    _G.G = nil
    _G.Moveable = nil
    _G.set_screen_positions = nil
end

print(string.format("compat unit tests: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
