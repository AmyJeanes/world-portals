-- Render

-- Also send the client what's around the exit portal; otherwise the view through the portal shows nothing there.
hook.Add( "SetupPlayerVisibility", "WorldPortals_AddPVS", function( ply, ent )
    for _, portal in ipairs( wp.portals ) do
        if ply:TestPVS( portal:GetPos() ) then
            local exitPortal = portal:GetExit()
            if IsValid(exitPortal) and (not ply:TestPVS( exitPortal:GetPos() )) then
                AddOriginToPVS( exitPortal:GetPos() )
            end
        end
    end
end )


-- Make sure that all portals have found their exit
-- Sometimes the entrance portal will be initialized before the exit
local function PairWithExits()
    for _, portal in ipairs( wp.portals ) do
        if not IsValid( portal:GetExit() ) then
            local name = portal:GetPartnerName()
            if name and name ~= "" then
                portal:SetExit( ents.FindByName( name )[1] )
            end
        end
    end
end
hook.Add( "InitPostEntity", "WorldPortals_PairWithExits", PairWithExits )
hook.Add( "PostCleanupMap", "WorldPortals_PairWithExits", PairWithExits )
