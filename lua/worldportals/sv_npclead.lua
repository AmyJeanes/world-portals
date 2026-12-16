-- NPC lead

-- The engine's routes have no links through a portal, so an NPC can't head for somewhere on the other side by
-- itself. wp.LeadThroughPortal takes it there: its own route up to the front of the portal, then a short forced
-- walk into the opening, where the portal's touch teleports it. This only does the walking. It doesn't decide
-- who goes through, or why.

local UPDATE_INTERVAL = 0.2
-- Close enough to the portal to start walking across
local CROSS_RANGE = 120
-- How far below the bottom of the opening it can be standing and still step in, the same as an NPC's own step
local STEP_UP = 18
-- Aim the approach this far in front of the portal, so it arrives facing the opening
local APPROACH_STANDOFF = 40
-- Not getting any closer for this long: stop steering and leave it to its own AI
local APPROACH_STALL = 3
-- While stalled, try again this often in case the way has cleared
local APPROACH_RETRY = 6
-- Where there's no route all the way, walk it in hops the engine can still manage without one (its limit is 600)
local MAX_HOP = 500
-- Shorter hops to try when the longest has no route either
local HOP_FRACTIONS = { 1, 0.66, 0.4 }
-- Aim the walk across this far past the portal, so it carries right through
local CROSS_DEPTH = 48
-- Where there's no floor that far past it, such as just inside a doorway, aim only this far
local CROSS_DEPTH_SHALLOW = 16
-- Give the walk across again this often
local CROSS_REISSUE = 0.5
-- The walk across made no headway for this long, so teleport it through instead
local CROSS_GIVEUP = 1.2
-- After crossing, the portal it came out of won't take it back for this long, so its first step doesn't
-- carry it straight back in
local REENTRY_GRACE = 3
-- Within this of the portal only the nearest NPC walks across at a time, so a crowd doesn't jam the opening
local CROWD_RANGE = 200
-- At a shut portal, ask for it to be opened at random gaps in this range
local ASK_GAP_MIN, ASK_GAP_MAX = 0.7, 1.4
-- Keep asking for a random time in this range, then give the portal up
local ASK_TIME_MIN, ASK_TIME_MAX = 3, 4
-- A portal that's being opened gets this long past the time it was said to take before it's asked for again
local OPEN_SLACK = 1

---@class wp_npc_lead
---@field portal linked_portal_door
---@field steered boolean? another addon is moving it, through wp-npcleadmove
---@field ordered boolean? this file has given it a walk order
---@field approach_best number? the nearest it has got to the portal on the way there
---@field approach_progress number? RealTime it last got nearer
---@field arrived boolean? it has got to the front of the portal, and stayed close since
---@field crossing boolean? walking across the portal
---@field cross_best number? the nearest it has got to the portal while walking across
---@field cross_progress number? RealTime it last got nearer while walking across
---@field last_cross number? RealTime the walk across was last given
---@field give_up_at number? RealTime to stop asking for a shut portal to be opened
---@field next_ask number? RealTime to ask for it to be opened again
---@field opening_until number? RealTime a portal that's being opened should be open by

---@type table<NPC, wp_npc_lead>
local leads = {}

-- NPC -> the portal it just came out of, which won't take it back until `expires`
---@type table<Entity, { portal: linked_portal_door, expires: number }>
local no_reentry = setmetatable({}, { __mode = "k" })

-- Portals that were given up on -> the NPC that found it wouldn't open. Nothing is led through one of these
-- until it will take that NPC, so a group doesn't queue up to each find out for itself.
---@type table<linked_portal_door, NPC>
local blocked = {}

-- True only during this file's own SetSchedule and NavSetGoalPos calls
local ordering = false

-- Whether world-portals is in the middle of giving an NPC a movement order. It's only true during that call, so
-- it's for addons that wrap the engine's movement functions, like SetSchedule and NavSetGoalPos, to reroute
-- NPCs. They should pass these orders on unchanged: the walk across a portal aims past it, and a reroute would
-- take the NPC somewhere else.
---@api
---@return boolean
function wp.IsOrderingNPC()
    return ordering
end

-- The floor under a point, or nil if there's none close below it. The real trace, as this wants the actual
-- geometry rather than whatever a portal shows.
---@param p Vector
---@return Vector?
local function floor_at(p)
    local tr = util.RealTraceLine({ start = p + Vector(0, 0, 60), endpos = p - Vector(0, 0, 150), mask = MASK_NPCSOLID })
    if tr.Hit and not tr.StartSolid then return tr.HitPos + Vector(0, 0, 2) end
    return nil
end

---@param npc NPC
---@param sched integer
local function order(npc, sched)
    ordering = true
    npc:SetSchedule(sched)
    ordering = false
end

-- Whether the NPC's own route reaches `pos`, which also sets it as where the route goes
---@param npc NPC
---@param pos Vector
---@return boolean
local function routes_to(npc, pos)
    ordering = true
    local ok = npc:NavSetGoalPos(pos)
    ordering = false
    return ok
end

---@param npc NPC
---@param lead wp_npc_lead
---@param pos Vector
local function go(npc, lead, pos)
    lead.ordered = true
    npc:SetLastPosition(pos)
    order(npc, SCHED_FORCED_GO_RUN)
end

---@param npc NPC
---@return boolean
local function going(npc)
    return npc:IsCurrentSchedule(SCHED_FORCED_GO_RUN)
end

---@param npc NPC
local function stand(npc)
    if not npc:IsCurrentSchedule(SCHED_IDLE_STAND) then order(npc, SCHED_IDLE_STAND) end
end

-- Tell an addon that was moving it that it's no longer needed
---@param npc NPC
---@param lead wp_npc_lead
local function release(npc, lead)
    if not lead.steered then return end
    lead.steered = nil
    hook.Run("wp-npcleadmove", npc, lead.portal, nil)
end

---@param npc NPC
---@param lead wp_npc_lead
local function stop(npc, lead)
    leads[npc] = nil
    release(npc, lead)
    -- Drop the walk it was given, so it goes back to its own AI rather than carrying on to the portal
    if lead.ordered and going(npc) then npc:ClearSchedule() end
end

-- Whether the portal would take this NPC right now, asked the same way its touch does
---@param portal linked_portal_door
---@param npc NPC
---@return boolean
local function passable(portal, npc)
    if not portal:GetOpen() or not portal:GetEnableTeleport() then return false end
    return hook.Run("wp-shouldtp", portal, npc) ~= false
end

-- Whether this is the nearest of the NPCs being led through this portal. The lowest index wins a tie.
---@param npc NPC
---@param portal linked_portal_door
---@param ppos Vector
---@param mydist number
---@return boolean
local function frontmost(npc, portal, ppos, mydist)
    for other, lead in pairs(leads) do
        if other ~= npc and lead.portal == portal and IsValid(other) then
            local od = other:WorldSpaceCenter():Distance(ppos)
            if od < mydist - 0.5 or (od <= mydist + 0.5 and other:EntIndex() < npc:EntIndex()) then
                return false
            end
        end
    end
    return true
end

-- The next place to walk it to on the way: the spot in front of the portal if its own route reaches that,
-- otherwise the furthest hop towards it that a route does reach, or nil if nothing does
---@param npc NPC
---@param pos Vector
---@param standoff Vector
---@return Vector?
local function next_leg(npc, pos, standoff)
    if routes_to(npc, standoff) then return standoff end
    local to = standoff - pos
    to.z = 0
    local far = to:Length()
    if far <= CROSS_RANGE then return nil end
    to:Normalize()
    local reach = math.min(far - 1, MAX_HOP)
    for _, frac in ipairs(HOP_FRACTIONS) do
        local step = reach * frac
        local hop = step >= CROSS_RANGE and floor_at(pos + to * step)
        if hop and routes_to(npc, hop) then return hop end
    end
    return nil
end

---@param npc NPC
---@param lead wp_npc_lead
---@param pos Vector
---@param ppos Vector
---@param fwd Vector
---@param dist number
---@param now number
local function approach(npc, lead, pos, ppos, fwd, dist, now)
    lead.crossing = nil
    local best, progress = lead.approach_best, lead.approach_progress
    if not best or not progress or dist < best - 8 then
        progress = now
        lead.approach_best, lead.approach_progress = dist, now
    end
    if now - progress > APPROACH_STALL then
        -- Stalled: leave it be, but forget the stall now and then so a way that has opened up gets tried
        release(npc, lead)
        if now - progress > APPROACH_RETRY then lead.approach_best, lead.approach_progress = nil, nil end
        return
    end
    local standoff = ppos + fwd * APPROACH_STANDOFF
    standoff = floor_at(standoff) or standoff
    -- wp-npcleadmove(npc, portal, pos): return true to move the NPC to pos yourself, for somewhere this can't
    -- route on its own. Repeated while it's on the way; pos is nil once your help is no longer needed.
    if hook.Run("wp-npcleadmove", npc, lead.portal, standoff) then
        lead.steered = true
        return
    end
    release(npc, lead)
    -- Only pick a new leg once the last one is done, so a route in progress isn't restarted
    if going(npc) then return end
    local leg = next_leg(npc, pos, standoff)
    if leg then go(npc, lead, leg) end
end

-- At the portal and it's open: walk it into the opening for the portal's touch to teleport it, or teleport
-- it directly if the walk gets nowhere
---@param npc NPC
---@param lead wp_npc_lead
---@param ppos Vector
---@param fwd Vector
---@param dist number
---@param now number
---@param past boolean its middle is already past the portal
local function cross(npc, lead, ppos, fwd, dist, now, past)
    local portal = lead.portal
    -- Something moved by setting its position never sets off the touch, so once it's past, send it through directly
    if past then
        portal:TeleportEntityThrough(npc)
        return
    end
    local best, progress = lead.cross_best, lead.cross_progress
    if not lead.crossing or not best or not progress or dist < best - 2 then
        best, progress = dist, now
    end
    lead.crossing, lead.cross_best, lead.cross_progress = true, best, progress
    if not lead.last_cross or now - lead.last_cross > CROSS_REISSUE then
        lead.last_cross = now
        local z = npc:GetPos().z
        local target = Vector(ppos.x - fwd.x * CROSS_DEPTH, ppos.y - fwd.y * CROSS_DEPTH, z)
        if not floor_at(target) then
            target = Vector(ppos.x - fwd.x * CROSS_DEPTH_SHALLOW, ppos.y - fwd.y * CROSS_DEPTH_SHALLOW, z)
        end
        go(npc, lead, target)
    end
    if now - progress > CROSS_GIVEUP then portal:TeleportEntityThrough(npc) end
end

-- At a shut portal: stand there and ask for it to be opened now and then. Returns false once it's time to give up.
---@param npc NPC
---@param lead wp_npc_lead
---@param now number
---@return boolean
local function wait_at_shut(npc, lead, now)
    lead.crossing = nil
    if lead.opening_until then
        if now < lead.opening_until + OPEN_SLACK then return true end
        lead.opening_until = nil
    end
    lead.give_up_at = lead.give_up_at or (now + math.Rand(ASK_TIME_MIN, ASK_TIME_MAX))
    if now >= lead.give_up_at then return false end
    if now >= (lead.next_ask or 0) then
        lead.next_ask = now + math.Rand(ASK_GAP_MIN, ASK_GAP_MAX)
        -- wp-npcopenportal(portal, npc): an NPC is waiting at a portal that won't take it. If you open it, return
        -- how many seconds that takes.
        local open = hook.Run("wp-npcopenportal", lead.portal, npc)
        if isnumber(open) and open > 0 then
            lead.opening_until = now + open
            lead.give_up_at = nil
        end
    end
    stand(npc)
    return true
end

-- The portal won't open: stop everything being led through it, and lead nothing more through it until it will
-- take this NPC
---@param npc NPC
---@param portal linked_portal_door
local function give_up(npc, portal)
    blocked[portal] = npc
    for other, lead in pairs(leads) do
        if lead.portal == portal then stop(other, lead) end
    end
end

---@param npc NPC
---@param lead wp_npc_lead
---@param now number
local function update(npc, lead, now)
    local portal = lead.portal
    local pos, ppos, fwd = npc:GetPos(), portal:GetPos(), portal:GetForward()
    local center = npc:WorldSpaceCenter()
    local dist = center:Distance(ppos)

    -- Near the portal only the nearest crosses at a time; the rest stand and wait their turn
    if dist < CROWD_RANGE and not frontmost(npc, portal, ppos, dist) then
        lead.crossing = nil
        release(npc, lead)
        stand(npc)
        return
    end

    -- Where its middle and feet are as the portal sees them: x is how far in front, y across the opening, z up it
    local rel, feet = portal:WorldToLocal(center), portal:WorldToLocal(pos)
    local mins, maxs = portal:GetCollisionBounds()
    -- It has to be able to step up into the opening. While there's still a gap to the portal, it can be lower by
    -- what a steep ramp would rise over that gap. Standing anywhere up the opening is fine, as it can drop in.
    local drop = STEP_UP + math.max(feet.x - npc:OBBMaxs().x, 0)
    local near = dist <= CROSS_RANGE and feet.z >= mins.z - drop and feet.z <= maxs.z
    -- It only crosses from close in front. From behind the portal, or from another floor, it has to make its
    -- way round first.
    if not near then lead.arrived = nil elseif rel.x > 0 then lead.arrived = true end
    -- Once it has, its middle being past the portal inside the opening means it's on its way through
    local past = lead.arrived == true and rel.x <= 0 and rel.y >= mins.y and rel.y <= maxs.y
    if not lead.arrived or (rel.x <= 0 and not past) then
        approach(npc, lead, pos, ppos, fwd, dist, now)
        return
    end
    release(npc, lead)

    -- Just out of this portal, which won't take it back for a moment: wait that out rather than treat it as shut
    local came_out = no_reentry[npc]
    if came_out and came_out.portal == portal and now < came_out.expires then
        lead.crossing = nil
        stand(npc)
        return
    end
    if not passable(portal, npc) then
        if not wait_at_shut(npc, lead, now) then give_up(npc, portal) end
        return
    end
    -- Open now, but let it finish opening before walking into it
    if lead.opening_until and now < lead.opening_until then return end
    lead.give_up_at, lead.next_ask, lead.opening_until = nil, nil, nil

    cross(npc, lead, ppos, fwd, dist, now, past)
end

-- Walk `npc` up to `portal` and through it. It keeps at it, waiting at a shut portal for it to open, until it
-- goes through or is stopped. Returns false for an NPC that can't walk, and for a portal that has turned out not
-- to open. Safe to call repeatedly.
---@api
---@param npc NPC
---@param portal linked_portal_door
---@return boolean led
function wp.LeadThroughPortal(npc, portal)
    if not (IsValid(npc) and npc:IsNPC() and IsValid(portal)) then return false end
    if bit.band(npc:CapabilitiesGet(), CAP_MOVE_GROUND) == 0 or blocked[portal] then return false end
    local lead = leads[npc]
    if lead and lead.portal == portal then return true end
    if lead then stop(npc, lead) end
    leads[npc] = { portal = portal }
    return true
end

-- Stop leading `npc` through a portal, leaving it to its own AI
---@api
---@param npc NPC
function wp.StopLeadingThroughPortal(npc)
    local lead = leads[npc]
    if lead then stop(npc, lead) end
end

-- The portal `npc` is being led through, if any
---@api
---@param npc NPC
---@return linked_portal_door?
function wp.GetPortalLead(npc)
    local lead = leads[npc]
    return lead and lead.portal or nil
end

-- Whether NPCs have given up on `portal` because it wouldn't open. It stays that way until it opens.
---@api
---@param portal linked_portal_door
---@return boolean
function wp.IsPortalBlockedForNPCs(portal)
    return blocked[portal] ~= nil
end

---@param portal linked_portal_door
---@param ent Entity
hook.Add("wp-shouldtp", "WorldPortals_NPCLead", function(portal, ent)
    local r = no_reentry[ent]
    if not r then return end
    if RealTime() >= r.expires then
        no_reentry[ent] = nil
        return
    end
    if r.portal == portal then return false end
end)

-- Finish the moment it goes through, rather than on the next update, so its old route is gone before it can
-- walk by it on the other side
---@param portal linked_portal_door
---@param ent Entity
hook.Add("wp-teleport", "WorldPortals_NPCLead", function(portal, ent)
    local lead = leads[ent]
    if not lead then return end
    local npc = ent --[[@as NPC]]
    leads[npc] = nil
    release(npc, lead)
    -- Through some other portal: no longer on its way, so just let it go
    if portal ~= lead.portal then return end
    npc:ClearSchedule()
    -- The move order's speed carries over the teleport and slides it sideways until its AI steers again
    npc:SetMoveVelocity(vector_origin)
    local exit = portal:GetExit()
    if IsValid(exit) then
        no_reentry[npc] = { portal = exit --[[@as linked_portal_door]], expires = RealTime() + REENTRY_GRACE }
    end
end)

-- The NPCs to update this pass, reused between passes to save allocations. Copied first, as the hooks an
-- update runs can start or stop other leads.
---@type NPC[]
local batch = {}

local next_update = 0
hook.Add("Think", "WorldPortals_NPCLead", function()
    if next(leads) == nil and next(blocked) == nil then return end
    local now = RealTime()
    if now < next_update then return end
    next_update = now + UPDATE_INTERVAL
    -- A blocked portal is tried again once it will take the NPC that gave up on it. If that NPC is gone, the
    -- next one to come along finds out afresh.
    for portal, npc in pairs(blocked) do
        if not IsValid(portal) or not IsValid(npc) or npc:Health() <= 0 or passable(portal, npc) then
            blocked[portal] = nil
        end
    end
    local n = 0
    for npc in pairs(leads) do
        n = n + 1
        batch[n] = npc
    end
    for i = 1, n do
        local npc = batch[i]
        batch[i] = nil
        -- Missing if an earlier one's update stopped it
        local lead = leads[npc]
        if lead then
            if not IsValid(npc) then
                leads[npc] = nil
            elseif npc:Health() <= 0 or not IsValid(lead.portal) then
                stop(npc, lead)
            else
                update(npc, lead, now)
            end
        end
    end
end)
