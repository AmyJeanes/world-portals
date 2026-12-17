-- NPC pursuit

-- NPCs can't find their own way through a portal, so one that's after something on the other side never gets
-- there by itself. This sends it through, once it has nothing better to do, such as shooting at its target
-- through the portal.

local cv_pursuit = CreateConVar("worldportals_npc_pursuit", "1", FCVAR_ARCHIVE,
    "World Portals - let NPCs go through portals after enemies they see through them or watch go through them")
local cv_follow = CreateConVar("worldportals_npc_follow", "1", FCVAR_ARCHIVE,
    "World Portals - let squad followers go through portals after their player")

local UPDATE_INTERVAL = 0.2
-- A chase is forgotten this long after it was last asked for. Each sighting through the portal asks again.
local FORGET = 8
-- Getting this much nearer the portal also puts off forgetting it
local PROGRESS = 32
-- An NPC that had a shot through the portal this recently is left to shoot rather than walked through
local SHOT_GRACE = 1.5
-- Most NPCs going after something at once, so a horde can't slow the server down
local MAX_PURSUITS = 32
-- Once a portal that wouldn't open does, each NPC waits a random time in this range, so a group doesn't all rush
-- it together
local RESUME_MIN, RESUME_MAX = 0.4, 2.5
-- When something goes through a portal, NPCs this near the portal that were after it react
local REACT_RANGE = 3000
-- A player's followers this near the portal go through after them
local FOLLOW_RANGE = 2000
-- ai_ignoreplayers doesn't change who an NPC hates, so it's checked here
local IGNORE_PLAYERS = GetConVar("ai_ignoreplayers")

---@class wp_npc_pursuit
---@field target Entity
---@field portal linked_portal_door the target is on the other side of this
---@field follow boolean it follows the target rather than hunting it
---@field started_here boolean? a follower this file started, which the follow setting stops
---@field forget_at number RealTime it's forgotten, unless it's asked for again
---@field nearest number? the nearest it has got to the portal
---@field shot_at number? RealTime it last had a shot through the portal
---@field blocked boolean? the portal wouldn't open when last looked at
---@field resume_at number? RealTime it can be walked again, once a portal that wouldn't open has
---@field leading boolean? this file has it being led

---@type table<NPC, wp_npc_pursuit>
local pursuits = {}
local count = 0

---@param ent Entity
---@return boolean
local function alive(ent)
    if not IsValid(ent) then return false end
    -- A dead player's entity stays valid
    if ent:IsPlayer() then return ent --[[@as Player]]:Alive() end
    return ent:Health() > 0
end

-- Whether it can see the target without a portal. The engine's sight test has no range of its own, so it's
-- limited to how far the NPC looks.
---@param npc NPC
---@param target Entity
---@return boolean
local function sees(npc, target)
    local far = npc:GetMaxLookDistance()
    return npc:GetPos():DistToSqr(target:GetPos()) <= far * far and npc:Visible(target)
end

-- Stops the walk, if this file started it and it's still the one going
---@param npc NPC
---@param rec wp_npc_pursuit
local function stop_walk(npc, rec)
    if not rec.leading then return end
    rec.leading = nil
    if IsValid(npc) and wp.GetPortalLead(npc) == rec.portal then wp.StopLeadingThroughPortal(npc) end
end

---@param npc NPC
---@param rec wp_npc_pursuit
local function finish(npc, rec)
    pursuits[npc] = nil
    count = count - 1
    stop_walk(npc, rec)
end

-- Whether it still has a reason to go after its target
---@param npc NPC
---@param rec wp_npc_pursuit
---@param now number
---@return boolean
local function wants(npc, rec, now)
    local target = rec.target
    if rec.follow then
        if rec.started_here and not cv_follow:GetBool() then return false end
        return npc:Disposition(target) == D_LI
    end
    if now >= rec.forget_at or target:IsFlagSet(FL_NOTARGET) then return false end
    if target:IsPlayer() and IGNORE_PLAYERS ~= nil and IGNORE_PLAYERS:GetBool() then return false end
    return npc:Disposition(target) == D_HT
end

-- Whether the firing code is aiming this NPC at the target, in which case its enemy is left to that
---@param npc NPC
---@param target Entity
---@return boolean
local function armed(npc, target)
    local fire = wp.portalfire[npc]
    return fire ~= nil and fire.targets[target] == true
end

-- Whether it has, or just had, a shot at something through a portal
---@param npc NPC
---@param rec wp_npc_pursuit
---@param now number
---@return boolean
local function has_shot(npc, rec, now)
    if wp.IsPortalFiring(npc) then
        rec.shot_at = now
        return true
    end
    return rec.shot_at ~= nil and now - rec.shot_at < SHOT_GRACE
end

-- Whether it's fighting someone else it can see
---@param npc NPC
---@param target Entity
---@return boolean
local function busy(npc, target)
    local enemy = npc:GetEnemy()
    if not IsValid(enemy) or enemy == target or not (enemy:IsPlayer() or enemy:IsNPC()) then return false end
    -- The stand-in it aims at to shoot through a portal isn't someone else
    local fire = wp.portalfire[npc]
    if fire and fire.proxy == enemy then return false end
    return sees(npc, enemy)
end

-- Whether its target is on its way through to it. Two NPCs after each other would otherwise both go through and
-- swap sides, over and over. Only one waits: the one with the higher entity index.
---@param npc NPC
---@param rec wp_npc_pursuit
---@return boolean
local function coming(npc, rec)
    local target = rec.target
    local other = pursuits[target]
    if not other or other.target ~= npc or other.portal ~= rec.portal:GetExit() then return false end
    return wp.GetPortalLead(target --[[@as NPC]]) == other.portal and npc:EntIndex() > target:EntIndex()
end

-- Whether to leave it where it is for now
---@param npc NPC
---@param rec wp_npc_pursuit
---@param now number
---@return boolean
local function held(npc, rec, now)
    if wp.IsPortalBlockedForNPCs(rec.portal) then
        rec.blocked = true
        return true
    end
    if rec.blocked then
        rec.blocked = nil
        rec.resume_at = now + math.Rand(RESUME_MIN, RESUME_MAX)
    end
    if rec.resume_at and now < rec.resume_at then return true end
    rec.resume_at = nil
    -- A follower isn't held back to fight
    if rec.follow then return false end
    return has_shot(npc, rec, now) or busy(npc, rec.target) or coming(npc, rec)
end

---@param npc NPC
---@param rec wp_npc_pursuit
---@param now number
local function update(npc, rec, now)
    local target, portal = rec.target, rec.portal
    -- Once it can see the target without the portal, its own AI can take it from there
    if not alive(target) or not IsValid(portal) or not wants(npc, rec, now) or sees(npc, target) then
        finish(npc, rec)
        return
    end
    local dist = npc:GetPos():Distance(portal:GetPos())
    if not rec.nearest or dist < rec.nearest - PROGRESS then
        rec.nearest = dist
        -- With the setting off this doesn't count, so the chases the sight scan started run out
        if cv_pursuit:GetBool() then rec.forget_at = math.max(rec.forget_at, now + FORGET) end
    end

    if held(npc, rec, now) or not wp.LeadThroughPortal(npc, portal) then
        stop_walk(npc, rec)
        return
    end
    local started = not rec.leading
    rec.leading = true
    -- A follower isn't given an enemy. One set firing at the target has the firing code's stand-in for an enemy,
    -- which is left alone.
    if rec.follow or armed(npc, target) then return end
    if started then npc:SetEnemy(target) end
    -- Remember the target at the portal rather than where it really is, which is somewhere else entirely. That
    -- keeps it from forgetting the target and points its own chase the same way as the walk.
    npc:UpdateEnemyMemory(target, portal:GetPos())
end

-- Send `npc` through `portal` after `target`, which is on the other side. The target is someone it hates, or
-- someone it likes and is to follow. It's walked through whenever it has nothing better to do, such as shooting
-- at the target through the portal, until it gets there or can see the target without the portal. A chase after
-- an enemy is also forgotten a few seconds after it was last asked for, so keep calling this to keep one going.
-- Returns false if it was refused.
---@api
---@param npc NPC
---@param target Entity
---@param portal linked_portal_door
---@return boolean pursuing
function wp.PursueThroughPortal(npc, target, portal)
    if not (IsValid(npc) and npc:IsNPC() and IsValid(portal) and alive(target)) or npc == target then return false end
    local rec = pursuits[npc]
    if rec then
        -- One at a time: what it's already after comes first
        if rec.target ~= target or rec.portal ~= portal then return false end
        rec.forget_at = RealTime() + FORGET
        -- Asked for from outside this file now, so the follow setting no longer stops it
        rec.started_here = nil
        return true
    end
    if count >= MAX_PURSUITS or bit.band(npc:CapabilitiesGet(), CAP_MOVE_GROUND) == 0 then return false end
    local disp = npc:Disposition(target)
    if (disp ~= D_HT and disp ~= D_LI) or sees(npc, target) then return false end
    -- wp-npcpursue(npc, target, portal): an NPC is about to start going through the portal after the target.
    -- Return false to stop it.
    if hook.Run("wp-npcpursue", npc, target, portal) == false then return false end
    local now = RealTime()
    pursuits[npc] = { target = target, portal = portal, forget_at = now + FORGET, follow = disp == D_LI }
    -- One just set firing at the target gets a moment to find its shot before it's walked anywhere
    if armed(npc, target) then pursuits[npc].shot_at = now end
    count = count + 1
    return true
end

-- Stop `npc` going through a portal after its target
---@api
---@param npc NPC
function wp.StopPortalPursuit(npc)
    local rec = pursuits[npc]
    if rec then finish(npc, rec) end
end

-- The NPCs following `ply` around, read from the engine's squads: the built-in player squad, which only works in
-- single player, and the squad per player that the Followers Mod addon gives its NPCs.
---@api
---@param ply Player
---@return NPC[]
function wp.PlayerFollowers(ply)
    ---@type NPC[]
    local out = {}
    for _, squad in ipairs({ "player_squad", "playersquad_" .. ply:Nick() .. ply:EntIndex() }) do
        ---@type NPC[]
        local members = ai.GetSquadMembers(squad) or {}
        for _, npc in ipairs(members) do
            if IsValid(npc) then out[#out + 1] = npc end
        end
    end
    return out
end

---@param portal linked_portal_door
---@param ent Entity
---@param new_pos Vector
hook.Add("wp-teleport", "WorldPortals_NPCPursuit", function(portal, ent, new_pos)
    local rec = pursuits[ent]
    if rec and portal == rec.portal then
        local npc, target = ent --[[@as NPC]], rec.target
        -- It's through. The walk ends itself on the way through, and stopping it here first would get in the way.
        pursuits[npc] = nil
        count = count - 1
        -- Where the target really is is right again, so its own AI takes over from here
        if IsValid(target) and not rec.follow then
            wp.DisarmPortalFire(npc, target)
            npc:SetEnemy(target)
            npc:UpdateEnemyMemory(target, target:GetPos())
        end
    elseif rec then
        -- Through some other portal, so it's no longer on its way
        finish(ent --[[@as NPC]], rec)
    end
    -- Chases after the one that went through. By their own portal, it's still ahead of them. By any other, it has
    -- come back or gone on somewhere else.
    for npc, r in pairs(pursuits) do
        if r.target == ent and portal == r.portal then
            r.forget_at = RealTime() + FORGET
        elseif r.target == ent then
            finish(npc, r)
        end
    end

    if not (ent:IsPlayer() or ent:IsNPC() or ent:IsNextBot()) then return end
    local ppos = portal:GetPos()
    -- NPCs that were after it would aim at its new position, which can be in any direction from here. Make them
    -- forget it straight away, before they notice it's gone, and send them through after it. Not the ones it came
    -- out nearer to than the portal is: to them it has only moved.
    local chase = cv_pursuit:GetBool()
    for _, npc in ipairs(wp.FindNPCsInRange(ppos, REACT_RANGE)) do
        local pos = npc:GetPos()
        if npc:GetEnemy() == ent and pos:DistToSqr(ppos) < pos:DistToSqr(new_pos) then
            npc:SetEnemy(NULL)
            npc:ClearEnemyMemory(ent)
            if chase then wp.PursueThroughPortal(npc, ent, portal) end
        end
    end
    if ent:IsPlayer() and cv_follow:GetBool() then
        ---@cast ent Player
        for _, npc in ipairs(wp.PlayerFollowers(ent)) do
            local pos = npc:GetPos()
            local dist = pos:DistToSqr(ppos)
            local near = dist < FOLLOW_RANGE * FOLLOW_RANGE and dist < pos:DistToSqr(new_pos)
            if near and not pursuits[npc] then
                wp.PursueThroughPortal(npc, ent, portal)
                local follow = pursuits[npc]
                if follow then follow.started_here = true end
            end
        end
    end
end)

-- The NPCs to update this pass, reused between passes to save allocations. Copied first, as the hooks an update
-- runs can start or stop other chases.
---@type NPC[]
local batch = {}

local next_update = 0
hook.Add("Think", "WorldPortals_NPCPursuit", function()
    if count == 0 then return end
    local now = RealTime()
    if now < next_update then return end
    next_update = now + UPDATE_INTERVAL
    local n = 0
    for npc in pairs(pursuits) do
        n = n + 1
        batch[n] = npc
    end
    for i = 1, n do
        local npc = batch[i]
        batch[i] = nil
        -- Missing if an earlier one's update ended it
        local rec = pursuits[npc]
        if rec and (not IsValid(npc) or npc:Health() <= 0) then
            finish(npc, rec)
        elseif rec then
            update(npc, rec, now)
        end
    end
end)
