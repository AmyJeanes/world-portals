-- NPC combat

-- Lets NPCs shoot through portals. NPCs can't see through portals, so this works out where an NPC has to
-- aim for its shot to go through a portal and hit the target.

if not SERVER then return end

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
---@param mask MASK MASK_SHOT to check a shot, MASK_BLOCKLOS to check sight
---@return boolean
function wp.PortalShotReaches(portal, shooter, from, seen_pos, tcenter, reach, mask)
    SHOT_TRACE.start, SHOT_TRACE.endpos, SHOT_TRACE.filter, SHOT_TRACE.mask = from, seen_pos, shooter, mask
    local tr = util.TraceLine(SHOT_TRACE)
    return tr.WorldPortal == portal and tr.HitPos:DistToSqr(tcenter) <= reach * reach
end
