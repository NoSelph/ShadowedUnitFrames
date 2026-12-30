local Units = {headerFrames = {}, unitFrames = {}, frameList = {}, unitEvents = {}, remappedUnits = {}}
Units.childUnits = {["partytarget"] = "party", ["partytargettarget"] = "party", ["partypet"] = "party", ["maintanktarget"] = "maintank", ["mainassisttarget"] = "mainassist", ["bosstarget"] = "boss", ["arenatarget"] = "arena", ["arenatargettarget"] = "arena", ["arenapet"] = "arena", ["battlegroundpet"] = "battleground", ["battlegroundtarget"] = "battleground", ["battlegroundtargettarget"] = "battleground", ["maintanktargettarget"] = "maintank", ["mainassisttargettarget"] = "mainassist", ["bosstargettarget"] = "boss"}
Units.zoneUnits = {["arena"] = "arena", ["arenapet"] = "arena", ["arenatarget"] = "arena", ["arenatargettarget"] = "arena", ["boss"] = {"party", "raid"}, ["bosstarget"] = {"party", "raid"}, ["battleground"] = "pvp", ["battlegroundtarget"] = "pvp", ["battlegroundtargettarget"] = "pvp", ["battlegroundpet"] = "pvp", ["bosstargettarget"] = {"party", "raid"}}
Units.remappedUnits = {["battleground"] = "arena", ["battlegroundpet"] = "arenapet", ["battlegroundtarget"] = "arenatarget", ["battlegroundtargettarget"] = "arenatargettarget"}
Units.headerUnits = {["raid"] = true, ["party"] = true, ["maintank"] = true, ["mainassist"] = true, ["raidpet"] = true, ["partypet"] = true}

local stateMonitor = CreateFrame("Frame", nil, nil, "SecureHandlerBaseTemplate")
stateMonitor.raids = {}
local playerClass = select(2, UnitClass("player"))
local unitFrames, headerFrames, frameList, unitEvents, childUnits, headerUnits, queuedCombat, zoneUnits = Units.unitFrames, Units.headerFrames, Units.frameList, Units.unitEvents, Units.childUnits, Units.headerUnits, {}, Units.zoneUnits
local remappedUnits = Units.remappedUnits
local _G = getfenv(0)

-- GUID comparison that stays legal when either side is secret, both secret is indeterminate and counts as unchanged
local function GUIDChanged(oldGUID, newGUID)
	local checkSecret = _G.issecretvalue
	local isSecret = (checkSecret and checkSecret(newGUID)) or false
	local wasSecret = (checkSecret and checkSecret(oldGUID)) or false
	if( isSecret and wasSecret ) then return false end
	if( isSecret ~= wasSecret ) then return true end
	return oldGUID ~= newGUID
end

ShadowUF.Units = Units
ShadowUF:RegisterModule(Units, "units")

-- This is the wrapper frame that everything parents to so we can just hide it when we need to deal with pet battles
local petBattleFrame = CreateFrame("Frame", "SUFWrapperFrame", UIParent, "SecureHandlerBaseTemplate")
petBattleFrame:SetFrameStrata("BACKGROUND")
petBattleFrame:SetAllPoints(UIParent)
petBattleFrame:WrapScript(petBattleFrame, "OnAttributeChanged", [[
	if( name ~= "state-petbattle" ) then return end
	if( value == "active" ) then
		self:Hide()
	else
		self:Show()
	end
]])

RegisterStateDriver(petBattleFrame, "petbattle", "[petbattle] active; none")

-- Child units, private auras and combat text each sit one strata above the previous rung, capped at DIALOG to stay under the fullscreen stratas
local strataOrder = {"BACKGROUND", "LOW", "MEDIUM", "HIGH", "DIALOG"}
local strataBase = {BACKGROUND = 1, LOW = 2, MEDIUM = 3}

function Units:GetStrata(rung)
	local base = strataBase[ShadowUF.db.profile.frameStrata] or 1
	return strataOrder[math.min(base + rung, #(strataOrder))]
end

-- SetFrameStrata overwrites the whole subtree, so the base goes first and the rungs are replayed parents before children
function Units:ApplyStrata()
	if( InCombatLockdown() ) then
		ShadowUF:DeferUntilRegen("frameStrata", function() self:ApplyStrata() end, ShadowUF.L["Unit changes will be applied after combat."])
		return
	end

	petBattleFrame:SetFrameStrata(self:GetStrata(0))

	for frame in pairs(frameList) do
		if( frame.isChildUnit ) then
			frame:SetFrameStrata(self:GetStrata(1))
		end
	end

	for frame in pairs(frameList) do
		if( frame.bossDebuffs and frame.bossDebuffs.container ) then
			frame.bossDebuffs.container:SetFrameStrata(self:GetStrata(2))
		end

		if( frame.combatText ) then
			frame.combatText:SetFrameStrata(self:GetStrata(3))
		end
	end
end

function Units:OnInitialize()
	self:ApplyStrata()
end

-- Frame shown, do a full update
local function FullUpdate(self)
	if( not self.unitSUF or (not self.configMode and not UnitExists(self.unitSUF)) ) then return end
	-- An early-return must not mark the tick as updated or a same-tick unit reassignment would lose its gated update
	self.lastFullUpdateTime = GetTime()
	for i=1, #(self.fullUpdates), 2 do
		local handler = self.fullUpdates[i]
		handler[self.fullUpdates[i + 1]](handler, self)
	end
end

-- Re-registers events when unit changes
local function ReregisterUnitEvents(self)
	-- Not an unit event
	if( ShadowUF.fakeUnits[self.unitRealType] or not headerUnits[self.unitType] ) then return end

	for event, list in pairs(self.registeredEvents) do
		if( unitEvents[event] ) then
			local hasHandler
			for handler in pairs(list) do
				hasHandler = true
				break
			end

			if( hasHandler ) then
				self:UnregisterEvent(event)
				self:BlizzRegisterUnitEvent(event, self.unitOwner, self.vehicleUnit)
			end
		end
	end
end

-- Register an event that should always call the frame
local function RegisterNormalEvent(self, event, handler, func, unitOverride)
	-- Make sure the handler/func exists
	if( not handler[func] ) then
		error(string.format("Invalid handler/function passed for %s on event %s, the function %s does not exist.", self:GetName() or tostring(self), tostring(event), tostring(func)), 3)
		return
	end

	-- XXX: replace once 9.0 goes live, and we can cleanly remove events from tags and all modules
	if event == "UNIT_HEALTH_FREQUENT" then
		event = "UNIT_HEALTH"
	end

	if( unitEvents[event] and not ShadowUF.fakeUnits[self.unitRealType] ) then
		self:BlizzRegisterUnitEvent(event, unitOverride or self.unitOwner, self.vehicleUnit)
		if unitOverride then
			self.unitEventOverrides = self.unitEventOverrides or {}
			self.unitEventOverrides[event] = unitOverride
		end
	else
		self:RegisterEvent(event)
	end

	self.registeredEvents[event] = self.registeredEvents[event] or {}

	-- Each handler can only register an event once per a frame.
	if( self.registeredEvents[event][handler] ) then
		return
	end

	self.registeredEvents[event][handler] = func
end

-- Unregister an event
local function UnregisterEvent(self, event, handler)
	if( self.registeredEvents[event] and self.registeredEvents[event][handler] ) then
		self.registeredEvents[event][handler] = nil

		local hasHandler
		for _handler in pairs(self.registeredEvents[event]) do
			hasHandler = true
			break
		end

		if( not hasHandler ) then
			self:UnregisterEvent(event)
		end
	end
end

-- Register an event thats only called if it's for the actual unit
local function RegisterUnitEvent(self, event, handler, func)
	unitEvents[event] = true
	RegisterNormalEvent(self, event, handler, func)
end

-- Register a function to be called in an OnUpdate if it's an invalid unit (targettarget/etc)
local function RegisterUpdateFunc(self, handler, func)
	if( not handler[func] ) then
		error(string.format("Invalid handler/function passed to RegisterUpdateFunc for %s, the function %s does not exist.", self:GetName() or tostring(self), func), 3)
		return
	end

	for i=1, #(self.fullUpdates), 2 do
		local data = self.fullUpdates[i]
		if( data == handler and self.fullUpdates[i + 1] == func ) then
			return
		end
	end

	table.insert(self.fullUpdates, handler)
	table.insert(self.fullUpdates, func)
end

local function UnregisterUpdateFunc(self, handler, func)
	for i=#(self.fullUpdates), 1, -1 do
		if( self.fullUpdates[i] == handler and self.fullUpdates[i + 1] == func ) then
			table.remove(self.fullUpdates, i + 1)
			table.remove(self.fullUpdates, i)
		end
	end
end

-- Used when something is disabled, removes all callbacks etc to it
local function UnregisterAll(self, handler)
	for i=#(self.fullUpdates), 1, -1 do
		if( self.fullUpdates[i] == handler ) then
			table.remove(self.fullUpdates, i + 1)
			table.remove(self.fullUpdates, i)
		end
	end

	for event, list in pairs(self.registeredEvents) do
		if( list[handler] ) then
			list[handler] = nil

			local hasRegister
			for _handler in pairs(list) do
				hasRegister = true
				break
			end

			if( not hasRegister ) then
				self:UnregisterEvent(event)
			end
		end
	end
end

-- Range and the combat fader share the frame alpha, the fader cuts the range while faded out and, with its health curves on, folds the range state into its own composition
local function applyRangeState(self)
	if( self.disableRangeAlpha or not self.rangeSet ) then return end
	if( self.fader and self.fader.active and self.fader.routeRange ) then
		ShadowUF.modules.fader:ApplyRange(self)
	elseif( issecretvalue(self.rangeInRange) ) then
		self:SetAlphaFromBoolean(self.rangeInRange, self.rangeInAlpha, self.rangeOorAlpha)
	else
		self:SetAlpha(self.rangeInRange and self.rangeInAlpha or self.rangeOorAlpha)
	end
end

local function DisableRangeAlpha(self, toggle)
	self.disableRangeAlpha = toggle
	if( not toggle ) then
		applyRangeState(self)
	end
end

-- inRange may be a secret boolean, it only ever reaches native sinks
local function SetRangeState(self, inRange, inAlpha, oorAlpha)
	self.rangeSet = true
	self.rangeInRange, self.rangeInAlpha, self.rangeOorAlpha = inRange, inAlpha, oorAlpha
	applyRangeState(self)
end

local function ClearRangeState(self)
	self.rangeSet = false
	if( self.disableRangeAlpha ) then return end
	if( self.fader and self.fader.active and self.fader.routeRange ) then
		ShadowUF.modules.fader:ApplyRange(self)
	else
		self:SetAlpha(1.0)
	end
end

local function SetBarColor(self, key, r, g, b)
	self:SetBlockColor(self[key], key, r, g, b)
end

local function SetBlockColor(self, bar, key, r, g, b)
	local bgColor = bar.background.overrideColor or bar.background.backgroundColor
	local unitCfg = ShadowUF.db.profile.units[self.unitType][key]
	local alpha = ShadowUF.db.profile.bars.alpha
	local bgAlpha = ShadowUF.db.profile.bars.backgroundAlpha
	local tex = bar.GetStatusBarTexture and bar:GetStatusBarTexture() or nil
	
	-- Keep the StatusBarColor neutral; real tint is applied to the texture.
	-- This avoids passing secret values into SetStatusBarColor.
	bar:SetStatusBarColor(1, 1, 1, 1)

	if( bar.regionAlpha ) then
		bar.regionAlpha = nil
		if tex then tex:SetAlpha(1) end
		bar.background:SetAlpha(1)
	end

	if( not unitCfg.invert ) then
		-- Filled bar color
		if tex then
			tex:SetVertexColor(r, g, b, alpha)
		end
		-- Background color
		if( not bgColor ) then
			bar.background:SetVertexColor(r, g, b, bgAlpha)
		else
			bar.background:SetVertexColor(bgColor.r, bgColor.g, bgColor.b, bgAlpha)
		end
	else
		-- Inverted: background is the main color, filled bar is bgColor/black.
		bar.background:SetVertexColor(r, g, b, alpha)

		local fr, fg, fb = 0, 0, 0
		if bgColor then
			fr, fg, fb = bgColor.r, bgColor.g, bgColor.b
		end

		local fillAlpha = 1 - bgAlpha
		if tex then
			tex:SetVertexColor(fr, fg, fb, fillAlpha)
		end
	end
end

-- Color a block from a boolean that may be secret; colors are ColorMixin objects carrying their own alpha
local function SetBlockColorFromBoolean(self, bar, key, value, colorTrue, colorFalse, bgColorTrue, bgColorFalse)
	local bgColor = bar.background.overrideColor or bar.background.backgroundColor
	local unitCfg = ShadowUF.db.profile.units[self.unitType][key]
	local bgAlpha = ShadowUF.db.profile.bars.backgroundAlpha
	local tex = bar.GetStatusBarTexture and bar:GetStatusBarTexture() or nil

	bar:SetStatusBarColor(1, 1, 1, 1)

	if( not unitCfg.invert ) then
		if tex then
			tex:SetVertexColorFromBoolean(value, colorTrue, colorFalse)
		end

		if( not bgColor ) then
			bar.background:SetVertexColorFromBoolean(value, bgColorTrue, bgColorFalse)
		else
			bar.background:SetVertexColor(bgColor.r, bgColor.g, bgColor.b, bgAlpha)
		end
	else
		bar.background:SetVertexColorFromBoolean(value, colorTrue, colorFalse)

		local fr, fg, fb = 0, 0, 0
		if bgColor then
			fr, fg, fb = bgColor.r, bgColor.g, bgColor.b
		end

		local fillAlpha = 1 - bgAlpha
		if tex then
			tex:SetVertexColor(fr, fg, fb, fillAlpha)
		end
	end
end

-- Arena prep tint, the class color of a secret spec never leaves Blizzard's delegate, which paints each texture itself
-- It passes no alpha, so SetBlockColor lays the bar out in white, then the vertex alpha goes to 1 and the region alpha carries ours until SetBlockColor takes the bar back
local specElements = {}
local function tintFromArenaSpec(texture, alpha, update, index)
	texture:SetVertexColor(1, 1, 1, 1)
	specElements.barTexture = texture
	update(specElements, index)
	texture:SetAlpha(alpha)
end

local function SetBlockColorFromArenaSpec(self, bar, key, update, index)
	SetBlockColor(self, bar, key, 1, 1, 1)
	bar.regionAlpha = true

	local alpha = ShadowUF.db.profile.bars.alpha
	if( ShadowUF.db.profile.units[self.unitType][key].invert ) then
		tintFromArenaSpec(bar.background, alpha, update, index)
		return
	end

	local tex = bar:GetStatusBarTexture()
	if( tex ) then tintFromArenaSpec(tex, alpha, update, index) end
	if( not bar.background.overrideColor and not bar.background.backgroundColor ) then
		tintFromArenaSpec(bar.background, ShadowUF.db.profile.bars.backgroundAlpha, update, index)
	end
end

-- Event handling
local function OnEvent(self, event, unit, ...)
	if( not unitEvents[event] or self.unitSUF == unit or (self.unitEventOverrides and self.unitEventOverrides[event] == unit)) then
		for handler, func in pairs(self.registeredEvents[event]) do
			handler[func](handler, self, event, unit, ...)
		end
	end
end

Units.OnEvent = OnEvent

-- Do a full update OnShow, and stop watching for events when it's not visible
local function OnShowForced(self)
	-- Reset the event handler
	self:SetScript("OnEvent", OnEvent)
	self:FullUpdate()
end

local function OnShow(self)
	-- Reset the event handler
	self:SetScript("OnEvent", OnEvent)
	Units:CheckUnitStatus(self)
end

local function OnHide(self)
	self:SetScript("OnEvent", nil)

	-- If it's a volatile such as target or focus, next time it's shown it has to do an update
	-- OR if the unit is still shown, but it's been hidden because our parent (Basically UIParent)
	-- we want to flag it as having changed so it can be updated
	if( self.isUnitVolatile or self:IsShown() ) then
		self.unitGUID = nil
	end
end

-- Deal with enabling modules inside a zone
local function SetVisibility(self)
	local layoutUpdate
	local instanceType = select(2, IsInInstance()) or "none"
	local playerSpec = ShadowUF:GetPlayerSpec()
	if( instanceType == "scenario" ) then instanceType = "party" end
	if( instanceType == "interior" ) then instanceType = "neighborhood" end

	-- Selectively disable modules
	for _, module in pairs(ShadowUF.moduleOrder) do
		if( module.OnEnable and module.OnDisable and ShadowUF.db.profile.units[self.unitType][module.moduleKey] ) then
			local key = module.moduleKey
			local enabled = ShadowUF.db.profile.units[self.unitType][key].enabled

			-- These modules have mini-modules, the entire module should be enabled if at least one is enabled, and disabled if all are disabled
			if( key == "auras" or key == "indicators" or key == "highlight" ) then
				enabled = nil
				for _, option in pairs(ShadowUF.db.profile.units[self.unitType][key]) do
					if( type(option) == "table" ) then
						if( option.enabled ) then
							enabled = true
							break
						end
						-- Check for new multi-frame auras format (buffs[1].enabled, debuffs[1].enabled, etc.)
						for subKey, subOption in pairs(option) do
							if( type(subKey) == "number" and type(subOption) == "table" and subOption.enabled ) then
								enabled = true
								break
							end
						end
						if( enabled ) then break end
					elseif( option == true or type(option) == "string" ) then
						enabled = true
						break
					end
				end
			end

			-- In an actual zone, check to see if we have an override for the zone
			if( instanceType ~= "none" ) then
				if( ShadowUF.db.profile.visibility[instanceType][self.unitType .. key] == false ) then
					enabled = nil
				elseif( ShadowUF.db.profile.visibility[instanceType][self.unitType .. key] == true ) then
					enabled = true
				end
			end

			-- Force disable modules for people who aren't the appropriate class
			if( not ShadowUF:IsModuleAvailable(module) ) then
				enabled = nil
			-- Force disable if they aren't the appropriate spec
			elseif( module.moduleSpec and module.moduleSpec[playerSpec] ~= true ) then
				enabled = nil
			end

			-- Restrict by level
			if( module.moduleLevel and enabled and self.unitType == "player" ) then
				if( UnitLevel("player") < module.moduleLevel ) then
					enabled = nil
				end
			end

			-- Module isn't enabled all the time, only in this zone so we need to force it to be enabled
			if( not self.visibility[key] and enabled ) then
				module:OnEnable(self)
				layoutUpdate = true
			elseif( self.visibility[key] and not enabled ) then
				module:OnDisable(self)
				layoutUpdate = true
			end

			self.visibility[key] = enabled or nil
		end
	end

	-- We had a module update, force a full layout update of this frame
	if( layoutUpdate ) then
		ShadowUF.Layout:Load(self)
	end
end

-- Vehicles do not always return their data right away, a pure OnUpdate check seems to be the most accurate unfortunately
local function checkVehicleData(self, elapsed)
	self.timeElapsed = self.timeElapsed + elapsed
	if( self.timeElapsed >= 0.50 ) then
		self.timeElapsed = 0
		self.dataAttempts = self.dataAttempts + 1

		-- Took too long to get vehicle data, or they are no longer in a vehicle
		if( self.dataAttempts >= 6 or not UnitHasVehicleUI(self.unitOwner) or not UnitHasVehiclePlayerFrameUI(self.unitOwner) ) then
			self.timeElapsed = nil
			self.dataAttempts = nil
			self:SetScript("OnUpdate", nil)

			self.inVehicle = false
			self.unitSUF = self.unitOwner
			self:FullUpdate()

		-- Got data, stop checking and do a full frame update
		elseif( UnitExists(self.unitSUF) ) then
			self.timeElapsed = nil
			self.dataAttempts = nil
			self:SetScript("OnUpdate", nil)

			self.unitGUID = UnitGUID(self.unitSUF)
			self:FullUpdate()
		end
	end
end

-- Zone transfers while mounted (battleground end) swallow UNIT_EXITED_VEHICLE, so the world entry re-checks without the event payload
function Units:CheckVehicleStatusOnWorldEntry(frame)
	self:CheckVehicleStatus(frame)
end

-- Check if a unit entered a vehicle
function Units:CheckVehicleStatus(frame, event, unit)
	if( event and frame.unitOwner ~= unit ) then return end

	-- Not in a vehicle yet, and they entered one that has a UI or they were in a vehicle but the GUID changed (vehicle -> vehicle)
	local vehicleGUIDChanged = false
	if( frame.inVehicle and UnitExists(frame.vehicleUnit) ) then
		local newGUID = UnitGUID(frame.vehicleUnit)
		local checkSecret = _G.issecretvalue
		local isSecret = checkSecret and checkSecret(newGUID)
		local wasSecret = checkSecret and checkSecret(frame.unitGUID)
		if( isSecret and wasSecret ) then
			vehicleGUIDChanged = false
		elseif( isSecret ~= wasSecret ) then
			vehicleGUIDChanged = true
		else
			vehicleGUIDChanged = (frame.unitGUID ~= newGUID)
		end
	end
	if( ( not frame.inVehicle or vehicleGUIDChanged ) and UnitHasVehicleUI(frame.unitOwner) and UnitHasVehiclePlayerFrameUI(frame.unitOwner) and not ShadowUF.db.profile.units[frame.unitType].disableVehicle ) then
		frame.inVehicle = true
		frame.unitSUF = frame.vehicleUnit

		if( not UnitIsConnected(frame.unitSUF) ) then
			frame.timeElapsed = 0
			frame.dataAttempts = 0
			frame:SetScript("OnUpdate", checkVehicleData)
		else
			frame.unitGUID = UnitGUID(frame.unitSUF)
			frame:FullUpdate()
		end

	-- Was in a vehicle, no longer has a UI
	elseif( frame.inVehicle and ( not UnitHasVehicleUI(frame.unitOwner) or not UnitHasVehiclePlayerFrameUI(frame.unitOwner) or ShadowUF.db.profile.units[frame.unitType].disableVehicle ) ) then
		frame.inVehicle = false
		frame.unitSUF = frame.unitOwner
		frame.unitGUID = UnitExists(frame.unitSUF) and UnitGUID(frame.unitSUF) or nil
		frame:FullUpdate()
	end
end

-- Handles checking for GUID changes for doing a full update, this fixes frames sometimes showing the wrong unit when they change
function Units:CheckUnitStatus(frame)
	if( not frame.unitSUF or not UnitExists(frame.unitSUF) ) then
		if( frame.unitGUID ) then
			frame.unitGUID = nil
		end
		return
	end

	local guid = UnitGUID(frame.unitSUF)
	if( GUIDChanged(frame.unitGUID, guid) ) then
		frame.unitGUID = guid

		if( guid ) then
			frame:FullUpdate()
		end
	end
end


-- The argument from UNIT_PET is the pets owner, so the player summoning a new pet gets "player", party1 summoning a new pet gets "party1" and so on
function Units:CheckPetUnitUpdated(frame, event, unit)
	if( unit == frame.unitRealOwner and UnitExists(frame.unitSUF) ) then
		frame.unitGUID = UnitGUID(frame.unitSUF)
		frame:FullUpdate()
	end
end

-- When raid1, raid2, raid3 are in a group with each other and raid1 or raid2 are in a vehicle and get kicked
-- OnAttributeChanged won't do anything because the frame is already setup, however, the active unit is non-existant
-- while the primary unit is. So if we see they're in a vehicle with this case, we force the full update to get the vehicle change
function Units:CheckGroupedUnitStatus(frame)
	if( frame.inVehicle and not UnitExists(frame.unitSUF) and UnitExists(frame.unitOwner) ) then
		frame.inVehicle = false
		frame.unitSUF = frame.unitOwner
		frame.unitGUID = UnitGUID(frame.unitSUF)
		frame:FullUpdate()
	elseif( UnitExists(frame.unitSUF) ) then
		local guid = UnitGUID(frame.unitSUF)
		-- The roster can shift mid-tick, so an occupant change always repaints and the tick gate only absorbs bursts that kept the same unit
		if( GUIDChanged(frame.unitGUID, guid) ) then
			frame.unitGUID = guid
			frame:FullUpdate()
		elseif( frame.lastFullUpdateTime ~= GetTime() ) then
			frame:FullUpdate()
		end
	end
end

-- INSTANCE_ENCOUNTER_ENGAGE_UNIT and UNIT_TARGETABLE_CHANGED burst-fire within one tick, one full update per tick is enough
function Units:CheckEngagedUpdate(frame)
	if( frame.lastFullUpdateTime ~= GetTime() ) then
		frame:FullUpdate()
	end
end

-- More fun with sorting, due to sorting magic we have to check if we want to create stuff when the frame changes of partys too
local function createChildUnits(self)
	-- The party placeholder slot mirrors the player, its child tokens (partypet5, party5targettarget) never resolve
	if( not self.unitID or self.placeholderUnit ) then return end

	for child, parentUnit in pairs(childUnits) do
		if( parentUnit == self.unitType and ShadowUF.db.profile.units[child].enabled ) then
			Units:LoadChildUnit(self, child, self.unitID)
		end
	end
end

local OnAttributeChanged
local function updateChildUnits(...)
	if( not ShadowUF.db.profile.locked ) then return end

	for i=1, select("#", ...) do
		local child = select(i, ...)
		if( child.parent and child.unitType ) then
			OnAttributeChanged(child, "unit", SecureButton_GetModifiedUnit(child))
		end
	end
end

local function createFakeUnitUpdateTimer(frame)
	if( not frame.updateTimer ) then
		-- Flagged so consumers can tell a routine poll from an event-driven update (aura containers only rebuild on real identity changes)
		frame.updateTimer = C_Timer.NewTicker(0.5, function()
			if( UnitExists(frame.unitSUF) ) then
				frame.pollingUpdate = true
				frame:FullUpdate()
				frame.pollingUpdate = nil
			end
		end)
	end
end

-- Attribute set, something changed
-- unitSUF = Active unitid, Blizzard's ping mixin reads frame.unit in secure context and a tainted one poisons the GUID for securecopy
-- unitID = Just the number from the unitid
-- unitType = Unitid minus numbers in it, used for configuration
-- unitRealType = The actual unit type, if party is shown in raid this will be "party" while unitType is still "raid"
-- unitOwner = Always the units owner even when unit changes due to vehicles
-- vehicleUnit = Unit to use when the unitOwner is in a vehicle
OnAttributeChanged = function(self, name, unit)
	if( name ~= "unit" or not unit or unit == self.unitOwner ) then return end

	-- Nullify the previous entry if it had one
	local configUnit = self.unitUnmapped or unit
	if( self.configUnit and unitFrames[self.configUnit] == self ) then unitFrames[self.configUnit] = nil end

	-- Setup identification data
	self.unitSUF = unit
	self.unitID = tonumber(string.match(unit, "([0-9]+)"))
	self.unitRealType = string.gsub(unit, "([0-9]+)", "")
	self.unitType = self.unitUnmapped and string.gsub(self.unitUnmapped, "([0-9]+)", "") or self.unitType or self.unitRealType
	self.unitOwner = unit
	self.vehicleUnit = self.unitOwner == "player" and "vehicle" or self.unitRealType == "party" and "partypet" .. self.unitID or self.unitRealType == "raid" and "raidpet" .. self.unitID or nil
	self.inVehicle = nil

	-- Split everything into two maps, this is the simple parentUnit -> frame map
	-- This is for things like finding a party parent for party target/pet, the main map for doing full updates is
	-- an indexed frame that is updated once and won't have unit conflicts.
	if( self.unitRealType == self.unitType ) then
		unitFrames[configUnit] = self
	end

	frameList[self] = true

	if( self.hasChildren ) then
		updateChildUnits(self:GetChildren())
	end

	-- Create child frames
	createChildUnits(self)

	-- Unit already exists but unitid changed, update the info we got on them
	-- Don't need to recheck the unitType and force a full update, because a raid frame can never become
	-- a party frame, or a player frame and so on
	if( self.unitInitialized ) then
		self:ReregisterUnitEvents()
		self:FullUpdate()
		return
	end

	self.unitInitialized = true

	-- Add to Clique
	if( not self:GetAttribute("isHeaderDriven") ) then
		ClickCastFrames = ClickCastFrames or {}
		ClickCastFrames[self] = true
	end

	-- Handles switching the internal unit variable to that of their vehicle
	if( self.unitSUF == "player" or self.unitRealType == "party" or self.unitRealType == "raid" ) then
		self:RegisterNormalEvent("UNIT_ENTERED_VEHICLE", Units, "CheckVehicleStatus")
		self:RegisterNormalEvent("UNIT_EXITED_VEHICLE", Units, "CheckVehicleStatus")
		self:RegisterNormalEvent("PLAYER_ENTERING_WORLD", Units, "CheckVehicleStatusOnWorldEntry")
		self:RegisterUpdateFunc(Units, "CheckVehicleStatus")
	end

	-- Phase change, do a full update on it
	self:RegisterUnitEvent("UNIT_PHASE", self, "FullUpdate")

	-- Pet changed, going from pet -> vehicle for one
	if( self.unitSUF == "pet" or self.unitType == "partypet" ) then
		self.unitRealOwner = self.unitSUF == "pet" and "player" or ShadowUF.partyUnits[self.unitID]
		self:SetAttribute("unitRealOwner", self.unitRealOwner)
		self:RegisterNormalEvent("UNIT_PET", Units, "CheckPetUnitUpdated")

		if( self.unitSUF == "pet" ) then
			self:SetAttribute("disableVehicleSwap", ShadowUF.db.profile.units.player.disableVehicle)
		else
			self:SetAttribute("disableVehicleSwap", ShadowUF.db.profile.units.party.disableVehicle)
		end

		-- Vehicle handling needs a resolvable owner, leftover ghost pets from the party placeholder slot have none
		if( self.unitRealOwner ) then
			-- Logged out in a vehicle
			if( UnitHasVehicleUI(self.unitRealOwner) and UnitHasVehiclePlayerFrameUI(self.unitRealOwner) ) then
				self:SetAttribute("unitIsVehicle", true)
			end

			-- Hide any pet that became a vehicle, we detect this by the owner being untargetable but they have a pet out
			stateMonitor:WrapScript(self, "OnAttributeChanged", [[
				if( name == "state-vehicleupdated" ) then
					self:SetAttribute("unitIsVehicle", UnitHasVehicleUI(self:GetAttribute("unitRealOwner")) and value == "vehicle" and true or false)
				elseif( name == "disablevehicleswap" or name == "state-unitexists" or name == "unitisvehicle" ) then
					-- Unit does not exist, OR unit is a vehicle and vehicle swap is not disabled, hide frame
					if( not self:GetAttribute("state-unitexists") or ( self:GetAttribute("unitIsVehicle") and not self:GetAttribute("disableVehicleSwap") ) ) then
						self:Hide()
					-- Unit exists, show it
					else
						self:Show()
					end
				end
			]])
			RegisterStateDriver(self, "vehicleupdated", string.format("[target=%s, nohelp, noharm] vehicle; pet", self.unitRealOwner, self.unitSUF))
		end

	-- Automatically do a full update on target change
	elseif( self.unitSUF == "target" ) then
		self.isUnitVolatile = true
		self:RegisterNormalEvent("PLAYER_TARGET_CHANGED", Units, "CheckUnitStatus")
		self:RegisterUnitEvent("UNIT_TARGETABLE_CHANGED", Units, "CheckEngagedUpdate")

	-- Automatically do a full update on focus change
	elseif( self.unitSUF == "focus" ) then
		self.isUnitVolatile = true
		self:RegisterNormalEvent("PLAYER_FOCUS_CHANGED", Units, "CheckUnitStatus")
		self:RegisterUnitEvent("UNIT_TARGETABLE_CHANGED", Units, "CheckEngagedUpdate")

	elseif( self.unitSUF == "player" ) then
		-- this should not get called in combat, but just in case make sure we are not actually in combat
		if not InCombatLockdown() then
			self:SetAttribute("toggleForVehicle", true)
		end

		-- Force a full update when the player is alive to prevent freezes when releasing in a zone that forces a ressurect (naxx/tk/etc)
		self:RegisterNormalEvent("PLAYER_ALIVE", self, "FullUpdate")

		-- full update when the player targetable changes, ie. during cutscenes or transports
		self:RegisterUnitEvent("UNIT_TARGETABLE_CHANGED", Units, "CheckEngagedUpdate")

	-- Update boss
	elseif( self.unitType == "boss" ) then
		self:RegisterNormalEvent("INSTANCE_ENCOUNTER_ENGAGE_UNIT", Units, "CheckEngagedUpdate")
		self:RegisterUnitEvent("UNIT_TARGETABLE_CHANGED", Units, "CheckEngagedUpdate")
		self:RegisterUnitEvent("UNIT_NAME_UPDATE", Units, "CheckUnitStatus")

	-- Update arena
	elseif( self.unitType == "arena" ) then
		self:RegisterUnitEvent("UNIT_NAME_UPDATE", self, "FullUpdate")
		self:RegisterUnitEvent("UNIT_CONNECTION", self, "FullUpdate")

	-- Update battleground
	elseif( self.unitType == "battleground" ) then
		self:RegisterUnitEvent("UNIT_NAME_UPDATE", Units, "CheckUnitStatus")

	-- Check for a unit guid to do a full update
	elseif( self.unitRealType == "raid" ) then
		self:RegisterNormalEvent("GROUP_ROSTER_UPDATE", Units, "CheckGroupedUnitStatus")
		self:RegisterUnitEvent("UNIT_NAME_UPDATE", Units, "CheckUnitStatus")
		self:RegisterUnitEvent("UNIT_CONNECTION", self, "FullUpdate")

	-- Party members need to watch for changes
	elseif( self.unitRealType == "party" ) then
		self:RegisterNormalEvent("GROUP_ROSTER_UPDATE", Units, "CheckGroupedUnitStatus")
		self:RegisterNormalEvent("PARTY_MEMBER_ENABLE", Units, "CheckGroupedUnitStatus")
		self:RegisterNormalEvent("PARTY_MEMBER_DISABLE", Units, "CheckGroupedUnitStatus")
		self:RegisterUnitEvent("UNIT_NAME_UPDATE", Units, "CheckUnitStatus")
		self:RegisterUnitEvent("UNIT_OTHER_PARTY_CHANGED", self, "FullUpdate")
		self:RegisterUnitEvent("UNIT_CONNECTION", self, "FullUpdate")

	-- *target units are not real units, thus they do not receive events and must be polled for data
	elseif( ShadowUF.fakeUnits[self.unitRealType] ) then
		createFakeUnitUpdateTimer(self)

		-- Speeds up updating units when their owner changes target, if party1 changes target then party1target is force updated, if target changes target
		-- then targettarget and targettargettarget are also force updated
		if( self.unitRealType == "partytarget" ) then
			self.unitRealOwner = ShadowUF.partyUnits[self.unitID]
		elseif( self.unitRealType == "partytargettarget" ) then
			local owner = ShadowUF.partyUnits[self.unitID]
			self.unitRealOwner = owner and (owner .. "target")
		elseif( self.unitRealType == "raid" ) then
			self.unitRealOwner = ShadowUF.raidUnits[self.unitID]
		elseif( self.unitRealType == "arenatarget" ) then
			self.unitRealOwner = ShadowUF.arenaUnits[self.unitID]
		elseif( self.unitRealType == "arenatargettarget" ) then
			local owner = ShadowUF.arenaUnits[self.unitID]
			self.unitRealOwner = owner and (owner .. "target")
		elseif( self.unitSUF == "focustarget" ) then
			self.unitRealOwner = "focus"
			self:RegisterNormalEvent("PLAYER_FOCUS_CHANGED", Units, "CheckUnitStatus")
		elseif( self.unitSUF == "targettarget" or self.unitSUF == "targettargettarget" ) then
			self.unitRealOwner = "target"
			self:RegisterNormalEvent("PLAYER_TARGET_CHANGED", Units, "CheckUnitStatus")
		end

		self:RegisterNormalEvent("UNIT_TARGET", Units, "CheckPetUnitUpdated")
	end

	self:SetVisibility()
	Units:CheckUnitStatus(self)
end

Units.OnAttributeChanged = OnAttributeChanged

local secureInitializeUnit = [[
	local header = self:GetParent()

	self:SetHeight(header:GetAttribute("style-height"))
	self:SetWidth(header:GetAttribute("style-width"))
	self:SetScale(header:GetAttribute("style-scale"))

	self:SetAttribute("toggleForVehicle", true)

	self:SetAttribute("*type1", "target")
	self:SetAttribute("*type2", "togglemenu")
	self:SetAttribute("type2", "togglemenu")

	self:SetAttribute("isHeaderDriven", true)

	-- initialize frame
	header:CallMethod("initialConfigFunction", self:GetName())

	-- Clique integration
	local clickHeader = header:GetFrameRef("clickcast_header")
	if( clickHeader ) then
		clickHeader:SetAttribute("clickcast_button", self)
		clickHeader:RunAttribute("clickcast_register")
	end
]]

local unitButtonTemplate = ClickCastHeader and ("ClickCastUnitTemplate,SUF_SecureUnitTemplate,PingableUnitFrameTemplate,BackdropTemplate") or ("SUF_SecureUnitTemplate,PingableUnitFrameTemplate,BackdropTemplate")

-- Header unit initialized
local function initializeUnit(header, frameName)
	local frame = _G[frameName]

	frame.ignoreAnchor = true
	frame.unitType = header.unitType

	Units:CreateUnit(frame)
end

-- Show tooltip
local function OnEnter(self)
	if( self.OnEnter ) then
		self:OnEnter()
	end
end

local function OnLeave(self)
	if( self.OnLeave ) then
		self:OnLeave()
	end
end

-- Blizzard's UnitFrame_UpdateTooltip reads self.unit which our frames don't carry, so we run the same flow on our own field
local function SUF_UpdateTooltip(self)
	GameTooltip_SetDefaultAnchor(GameTooltip, self)
	if( GameTooltip:SetUnit(self.unitSUF) ) then
		GameTooltip_AddBlankLineToTooltip(GameTooltip)
		GameTooltip_AddInstructionLine(GameTooltip, UNIT_POPUP_RIGHT_CLICK)
		GameTooltip:Show()
		self.UpdateTooltip = SUF_UpdateTooltip
	else
		self.UpdateTooltip = nil
	end
end

local function SUF_OnEnter(self)
	if( not ShadowUF.db.profile.tooltipCombat or not InCombatLockdown() ) then
		if not GameTooltip:IsForbidden() then
			SUF_UpdateTooltip(self)
		end
	end
end

local function SUF_OnLeave(self)
	if not GameTooltip:IsForbidden() then
		self.UpdateTooltip = nil
		GameTooltip:FadeOut()
	end
end

-- Create the generic things that we want in every secure frame regardless if it's a button or a header
local function ClassToken(self)
	if( not self.unitSUF or not UnitExists(self.unitSUF) ) then return nil end
	local class = select(2, UnitClass(self.unitSUF))
	-- Secret when the unit's identity is secret (target/focus/boss in combat), callers index color tables with it so treat as unknown
	-- issecretvalue first, even a boolean test on a secret is an error
	if( issecretvalue and issecretvalue(class) ) then return nil end
	return class
end

local function ArenaClassToken(self)
	local specID = GetArenaOpponentSpec(self.unitID)
	-- Secret under PvP restrictions, the class then resolves through UnitClass like any other frame
	if( issecretvalue and issecretvalue(specID) ) then return ClassToken(self) end
	return specID and select(6, GetSpecializationInfoByID(specID))
end

-- Child frames resolve their unit through useparent-unit and unitsuffix, purely Lua-side, so they carry no raw unit attribute for the stock ping mixin to fall back on
-- We resolve the ping GUID ourselves and drop ones we can't access, pinging a restricted unit just fails quietly
local function PingTargetInfo(self)
	local guid = self.unitSUF and UnitGUID(self.unitSUF)
	if( (issecretvalue and issecretvalue(guid)) or not guid ) then return {} end
	return {guid = guid}
end

function Units:CreateUnit(...)
	local frame = select("#", ...) > 1 and CreateFrame(...) or select(1, ...)
	frame.fullUpdates = {}
	frame.registeredEvents = {}
	frame.visibility = {}
	frame.BlizzRegisterUnitEvent = frame.RegisterUnitEvent
	frame.RegisterNormalEvent = RegisterNormalEvent
	frame.RegisterUnitEvent = RegisterUnitEvent
	frame.RegisterUpdateFunc = RegisterUpdateFunc
	frame.UnregisterAll = UnregisterAll
	frame.UnregisterSingleEvent = UnregisterEvent
	frame.SetRangeState = SetRangeState
	frame.ClearRangeState = ClearRangeState
	frame.DisableRangeAlpha = DisableRangeAlpha
	frame.UnregisterUpdateFunc = UnregisterUpdateFunc
	frame.ReregisterUnitEvents = ReregisterUnitEvents
	frame.SetBarColor = SetBarColor
	frame.SetBlockColor = SetBlockColor
	frame.SetBlockColorFromBoolean = SetBlockColorFromBoolean
	frame.FullUpdate = FullUpdate
	frame.SetVisibility = SetVisibility
	frame.UnitClassToken = ClassToken
	frame.topFrameLevel = 5

	-- Ensures that text is the absolute highest thing there is
	frame.highFrame = CreateFrame("Frame", nil, frame)
	frame.highFrame:SetFrameLevel(frame.topFrameLevel + 5)
	frame.highFrame:SetAllPoints(frame)

	frame:HookScript("OnAttributeChanged", OnAttributeChanged)
	frame:SetScript("OnEvent", OnEvent)
	frame:HookScript("OnEnter", OnEnter)
	frame:HookScript("OnLeave", OnLeave)
	frame:SetScript("OnShow", OnShow)
	frame:SetScript("OnHide", OnHide)

	-- 3D portrait models don't inherit parent alpha for their 3D rendering,
	-- so we propagate alpha changes explicitly
	hooksecurefunc(frame, "SetAlpha", function(self, alpha)
		if self.portraitModel and self.portraitModel:IsShown() then
			self.portraitModel:SetAlpha(alpha)
		end
	end)
	-- Separate C method for secret UnitInRange booleans
	hooksecurefunc(frame, "SetAlphaFromBoolean", function(self, value, alphaIfTrue, alphaIfFalse)
		if self.portraitModel and self.portraitModel:IsShown() then
			self.portraitModel:SetAlphaFromBoolean(value, alphaIfTrue, alphaIfFalse)
		end
	end)

	frame.OnEnter = SUF_OnEnter
	frame.OnLeave = SUF_OnLeave

	-- non-header frames don't set those, so we need to do it
	if( not InCombatLockdown() and not frame:GetAttribute("isHeaderDriven") ) then
		frame:RegisterForClicks("AnyUp")
		frame:SetAttribute("*type1", "target")
		frame:SetAttribute("*type2", "togglemenu")
	end

	return frame
end

-- Reload a header completely
function Units:ReloadHeader(type)
	-- Header attributes and anchors are protected, the options reach here mid-fight too
	if( InCombatLockdown() ) then
		ShadowUF:DeferUntilRegen("reloadHeader" .. type, function() self:ReloadHeader(type) end, ShadowUF.L["Unit changes will be applied after combat."])
		return
	end

	if( type == "raid" ) then
		-- Both raid header sets survive a mode switch within the session, the config decides which one gets rebuilt and which one stays parked
		if( ShadowUF.enabledUnits.raid ) then
			self:InitializeFrame("raid")
		end

		-- The split loader applies its own attributes, the single header is only reshown by its loader
		if( not ShadowUF.db.profile.units.raid.frameSplit and headerFrames.raid ) then
			self:SetHeaderAttributes(headerFrames.raid, type)
			ShadowUF.Layout:AnchorFrame(UIParent, headerFrames.raid, ShadowUF.db.profile.positions[type])
		end
		ShadowUF:FireModuleEvent("OnLayoutReload", type)
	elseif( headerFrames[type] ) then
		self:SetHeaderAttributes(headerFrames[type], type)
		ShadowUF.Layout:AnchorFrame(UIParent, headerFrames[type], ShadowUF.db.profile.positions[type])
		ShadowUF:FireModuleEvent("OnLayoutReload", type)
	end
end

-- Screen positions are saved for a UIParent scale of 1 and divided by the current one when anchoring, so the offsets go stale as soon as that scale moves
function Units:ReloadAnchors()
	if( InCombatLockdown() ) then
		ShadowUF:DeferUntilRegen("reloadAnchors", function() self:ReloadAnchors() end)
		return
	end

	local positions = ShadowUF.db.profile.positions
	for frame in pairs(frameList) do
		if( frame.unitSUF and not frame.isHeaderFrame and not frame.ignoreAnchor ) then
			ShadowUF.Layout:AnchorFrame(frame.parent or UIParent, frame, positions[frame.unitType])
		end
	end

	-- Split raid groups chain on each other, only the first one sits on the saved position
	for key, header in pairs(headerFrames) do
		if( key == "raidParent" or not header.splitParent ) then
			ShadowUF.Layout:AnchorFrame(UIParent, header, positions[header.unitType])
		end
	end
end

function Units:PositionHeaderChildren(frame)
    local point = frame:GetAttribute("point") or "TOP"
    local relativePoint = ShadowUF.Layout:GetRelativeAnchor(point)

	if( #(frame.children) == 0 ) then return end

    local xMod, yMod = math.abs(frame:GetAttribute("xMod")), math.abs(frame:GetAttribute("yMod"))
    local x = frame:GetAttribute("xOffset") or 0
    local y = frame:GetAttribute("yOffset") or 0

	for id, child in pairs(frame.children) do
		if( id > 1 ) then
			frame.children[id]:ClearAllPoints()
			frame.children[id]:SetPoint(point, frame.children[id - 1], relativePoint, xMod * x, yMod * y)
		else
			frame.children[id]:ClearAllPoints()
			frame.children[id]:SetPoint(point, frame, point, 0, 0)
		end
	end
end

function Units:CheckGroupVisibility()
	if( not ShadowUF.db.profile.locked ) then return end
	local raid = headerFrames.raid and not ShadowUF.db.profile.units.raid.frameSplit and headerFrames.raid or headerFrames.raidParent
	local party = headerFrames.party
	if( party ) then
		party:SetAttribute("showParty", ( not ShadowUF.db.profile.units.raid.showParty or not ShadowUF.enabledUnits.raid ) and true or false)
		party:SetAttribute("showPlayer", ShadowUF.db.profile.units.party.showPlayer)
	end

	if( raid and party ) then
		raid:SetAttribute("showParty", not party:GetAttribute("showParty"))
		raid:SetAttribute("showPlayer", party:GetAttribute("showPlayer"))
	end
end

function Units:SetHeaderAttributes(frame, type)
	local config = ShadowUF.db.profile.units[type]
	local xMod = config.attribPoint == "LEFT" and 1 or config.attribPoint == "RIGHT" and -1 or 0
	local yMod = config.attribPoint == "TOP" and -1 or config.attribPoint == "BOTTOM" and 1 or 0
	local widthMod = (config.attribPoint == "LEFT" or config.attribPoint == "RIGHT") and MEMBERS_PER_RAID_GROUP or 1
	local heightMod = (config.attribPoint == "TOP" or config.attribPoint == "BOTTOM") and MEMBERS_PER_RAID_GROUP or 1

	frame:SetAttribute("point", config.attribPoint)
	frame:SetAttribute("sortMethod", config.sortMethod)
	frame:SetAttribute("sortDir", config.sortOrder)

	frame:SetAttribute("xOffset", config.offset * xMod)
	frame:SetAttribute("yOffset", config.offset * yMod)
	frame:SetAttribute("xMod", xMod)
	frame:SetAttribute("yMod", yMod)

	-- Split up raid frame groups
	if( config.frameSplit and type == "raid" ) then
		local anchorPoint, relativePoint, xModRow, yModRow = ShadowUF.Layout:GetSplitRelativeAnchor(config.attribPoint, config.attribAnchorPoint)
		local columnPoint, xColMod, yColMod = ShadowUF.Layout:GetRelativeAnchor(config.attribPoint)

		local lastHeader = frame
		for id=1, 8 do
			local childHeader = headerFrames["raid" .. id]
			if( childHeader ) then
				childHeader:SetAttribute("showRaid", ShadowUF.db.profile.locked and true)

				childHeader:SetAttribute("minWidth", config.width * widthMod)
				childHeader:SetAttribute("minHeight", config.height * heightMod)

				if( childHeader ~= frame ) then
					childHeader:SetAttribute("point", config.attribPoint)
					childHeader:SetAttribute("sortMethod", config.sortMethod)
					childHeader:SetAttribute("sortDir", config.sortOrder)
					childHeader:SetAttribute("showPlayer", nil)
					childHeader:SetAttribute("showParty", nil)

					childHeader:SetAttribute("xOffset", frame:GetAttribute("xOffset"))
					childHeader:SetAttribute("yOffset", frame:GetAttribute("yOffset"))

					childHeader:ClearAllPoints()
					if( (id - 1) % config.groupsPerRow == 0 ) then
						local x = config.groupSpacing * xColMod
						local y = config.groupSpacing * yColMod

						-- When we're anchoring a new column to the bottom of naother one, the height will mess it up
						-- if what we anchored to isn't full, by anchoring it to the top instead will get a consistent result
						local point = columnPoint
						if( point == "BOTTOM" ) then
							point = config.attribPoint
							x = x + (config.height * 5) * xColMod
							y = y + (config.height * 5) * yColMod
						end

						childHeader:SetPoint(config.attribPoint, headerFrames["raid" .. id - config.groupsPerRow], point, x, y)
					else
						childHeader:SetPoint(anchorPoint, lastHeader, relativePoint, config.columnSpacing * xModRow, config.columnSpacing * yModRow)
					end

					lastHeader = childHeader
				end

				-- There appears to be a bug where if you reloadui with a split raid frames the positions get messed up
				-- if we force a repositioning through startingIndex it's fixed thought.
				childHeader:SetAttribute("startingIndex", 10000)
				childHeader:SetAttribute("startingIndex", 1)
			end
		end

	-- Normal raid, ma or mt
	elseif( type == "raidpet" or type == "raid" or type == "mainassist" or type == "maintank" ) then
		local filter
		if( config.filters ) then
			for id, enabled in pairs(config.filters) do
				if( enabled ) then
					if( filter ) then
						filter = filter .. "," .. id
					else
						filter = id
					end
				end
			end
		else
			filter = config.groupFilter
		end

		frame:SetAttribute("showRaid", ShadowUF.db.profile.locked and true)
		frame:SetAttribute("maxColumns", config.maxColumns)
		frame:SetAttribute("unitsPerColumn", config.unitsPerColumn)
		frame:SetAttribute("columnSpacing", config.columnSpacing)
		frame:SetAttribute("columnAnchorPoint", config.attribAnchorPoint)
		frame:SetAttribute("groupFilter", filter or "1,2,3,4,5,6,7,8")
		frame:SetAttribute("roleFilter", config.roleFilter)

		if( config.groupBy == "CLASS" ) then
			frame:SetAttribute("groupingOrder", "DEATHKNIGHT,DEMONHUNTER,DRUID,HUNTER,MAGE,PALADIN,PRIEST,ROGUE,SHAMAN,WARLOCK,WARRIOR,MONK,EVOKER")
			frame:SetAttribute("groupBy", "CLASS")
		elseif( config.groupBy == "ASSIGNEDROLE" ) then
			frame:SetAttribute("groupingOrder", "TANK,HEALER,DAMAGER,NONE")
			frame:SetAttribute("groupBy", "ASSIGNEDROLE")
		else
			frame:SetAttribute("groupingOrder", "1,2,3,4,5,6,7,8")
			frame:SetAttribute("groupBy", "GROUP")
		end

	-- Need to position the fake units
	elseif( type == "boss" or type == "arena" or type == "battleground" ) then
		frame:SetAttribute("attribPoint", config.attribPoint)
		frame:SetAttribute("baseOffset", config.offset)
		frame:SetAttribute("childChanged", 1)

		self:PositionHeaderChildren(frame)

	-- Update party frames to not show anyone if they should be in raids
	elseif( type == "party" ) then
		frame:SetAttribute("maxColumns", math.ceil((config.showPlayer and 5 or 4) / config.unitsPerColumn))
		frame:SetAttribute("unitsPerColumn", config.unitsPerColumn)
		frame:SetAttribute("columnSpacing", config.columnSpacing)
		frame:SetAttribute("columnAnchorPoint", config.attribAnchorPoint)

		self:CheckGroupVisibility()
		if( stateMonitor.party ) then
			stateMonitor.party:SetAttribute("hideSemiRaid", ShadowUF.db.profile.units.party.hideSemiRaid)
			stateMonitor.party:SetAttribute("hideAnyRaid", ShadowUF.db.profile.units.party.hideAnyRaid)
		end
	end

	if( type == "raid" ) then
		self:CheckGroupVisibility()

		for id, monitor in pairs(stateMonitor.raids) do
			monitor:SetAttribute("hideSemiRaid", ShadowUF.db.profile.units.raid.hideSemiRaid)
		end
	end

	if( not InCombatLockdown() and headerUnits[type] and frame.shouldReset ) then
		-- Children no longer have ClearAllPoints() called on them before they are repositioned
		-- this tries to stop it from bugging out by clearing it then forcing it to reposition everything
		local name = frame:GetName() .. "UnitButton"
		local index = 1
		local child = _G[name .. index]
		while( child ) do
			child:ClearAllPoints()

			index = index + 1
			child = _G[name .. index]
		end

		-- Hiding and reshowing the header forces an update
		if( frame:IsShown() ) then
			frame:Hide()
			frame:Show()
		end
	end

	frame.shouldReset = true
end

-- Load a single unit such as player, target, pet, etc
function Units:LoadUnit(unit)
	-- Already be loaded, just enable
	if( unitFrames[unit] ) then
		RegisterUnitWatch(unitFrames[unit], unitFrames[unit].hasStateWatch)
		return
	end

	local frame = self:CreateUnit("Button", "SUFUnit" .. unit, petBattleFrame, "SecureUnitButtonTemplate,PingableUnitFrameTemplate,BackdropTemplate")
	frame:SetAttribute("unit", unit)
	frame.hasStateWatch = unit == "pet"

	-- Annd lets get this going
	RegisterUnitWatch(frame, frame.hasStateWatch)
end

local function setupRaidStateMonitor(id, headerFrame)
	if( stateMonitor.raids[id] ) then return end

	stateMonitor.raids[id] = CreateFrame("Frame", nil, nil, "SecureHandlerBaseTemplate")
	stateMonitor.raids[id]:SetAttribute("raidDisabled", nil)
	stateMonitor.raids[id]:SetFrameRef("raidHeader", headerFrame)
	stateMonitor.raids[id]:SetAttribute("hideSemiRaid", ShadowUF.db.profile.units.raid.hideSemiRaid)
	stateMonitor.raids[id]:WrapScript(stateMonitor.raids[id], "OnAttributeChanged", [[
		if( name ~= "state-raidmonitor" and name ~= "raiddisabled" and name ~= "hidesemiraid" and name ~= "recheck" ) then
			return
		end

		local header = self:GetFrameRef("raidHeader")
		if( self:GetAttribute("raidDisabled") ) then
			if( header:IsVisible() ) then header:Hide() end
			return
		end

		if( self:GetAttribute("hideSemiRaid") and self:GetAttribute("state-raidmonitor") ~= "raid6" ) then
			header:Hide()
		else
			header:Show()
		end
	]])

	RegisterStateDriver(stateMonitor.raids[id], "raidmonitor", "[target=raid6, exists] raid6; none")
end

function Units:LoadSplitGroupHeader(type)
	if( headerFrames.raid ) then headerFrames.raid:Hide() end
	headerFrames.raidParent = nil

	local config = ShadowUF.db.profile.units[type]
	for id, enabled in pairs(config.filters) do
		local frame = headerFrames["raid" .. id]
		if( enabled ) then
			if( not frame ) then
				frame = CreateFrame("Frame", "SUFHeader" .. type .. id, petBattleFrame, "SecureGroupHeaderTemplate")
				frame:SetAttribute("template", unitButtonTemplate)
				frame:SetAttribute("initial-unitWatch", true)
				frame:SetAttribute("showRaid", true)
				frame:SetAttribute("groupFilter", id)
				frame:SetAttribute("initialConfigFunction", secureInitializeUnit)
				frame.initialConfigFunction = initializeUnit
				frame.isHeaderFrame = true
				frame.unitType = type
				frame.unitMappedType = type
				frame.splitParent = type
				frame.groupID = id
				--frame:SetBackdrop({bgFile = "Interface\\ChatFrame\\ChatFrameBackground", edgeFile = "Interface\\ChatFrame\\ChatFrameBackground", edgeSize = 1})
				--frame:SetBackdropBorderColor(1, 0, 0, 1)
				--frame:SetBackdropColor(0, 0, 0, 0)

				frame:SetAttribute("style-height", config.height)
				frame:SetAttribute("style-width", config.width)
				frame:SetAttribute("style-scale", config.scale)

				if( ClickCastHeader ) then
					-- the OnLoad adds the functions like SetFrameRef to the header
					SecureHandler_OnLoad(frame)
					frame:SetFrameRef("clickcast_header", ClickCastHeader)
				end

				headerFrames["raid" .. id] = frame
			end

			frame:Show()

			if( not headerFrames.raidParent or headerFrames.raidParent.groupID > id ) then
				headerFrames.raidParent = frame
			end

			setupRaidStateMonitor(id, frame)

		elseif( frame ) then
			frame:Hide()
		end
	end

	-- Monitors run after the direct Show so the semi raid rule wins, unchecked groups stay parked or the next roster change would show them again
	for id, monitor in pairs(stateMonitor.raids) do
		monitor:SetAttribute("hideSemiRaid", config.hideSemiRaid)
		monitor:SetAttribute("raidDisabled", (id == -1 or not config.filters[id]) and true or nil)
		monitor:SetAttribute("recheck", time())
	end

	if( headerFrames.raidParent ) then
		self:SetHeaderAttributes(headerFrames.raidParent, type)
		ShadowUF.Layout:AnchorFrame(UIParent, headerFrames.raidParent, ShadowUF.db.profile.positions.raid)
	end
end

-- Load a header unit, party or raid
function Units:LoadGroupHeader(type)
	-- The single raid header takes over from the split set, which stays parked until the mode comes back
	if( type == "raid" and headerFrames.raidParent ) then
		for _, frame in pairs(headerFrames) do
			if( frame.splitParent == type ) then
				frame:Hide()
			end
		end
		headerFrames.raidParent = nil
	end

	-- Already created, so just reshow and we out
	if( headerFrames[type] ) then
		headerFrames[type]:Show()

		if( type == "party" and stateMonitor.party ) then
			stateMonitor.party:SetAttribute("partyDisabled", nil)
		end

		if( type == "raid" ) then
			for id, monitor in pairs(stateMonitor.raids) do
				monitor:SetAttribute("hideSemiRaid", ShadowUF.db.profile.units.raid.hideSemiRaid)
				monitor:SetAttribute("raidDisabled", id >= 0 and true or nil)
			end
		end

		if( type == "party" or type == "raid" ) then
			self:CheckGroupVisibility()
		end
		return
	end

	local headerFrame = CreateFrame("Frame", "SUFHeader" .. type, petBattleFrame, type == "raidpet" and "SecureGroupPetHeaderTemplate" or "SecureGroupHeaderTemplate")
	headerFrames[type] = headerFrame

	self:SetHeaderAttributes(headerFrame, type)

	headerFrame:SetAttribute("template", unitButtonTemplate)
	headerFrame:SetAttribute("initial-unitWatch", true)
	headerFrame:SetAttribute("initialConfigFunction", secureInitializeUnit)

	headerFrame.initialConfigFunction = initializeUnit
	headerFrame.isHeaderFrame = true
	headerFrame.unitType = type
	headerFrame.unitMappedType = type

	-- For securely managely the display
	local config = ShadowUF.db.profile.units[type]
	headerFrame:SetAttribute("style-height", config.height)
	headerFrame:SetAttribute("style-width", config.width)
	headerFrame:SetAttribute("style-scale", config.scale)

	if( type == "raidpet" ) then
		headerFrame:SetAttribute("filterOnPet", true)
	end

	if( ClickCastHeader ) then
		-- the OnLoad adds the functions like SetFrameRef to the header
		SecureHandler_OnLoad(headerFrame)
		headerFrame:SetFrameRef("clickcast_header", ClickCastHeader)
	end

	ShadowUF.Layout:AnchorFrame(UIParent, headerFrame, ShadowUF.db.profile.positions[type])

	-- We have to do party hiding based off raid as a state driver so that we can smoothly hide the party frames based off of combat and such
	-- technically this isn't the cleanest solution because party frames will still have unit watches active
	-- but this isn't as big of a deal, because SUF automatically will unregister the OnEvent for party frames while hidden
	if( type == "party" ) then
		stateMonitor.party = CreateFrame("Frame", nil, nil, "SecureHandlerBaseTemplate")
		stateMonitor.party:SetAttribute("partyDisabled", nil)
		stateMonitor.party:SetFrameRef("partyHeader", headerFrame)
		stateMonitor.party:SetAttribute("hideSemiRaid", ShadowUF.db.profile.units.party.hideSemiRaid)
		stateMonitor.party:SetAttribute("hideAnyRaid", ShadowUF.db.profile.units.party.hideAnyRaid)
		stateMonitor.party:WrapScript(stateMonitor.party, "OnAttributeChanged", [[
			if( name ~= "state-raidmonitor" and name ~= "partydisabled" and name ~= "hideanyraid" and name ~= "hidesemiraid" ) then return end
			if( self:GetAttribute("partyDisabled") ) then return end

			if( self:GetAttribute("hideAnyRaid") and ( self:GetAttribute("state-raidmonitor") == "raid1" or self:GetAttribute("state-raidmonitor") == "raid6" ) ) then
				self:GetFrameRef("partyHeader"):Hide()
			elseif( self:GetAttribute("hideSemiRaid") and self:GetAttribute("state-raidmonitor") == "raid6" ) then
				self:GetFrameRef("partyHeader"):Hide()
			else
				self:GetFrameRef("partyHeader"):Show()
			end
		]])
		RegisterStateDriver(stateMonitor.party, "raidmonitor", "[target=raid6, exists] raid6; [target=raid1, exists] raid1; none")

	elseif( type == "raid" ) then
		setupRaidStateMonitor(-1, headerFrame)
	else
		headerFrame:Show()
	end
end

-- Fake headers that are supposed to act like headers to the users, but are really not
function Units:LoadZoneHeader(type)
	if( InCombatLockdown() ) then return end
	if( headerFrames[type] ) then
		headerFrames[type]:Show()
		for _, child in pairs(headerFrames[type].children) do
			RegisterUnitWatch(child, child.hasStateWatch)
		end

		if( type == "arena" ) then
			self:InitializeArena()
		end
		return
	end

	local headerFrame = CreateFrame("Frame", "SUFHeader" .. type, petBattleFrame, "SecureHandlerBaseTemplate")
	headerFrame.isHeaderFrame = true
	headerFrame.unitType = type
	headerFrame.unitMappedType = remappedUnits[type] or type
	headerFrame:SetClampedToScreen(true)
	headerFrame:SetMovable(true)
	headerFrame:SetHeight(0.1)
	headerFrame:SetAttribute("totalChildren", #(ShadowUF[type .. "Units"]))
	headerFrame.children = {}

	headerFrames[type] = headerFrame

	if( type == "arena" ) then
		headerFrame:SetScript("OnAttributeChanged", function(frame, key, value)
			if( key == "childChanged" and value and frame.children[value] and frame:IsVisible() ) then
				frame.children[value]:FullUpdate()
			end
		end)
	end

	for id, unit in pairs(ShadowUF[type .. "Units"]) do
		local frame = self:CreateUnit("Button", "SUFHeader" .. type .. "UnitButton" .. id, headerFrame, "SecureUnitButtonTemplate,PingableUnitFrameTemplate,BackdropTemplate")
		frame.ignoreAnchor = true
		frame.hasStateWatch = true
		frame.unitUnmapped = type .. id
		frame:SetAttribute("unit", unit)
		frame:SetAttribute("unitID", id)
		frame:Hide()

		frame:SetScript("OnShow", OnShowForced)

		headerFrame.children[id] = frame
		headerFrame:SetFrameRef("child" .. id, frame)

		-- Arena frames are only allowed to be shown not hidden from the unit existing, or else when a Rogue
		-- stealths the frame will hide which looks bad. Instead force it to stay open and it has to be manually hidden when the player leaves an arena.
		if( type == "arena" ) then
			-- Class comes from the opponent spec so prep-phase frames get their class before the unit exists
			frame.UnitClassToken = ArenaClassToken

			stateMonitor:WrapScript(frame, "OnAttributeChanged", [[
				if( name == "state-unitexists" ) then
					local parent = self:GetParent()
					if( value and self:GetAttribute("unitDisappeared") ) then
						parent:SetAttribute("childChanged", self:GetAttribute("unitID"))
						self:SetAttribute("unitDisappeared", nil)
					elseif( not value and not self:GetAttribute("unitDisappeared") ) then
						self:SetAttribute("unitDisappeared", true)
					end

					if( value ) then
						self:Show()
					end
				end
			]])
		else
			stateMonitor:WrapScript(frame, "OnAttributeChanged", [[
				if( name == "state-unitexists" ) then
					if( value ) then
						self:Show()
					else
						self:Hide()
					end

					local parent = self:GetParent()
					parent:SetAttribute("childChanged", self:GetAttribute("unitID"))
				end
			]])
		end

		RegisterUnitWatch(frame, frame.hasStateWatch)
	end

	-- Dynamic height/width adjustment
	stateMonitor:WrapScript(headerFrame, "OnAttributeChanged", [[
		if( name ~= "childchanged" ) then return end

		local visible = 0
		for i=1, self:GetAttribute("totalChildren") do
			if( self:GetFrameRef("child" .. i):IsShown() ) then
				visible = visible + 1
			end
		end

		if( visible == 0 ) then
			self:Hide()
			return
		end

		local child = self:GetFrameRef("child1")
		local xMod = math.abs(self:GetAttribute("xMod"))
		local yMod = math.abs(self:GetAttribute("yMod"))
		local offset = self:GetAttribute("baseOffset")

		self:SetWidth(xMod * ((child:GetWidth() * (visible - 1)) + (offset * (visible - 1))) + child:GetWidth())
		self:SetHeight(yMod * ((child:GetHeight() * (visible - 1)) + (offset * (visible - 1))) + child:GetHeight())
		self:Show()
	]])


	self:SetHeaderAttributes(headerFrame, type)
	ShadowUF.Layout:AnchorFrame(UIParent, headerFrame, ShadowUF.db.profile.positions[type])

	if( type == "arena" ) then
		self:InitializeArena()
	end
end

-- Load a unit that is a child of another unit (party pet/party target)
function Units:LoadChildUnit(parent, type, id)
	if( InCombatLockdown() ) then
		if( not queuedCombat[parent:GetName() .. type] ) then
			queuedCombat[parent:GetName() .. type] = {parent = parent, type = type, id = id}
		end
		return
	else
		-- This is a bit confusing to write down, but just in case I forget:
		-- It's possible theres a bug where you have a frame skip creating it's child because it thinks one was already created, but the one that was created is actually associated to another parent. What would need to be changed is it checks if the frame has the parent set to it and it's the same unit type before returning, not that the units match.
		for frame in pairs(frameList) do
			if( frame.unitType == type and frame.parent == parent ) then
				RegisterUnitWatch(frame, frame.hasStateWatch)
				return
			end
		end
	end

	parent.hasChildren = true

	local suffix
	if( string.match(type, "pet$") ) then
		suffix = "pet"
	elseif( string.match(type, "targettarget$") ) then
		suffix = "targettarget"
	else
		suffix = "target"
	end

	-- Now we can create the actual frame
	local frame = self:CreateUnit("Button", "SUFChild" .. type .. string.match(parent:GetName(), "(%d+)"), parent, "SecureUnitButtonTemplate,PingableUnitFrameTemplate,BackdropTemplate")
	frame.unitType = type
	frame.parent = parent
	frame.isChildUnit = true
	frame.GetTargetInfo = PingTargetInfo
	frame.hasStateWatch = type == "partypet"
	frame:SetFrameStrata(self:GetStrata(1))
	frame:SetAttribute("useparent-unit", true)
	frame:SetAttribute("unitsuffix", suffix)
	OnAttributeChanged(frame, "unit", SecureButton_GetModifiedUnit(frame))
	frameList[frame] = true

	RegisterUnitWatch(frame, frame.hasStateWatch)
	ShadowUF.Layout:AnchorFrame(parent, frame, ShadowUF.db.profile.positions[type])
end

-- Initialize units
function Units:InitializeFrame(type)
	if( type == "raid" and ShadowUF.db.profile.units[type].frameSplit ) then
		self:LoadSplitGroupHeader(type)
	elseif( type == "party" or type == "raid" or type == "maintank" or type == "mainassist" or type == "raidpet" ) then
		self:LoadGroupHeader(type)
	elseif( self.childUnits[type] ) then
		for frame in pairs(frameList) do
			if( frame.unitType == self.childUnits[type] and ShadowUF.db.profile.units[frame.unitType] and frame.unitID ) then
				self:LoadChildUnit(frame, type, frame.unitID)
			end
		end
	elseif( self.zoneUnits[type] ) then
		self:LoadZoneHeader(type)
	else
		self:LoadUnit(type)
	end
end

-- Uninitialize units
function Units:UninitializeFrame(type)
	if( type == "party" or type == "raid" ) then
		self:CheckGroupVisibility()
	end

	-- Disables showing party in raid automatically if raid frames are disabled
	if( type == "party" and stateMonitor.party ) then
		stateMonitor.party:SetAttribute("partyDisabled", true)
	end
	if( type == "raid" ) then
		for _, monitor in pairs(stateMonitor.raids) do
			monitor:SetAttribute("raidDisabled", true)
		end
	end

	-- Disable the parent and the children will follow
	if( ShadowUF.db.profile.units[type].frameSplit ) then
		for _, headerFrame in pairs(headerFrames) do
			if( headerFrame.splitParent == type ) then
				headerFrame:Hide()
			end
		end
	elseif( headerFrames[type] ) then
		headerFrames[type]:Hide()

		if( headerFrames[type].children ) then
			for _, frame in pairs(headerFrames[type].children) do
				if( self.zoneUnits[type] ) then
					UnregisterUnitWatch(frame)
					frame:SetAttribute("state-unitexists", false)
				end

				frame.unitGUID = nil
				frame:Hide()
			end
		end
	else
		-- Disable all frames of this type
		for frame in pairs(frameList) do
			if( frame.unitType == type ) then
				UnregisterUnitWatch(frame)
				frame:SetAttribute("state-unitexists", false)
				frame:Hide()
			end
		end
	end
end

-- Profile changed, reload units
function Units:ProfileChanged()
	self:ApplyStrata()

	-- Reset the anchors for all frames to prevent X is dependant on Y
	for frame in pairs(frameList) do
		if( frame.unitSUF ) then
			frame:ClearAllPoints()
		end
	end

	for frame in pairs(frameList) do
		if( frame.unitSUF and ShadowUF.db.profile.units[frame.unitType].enabled ) then
			-- Force all enabled modules to disable
			for key, module in pairs(ShadowUF.modules) do
				if( frame[key] and frame.visibility[key] ) then
					frame.visibility[key] = nil
					module:OnDisable(frame)
				end
			end

			-- Now enable whatever we need to
			frame:SetVisibility()
			ShadowUF.Layout:Load(frame)
			frame:FullUpdate()
		end
	end

	-- Split raid groups share one header type, one reload covers the whole set
	local reloaded = {}
	for _, frame in pairs(headerFrames) do
		if( not reloaded[frame.unitType] and ShadowUF.db.profile.units[frame.unitType].enabled ) then
			reloaded[frame.unitType] = true
			self:ReloadHeader(frame.unitType)
		end
	end
end

-- Easing only follows value changes on a unit the frame already shows, a repaint (identity change, show, layout) snaps so the previous occupant's fill never slides into the new one
-- The fake unit poll ticker is value tracking rather than a repaint, so it eases too
function Units:GetBarInterpolation(frame, event)
	if( ShadowUF.db.profile.bars.smooth and ( event or frame.pollingUpdate ) ) then
		return Enum.StatusBarInterpolation.ExponentialEaseOut
	end
	return Enum.StatusBarInterpolation.Immediate
end

-- Small helper function for creating bars with
function Units:CreateBar(parent)
	local bar = CreateFrame("StatusBar", nil, parent)
	bar:SetFrameLevel(parent.topFrameLevel or 5)
	bar.parent = parent

	bar.background = bar:CreateTexture(nil, "BORDER")
	bar.background:SetHeight(1)
	bar.background:SetWidth(1)
	bar.background:SetAllPoints(bar)
	bar.background:SetHorizTile(false)

	return bar
end

-- 2D/3D portraits can't render a unit that doesn't exist, clear them instead of keeping the previous occupant
local function ResetPortrait(frame)
	if( ShadowUF.db.profile.units[frame.unitType].portrait.type == "3D" ) then
		frame.portrait:ClearModel()
		if( frame.portrait.fallbackTexture ) then
			frame.portrait.fallbackTexture:Hide()
		end
	else
		frame.portrait:SetTexture("")
	end
end

-- Handle showing for the arena prep frames
function Units:InitializeArena()
	if( not headerFrames.arena or InCombatLockdown() ) then return end

	-- Clear all arena frame GUIDs and icon textures to prevent stale data from previous match
	for i=1, #(headerFrames.arena.children) do
		local frame = headerFrames.arena.children[i]
		frame.unitGUID = nil

		if( frame.indicators ) then
			if( frame.indicators.arenaSpec ) then frame.indicators.arenaSpec:Hide() end
			if( frame.indicators.class ) then frame.indicators.class:Hide() end
			if( frame.indicators.lfdRole ) then frame.indicators.lfdRole:Hide() end
		end

		if( frame.portrait ) then
			ResetPortrait(frame)
		end
	end

	local specs = GetNumArenaOpponentSpecs()
	if( not specs or specs == 0 ) then return end

	for i=1, specs do
		local frame = headerFrames.arena.children[i]
		frame:SetAttribute("state-unitexists", true)
		frame:Show()
		if( UnitExists(frame.unitSUF) ) then
			frame:FullUpdate()
		else
			-- Unit doesn't exist during prep phase, show class-colored placeholder
			Units:ArenaPreparationUpdate(frame)
		end
	end
end

-- Fill health/power bars and show spec name when unit doesn't exist yet (gates closed)
function Units:ArenaPreparationUpdate(frame)
	local specName, r, g, b
	-- The delegate answers with secret values under PvP restrictions, a font string takes its spec name but only its update form can paint the bar color (Blizzard's palette, gated by the pvpFramesDisplayClassColor cvar)
	local getInfo = not frame.configMode and UnitFrameUtil and UnitFrameUtil.GetArenaOpponentSpecDisplayInfo
	local info
	if( getInfo ) then
		local ok
		ok, info = pcall(getInfo, frame.unitID)
		if( not ok or not info ) then return end
	end
	if( info ) then
		specName = info.specName
	else
		local specID, gender = GetArenaOpponentSpec(frame.unitID)
		if( not specID or specID == 0 ) then return end

		local _, classToken
		_, specName, _, _, _, classToken = GetSpecializationInfoByID(specID, gender)
		if( not classToken ) then return end
		local color = ShadowUF.db.profile.classColors[classToken]
		if( color ) then r, g, b = color.r, color.g, color.b end
	end

	if( frame.healthBar ) then
		frame.healthBar:SetMinMaxValues(0, 1)
		frame.healthBar:SetValue(1)
		if( info ) then
			SetBlockColorFromArenaSpec(frame, frame.healthBar, "healthBar", UnitFrameUtil.UpdateArenaOpponentSpecDisplay, frame.unitID)
		elseif( r ) then
			frame:SetBarColor("healthBar", r, g, b)
		end
	end

	if( frame.powerBar ) then
		frame.powerBar:SetMinMaxValues(0, 1)
		frame.powerBar:SetValue(1)
		-- Power type is unknown without a unit, fall back to mana over the previous match's color
		local color = ShadowUF.db.profile.powerColors["MANA"]
		if( color ) then
			frame:SetBarColor("powerBar", color.r, color.g, color.b)
		end
	end

	-- Set spec name on fontStrings directly (no tags, UnitExists is false)
	if( frame.fontStrings ) then
		for _, fontString in pairs(frame.fontStrings) do
			fontString:SetText(specName or "")
		end
	end

	if( frame.indicators ) then
		ShadowUF.modules.indicators:UpdateArenaSpec(frame)
		ShadowUF.modules.indicators:UpdateClass(frame)
		ShadowUF.modules.indicators:UpdateLFDRole(frame)
	end

	if( frame.portrait ) then
		if( ShadowUF.db.profile.units[frame.unitType].portrait.type == "class" ) then
			ShadowUF.modules.portrait:Update(frame)
		else
			ResetPortrait(frame)
		end
	end
end

-- Deal with zone changes for enabling modules
local instanceType, queueZoneCheck
function Units:CheckPlayerZone(force)
	if( InCombatLockdown() ) then
		queueZoneCheck = force and 2 or 1
		return
	end

	-- CanHearthAndResurrectFromArea() returns true for world pvp areas, according to BattlefieldFrame.lua
	local instance = CanHearthAndResurrectFromArea() and "pvp" or select(2, IsInInstance()) or "none"
	if( instance == "scenario" ) then instance = "party" end
	if( instance == "interior" ) then instance = "neighborhood" end

	if( instance == instanceType and not force ) then return end
	instanceType = instance

	ShadowUF:LoadUnits()
	for frame in pairs(frameList) do
		if( frame.unitSUF and ShadowUF.db.profile.units[frame.unitType].enabled ) then
			frame:SetVisibility()

			-- Auras are enabled so will need to check if the filter has to change
			if( frame.visibility.auras ) then
				ShadowUF.modules.auras:UpdateFilter(frame)
			end

			if( UnitExists(frame.unitSUF) ) then
				frame:FullUpdate()
			end
		end
	end
end

local centralFrame = CreateFrame("Frame")
centralFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
centralFrame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
centralFrame:RegisterEvent("PLAYER_LOGIN")
centralFrame:RegisterEvent("PLAYER_LEVEL_UP")
centralFrame:RegisterEvent("CINEMATIC_STOP")
centralFrame:RegisterEvent("ARENA_PREP_OPPONENT_SPECIALIZATIONS")
centralFrame:RegisterEvent("ARENA_OPPONENT_UPDATE")
centralFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
centralFrame:SetScript("OnEvent", function(self, event, unit, ...)
	-- Check if the player changed zone types and we need to change module status, while they are dead
	-- we won't change their zone type as releasing from an instance will change the zone type without them
	-- really having left the zone
	if( event == "ZONE_CHANGED_NEW_AREA" ) then
		if( UnitIsDeadOrGhost("player") ) then
			self:RegisterEvent("PLAYER_UNGHOST")
		else
			self:UnregisterEvent("PLAYER_UNGHOST")
			Units:CheckPlayerZone()
		end

	-- All opponent specs available
	elseif( event == "ARENA_PREP_OPPONENT_SPECIALIZATIONS" ) then
		Units:InitializeArena()

	-- Arena opponent state change, unit appeared, stealthed, left, or all cleared
	elseif( event == "ARENA_OPPONENT_UPDATE" ) then
		local status = ...
		if( status == "seen" and headerFrames.arena ) then
			for i=1, #(headerFrames.arena.children) do
				local frame = headerFrames.arena.children[i]
				if( frame.unitSUF == unit ) then
					frame.unitGUID = nil
					if( UnitExists(unit) ) then
						frame:FullUpdate()
					else
						if( not InCombatLockdown() ) then
							frame:SetAttribute("state-unitexists", true)
							frame:Show()
						end
						Units:ArenaPreparationUpdate(frame)
					end
					break
				end
			end
		elseif( status == "cleared" ) then
			Units:InitializeArena()
		end

	-- Entering a new arena instance, clear stale state and re-initialize
	elseif( event == "PLAYER_ENTERING_WORLD" ) then
		if( headerFrames.arena ) then
			local _, iType = IsInInstance()
			if( iType == "arena" ) then
				Units:InitializeArena()
			end
		end

	-- They're alive again so they "officially" changed zone types now
	elseif( event == "PLAYER_UNGHOST" ) then
		Units:CheckPlayerZone()

	-- Monitor level up
	elseif( event == "PLAYER_LEVEL_UP" or event == "CINEMATIC_STOP" ) then
		if( unitFrames.player ) then
			unitFrames.player:SetVisibility()
			unitFrames.player:FullUpdate()
		end

	-- Spec changes move spec-gated modules in and out
	elseif( event == "PLAYER_SPECIALIZATION_CHANGED" or event == "TRAIT_CONFIG_UPDATED") then
		for frame in pairs(ShadowUF.Units.frameList) do
			if( frame.unitSUF ) then
				frame:SetVisibility()

				if( frame:IsVisible() ) then
					frame:FullUpdate()
				end
		    end
	    end

	elseif( event == "PLAYER_LOGIN" ) then
		self:RegisterUnitEvent("PLAYER_SPECIALIZATION_CHANGED", "player", nil)
		self:RegisterEvent("TRAIT_CONFIG_UPDATED")
		
		-- Register key change events that need immediate FullUpdate if frame is already visible
		self:RegisterEvent("PLAYER_TARGET_CHANGED")
		self:RegisterEvent("PLAYER_FOCUS_CHANGED")

		self:RegisterEvent("UI_SCALE_CHANGED")
		self:RegisterEvent("DISPLAY_SIZE_CHANGED")

	-- Without "Use UI Scale" the client derives UIParent's scale from the display size, a windowed toggle or a resolution change moves it too
	elseif( event == "UI_SCALE_CHANGED" or event == "DISPLAY_SIZE_CHANGED" ) then
		Units:ReloadAnchors()

	-- Handle Target/Focus changes instantly to avoid latency
	elseif( event == "PLAYER_TARGET_CHANGED" ) then
		for frame in pairs(ShadowUF.Units.frameList) do
			if( frame.unitSUF == "target" and frame:IsVisible() ) then
				frame:FullUpdate()
			end
		end
		
	elseif( event == "PLAYER_FOCUS_CHANGED" ) then
		for frame in pairs(ShadowUF.Units.frameList) do
			if( frame.unitSUF == "focus" and frame:IsVisible() ) then
				frame:FullUpdate()
			end
		end

	-- This is slightly hackish, but it suits the purpose just fine for somthing thats rarely called.
	elseif( event == "PLAYER_REGEN_ENABLED" ) then
		-- Now do all of the creation for child wrapping
		for _, queue in pairs(queuedCombat) do
			Units:LoadChildUnit(queue.parent, queue.type, queue.id)
		end

		table.wipe(queuedCombat)

		if( queueZoneCheck ) then
			Units:CheckPlayerZone(queueZoneCheck == 2 and true)
			queueZoneCheck = nil
		end
	end
end)
