-- Memory optimization module for 1 GB RAM handhelds (no swap, no zram).
--
-- Key invariants:
--   1. Force 1x texture atlas scaling BEFORE Game:start_up() loads atlases,
--      preventing the ~150+ MB 2x startup allocation spike.
--   2. Optionally disable mipmaps on 1x nearest-filtered atlases (~33% VRAM/Shmem
--      savings on Panfrost unified memory).
--   3. Disable unused Steam/HTTP/crash-report background paths.
--   4. Tune LuaJIT incremental GC and trigger bounded cleanup on safe screen
--      transitions (menu / blind select / shop / round eval).

local M = {}

local cfg = {
    force_1x = true,
    disable_mipmaps_1x = true,
    gc_pause = 110,
    gc_stepmul = 200,
    gc_transition_cooldown = 3.0,
    last_gc_time = -10,
    last_state = nil,
    images_loaded = 0,
    mipmaps_stripped = 0,
    transitions_cleaned = 0,
}

local function now_sec()
    if love and love.timer and love.timer.getTime then
        return love.timer.getTime()
    end
    return os.clock()
end

function M.configure(opts)
    opts = opts or {}
    if opts.force_1x ~= nil then cfg.force_1x = not not opts.force_1x end
    if opts.disable_mipmaps_1x ~= nil then cfg.disable_mipmaps_1x = not not opts.disable_mipmaps_1x end
    if opts.gc_pause then cfg.gc_pause = tonumber(opts.gc_pause) or 110 end
    if opts.gc_stepmul then cfg.gc_stepmul = tonumber(opts.gc_stepmul) or 200 end
end

function M.tune_gc()
    pcall(collectgarbage, "setpause", cfg.gc_pause)
    pcall(collectgarbage, "setstepmul", cfg.gc_stepmul)
end

function M.install_image_hook()
    if not (love and love.graphics and love.graphics.newImage) then
        return
    end
    if M._orig_newImage then
        return
    end
    M._orig_newImage = love.graphics.newImage
    love.graphics.newImage = function(source, settings)
        cfg.images_loaded = cfg.images_loaded + 1
        if cfg.disable_mipmaps_1x and type(settings) == "table" and settings.mipmaps then
            local scale = settings.dpiscale or 1
            if scale == 1 then
                local copy = {}
                for k, v in pairs(settings) do
                    copy[k] = v
                end
                copy.mipmaps = false
                cfg.mipmaps_stripped = cfg.mipmaps_stripped + 1
                return M._orig_newImage(source, copy)
            end
        end
        return M._orig_newImage(source, settings)
    end
end

-- Apply BEFORE Game:start_up() loads resources/textures/*/
function M.apply_pre_startup(G)
    if not G then return end
    G.F_HTTP_SCORES = false
    G.F_CRASH_REPORTS = false
    G.F_EXTERNAL_LINKS = false
    if G.SETTINGS and G.SETTINGS.GRAPHICS then
        if cfg.force_1x then
            G.SETTINGS.GRAPHICS.texture_scaling = 1
        end
        if G.SETTINGS.GRAPHICS.shadows == nil or G.SETTINGS.GRAPHICS.shadows == "On" then
            G.SETTINGS.GRAPHICS.shadows = "Off"
        end
        -- Disable heavy full-screen CRT/bloom shaders by default on Mali-G52 (RK3566)
        -- to maintain 50-60 FPS at 1024x768 (overridable via BANANA_CRT / BANANA_BLOOM).
        local want_bloom = tonumber(os.getenv("BANANA_BLOOM"))
        G.SETTINGS.GRAPHICS.bloom = (want_bloom ~= nil) and want_bloom or 0
        local want_crt = tonumber(os.getenv("BANANA_CRT"))
        G.SETTINGS.GRAPHICS.crt = (want_crt ~= nil) and want_crt or 0
    end
end

-- Hook Game:load_settings so saved settings.jkr with texture_scaling=2
-- doesn't re-trigger a 2x atlas load on startup.
function M.hook_game(Game)
    if not Game or M._hooked_game then return end
    M._hooked_game = true

    if type(Game.set_globals) == "function" then
        local orig_set_globals = Game.set_globals
        Game.set_globals = function(self, ...)
            local r = orig_set_globals(self, ...)
            M.apply_pre_startup(self)
            return r
        end
    end

    if type(Game.load_settings) == "function" then
        local orig_load_settings = Game.load_settings
        Game.load_settings = function(self, ...)
            local r = orig_load_settings(self, ...)
            if cfg.force_1x and self.SETTINGS and self.SETTINGS.GRAPHICS then
                self.SETTINGS.GRAPHICS.texture_scaling = 1
            end
            return r
        end
    end

    if type(Game.start_up) == "function" then
        local orig_start_up = Game.start_up
        Game.start_up = function(self, ...)
            M.apply_pre_startup(self)
            local r = orig_start_up(self, ...)
            collectgarbage("collect")
            return r
        end
    end
end

-- Periodic full collect (60s): stock nuGC stops the collector each frame,
-- so LUA garbage from transient UI can linger across a long run. Cheap
-- insurance; transition stepping above remains the primary mechanism.
local FULL_GC_INTERVAL = 60
local last_full_gc_time = 0

function M.on_update(G)
    if not G or not G.STATE then return end
    local tnow = now_sec()
    if tnow - last_full_gc_time >= FULL_GC_INTERVAL then
        last_full_gc_time = tnow
        collectgarbage("collect")
    end
    if G.STATE ~= cfg.last_state then
        local prev = cfg.last_state
        cfg.last_state = G.STATE
        local safe_states = G.STATES and (
            G.STATE == G.STATES.MENU or
            G.STATE == G.STATES.BLIND_SELECT or
            G.STATE == G.STATES.SHOP or
            G.STATE == G.STATES.ROUND_EVAL
        )
        if prev ~= nil and safe_states then
            local t = now_sec()
            if (t - cfg.last_gc_time) >= cfg.gc_transition_cooldown then
                cfg.last_gc_time = t
                cfg.transitions_cleaned = cfg.transitions_cleaned + 1
                collectgarbage("step", 200)
            end
        end
    end
end

function M.get_stats()
    return {
        force_1x = cfg.force_1x,
        disable_mipmaps_1x = cfg.disable_mipmaps_1x,
        images_loaded = cfg.images_loaded,
        mipmaps_stripped = cfg.mipmaps_stripped,
        transitions_cleaned = cfg.transitions_cleaned,
        lua_heap_kb = collectgarbage("count"),
    }
end

return M
