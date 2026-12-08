-- Live diagnostics, telemetry streaming (UDP), and deterministic soak runner.
--
-- Designed specifically for freeze-safe diagnostics:
--   - Streams compact JSON-line heartbeats over UDP to a host collector
--     (BANANA_DIAG_HOST=ip:port) so the last heartbeat before a freeze is
--     captured off-device without depending on exFAT writeback.
--   - Also supports local CSV + log file output when BANANA_DIAG_LOG / CSV are set.
--   - Optional deterministic seeded soak bot (BANANA_DIAG_MODE=soak) with zero
--     silent error swallowing.

local M = {}

local rumble = require("banana.rumble")
local memory = require("banana.memory")

local st = {
    enabled = false,
    mode = "passive",      -- "passive" | "soak"
    seed = "BANANA1",
    stake = 1,
    quit_after = 0,
    interval = 1.0,
    start_time = 0,
    last_emit = -10,
    seq = 0,
    udp = nil,
    host = nil,
    port = nil,
    log_path = nil,
    csv_path = nil,
    csv_header_written = false,
    bot_step_timer = 0,
    bot_actions = 0,
    bot_errors = 0,
    hands_played = 0,
    blinds_selected = 0,
    last_transition_key = nil,
}

local function now_sec()
    if love and love.timer and love.timer.getTime then
        return love.timer.getTime()
    end
    return os.clock()
end

local function read_proc_kv(path, keys)
    local out = {}
    local f = io.open(path, "r")
    if not f then return out end
    for line in f:lines() do
        local k, v = line:match("^([%w_]+):%s*(%d+)")
        if k and keys[k] then
            out[k] = tonumber(v)
        end
    end
    f:close()
    return out
end

local function sample_metrics()
    local proc = read_proc_kv("/proc/self/status", { VmRSS = true, VmHWM = true, Threads = true })
    local mem  = read_proc_kv("/proc/meminfo", { MemAvailable = true, Shmem = true })
    local gstats = (love and love.graphics and love.graphics.getStats) and love.graphics.getStats() or {}
    local rstats = rumble.get_stats()
    local mstats = memory.get_stats()

    local uptime = now_sec() - st.start_time
    local fps = (love and love.timer and love.timer.getFPS) and love.timer.getFPS() or 0
    local gstate = (G and G.STATE) or -1
    local gstage = (G and G.STAGE) or -1
    local ante = (G and G.GAME and G.GAME.round_resets and G.GAME.round_resets.ante) or 0
    local dollars = (G and G.GAME and G.GAME.dollars) or 0
    local hands = (G and G.GAME and G.GAME.current_round and G.GAME.current_round.hands_left) or -1

    local audio_sources = -1
    if love and love.audio and love.audio.getActiveSourceCount then
        local ok_a, cnt = pcall(love.audio.getActiveSourceCount)
        if ok_a then audio_sources = cnt end
    end
    local console = (G and G.CONTROLLER and G.CONTROLLER.GAMEPAD_CONSOLE) or ""
    local ok_d, disp = pcall(require, "banana.display")
    local disp_mode = (ok_d and disp and disp.get_layout and disp.get_layout().mode) or "single"
    local win_w, win_h = 0, 0
    if love and love.graphics and love.graphics.getDimensions then
        local ok_w, w, h = pcall(love.graphics.getDimensions)
        if ok_w then win_w, win_h = w or 0, h or 0 end
    end
    local ok_du, dual_mod = pcall(require, "banana.dual")
    local dstats = (ok_du and dual_mod and dual_mod.get_stats and dual_mod.get_stats()) or {}

    return {
        seq = st.seq,
        uptime = tonumber(string.format("%.2f", uptime)),
        fps = fps,
        display_mode = disp_mode,
        win_w = win_w,
        win_h = win_h,
        half_res_bg = dstats.half_res_bg and 1 or 0,
        touch_presses = dstats.touch_presses or 0,
        bar_taps = dstats.bar_taps or 0,
        rss_kb = proc.VmRSS or 0,
        hwm_kb = proc.VmHWM or 0,
        threads = proc.Threads or 0,
        mem_avail_kb = mem.MemAvailable or 0,
        shmem_kb = mem.Shmem or 0,
        lua_heap_kb = math.floor(mstats.lua_heap_kb or 0),
        tex_kb = math.floor((gstats.texturememory or 0) / 1024),
        canvases = gstats.canvases or 0,
        images = gstats.images or 0,
        drawcalls = gstats.drawcalls or 0,
        rumble_mode = rstats.mode,
        rumble_sent = rstats.calls_sent,
        rumble_suppressed = rstats.calls_suppressed,
        audio_sources = audio_sources,
        gamepad_console = console,
        stage = gstage,
        state = gstate,
        ante = ante,
        dollars = dollars,
        hands = hands,
        bot_actions = st.bot_actions,
        bot_errors = st.bot_errors,
    }
end

local function encode_json_flat(t)
    local parts = {}
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        local v = t[k]
        if type(v) == "number" then
            parts[#parts + 1] = string.format('"%s":%s', k, tostring(v))
        elseif type(v) == "boolean" then
            parts[#parts + 1] = string.format('"%s":%s', k, v and "true" or "false")
        else
            local s = tostring(v):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n')
            parts[#parts + 1] = string.format('"%s":"%s"', k, s)
        end
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

function M.log_event(kind, msg)
    if not st.enabled then return end
    local up = now_sec() - st.start_time
    local line = string.format("[%s %7.2f] %s: %s", os.date("%H:%M:%S"), up, kind, tostring(msg))
    if st.log_path then
        local f = io.open(st.log_path, "a")
        if f then
            f:write(line, "\n")
            f:flush()
            f:close()
        end
    end
    if st.udp then
        local payload = encode_json_flat({
            type = "event",
            uptime = tonumber(string.format("%.2f", up)),
            kind = kind,
            msg = tostring(msg),
        }) .. "\n"
        pcall(st.udp.send, st.udp, payload)
    end
end

local function emit_sample()
    st.seq = st.seq + 1
    local m = sample_metrics()
    if st.csv_path then
        local f = io.open(st.csv_path, "a")
        if f then
            if not st.csv_header_written then
                f:write("seq,uptime,fps,rss_kb,hwm_kb,threads,mem_avail_kb,shmem_kb,lua_heap_kb,tex_kb,canvases,images,drawcalls,rumble_sent,rumble_suppressed,stage,state,ante,dollars,hands,bot_actions,bot_errors\n")
                st.csv_header_written = true
            end
            f:write(string.format(
                "%d,%.2f,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d\n",
                m.seq, m.uptime, m.fps, m.rss_kb, m.hwm_kb, m.threads,
                m.mem_avail_kb, m.shmem_kb, m.lua_heap_kb, m.tex_kb,
                m.canvases, m.images, m.drawcalls, m.rumble_sent, m.rumble_suppressed,
                m.stage, m.state, m.ante, m.dollars, m.hands, m.bot_actions, m.bot_errors
            ))
            f:flush()
            f:close()
        end
    end
    if st.udp then
        m.type = "sample"
        pcall(st.udp.send, st.udp, encode_json_flat(m) .. "\n")
    end
end

local function has_active_lock()
    if not (G and G.CONTROLLER and G.CONTROLLER.locks) then return false end
    for _, v in pairs(G.CONTROLLER.locks) do
        if v then return true end
    end
    return false
end

-- Deterministic soak bot: advances splash -> seeded run -> blind -> play hand -> cash out -> shop -> next blind
local function step_soak_bot(dt)
    if not G or not G.STATES then return end
    -- Never fire actions while a screenwipe or controller lock is in flight
    if G.screenwipe or has_active_lock() then return end

    st.bot_step_timer = st.bot_step_timer + dt
    if st.bot_step_timer < 0.65 then return end
    st.bot_step_timer = 0

    local state_key = tostring(G.STAGE) .. ":" .. tostring(G.STATE)

    local ok, err = pcall(function()
        if G.STAGE == G.STAGES.MAIN_MENU and G.STATE == G.STATES.SPLASH then
            if st.last_transition_key ~= state_key and G.FUNCS and G.FUNCS.go_to_menu then
                st.last_transition_key = state_key
                G.FUNCS.go_to_menu()
                st.bot_actions = st.bot_actions + 1
                M.log_event("bot", "leave splash")
            end
        elseif G.STAGE == G.STAGES.MAIN_MENU and G.STATE == G.STATES.MENU then
            if st.last_transition_key ~= state_key and G.FUNCS and G.FUNCS.start_run then
                st.last_transition_key = state_key
                G.FUNCS.start_run(nil, { stake = st.stake, seed = st.seed })
                st.bot_actions = st.bot_actions + 1
                M.log_event("bot", "start seeded run " .. st.seed)
            end
        elseif G.STATE == G.STATES.BLIND_SELECT then
            if st.last_transition_key ~= state_key and G.GAME and G.GAME.blind_on_deck and G.P_BLINDS and G.FUNCS and G.FUNCS.select_blind then
                local tag = G.GAME.blind_on_deck
                local choice = G.GAME.round_resets and G.GAME.round_resets.blind_choices and G.GAME.round_resets.blind_choices[tag]
                if choice and G.P_BLINDS[choice] then
                    st.last_transition_key = state_key
                    G.FUNCS.select_blind({ config = { ref_table = G.P_BLINDS[choice] } })
                    st.blinds_selected = st.blinds_selected + 1
                    st.bot_actions = st.bot_actions + 1
                    M.log_event("bot", "select blind " .. tostring(choice))
                end
            end
        elseif G.STATE == G.STATES.SELECTING_HAND then
            st.last_transition_key = nil
            if G.hand and G.hand.cards and #G.hand.cards > 0 then
                if #G.hand.highlighted == 0 then
                    local count = math.min(5, #G.hand.cards)
                    for i = 1, count do
                        G.hand:add_to_highlighted(G.hand.cards[i], true)
                    end
                    st.bot_actions = st.bot_actions + 1
                    M.log_event("bot", "highlight " .. tostring(count) .. " cards")
                elseif G.FUNCS and G.FUNCS.play_cards_from_highlighted then
                    G.FUNCS.play_cards_from_highlighted()
                    st.hands_played = st.hands_played + 1
                    st.bot_actions = st.bot_actions + 1
                    M.log_event("bot", "play hand #" .. tostring(st.hands_played))
                end
            end
        elseif G.STATE == G.STATES.ROUND_EVAL then
            if st.last_transition_key ~= state_key and G.FUNCS and G.FUNCS.cash_out then
                st.last_transition_key = state_key
                G.FUNCS.cash_out({ config = {} })
                st.bot_actions = st.bot_actions + 1
                M.log_event("bot", "cash out")
            end
        elseif G.STATE == G.STATES.SHOP then
            if st.last_transition_key ~= state_key and G.FUNCS and G.FUNCS.toggle_shop then
                st.last_transition_key = state_key
                G.FUNCS.toggle_shop()
                st.bot_actions = st.bot_actions + 1
                M.log_event("bot", "leave shop")
            end
        elseif G.STATE == G.STATES.GAME_OVER then
            if st.last_transition_key ~= state_key and G.FUNCS and G.FUNCS.start_run then
                st.last_transition_key = state_key
                G.FUNCS.start_run(nil, { stake = st.stake, seed = st.seed })
                st.bot_actions = st.bot_actions + 1
                M.log_event("bot", "restart run after game over")
            end
        else
            st.last_transition_key = nil
        end
    end)

    if not ok then
        st.bot_errors = st.bot_errors + 1
        M.log_event("bot_error", tostring(err))
    end
end

function M.init(opts)
    opts = opts or {}
    st.enabled = not not opts.enabled
    if not st.enabled then return end

    st.mode = opts.mode or "passive"
    st.seed = opts.seed or "BANANA1"
    st.stake = tonumber(opts.stake) or 1
    st.quit_after = tonumber(opts.quit_after) or 0
    st.interval = math.max(0.25, tonumber(opts.interval) or 1.0)
    st.log_path = opts.log_path
    st.csv_path = opts.csv_path
    st.start_time = now_sec()

    if opts.udp_target and opts.udp_target ~= "" then
        local host, port = opts.udp_target:match("^([^:]+):(%d+)$")
        if host and port then
            local ok, socket = pcall(require, "socket")
            if ok and socket and (socket.udp4 or socket.udp) then
                local u = (socket.udp4 and socket.udp4()) or socket.udp()
                if u then
                    u:settimeout(0)
                    local pok, perr = u:setpeername(host, tonumber(port))
                    if pok then
                        st.udp = u
                        st.host = host
                        st.port = tonumber(port)
                    else
                        pcall(u.close, u)
                        M.log_event("diag_warn", "udp setpeername failed: " .. tostring(perr))
                    end
                else
                    M.log_event("diag_warn", "socket.udp() returned nil")
                end
            else
                M.log_event("diag_warn", "luasocket unavailable: " .. tostring(socket))
            end
        end
    end

    M.log_event("diag", string.format("init mode=%s seed=%s quit_after=%s rumble=%s",
        st.mode, st.seed, tostring(st.quit_after), rumble.get_mode()))
    emit_sample()
end

function M.on_update(dt)
    if not st.enabled then return end
    local t = now_sec()
    if (t - st.last_emit) >= st.interval then
        st.last_emit = t
        emit_sample()
    end
    if st.mode == "soak" then
        step_soak_bot(dt or 0.016)
    end
    if st.quit_after > 0 and (t - st.start_time) >= st.quit_after then
        M.log_event("diag", string.format("quit_after reached actions=%d hands=%d errors=%d",
            st.bot_actions, st.hands_played, st.bot_errors))
        emit_sample()
        if love and love.event and love.event.quit then
            love.event.quit(st.bot_errors > 0 and 2 or 0)
        end
    end
end

function M.on_error(msg)
    if st.enabled then
        M.log_event("lua_error", tostring(msg))
        emit_sample()
        if st.quit_after > 0 then
            -- Automated diagnostic run: exit non-zero immediately instead of hanging on error screen
            os.exit(2)
        end
    end
end

function M.on_quit()
    if st.enabled then
        M.log_event("diag", "clean quit")
        emit_sample()
    end
    if st.udp then
        pcall(st.udp.close, st.udp)
        st.udp = nil
    end
end

M._encode_json_flat = encode_json_flat

return M
