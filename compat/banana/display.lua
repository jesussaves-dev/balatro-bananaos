-- Display, 1024x768 4:3 scaling, and future dual-screen / touchscreen abstraction.
--
-- Phase 1 (current default):
--   mode = "single" — top 1024x768 panel (DSI-2 via SDL_KMSDRM_FIRST=DSI-2).
--   Bottom panel backlight is turned off by BananaOS launcher for battery savings.
--
-- Phase 2 (architected here for future native dual-screen support):
--   mode = "dual" — BananaOS zero-copy GBM stacked surface (SDL_BANANA_PANELS=stack,
--   1024x1536): top 1024x768 for main playfield, bottom 1024x768 for companion
--   HUD / deck / touch controls via Goodix capacitive touchscreen (BP_MapTouch).

local M = {}

local layout = {
    mode = "single",      -- "single" | "dual"
    panel_w = 1024,
    panel_h = 768,
    vsync = 1,
    msaa = 0,
    touch_enabled = false,
}

function M.configure(opts)
    opts = opts or {}
    if opts.mode == "dual" or opts.mode == "single" then
        layout.mode = opts.mode
    end
    if opts.panel_w then layout.panel_w = tonumber(opts.panel_w) or 1024 end
    if opts.panel_h then layout.panel_h = tonumber(opts.panel_h) or 768 end
    if opts.vsync ~= nil then layout.vsync = tonumber(opts.vsync) or 1 end
    if opts.touch_enabled ~= nil then layout.touch_enabled = not not opts.touch_enabled end
end

function M.get_layout()
    if layout.mode == "dual" then
        return {
            mode = "dual",
            total_w = layout.panel_w,
            total_h = layout.panel_h * 2,
            top = { x = 0, y = 0, w = layout.panel_w, h = layout.panel_h },
            bottom = { x = 0, y = layout.panel_h, w = layout.panel_w, h = layout.panel_h },
            touch_enabled = true,
        }
    end
    return {
        mode = "single",
        total_w = layout.panel_w,
        total_h = layout.panel_h,
        top = { x = 0, y = 0, w = layout.panel_w, h = layout.panel_h },
        bottom = nil,
        touch_enabled = layout.touch_enabled,
    }
end

-- Map a touch coordinate from BananaOS SDL2 (full surface) to logical screen + local coords
function M.map_touch(x, y)
    local l = M.get_layout()
    if l.mode == "dual" and y >= l.bottom.y then
        return "bottom", x - l.bottom.x, y - l.bottom.y
    end
    return "top", x, y
end

-- Apply safe defaults to LÖVE conf.lua table `t`
function M.apply_conf(t)
    if not t then return end
    local l = M.get_layout()
    t.window = t.window or {}
    t.window.width = l.total_w
    t.window.height = l.total_h
    t.window.vsync = layout.vsync
    t.window.msaa = layout.msaa
    t.window.highdpi = false
    t.window.resizable = false
    -- Disable unused LÖVE modules to save memory
    t.modules = t.modules or {}
    t.modules.physics = false
    t.modules.video = false
end

return M
