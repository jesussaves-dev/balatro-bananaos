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

print(string.format("compat unit tests: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
