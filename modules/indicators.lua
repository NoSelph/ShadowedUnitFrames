local Indicators = {list = {"status", "pvp", "leader", "resurrect", "sumPending", "masterLoot", "raidTarget", "ready", "role", "lfdRole", "class", "phase", "questBoss", "petBattle", "arenaSpec", "happiness", "dispel"}}

ShadowUF:RegisterModule(Indicators, "indicators", ShadowUF.L["Indicators"])

-- Leader/role/PvP/phase APIs return secrets when the unit's identity is secret (target/focus/boss in combat)
-- A boolean test on a secret is an error, so secret state just hides the indicator
local function secretToNil(value)
	if( issecretvalue and issecretvalue(value) ) then return nil end
	return value
end

-- Blizzard's secure delegates answer with display values that stay usable when secret (SetTexture, SetAtlas and SetAlphaFromBoolean take them), nil when the client lacks them
-- Config placeholders keep the legacy path, the movers' fake unit APIs never reach a delegate
local function unitFrameUtil(frame, name)
	if( frame.configMode or not UnitFrameUtil ) then return nil end
	return UnitFrameUtil[name]
end

local ROLE_ATLASES = { TANK = "UI-LFG-RoleIcon-Tank", HEALER = "UI-LFG-RoleIcon-Healer", DAMAGER = "UI-LFG-RoleIcon-DPS", VEHICLE = "RaidFrame-Icon-Vehicle" }
local ROLE_ICON_OPTIONS = { displayRoleIcon = true, textureMap = ROLE_ATLASES }
local RAID_ROLE_TEXTURES = { MAINTANK = "Interface\\GroupFrame\\UI-Group-MainTankIcon", MAINASSIST = "Interface\\GroupFrame\\UI-Group-MainAssistIcon", VEHICLE = "Interface\\Vehicles\\UI-Vehicles-Raid-Icon" }
local RAID_ROLE_OPTIONS = { displayRaidRoleIcon = true, textureMap = RAID_ROLE_TEXTURES }
-- Past a certain honor level the delegate swaps the faction icon for a prestige portrait, mapping that portrait to the same art keeps the faction icon in every case
local PVP_TEXTURES = {
	pvpIconFreeForAll = "Interface\\TargetingFrame\\UI-PVP-FFA", prestigePortraitNeutral = "Interface\\TargetingFrame\\UI-PVP-FFA",
	pvpIconHorde = "Interface\\TargetingFrame\\UI-PVP-Horde", prestigePortraitHorde = "Interface\\TargetingFrame\\UI-PVP-Horde",
	pvpIconAlliance = "Interface\\TargetingFrame\\UI-PVP-Alliance", prestigePortraitAlliance = "Interface\\TargetingFrame\\UI-PVP-Alliance",
}

-- Dispel type indicator, a slot shows Blizzard's icon for whichever dispellable aura comes first (purgeable buffs on enemies), or one cell per type
-- The indicator texture is cell 1 and the others hang off it, the slot buttons just copy the cell rects, so anchor/size/x/y still work on buttons we can't touch once they exist
local DISPEL_CELL_TYPES = {"Magic", "Curse", "Disease", "Poison", "Bleed", "Enrage"}
-- No Enrage icon in the raid frame set, the combat timeline glyph looks like it belongs so it does the job
local DISPEL_ASSETS = {
	Magic = { asset = "RaidFrame-Icon-DebuffMagic" },
	Curse = { asset = "RaidFrame-Icon-DebuffCurse" },
	Disease = { asset = "RaidFrame-Icon-DebuffDisease" },
	Poison = { asset = "RaidFrame-Icon-DebuffPoison" },
	Bleed = { asset = "RaidFrame-Icon-DebuffBleed" },
	Enrage = { asset = "icons_64x64_enrage" },
}
local DISPEL_CELL_SPACING = 1
local DISPEL_GROWTH = {
	LEFT = {point = "RIGHT", relativePoint = "LEFT", x = -DISPEL_CELL_SPACING, y = 0},
	RIGHT = {point = "LEFT", relativePoint = "RIGHT", x = DISPEL_CELL_SPACING, y = 0},
	UP = {point = "BOTTOM", relativePoint = "TOP", x = 0, y = DISPEL_CELL_SPACING},
	DOWN = {point = "TOP", relativePoint = "BOTTOM", x = 0, y = -DISPEL_CELL_SPACING},
}
local MUTE_CANDIDATES = { includeDispelTypes = {} }

local function containersAvailable()
	local auras = ShadowUF.modules.auras
	return auras and auras.hasContainers
end

local function getDispelFilters(mode)
	local health = ShadowUF.modules.healthBar
	return health and health.GetDispelFilters and health.GetDispelFilters(mode)
end

local pendingDispel = {}
local dispelRegenWatcher
local function queueDispel(frame)
	pendingDispel[frame] = true
	if( not dispelRegenWatcher ) then
		dispelRegenWatcher = CreateFrame("Frame")
		dispelRegenWatcher:RegisterEvent("PLAYER_REGEN_ENABLED")
		dispelRegenWatcher:SetScript("OnEvent", function()
			for pendingFrame in pairs(pendingDispel) do
				pendingDispel[pendingFrame] = nil
				Indicators:UpdateDispel(pendingFrame)
			end
		end)
	end
end

local function getDispelCells(frame)
	if( not frame.indicators.dispelCells ) then
		frame.indicators.dispelCells = { frame.indicators.dispel }
	end
	return frame.indicators.dispelCells
end

local function layoutDispelCells(frame, config)
	local cells = getDispelCells(frame)
	local count = config.perType and #DISPEL_CELL_TYPES or 1
	local growth = DISPEL_GROWTH[config.growth] or DISPEL_GROWTH.LEFT
	for index = 2, count do
		local cell = cells[index]
		if( not cell ) then
			cell = frame.indicators:CreateTexture(nil, "OVERLAY")
			cells[index] = cell
		end
		cell:SetSize(config.size, config.size)
		cell:ClearAllPoints()
		cell:SetPoint(growth.point, cells[index - 1], growth.relativePoint, growth.x, growth.y)
	end
end

local function hideDispelCells(frame)
	for _, cell in ipairs(getDispelCells(frame)) do
		cell:Hide()
	end
end

local function retireDispelContainer(frame)
	local container = frame.indicators.dispelContainer
	if( not container ) then return end
	container:SetEnabled(false)
	container:Hide()
	frame.indicators.dispelContainer = nil
	frame.indicators.dispelSlots = nil
	frame.indicators.dispelFilter = nil
	frame.indicators.dispelMuted = nil
end

local function makeDispelSlotStyler(frame, cell)
	return function(button)
		button:ClearAllPoints()
		button:SetAllPoints(cell)
		button:SetFrameLevel(frame.indicators:GetFrameLevel() + 1)

		local icon = button:CreateTexture(nil, "OVERLAY")
		icon:SetAllPoints(button)
		pcall(button.AddDispelTypeTexture, button, icon, { style = Enum.CustomAuraButtonDispelTypeTextureStyle and Enum.CustomAuraButtonDispelTypeTextureStyle.CustomAsset or 4, showWhenHarmful = true, showWhenHelpful = true, customDispelAssetMap = DISPEL_ASSETS })
		button:SetMouseMotionEnabled(false)
	end
end

local function createDispelContainer(frame, config, filter, signature)
	if( InCombatLockdown() ) then
		queueDispel(frame)
		return false
	end

	local auras = ShadowUF.modules.auras
	layoutDispelCells(frame, config)
	local cells = getDispelCells(frame)
	pcall(function()
		local container = CreateFrame("AuraContainer", nil, frame.indicators, "CustomAuraContainerTemplate")
		if( auras.ApplyContainerDefaults ) then auras:ApplyContainerDefaults(container) end
		container:SetPoint("TOPLEFT", frame)
		container:SetSize(1, 1)

		-- Keep each slot's own candidates around, muting swaps them out and unmuting needs them back
		local slots = {}
		if( config.perType ) then
			for index, dispelType in ipairs(DISPEL_CELL_TYPES) do
				local candidates = { includeDispelTypes = { [dispelType] = true } }
				container:AddAuraSlot("dispel-" .. dispelType, filter, { candidateFilters = candidates, initializeFrame = makeDispelSlotStyler(frame, cells[index]) })
				slots["dispel-" .. dispelType] = candidates
			end
		else
			container:AddAuraSlot("dispel", filter, { initializeFrame = makeDispelSlotStyler(frame, cells[1]) })
			slots.dispel = false
		end

		frame.indicators.dispelContainer = container
		frame.indicators.dispelSlots = slots
		frame.indicators.dispelFilter = filter
		frame.indicators.dispelSignature = signature
	end)
	return frame.indicators.dispelContainer ~= nil
end

-- Slots stay quiet in config mode, plain atlases fill in so the thing can still be dragged around
local function showDispelPlaceholders(frame, config)
	local cells = getDispelCells(frame)
	for index = 1, (config.perType and #DISPEL_CELL_TYPES or 1) do
		local cell = cells[index]
		if( cell ) then
			cell:SetAtlas(DISPEL_ASSETS[DISPEL_CELL_TYPES[index]].asset)
			cell:Show()
		end
	end
end

function Indicators:UpdateDispel(frame)
	local indicator = frame.indicators.dispel
	if( not indicator ) then return end
	local config = ShadowUF.db.profile.units[frame.unitType].indicators.dispel
	local filters = indicator.enabled and config and getDispelFilters(config.mode)
	local container = frame.indicators.dispelContainer

	if( not filters or frame.configMode or not containersAvailable() ) then
		if( container ) then container:SetEnabled(false) end
		if( filters and frame.configMode ) then
			showDispelPlaceholders(frame, config)
		else
			hideDispelCells(frame)
		end
		return
	end
	hideDispelCells(frame)

	-- Can't add or drop slots afterwards, so a change throws the container away and builds a fresh one, out of restrictions only
	local auras = ShadowUF.modules.auras
	local signature = tostring(config.perType)
	if( container and frame.indicators.dispelSignature ~= signature ) then
		if( InCombatLockdown() or (auras.AurasAreSecret and auras.AurasAreSecret()) ) then
			queueDispel(frame)
		else
			retireDispelContainer(frame)
			container = nil
		end
	end
	if( not container ) then
		if( not createDispelContainer(frame, config, filters.assist, signature) ) then return end
		container = frame.indicators.dispelContainer
	end

	local dispelFilter = frame.indicators.dispelFilter or filters.assist
	local muted = frame.indicators.dispelMuted
	local state = ShadowUF.GetUnitReactionState(frame.unitSUF)
	if( state == "assist" ) then
		dispelFilter = filters.assist
		muted = false
	elseif( state == "attack" ) then
		dispelFilter = filters.noassist
		muted = false
	else
		muted = true
	end

	local slots = frame.indicators.dispelSlots
	if( frame.indicators.dispelFilter ~= dispelFilter ) then
		local switched = true
		for key in pairs(slots) do
			switched = pcall(container.SetAuraSlotFilterString, container, key, dispelFilter) and switched
		end
		if( switched ) then frame.indicators.dispelFilter = dispelFilter end
	end
	if( muted ~= frame.indicators.dispelMuted ) then
		local switched = true
		for key, candidates in pairs(slots) do
			switched = pcall(container.SetAuraSlotCandidateFilters, container, key, muted and MUTE_CANDIDATES or candidates or nil) and switched
		end
		if( switched ) then frame.indicators.dispelMuted = muted end
	end

	local ok = pcall(container.SetUnit, container, frame.unitSUF)
	container:SetEnabled(ok and true or false)
	if( ok ) then container:UpdateAllAuras() end
end

-- Blizzard's update delegates set texture, visibility and size from their side, the one place a role or a spec that reads secret can still reach a texture
-- A crop left by the legacy sheet stays in force under an atlas, so the coordinates go back to full before the delegate runs
-- This one narrows a hidden icon to 1 wide, the configured width goes back on for the paths that draw without it
local function updateRoleIcon(frame, key, update, unit, options)
	local texture = frame.indicators[key]
	local elements = texture.roleElements
	if( not elements ) then
		elements = { roleIcon = texture, optionTable = options }
		texture.roleElements = elements
	end
	elements.unit = unit

	texture:SetTexCoord(0, 1, 0, 1)
	texture:SetAlpha(1)
	update(elements)
	texture:SetWidth(ShadowUF.db.profile.units[frame.unitType].indicators[key].size)
end

-- An arena opponent's role comes from its spec, that delegate forces the icon to 12 by 12
local function updateArenaRoleIcon(frame, update)
	local texture = frame.indicators.lfdRole
	local elements = texture.roleElements
	if( not elements ) then
		elements = { roleIcon = texture }
		texture.roleElements = elements
	end

	texture:SetTexCoord(0, 1, 0, 1)
	texture:SetAlpha(1)
	update(elements, frame.unitID, ROLE_ATLASES)

	local size = ShadowUF.db.profile.units[frame.unitType].indicators.lfdRole.size
	texture:SetSize(size, size)
end

function Indicators:UpdateArenaSpec(frame)
	if( not frame.indicators.arenaSpec or not frame.indicators.arenaSpec.enabled ) then return end

	local update = unitFrameUtil(frame, "UpdateArenaOpponentSpecDisplay")
	if( update ) then
		local texture = frame.indicators.arenaSpec
		local elements = texture.specElements
		if( not elements ) then
			elements = { specPortrait = texture }
			texture.specElements = elements
		end

		texture:SetAlpha(1)
		texture:Show()
		update(elements, frame.unitID)
		return
	end

	frame.indicators.arenaSpec:SetAlpha(1)
	local specID = GetArenaOpponentSpec(frame.unitID)
	local specIcon = specID and select(4, GetSpecializationInfoByID(specID))
	if( specIcon ) then
		frame.indicators.arenaSpec:SetTexture(specIcon)
		frame.indicators.arenaSpec:Show()
	else
		frame.indicators.arenaSpec:Hide()
	end
end

function Indicators:UpdateClass(frame)
	if( not frame.indicators.class or not frame.indicators.class.enabled ) then return end

	-- Arena opponents are always players, and UnitIsPlayer is false during the prep phase
	local class = frame:UnitClassToken()
	if( class and (frame.unitType == "arena" or UnitIsPlayer(frame.unitSUF)) ) then
		local coords = CLASS_ICON_TCOORDS[class]
		frame.indicators.class:SetTexture("Interface\\Glues\\CharacterCreate\\UI-CharacterCreate-Classes")
		frame.indicators.class:SetTexCoord(coords[1], coords[2], coords[3], coords[4])
		frame.indicators.class:Show()
	else
		frame.indicators.class:Hide()
	end
end

function Indicators:UpdatePhase(frame)
    if( not frame.indicators.phase or not frame.indicators.phase.enabled ) then return end

    if( UnitIsConnected(frame.unitSUF) and secretToNil(UnitPhaseReason(frame.unitSUF)) ) then
        frame.indicators.phase:SetTexture("Interface\\TargetingFrame\\UI-PhasingIcon")
        frame.indicators.phase:SetTexCoord(0.15625, 0.84375, 0.15625, 0.84375)
        frame.indicators.phase:Show()
    else
        frame.indicators.phase:Hide()
    end
end

function Indicators:UpdateResurrect(frame)
    if( not frame.indicators.resurrect or not frame.indicators.resurrect.enabled ) then return end

    if( UnitHasIncomingResurrection(frame.unitSUF) ) then
        frame.indicators.resurrect:Show()
    else
        frame.indicators.resurrect:Hide()
    end
end

function Indicators:SummonPending(frame)
	if( not frame.indicators.sumPending or not frame.indicators.sumPending.enabled ) then return end

	local status = C_IncomingSummon.HasIncomingSummon(frame.unitSUF) and C_IncomingSummon.IncomingSummonStatus(frame.unitSUF)
	if( status == 1 ) then
		frame.indicators.sumPending:SetAtlas("RaidFrame-Icon-SummonPending")
		frame.indicators.sumPending:Show()
	elseif( status == 2 ) then
		frame.indicators.sumPending:SetAtlas("RaidFrame-Icon-SummonAccepted")
		frame.indicators.sumPending:Show()
	elseif( status == 3 ) then
		frame.indicators.sumPending:SetAtlas("RaidFrame-Icon-SummonDeclined")
		frame.indicators.sumPending:Show()
	else
		frame.indicators.sumPending:Hide()
	end
end


function Indicators:UpdateMasterLoot(frame)
	if( not frame.indicators.masterLoot or not frame.indicators.masterLoot.enabled ) then return end

	local masterLoot, partyID, raidID
	if C_PartyInfo and C_PartyInfo.GetLootMethod then
		local lootType
		lootType, partyID, raidID = C_PartyInfo.GetLootMethod()
		masterLoot = (lootType == Enum.LootMethod.Masterlooter)
	else
		local lootType
		lootType, partyID, raidID = GetLootMethod()
		masterLoot = (lootType == "master")
	end
	if( not masterLoot ) then
		frame.indicators.masterLoot:Hide()
	elseif( ( partyID and partyID == 0 and UnitIsUnit(frame.unitSUF, "player") ) or ( partyID and partyID > 0 and UnitIsUnit(frame.unitSUF, ShadowUF.partyUnits[partyID]) ) or ( raidID and raidID > 0 and UnitIsUnit(frame.unitSUF, ShadowUF.raidUnits[raidID]) ) ) then
		frame.indicators.masterLoot:Show()
	else
		frame.indicators.masterLoot:Hide()
	end
end

function Indicators:UpdateRaidTarget(frame)
	if( not frame.indicators.raidTarget or not frame.indicators.raidTarget.enabled ) then return end

	if( UnitExists(frame.unitSUF) and GetRaidTargetIndex(frame.unitSUF) ) then
		SetRaidTargetIconTexture(frame.indicators.raidTarget, GetRaidTargetIndex(frame.unitSUF))
		frame.indicators.raidTarget:Show()
	else
		frame.indicators.raidTarget:Hide()
	end
end

function Indicators:UpdateQuestBoss(frame)
	if( not frame.indicators.questBoss or not frame.indicators.questBoss.enabled ) then return end

	if( UnitIsQuestBoss(frame.unitSUF) ) then
		frame.indicators.questBoss:Show()
	else
		frame.indicators.questBoss:Hide()
	end
end

function Indicators:UpdateLFDRole(frame, event)
	if( not frame.indicators.lfdRole or not frame.indicators.lfdRole.enabled ) then return end

	local tex = frame.indicators.lfdRole
	local role
	if( frame.unitType ~= "arena" ) then
		local update = unitFrameUtil(frame, "UpdateUnitFrameRoleIcon")
		if( update ) then
			updateRoleIcon(frame, "lfdRole", update, frame.unitOwner, ROLE_ICON_OPTIONS)
			return
		end
		role = secretToNil(UnitGroupRolesAssigned(frame.unitOwner))
	else
		local update = unitFrameUtil(frame, "UpdateArenaOpponentSpecDisplay")
		if( update ) then
			updateArenaRoleIcon(frame, update)
			return
		end
		local specID = GetArenaOpponentSpec(frame.unitID)
		role = specID and select(5, GetSpecializationInfoByID(specID))
	end

	tex:SetAlpha(1)
	tex:SetTexture("Interface\\LFGFrame\\UI-LFG-ICON-PORTRAITROLES")
	if( role == "TANK" ) then
		frame.indicators.lfdRole:SetTexCoord(0, 19/64, 22/64, 41/64)
		frame.indicators.lfdRole:Show()
	elseif( role == "HEALER" ) then
		frame.indicators.lfdRole:SetTexCoord(20/64, 39/64, 1/64, 20/64)
		frame.indicators.lfdRole:Show()
	elseif( role == "DAMAGER" ) then
		frame.indicators.lfdRole:SetTexCoord(20/64, 39/64, 22/64, 41/64)
		frame.indicators.lfdRole:Show()
	else
		frame.indicators.lfdRole:Hide()
	end
end

function Indicators:UpdateRole(frame, event)
	if( not frame.indicators.role or not frame.indicators.role.enabled ) then return end

	local update = unitFrameUtil(frame, "UpdateUnitFrameRoleIcon")
	if( update ) then
		updateRoleIcon(frame, "role", update, frame.unitSUF, RAID_ROLE_OPTIONS)
		return
	end

	frame.indicators.role:SetAlpha(1)
	if( not secretToNil(UnitInRaid(frame.unitSUF)) and not UnitInParty(frame.unitSUF) ) then
		frame.indicators.role:Hide()
	elseif( GetPartyAssignment("MAINTANK", frame.unitSUF) ) then
		frame.indicators.role:SetTexture("Interface\\GroupFrame\\UI-Group-MainTankIcon")
		frame.indicators.role:Show()
	elseif( GetPartyAssignment("MAINASSIST", frame.unitSUF) ) then
		frame.indicators.role:SetTexture("Interface\\GroupFrame\\UI-Group-MainAssistIcon")
		frame.indicators.role:Show()
	else
		frame.indicators.role:Hide()
	end
end

function Indicators:UpdateLeader(frame)
	if( not frame.indicators.leader or not frame.indicators.leader.enabled ) then return end

	if( secretToNil(UnitIsGroupLeader(frame.unitSUF)) or (frame.unitSUF == "target" and secretToNil(UnitLeadsAnyGroup(frame.unitSUF))) ) then
		if( HasLFGRestrictions() ) then
			frame.indicators.leader:SetTexture("Interface\\LFGFrame\\UI-LFG-ICON-PORTRAITROLES")
			frame.indicators.leader:SetTexCoord(0, 0.296875, 0.015625, 0.3125)
		else
			frame.indicators.leader:SetTexture("Interface\\GroupFrame\\UI-Group-LeaderIcon")
			frame.indicators.leader:SetTexCoord(0, 1, 0, 1)
		end

		frame.indicators.leader:Show()

	elseif( secretToNil(UnitIsGroupAssistant(frame.unitSUF)) or ( secretToNil(UnitInRaid(frame.unitSUF)) and IsEveryoneAssistant() ) ) then
		frame.indicators.leader:SetTexture("Interface\\GroupFrame\\UI-Group-AssistantIcon")
		frame.indicators.leader:SetTexCoord(0, 1, 0, 1)
		frame.indicators.leader:Show()
	else
		frame.indicators.leader:Hide()
	end
end

function Indicators:GroupRosterUpdate(frame)
	self:UpdateMasterLoot(frame)
	self:UpdateRole(frame)
	self:UpdateLFDRole(frame)
	self:UpdateLeader(frame)
end

function Indicators:UpdatePVPFlag(frame)
	if( not frame.indicators.pvp or not frame.indicators.pvp.enabled ) then return end

	local pvp = frame.indicators.pvp
	local update = unitFrameUtil(frame, "UpdateUnitPvPIndicator")
	if( update ) then
		if( not frame.indicators.pvpPrestige ) then
			local prestige = frame.indicators:CreateTexture(nil, "OVERLAY")
			prestige:SetAllPoints(pvp)
			prestige:SetTexCoord(0, 1, 0, 1)
			frame.indicators.pvpPrestige = prestige
			frame.indicators.pvpElements = { pvpIcon = pvp, prestigePortrait = prestige }
		end
		if( not pcall(update, frame.indicators.pvpElements, frame.unitSUF, nil, PVP_TEXTURES) ) then
			pvp:Hide()
			frame.indicators.pvpPrestige:Hide()
		end
		return
	end

	if( frame.indicators.pvpPrestige ) then frame.indicators.pvpPrestige:Hide() end
	local faction = UnitFactionGroup(frame.unitSUF)
	if( UnitIsPVPFreeForAll(frame.unitSUF) ) then
		frame.indicators.pvp:SetTexture("Interface\\TargetingFrame\\UI-PVP-FFA")
		frame.indicators.pvp:SetTexCoord(0,1,0,1)
		frame.indicators.pvp:Show()
	elseif( faction and faction ~= "Neutral" and secretToNil(UnitIsPVP(frame.unitSUF)) ) then
		frame.indicators.pvp:SetTexture(string.format("Interface\\TargetingFrame\\UI-PVP-%s", faction))
		frame.indicators.pvp:SetTexCoord(0,1,0,1)
		frame.indicators.pvp:Show()
	else
		frame.indicators.pvp:Hide()
	end
end

function Indicators:UpdatePetBattle(frame)
	if( UnitIsWildBattlePet(frame.unitSUF) or UnitIsBattlePetCompanion(frame.unitSUF) ) then
		local petType = UnitBattlePetType(frame.unitSUF)
		frame.indicators.petBattle:SetTexture(string.format("Interface\\TargetingFrame\\PetBadge-%s", PET_TYPE_SUFFIX[petType]))
		frame.indicators.petBattle:Show()
	else
		frame.indicators.petBattle:Hide()
	end
end

-- Hunter pet happiness on Forever, one atlas per mood
local HAPPINESS_ATLAS = {[1] = "UI-PetMad", [2] = "UI-PetNeutral", [3] = "UI-PetHappiness"}
function Indicators:UpdateHappiness(frame)
	if( not frame.indicators.happiness or not frame.indicators.happiness.enabled ) then return end

	-- Both APIs ignore the unit argument, the placeholder env keys its fakes on it
	local happiness = C_PetInfo.GetPetHappiness(frame.unitSUF)
	local _, isHunterPet = HasPetUI(frame.unitSUF)
	local atlas = isHunterPet and HAPPINESS_ATLAS[happiness]
	if( atlas ) then
		frame.indicators.happiness:SetAtlas(atlas)
		frame.indicators.happiness:Show()
	else
		frame.indicators.happiness:Hide()
	end
end

-- Non-player units do not give events when they enter or leave combat, so polling is necessary
-- Shared ticker, one timer iterates all registered frames
local combatMonitorFrames = {}
local combatTicker = nil

local function sharedCombatCheck()
	for frame in pairs(combatMonitorFrames) do
		if frame:IsVisible() and frame.indicators and frame.indicators.status then
			if UnitAffectingCombat(frame.unitSUF) then
				frame.indicators.status:Show()
			else
				frame.indicators.status:Hide()
			end
		end
	end
end

local function ensureCombatTicker()
	if not combatTicker then
		local rate = ShadowUF.Performance:GetRate("combatIndicator")
		combatTicker = C_Timer.NewTicker(rate, sharedCombatCheck)
	end
end

local function stopCombatTicker()
	if combatTicker and not next(combatMonitorFrames) then
		combatTicker:Cancel()
		combatTicker = nil
	end
end

local function registerCombatMonitor(frame)
	combatMonitorFrames[frame] = true
	ensureCombatTicker()
end

local function unregisterCombatMonitor(frame)
	combatMonitorFrames[frame] = nil
	stopCombatTicker()
end

ShadowUF.Performance:RegisterCallback("combatIndicator", function(newRate)
	if combatTicker then
		combatTicker:Cancel()
		combatTicker = C_Timer.NewTicker(newRate, sharedCombatCheck)
	end
end)

-- It looks like the combat check for players is a bit buggy when they are in a vehicle, so swap it to also check polling
function Indicators:CheckVehicle(frame)
	if frame.inVehicle then
		registerCombatMonitor(frame)
	else
		unregisterCombatMonitor(frame)
	end
end

function Indicators:UpdateStatus(frame)
	if( not frame.indicators.status or not frame.indicators.status.enabled ) then return end

	if( UnitAffectingCombat(frame.unitOwner) ) then
		frame.indicators.status:SetTexCoord(0.50, 1.0, 0.0, 0.49)
		frame.indicators.status:Show()
	elseif( frame.unitRealType == "player" and IsResting() ) then
		frame.indicators.status:SetTexCoord(0.0, 0.50, 0.0, 0.421875)
		frame.indicators.status:Show()
	else
		frame.indicators.status:Hide()
	end
end

local FADEOUT_TIME = 6
function Indicators:UpdateReadyCheck(frame, event)
	if( not frame.indicators.ready or not frame.indicators.ready.enabled ) then return end

	-- We're done, and should fade it out if it's shown
	if( event == "READY_CHECK_FINISHED" ) then
		if( not frame.indicators.ready:IsShown() ) then return end

		-- Create the central timer frame if ones not already made
		if( not self.fadeTimer ) then
			self.fadeTimer = CreateFrame("Frame", nil)
			self.fadeTimer.fadeList = {}
			self.fadeTimer:Hide()
			self.fadeTimer:SetScript("OnUpdate", function(f, elapsed)
				local hasTimer
				for fadeFrame, timeLeft in pairs(f.fadeList) do
					hasTimer = true

					f.fadeList[fadeFrame] = timeLeft - elapsed

					if( f.fadeList[fadeFrame] <= 0 ) then
						f.fadeList[fadeFrame] = nil
						fadeFrame:Hide()
					else
						fadeFrame:SetAlpha(f.fadeList[fadeFrame] / FADEOUT_TIME)
					end
				end

				if( not hasTimer ) then f:Hide() end
			end)
		end

		-- Start the timer
		self.fadeTimer.fadeList[frame.indicators.ready] = FADEOUT_TIME
		self.fadeTimer:Show()

		-- Player never responded so they are AFK
		if( frame.indicators.ready.status == "waiting" ) then
			frame.indicators.ready:SetAtlas(READY_CHECK_NOT_READY_TEXTURE, TextureKitConstants.IgnoreAtlasSize)
		end
		return
	end

	-- Have a state change in ready status
	local status = GetReadyCheckStatus(frame.unitSUF)
	if( not status ) then
		frame.indicators.ready.status = nil
		frame.indicators.ready:Hide()
		return
	end

	if( status == "ready" ) then
		frame.indicators.ready:SetAtlas(READY_CHECK_READY_TEXTURE, TextureKitConstants.IgnoreAtlasSize)
	elseif( status == "notready" ) then
		frame.indicators.ready:SetAtlas(READY_CHECK_NOT_READY_TEXTURE, TextureKitConstants.IgnoreAtlasSize)
	elseif( status == "waiting" ) then
		frame.indicators.ready:SetAtlas(READY_CHECK_WAITING_TEXTURE, TextureKitConstants.IgnoreAtlasSize)
	end

	frame.indicators:SetScript("OnUpdate", nil)
	frame.indicators.ready.status = status
	frame.indicators.ready:SetAlpha(1.0)
	frame.indicators.ready:Show()
end

function Indicators:UpdateFlags(frame)
	self:UpdateLeader(frame)
	self:UpdatePVPFlag(frame)
end

function Indicators:OnEnable(frame)
	-- Forces the indicators to be above the bars/portraits/heal prediction bars, etc
	if( not frame.indicators ) then
		frame.indicators = CreateFrame("Frame", nil, frame)
		frame.indicators:SetFrameLevel(frame.topFrameLevel + 6)
	end

	-- Now lets enable all the indicators
	local config = ShadowUF.db.profile.units[frame.unitType]
	if( config.indicators.status and config.indicators.status.enabled ) then
		frame:RegisterUpdateFunc(self, "UpdateStatus")
		frame.indicators.status = frame.indicators.status or frame.indicators:CreateTexture(nil, "OVERLAY")
		frame.indicators.status:SetTexture("Interface\\CharacterFrame\\UI-StateIcon")

		if( frame.unitType == "player" ) then
			frame:RegisterUpdateFunc(self, "CheckVehicle")
			frame:RegisterNormalEvent("PLAYER_REGEN_ENABLED", self, "UpdateStatus")
			frame:RegisterNormalEvent("PLAYER_REGEN_DISABLED", self, "UpdateStatus")
			frame:RegisterNormalEvent("PLAYER_UPDATE_RESTING", self, "UpdateStatus")
			frame:RegisterNormalEvent("UPDATE_FACTION", self, "UpdateStatus")
		else
			frame.indicators.status:SetTexCoord(0.50, 1.0, 0.0, 0.49)
			registerCombatMonitor(frame)
		end
	elseif( frame.indicators.status ) then
		unregisterCombatMonitor(frame)
	end

	if( config.indicators.arenaSpec and config.indicators.arenaSpec.enabled ) then
		frame:RegisterNormalEvent("ARENA_OPPONENT_UPDATE", self, "UpdateArenaSpec")
		frame:RegisterUpdateFunc(self, "UpdateArenaSpec")
        frame.indicators.arenaSpec = frame.indicators.arenaSpec or frame.indicators:CreateTexture(nil, "OVERLAY")
	end

	if( config.indicators.phase and config.indicators.phase.enabled ) then
		-- Player phase changes do not generate a phase change event. This seems to be the best
		-- TODO: what event does fire here? frame:RegisterNormalEvent("UPDATE_WORLD_STATES", self, "UpdatePhase")
        frame:RegisterUpdateFunc(self, "UpdatePhase")
        frame.indicators.phase = frame.indicators.phase or frame.indicators:CreateTexture(nil, "OVERLAY")
    end

	if( config.indicators.resurrect and config.indicators.resurrect.enabled ) then
	    frame:RegisterNormalEvent("INCOMING_RESURRECT_CHANGED", self, "UpdateResurrect")
	    frame:RegisterNormalEvent("UNIT_OTHER_PARTY_CHANGED", self, "UpdateResurrect")
	    frame:RegisterUpdateFunc(self, "UpdateResurrect")

	    frame.indicators.resurrect = frame.indicators.resurrect or frame.indicators:CreateTexture(nil, "OVERLAY")
	    frame.indicators.resurrect:SetTexture("Interface\\RaidFrame\\Raid-Icon-Rez")
	end

	if( config.indicators.sumPending and config.indicators.sumPending.enabled ) then
		frame:RegisterNormalEvent("INCOMING_SUMMON_CHANGED", self, "SummonPending")
		frame:RegisterUpdateFunc(self, "SummonPending")

		frame.indicators.sumPending = frame.indicators.sumPending or frame.indicators:CreateTexture(nil, "OVERLAY")
	end

	if( config.indicators.pvp and config.indicators.pvp.enabled ) then
		frame:RegisterUnitEvent("UNIT_FACTION", self, "UpdatePVPFlag")
		frame:RegisterUpdateFunc(self, "UpdatePVPFlag")

		frame.indicators.pvp = frame.indicators.pvp or frame.indicators:CreateTexture(nil, "OVERLAY")
	end

	if( config.indicators.class and config.indicators.class.enabled ) then
		frame:RegisterUpdateFunc(self, "UpdateClass")
		frame.indicators.class = frame.indicators.class or frame.indicators:CreateTexture(nil, "OVERLAY")
	end

	if( config.indicators.leader and config.indicators.leader.enabled ) then
		frame:RegisterNormalEvent("PARTY_LEADER_CHANGED", self, "UpdateLeader")
		frame:RegisterUpdateFunc(self, "UpdateLeader")

		frame.indicators.leader = frame.indicators.leader or frame.indicators:CreateTexture(nil, "OVERLAY")
	end

	if( config.indicators.masterLoot and config.indicators.masterLoot.enabled ) then
		frame:RegisterNormalEvent("PARTY_LOOT_METHOD_CHANGED", self, "UpdateMasterLoot")
		frame:RegisterUpdateFunc(self, "UpdateMasterLoot")

		frame.indicators.masterLoot = frame.indicators.masterLoot or frame.indicators:CreateTexture(nil, "OVERLAY")
		frame.indicators.masterLoot:SetTexture("Interface\\GroupFrame\\UI-Group-MasterLooter")
	end

	if( config.indicators.role and config.indicators.role.enabled ) then
		frame:RegisterUpdateFunc(self, "UpdateRole")

		frame.indicators.role = frame.indicators.role or frame.indicators:CreateTexture(nil, "OVERLAY")
		frame.indicators.role:SetTexture("Interface\\GroupFrame\\UI-Group-MainAssistIcon")
	end

	if( config.indicators.raidTarget and config.indicators.raidTarget.enabled ) then
		frame:RegisterNormalEvent("RAID_TARGET_UPDATE", self, "UpdateRaidTarget")
		frame:RegisterUpdateFunc(self, "UpdateRaidTarget")

		frame.indicators.raidTarget = frame.indicators.raidTarget or frame.indicators:CreateTexture(nil, "OVERLAY")
		frame.indicators.raidTarget:SetTexture("Interface\\TargetingFrame\\UI-RaidTargetingIcons")
	end

	if( config.indicators.ready and config.indicators.ready.enabled ) then
		frame:RegisterNormalEvent("READY_CHECK", self, "UpdateReadyCheck")
		frame:RegisterNormalEvent("READY_CHECK_CONFIRM", self, "UpdateReadyCheck")
		frame:RegisterNormalEvent("READY_CHECK_FINISHED", self, "UpdateReadyCheck")
		frame:RegisterUpdateFunc(self, "UpdateReadyCheck")

		frame.indicators.ready = frame.indicators.ready or frame.indicators:CreateTexture(nil, "OVERLAY")
	end

	if( config.indicators.lfdRole and config.indicators.lfdRole.enabled ) then
		frame:RegisterNormalEvent("PLAYER_ROLES_ASSIGNED", self, "UpdateLFDRole")
		frame:RegisterUpdateFunc(self, "UpdateLFDRole")

		frame.indicators.lfdRole = frame.indicators.lfdRole or frame.indicators:CreateTexture(nil, "OVERLAY")
		frame.indicators.lfdRole:SetTexture("Interface\\LFGFrame\\UI-LFG-ICON-PORTRAITROLES")
	end

	if( config.indicators.questBoss and config.indicators.questBoss.enabled ) then
		frame:RegisterUnitEvent("UNIT_CLASSIFICATION_CHANGED", self, "UpdateQuestBoss")
		frame:RegisterUpdateFunc(self, "UpdateQuestBoss")

		frame.indicators.questBoss = frame.indicators.questBoss or frame.indicators:CreateTexture(nil, "OVERLAY")
		frame.indicators.questBoss:SetTexture("Interface\\TargetingFrame\\PortraitQuestBadge")
	end

	if( config.indicators.petBattle and config.indicators.petBattle.enabled ) then
		frame:RegisterUpdateFunc(self, "UpdatePetBattle")
		frame.indicators.petBattle = frame.indicators.petBattle or frame.indicators:CreateTexture(nil, "OVERLAY")
	end

	if( config.indicators.happiness and config.indicators.happiness.enabled and C_PetInfo and C_PetInfo.GetPetHappiness ) then
		frame:RegisterUnitEvent("UNIT_HAPPINESS", self, "UpdateHappiness")
		frame:RegisterUpdateFunc(self, "UpdateHappiness")

		frame.indicators.happiness = frame.indicators.happiness or frame.indicators:CreateTexture(nil, "OVERLAY")
	end

	if( config.indicators.dispel and config.indicators.dispel.enabled ) then
		frame:RegisterUpdateFunc(self, "UpdateDispel")
		frame:RegisterUnitEvent("UNIT_FACTION", self, "UpdateDispel")

		frame.indicators.dispel = frame.indicators.dispel or frame.indicators:CreateTexture(nil, "OVERLAY")
	elseif( frame.indicators.dispelContainer ) then
		frame.indicators.dispelContainer:SetEnabled(false)
	end

	-- As they all share the function, register it as long as one is active
	if( frame.indicators.leader or frame.indicators.masterLoot or frame.indicators.role or ( frame.unitSUF ~= "player" and frame.indicators.lfdRole ) ) then
		frame:RegisterNormalEvent("GROUP_ROSTER_UPDATE", self, "GroupRosterUpdate")
	end

	if( frame.indicators.leader or frame.indicators.pvp ) then
		frame:RegisterUnitEvent("PLAYER_FLAGS_CHANGED", self, "UpdateFlags")
	end
end

function Indicators:OnDisable(frame)
	unregisterCombatMonitor(frame)
	frame:UnregisterAll(self)

	for _, key in pairs(self.list) do
		if( frame.indicators[key] ) then
			frame.indicators[key].enabled = nil
			frame.indicators[key]:Hide()
		end
	end
	if( frame.indicators.pvpPrestige ) then frame.indicators.pvpPrestige:Hide() end

	pendingDispel[frame] = nil
	if( frame.indicators.dispelContainer ) then frame.indicators.dispelContainer:SetEnabled(false) end
	if( frame.indicators.dispel ) then hideDispelCells(frame) end
end

function Indicators:OnLayoutApplied(frame, config)
	if( frame.visibility.indicators ) then
		self:OnDisable(frame)
		self:OnEnable(frame)

		for _, key in pairs(self.list) do
			local indicator = frame.indicators[key]
			if( indicator and config.indicators[key] and config.indicators[key].enabled and config.indicators[key].size ) then
				indicator.enabled = true
				indicator:SetHeight(config.indicators[key].size)
				indicator:SetWidth(config.indicators[key].size)
				ShadowUF.Layout:AnchorFrame(frame, indicator, config.indicators[key])
			elseif( indicator ) then
				indicator.enabled = nil
				indicator:Hide()
			end
		end

		local dispelConfig = config.indicators.dispel
		if( frame.indicators.dispel and dispelConfig and dispelConfig.enabled and dispelConfig.size ) then
			layoutDispelCells(frame, dispelConfig)
		end

		-- Disable the polling
		if( config.indicators.status and not config.indicators.status.enabled and frame.indicators.status ) then
			unregisterCombatMonitor(frame)
		end
	end
end
