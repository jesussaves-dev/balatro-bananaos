-- Input and board-aware controller handling for BananaOS (RG DS vs RG DS Plus).
--
-- Hardware fact (verified from BananaOS docs/investigations/2026-12-rg-ds-right-stick.md):
--   - Original RG DS has TWO physical analog sticks (left + right).
--   - RG DS Plus has ONE physical analog stick (left only); ABS_RX/ABS_RY are
--     unpopulated ADC channels that can float or exhibit crosstalk.
--   - Never apply one model's stick assumptions to the other!

local M = {}

local cfg = {
    board = "rgds-plus",       -- "rgds-plus" | "rgds" | "desktop"
    ignore_right_stick = true, -- true on rgds-plus, false on rgds
    swap_ab = true,            -- Nintendo East=A Confirm / South=B Cancel on RG DS / RG DS Plus
    swap_xy = false,           -- SDL positional x(West)=Y Play Hand, y(North)=X Discard
    console_glyphs = "Nintendo", -- "Nintendo" | "Xbox" | "Playstation" | "auto"
    deadzone = 0.22,
    quit_chord = true,         -- SELECT + START held 0.8s quick exit (never instant)
    quit_chord_hold = 0.8,
    held = {},
    chord_time = 0,
    chord_fired = false,
}

function M.configure(opts)
    opts = opts or {}
    if opts.board then
        cfg.board = opts.board
        if opts.ignore_right_stick == nil then
            cfg.ignore_right_stick = (cfg.board == "rgds-plus")
        end
        if opts.swap_ab == nil then
            cfg.swap_ab = (cfg.board == "rgds-plus" or cfg.board == "rgds")
        end
        if opts.console_glyphs == nil then
            cfg.console_glyphs = (cfg.board == "rgds-plus" or cfg.board == "rgds") and "Nintendo" or "auto"
        end
    end
    if opts.ignore_right_stick ~= nil then
        cfg.ignore_right_stick = not not opts.ignore_right_stick
    end
    if opts.swap_ab ~= nil then cfg.swap_ab = not not opts.swap_ab end
    if opts.swap_xy ~= nil then cfg.swap_xy = not not opts.swap_xy end
    if opts.console_glyphs ~= nil and opts.console_glyphs ~= "" then
        cfg.console_glyphs = opts.console_glyphs
    end
    if opts.deadzone then cfg.deadzone = tonumber(opts.deadzone) or 0.22 end
    if opts.quit_chord ~= nil then cfg.quit_chord = not not opts.quit_chord end
end

function M.should_ignore_axis(axis, value)
    if cfg.ignore_right_stick and (axis == "rightx" or axis == "righty") then
        return true
    end
    if math.abs(tonumber(value) or 0) < cfg.deadzone then
        return true
    end
    return false
end

local function refresh_gamepad_glyphs(G)
    if not (G and G.CONTROLLER and cfg.console_glyphs and cfg.console_glyphs ~= "auto") then
        return
    end
    G.CONTROLLER.GAMEPAD_CONSOLE = cfg.console_glyphs
    if G.I and G.I.SPRITE and G.ASSET_ATLAS and G.ASSET_ATLAS["gamepad_ui"] then
        local row = (cfg.console_glyphs == "Nintendo") and 2
            or (cfg.console_glyphs == "Playstation") and (G.F_PS4_PLAYSTATION_GLYPHS and 3 or 1)
            or 0
        for _, v in pairs(G.I.SPRITE) do
            if v.atlas == G.ASSET_ATLAS["gamepad_ui"] and v.sprite_pos and type(v.set_sprite_pos) == "function" then
                v.sprite_pos.y = row
                v:set_sprite_pos(v.sprite_pos)
            end
        end
    end
end

function M.apply_game_flags(G)
    if not G then return end
    G.F_SWAP_AB_BUTTONS = cfg.swap_ab
    G.F_SWAP_AB_PIPS = cfg.swap_ab
    G.F_SWAP_XY_BUTTONS = cfg.swap_xy

    -- globals.lua builds G.button_mapping at file load time (before love.load),
    -- so update it explicitly here to keep physical inputs in lockstep with pips.
    G.button_mapping = G.button_mapping or {}
    G.button_mapping.a = cfg.swap_ab and "b" or nil
    G.button_mapping.b = cfg.swap_ab and "a" or nil
    G.button_mapping.x = cfg.swap_xy and "y" or nil
    G.button_mapping.y = cfg.swap_xy and "x" or nil

    -- Register retrogame_joypad as Nintendo in Balatro's gamepad console matcher
    if cfg.console_glyphs == "Nintendo" then
        G.ARGS = G.ARGS or {}
        G.ARGS.gamepad_patterns = G.ARGS.gamepad_patterns or {
            Playstation = {"%f[%w]PS%d%f[%D]", "Sony%f[%W]", "Play[Ss]tation"},
            Nintendo = {"Wii%f[%L]", "%f[%u]S?NES%f[%U]", "%f[%l]s?nes%f[%L]", "%f[%u]Switch%f[%L]", "Joy[- ]Cons?%f[%L]"},
        }
        G.ARGS.gamepad_patterns.Nintendo = G.ARGS.gamepad_patterns.Nintendo or {}
        local found = false
        for _, pat in ipairs(G.ARGS.gamepad_patterns.Nintendo) do
            if pat == "retrogame_joypad" then found = true; break end
        end
        if not found then
            table.insert(G.ARGS.gamepad_patterns.Nintendo, "retrogame_joypad")
        end
    end

    -- Ensure Controller:get_console_from_gamepad honours configured console_glyphs
    if G.CONTROLLER and type(G.CONTROLLER.get_console_from_gamepad) == "function" and not M._hooked_console then
        M._hooked_console = true
        local orig_console = G.CONTROLLER.get_console_from_gamepad
        G.CONTROLLER.get_console_from_gamepad = function(self, name)
            if cfg.console_glyphs and cfg.console_glyphs ~= "auto" then
                if name == "retrogame_joypad" or cfg.board == "rgds-plus" or cfg.board == "rgds" then
                    return cfg.console_glyphs
                end
            end
            return orig_console(self, name)
        end
    end

    refresh_gamepad_glyphs(G)
end

-- Hook Controller class method before Game:start_up() so initial set_gamepad()
-- resolves retrogame_joypad to Nintendo on frame 0.
function M.hook_controller(Controller)
    if not Controller or M._hooked_controller_cls then return end
    if type(Controller.get_console_from_gamepad) ~= "function" then return end
    M._hooked_controller_cls = true
    local orig = Controller.get_console_from_gamepad
    Controller.get_console_from_gamepad = function(self, name)
        if cfg.console_glyphs and cfg.console_glyphs ~= "auto" then
            if name == "retrogame_joypad" or cfg.board == "rgds-plus" or cfg.board == "rgds" then
                return cfg.console_glyphs
            end
        end
        return orig(self, name)
    end
end

function M.install_hooks()
    if not love then return end

    if type(love.gamepadaxis) == "function" and not M._hooked_axis then
        M._hooked_axis = true
        local orig = love.gamepadaxis
        love.gamepadaxis = function(joystick, axis, value)
            if M.should_ignore_axis(axis, value) then
                return
            end
            return orig(joystick, axis, value)
        end
    end

    if type(love.joystickaxis) == "function" and not M._hooked_jaxis then
        M._hooked_jaxis = true
        local orig = love.joystickaxis
        love.joystickaxis = function(joystick, axis, value)
            -- On RG DS Plus, raw axes 3 and 4 correspond to unpopulated right stick
            if cfg.ignore_right_stick and (axis == 3 or axis == 4) then
                return
            end
            if math.abs(tonumber(value) or 0) < cfg.deadzone then
                return
            end
            return orig(joystick, axis, value)
        end
    end

    if type(love.gamepadpressed) == "function" and not M._hooked_gp then
        M._hooked_gp = true
        local orig_p = love.gamepadpressed
        love.gamepadpressed = function(joystick, button)
            cfg.held[button] = true
            return orig_p(joystick, button)
        end
        local orig_r = love.gamepadreleased
        if type(orig_r) == "function" then
            love.gamepadreleased = function(joystick, button)
                cfg.held[button] = nil
                cfg.chord_time = 0
                cfg.chord_fired = false
                return orig_r(joystick, button)
            end
        end
    end

    -- A missed gamepadreleased (focus loss, disconnect, suspend) must not leave a
    -- stuck "back" that turns the next START press into an accidental quit.
    if type(love.focus) == "function" and not M._hooked_focus then
        M._hooked_focus = true
        local orig_focus = love.focus
        love.focus = function(focused)
            if not focused then
                cfg.held = {}
                cfg.chord_time = 0
                cfg.chord_fired = false
            end
            return orig_focus(focused)
        end
    end
end

-- Per-frame: fire the quit chord only after SELECT+START are *held* together
-- for quit_chord_hold seconds, and only once per hold.
function M.on_update(dt)
    if not cfg.quit_chord then return end
    if cfg.held["back"] and cfg.held["start"] then
        cfg.chord_time = cfg.chord_time + (tonumber(dt) or 0)
        if cfg.chord_time >= cfg.quit_chord_hold and not cfg.chord_fired then
            cfg.chord_fired = true
            if love and love.event and love.event.quit then love.event.quit() end
        end
    else
        cfg.chord_time = 0
        cfg.chord_fired = false
    end
end

function M.get_config()
    return {
        board = cfg.board,
        ignore_right_stick = cfg.ignore_right_stick,
        swap_ab = cfg.swap_ab,
        swap_xy = cfg.swap_xy,
        console_glyphs = cfg.console_glyphs,
        deadzone = cfg.deadzone,
    }
end

return M
