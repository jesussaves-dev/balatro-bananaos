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

    -- Quit chord: SELECT+START must be HELD for quit_chord_hold before it
    -- fires, exactly once per hold (regression: previously instant on press).
    -- Driven through the real gamepad hooks installed by install_hooks.
    input.configure({ board = "rgds-plus" })
    local quits = 0
    local saved_love = _G.love
    _G.love = {
        event = { quit = function() quits = quits + 1 end },
        gamepadpressed = function() end,
        gamepadreleased = function() end,
        focus = function() end,
    }
    input.install_hooks()
    _G.love.gamepadpressed(nil, "back")
    _G.love.gamepadpressed(nil, "start")
    input.on_update(0.4)
    assert_eq(quits, 0, "quit chord does not fire at 0.4s of 0.8s hold")
    input.on_update(0.4)
    assert_eq(quits, 1, "quit chord fires once at full 0.8s hold")
    input.on_update(0.4)
    assert_eq(quits, 1, "quit chord does not re-fire while still held")
    _G.love.gamepadreleased(nil, "start")
    _G.love.gamepadpressed(nil, "start")
    input.on_update(0.8)
    assert_eq(quits, 2, "quit chord re-arms after release and fires again")
    _G.love.gamepadreleased(nil, "back")
    _G.love.gamepadreleased(nil, "start")
    input.on_update(0.016)
    _G.love = saved_love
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
    dual.configure({ half_res_bg = true, bypass_crt_when_off = true, hand_card_scale = 1.5 })
    assert_eq(dual.is_enabled(), true, "dual enabled in dual-screen mode")

    -- Mock Moveable & Balatro globals for resize, layout, hit-test, and bar tap tests
    local function make_node(x, y, w, h)
        return {
            T = { x = x or 0, y = y or 0, w = w or 1, h = h or 1, r = 0, scale = 0.95 },
            VT = { x = x or 0, y = y or 0, w = w or 1, h = h or 1, r = 0, scale = 0.95 },
            role = {},
            hard_set_VT = function(self) self.VT.x, self.VT.y = self.T.x, self.T.y end,
            recalculate = function(self) self._recalc = true end,
            -- like Moveable:set_alignment: only role.major moves a box
            set_alignment = function(self, a)
                self.alignment = self.alignment or { offset = { x = 0, y = 0 } }
                self.alignment.type = a.type or self.alignment.type
                self.alignment.bond = a.bond or self.alignment.bond
                if a.offset then self.alignment.offset = a.offset end
                if a.major then self.role.major = a.major end
            end,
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
    local p1 = { T = { scale = 1.5 } }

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
            SPLASH = 14, MENU = 15, GAME_OVER = 16,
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
        round_eval = make_node(0, 0, 14, 8),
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
    _G.G.shop.role.major = _G.G.hand
    _G.G.blind_select.alignment = { major = _G.G.hand, type = "bmi", offset = { x = 0, y = -15 } }
    _G.G.blind_select.role.major = _G.G.hand
    _G.G.round_eval.alignment = { major = _G.G.hand, type = "bm", offset = { x = 0, y = 19 } }
    _G.G.round_eval.role.major = _G.G.hand
    _G.G.jokers.config = { card_limit = 5 }
    _G.G.consumeables.config = { card_limit = 2 }

    -- Test resize at 1024x1536 (no portrait clamp)
    dual.on_resize(1024, 1536)
    local geom = dual.get_geometry()
    assert_eq(geom.total_w_px, 1024, "dual resize total_w=1024")
    assert_eq(geom.total_h_px, 1536, "dual resize total_h=1536 (not clamped to 1024)")
    assert_true(geom.top_h_tiles > 16.0 and geom.top_h_tiles < 17.0, "top panel height ~16.5 tiles")
    assert_true(geom.strip_h_tiles >= 0.72 and geom.strip_h_tiles < 0.74, "strip height ~0.72 tiles at 1024px (34px floor ≈ 0.73)")

    -- RG DS size (640x960): px_per_tile ≈ 29, so the 34px physical floor must
    -- raise the strip well above the Plus-tuned 0.72 tiles (~21px otherwise).
    dual.on_resize(640, 960)
    local geom_small = dual.get_geometry()
    assert_true(geom_small.px_per_tile > 28 and geom_small.px_per_tile < 31, "640px width gives ~29px/tile")
    assert_true(geom_small.strip_h_tiles * geom_small.px_per_tile >= 34, "strip >= 34px tall at RG DS size")
    assert_true(geom_small.strip_h_tiles > 1.0, "strip taller than 0.72 tiles at RG DS size")
    dual.on_resize(1024, 1536)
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

    -- Booster packs: events run with G.ROOM.T.h lifted (card.lua emplaces pack cards only above ROOM.T.h)
    local seen_room_h = nil
    _G.EventManager = { update = function(self) seen_room_h = _G.G.ROOM.T.h end }
    local seen_focus_h = nil
    FakeController.is_node_focusable = function(self, node) seen_focus_h = _G.G.ROOM.T.h; return node.T.y < _G.G.ROOM.T.h + 3 end
    FakeController._banana_dual_hooked = nil
    dual.hook_controller(FakeController)
    assert_eq(FakeController:is_node_focusable({ T = { y = 25 } }), true, "gamepad focus reaches bottom-screen buttons")
    assert_true(seen_focus_h > 32.0 and _G.G.ROOM.T.h == 11.5, "ROOM.T.h lifted for focus and restored")

    -- Tutorial fh_4 soft-lock regression: stock attaches Jimbo to G.hand (bottom
    -- screen, off the left edge in dual layout); tutorial_info must re-anchor
    -- Jimbo and his Next button to the top screen so the button stays reachable.
    local captured_args = nil
    _G.tutorial_info = function(args) captured_args = args; return args end
    dual._install_tutorial_hooks()
    _G.tutorial_info({ attach = { major = "orig" } })
    assert_true(captured_args.attach.major == _G.G.ROOM_ATTACH, "tutorial re-anchored to top-screen ROOM_ATTACH")
    assert_eq(captured_args.attach.type, "cm", "tutorial anchor centred on top screen")
    assert_eq(captured_args.pos.x, _G.G.TILE_W * 0.5, "tutorial pos horizontally centred")
    assert_true(captured_args.pos.y < geom.top_h_tiles, "tutorial pos inside top panel")
    assert_true(captured_args.pos.x - 1.5 >= 0 and captured_args.pos.x + 1.5 <= _G.G.TILE_W,
        "Jimbo Next button (half-width 1.5) fully on-screen after re-anchor")
    assert_eq(dual._tutorial_anchor(nil), nil, "tutorial anchor nil-safe without ROOM_ATTACH")
    -- Speech bubble clamped horizontally so it cannot slide off-screen
    local bubble_clamped = false
    _G.Card_Character = {
        add_speech_bubble = function(self, ...)
            self.children = { speech_bubble = { set_alignment = function(s, a) bubble_clamped = (a.lr_clamp == true) end } }
            return "ok"
        end,
    }
    dual._install_tutorial_hooks()
    assert_eq(_G.Card_Character:add_speech_bubble(), "ok", "speech bubble wrapper propagates return value")
    assert_true(bubble_clamped, "speech bubble lr_clamped in dual tutorial")

    -- Start-to-skip: Start during OVERLAY_TUTORIAL skips the section (original
    -- PortMaster behaviour); outside the tutorial the stock handler runs.
    local press_seen = nil
    FakeController.button_press_update = function(self, button, dt) press_seen = button end
    FakeController.locks = { frame = false }
    FakeController.frame_buttonpress = false
    FakeController._banana_dual_hooked = nil
    dual.hook_controller(FakeController)
    local skipped = 0
    _G.G.FUNCS.skip_tutorial_section = function() skipped = skipped + 1 end
    _G.G.OVERLAY_TUTORIAL = {}
    FakeController:button_press_update("start", 0)
    assert_eq(skipped, 1, "Start during tutorial skips tutorial section")
    assert_eq(press_seen, nil, "Start during tutorial does not fall through to stock handler")
    assert_true(FakeController.frame_buttonpress, "Start skip marks frame_buttonpress")
    _G.G.OVERLAY_TUTORIAL = nil
    FakeController:button_press_update("start", 0)
    assert_eq(press_seen, "start", "Start outside tutorial reaches stock handler")
    assert_eq(skipped, 1, "Start outside tutorial does not skip")
    _G.G.OVERLAY_TUTORIAL = {}
    FakeController.locks.frame = true
    FakeController:button_press_update("start", 0)
    assert_eq(skipped, 1, "Start during tutorial locked frame does not skip")
    FakeController.locks.frame = false
    FakeController.frame_buttonpress = true
    FakeController:button_press_update("start", 0)
    assert_eq(skipped, 1, "Start during tutorial after another input this frame does not skip")
    FakeController.frame_buttonpress = false
    _G.G.OVERLAY_TUTORIAL = nil
    _G.G.FUNCS.skip_tutorial_section = nil

    -- Shop tutorial part: stock gates it on G.shop.VT.y < 5, never true with the shop
    -- on the bottom screen; the controller wrap must fire shop_1 in SHOP state, once.
    local ctl_parts = {}
    _G.G.FUNCS.tutorial_controller = function() end
    _G.G.FUNCS.tutorial_part = function(p) ctl_parts[#ctl_parts + 1] = p end
    _G.G.SETTINGS = { paused = false, tutorial_complete = false,
        tutorial_progress = { completed_parts = {}, forced_voucher = "v_grabber" } }
    _G.G.save_progress = function() end
    dual._install_tutorial_hooks()
    _G.G.STATE = _G.G.STATES.SHOP
    _G.G.shop_jokers = { cards = {} }
    _G.G.FUNCS.tutorial_controller()
    assert_eq(#ctl_parts, 0, "shop_1 waits until shop cards are emplaced")
    _G.G.shop_jokers.cards[2] = {}
    _G.G.FUNCS.tutorial_controller()
    assert_eq(#ctl_parts, 1, "shop state fires shop_1 tutorial part in dual")
    assert_eq(ctl_parts[1], "shop_1", "fired part is shop_1")
    assert_true(_G.G.SETTINGS.tutorial_progress.completed_parts['shop_1'], "shop_1 marked completed")
    assert_eq(_G.G.SETTINGS.tutorial_progress.forced_voucher, nil, "forced voucher cleared after shop part")
    _G.G.FUNCS.tutorial_controller()
    assert_eq(#ctl_parts, 1, "shop_1 fires only once")
    _G.G.FUNCS.tutorial_controller = nil
    _G.G.FUNCS.tutorial_part = nil
    _G.G.SETTINGS = nil
    _G.G.save_progress = nil
    _G.G.shop_jokers = nil
    _G.G.STATE = _G.G.STATES.SELECTING_HAND

    -- Test install_hooks + set_screen_positions + on_update
    _G.set_screen_positions = function() end
    local pack_builder_card_w = nil
    _G.create_UIBox_arcana_pack = function()
        pack_builder_card_w = _G.G.CARD_W
        _G.G.pack_cards = make_area(3 * _G.G.CARD_W, _G.G.CARD_H)
        return {}
    end
    local seen_major = false
    _G.G.FUNCS.overlay_menu = function(args) seen_major = args.config and args.config.major end
    dual.install_hooks()
    _G.EventManager:update(0.016)
    assert_true(seen_room_h > 32.0, "G.ROOM.T.h is the full surface while events run")
    assert_eq(_G.G.ROOM.T.h, 11.5, "G.ROOM.T.h restored after events")
    _G.set_screen_positions()
    assert_true(_G.G.jokers.T.y < 2, "jokers along the top of the top screen")
    assert_true(_G.G.consumeables.T.y + _G.G.consumeables.T.h < geom.top_h_tiles, "consumeables on the top screen")
    assert_true(_G.G.consumeables.T.y > geom.top_h_tiles * 0.5, "consumeables in the top screen's bottom row")
    assert_true(_G.G.play.T.y < geom.top_h_tiles, "play area placed on top screen")
    assert_true(_G.G.deck.T.y + _G.G.deck.T.h < geom.top_h_tiles, "deck on the top screen, above the hinge")
    assert_true(_G.G.hand.T.y > geom.bot_y_tiles, "hand placed on bottom screen")
    assert_eq(_G.G.hand.T.w, 19.6, "hand across the bottom screen's width")
    local cw = _G.G.CARD_W
    assert_true(_G.G.jokers.T.w >= cw * (1 + 4 * 1.45) - 1e-6, "joker area wide enough for five enlarged Jokers")

    -- Pack chooser built with scaled card size, its cards drawn to match
    _G.G.STATE = _G.G.STATES.BUFFOON_PACK
    _G.create_UIBox_arcana_pack()
    assert_true(math.abs(pack_builder_card_w - cw * 1.6) < 1e-6, "pack chooser built at 1.6x card width")
    assert_eq(_G.G.CARD_W, cw, "G.CARD_W restored after building the pack chooser")
    local pc = { T = { scale = 0.95, h = 2.75 } }
    _G.G.pack_cards.cards = { pc }
    dual.on_update(0.016)
    assert_true(math.abs(pc.T.scale - 0.95 * 1.6) < 1e-6, "pack cards drawn at 1.6x")
    _G.G.pack_cards = nil
    _G.G.STATE = _G.G.STATES.SELECTING_HAND

    -- Test popup hinge clamping & enlarged hand card scales & state UIBoxes
    local top_pop = make_node(5, 13.5, 4, 4.0) -- crosses hinge at 16.5
    local bot_pop = make_node(5, 17.0, 4, 3.0) -- overlaps the strip
    _G.G.I.POPUP = { top_pop, bot_pop }
    dual.on_update(0.016)
    assert_eq(h1.T.scale, 1.5, "hand card enlarged to 1.5x in SELECTING_HAND")
    assert_eq(p1.T.scale, 0.95, "play card restored to 0.95x on top screen")
    assert_true(math.abs(j1.T.scale - 0.95 * 1.45) < 1e-6, "Jokers drawn enlarged on the dashboard")
    assert_true(_G.G.shop.role.major ~= _G.G.hand, "shop re-anchored (role.major, not alignment.major)")
    assert_eq(_G.G.shop.alignment.type, "tmi", "shop anchored by its top edge")
    local shop_top = _G.G.shop.role.major.T.y + _G.G.shop.alignment.offset.y
    assert_true(shop_top > geom.bot_y_tiles + 1.5 and shop_top < geom.bot_y_tiles + 8, "shop at rest sits on the bottom screen")
    assert_eq(_G.G.shop.alignment.offset.y, -5.3, "shop keeps Balatro's rest offset (its slide-in still completes)")
    local eval_top = _G.G.round_eval.role.major.T.y - 7.8
    assert_true(eval_top > geom.bot_y_tiles, "cash out rests on the bottom screen at Balatro's -7.8 offset")
    assert_true(_G.G.blind_select.role.major ~= _G.G.hand, "blind_select re-anchored to the bottom screen")
    assert_true(top_pop.T.y + top_pop.T.h < geom.top_h_tiles, "top popup clamped above hinge")
    assert_true(bot_pop.T.y > geom.top_h_tiles + 1.0, "bottom popup clamped below the strip")

    -- Touch strip: built in Balatro's UI from the inventory, rebuilt only when it changes
    local function text_of(node, out)
        out = out or {}
        if node.config and type(node.config.text) == "string" then out[#out + 1] = node.config.text end
        for _, n in ipairs(node.nodes or {}) do text_of(n, out) end
        return out
    end
    local function find_button(node, kind)
        if node.config and node.config.banana and node.config.banana.kind == kind then return node end
        for _, n in ipairs(node.nodes or {}) do
            local f = find_button(n, kind)
            if f then return f end
        end
    end
    local auto_mt
    auto_mt = { __index = function(t, k) if k == nil then return nil end local v = setmetatable({ 1, 1, 1, 1 }, auto_mt); rawset(t, k, v); return v end }
    _G.G.UIT = { ROOT = 0, R = 1, C = 2, T = 3, O = 4, B = 5 }
    _G.G.C = setmetatable({}, auto_mt)
    _G.localize = function(k)
        if type(k) == "table" then return "ERROR" end
        return ({ b_jokers = "Jokers", b_stat_consumables = "Consumables", b_sell = "Sell", b_use = "Use",
            b_options = "Options", b_deck = "Deck", b_run_info_1 = "Run", b_run_info_2 = "Info" })[k] or "ERROR"
    end
    local built = {}
    _G.UIBox = function(args)
        local b = { definition = args.definition, config = args.config }
        b.remove = function(self) self.REMOVED = true end
        built[#built + 1] = b
        return b
    end
    dual.on_update(0.016)
    local strip = dual.get_strip()
    assert_true(strip ~= nil, "touch strip built in a run")
    assert_eq(strip.config.major, _G.G.BANANA_BOTTOM_PANEL, "strip anchored to the bottom screen")
    assert_eq(strip.config.align, "tmi", "strip hangs inside the bottom screen's top edge")
    local texts = table.concat(text_of(strip.definition), "|")
    assert_true(not texts:find("ERROR"), "strip has no missing translations (" .. texts .. ")")
    assert_true(texts:find("Joker") ~= nil and texts:find("Blueprint") ~= nil, "strip names the Jokers")
    local n_before = dual.get_strip_rebuilds()
    dual.on_update(0.016)
    assert_eq(dual.get_strip_rebuilds(), n_before, "strip not rebuilt when nothing changed")

    -- Quick actions, Joker select / reorder / sell, consumable use, through the strip's own handler
    local function press(kind)
        local btn = find_button(dual.get_strip().definition, kind)
        assert_true(btn ~= nil, "strip shows a " .. kind .. " button")
        if btn then _G.G.FUNCS.banana_strip({ config = btn.config }) end
        dual.on_update(0.016)
    end
    press("run_info")
    assert_eq(run_info_called, true, "Run Info from the strip")
    press("options")
    assert_eq(options_called, true, "Options from the strip")
    assert_eq(dual.bar_action("select_joker", j1, 1), true, "select Joker 1")
    assert_eq(j1.highlighted, true, "Joker 1 highlighted on top screen")
    dual.on_update(0.016)
    assert_true(dual.get_strip_rebuilds() > n_before, "strip rebuilt for the selection")
    j1.area = _G.G.jokers
    press("move_right")
    assert_eq(_G.G.jokers.cards[2], j1, "Joker 1 reordered to slot 2")
    press("sell")
    assert_eq(sold_card, j1, "G.FUNCS.sell_card called with Joker 1")
    dual.bar_action("deselect")
    assert_eq(dual.bar_action("select_consumeable", c1, 1), true, "select Consumable 1")
    assert_eq(c1.highlighted, true, "Consumable 1 highlighted on top screen")
    dual.on_update(0.016)
    press("use")
    assert_eq(used_card, c1, "G.FUNCS.use_card called with Consumable 1")

    -- Overlays open on the touch screen
    _G.G.FUNCS.overlay_menu({ definition = {} })
    assert_eq(seen_major, _G.G.BANANA_BOTTOM_ATTACH, "overlays anchored to the bottom screen")
    assert_eq(dual.bar_action("nonsense"), false, "unknown strip action refused")

    -- 7. Final Polish regression tests: hitboxes, overflow removal, main menu, shop prices, card scaling
    do
        -- Enlarged card & Joker touch hitboxes match visible drawn bounds (VT.scale about center)
        local FakeCard = {}
        FakeCard.__index = FakeCard
        function FakeCard:collides_with_point(pt)
            local T = self.CT or self.T
            return pt.x >= T.x and pt.x <= T.x + T.w and pt.y >= T.y and pt.y <= T.y + T.h
        end
        dual._install_card_hitbox_hook(FakeCard)

        -- Card at (10, 20) with vanilla size 2x3, enlarged to 1.5x -> drawn bounds [9.5..12.5] x [19.25..23.75]
        local big_hand_card = setmetatable({
            T = { x = 10, y = 20, w = 2.0, h = 3.0, r = 0, scale = 1.5 },
            VT = { x = 10, y = 20, w = 2.0, h = 3.0, r = 0, scale = 1.5 },
        }, FakeCard)
        big_hand_card.CT = big_hand_card.VT
        assert_eq(big_hand_card:collides_with_point({ x = 9.6, y = 21.5 }), true, "1.5x hand card left rim hits")
        assert_eq(big_hand_card:collides_with_point({ x = 12.4, y = 21.5 }), true, "1.5x hand card right rim hits")
        assert_eq(big_hand_card:collides_with_point({ x = 11.0, y = 19.3 }), true, "1.5x hand card top rim hits")
        assert_eq(big_hand_card:collides_with_point({ x = 11.0, y = 23.7 }), true, "1.5x hand card bottom rim hits")
        assert_eq(big_hand_card:collides_with_point({ x = 9.4, y = 21.5 }), false, "outside 1.5x hand card left rim misses")
        assert_eq(big_hand_card:collides_with_point({ x = 11.0, y = 23.85 }), false, "outside 1.5x hand card bottom rim misses")
        assert_eq(big_hand_card.CT, big_hand_card.VT, "card CT restored after hitbox check")

        -- 1.45x Joker (VT.scale = 0.95 * 1.45 = 1.3775) -> drawn x [9.6225..12.3775]
        local big_joker = setmetatable({
            T = { x = 10, y = 1, w = 2.0, h = 3.0, r = 0, scale = 0.95 * 1.45 },
            VT = { x = 10, y = 1, w = 2.0, h = 3.0, r = 0, scale = 0.95 * 1.45 },
        }, FakeCard)
        big_joker.CT = big_joker.VT
        assert_eq(big_joker:collides_with_point({ x = 9.7, y = 2.5 }), true, "1.45x Joker outer rim hits")
        assert_eq(big_joker:collides_with_point({ x = 9.5, y = 2.5 }), false, "outside 1.45x Joker misses")

        -- Standard 0.95x card keeps exact vanilla collision box
        local std_card = setmetatable({
            T = { x = 10, y = 20, w = 2.0, h = 3.0, r = 0, scale = 0.95 },
            VT = { x = 10, y = 20, w = 2.0, h = 3.0, r = 0, scale = 0.95 },
        }, FakeCard)
        std_card.CT = std_card.VT
        assert_eq(std_card:collides_with_point({ x = 9.9, y = 21.5 }), false, "0.95x card keeps vanilla bounds")
        assert_eq(std_card:collides_with_point({ x = 10.5, y = 21.5 }), true, "0.95x card interior hits")

        -- scale_def skips huge backdrop dim layers (>= 40) while scaling normal nodes and UIT.B spacers
        local tree = {
            n = _G.G.UIT.ROOT,
            config = { minw = 100, minh = 57.5, padding = 0.1 },
            nodes = {
                { n = _G.G.UIT.R, config = { minw = 6, minh = 4, padding = 0.2 }, nodes = {
                    { n = _G.G.UIT.B, config = { w = 1.0, h = 0.5 } },
                    { n = _G.G.UIT.T, config = { text = "OK", scale = 0.5 } },
                } },
            },
        }
        dual._scale_def(tree, 1.25)
        assert_eq(tree.config.minw, 100, "scale_def preserves huge backdrop minw >= 40")
        assert_eq(tree.config.minh, 57.5, "scale_def preserves huge backdrop minh >= 40")
        assert_eq(tree.nodes[1].config.minw, 7.5, "scale_def scales normal minw")
        assert_eq(tree.nodes[1].nodes[1].config.w, 1.25, "scale_def scales UIT.B spacer w")
        assert_eq(tree.nodes[1].nodes[2].config.scale, 0.625, "scale_def scales UIT.T text scale")

        -- Collection cards built at scaled T.w are not double-scaled by on_update
        local col_card_pre = { T = { w = cw * 1.18, h = 2.75 * 1.18, scale = 0.95 } }
        local col_card_p2 = { T = { w = cw, h = 2.75, scale = 0.95 } }
        _G.G.your_collection = { { cards = { col_card_pre, col_card_p2 }, _banana_k = 1.18 } }
        dual.on_update(0.016)
        assert_eq(col_card_pre.T.scale, 0.95, "pre-scaled collection card keeps 0.95 scale (no double-scale)")
        assert_true(math.abs(col_card_p2.T.scale - 0.95 * 1.18) < 1e-6, "page-2 vanilla-width collection card scaled to 1.18x")
        _G.G.your_collection = nil

        -- Shop price tag nudged clear of enlarged booster pack top edge
        local pack_price = { alignment = { offset = { x = 0, y = 0.3 } } }
        local shop_pack = { T = { w = cw, h = 3.5, scale = 0.95 }, children = { price = pack_price } }
        _G.G.shop_booster = { cards = { shop_pack }, _banana_k = 1.24 }
        dual.on_update(0.016)
        assert_true(pack_price.alignment.offset.y < 0.0, "enlarged shop booster price tag lifted above card edge")
        local y_after_once = pack_price.alignment.offset.y
        dual.on_update(0.016)
        assert_eq(pack_price.alignment.offset.y, y_after_once, "shop price nudge applied only once (idempotent)")
        _G.G.shop_booster = nil
    end

    -- Splash Joker must lift from ROOM centre (the hinge) to top-panel centre
    do
        local geom = dual.get_geometry()
        local splash_card = { T = { x = 9, y = geom.total_h_tiles * 0.5 - 1.6, w = 2.4, h = 3.2 }, VT = { x = 9, y = 0, w = 2.4, h = 3.2 } }
        _G.G.I = { CARD = { splash_card } }
        _G.G.STATE = _G.G.STATES.SPLASH
        dual.on_update(0.016)
        assert_eq(splash_card.T.y, geom.top_h_tiles * 0.5 - 1.6, "splash card centred on top panel")
        assert_eq(splash_card.VT.y, splash_card.T.y, "splash card VT follows lift")
        splash_card.T.y = 0 -- engine-like rewrite next frame must not re-lift/move again
        dual.on_update(0.016)
        assert_eq(splash_card.T.y, 0, "splash lift applied only once")
        -- vortex cards must NOT be lifted (they ease to centre on their own)
        local vortex_card = { vortex = true, T = { x = 0, y = 30, w = 2, h = 2 }, VT = { x = 0, y = 30, w = 2, h = 2 } }
        _G.G.I.CARD = { vortex_card }
        dual.on_update(0.016)
        assert_eq(vortex_card.T.y, 30, "vortex card left alone by splash lift")
        _G.G.STATE = _G.G.STATES.SELECTING_HAND
        _G.G.I = nil
    end

    -- perf_cleanup: spent-emitter reap, shadow drop (PortMaster-derived)
    do
        local perf = require("banana.perf_cleanup")
        _G.Particles = { __index = {} }
        _G.Particles.__index = _G.Particles
        local function mkp(props)
            local o = setmetatable({}, _G.Particles)
            for k, v in pairs(props or {}) do o[k] = v end
            o.role = o.role or {}
            o.removed = false
            function o:remove() self.REMOVED = true end
            return o
        end
        -- spent: max=0, pulse done, no live particles -> reaped
        local spent = mkp({ max = 0, pulsed = 2, pulse_max = 2, particles = {} })
        -- still pulsing -> kept
        local pulsing = mkp({ max = 0, pulsed = 0, pulse_max = 2, particles = {} })
        -- live particles -> kept (but trimmed when over cap)
        local live = mkp({ max = 5, pulsed = 0, pulse_max = 0, particles = {} })
        for i = 1, 60 do live.particles[i] = i end
        assert_true(perf._is_spent_emitter(spent), "spent emitter detected")
        assert_true(not perf._is_spent_emitter(pulsing), "pulsing emitter kept")
        assert_true(not perf._is_spent_emitter(live), "live emitter kept")
        local G = { MOVEABLES = { spent, pulsing, live }, I = { MOVEABLE = {}, SPRITE = {}, CARD = {}, UIBOX = {}, NODE = {} } }
        perf._reap(G)
        assert_true(spent.REMOVED == true, "spent emitter removed by reap")
        assert_true(live.REMOVED ~= true, "live emitter survives reap")
        assert_eq(#live.particles, 48, "live emitter trimmed to cap")
        assert_eq(live.particles[1], 13, "trim drops oldest particles")
        -- REMOVED compaction strips list membership without double-remove games
        local dead = mkp({ REMOVED = true })
        G.MOVEABLES = { dead }
        G.I.MOVEABLE = { dead }
        perf._reap(G)
        assert_eq(#G.MOVEABLES, 0, "REMOVED stripped from MOVEABLES")
        assert_eq(#G.I.MOVEABLE, 0, "REMOVED stripped from I.MOVEABLE")
        -- shadow drop
        local card = { children = { shadow = { remove = function() end } } }
        perf._drop_unused_card_shadow(card)
        assert_true(card.children.shadow == nil, "unused card shadow dropped")
        _G.Particles = nil
    end

    _G.UIBox = nil
    _G.localize = nil
    _G.EventManager = nil
    _G.create_UIBox_arcana_pack = nil

    -- Restore globals cleanly
    _G.G = nil
    _G.Moveable = nil
    _G.set_screen_positions = nil
end

print(string.format("compat unit tests: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
