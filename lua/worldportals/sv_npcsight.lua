-- NPC sight

-- NPCs can't see through portals. This looks through open portals for them, and when one sees something it
-- hates on the other side, it starts shooting at it through the portal or comes through after it.

local cv_enabled = CreateConVar("worldportals_npc_sight", "1", FCVAR_ARCHIVE,
    "World Portals - let NPCs notice and fire at disliked targets seen through open portals")

-- How often HL2 NPCs look for players
local SCAN_INTERVAL = 0.15
-- How far from each side of a portal to look. NPCs see 2048 units by default.
local SIGHT_MAX_RANGE = 3000
-- How long a pair keeps going after it was last seen through a portal
local SIGHT_FORGET = 4
-- A pair already going is only traced again this often, which saves traces in a big fight
local RECHECK_INTERVAL = 1
-- A blocked pair isn't traced again for this long
local BLOCKED_RECHECK = 0.5
-- A trace counts as reaching the target if it ends within the target's size plus this
local REACH_SLACK = 24
-- The mask the engine's own NPC sight uses. Plain MASK_BLOCKLOS goes straight through every prop and NPC.
local SIGHT_MASK = MASK_BLOCKLOS_AND_NPCS
-- ai_ignoreplayers doesn't change who an NPC hates, so it's checked here
local IGNORE_PLAYERS = GetConVar("ai_ignoreplayers")
-- Made in sv_npcpursuit.lua, and looked up on the first scan so it doesn't matter which file loads first
---@type ConVar?
local cv_pursuit

-- NPC -> target -> when it was last seen through a portal. Only pairs started here are stopped here.
---@type table<NPC, table<Entity, number>>
local seen = {}

-- NPC -> target -> when the way through was last found blocked
---@type table<NPC, table<Entity, number>>
local blocked = {}

-- Filled in by wp.PortalShotLine, and reused to save allocations
local SEEN_POS = Vector()

---@param ent Entity
---@return boolean
local function valid_target(ent)
    if not IsValid(ent) or ent:IsFlagSet(FL_NOTARGET) then return false end
    if ent:IsPlayer() then
        ---@cast ent Player
        if IGNORE_PLAYERS ~= nil and IGNORE_PLAYERS:GetBool() then return false end
        return ent:Alive()
    end
    return ent:IsNPC() and ent:Health() > 0
end

local MOVE_CAPS = bit.bor(CAP_MOVE_GROUND, CAP_MOVE_FLY)
-- Has a gun, or can't move, like the floor turret (which has no ranged attack flag). A melee NPC would walk up to
-- the aim proxy and swing at thin air. CAP_INNATE_RANGE_ATTACK1 isn't counted: on a headcrab it's the leap.
---@param npc NPC
---@return boolean
local function can_fire(npc)
    local caps = npc:CapabilitiesGet()
    return bit.band(caps, CAP_WEAPON_RANGE_ATTACK1) ~= 0 or bit.band(caps, MOVE_CAPS) == 0
end

-- Whether the NPC could walk through a portal after something
---@param npc NPC
---@return boolean
local function can_walk(npc)
    return bit.band(npc:CapabilitiesGet(), CAP_MOVE_GROUND) ~= 0
end

-- Sets `npc` going for each of `targets` it can see through `portal`: firing if it shoots, coming through if it walks
---@param npc NPC
---@param portal linked_portal_door
---@param exit linked_portal_door
---@param targets Entity[]
---@param centers Vector[] the centre of each target
---@param now number RealTime
---@param chase boolean whether NPCs that walk are sent through
local function look(npc, portal, exit, targets, centers, now, chase)
    local eye = npc:EyePos()
    local range = wp.PortalFireRange(npc)
    local fires, chases = can_fire(npc), chase and can_walk(npc)
    local s, b = seen[npc], blocked[npc]
    for i, target in ipairs(targets) do
        local seen_at, blocked_at = s and s[target], b and b[target]
        local seen_recently = seen_at and now - seen_at < RECHECK_INTERVAL
        -- Blocked times are kept per pair, not per portal. One set earlier in this same scan came from another
        -- portal, so this portal is still tried.
        local still_blocked = blocked_at and blocked_at ~= now and now - blocked_at < BLOCKED_RECHECK
        -- Only hated targets count: an NPC runs from one it fears
        if target ~= npc and not seen_recently and not still_blocked
            and wp.PortalShotLine(portal, exit, eye, centers[i], range, SEEN_POS)
            and npc:Disposition(target) == D_HT then
            -- A shooter over ArmPortalFire's limits isn't armed, but can still come through
            local arm = fires and wp.CanArmPortalFire(npc, target)
            if arm or chases then
                local reach = target:BoundingRadius() + REACH_SLACK
                if not wp.PortalShotReaches(portal, npc, eye, SEEN_POS, centers[i], reach, SIGHT_MASK) then
                    if not b then b = {}; blocked[npc] = b end
                    b[target] = now
                else
                    if arm then wp.ArmPortalFire(npc, target) end
                    if chases then wp.PursueThroughPortal(npc, target, portal) end
                    if not s then s = {}; seen[npc] = s end
                    s[target] = now
                    if b then b[target] = nil end
                end
            end
        end
    end
end

local function scan()
    local now = RealTime()
    cv_pursuit = cv_pursuit or GetConVar("worldportals_npc_pursuit")
    local chase = cv_pursuit ~= nil and cv_pursuit:GetBool()

    -- Gathered once a scan, and only if a portal has an NPC nearby
    ---@type Player[]?
    local players

    for _, portal in ipairs(wp.portals) do
        local exit = portal.GetExit and portal:GetExit()
        if IsValid(portal) and IsValid(exit) and portal:GetOpen() and portal:GetEnableTeleport() then
            ---@type NPC[]
            local lookers = {}
            for _, npc in ipairs(wp.FindNPCsInRange(portal:GetPos(), SIGHT_MAX_RANGE)) do
                if can_fire(npc) or (chase and can_walk(npc)) then lookers[#lookers + 1] = npc end
            end
            if #lookers > 0 then
                if not players then
                    ---@type Player[]
                    local list = {}
                    for _, ply in ipairs(player.GetAll()) do
                        if valid_target(ply) then list[#list + 1] = ply end
                    end
                    players = list
                end
                ---@type Entity[]
                local targets = {}
                for _, ply in ipairs(players) do targets[#targets + 1] = ply end
                for _, npc in ipairs(wp.FindNPCsInRange(exit:GetPos(), SIGHT_MAX_RANGE)) do
                    if valid_target(npc) then targets[#targets + 1] = npc end
                end
                ---@type Vector[]
                local centers = {}
                for i, target in ipairs(targets) do centers[i] = target:WorldSpaceCenter() end

                for _, npc in ipairs(lookers) do look(npc, portal, exit, targets, centers, now, chase) end
            end
        end
    end

    for shooter, s in pairs(seen) do
        for target, seen_at in pairs(s) do
            if not IsValid(shooter) or not IsValid(target) or now - seen_at >= SIGHT_FORGET then
                if IsValid(shooter) then wp.DisarmPortalFire(shooter, target) end
                s[target] = nil
            end
        end
        if next(s) == nil then seen[shooter] = nil end
    end
    for shooter, b in pairs(blocked) do
        for target, blocked_at in pairs(b) do
            if not IsValid(shooter) or not IsValid(target) or now - blocked_at >= BLOCKED_RECHECK then
                b[target] = nil
            end
        end
        if next(b) == nil then blocked[shooter] = nil end
    end
end

local scan_next = 0
hook.Add("Think", "WorldPortals_NPCSight", function()
    if not cv_enabled:GetBool() then
        for shooter, s in pairs(seen) do
            if IsValid(shooter) then
                for target in pairs(s) do wp.DisarmPortalFire(shooter, target) end
            end
            seen[shooter] = nil
        end
        for shooter in pairs(blocked) do blocked[shooter] = nil end
        return
    end
    local now = RealTime()
    if now < scan_next then return end
    scan_next = now + SCAN_INTERVAL
    scan()
end)
