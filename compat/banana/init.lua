-- BananaOS Native Balatro Compatibility Layer
-- Independent implementation (zero PortMaster code).
-- Loaded via two one-line hooks injected at package time:
--   conf.lua: require("banana.init").on_conf(t)
--   main.lua: require("banana.init").on_main()

local rumble  = require("banana.rumble")
local memory  = require("banana.memory")
local display = require("banana.display")
local input   = require("banana.input")
local dual    = require("banana.dual")
local diag    = require("banana.diag")
local tour    = require("banana.tour")
local perf_cleanup = require("banana.perf_cleanup")

local M = {
    VERSION = "0.2.0",
    rumble = rumble,
    memory = memory,
    display = display,
    input = input,
    dual = dual,
    diag = diag,
}

local function env_bool(name, default)
    local v = os.getenv(name)
    if v == nil or v == "" then return default end
    v = v:lower()
    if v == "1" or v == "true" or v == "yes" or v == "on" then return true end
    if v == "0" or v == "false" or v == "no" or v == "off" then return false end
    return default
end

local function configure_from_env()
    local board = os.getenv("BANANA_BOARD") or "rgds-plus"
    local rumble_mode = os.getenv("BANANA_RUMBLE") or "off"
    local display_mode = os.getenv("BANANA_DISPLAY_MODE") or "single"

    rumble.configure({
        mode = rumble_mode,
        min_interval = tonumber(os.getenv("BANANA_RUMBLE_MIN_INTERVAL")) or 0.15,
    })

    memory.configure({
        force_1x = env_bool("BANANA_FORCE_1X", true),
        disable_mipmaps_1x = env_bool("BANANA_DISABLE_MIPMAPS_1X", true),
    })

    -- Panel defaults by board (DTS-verified): RG DS 640x480, RG DS Plus 1024x768.
    -- The launcher normally exports BANANA_PANEL_W/H; this keeps direct runs correct.
    local default_panel_w, default_panel_h = 1024, 768
    if board == "rgds" then default_panel_w, default_panel_h = 640, 480 end
    display.configure({
        mode = display_mode,
        panel_w = tonumber(os.getenv("BANANA_PANEL_W")) or default_panel_w,
        panel_h = tonumber(os.getenv("BANANA_PANEL_H")) or default_panel_h,
        vsync = tonumber(os.getenv("BANANA_VSYNC")) or 1,
        touch_enabled = env_bool("BANANA_TOUCH", display_mode == "dual"),
    })

    dual.configure({
        top_touch = (board == "rgds"),
        half_res_bg = env_bool("BANANA_HALF_RES_BG", true),
        bypass_crt_when_off = env_bool("BANANA_BYPASS_CRT", true),
        hand_card_scale = tonumber(os.getenv("BANANA_HAND_SCALE")) or 1.5,
    })

    local is_handheld = (board == "rgds-plus" or board == "rgds")
    input.configure({
        board = board,
        swap_ab = env_bool("BANANA_SWAP_AB", is_handheld),
        swap_xy = env_bool("BANANA_SWAP_XY", false),
        console_glyphs = os.getenv("BANANA_GLYPHS") or (is_handheld and "Nintendo" or "auto"),
    })
end

function M.on_conf(t)
    configure_from_env()
    display.apply_conf(t)
end

function M.on_main()
    if M._main_installed then return end
    M._main_installed = true

    configure_from_env()
    memory.tune_gc()
    memory.install_image_hook()
    if _G.Game then
        memory.hook_game(_G.Game)
    end
    if _G.Controller then
        input.hook_controller(_G.Controller)
        dual.hook_controller(_G.Controller)
    end

    -- Wrap love.load
    if love and type(love.load) == "function" then
        local orig_load = love.load
        love.load = function(...)
            if _G.Game then
                memory.hook_game(_G.Game)
            end
            local res = orig_load(...)
            if _G.G then
                rumble.apply_game_flags(_G.G)
                input.apply_game_flags(_G.G)
                memory.apply_pre_startup(_G.G)
            end
            rumble.install_hooks()
            input.install_hooks()
            dual.install_hooks()
            perf_cleanup.install()
            diag.init({
                enabled = env_bool("BANANA_DIAG", false),
                mode = os.getenv("BANANA_DIAG_MODE") or "passive",
                seed = os.getenv("BANANA_DIAG_SEED") or "BANANA1",
                stake = tonumber(os.getenv("BANANA_DIAG_STAKE")) or 1,
                quit_after = tonumber(os.getenv("BANANA_DIAG_QUIT_AFTER")) or 0,
                interval = tonumber(os.getenv("BANANA_DIAG_INTERVAL")) or 1.0,
                udp_target = os.getenv("BANANA_DIAG_HOST"),
                log_path = os.getenv("BANANA_DIAG_LOG"),
                csv_path = os.getenv("BANANA_DIAG_CSV"),
            })
            tour.init()
            return res
        end
    end

    -- Boot loading bar (boot_timer) centres on the stacked window = the hinge
    -- in dual mode. While booting only, shift its exact 300x30 bar (and the
    -- LOADING: caption) up to the top-panel centre. Gate clears after the
    -- first update; afterwards each call costs one boolean check.
    if dual.is_enabled() and love.graphics then
        local booting = true
        local orig_rect = love.graphics.rectangle
        love.graphics.rectangle = function(...)
            if booting then
                local mode, x, y, w, h = ...
                -- border is 300x30; the progress fill is progress*300 x 30 at same x/y
                if (mode == "fill" or mode == "line") and type(w) == "number" and w > 0 and w <= 300 and h == 30 and type(y) == "number" then
                    local cy = y + 15          -- bar centre = stacked H/2
                    return orig_rect(mode, x, cy * 0.5 - 15, w, h, select(6, ...))
                end
            end
            return orig_rect(...)
        end
        local orig_print = love.graphics.print
        love.graphics.print = function(text, ...)
            if booting and type(text) == "string" and text:sub(1, 8) == "LOADING:" then
                local x, y = ...
                if type(y) == "number" then
                    -- orig y = H/2 + 40; want H/4 + 40
                    return orig_print(text, x, y - (y - 40) * 0.5, select(3, ...))
                end
            end
            return orig_print(text, ...)
        end
        local clear_boot = function() booting = false end
        M._clear_boot_loading = clear_boot
    end

    -- Wrap love.update
    if love and type(love.update) == "function" then
        local orig_update = love.update
        love.update = function(dt)
            if M._clear_boot_loading then M._clear_boot_loading(); M._clear_boot_loading = nil end
            -- Clamp large dt spikes (e.g. after lid suspend/resume)
            if dt and dt > 0.1 then dt = 0.1 end
            local res = orig_update(dt)
            input.on_update(dt)
            dual.on_update(dt)
            memory.on_update(_G.G)
            perf_cleanup.on_update(dt)
            diag.on_update(dt)
            tour.on_update(dt)
            return res
        end
    end

    -- Wrap love.quit to guarantee rumble motor is stopped & diagnostics flushed
    if love then
        local orig_quit = love.quit
        love.quit = function(...)
            rumble.stop_all()
            diag.on_quit()
            if type(orig_quit) == "function" then
                return orig_quit(...)
            end
            return false
        end
    end

    -- Wrap love.errhand so errors stop rumble immediately and stream to host
    if love and type(love.errhand) == "function" then
        local orig_errhand = love.errhand
        love.errhand = function(msg)
            rumble.stop_all()
            diag.on_error(msg)
            return orig_errhand(msg)
        end
    end
end

return M
