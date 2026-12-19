-- Teleport

-- Predicted player teleport (SetupMove): server for everyone, client for
-- LocalPlayer. Both realms run the teleport on the same move command in the same
-- tick, so the local view moves the instant you cross instead of waiting ~RTT for
-- the server's snapshot to confirm it (client-side prediction).
-- Non-player entities go through ENT:Touch.
local ANGLE_VR_YAW_REF = Angle(0, 0, 0)
-- Slack in front of the plane that still fires this tick - catches a slow
-- creeper whose next, accelerated tick would step over the plane.
local CROSS_SKIN = 2
-- Re-fire suppression window after a teleport (the bounce guard).
local TP_REFIRE_COOLDOWN = 0.25
---@param ply Player
---@param mv CMoveData
---@param cmd CUserCmd
local function predictPlayerTeleport(ply, mv, cmd)
    if wp.portals[1] == nil then return end
    if CLIENT and ply ~= LocalPlayer() then return end
    if not ply:Alive() then return end

    local velocity = mv:GetVelocity()
    -- Known gap: crossings are only checked while moving, so a player standing still on a floor portal stays put.
    if velocity:LengthSqr() < 1 then return end

    -- sinceTp > 0 excludes the teleport tick's own resims (CurTime is the tick time).
    local sinceTp = ply.wpTpAt and (CurTime() - ply.wpTpAt) or nil
    local recentTp = sinceTp ~= nil and sinceTp > 0 and sinceTp < TP_REFIRE_COOLDOWN
    -- Noclip loses the mirrored exit velocity, so a same-facing pair ping-pongs.
    if recentTp and ply:GetMoveType() == MOVETYPE_NOCLIP then return end

    local origin = mv:GetOrigin()
    local frameTime = FrameTime()

    -- Two crossing points: the player's eye (the normal case) and the hull
    -- centre, so a portal angled away from the eyeline (e.g. on the floor) can be
    -- entered without putting your eye right up to it; fire when EITHER crosses.
    -- They differ only by 28*forward.z, so walls are unchanged, only floors gain it.
    local eyePos = ply:EyePos()
    local nextEyeX = eyePos.x + velocity.x * frameTime
    local nextEyeY = eyePos.y + velocity.y * frameTime
    local nextEyeZ = eyePos.z + velocity.z * frameTime
    local omins, omaxs = ply:OBBMins(), ply:OBBMaxs()
    local hullCenterX = origin.x + (omins.x + omaxs.x) * 0.5
    local hullCenterY = origin.y + (omins.y + omaxs.y) * 0.5
    local hullCenterZ = origin.z + (omins.z + omaxs.z) * 0.5
    local nextCenterX = hullCenterX + velocity.x * frameTime
    local nextCenterY = hullCenterY + velocity.y * frameTime
    local nextCenterZ = hullCenterZ + velocity.z * frameTime

    for _, portal in ipairs(wp.portals) do
        -- A portal can be in the registry before its NetworkVar accessors are
        -- wired up (registered late in Initialize, but a stale entry could
        -- survive a frame). Skip until it's fully alive.
        if not IsValid(portal) or not portal.GetOpen then goto cont end
        if not (portal:GetOpen() and portal:GetEnableTeleport()) then goto cont end

        local exit = portal:GetExit()
        if not IsValid(exit) then goto cont end

        local fwd = portal:GetForward()
        if velocity:Dot(fwd) >= 0 then goto cont end

        local pos = portal:GetPos()
        -- Plane = portal:GetPos(), the same plane cl_render.lua culls on, so the
        -- teleport must fire before the cull hides the volume.
        local distNow  = (eyePos.x - pos.x) * fwd.x + (eyePos.y - pos.y) * fwd.y + (eyePos.z - pos.z) * fwd.z
        -- Thick portals allow firing back to the cull plane (their walkable volume),
        -- except in noclip where the un-mirrored velocity would just re-fire the bounce.
        local thickness = portal:GetThickness()
        local backLimit = (thickness > 0 and ply:GetMoveType() ~= MOVETYPE_NOCLIP) and -thickness or 0
        -- Behind the plane: block within the re-fire window (bounce); past it pick up a
        -- slow-crosser, but only within the visible face so far-behind steps don't yank you in.
        local limit = recentTp and backLimit or math.min(backLimit, wp.PortalFaceOffset(portal))
        if distNow <= limit then goto cont end
        local distNext = (nextEyeX - pos.x) * fwd.x + (nextEyeY - pos.y) * fwd.y + (nextEyeZ - pos.z) * fwd.z
        local centerNow  = (hullCenterX - pos.x) * fwd.x + (hullCenterY - pos.y) * fwd.y + (hullCenterZ - pos.z) * fwd.z
        local centerNext = (nextCenterX - pos.x) * fwd.x + (nextCenterY - pos.y) * fwd.y + (nextCenterZ - pos.z) * fwd.z
        -- "Reaches" = crosses next tick, or already within CROSS_SKIN moving
        -- toward the plane (the slow-walk net; fast movers hit the cross first).
        local eyeReaches    = distNext   <= 0 or distNow   <= CROSS_SKIN
        local centerReaches = centerNext <= 0 or centerNow <= CROSS_SKIN
        if not (eyeReaches or centerReaches) then goto cont end

        -- Face bounds: fire if EITHER the hull centre or the eye projects inside
        -- the opening, matching the eye-OR-centre crossing above. Centre covers
        -- the jump-over (eye clears the top edge while the body passes through);
        -- eye covers a portal smaller than the player mounted off-centre, where
        -- the eye enters the hole but the centre misses the face.
        local mins, maxs = portal:GetCollisionBounds()
        local lc = portal:WorldToLocal(Vector(hullCenterX, hullCenterY, hullCenterZ))
        local le = portal:WorldToLocal(eyePos)
        local centerInFace = lc.y >= mins.y and lc.y <= maxs.y and lc.z >= mins.z and lc.z <= maxs.z
        local eyeInFace    = le.y >= mins.y and le.y <= maxs.y and le.z >= mins.z and le.z <= maxs.z
        if not (centerInFace or eyeInFace) then goto cont end

        -- This runs on both client and server, so a consumer adds its wp-shouldtp hook on both; the server's answer wins.
        if hook.Run("wp-shouldtp", portal, ply) == false then goto cont end

        -- Capture pre-teleport state for the debug HUD before any mutation.
        local oldEyeAng = cmd:GetViewAngles()
        local oldVel = Vector(velocity.x, velocity.y, velocity.z)

        local newPos = wp.TransformPortalPos(origin, portal, exit)
        local newVel = wp.TransformPortalVector(velocity, portal, exit)
        local newAng = wp.TransformPortalAngle(oldEyeAng, portal, exit)

        -- Keep eyeline level when teleporting through a roll.
        local height = ply:OBBMaxs().z
        local upRot = Vector(0, 0, height)
        upRot:Rotate(Angle(0, 0, newAng.r))
        newPos = newPos + Vector(0, 0, (upRot.z - height) / 2)

        local clampedAng = Angle(newAng.p, newAng.y, 0)
        mv:SetOrigin(newPos)
        mv:SetVelocity(newVel)
        -- Some movement code reads the entity velocity, not the move's, so mirror
        -- there too. SetLocalVelocity: SetAbsVelocity no-ops for a predicted player.
        ply:SetLocalVelocity(newVel)
        mv:SetAngles(clampedAng)
        -- Game movement builds the WASD wish-dir from the move angles, not the view;
        -- without SetMoveAngles the tick after teleport steers along the old heading.
        mv:SetMoveAngles(clampedAng)
        cmd:SetViewAngles(clampedAng)
        -- Every pass (resim included): resets the AbsOrigin interp cache and makes
        -- ply:GetPos() report the destination before wp-teleport runs, so a consumer
        -- unstick resolves against it. First-time-only would leave the player stuck
        -- at the raw transform for ~RTT at high ping.
        ply:SetPos(newPos)
        -- SetEyeAngles actually rotates the camera (cmd:SetViewAngles alone
        -- no-ops). Client + first-time only: a server write or a resim re-write
        -- both snap back mouse moved during the window. SP runs no client
        -- prediction, so there the server write is the only path.
        -- Known limit: at high ping the client and server can teleport on different ticks, rotating the view
        -- twice. Guessing the unrotated angle misfires near the exit, and not rotating the eye angles at all
        -- would break aiming for every addon.
        if (CLIENT and IsFirstTimePredicted()) or (SERVER and game.SinglePlayer()) then
            ply:SetEyeAngles(clampedAng)
        end

        if SERVER then
            if vrmod and vrmod.IsPlayerInVR(ply) then
                net.Start("WorldPortals_VRMod_SetAngle")
                    net.WriteDouble(wp.TransformPortalAngle(ANGLE_VR_YAW_REF, portal, exit).y)
                net.Send(ply)
            end
            ply:ForcePlayerDrop()
            portal:TriggerOutput("OnPlayerTeleportFromMe", ply)
            exit:TriggerOutput("OnPlayerTeleportToMe", ply)
            hook.Run("wp-teleport", portal, ply, newPos, newAng)
            -- Fold a consumer's ply:SetPos relocation back into mv, else
            -- FinishMove reverts it. newPos rides out in the broadcast below.
            local finalPos = ply:GetPos()
            if finalPos ~= newPos then
                mv:SetOrigin(finalPos)
                newPos = finalPos
            end
            -- Remote clients need an immediate update; the crosser predicted it.
            net.Start("WorldPortals_Teleport")
                net.WriteEntity(portal)
                net.WriteEntity(ply)
                net.WriteVector(newPos)
                net.WriteAngle(newAng)
            net.Broadcast()
        else
            -- CLIENT (LocalPlayer), every pass - first-time AND resim. The hook
            -- (and the mv re-sync below folding a consumer relocation back in)
            -- must re-run each resim or the player reverts to the raw transform
            -- for the unacked window. Consumers' wp-teleport handlers must be
            -- idempotent/resim-safe.
            hook.Run("wp-teleport", portal, ply, newPos, newAng)
            local finalPos = ply:GetPos()
            if finalPos ~= newPos then
                mv:SetOrigin(finalPos)
                newPos = finalPos
            end
            -- First-time only: arm persistent client-frame state that must NOT
            -- re-fire on resim (re-arming would reset it every frame all window).
            if IsFirstTimePredicted() then
                -- Roll fade + stair strip; shared with the SP net handler.
                if wp.ArmTeleportView then wp.ArmTeleportView(newAng) end
                -- Predict-lerp shift window: CalcView shifts the camera by
                -- (NetworkOrigin - GetPos) while the engine lerps AbsOrigin for
                -- ~RTT after the snap. SysTime, not CurTime (the future tick time).
                wp.predictedPos = newPos
                wp.predictedOldPos = origin
                wp.predictedAt = SysTime()
                wp.predictArmCount = (wp.predictArmCount or 0) + 1
                if wp.RecordTeleportEvent then
                    wp.RecordTeleportEvent(portal, origin, newPos, oldEyeAng, clampedAng, oldVel, newVel)
                end
            end
        end
        -- Arm the re-fire window (idempotent across resim).
        ply.wpTpAt = CurTime()
        -- One teleport per tick: this returns from the whole scan. `goto cont`
        -- above is the loop's "continue" (Lua has no continue keyword); `do return
        -- end` wraps the return so the `::cont::` label can follow it (a bare
        -- return must be the last statement in its block).
        do return end
        ::cont::
    end
end
hook.Add("SetupMove", "WorldPortals_PredictTeleport", predictPlayerTeleport)

-- True when `trace` reaches the portal -- it is nearer than the first real obstruction. A door
-- filling the portal's own opening (solid serverside only) is not one: wp-tracefilter names a portal's
-- far-side door, so this portal's near door is its exit's, and hitting only that still reaches it.
---@param portalEnt linked_portal_door
---@param portalDist number
---@param trace TraceResult
---@return boolean
local function portalReached(portalEnt, portalDist, trace)
    if portalDist < trace.HitPos:Distance(trace.StartPos) then return true end
    local exit = portalEnt:GetExit()
    return IsValid(exit) and trace.Entity == hook.Run("wp-tracefilter", exit)
end

-- Tracers for HL2's built-in shooters, which pick theirs in C++ where Lua can't see. The gunship and strider
-- tracers draw nothing at speed 0.
local CLASS_TRACER = {
    npc_turret_floor     = { "AR2Tracer",        8000 },
    weapon_ar2           = { "AR2Tracer",        8000 },
    npc_helicopter       = { "HelicopterTracer", 8000 },
    npc_combine_cannon   = { "HelicopterTracer", 8000 },
    prop_vehicle_apc     = { "HelicopterTracer", 8000 },
    prop_vehicle_airboat = { "AirboatGunTracer", 10000 },
    npc_combinegunship   = { "GunshipTracer",    8000 },
    npc_combinedropship  = { "GunshipTracer",    16000 },
    npc_strider          = { "StriderTracer",    5000 },
    npc_turret_ground    = { "AR2Tracer",        5000 },
}

-- Draws the tracer in two parts, gun to portal and exit to hit, instead of one straight line to the far side
---@param ent Entity
---@param name string? the weapon's tracer effect; empty looks it up in CLASS_TRACER
---@param muzzle Vector
---@param entryCross Vector
---@param exitStart Vector
---@param exitDir Vector
---@param remaining number distance left to travel past the portal
---@param filter Entity[]
local function bendTracer(ent, name, muzzle, entryCross, exitStart, exitDir, remaining, filter)
    ---@type Weapon?
    local wep
    if ent:IsNPC() or ent:IsPlayer() then
        local w = ent:GetActiveWeapon()
        if IsValid(w) then wep = w end
    end
    -- 0 lets the effect use its own speed
    local speed = 0
    if not name or name == "" then
        local t = CLASS_TRACER[ent:GetClass()] or (wep and CLASS_TRACER[wep:GetClass()])
        name = t and t[1] or "Tracer"
        speed = t and t[2] or 0
    end
    local far = util.RealTraceLine({ start = exitStart, endpos = exitStart + exitDir * remaining, filter = filter }).HitPos

    -- Effects only reach players near where they end, so someone watching through the portal would miss a half.
    -- Send both halves to players near either side (singleplayer already sends to everyone).
    ---@type CRecipientFilter?
    local viewers
    if SERVER and not game.SinglePlayer() then
        viewers = RecipientFilter()
        viewers:AddPAS(entryCross)
        viewers:AddPAS(exitStart)
        viewers:AddPAS(far)
        -- The shooter's client already drew it when it predicted the shot
        if ent:IsPlayer() then viewers:RemovePlayer(ent) end
    end

    -- From the muzzle as each player sees the gun: the shooter's first-person gun, everyone else's view of it
    local muzzleEnt = wep or ent
    local muzzleIdx = muzzleEnt:LookupAttachment("muzzle")
    local a = EffectData()
    a:SetStart(muzzle)
    a:SetOrigin(entryCross)
    a:SetEntity(muzzleEnt)
    -- A new EffectData() still holds the last effect's values (they share one underlying object), so set every field
    a:SetScale(speed)
    if muzzleIdx and muzzleIdx > 0 then
        a:SetAttachment(muzzleIdx)
        a:SetFlags(2) -- TRACER_FLAG_USEATTACHMENT
    else
        a:SetAttachment(0)
        a:SetFlags(0)
    end
    util.Effect(name, a, true, viewers)

    local b = EffectData()
    b:SetStart(exitStart)
    b:SetOrigin(far)
    b:SetEntity(ent)
    b:SetScale(speed)
    b:SetAttachment(0)
    b:SetFlags(0)
    util.Effect(name, b, true, viewers)
end

-- A player's shot starts at their eyes, so the tracer starts at the gun's muzzle instead
---@param ent Entity
---@param source Vector
---@return Vector
local function muzzlePos(ent, source)
    if ent:IsNPC() or ent:IsPlayer() then
        local wep = ent:GetActiveWeapon()
        if IsValid(wep) then
            local a = wep:LookupAttachment("muzzle")
            if a and a > 0 then
                local at = wep:GetAttachment(a)
                if at then return at.Pos end
            end
        end
    end
    return source
end

-- A player's shot draws from the shared random stream so the predicted shot and the server's agree
---@param ent Entity
---@param seed number
---@return number
local function spreadRand(ent, seed)
    if ent:IsPlayer() then return util.SharedRandom("wp_spread", -0.5, 0.5, seed) end
    return math.Rand(-0.5, 0.5)
end

-- The engine's spread sample (shot_manipulator.h ApplySpread)
---@param dir Vector
---@param spread Vector
---@param ent Entity the shooter
---@param pellet integer keeps each pellet's draws apart
---@return Vector
local function applySpread(dir, spread, ent, pellet)
    local ang = dir:Angle()
    local x, y
    local seed = pellet * 1000
    repeat
        x = spreadRand(ent, seed) + spreadRand(ent, seed + 1)
        y = spreadRand(ent, seed + 2) + spreadRand(ent, seed + 3)
        seed = seed + 4
    until x * x + y * y <= 1
    local out = dir + ang:Right() * (x * spread.x) + ang:Up() * (y * spread.y)
    out:Normalize()
    return out
end

-- Where one shotgun pellet enters and leaves the portal; nil if it misses
---@param portalEnt linked_portal_door
---@param src Vector
---@param pdir Vector
---@return Vector? entryCross
---@return Vector? exitStart
---@return Vector? exitDir
---@return number? crossDist
local function pelletCrossing(portalEnt, src, pdir)
    local hit = wp.GetFirstPortalHit(src, pdir)
    if hit.Entity ~= portalEnt then return nil end
    local exit = portalEnt:GetExit()
    return hit.HitPos,
        wp.TransformPortalPos(hit.HitPos, portalEnt, exit),
        wp.TransformPortalAngle(pdir:Angle(), portalEnt, exit):Forward(),
        hit.Distance
end

-- Per-shooter bullet count, so tracers keep the gun's every-few-shots rhythm
local tracerSeq = setmetatable({}, { __mode = "k" })

hook.Add("EntityFireBullets", "WorldPortals_Bullets", function(ent,data)
    if wp.portals[1] == nil then return end
    local src, dir, distance = data.Src, data.Dir, data.Distance
    if not src then return end
    if not dir then return end
    if not distance then return end
    -- Sampled here so the crossing, the bullet and the tracer share one direction. A multi-pellet blast keeps
    -- data.Spread instead: one baked direction would collapse its cone.
    local multi = (data.Num or 1) > 1
    local hasSpread = data.Spread ~= nil and (data.Spread.x ~= 0 or data.Spread.y ~= 0)
    local fireDir = (hasSpread and not multi) and applySpread(dir, data.Spread, ent, 0) or dir

    ---@type Entity[]
    local bulletFilter = {ent}
    if data.IgnoreEntity then table.insert(bulletFilter, data.IgnoreEntity) end
    local trace = util.RealTraceLine({
        start = src,
        endpos = src + fireDir * distance,
        filter = bulletFilter,
    })

    local portal = wp.GetFirstPortalHit(src, fireDir)
    local portalEnt = portal.Entity

    if IsValid(portalEnt) and portalReached(portalEnt, portal.Distance, trace) then
        if hook.Run("wp-trace", portalEnt)~=false then
            data.Src=wp.TransformPortalPos( portal.HitPos, portalEnt, portalEnt:GetExit() )
            data.Dir=wp.TransformPortalAngle( fireDir:Angle(), portalEnt, portalEnt:GetExit() ):Forward()
            -- Already sampled into data.Dir
            if hasSpread and not multi then data.Spread = Vector(0, 0, 0) end

            local traceFilter = hook.Run("wp-tracefilter", portalEnt)
            if IsValid(traceFilter) then
                data.IgnoreEntity = traceFilter
            end

            -- Off on both client and server, or the shooter still sees the engine's straight one
            local freq = data.Tracer or 0
            if freq > 0 then
                -- The engine doesn't send the shooter the server's copy, so their own game draws it
                local draws = SERVER or (not game.SinglePlayer() and ent == LocalPlayer() and IsFirstTimePredicted())
                -- A shotgun gets a tracer per pellet, each with its own random spread, as Lua can't see where the
                -- engine sent them
                if draws then
                    local count = data.Num or 1
                    local c = tracerSeq[ent] or 0
                    local muzzle = muzzlePos(ent, src)
                    local tfilter = IsValid(traceFilter) and { ent, traceFilter } or { ent }
                    for i = 1, count do
                        c = c + 1
                        if multi or c % freq == 0 then
                            local eCross, eSrc, eDir, cdist = portal.HitPos, data.Src, data.Dir, portal.Distance
                            if multi then
                                local a, b, d, e = pelletCrossing(portalEnt, src, applySpread(dir, data.Spread, ent, i))
                                if a and b and d and e then eCross, eSrc, eDir, cdist = a, b, d, e end
                            end
                            bendTracer(ent, data.TracerName, muzzle, eCross, eSrc, eDir, distance - cdist, tfilter)
                        end
                    end
                    tracerSeq[ent] = c
                end
                data.Tracer = 0
            end

            return true
        end
    end
end)

if not util.RealTraceLine then
    -- A typed local keeps the detour below from leaking back into RealTraceLine's type.
    ---@type fun(traceConfig: Trace): TraceResult
    local engineTraceLine = util.TraceLine
    util.RealTraceLine = engineTraceLine
end

---@param data Trace
---@return TraceResult
function WorldPortals_TraceLine(data)
    local trace = util.RealTraceLine(data)
    if wp.portals[1] == nil then return trace end
    local portal = wp.GetFirstPortalHit(trace.StartPos, trace.Normal)
    local portalEnt = portal.Entity

    if IsValid(portalEnt) and portalReached(portalEnt, portal.Distance, trace) then
        if hook.Run("wp-trace", portalEnt)~=false then
            local dir = wp.TransformPortalAngle( trace.Normal:Angle(), portalEnt, portalEnt:GetExit() ):Forward()
            local startPos = wp.TransformPortalPos( portal.HitPos, portalEnt, portalEnt:GetExit() )

            local dataStart, dataEnd = data.start, data.endpos
            if not dataStart or not dataEnd then return trace end
            local length = dataStart:Distance(dataEnd)
            local usedLength = portal.Distance

            local endPos = dir
            endPos:Mul(length + 32 - usedLength)
            endPos:Add(startPos)
            
            local hookFilter = hook.Run("wp-tracefilter", portalEnt)
            local newFilter = data.filter
            -- whitelist only applies to a table filter, so only then is it passed on
            local whitelist = data.whitelist and type(newFilter) == "table" or false
            if IsValid(hookFilter) then
                if newFilter == nil then
                    newFilter = hookFilter
                elseif type(newFilter) == "table" then
                    newFilter = {unpack(newFilter)}
                    if whitelist then
                        -- A whitelist lists what may be hit, so the door is taken out of it instead
                        table.RemoveByValue(newFilter, hookFilter)
                    else
                        table.insert(newFilter, hookFilter)
                    end
                elseif type(newFilter) == "function" then
                    local callerFilter = newFilter
                    ---@param ent Entity
                    ---@return boolean
                    newFilter = function(ent)
                        if ent == hookFilter then return false end
                        return callerFilter(ent)
                    end
                else
                    newFilter = {newFilter, hookFilter}
                end
            end

            -- Everything the caller asked of the trace holds past the portal too
            local tr = util.RealTraceLine({
                start = startPos,
                endpos = endPos,
                mask = data.mask,
                filter = newFilter,
                whitelist = whitelist,
                ignoreworld = data.ignoreworld,
                collisiongroup = data.collisiongroup,
                hitclientonly = data.hitclientonly,
            })
            -- Report the StartPos the caller asked for, not the exit-side start
            -- (else e.g. the camera tool spawns inside the portal). HitPos/Normal
            -- stay exit-side, so see-through traces are unchanged.
            tr.StartPos = trace.StartPos
            -- Mark the trace as having crossed a portal, so consumers can detect it
            tr.WorldPortal = portalEnt
            -- A caller that passed output reads the result there, which still holds the pre-portal trace
            local output = data.output
            if output then
                table.Empty(output)
                table.Merge(output, tr)
                return output
            end
            return tr
        end
    end
    return trace
end

-- This replaces util.TraceLine for every addon, so a bug here breaks all of their traces. It's set
-- again once every addon has loaded, in case another addon replaced it after us.
util.TraceLine = WorldPortals_TraceLine
hook.Add("InitPostEntity", "WorldPortals_TraceLine", function()
    util.TraceLine = WorldPortals_TraceLine
end)