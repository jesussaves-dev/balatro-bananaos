-- Long-run leak/perf cleanup, adapted from the PortMaster Balatro port
-- (ports/balatro/balatro/patches/particle_cleanup.lua + cpu_opt.lua by
-- nkahoang, Guandor, juanvillacortac; PortMaster-New is MIT-licensed).
-- Reimplemented here in BananaOS compat style; semantics preserved.
--
-- Stock Balatro leaks orphans that accumulate over a long run:
--   * Blind:defeat spawns Particles and only sets max=0 up to its 1.3s
--     teardown (never :remove()s them).
--   * Spent emitters (max=0, pulse done, no live particles) and emitters
--     whose role.major was removed stay in G.MOVEABLES forever.
--   * REMOVED objects linger in G.I.* lists when remove paths race.
--   * Every Card creates children.shadow (a Moveable) that drawing never
--     reads (shadows use G.shared_shadow); ~1 dead entry per card.
--   * Card:set_sprites with a soul_pos legendary leaves the previous
--     floating_sprite Sprite in G.MOVEABLES.
--   * Deck/discard align_cards redoes identical layout every frame while
--     the pile is settled.
--
-- Disable everything with BANANA_PERF_CLEANUP=off.
-- NOT adopted from PortMaster: idle Card:update skip for settled pile
-- cards (dual-screen strip reads card state every frame; risk not worth
-- the marginal gain), DynaText glyph reuse (our pixel-font path shows a
-- flat ~10MB Lua heap), FPS-cap UI (vsync already caps), rumble/achievements
-- (not applicable; rumble is a hard kernel bug on this device).

local cfg = {
    enabled = true,
    reap_interval = 2.0,
    particle_cap = 48,
    stats = { reaped = 0, trimmed = 0, shadows_dropped = 0, sprites_dropped = 0, align_skipped = 0 },
}

local M = {}

local function env_off()
    return os.getenv("BANANA_PERF_CLEANUP") == "off"
end

function M.configure(opts)
    if opts and opts.enabled ~= nil then cfg.enabled = opts.enabled end
end

function M.get_stats()
    return {
        reaped = cfg.stats.reaped,
        trimmed = cfg.stats.trimmed,
        shadows_dropped = cfg.stats.shadows_dropped,
        sprites_dropped = cfg.stats.sprites_dropped,
        align_skipped = cfg.stats.align_skipped,
    }
end

local function is_particles(obj)
    local P = _G.Particles
    return P ~= nil and obj ~= nil and getmetatable(obj) == P
end

local function is_spent_emitter(obj)
    if not is_particles(obj) or obj.REMOVED then return false end
    if obj.max ~= 0 then return false end
    if (obj.pulsed or 0) < (obj.pulse_max or 0) then return false end
    if obj.particles and #obj.particles > 0 then return false end
    return true
end

local function is_orphan_emitter(obj)
    if not is_particles(obj) or obj.REMOVED then return false end
    local major = obj.role and obj.role.major
    return major ~= nil and major.REMOVED == true
end

-- Test surface: pure predicates + reap over injected lists.
M._is_spent_emitter = is_spent_emitter
M._is_orphan_emitter = is_orphan_emitter

local function strip_from_list(list, obj)
    if type(list) ~= "table" then return end
    for k, v in pairs(list) do
        if v == obj then
            if type(k) == "number" then table.remove(list, k) else list[k] = nil end
            return
        end
    end
end

local function compact_removed(list)
    if type(list) ~= "table" then return end
    for i = #list, 1, -1 do
        local obj = list[i]
        if not obj or obj.REMOVED then table.remove(list, i) end
    end
    for k, obj in pairs(list) do
        if type(k) ~= "number" and (not obj or obj.REMOVED) then list[k] = nil end
    end
end

local function trim_emitter_particles(obj)
    local particles = obj.particles
    if type(particles) ~= "table" then return end
    local extra = #particles - cfg.particle_cap
    if extra <= 0 then return end
    for i = 1, cfg.particle_cap do particles[i] = particles[i + extra] end
    for i = cfg.particle_cap + 1, #particles do particles[i] = nil end
    cfg.stats.trimmed = cfg.stats.trimmed + extra
end

local function remove_particles_from(node)
    if not node or type(node.children) ~= "table" then return end
    local found = {}
    for _, child in pairs(node.children) do
        if is_particles(child) and not child.REMOVED then found[#found + 1] = child end
    end
    for i = 1, #found do pcall(function() found[i]:remove() end) end
    if node.children.particles then node.children.particles = nil end
end
M._remove_particles_from = remove_particles_from

local function reap(G)
    if type(G.MOVEABLES) ~= "table" then return end
    local doomed = {}
    for _, obj in pairs(G.MOVEABLES) do
        if not obj then
            -- skip holes
        elseif obj.REMOVED then
            doomed[#doomed + 1] = obj
        elseif is_spent_emitter(obj) or is_orphan_emitter(obj) then
            doomed[#doomed + 1] = obj
        elseif is_particles(obj) then
            trim_emitter_particles(obj)
        end
    end
    for i = 1, #doomed do
        local obj = doomed[i]
        if obj.REMOVED then
            strip_from_list(G.MOVEABLES, obj)
            if G.I then
                strip_from_list(G.I.MOVEABLE, obj)
                strip_from_list(G.I.SPRITE, obj)
                strip_from_list(G.I.CARD, obj)
            end
        else
            if pcall(function() obj:remove() end) then
                cfg.stats.reaped = cfg.stats.reaped + 1
            end
        end
    end
    if G.I then
        compact_removed(G.I.MOVEABLE)
        compact_removed(G.I.SPRITE)
        compact_removed(G.I.CARD)
        compact_removed(G.I.UIBOX)
        compact_removed(G.I.NODE)
    end
    if G.STAGE_OBJECTS and G.STAGE then compact_removed(G.STAGE_OBJECTS[G.STAGE]) end
end
M._reap = reap

local next_reap_at = 0

function M.on_update(dt)
    if not cfg.enabled then return end
    local G = _G.G
    if not G or not G.TIMERS then return end
    local now = G.TIMERS.REAL or 0
    if now >= next_reap_at then
        next_reap_at = now + cfg.reap_interval
        pcall(reap, G)
    end
end

local installed = false

local function drop_unused_card_shadow(card)
    local shadow = card and card.children and card.children.shadow
    if not shadow then return end
    pcall(function() shadow:remove() end)
    card.children.shadow = nil
    cfg.stats.shadows_dropped = cfg.stats.shadows_dropped + 1
end
M._drop_unused_card_shadow = drop_unused_card_shadow

local function install_cardarea_cache()
    local CardArea = _G.CardArea
    if not CardArea or type(CardArea.align_cards) ~= "function" then return false end
    if CardArea._banana_align_hooked then return true end
    CardArea._banana_align_hooked = true
    local orig = CardArea.align_cards
    function CardArea:align_cards(...)
        local G = _G.G
        local pile = G and (self == G.deck or self == G.discard) and (self.shuffle_amt or 0) == 0
        if not pile then return orig(self, ...) end
        local c = self._banana_pile_align
        local stable = c and c.count == #self.cards
            and c.x == self.T.x and c.y == self.T.y and c.w == self.T.w and c.h == self.T.h
        if stable then
            for i = 1, #self.cards do
                local card = self.cards[i]
                if card.states.drag.is or card.facing == "front" or not card.STATIONARY then
                    stable = false
                    break
                end
            end
        end
        if stable then
            cfg.stats.align_skipped = cfg.stats.align_skipped + 1
            return
        end
        local result = orig(self, ...)
        c = c or {}
        c.count, c.x, c.y, c.w, c.h = #self.cards, self.T.x, self.T.y, self.T.w, self.T.h
        self._banana_pile_align = c
        return result
    end
    return true
end

function M.install()
    if installed or env_off() then
        if env_off() then cfg.enabled = false end
        return
    end
    installed = true

    local Card = _G.Card
    if Card and type(Card.init) == "function" then
        local orig_init = Card.init
        function Card:init(...)
            local r = orig_init(self, ...)
            drop_unused_card_shadow(self)
            return r
        end
    end
    if Card and type(Card.load) == "function" then
        local orig_load = Card.load
        function Card:load(...)
            local r = orig_load(self, ...)
            drop_unused_card_shadow(self)
            return r
        end
    end
    if Card and type(Card.set_sprites) == "function" then
        local orig_ss = Card.set_sprites
        function Card:set_sprites(_center, _front, ...)
            if _center and _center.soul_pos and self.children and self.children.floating_sprite then
                pcall(function() self.children.floating_sprite:remove() end)
                self.children.floating_sprite = nil
                cfg.stats.sprites_dropped = cfg.stats.sprites_dropped + 1
            end
            return orig_ss(self, _center, _front, ...)
        end
    end

    local Particles = _G.Particles
    if Particles and type(Particles.fade) == "function" then
        local orig_fade = Particles.fade
        function Particles:fade(delay, to)
            if (to or 1) >= 1 then self.max = 0 end
            return orig_fade(self, delay, to)
        end
    end

    local Blind = _G.Blind
    if Blind and type(Blind.set_blind) == "function" then
        local orig_sb = Blind.set_blind
        function Blind:set_blind(blind, reset, silent)
            if not reset then remove_particles_from(self) end
            return orig_sb(self, blind, reset, silent)
        end
    end
    if Blind and type(Blind.defeat) == "function" then
        local orig_def = Blind.defeat
        function Blind:defeat(...)
            remove_particles_from(self)
            local result = orig_def(self, ...)
            local G = _G.G
            if G and G.E_MANAGER and _G.Event then
                G.E_MANAGER:add_event(_G.Event({
                    trigger = "after", blockable = false, blocking = false, delay = 1.3,
                    func = function()
                        remove_particles_from(self)
                        return true
                    end,
                }))
            end
            return result
        end
    end

    install_cardarea_cache()
end

return M
