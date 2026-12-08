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
    swap_ab = false,           -- optional Nintendo-layout A/B swap
    swap_xy = false,
    deadzone = 0.22,
    quit_chord = true,         -- SELECT + START quick exit guard
    held = {},
}

function M.configure(opts)
    opts = opts or {}
    if opts.board then
        cfg.board = opts.board
        if opts.ignore_right_stick == nil then
            cfg.ignore_right_stick = (cfg.board == "rgds-plus")
        end
    end
    if opts.ignore_right_stick ~= nil then
        cfg.ignore_right_stick = not not opts.ignore_right_stick
    end
    if opts.swap_ab ~= nil then cfg.swap_ab = not not opts.swap_ab end
    if opts.swap_xy ~= nil then cfg.swap_xy = not not opts.swap_xy end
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

function M.apply_game_flags(G)
    if not G then return end
    G.F_SWAP_AB_BUTTONS = cfg.swap_ab
    G.F_SWAP_AB_PIPS = cfg.swap_ab
    G.F_SWAP_XY_BUTTONS = cfg.swap_xy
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
            if cfg.quit_chord and cfg.held["back"] and cfg.held["start"] then
                if love.event and love.event.quit then
                    love.event.quit()
                    return
                end
            end
            return orig_p(joystick, button)
        end
        local orig_r = love.gamepadreleased
        if type(orig_r) == "function" then
            love.gamepadreleased = function(joystick, button)
                cfg.held[button] = nil
                return orig_r(joystick, button)
            end
        end
    end
end

function M.get_config()
    return {
        board = cfg.board,
        ignore_right_stick = cfg.ignore_right_stick,
        swap_ab = cfg.swap_ab,
        swap_xy = cfg.swap_xy,
        deadzone = cfg.deadzone,
    }
end

return M
