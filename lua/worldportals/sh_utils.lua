-- Utils

---@param y number
---@param x number
---@return number
local function arctan2(y, x)
    if ((x ~= 0) or (y ~= 0)) then
        if (math.abs(x) >= math.abs(y)) then
            if (x >= 0) then
                return math.atan(y / x)
            elseif (y >= 0) then
                return math.atan(y / x) + math.pi
            else
                return math.atan(y / x) - math.pi
            end
        elseif (y >= 0) then
            return math.pi / 2 - math.atan(x / y)
        else
            return -math.pi / 2 - math.atan(x / y)
        end
    else
        return 0.0
    end
end

-- Checks if a given position and view angle is looking at another position
---@param portal linked_portal_door
---@param portal_pos Vector
---@param view_pos Vector
---@param view_ang Angle
---@param view_fov number
function wp.IsLookingAt( portal, portal_pos, view_pos, view_ang, view_fov )
    local radius = math.max(portal:BoundingRadius(), portal:GetThickness())
    local dx = portal_pos.x - view_pos.x
    local dy = portal_pos.y - view_pos.y
    local dz = portal_pos.z - view_pos.z
    
    local distSqr = dx * dx + dy * dy + dz * dz
    local aimVec = view_ang:Forward()
    if ((distSqr > (radius^2)) and (distSqr > 0)) then
        local dist = math.sqrt(distSqr)
        local dirDotAim = (dx * aimVec.x + dy * aimVec.y + dz * aimVec.z) / dist
        local aimLenSqr = aimVec:LengthSqr()
        local crossLen = math.sqrt(math.max(aimLenSqr - dirDotAim * dirDotAim, 0))
        local viewRadius = arctan2(radius / dist, math.sqrt(1 - radius^2 / distSqr)) * 180 / math.pi
        local viewOffset = arctan2(crossLen, dirDotAim) * 180 / math.pi

        if (viewOffset <= ((view_fov*1.5) / 2 + viewRadius)) then
            return true
        end
    else
        -- Inside the bounding sphere the cone test breaks down, so render
        -- unless the portal is fully behind the view (using its oriented
        -- extent, not the sphere radius which overstates thin portals).
        local extent = (math.abs(portal:GetWidth()     * portal:GetRight():Dot(aimVec))
                      + math.abs(portal:GetHeight()    * portal:GetUp():Dot(aimVec))
                      + math.abs(portal:GetThickness() * portal:GetForward():Dot(aimVec))) / 2
        if dx * aimVec.x + dy * aimVec.y + dz * aimVec.z + extent > 0 then
            return true
        end
    end
end

-- Returns the distance to a plane
---@param object_pos Vector
---@param plane_pos Vector
---@param plane_forward Vector
function wp.DistanceToPlane( object_pos, plane_pos, plane_forward )

    plane_forward:Normalize()

    return plane_forward.x * (object_pos.x - plane_pos.x)
        + plane_forward.y * (object_pos.y - plane_pos.y)
        + plane_forward.z * (object_pos.z - plane_pos.z)
end

-- Classes never treated as a body crossing a portal.
local PORTAL_EXCLUDED_CLASSES = {
    linked_portal_door = true,
    linked_portal_frame = true,
}

-- One of our own portal entities (the door or its collision frame), not a crossing body.
---@param ent Entity
---@return boolean
function wp.IsPortalEntity( ent )
    return PORTAL_EXCLUDED_CLASSES[ent:GetClass()] ~= nil
end

---@param ent Entity
---@return boolean
function wp.IsPhysicalMover( ent )
    if wp.IsPortalEntity( ent ) then return false end
    return ent:GetMoveType() == MOVETYPE_VPHYSICS
        or ent:IsRagdoll() or ent:IsNPC() or ent:IsPlayer()
end

---@param ent Entity
---@return Vector
function wp.MoverVelocity( ent )
    if ent:IsNPC() then
        -- NPCs don't have proper velocity, so use ground speed if available instead
        local speed = ent:GetSequenceGroundSpeed( ent:GetSequence() )
        if speed and speed > 0 then
            return ent:GetForward() * speed
        end
    end
    return ent:GetVelocity()
end

-- The structure the portal is mounted on (its parent chain) - client-safe, unlike constraints.
---@param ent Entity
---@param portal linked_portal_door
---@return boolean
function wp.RidesPortal( ent, portal )
    local p = portal:GetParent()
    while IsValid(p) do
        if p == ent then return true end
        p = p:GetParent()
    end
    return false
end

---@param portal linked_portal_door
function wp.PortalFaceOffset( portal )
    local rmin, rmax = portal.RenderMin, portal.RenderMax
    return (rmin and rmax) and math.max( rmin.x, rmax.x ) or 0
end

local ANGLE_YAW_180 = Angle(0, 180, 0)
local ANGLE_ZERO = Angle(0, 0, 0)
local VECTOR_ORIGIN = Vector()
local VECTOR_UP = Vector(0, 0, 1)

-- Per-frame scalar cache of each portal's pose (the WP* fields); the pose getters allocate a Vector each.
---@type table<linked_portal_door, tableof<linked_portal_door>>
local tables = setmetatable({}, { __mode = "k" })

-- Cache key: the server tick, or on the client three windows per frame. The engine interpolates entities
-- between prediction and the view setup, so prediction keeps its own window; PreRender opens a fresh one for
-- the render, as code outside prediction can also run ahead of the interpolation.
local frameKey = engine.TickCount
if CLIENT then
    local renderedFrame = -1
    hook.Add("PreRender", "WorldPortals_AdvanceFrame", function() renderedFrame = FrameNumber() end)
    frameKey = function()
        local f = FrameNumber()
        if renderedFrame == f then return f * 3 + 2 end
        return f * 3 + (IsValid(GetPredictionPlayer()) and 0 or 1)
    end
end

---@param p linked_portal_door
---@return tableof<linked_portal_door>
local function portalTable(p)
    local t = tables[p]
    if not t then
        t = p:GetTable()
        tables[p] = t
    end
    return t
end

---@param p linked_portal_door
---@param t tableof<linked_portal_door>
---@param frame number
local function cachePos(p, t, frame)
    if t.WPPosCacheFrame == frame then return end
    local pos = p:GetPos()
    t.WPPosX, t.WPPosY, t.WPPosZ = pos.x, pos.y, pos.z
    t.WPPosCacheFrame = frame
end

-- Position only, so a portal culled on distance never pays for the full pose.
---@param p linked_portal_door
---@return tableof<linked_portal_door>
function wp.CachePortalPos(p)
    local t = portalTable(p)
    cachePos(p, t, frameKey())
    return t
end

local EXIT_ANG_BUF = Angle()

---@param p linked_portal_door
---@return tableof<linked_portal_door>
local function cachePortalScalars(p)
    local t = portalTable(p)
    local frame = frameKey()
    if t.WPCacheFrame == frame then return t end
    cachePos(p, t, frame)
    local fwd, rt, up = p:GetForward(), p:GetRight(), p:GetUp()
    t.WPFwdX, t.WPFwdY, t.WPFwdZ = fwd.x, fwd.y, fwd.z
    t.WPRtX, t.WPRtY, t.WPRtZ = rt.x, rt.y, rt.z
    t.WPUpX, t.WPUpY, t.WPUpZ = up.x, up.y, up.z
    local ang = p:GetAngles()
    t.WPAngP, t.WPAngY, t.WPAngR = ang.p, ang.y, ang.r
    local epo = p:GetExitPosOffset()
    local parent = p:GetParent()
    if IsValid(parent) then epo:Rotate(parent:GetAngles()) end
    t.WPEPOffX, t.WPEPOffY, t.WPEPOffZ = epo.x, epo.y, epo.z
    local eao = p:GetExitAngOffset()
    t.WPEAOffP, t.WPEAOffY, t.WPEAOffR = eao.p, eao.y, eao.r
    if eao.p ~= 0 or eao.y ~= 0 or eao.r ~= 0 then
        EXIT_ANG_BUF:SetUnpacked(ang.p + eao.p, ang.y + eao.y, ang.r + eao.r)
        fwd, rt, up = EXIT_ANG_BUF:Forward(), EXIT_ANG_BUF:Right(), EXIT_ANG_BUF:Up()
    end
    t.WPExitFwdX, t.WPExitFwdY, t.WPExitFwdZ = fwd.x, fwd.y, fwd.z
    t.WPExitRtX, t.WPExitRtY, t.WPExitRtZ = rt.x, rt.y, rt.z
    t.WPExitUpX, t.WPExitUpY, t.WPExitUpZ = up.x, up.y, up.z
    t.WPHalfW, t.WPHalfH = p:GetWidth() * 0.5, p:GetHeight() * 0.5
    t.WPCacheFrame = frame
    return t
end
wp.CachePortalScalars = cachePortalScalars

-- Resample a portal's pose on its next read, for one that may have moved since this frame's sample
---@param p linked_portal_door
function wp.InvalidatePortalCache(p)
    local t = portalTable(p)
    t.WPPosCacheFrame, t.WPCacheFrame = -1, -1
end

-- TransformPortalPos on scalars. Local y is left (-right), and the yaw-180 mirror negates local x and y.
---@param x number
---@param y number
---@param z number
---@param portal linked_portal_door
---@param exit_portal linked_portal_door
---@return number x
---@return number y
---@return number z
function wp.TransformPortalPosUnpacked(x, y, z, portal, exit_portal)
    local p, e = cachePortalScalars(portal), cachePortalScalars(exit_portal)
    local rx, ry, rz = x - p.WPPosX, y - p.WPPosY, z - p.WPPosZ
    local lx = -(rx * p.WPFwdX + ry * p.WPFwdY + rz * p.WPFwdZ)
    local ly = rx * p.WPRtX + ry * p.WPRtY + rz * p.WPRtZ
    local lz = rx * p.WPUpX + ry * p.WPUpY + rz * p.WPUpZ
    return e.WPPosX + e.WPEPOffX + lx * e.WPExitFwdX - ly * e.WPExitRtX + lz * e.WPExitUpX,
        e.WPPosY + e.WPEPOffY + lx * e.WPExitFwdY - ly * e.WPExitRtY + lz * e.WPExitUpY,
        e.WPPosZ + e.WPEPOffZ + lx * e.WPExitFwdZ - ly * e.WPExitRtZ + lz * e.WPExitUpZ
end
local transformPortalPosUnpacked = wp.TransformPortalPosUnpacked

-- The reverse of TransformPortalPosUnpacked: where a point has to be at `portal` to come out at x, y, z.
-- Sending the point back through the other way isn't the same once a portal has an exit offset.
---@param x number
---@param y number
---@param z number
---@param portal linked_portal_door
---@param exit_portal linked_portal_door
---@return number x
---@return number y
---@return number z
function wp.UntransformPortalPosUnpacked(x, y, z, portal, exit_portal)
    local p, e = cachePortalScalars(portal), cachePortalScalars(exit_portal)
    local rx, ry, rz = x - e.WPPosX - e.WPEPOffX, y - e.WPPosY - e.WPEPOffY, z - e.WPPosZ - e.WPEPOffZ
    local lx = rx * e.WPExitFwdX + ry * e.WPExitFwdY + rz * e.WPExitFwdZ
    local ly = -(rx * e.WPExitRtX + ry * e.WPExitRtY + rz * e.WPExitRtZ)
    local lz = rx * e.WPExitUpX + ry * e.WPExitUpY + rz * e.WPExitUpZ
    return p.WPPosX - lx * p.WPFwdX + ly * p.WPRtX + lz * p.WPUpX,
        p.WPPosY - lx * p.WPFwdY + ly * p.WPRtY + lz * p.WPUpY,
        p.WPPosZ - lx * p.WPFwdZ + ly * p.WPRtZ + lz * p.WPUpZ
end

-- Transforms a position from one portal to another
---@api
---@param vec Vector
---@param portal linked_portal_door
---@param exit_portal linked_portal_door
---@param out Vector? written instead of allocating
---@return Vector
function wp.TransformPortalPos( vec, portal, exit_portal, out )
    out = out or Vector()
    local x, y, z = vec:Unpack()
    out:SetUnpacked( transformPortalPosUnpacked( x, y, z, portal, exit_portal ) )
    return out
end

-- Transforms a vector (direction) through a portal pair: same WorldToLocal ->
-- 180-yaw mirror -> LocalToWorld pipeline as the position/angle transforms, so
-- it's a real rotation at any pitch/roll (Euler-angle subtraction would flip
-- velocity on pitched/rolled pairs).
---@api
---@param vec Vector
---@param portal linked_portal_door
---@param exit_portal linked_portal_door
function wp.TransformPortalVector( vec, portal, exit_portal )

    -- Direction-only: zero origin so only the rotation applies. WorldToLocal
    -- returns a fresh vector, so the caller's input is untouched.
    local l_vec = WorldToLocal( vec, ANGLE_ZERO, VECTOR_ORIGIN, portal:GetAngles() )
    l_vec:Rotate( ANGLE_YAW_180 )
    local w_vec = LocalToWorld( l_vec, ANGLE_ZERO, VECTOR_ORIGIN, exit_portal:GetAngles() + exit_portal:GetExitAngOffset() )

    return w_vec

end

--Transforms an angle from one portal to another
---@api
---@param angle Angle
---@param portal linked_portal_door
---@param exit_portal linked_portal_door
---@param out Angle? written instead of allocating
---@return Angle
function wp.TransformPortalAngle( angle, portal, exit_portal, out )
    local l_angle = portal:WorldToLocalAngles( angle )
    l_angle:RotateAroundAxis( VECTOR_UP, 180)
    local e = cachePortalScalars( exit_portal )
    EXIT_ANG_BUF:SetUnpacked( e.WPAngP + e.WPEAOffP, e.WPAngY + e.WPEAOffY, e.WPAngR + e.WPEAOffR )
    local _, w_angle = LocalToWorld( VECTOR_ORIGIN, l_angle, VECTOR_ORIGIN, EXIT_ANG_BUF )
    if out then
        out:Set( w_angle )
        return out
    end
    return w_angle
end

--Returns the first portal whose opening the ray passes through, starting from a source position and given the direction of the vector
---@api
---@param source Vector
---@param direction Vector
---@return {Entity: linked_portal_door?, Distance: number, HitPos: Vector}
function wp.GetFirstPortalHit(source, direction)
    -- Runs inside the util.TraceLine override - every trace in the game pays
    -- whatever this allocates, so keep it lean.
    local sx, sy, sz = source:Unpack()
    local dx, dy, dz = direction:Unpack()
    local bestEnt, bestT
    for _, v in ipairs(wp.portals) do
        if v.GetExit and IsValid(v:GetExit()) then
            local p = cachePortalScalars(v)
            local fx, fy, fz = p.WPFwdX, p.WPFwdY, p.WPFwdZ
            -- Below zero when the ray points at the portal's front, so portals it is moving away from are skipped
            local dot = dx * fx + dy * fy + dz * fz
            if dot < 0 then
                -- How far the ray travels before it reaches the portal's flat surface, imagined stretching forever
                -- in every direction. Coming in at an angle takes longer than coming straight in. Below zero means
                -- the portal is behind where the ray starts.
                local rx, ry, rz = p.WPPosX - sx, p.WPPosY - sy, p.WPPosZ - sz
                local t = (rx * fx + ry * fy + rz * fz) / dot
                if t >= 0 and (bestT == nil or t < bestT) then
                    -- The spot where the ray reaches that surface, measured from the portal's centre. It only counts
                    -- if the spot is inside the actual opening (not too far to either side, or up or down). Otherwise
                    -- a portal whose surface the ray crosses first but misses would block the one it goes through.
                    local cx, cy, cz = dx * t - rx, dy * t - ry, dz * t - rz
                    if math.abs(cx * p.WPRtX + cy * p.WPRtY + cz * p.WPRtZ) < p.WPHalfW
                        and math.abs(cx * p.WPUpX + cy * p.WPUpY + cz * p.WPUpZ) < p.WPHalfH then
                        bestEnt, bestT = v, t
                    end
                end
            end
        end
    end

    local hitPos, dist
    if bestEnt then
        hitPos = Vector(source.x + direction.x * bestT,
            source.y + direction.y * bestT,
            source.z + direction.z * bestT)
        dist = source:Distance(hitPos)
    else
        hitPos = Vector(0, 0, 0)
        dist = 0
    end
    return {
        Entity = bestEnt,
        Distance = dist,
        HitPos = hitPos
    }
end

-- Entities whose bounds touch the cube of `range` about pos, from the spatial partition; ents.FindInSphere
-- tests every entity on the map.
-- The client's partition holds only solid and trigger entities, so there a non-solid one is never returned.
---@param pos Vector
---@param range number
---@return Entity[]
function wp.FindInRange(pos, range)
    local r = Vector(range, range, range)
    return ents.FindInBox(pos - r, pos + r)
end

if SERVER then
    -- Live NPCs, kept as they come and go so a range query walks only them, not every entity nearby
    ---@type table<NPC, true>
    local npcs = setmetatable({}, { __mode = "k" })

    ---@param ent Entity
    local function trackNPC(ent)
        -- The through-portal aim proxies are NPCs too
        if ent:IsNPC() and ent:GetClass() ~= "npc_bullseye" then npcs[ent --[[@as NPC]]] = true end
    end
    hook.Add("OnEntityCreated", "WorldPortals_NPCs", trackNPC)
    hook.Add("EntityRemoved", "WorldPortals_NPCs", function(ent) npcs[ent] = nil end)
    -- NPCs that already exist when this loads, such as after a Lua refresh
    for _, ent in ipairs(ents.GetAll()) do trackNPC(ent) end

    -- NPCs, not counting the aim proxies, within `range` of pos
    ---@api
    ---@param pos Vector
    ---@param range number
    ---@return NPC[]
    function wp.FindNPCsInRange(pos, range)
        ---@type NPC[]
        local found = {}
        local r2 = range * range
        for npc in pairs(npcs) do
            if IsValid(npc) and npc:GetPos():DistToSqr(pos) <= r2 then found[#found + 1] = npc end
        end
        return found
    end
end
