local addonName, ns = ...

-- /way: map pins from coordinates, one stop or a route of several.
--
--   /way 35,56                      a pin in the current zone
--   /way Elwynn Forest 35.2 56.8    a pin in a named zone (or #mapID)
--   /way 35,56 Chest; 36,52; 39,61  a route, stops separated by ";"
--   /way next | clear               skip the current stop | drop the route
--
-- Blizzard allows one map pin at a time, so the current stop gets
-- Blizzard's pin and super-tracking (the on-screen arrow and distance),
-- and the later stops get numbered pins of KUI's own on the world map. On
-- reaching a stop the route moves on to the next. A zone named on one stop
-- carries over to the ones after it.

local ARRIVE_YARDS = 10 -- how close counts as reaching a stop
local PIN_TEMPLATE = "KUIWaypointPinTemplate" -- Waypoints.xml

-- The active route, or nil: { stops = { { mapID, x, y, label }, ... }, index }
-- with x, y in 0..1
local route
local provider -- world map data provider for the numbered pins
local ticker -- arrival check while a route is active
local settingPin -- true while KUI itself changes Blizzard's pin

---------------------------------------------------------------------------
-- Zone names
---------------------------------------------------------------------------

local zoneIndex -- normalized name -> list of map infos, built on first use

local function Normalize(name)
	return (strlower(name):gsub("[^%w]", ""))
end

-- Preferred map type when several maps share a name (Dungeon floors and
-- Micro maps often reuse the name of the zone they sit in)
local TYPE_RANK = {}
local function Rank(info)
	return TYPE_RANK[info.mapType] or 9
end

local function BuildZoneIndex()
	local T = Enum.UIMapType
	TYPE_RANK[T.Zone] = 1
	TYPE_RANK[T.Continent] = 2
	TYPE_RANK[T.Micro] = 3
	TYPE_RANK[T.Dungeon] = 4

	-- Walk up from wherever the player is to the top of the map tree, so
	-- this works whatever the client's world map root is
	local root = C_Map.GetBestMapForUnit("player")
	local info = root and C_Map.GetMapInfo(root)
	while info and info.parentMapID and info.parentMapID ~= 0 do
		root = info.parentMapID
		info = C_Map.GetMapInfo(root)
	end
	if not root then return end

	zoneIndex = {}
	local function Add(mapInfo)
		local key = Normalize(mapInfo.name or "")
		if key ~= "" then
			zoneIndex[key] = zoneIndex[key] or {}
			tinsert(zoneIndex[key], mapInfo)
		end
	end
	if info then Add(info) end
	for _, child in ipairs(C_Map.GetMapChildrenInfo(root, nil, true) or {}) do
		Add(child)
	end
end

local function BestOf(list)
	local best
	for _, info in ipairs(list) do
		if not best or Rank(info) < Rank(best) then best = info end
	end
	return best
end

-- mapID for a zone name, or nil and an error message. An exact name wins;
-- otherwise the name may be the start of one ("elwynn", "stormwind").
local function FindZone(name)
	if not zoneIndex then BuildZoneIndex() end
	if not zoneIndex then return nil, "the map isn't available here." end

	local key = Normalize(name)
	if zoneIndex[key] then return BestOf(zoneIndex[key]).mapID end

	local matches = {}
	for k, list in pairs(zoneIndex) do
		if k:sub(1, #key) == key then tinsert(matches, BestOf(list)) end
	end
	if #matches == 0 then return nil, format("no zone called \"%s\".", name) end
	if #matches == 1 then return matches[1].mapID end

	-- Several zones start with it; take the best map type if only one has it
	table.sort(matches, function(a, b)
		if Rank(a) ~= Rank(b) then return Rank(a) < Rank(b) end
		return a.name < b.name
	end)
	if Rank(matches[1]) < Rank(matches[2]) then return matches[1].mapID end
	local names = {}
	for i = 1, math.min(#matches, 5) do names[i] = matches[i].name end
	return nil, format("\"%s\" could be %s.", name, table.concat(names, ", "))
end

-- The zone the player is in. Inside caves and buildings the best map is a
-- small Micro map, but coordinates people share are for the zone around it.
local function PlayerZone()
	local mapID = C_Map.GetBestMapForUnit("player")
	local info = mapID and C_Map.GetMapInfo(mapID)
	while info and info.mapType == Enum.UIMapType.Micro and info.parentMapID and info.parentMapID ~= 0 do
		mapID = info.parentMapID
		info = C_Map.GetMapInfo(mapID)
	end
	return mapID
end

local function ZoneName(mapID)
	local info = C_Map.GetMapInfo(mapID)
	return info and info.name or ("map " .. mapID)
end

---------------------------------------------------------------------------
-- Parsing
---------------------------------------------------------------------------

local function StopText(stop)
	local text = format("%s %.1f, %.1f", ZoneName(stop.mapID), stop.x * 100, stop.y * 100)
	if stop.label then text = text .. " (" .. stop.label .. ")" end
	return text
end

-- Stops from "[zone] x y [label]; [zone] x y [label]; ...", or nil and an
-- error message. Coordinates are percentages, separated by spaces or a comma.
local function ParseStops(msg)
	local stops = {}
	local mapID = PlayerZone()
	for part in (msg .. ";"):gmatch("([^;]*);") do
		local segment = strtrim(part)
		if segment ~= "" then
			local zone, x, y, label
			local id, rest = segment:match("^#(%d+)%s*(.*)$")
			if id then
				zone, segment = tonumber(id), rest
			end
			local before
			before, x, y, label = segment:match("^(.-)(%d+%.?%d*)[%s,]+(%d+%.?%d*)(.*)$")
			if not x then
				return nil, format("no coordinates in \"%s\".", segment)
			end
			before = strtrim((strtrim(before):gsub(",$", "")))
			if before ~= "" then
				local err
				zone, err = FindZone(before)
				if not zone then return nil, err end
			end
			if zone then
				if not C_Map.GetMapInfo(zone) then return nil, format("no map #%d.", zone) end
				mapID = zone
			end
			if not mapID then return nil, "can't tell which zone you're in; name one." end

			x, y = tonumber(x), tonumber(y)
			if x > 100 or y > 100 then
				return nil, format("%s, %s isn't a map coordinate (0 to 100).", x, y)
			end
			label = strtrim((label:gsub("^[%s,]+", "")))
			tinsert(stops, { mapID = mapID, x = x / 100, y = y / 100, label = label ~= "" and label or nil })
		end
	end
	if #stops == 0 then return nil, "no coordinates given." end
	return stops
end

---------------------------------------------------------------------------
-- The route
---------------------------------------------------------------------------

local function RefreshPins()
	if provider and provider:GetMap() and provider:GetMap():IsShown() then
		provider:RefreshAllData()
	end
end

-- Whether Blizzard's pin is still on the route's current stop
local function PinIsOurs()
	local stop = route and route.stops[route.index]
	if not stop then return false end
	local pos = C_Map.GetUserWaypointPositionForMap(stop.mapID)
	return pos ~= nil and math.abs(pos.x - stop.x) < 0.0005 and math.abs(pos.y - stop.y) < 0.0005
end

local function StopRoute()
	route = nil
	if ticker then
		ticker:Cancel()
		ticker = nil
	end
	RefreshPins()
end

-- Puts Blizzard's pin and the arrow on the current stop. Where Blizzard
-- won't allow a pin (some instances, or a game rule), the stop still gets
-- KUI's own pin on the world map.
local function ShowCurrentStop()
	local stop = route.stops[route.index]
	route.blizzardPin = false
	if C_Map.CanSetUserWaypointOnMap(stop.mapID) then
		settingPin = true
		route.blizzardPin = C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(stop.mapID, stop.x, stop.y))
		if route.blizzardPin then C_SuperTrack.SetSuperTrackedUserWaypoint(true) end
		settingPin = false
	end
	RefreshPins()
end

local function Announce(prefix)
	local stop = route.stops[route.index]
	local count = #route.stops
	local where = count > 1 and format("stop %d of %d: ", route.index, count) or ""
	ns.Print(prefix .. where .. StopText(stop))
	if not route.blizzardPin then
		ns.Print("Blizzard doesn't allow a map pin there, so there's no arrow; the stop is on the world map.")
	end
end

-- Stop's position on another map, through world coordinates; nil if that
-- map doesn't contain it
local scratch = {}
local function PositionOnMap(stop, mapID)
	if mapID == stop.mapID then return stop.x, stop.y end
	scratch.vec = scratch.vec or CreateVector2D(0, 0)
	scratch.vec:SetXY(stop.x, stop.y)
	local continentID, worldPos = C_Map.GetWorldPosFromMapPos(stop.mapID, scratch.vec)
	if not continentID then return end
	local _, pos = C_Map.GetMapPosFromWorldPos(continentID, worldPos, mapID)
	if not pos then return end
	local x, y = pos:GetXY()
	if x >= 0 and x <= 1 and y >= 0 and y <= 1 then return x, y end
end

-- Yards from the player to the stop, or nil where positions are hidden
-- (instances) or the stop is on another continent
local function DistanceTo(stop)
	local playerPos = C_Map.GetPlayerMapPosition(stop.mapID, "player")
	if not playerPos then return end
	local c1, w1 = C_Map.GetWorldPosFromMapPos(stop.mapID, playerPos)
	scratch.vec = scratch.vec or CreateVector2D(0, 0)
	scratch.vec:SetXY(stop.x, stop.y)
	local c2, w2 = C_Map.GetWorldPosFromMapPos(stop.mapID, scratch.vec)
	if not c1 or c1 ~= c2 then return end
	local x1, y1 = w1:GetXY()
	local x2, y2 = w2:GetXY()
	return math.sqrt((x1 - x2) ^ 2 + (y1 - y2) ^ 2)
end

-- Moves to the next stop, or ends the route after the last one. Blizzard's
-- pin stays on the last stop, as it does when you reach a pin you placed.
local function Advance(reached)
	if route.index >= #route.stops then
		if not reached then
			ns.Print("that was the last stop, route cleared.")
		elseif #route.stops > 1 then
			ns.Print("route finished.")
		end
		StopRoute()
		return
	end
	route.index = route.index + 1
	ShowCurrentStop()
	if reached then PlaySound(SOUNDKIT.UI_MAP_WAYPOINT_CLICK_TO_PLACE) end
	Announce(reached and "next, " or "")
end

local function CheckArrival()
	if not route then return end
	-- Remembered for NAVIGATION_DESTINATION_REACHED, which Blizzard's own
	-- handler may already have cleared super-tracking for
	route.tracked = route.blizzardPin and C_SuperTrack.IsSuperTrackingUserWaypoint()
	local distance = DistanceTo(route.stops[route.index])
	if distance and distance <= ARRIVE_YARDS then Advance(true) end
end

local function StartRoute(stops)
	route = { stops = stops, index = 1 }
	ShowCurrentStop()
	Announce(#stops > 1 and "route set, " or "waypoint set: ")
	if not ticker then ticker = C_Timer.NewTicker(0.5, CheckArrival) end
end

local events = CreateFrame("Frame")
events:SetScript("OnEvent", function(_, event, arg1)
	if not route then return end
	if event == "NAVIGATION_DESTINATION_REACHED" then
		-- arg1 is true for points along a path, not the destination.
		-- Blizzard clears super-tracking in its own handler for this event,
		-- so the next stop is set a frame later, after it has run.
		-- The arrival check may have moved on by then. Only counts if the
		-- arrow was on the route's pin, not a quest.
		if not arg1 and route.tracked and PinIsOurs() then
			local index = route.index
			C_Timer.After(0, function()
				if route and route.index == index then Advance(true) end
			end)
		end
	elseif event == "USER_WAYPOINT_UPDATED" then
		-- Removing Blizzard's pin, or placing another, ends the route
		if not settingPin and route.blizzardPin and not PinIsOurs() then
			ns.Print("map pin moved, route cleared.")
			StopRoute()
		end
	end
end)
events:RegisterEvent("NAVIGATION_DESTINATION_REACHED")
events:RegisterEvent("USER_WAYPOINT_UPDATED")

---------------------------------------------------------------------------
-- World map pins for the stops after the current one
---------------------------------------------------------------------------

KUIWaypointPinMixin = CreateFromMixins(MapCanvasPinMixin)

function KUIWaypointPinMixin:OnLoad()
	self:SetScalingLimits(1, 1.0, 1.2)

	-- A filled circle with a black ring and the stop's number
	local function Circle(layer, sublevel, inset)
		local tex = self:CreateTexture(nil, layer, nil, sublevel)
		tex:SetPoint("TOPLEFT", inset, -inset)
		tex:SetPoint("BOTTOMRIGHT", -inset, inset)
		local mask = self:CreateMaskTexture()
		mask:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask",
			"CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
		mask:SetAllPoints(tex)
		tex:AddMaskTexture(mask)
		return tex
	end
	self.Ring = Circle("BACKGROUND", 0, 0)
	self.Ring:SetColorTexture(0, 0, 0, 1)
	self.Fill = Circle("BACKGROUND", 1, 1.5)
	self.Number = ns.CreateText(self, ns.fonts.small, "CENTER")
	self.Number:SetPoint("CENTER", 0.5, 0)
end

-- The map sets pass-through buttons on pins, which errors in combat; these
-- pins take no clicks anyway
function KUIWaypointPinMixin:SetPassThroughButtons() end

function KUIWaypointPinMixin:OnAcquired(index, stop, x, y, current)
	self:UseFrameLevelType("PIN_FRAME_LEVEL_WAYPOINT_LOCATION")
	self:SetPosition(x, y)
	self.index, self.stop = index, stop
	self.Number:SetText(index)
	if current then
		self.Fill:SetColorTexture(1, 0.82, 0, 1)
		self.Number:SetTextColor(0, 0, 0)
	else
		self.Fill:SetColorTexture(0.2, 0.55, 0.9, 1)
		self.Number:SetTextColor(1, 1, 1)
	end
end

function KUIWaypointPinMixin:OnMouseEnter()
	GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
	GameTooltip:SetText(format("Stop %d of %d", self.index, route and #route.stops or self.index))
	GameTooltip:AddLine(StopText(self.stop), 1, 1, 1)
	GameTooltip:Show()
end

function KUIWaypointPinMixin:OnMouseLeave()
	GameTooltip:Hide()
end

local function CreateProvider()
	provider = CreateFromMixins(MapCanvasDataProviderMixin)

	function provider:RemoveAllData()
		self:GetMap():RemoveAllPinsByTemplate(PIN_TEMPLATE)
	end

	function provider:RefreshAllData()
		self:RemoveAllData()
		if not route then return end
		local mapID = self:GetMap():GetMapID()
		if not mapID then return end
		for i = route.index, #route.stops do
			local current = i == route.index
			-- Blizzard's own pin already marks the current stop
			if not current or not route.blizzardPin then
				local stop = route.stops[i]
				local x, y = PositionOnMap(stop, mapID)
				if x then self:GetMap():AcquirePin(PIN_TEMPLATE, i, stop, x, y, current) end
			end
		end
	end

	WorldMapFrame:AddDataProvider(provider)
end

---------------------------------------------------------------------------
-- Slash command
---------------------------------------------------------------------------

local function ListRoute()
	if not route then
		ns.Print("usage: |cffffff00/way [zone] x y [label]|r, several separated by |cffffff00;|r."
			.. " Also |cffffff00/way next|r and |cffffff00/way clear|r.")
		return
	end
	ns.Print(format("route, stop %d of %d:", route.index, #route.stops))
	for i = route.index, #route.stops do
		print(format("  %d. %s", i, StopText(route.stops[i])))
	end
end

local function Way(msg)
	msg = strtrim(msg or "")
	local cmd = strlower(msg)
	if cmd == "" or cmd == "list" then
		ListRoute()
	elseif cmd == "clear" or cmd == "reset" or cmd == "off" then
		-- Blizzard's pin goes too, also after a route or single pin has ended
		if C_Map.HasUserWaypoint() then
			settingPin = true
			C_Map.ClearUserWaypoint()
			C_SuperTrack.SetSuperTrackedUserWaypoint(false)
			settingPin = false
		end
		if route then ns.Print("route cleared.") end
		StopRoute()
	elseif cmd == "next" or cmd == "skip" then
		if route then Advance(false) else ListRoute() end
	else
		local stops, err = ParseStops(msg)
		if not stops then return ns.Print(err) end
		StartRoute(stops)
	end
end

function ns:InitWaypoints()
	if WorldMapFrame then
		CreateProvider()
	else
		EventUtil.ContinueOnAddOnLoaded("Blizzard_WorldMap", CreateProvider)
	end

	-- TomTom has its own /way; leave it that one and keep the longer names
	SLASH_KUIWAY1 = "/waypoint"
	SLASH_KUIWAY2 = "/waypoints"
	if not C_AddOns.IsAddOnLoaded("TomTom") then SLASH_KUIWAY3 = "/way" end
	SlashCmdList.KUIWAY = Way
end
