-- NPC debug

-- A developer overlay (worldportals_debug_npc). It draws the shot each NPC has through a portal, or a grey marker
-- on one that's trying to shoot through a portal and has no shot. Admin only.

if SERVER then
    util.AddNetworkString("WorldPortals_NPCDebug")
    util.AddNetworkString("WorldPortals_NPCDebugState")

    ---@class wp
    ---@field npcdebug_watchers table<Player, true>

    local SEND_INTERVAL = 0.1
    local send_next = 0
    -- Kept on wp so a Lua refresh doesn't forget who asked
    wp.npcdebug_watchers = wp.npcdebug_watchers or {}
    local watchers = wp.npcdebug_watchers

    -- Admins only, as it gives away the position of every player an NPC is targeting
    net.Receive("WorldPortals_NPCDebug", function(_, ply)
        if net.ReadBool() and ply:IsAdmin() then watchers[ply] = true else watchers[ply] = nil end
    end)

    -- How strongly to draw a shot: 1 while firing, falling to 0 while the NPC keeps firing at the last-seen spot
    ---@param rec wp_portalfire
    ---@param now number CurTime
    ---@return number
    local function shot_fade(rec, now)
        if rec.firing then return 1 end
        if not (IsValid(rec.proxy) and rec.lost_at) then return 0 end
        return math.Clamp(1 - (now - rec.lost_at) / wp.portalfire_grace, 0, 1)
    end

    hook.Add("Think", "WorldPortals_NPCDebugSend", function()
        if next(watchers) == nil then return end
        -- The wall clock: this paces what goes down the net channel, which doesn't speed up or slow down with the game
        local wall = RealTime()
        if wall < send_next then return end
        send_next = wall + SEND_INTERVAL
        local now = CurTime()

        ---@type Player[]
        local recipients = {}
        for ply in pairs(watchers) do
            if IsValid(ply) then recipients[#recipients + 1] = ply else watchers[ply] = nil end
        end
        if #recipients == 0 then return end

        ---@type wp_portalfire[]
        local recs = {}
        for shooter, rec in pairs(wp.portalfire) do
            if IsValid(shooter) then recs[#recs + 1] = rec end
        end

        net.Start("WorldPortals_NPCDebugState")
        net.WriteUInt(#recs, 8)
        for _, rec in ipairs(recs) do
            net.WriteVector(rec.from or vector_origin)
            local cross, portal, target_pos = rec.cross, rec.portal, rec.target_pos
            local exit = IsValid(portal) and portal:GetExit()
            local fade = shot_fade(rec, now)
            if fade > 0 and cross and target_pos and portal and IsValid(exit) then
                net.WriteBool(true)
                net.WriteVector(cross)
                net.WriteVector(wp.TransformPortalPos(cross, portal, exit))
                net.WriteVector(target_pos)
                net.WriteFloat(fade)
            else
                net.WriteBool(false)
            end
        end
        net.Send(recipients)
    end)

    return
end

local cv_enabled = CreateClientConVar("worldportals_debug_npc", "0", true, false,
    "World Portals - draw the through-portal NPC fire debug overlay", 0, 1)

local COL_LINE = Color(80, 200, 255, 255)     -- gun to portal
local COL_THROUGH = Color(255, 210, 60, 255)  -- exit portal to target
local COL_CROSS = Color(255, 90, 90, 255)     -- where the shot crosses each portal
local COL_SUPPRESS = Color(255, 130, 0, 255)  -- still firing at the last-seen spot, fading out
local COL_BLOCKED = Color(140, 140, 140, 200) -- armed with no shot

---@class wp_npcdebug_row
---@field from Vector the gun
---@field cross Vector? where the shot enters the portal, nil with no shot to draw
---@field exit Vector? where it leaves the exit portal
---@field target Vector?
---@field fade number? 1 while firing, falling to 0 while it keeps firing at the last-seen spot

---@type wp_npcdebug_row[]
local rows = {}
local rows_at = 0

net.Receive("WorldPortals_NPCDebugState", function()
    ---@type wp_npcdebug_row[]
    local out = {}
    for i = 1, net.ReadUInt(8) do
        local from = net.ReadVector()
        if net.ReadBool() then
            out[i] = { from = from, cross = net.ReadVector(), exit = net.ReadVector(), target = net.ReadVector(), fade = net.ReadFloat() }
        else
            out[i] = { from = from }
        end
    end
    rows = out
    rows_at = CurTime()
end)

hook.Add("PostDrawTranslucentRenderables", "WorldPortals_NPCDebug", function(_, bSkybox)
    if bSkybox or not cv_enabled:GetBool() then return end
    -- The server has stopped sending
    if CurTime() - rows_at > 1 then return end
    for _, r in ipairs(rows) do
        local cross, exit, target, fade = r.cross, r.exit, r.target, r.fade or 0
        if not (cross and exit and target) then
            render.DrawSphere(r.from, 6, 10, 10, COL_BLOCKED)
        elseif fade >= 1 then
            render.DrawLine(r.from, cross, COL_LINE, false)
            render.DrawLine(exit, target, COL_THROUGH, false)
            render.DrawSphere(cross, 6, 10, 10, COL_CROSS)
            render.DrawSphere(exit, 6, 10, 10, COL_CROSS)
            render.DrawSphere(target, 6, 10, 10, COL_THROUGH)
        else
            local col = ColorAlpha(COL_SUPPRESS, 255 * fade)
            render.DrawLine(r.from, cross, col, false)
            render.DrawLine(exit, target, col, false)
            render.DrawSphere(target, 6, 10, 10, col)
        end
    end
end)

---@param enabled boolean
local function subscribe(enabled)
    net.Start("WorldPortals_NPCDebug")
    net.WriteBool(enabled)
    net.SendToServer()
end

cvars.AddChangeCallback("worldportals_debug_npc", function(_, _, new)
    subscribe(tobool(new))
end, "WorldPortals_NPCDebug")

-- The convar can already be on when joining
hook.Add("InitPostEntity", "WorldPortals_NPCDebug", function()
    if cv_enabled:GetBool() then subscribe(true) end
end)
