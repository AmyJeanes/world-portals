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
    t.WPCacheFrame = frame
    return t
end
wp.CachePortalScalars = cachePortalScalars

-- Static scratch buffers - mutated per call but never retained by engine.
local EXIT_ANG_BUF = Angle()

-- Scalarised TransformPortalPos. GMod local frame:
--   local.x = rel·forward, local.y = -(rel·right), local.z = rel·up.
-- The yaw-180 mirror negates local.x/y; LocalToWorld is the symmetric
-- inverse. Allocation-free in the common (no exit-angle-offset) path.
---@param out Vector
---@param vec Vector
---@param portal linked_portal_door
---@param exit_portal linked_portal_door
local function transformPortalPosInto(out, vec, portal, exit_portal)
    cachePortalScalars(portal)
    cachePortalScalars(exit_portal)

    local rx = vec.x - portal.WPPosX
    local ry = vec.y - portal.WPPosY
    local rz = vec.z - portal.WPPosZ
    local lx = rx * portal.WPFwdX + ry * portal.WPFwdY + rz * portal.WPFwdZ
    local ly = -(rx * portal.WPRtX + ry * portal.WPRtY + rz * portal.WPRtZ)
    local lz = rx * portal.WPUpX + ry * portal.WPUpY + rz * portal.WPUpZ
    lx = -lx
    ly = -ly

    -- Exit basis: cached scalars in the common case; engine basis only when
    -- there's an exit-angle-offset (rare).
    local efx, efy, efz, erx, ery, erz, eux, euy, euz
    if exit_portal.WPEAOffP == 0 and exit_portal.WPEAOffY == 0 and exit_portal.WPEAOffR == 0 then
        efx, efy, efz = exit_portal.WPFwdX, exit_portal.WPFwdY, exit_portal.WPFwdZ
        erx, ery, erz = exit_portal.WPRtX, exit_portal.WPRtY, exit_portal.WPRtZ
        eux, euy, euz = exit_portal.WPUpX, exit_portal.WPUpY, exit_portal.WPUpZ
    else
        EXIT_ANG_BUF.p = exit_portal.WPAngP + exit_portal.WPEAOffP
        EXIT_ANG_BUF.y = exit_portal.WPAngY + exit_portal.WPEAOffY
        EXIT_ANG_BUF.r = exit_portal.WPAngR + exit_portal.WPEAOffR
        local f = EXIT_ANG_BUF:Forward()
        local r = EXIT_ANG_BUF:Right()
        local u = EXIT_ANG_BUF:Up()
        efx, efy, efz = f.x, f.y, f.z
        erx, ery, erz = r.x, r.y, r.z
        eux, euy, euz = u.x, u.y, u.z
    end

    local epx = exit_portal.WPPosX + exit_portal.WPEPOffX
    local epy = exit_portal.WPPosY + exit_portal.WPEPOffY
    local epz = exit_portal.WPPosZ + exit_portal.WPEPOffZ

    out.x = epx + lx * efx - ly * erx + lz * eux
    out.y = epy + lx * efy - ly * ery + lz * euy
    out.z = epz + lx * efz - ly * erz + lz * euz
    return out
end
wp.TransformPortalPosInto = transformPortalPosInto

---@param out Angle
---@param angle Angle
---@param portal linked_portal_door
---@param exit_portal linked_portal_door
local function transformPortalAngleInto(out, angle, portal, exit_portal)
    local l_angle = portal:WorldToLocalAngles(angle)
    l_angle:RotateAroundAxis(VECTOR_UP, 180)
    cachePortalScalars(exit_portal)
    EXIT_ANG_BUF.p = exit_portal.WPAngP + exit_portal.WPEAOffP
    EXIT_ANG_BUF.y = exit_portal.WPAngY + exit_portal.WPEAOffY
    EXIT_ANG_BUF.r = exit_portal.WPAngR + exit_portal.WPEAOffR
    local _, w_angle = LocalToWorld(VECTOR_ORIGIN, l_angle, VECTOR_ORIGIN, EXIT_ANG_BUF)
    out.p = w_angle.p
    out.y = w_angle.y
    out.r = w_angle.r
    return out
end
wp.TransformPortalAngleInto = transformPortalAngleInto

-- Transforms a position from one portal to another
---@api
---@param vec Vector
---@param portal linked_portal_door
---@param exit_portal linked_portal_door
function wp.TransformPortalPos( vec, portal, exit_portal )
    local l_vec = portal:WorldToLocal( vec )
    l_vec:Rotate(ANGLE_YAW_180)

    local offset =  exit_portal:GetExitPosOffset()

    if IsValid(exit_portal:GetParent()) then
        offset:Rotate(exit_portal:GetParent():GetAngles())
    end

    local w_vec = LocalToWorld(l_vec, portal:GetAngles(), exit_portal:GetPos() + offset, exit_portal:GetAngles() + exit_portal:GetExitAngOffset())

    return w_vec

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
function wp.TransformPortalAngle( angle, portal, exit_portal )

    local l_angle = portal:WorldToLocalAngles( angle )
    l_angle:RotateAroundAxis( VECTOR_UP, 180)
    local _, w_angle = LocalToWorld(VECTOR_ORIGIN, l_angle, VECTOR_ORIGIN, exit_portal:GetAngles() + exit_portal:GetExitAngOffset())

    return w_angle

end

--Returns the first portal hit starting from a source position and given the direction of the vector
---@api
---@param source Vector
---@param direction Vector
---@return {Entity: linked_portal_door?, Distance: number, HitPos: Vector}
function wp.GetFirstPortalHit(source, direction)
    -- Runs inside the util.TraceLine override - every trace in the game pays
    -- whatever this allocates, so keep it lean.
    local bestEnt, bestDist, bestT
    for _, v in ipairs(wp.portals) do
        if v.GetExit and IsValid(v:GetExit()) then
            local fwd = v:GetForward()
            local dot = direction:Dot(fwd)
            if dot < 0 then
                local pos = v:GetPos()
                local t = ((pos.x - source.x) * fwd.x
                    + (pos.y - source.y) * fwd.y
                    + (pos.z - source.z) * fwd.z) / dot
                if t >= 0 then
                    local dist = source:Distance(pos)
                    if bestDist == nil or dist <= bestDist then
                        bestEnt, bestDist, bestT = v, dist, t
                    end
                end
            end
        end
    end

    local hitPos
    if bestEnt then
        hitPos = Vector(source.x + direction.x * bestT,
            source.y + direction.y * bestT,
            source.z + direction.z * bestT)
    else
        hitPos = Vector(0, 0, 0)
    end
    return {
        Entity = bestEnt,
        Distance = bestDist or 0,
        HitPos = hitPos
    }
end
