
AddCSLuaFile( "cl_init.lua" )
AddCSLuaFile( "shared.lua" )

include( "shared.lua" )

AccessorFunc( ENT, "partnername", "PartnerName", FORCE_STRING )

util.AddNetworkString("WorldPortals_VRMod_SetAngle")
util.AddNetworkString("WorldPortals_Teleport")
util.AddNetworkString("WorldPortals_CrossingGroup")
util.AddNetworkString("WorldPortals_TeleportGroup")

local cvTpFraction = CreateConVar("worldportals_teleport_fraction", "0.9", FCVAR_ARCHIVE, "Fraction (0-1) of a prop's depth that must pass through a portal before it teleports: 0 = leading edge, 0.5 = centre, 1 = fully through", 0, 1)

---@param key string
---@param value string
function ENT:KeyValue( key, value )
    if ( key == "partnername" ) then
        self:SetPartnerName( value )
        self:SetExit( ents.FindByName( value )[1] )

    elseif ( key == "width" ) then
        self:SetWidth( (tonumber(value) or 0) *2 )

    elseif ( key == "height" ) then
        self:SetHeight( (tonumber(value) or 0) *2 )

    elseif ( key == "thickness" ) then
        self:SetThickness( tonumber(value) )

    elseif ( key == "DisappearDist" or key == "fademaxdist" ) then
        self:SetDisappearDist( tonumber(value) )

    elseif ( key == "angles" ) then
        local args = value:Split( " " )
        self:SetAngles( Angle( tonumber(args[1]) or 0, tonumber(args[2]) or 0, tonumber(args[3]) or 0 ) )

    elseif ( key == "falseworld" ) then
        self:SetFalseWorld( value )

    elseif ( key == "custommodel" ) then
        self:SetCustomModel( value )

    elseif ( key == "custommodelpos" ) then
        local args = value:Split( " " )
        self:SetCustomModelPosOffset( Vector( tonumber(args[1]) or 0, tonumber(args[2]) or 0, tonumber(args[3]) or 0 ) )

    elseif ( key == "custommodelang" ) then
        local args = value:Split( " " )
        self:SetCustomModelAngOffset( Angle( tonumber(args[1]) or 0, tonumber(args[2]) or 0, tonumber(args[3]) or 0 ) )

    elseif ( key == "EnableTeleport" ) then
        self:SetEnableTeleport( tobool(value) )
        self.EnableTeleportSetByMap = true

    elseif ( key == "Open" ) then
        self:SetOpen( tobool(value) )
        self.OpenSetByMap = true

    elseif ( key == "startactive" or key == "StartActive" ) then
        self:SetOpen( tobool(value) )
        self.OpenSetByMap = true

    elseif ( key == "startcollision" or key == "StartCollision" ) then
        self:SetEnableCollision( tobool(value) )
        self.EnableCollisionSetByMap = true

    elseif ( string.Left( key, 2 ) == "On" ) then
        self:StoreOutput( key, value )
    end
end

local TP_REFIRE_COOLDOWN = 0.2   -- window to suppress a group bouncing straight back out its exit portal

-- True when ent is fully outside the portal's trigger, so it will never get the EndTouch that undoes its no-collide
---@param ent Entity
---@param portal linked_portal_door
---@return boolean
local function clearOfTrigger( ent, portal )
    local tmin, tmax = portal.TriggerMin, portal.TriggerMax
    if not (tmin and tmax) then return false end
    local l = portal:WorldToLocal( ent:WorldSpaceCenter() )
    local r = ent:BoundingRadius()
    return l.x < tmin.x - r or l.x > tmax.x + r or l.y < tmin.y - r or l.y > tmax.y + r
        or l.z < tmin.z - r or l.z > tmax.z + r
end

-- Move one body through the portal: transform pos/vel/angle, snapshot and re-apply a
-- ragdoll's physics-object poses around SetPos, disarm the entry, fire outputs/hook,
-- broadcast. Shared by the single-prop and rigid-group paths.
---@param ent Entity
---@param portal linked_portal_door
---@param exit linked_portal_door
---@param standoff number? land at least this far in front of the exit
---@param from Vector? where to teleport from, instead of the entity's own position
local function applyTeleport( ent, portal, exit, standoff, from )
    -- Touch runs after physics has moved a parented portal this tick, past a pose cached earlier in it
    wp.InvalidatePortalCache( portal )
    wp.InvalidatePortalCache( exit )
    local new_pos = wp.TransformPortalPos( from or ent:GetPos(), portal, exit )
    if standoff then
        -- Push it out along the way the exit faces, so this works for floor, ceiling and offset exits too
        local e = wp.CachePortalScalars( exit )
        local fx, fy, fz = e.WPExitFwdX, e.WPExitFwdY, e.WPExitFwdZ
        local depth = (new_pos.x - e.WPPosX - e.WPEPOffX) * fx + (new_pos.y - e.WPPosY - e.WPEPOffY) * fy
            + (new_pos.z - e.WPPosZ - e.WPEPOffZ) * fz
        if depth < standoff then
            local push = standoff - depth
            new_pos:SetUnpacked( new_pos.x + fx * push, new_pos.y + fy * push, new_pos.z + fz * push )
        end
    end
    if ent:IsNPC() then
        -- One that stepped up into the portal would come out that far below the bottom of the exit's opening,
        -- which can be inside the floor. Stand it on the bottom edge instead.
        local e = wp.CachePortalScalars( exit )
        local ux, uy, uz = e.WPExitUpX, e.WPExitUpY, e.WPExitUpZ
        local height = (new_pos.x - e.WPPosX - e.WPEPOffX) * ux + (new_pos.y - e.WPPosY - e.WPEPOffY) * uy
            + (new_pos.z - e.WPPosZ - e.WPEPOffZ) * uz
        if height < -e.WPHalfH then
            local lift = -e.WPHalfH - height
            new_pos:SetUnpacked( new_pos.x + ux * lift, new_pos.y + uy * lift, new_pos.z + uz * lift )
        end
    end
    local new_velocity = wp.TransformPortalVector( wp.MoverVelocity( ent ), portal, exit )
    local new_angle = wp.TransformPortalAngle( ent:GetAngles(), portal, exit )
    -- NPCs only turn left or right, or a tilted portal pair would tip them over
    if ent:IsNPC() then new_angle = Angle( 0, new_angle.yaw, 0 ) end

    ---@type table<integer, {pos: Vector, ang: Angle}>?
    local store
    if ent:IsRagdoll() then
        store={}
        for i=0,ent:GetPhysicsObjectCount() do
            local bone=ent:GetPhysicsObjectNum(i)
            if IsValid(bone) then
                store[i]={pos=ent:WorldToLocal(bone:GetPos()),ang=ent:WorldToLocalAngles(bone:GetAngles())}
            end
        end
    end
    -- Adjust hoverball target height to match the new relative position after teleporting so it doesn't snap back
    if ent:GetClass() == "gmod_hoverball" then
        ent:SetTargetZ( ent:GetTargetZ() + (new_pos.z - ent:GetPos().z) )
    end
    -- Before SetPos, which pushes the prop out of whatever it lands in and could shove the exit's shell first
    wp.ArmNoCollide( exit, ent )
    ent:SetPos( new_pos )
    ent:SetAngles( new_angle )
    ent:SetVelocity( new_velocity )
    local phys = ent:GetPhysicsObject()
    if IsValid(phys) then
        phys:SetVelocityInstantaneous( new_velocity )
        phys:Wake() -- a sleeping group member won't re-register with the solver/triggers after SetPos
    end

    -- Disarm the entry explicitly - a SetPos teleport can skip its EndTouch, leaving the
    -- prop no-collided against the entry's parent. Same for the exit if the prop landed outside its trigger.
    wp.DisarmNoCollide( ent, portal )
    if clearOfTrigger( ent, exit ) then wp.DisarmNoCollide( ent, exit ) end

    -- The teleport moved the entity, so its front-of-portal flags are stale, clear them so a
    -- leftover can't wrongly trigger another teleport at a different portal.
    ent.wpApproached = nil

    portal:TriggerOutput("OnEntityTeleportFromMe", ent)
    exit:TriggerOutput("OnEntityTeleportToMe", ent)
    if store then
        for i=0,ent:GetPhysicsObjectCount() do
            local bone=ent:GetPhysicsObjectNum(i)
            if IsValid(bone) and store[i] then
                bone:SetPos(ent:LocalToWorld(store[i].pos))
                bone:SetAngles(ent:LocalToWorldAngles(store[i].ang))
                bone:SetVelocityInstantaneous(new_velocity)
                bone:Wake()
            end
        end
    end

    ent:ForcePlayerDrop()

    hook.Run("wp-teleport", portal, ent, new_pos, new_angle)
    net.Start("WorldPortals_Teleport")
        net.WriteEntity(portal)
        net.WriteEntity(ent)
        net.WriteVector(new_pos)
        net.WriteAngle(new_angle)
    net.Broadcast()
end

-- wp-teleportgroup(portal, moved) fires once a teleport has moved everything in it: a whole rigid group, or a
-- single entity. wp-teleport has already fired for each one, and a client gets it after their teleports, so
-- they have all moved there too. Not fired for players.
---@param portal linked_portal_door
---@param moved Entity[]
local function announceTeleport( portal, moved )
    hook.Run("wp-teleportgroup", portal, moved)
    net.Start("WorldPortals_TeleportGroup")
        net.WriteEntity(portal)
        net.WriteUInt(#moved, 16)
        for _, m in ipairs( moved ) do net.WriteEntity(m) end
    net.Broadcast()
end

-- Far enough out to clear the edge of the exit's doorway
local WALK_THROUGH_STANDOFF = 16

-- Teleports an entity through straight away. For things moved by setting their position, like an escorted
-- NPC, which never set off the portal's Touch. They land a step in front of the exit, as they have no speed
-- to carry them clear and there may be no floor right at the portal.
---@param ent Entity
---@return boolean
function ENT:TeleportEntityThrough( ent )
    if not self:GetOpen() or not self:GetEnableTeleport() then return false end
    local exit = self:GetExit()
    if not IsValid( exit ) then return false end
    if hook.Run( "wp-shouldtp", self, ent ) == false then return false end
    -- Count it as inside the doorway's width, or something stuck just beside the doorway would land beside the exit
    local l = self:WorldToLocal( ent:GetPos() )
    local hw = self:GetWidth() * 0.5
    l.y = math.Clamp( l.y, -hw, hw )
    applyTeleport( ent, self, exit, WALK_THROUGH_STANDOFF, self:LocalToWorld( l ) )
    announceTeleport( self, { ent } )
    return true
end

-- Is a world point within the portal's opening (its y/z face)? The Touch trigger covers
-- a bigger volume than the actual opening on a thick or rotated portal, so we re-check
-- the point is really inside it.
---@param portal linked_portal_door
---@param worldPoint Vector
---@return boolean
local function inFace( portal, worldPoint )
    local lc = portal:WorldToLocal( worldPoint )
    local cmins, cmaxs = portal:GetCollisionBounds()
    return lc.y >= cmins.y and lc.y <= cmaxs.y and lc.z >= cmins.z and lc.z <= cmaxs.z
end

---@class wp.GroupSpan
---@field mass number
---@field momentum Vector
---@field centre Vector
---@field halfDepth number
---@field centreDist number

-- Measure a rigid group against a portal as one body: total momentum (Sum of mass*velocity,
-- so it points where the centre of mass is heading - used for the direction gate), the
-- combined-bounds centre (for opening alignment), and the group's span along the portal
-- normal (how far through it is). A member far from the opening just shifts these numbers.
---@param group Entity[]
---@param portal linked_portal_door
---@return wp.GroupSpan
local function measureGroup( group, portal )
    local ppos, normal = portal:GetPos(), portal:GetForward()
    local nMin, nMax = math.huge, -math.huge
    local minx, miny, minz = math.huge, math.huge, math.huge
    local maxx, maxy, maxz = -math.huge, -math.huge, -math.huge
    local totalMass, momentum = 0, Vector()
    for _, m in ipairs( group ) do
        local mmins, mmaxs = m:OBBMins(), m:OBBMaxs()
        for cx = 0, 1 do for cy = 0, 1 do for cz = 0, 1 do
            local corner = m:LocalToWorld( Vector(
                cx == 0 and mmins.x or mmaxs.x,
                cy == 0 and mmins.y or mmaxs.y,
                cz == 0 and mmins.z or mmaxs.z ) )
            local proj = (corner - ppos):Dot( normal )
            if proj < nMin then nMin = proj end
            if proj > nMax then nMax = proj end
            if corner.x < minx then minx = corner.x end
            if corner.y < miny then miny = corner.y end
            if corner.z < minz then minz = corner.z end
            if corner.x > maxx then maxx = corner.x end
            if corner.y > maxy then maxy = corner.y end
            if corner.z > maxz then maxz = corner.z end
        end end end
        local mp = m:GetPhysicsObject()
        if IsValid( mp ) then
            local mass = mp:GetMass()
            totalMass = totalMass + mass
            momentum:Add( m:GetVelocity() * mass )
        end
    end
    return {
        mass = totalMass,
        momentum = momentum,
        centre = Vector( (minx + maxx) * 0.5, (miny + maxy) * 0.5, (minz + maxz) * 0.5 ),
        halfDepth = 0.5 * (nMax - nMin),
        centreDist = 0.5 * (nMin + nMax),
    }
end

-- Net the members already past the portal face - the ones that would otherwise render solid
-- behind it - so the client ghosts them at the exit.
---@param portal linked_portal_door
---@param group Entity[]
---@param normal Vector
local function broadcastCrossingGroup( portal, group, normal )
    local ppos = portal:GetPos()
    local past = {}
    for _, m in ipairs( group ) do
        if wp.DistanceToPlane( m:WorldSpaceCenter(), ppos, normal ) <= 0 then
            past[#past + 1] = m
        end
    end
    if #past == 0 then return end

    net.Start("WorldPortals_CrossingGroup")
        net.WriteEntity( portal )
        net.WriteUInt( #past, 16 )
        for _, m in ipairs( past ) do net.WriteEntity( m ) end
    net.Broadcast()
end

-- Is this rigid group mid-crossing - its combined body straddling the opening, part past the
-- face and part in front? A lone prop, or a group fully in or out, is not.
---@param group Entity[]
---@param portal linked_portal_door
---@return boolean
local function groupStraddles( group, portal )
    if #group <= 1 then return false end
    local span = measureGroup( group, portal )
    return math.abs( span.centreDist ) < span.halfDepth and inFace( portal, span.centre )
end

-- Find any mid-crossing group near one portal and broadcast its past members. Only walk from a
-- mover whose centre is at or past the face - the ones that can need a crossing ghost - so a
-- contraption still approaching, or props parked in front, is never walked.
---@param portal linked_portal_door
local function scanPortalForCrossings( portal )
    local ppos, normal = portal:GetPos(), portal:GetForward()
    local r = portal:OBBCenter():Length() + portal:BoundingRadius() + 512
    local gathered = {}   -- walk each group once; its members all recur in the query
    for _, ent in ipairs( wp.FindInRange( ppos, r ) ) do
        if wp.IsPhysicalMover( ent ) and not gathered[ent]
            and wp.DistanceToPlane( ent:WorldSpaceCenter(), ppos, normal ) <= 0 then
            local group = wp.GatherRigidGroup( ent, portal )
            if group then
                for _, m in ipairs( group ) do gathered[m] = true end
                if groupStraddles( group, portal ) then
                    broadcastCrossingGroup( portal, group, normal )
                end
            end
        end
    end
end

-- Find contraption members that have cleared a portal's opening but not teleported, so
-- cl_ghosts can ghost them. Geometric rather than off ENT:Touch: a frozen contraption's members
-- are asleep so Touch never fires, and off Touch the ghost flaps as they wake and sleep.
-- One range query per portal is the cost here; 10Hz stays well inside the client's 0.3s mark grace.
-- That grace is counted on the wall clock, as it's a matter of what gets drawn, so this is too.
local GROUP_SCAN_INTERVAL = 0.1
local nextGroupScan = 0
hook.Add("Think", "WorldPortals_CrossingScan", function()
    local rt = RealTime()
    if rt < nextGroupScan then return end
    nextGroupScan = rt + GROUP_SCAN_INTERVAL

    for _, portal in ipairs( wp.portals ) do
        if IsValid( portal ) and portal:GetOpen() and portal:GetEnableTeleport() and IsValid( portal:GetExit() ) then
            scanPortalForCrossings( portal )
        end
    end
end)

-- Teleport non-player entities (props/NPCs/ragdolls); players use the predicted
-- SetupMove path. A welded/roped contraption crosses as one rigid body
-- (wp.GatherRigidGroup) so its constraints survive.
---@param ent Entity
function ENT:Touch( ent )
    if (not self:GetOpen()) or (not self:GetEnableTeleport()) then return end
    if ent:IsPlayer() then return end
    -- Only a free physical body, not scripted/static geometry (a prop_dynamic the portal sits in).
    if not wp.IsPhysicalMover( ent ) then return end
    local exit = self:GetExit()
    if not IsValid(exit) then return end

    -- Stop a group member bouncing straight back into the portal it just came out of. Only that exit
    -- is blocked, not every portal, so a vertical loop back into the entry still works.
    if ent.wpGroupTpAt and ent.wpGroupTpExit == self
        and CurTime() - ent.wpGroupTpAt < TP_REFIRE_COOLDOWN then return end

    if hook.Run("wp-shouldtp", self, ent) == false then return end

    -- Never teleport the structure the portal is mounted on, or anything attached to it. An armed prop
    -- passed this check when it armed, so it skips the constraint walk, which is costly on a big mount.
    if not (wp.nocollide[ent] and wp.nocollide[ent][self]) and wp.AttachedToMount( ent, self ) then return end

    -- Arm the parent pass-through for any moving or physgun-held mover, in any
    -- direction (a held prop's velocity wanders). Static props excluded; wp-shouldtp
    -- guards the structure.
    local moverVel = wp.MoverVelocity( ent )
    if moverVel:LengthSqr() > 25 or ent:IsPlayerHolding() then
        wp.ArmNoCollide(self, ent)
    end

    -- Direction / anti-ping-pong is handled per body below (crossing flag / momentum gate).
    local normal = self:GetForward()

    -- Touch fires per member; evaluate the whole rigid group only once per tick per portal.
    local tick = engine.TickCount()
    if ent.wpGroupTick == tick and ent.wpGroupPortal == self then return end
    local group = wp.GatherRigidGroup( ent, self )
    if not group then return end   -- anchored to the world / the portal's mount, or a member vetoed
    for _, m in ipairs( group ) do
        m.wpGroupTick = tick
        m.wpGroupPortal = self
    end

    if #group <= 1 then
        -- Single body: teleport once the configured fraction of the prop's depth (measured
        -- along the portal normal) has passed the plane. 0.5 = its centre; higher waits
        -- until more of it has emerged.
        local mins, maxs = ent:OBBMins(), ent:OBBMaxs()
        local half_depth = 0.5 * ( math.abs((maxs.x - mins.x) * ent:GetForward():Dot(normal))
                                 + math.abs((maxs.y - mins.y) * ent:GetRight():Dot(normal))
                                 + math.abs((maxs.z - mins.z) * ent:GetUp():Dot(normal)) )
        local center = ent:LocalToWorld( ent:OBBCenter() )
        local center_dist = wp.DistanceToPlane( center, self:GetPos(), normal )
        -- Only entities that were in front of the portal can teleport through it - matters most with a
        -- large collision depth, where an entity can end up behind the portal without ever crossing it.
        ent.wpApproached = ent.wpApproached or {}
        -- prevDist is where it was a tick ago, catching a fast entity that was in front only last tick.
        local prevDist = center_dist - normal:Dot( moverVel ) * engine.TickInterval()
        if center_dist > 0 or prevDist > 0 then ent.wpApproached[self] = true end
        -- NPCs teleport like players, so treat them with the same center gate as them instead of normal props
        -- If they use the default 0.9 fraction, they can get stuck past the portal center and unable to nav out
        local frac = ent:IsNPC() and 0.5 or cvTpFraction:GetFloat()
        if ent.wpApproached[self] and inFace( self, center )
            and center_dist <= half_depth * (1 - 2 * frac) then
            applyTeleport( ent, self, exit )
            announceTeleport( self, { ent } )
        end
        return
    end

    -- The whole rigid group teleports in one tick; these gates only decide WHEN, all measured
    -- on the group as one body - so a member far from the opening just shifts them and still
    -- comes along. In order: heading into the portal, centre within the opening, far enough through.
    local span = measureGroup( group, self )
    if span.mass <= 0 then return end
    if span.momentum:Dot( normal ) >= 0 then return end
    if not inFace( self, span.centre ) then return end
    if span.centreDist > span.halfDepth * (1 - 2 * cvTpFraction:GetFloat()) then return end

    -- Move every member in this same tick: physics solves constraints after Lua runs, so it never sees
    -- a half-moved contraption to pull apart.
    for _, m in ipairs( group ) do
        applyTeleport( m, self, exit )
        m.wpGroupTpAt = CurTime()
        m.wpGroupTpExit = exit
    end
    announceTeleport( self, group )
end

-- Restore parent collision when the prop leaves the doorway without teleporting
-- (a teleport already disarms the entry in Touch). Idempotent if both fire.
---@param ent Entity
function ENT:EndTouch( ent )
    wp.DisarmNoCollide( ent, self )
    if ent.wpApproached then ent.wpApproached[self] = nil end
end

-- Create/destroy the portal's linked_portal_frame child (a perimeter physics hull
-- that funnels transiting props through the opening).
function ENT:RebuildCollisionFrame()
    local w, h = self:GetWidth(), self:GetHeight()
    if w <= 0 or h <= 0 then
        if IsValid(self.CollisionFrame) then
            self.CollisionFrame:Remove()
            self.CollisionFrame = nil
        end
        return
    end

    local f = self.CollisionFrame
    if not IsValid(f) then
        f = ents.Create("linked_portal_frame")
        if not IsValid(f) then return end
        f:SetPos(self:GetPos())
        f:SetAngles(self:GetAngles())
        f:Spawn()
        -- Deliberately NOT parented: the prop<->parent no-collide would disable the
        -- prop against the parent's whole parented subtree, so a parented frame
        -- would be phased too. It tracks the portal via its own Think (.Portal);
        -- WPPortal networks the reference for the client debug overlay.
        f.Portal = self
        f:SetNWEntity("WPPortal", self)
        self.CollisionFrame = f
    end
    f:BuildFrame(w, h, self:GetThickness())
    f:SetCollisionEnabled(self:GetEnableCollision())
    -- No-collide the (unparented) frame with the parent it sits in NOW, before the
    -- next physics tick: an overlapping solid hull would interpenetrate that parent
    -- and the physics solver would violently shove it away. The frame's Think
    -- re-checks this periodically in case the parent is parented late.
    wp.NoCollideFrame(f, self)
end

function ENT:OnRemove()
    if IsValid(self.CollisionFrame) then
        self.CollisionFrame:Remove()
    end
end

---@param inputName string
---@param activator Entity
---@param caller Entity
---@param data string
function ENT:AcceptInput( inputName, activator, caller, data )
    if ( inputName == "SetPartner" ) then
        self:SetPartnerName( data )
        self:SetExit( ents.FindByName( data )[1] )
    elseif ( inputName == "EnableTeleport" ) then
        self:SetEnableTeleport( tobool(data) )
    elseif ( inputName == "Open" ) then
        self:SetOpen( true )
    elseif ( inputName == "Close" ) then
        self:SetOpen( false )
    elseif ( inputName == "EnableCollision" ) then
        self:SetEnableCollision( true )
    elseif ( inputName == "DisableCollision" ) then
        self:SetEnableCollision( false )
    end
end
