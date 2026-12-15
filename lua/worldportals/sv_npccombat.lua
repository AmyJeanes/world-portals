-- NPC combat

-- Lets NPCs shoot through portals. NPCs can't see through portals, so each shooter is given an invisible
-- stand-in enemy (an npc_bullseye, "the proxy") just in front of the portal, lined up with where the target
-- is seen through it. The NPC shoots at the proxy and the bullet carries on through the portal to the real
-- target. An NPC that can move also walks towards the proxy like any other enemy.

if not SERVER then return end

---@class wp_portalfire
---@field targets table<Entity, true>
---@field proxy Entity? the npc_bullseye, made on the first clear shot
---@field firing boolean has a clear shot right now
---@field portal linked_portal_door? debug overlay: the portal being shot through, nil with no shot to draw
---@field cross Vector? debug overlay: where the shot crosses that portal
---@field target_pos Vector? debug overlay: where the target was last seen
---@field from Vector? debug overlay: where the gun was on the last aim pass
---@field lost_at number? RealTime the clear shot was lost
---@field next_update number? RealTime of the next aim pass
---@field blocked table<linked_portal_door, table<Entity, number>>? portal -> target -> RealTime it traced blocked

---@class wp
---@field portalfire table<NPC, wp_portalfire>
---@field portalfire_count integer
---@field portalfire_grace number how long an NPC keeps firing at where its target was last seen

-- npc_bullseye's own spawnflags, which GMod has no names for
local SF_BULLSEYE_NONSOLID = 65536
local SF_BULLSEYE_NODAMAGE = 131072
-- The perfect-accuracy flag (1048576) is left off so the shooter keeps its normal spread
local BULLSEYE_FLAGS = bit.bor(SF_BULLSEYE_NONSOLID, SF_BULLSEYE_NODAMAGE)
-- So the NPC prefers the proxy over other enemies it notices on its own
local PROXY_PRIO = 99
-- The proxy sits this far in front of the portal, on the line from the gun to where the target appears
-- through it, so aiming at the proxy aims through the portal
local PROXY_FRONT = 16
-- At least this far from the gun too, or the NPC won't fire at it: a portal closer than that gives no shot
local PROXY_MIN_AHEAD = 16
-- A shot counts as reaching the target if it lands within the target's size plus this
local REACH_SLACK = 24
-- NPCs this close to a portal forget an enemy that just went through it
local TELEPORT_ENEMY_DROP_RANGE = 3000
-- How long to keep firing at where the target was last seen, the same as HL2's floor turret
local SUPPRESS_GRACE = 2
-- Limits on how much aiming the server does, so a huge fight can't slow it down. Past them ArmPortalFire refuses.
local MAX_SHOOTERS = 24
local MAX_TARGETS = 8
-- Aim 15 times a second rather than every tick: it looks the same and costs far less in a big fight
local UPDATE_INTERVAL = 1 / 15
-- A shot found blocked isn't traced again for this long, which saves traces with several targets and portals.
-- The shot currently being fired is still traced every pass, as it's never marked blocked while it's clear.
local BLOCKED_RETRY = 0.2
-- The NPC's own ai_ignoreplayers check can't tell the proxy stands in for a player, so check it here
local IGNORE_PLAYERS = GetConVar("ai_ignoreplayers")

-- Firing range for NPCs that shoot less far than they can see. Others fire as far as they can see.
local FIRE_RANGE = {
    npc_turret_floor = 1200, -- the floor turret's own range
}

-- The NPC's own range check measures to the proxy, which is always close, so the range to the real target is checked here
---@param shooter NPC
---@return number
function wp.PortalFireRange(shooter)
    return FIRE_RANGE[shooter:GetClass()] or shooter:GetMaxLookDistance()
end

-- Where the target appears through the portal (written into `seen_pos`), and how far along the line to it the
-- shot crosses the portal. nil if there's no shot through this portal.
---@param portal linked_portal_door
---@param exit linked_portal_door
---@param from Vector
---@param tcenter Vector
---@param range number
---@param seen_pos Vector receives the seen position when a line is returned
---@return number? t distance from `from` to where the line crosses the portal
---@return number? len distance from `from` to `seen_pos`
function wp.PortalShotLine(portal, exit, from, tcenter, range, seen_pos)
    -- Plain numbers, not Vectors: this is a hot path and every Vector is an allocation for the GC to collect
    local x, y, z = tcenter:Unpack()
    local sx, sy, sz = wp.UntransformPortalPosUnpacked(x, y, z, portal, exit)
    local fx, fy, fz = from:Unpack()
    local dx, dy, dz = sx - fx, sy - fy, sz - fz
    local len = math.sqrt(dx * dx + dy * dy + dz * dz)
    if len <= 1 or len > range then return nil end
    -- How far in front of the portal the gun and the seen position are. The line must go from in front to behind.
    local p = wp.CachePortalScalars(portal)
    local px, py, pz = p.WPPosX, p.WPPosY, p.WPPosZ
    local nx, ny, nz = p.WPFwdX, p.WPFwdY, p.WPFwdZ
    local lfx = (fx - px) * nx + (fy - py) * ny + (fz - pz) * nz
    local lsx = (sx - px) * nx + (sy - py) * ny + (sz - pz) * nz
    if (lsx - lfx) / len >= -1e-3 then return nil end
    local s = lfx / (lfx - lsx)
    if s <= 0 or s >= 1 then return nil end
    -- The spot where the line crosses the portal has to be inside the opening
    local cx, cy, cz = fx + dx * s - px, fy + dy * s - py, fz + dz * s - pz
    local ly = -(cx * p.WPRtX + cy * p.WPRtY + cz * p.WPRtZ)
    local lz = cx * p.WPUpX + cy * p.WPUpY + cz * p.WPUpZ
    local hw, hh = p.WPHalfW, p.WPHalfH
    if ly <= -hw or ly >= hw or lz <= -hh or lz >= hh then return nil end
    seen_pos:SetUnpacked(sx, sy, sz)
    return s * len, len
end

-- Reused for every trace rather than making a new table each time
---@type Trace
local SHOT_TRACE = { mask = MASK_SHOT }

-- Whether a shot from the gun towards the seen position goes through this portal and lands close enough to the target
---@param portal linked_portal_door
---@param shooter Entity
---@param from Vector
---@param seen_pos Vector
---@param tcenter Vector
---@param reach number
---@param mask MASK MASK_SHOT to check a shot, MASK_BLOCKLOS_AND_NPCS to check sight
---@return boolean
function wp.PortalShotReaches(portal, shooter, from, seen_pos, tcenter, reach, mask)
    SHOT_TRACE.start, SHOT_TRACE.endpos, SHOT_TRACE.filter, SHOT_TRACE.mask = from, seen_pos, shooter, mask
    local tr = util.TraceLine(SHOT_TRACE)
    return tr.WorldPortal == portal and tr.HitPos:DistToSqr(tcenter) <= reach * reach
end

wp.portalfire = wp.portalfire or {}
wp.portalfire_count = wp.portalfire_count or 0
wp.portalfire_grace = SUPPRESS_GRACE

---@param pos Vector
---@return Entity?
local function make_proxy(pos)
    local be = ents.Create("npc_bullseye")
    if not IsValid(be) then return end
    be:SetPos(pos)
    be:SetKeyValue("spawnflags", tostring(BULLSEYE_FLAGS))
    be:Spawn()
    be:Activate()
    return be
end

-- Also make the NPC forget it, or it keeps firing at the spot where the proxy was
---@param shooter NPC
---@param rec wp_portalfire
local function drop_proxy(shooter, rec)
    if IsValid(rec.proxy) then
        if IsValid(shooter) then
            if shooter:GetEnemy() == rec.proxy then shooter:SetEnemy(NULL) end
            shooter:ClearEnemyMemory(rec.proxy)
        end
        rec.proxy:Remove()
    end
    rec.proxy = nil
    rec.firing = false
    rec.portal, rec.lost_at, rec.target_pos = nil, nil, nil
end

---@param shooter NPC
---@param rec wp_portalfire
local function teardown(shooter, rec)
    drop_proxy(shooter, rec)
    if wp.portalfire[shooter] then
        wp.portalfire[shooter] = nil
        wp.portalfire_count = wp.portalfire_count - 1
    end
end

-- A dead player's entity stays valid at its death spot
---@param ent Entity
---@return boolean
local function target_dead(ent)
    if ent:IsPlayer() then return not ent:Alive() end
    if ent:IsNPC() or ent:IsNextBot() then return ent:Health() <= 0 end
    return false
end

-- Gun attachments on NPCs without a weapon, tried in order: "muzzle" on the helicopter and gunship, "eyes" on the turrets
local MUZZLE_ATTACHMENTS = { "muzzle", "muzzle_flash", "eyes" }

-- Where the NPC's bullets really start, which the aim line has to start from too. An NPC holding a weapon fires
-- from GetShootPos, not the weapon's muzzle. One without, like the floor turret, fires from its gun attachment,
-- well away from GetShootPos.
---@param shooter NPC
---@return Vector
local function shoot_origin(shooter)
    if not IsValid(shooter:GetActiveWeapon()) then
        for _, name in ipairs(MUZZLE_ATTACHMENTS) do
            local a = shooter:LookupAttachment(name)
            if a and a > 0 then
                local at = shooter:GetAttachment(a)
                if at then return at.Pos end
            end
        end
    end
    return shooter:GetShootPos()
end

-- Possible shots found in each aim pass, reused between passes to save allocations
---@class wp_shot
---@field target Entity
---@field portal linked_portal_door
---@field t number distance from the gun to where the shot crosses the portal; the nearest is tried first
---@field len number distance from the gun to the seen position
---@field seen_pos Vector
---@field center Vector
---@field reach number
---@type wp_shot[]
local shots = {}
local SEEN_POS = Vector()
local AIM = Vector()

---@param shooter NPC
---@param rec wp_portalfire
---@param now number RealTime
local function update_shooter(shooter, rec, now)
    -- An NPC that picked the real target as its enemy without seeing it directly aims at the target's real
    -- position, which is wrong through a portal, and never switches to the proxy. Make it forget the target.
    local cur = shooter:GetEnemy()
    if IsValid(cur) and rec.targets[cur] and not shooter:Visible(cur) then
        shooter:SetEnemy(NULL)
        shooter:ClearEnemyMemory(cur)
    end
    local from = shoot_origin(shooter)
    local range = wp.PortalFireRange(shooter)
    -- Forget blocked shots that are due another try
    local blocked = rec.blocked
    if blocked then
        for portal, bp in pairs(blocked) do
            for target, failed in pairs(bp) do
                if now - failed >= BLOCKED_RETRY then bp[target] = nil end
            end
            if next(bp) == nil then blocked[portal] = nil end
        end
    end
    local ignore_players = IGNORE_PLAYERS ~= nil and IGNORE_PLAYERS:GetBool()
    -- First collect every target and portal pair that lines up. No traces in this loop, just cheap checks, so the
    -- costlier traces below only run on the nearest shots. Only the first n entries of `shots` are from this pass;
    -- any after that are left over from earlier passes and ignored.
    local n = 0
    for target in pairs(rec.targets) do
        if not IsValid(target) then
            rec.targets[target] = nil
        elseif not target_dead(target) and not (ignore_players and target:IsPlayer()) then
            local tcenter = target:WorldSpaceCenter()
            local reach = target:BoundingRadius() + REACH_SLACK
            for _, portal in ipairs(wp.portals) do
                -- A portal can be listed for a moment before its networked getters exist
                local exit = portal.GetExit and portal:GetExit()
                if IsValid(portal) and IsValid(exit)
                    and portal:GetOpen() and portal:GetEnableTeleport() then
                    local t, len = wp.PortalShotLine(portal, exit, from, tcenter, range, SEEN_POS)
                    -- Room for the proxy in front of the portal while still far enough from the gun to fire at
                    if t and len and t >= PROXY_FRONT + PROXY_MIN_AHEAD then
                        n = n + 1
                        -- Refill an entry from an earlier pass if there is one, rather than making a new table.
                        -- seen_pos is copied either way, as SEEN_POS is overwritten by the next pair.
                        local shot = shots[n]
                        if shot then
                            shot.target, shot.portal, shot.t, shot.len, shot.center, shot.reach = target, portal, t, len, tcenter, reach
                            shot.seen_pos:Set(SEEN_POS)
                        else
                            shots[n] = { target = target, portal = portal, t = t, len = len, seen_pos = Vector(SEEN_POS), center = tcenter, reach = reach }
                        end
                    end
                end
            end
        end
    end

    if next(rec.targets) == nil then
        teardown(shooter, rec)
        return
    end

    -- Try the nearest first and stop at the first clear one, so usually only one trace is needed
    ---@type wp_shot?
    local best
    while true do
        ---@type wp_shot?
        local pick
        local pick_t = math.huge
        for i = 1, n do
            local shot = shots[i]
            if shot.t < pick_t then pick, pick_t = shot, shot.t end
        end
        if not pick then break end
        local bp = blocked and blocked[pick.portal]
        if not (bp and bp[pick.target]) then
            if wp.PortalShotReaches(pick.portal, shooter, from, pick.seen_pos, pick.center, pick.reach, MASK_SHOT) then
                best = pick
                break
            end
            -- Blocked, so skip it on the next few passes
            if not blocked then blocked = {}; rec.blocked = blocked end
            if not bp then bp = {}; blocked[pick.portal] = bp end
            bp[pick.target] = now
        end
        pick.t = math.huge
    end

    if best then
        -- On the gun's line to the seen position, just in front of the portal, as the NPC can't see past it
        local seen_pos = best.seen_pos
        local aim_frac = (best.t - PROXY_FRONT) / best.len
        AIM:SetUnpacked(from.x + (seen_pos.x - from.x) * aim_frac, from.y + (seen_pos.y - from.y) * aim_frac,
            from.z + (seen_pos.z - from.z) * aim_frac)
        if not IsValid(rec.proxy) then rec.proxy = make_proxy(AIM) end
        local proxy = rec.proxy
        if IsValid(proxy) then
            proxy:SetPos(AIM)
            if shooter:Disposition(proxy) ~= D_HT then
                shooter:AddEntityRelationship(proxy, D_HT, PROXY_PRIO)
            end
            rec.firing = true
            rec.lost_at = nil
            -- For the debug overlay. The crossing point's Vector is reused, as this runs on every aim pass.
            local cross_frac = best.t / best.len
            local cross = rec.cross or Vector()
            cross:SetUnpacked(from.x + (seen_pos.x - from.x) * cross_frac, from.y + (seen_pos.y - from.y) * cross_frac,
                from.z + (seen_pos.z - from.z) * cross_frac)
            rec.portal, rec.cross, rec.from, rec.target_pos = best.portal, cross, from, best.center
            return
        end
        rec.firing = false
        rec.portal, rec.from = nil, from
    else
        -- If the NPC can now see a target directly, drop the proxy at once, or its high priority keeps the NPC
        -- firing at the old spot. Otherwise keep firing where the target was last seen for a short while.
        if IsValid(rec.proxy) then
            local direct = false
            for target in pairs(rec.targets) do
                if IsValid(target) and not target_dead(target) and shooter:Visible(target) then
                    direct = true
                    break
                end
            end
            if direct then
                drop_proxy(shooter, rec)
            else
                rec.lost_at = rec.lost_at or RealTime()
                if RealTime() - rec.lost_at >= SUPPRESS_GRACE then
                    drop_proxy(shooter, rec)
                end
            end
        end
        rec.firing = false
        rec.from = from
    end
end

hook.Add("Think", "WorldPortals_NPCCombat", function()
    if next(wp.portalfire) == nil then return end
    local now = RealTime()
    for shooter, rec in pairs(wp.portalfire) do
        if not IsValid(shooter) then
            teardown(shooter, rec)
        elseif now >= (rec.next_update or 0) then
            rec.next_update = now + UPDATE_INTERVAL
            update_shooter(shooter, rec, now)
        end
    end
end)

hook.Add("EntityRemoved", "WorldPortals_NPCCombat", function(ent)
    local rec = wp.portalfire[ent]
    if rec then teardown(ent, rec) end
    for shooter, srec in pairs(wp.portalfire) do
        if srec.targets[ent] then
            srec.targets[ent] = nil
            if next(srec.targets) == nil then teardown(shooter, srec) end
        end
    end
end)

-- When something goes through a portal, nearby NPCs still targeting it would aim at its new position, which
-- can be in any direction from here. Make them forget it straight away, before they notice it's gone.
---@param portal linked_portal_door
---@param ent Entity
hook.Add("wp-teleport", "WorldPortals_NPCCombat", function(portal, ent)
    if not (IsValid(portal) and IsValid(ent)) then return end
    if not (ent:IsPlayer() or ent:IsNPC() or ent:IsNextBot()) then return end
    for _, npc in ipairs(wp.FindNPCsInRange(portal:GetPos(), TELEPORT_ENEMY_DROP_RANGE)) do
        if npc:GetEnemy() == ent then
            npc:SetEnemy(NULL)
            npc:ClearEnemyMemory(ent)
        end
    end
end)

-- Whether ArmPortalFire would accept this shooter and target: already armed, or under the shooter and target limits
---@api
---@param shooter NPC
---@param target Entity
---@return boolean
function wp.CanArmPortalFire(shooter, target)
    local rec = wp.portalfire[shooter]
    if not rec then return wp.portalfire_count < MAX_SHOOTERS end
    if rec.targets[target] then return true end
    local n = 0
    for _ in pairs(rec.targets) do n = n + 1 end
    return n < MAX_TARGETS
end

-- Make `shooter` fire at `target` through any open portal that lines up. Safe to call repeatedly. With
-- several targets it fires at the one with the nearest clear shot.
---@api
---@param shooter NPC
---@param target Entity
---@return boolean armed
function wp.ArmPortalFire(shooter, target)
    if not (IsValid(shooter) and shooter:IsNPC() and IsValid(target)) then return false end
    if not wp.CanArmPortalFire(shooter, target) then return false end
    local rec = wp.portalfire[shooter]
    if not rec then
        -- Spread shooters' aim passes out so they don't all land on the same frame
        rec = { targets = {}, firing = false, next_update = RealTime() + math.Rand(0, UPDATE_INTERVAL) }
        wp.portalfire[shooter] = rec
        wp.portalfire_count = wp.portalfire_count + 1
    end
    rec.targets[target] = true
    return true
end

-- Stop `shooter` firing through portals, or with `target`, stop it firing at just that one
---@api
---@param shooter NPC
---@param target Entity?
function wp.DisarmPortalFire(shooter, target)
    local rec = wp.portalfire[shooter]
    if not rec then return end
    if target ~= nil then
        rec.targets[target] = nil
        if next(rec.targets) ~= nil then return end
    end
    teardown(shooter, rec)
end

-- Whether `shooter` has a clear through-portal shot right now
---@api
---@param shooter NPC
---@return boolean
function wp.IsPortalFiring(shooter)
    local rec = wp.portalfire[shooter]
    return rec ~= nil and rec.firing == true
end
