-- Safe vibration manager for BananaOS (RG DS / RG DS Plus).
--
-- Background (verified from BananaOS 0.6.0.1 kernel source):
--   rocknix-singleadc-joypad.c:989 calls mutex_lock(&joypad->lock) inside
--   rumble_play_effect(), which Linux ff-memless invokes under
--   spin_lock_irqsave(&dev->event_lock) (atomic/softirq context).
--   Balatro's functions/common_events.lua:1153 calls joystick:setVibration()
--   every frame (60 Hz) whenever G.F_RUMBLE is non-nil.
--
-- Therefore:
--   - mode = "off" (DEFAULT on BananaOS): never calls joystick:setVibration(),
--     keeps G.F_RUMBLE = nil so kernel EV_FF is never triggered.
--   - mode = "safe" (explicit opt-in for fixed kernels / desktop): wraps
--     setVibration with deadband, deduplication, minimum interval coalescing
--     (default 150 ms), magnitude clamping, and guaranteed stop-on-exit.

local M = {}

local state = {
    mode = "off",           -- "off" | "safe" | "passthrough"
    min_interval = 0.15,    -- seconds between kernel FF updates in "safe" mode
    deadband = 0.05,        -- magnitudes below this collapse to 0
    max_magnitude = 0.8,    -- upper clamp
    last_time = -1,
    last_left = 0,
    last_right = 0,
    wrapped_mt = false,
    orig_set_vibration = nil,
    stats = {
        calls_total = 0,
        calls_sent = 0,
        calls_suppressed = 0,
        last_left = 0,
        last_right = 0,
    },
}

local function now_sec()
    if love and love.timer and love.timer.getTime then
        return love.timer.getTime()
    end
    return os.clock()
end

local function clamp(v, lo, hi)
    v = tonumber(v) or 0
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function quantize(v)
    v = clamp(v, 0, state.max_magnitude)
    if v < state.deadband then
        return 0
    end
    -- Quantize to 5% steps to avoid spamming kernel FF on tiny float decay
    return math.floor(v * 20 + 0.5) / 20
end

function M.configure(opts)
    opts = opts or {}
    if opts.mode then
        state.mode = opts.mode
    end
    if opts.min_interval then
        state.min_interval = math.max(0.05, tonumber(opts.min_interval) or 0.15)
    end
    if opts.deadband then
        state.deadband = clamp(opts.deadband, 0, 0.5)
    end
    if opts.max_magnitude then
        state.max_magnitude = clamp(opts.max_magnitude, 0, 1)
    end
end

function M.get_mode()
    return state.mode
end

function M.get_stats()
    return {
        mode = state.mode,
        calls_total = state.stats.calls_total,
        calls_sent = state.stats.calls_sent,
        calls_suppressed = state.stats.calls_suppressed,
        last_left = state.stats.last_left,
        last_right = state.stats.last_right,
    }
end

-- Pure decision function (unit-testable without LÖVE joystick userdata)
function M.evaluate(left, right, duration, t)
    state.stats.calls_total = state.stats.calls_total + 1

    if state.mode == "off" then
        state.stats.calls_suppressed = state.stats.calls_suppressed + 1
        return false, 0, 0, duration
    end

    if state.mode == "passthrough" then
        local l = clamp(left, 0, 1)
        local r = clamp(right, 0, 1)
        state.stats.calls_sent = state.stats.calls_sent + 1
        state.stats.last_left = l
        state.stats.last_right = r
        return true, l, r, duration
    end

    -- "safe" mode: quantize, deduplicate, and rate-limit
    local l = quantize(left)
    local r = quantize(right)
    local stopping = (l == 0 and r == 0)
    local was_active = (state.last_left > 0 or state.last_right > 0)

    if l == state.last_left and r == state.last_right then
        state.stats.calls_suppressed = state.stats.calls_suppressed + 1
        return false, l, r, duration
    end

    t = t or now_sec()
    -- Always allow immediate stop when transitioning from active -> 0,
    -- otherwise enforce min_interval to prevent rapid kernel FF churn.
    if not (stopping and was_active) and state.last_time >= 0 and (t - state.last_time) < state.min_interval then
        state.stats.calls_suppressed = state.stats.calls_suppressed + 1
        return false, l, r, duration
    end

    state.last_time = t
    state.last_left = l
    state.last_right = r
    state.stats.calls_sent = state.stats.calls_sent + 1
    state.stats.last_left = l
    state.stats.last_right = r
    return true, l, r, duration
end

function M.reset_stats()
    state.last_time = -1
    state.last_left = 0
    state.last_right = 0
    state.stats.calls_total = 0
    state.stats.calls_sent = 0
    state.stats.calls_suppressed = 0
    state.stats.last_left = 0
    state.stats.last_right = 0
end

function M.wrap_joystick(js)
    if not js then return end
    local mt = getmetatable(js)
    if not mt or state.wrapped_mt then return end
    local idx = type(mt.__index) == "table" and mt.__index or mt
    if type(idx.setVibration) ~= "function" then return end

    state.orig_set_vibration = idx.setVibration
    idx.setVibration = function(self, left, right, duration)
        local send, l, r, dur = M.evaluate(left, right, duration)
        if not send then
            return true
        end
        if dur ~= nil then
            return state.orig_set_vibration(self, l, r, dur)
        end
        return state.orig_set_vibration(self, l, r)
    end
    state.wrapped_mt = true
end

function M.install_hooks()
    if love and love.joystick and love.joystick.getJoysticks then
        for _, js in ipairs(love.joystick.getJoysticks()) do
            M.wrap_joystick(js)
        end
    end
end

function M.apply_game_flags(G)
    if not G then return end
    if state.mode == "off" then
        G.F_RUMBLE = nil
        if G.SETTINGS then
            G.SETTINGS.rumble = 0
        end
    else
        G.F_RUMBLE = 1
    end
end

function M.stop_all()
    if state.mode == "off" then
        return
    end
    if not (love and love.joystick and love.joystick.getJoysticks) then
        return
    end
    local fn = state.orig_set_vibration
    for _, js in ipairs(love.joystick.getJoysticks()) do
        if fn then
            pcall(fn, js, 0, 0)
        elseif js.setVibration then
            pcall(js.setVibration, js, 0, 0)
        end
    end
    state.last_left = 0
    state.last_right = 0
end

return M
