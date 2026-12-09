local GetSpellName = C_Spell.GetSpellName

local Tags = {afkStatus = {}, offlineStatus = {}, customEvents = {}, powerMap = {}, moduleKey = "tags"}
local tagPool, functionPool, temp, regFontStrings, powerMap = {}, {}, {}, {}, Tags.powerMap
local L = ShadowUF.L

ShadowUF.Tags = Tags

-- Map the numeric index to the string
local numerics = {}
for id, color in pairs(PowerBarColor) do
	if( type(id) == "number" ) then
		numerics[color] = id
	end
end

for id, color in pairs(PowerBarColor) do
	if( type(id) == "string" and numerics[color] ) then
		powerMap[numerics[color]] = id
		powerMap[id] = true
	end
end

-- Avoid having to do string.match on every event
local powerFilters = {["SUF_POWERTYPE:CURRENT"] = "CURRENT"}
for powerType in pairs(PowerBarColor) do
	if( type(powerType) == "string" ) then
		powerFilters["SUF_POWERTYPE:" .. powerType] = powerType
	end
end

-- Register the associated events with all the tags
function Tags:RegisterEvents(parent, fontString, tags)
	local hasPowerFilters;
	-- Strip parantheses and anything inside them
	for tag in string.gmatch(tags, "%[(.-)%]") do
		-- The reason the original %b() match won't work, with [( ()group())] (or any sort of tag with ( or )
		-- was breaking the logic and stripping the entire tag, this is a quick fix to stop that.
		local tagKey = select(2, string.match(tag, "(%b())([%w%p]+)(%b())"))
		if( not tagKey ) then tagKey = select(2, string.match(tag, "(%b())([%w%p]+)")) end
		if( not tagKey ) then tagKey = string.match(tag, "([%w%p]+)(%b())") end

		tag = tagKey or tag

		local tagEvents = Tags.defaultEvents[tag] or ShadowUF.db.profile.tags[tag] and ShadowUF.db.profile.tags[tag].events
		if( tagEvents ) then
			for event in string.gmatch(tagEvents, "%S+") do
				-- Power filter event, store it instead
				if( powerFilters[event] ) then
					fontString.powerFilters = fontString.powerFilters or {}
					fontString.powerFilters[powerFilters[event]] = true

					if( powerFilters[event] == "CURRENT" ) then
						if( not hasPowerFilters ) then
							parent:RegisterUnitEvent("UNIT_DISPLAYPOWER", self, "UpdatePowerType")
							parent:RegisterUpdateFunc(self, "UpdatePowerType")
						end

						hasPowerFilters = true
					end

				-- Custom event registered by another module
				elseif( self.customEvents[event] ) then
					self.customEvents[event]:EnableTag(parent, fontString)
					fontString[event] = true
				-- Unit event
				elseif( Tags.eventType[event] ~= "unitless" or ShadowUF.Units.unitEvents[event] ) then
					local success, err = pcall(parent.RegisterUnitEvent, parent, event, fontString, "UpdateTags")
					if not success then
						-- switch the tag back
						ShadowUF.Units.unitEvents[event] = false
						Tags.eventType[event] = "unitless"

						parent:RegisterNormalEvent(event, fontString, "UpdateTags")
					end
				-- Everything else
				else
					parent:RegisterNormalEvent(event, fontString, "UpdateTags")
				end

				-- register UNIT_MANA event since its the only event that fires after repopping at a spirit healer
				if event == "UNIT_POWER_UPDATE" or event == "UNIT_POWER_FREQUENT" then
					parent:RegisterUnitEvent("UNIT_MANA", fontString, "UpdateTags")

					if ( parent.unitSUF == "player" ) then
						parent:RegisterNormalEvent("PLAYER_UNGHOST", fontString, "UpdateTags")
					end
				end
			end
		end
	end
end

-- Update the cached power type
function Tags:UpdatePowerType(frame)
	if( not frame.unitSUF or not UnitExists(frame.unitSUF) ) then return end
	local powerID, powerType = UnitPowerType(frame.unitSUF)
	if( not powerMap[powerType] ) then powerType = powerMap[powerID] or "ENERGY" end

	for _, fontString in pairs(frame.fontStrings) do
		-- Only power-filtered fontstrings read the cached powerType, the rest already render through their own event and update func registrations
		if( fontString.UpdateTags and fontString.powerFilters ) then
			fontString.powerType = powerType
			fontString:UpdateTags()
		end
	end
end

-- This pretty much means a tag was updated in some way (or deleted) so we have to do a full update to get the new values shown
function Tags:Reload()
	-- Kill cached functions, ugly I know but it ensures its fully updated with the new data
	table.wipe(functionPool)
	table.wipe(ShadowUF.tagFunc)
	table.wipe(tagPool)

	-- Now update frames
	for fontString, tags in pairs(regFontStrings) do
		self:Register(fontString.parent, fontString, tags)
		fontString.parent:RegisterUpdateFunc(fontString, "UpdateTags")
		fontString:UpdateTags()
	end
end

-- This is for bars that can be shown or hidden often, like druid power
function Tags:FastRegister(frame, parent)
	if( not frame.fontStrings ) then return end

	for _, fontString in pairs(frame.fontStrings) do
		-- Re-register anything that was already registered and is part of the parent
		if( regFontStrings[fontString] and ( not parent or fontString.parentBar == parent ) ) then
			fontString.UpdateTags = tagPool[regFontStrings[fontString]]
			fontString.tickValues = nil
			fontString:Show()
		end
	end
end

function Tags:FastUnregister(frame, parent)
	if( not frame.fontStrings ) then return end

	for _, fontString in pairs(frame.fontStrings) do
		-- Redirect the updates to not do anything and hide it
		if( regFontStrings[fontString] and ( not parent or fontString.parentBar == parent ) ) then
			fontString.UpdateTags = ShadowUF.noop
			fontString.tickValues = nil
			fontString:Hide()
		end
	end
end


-- Register a font string with the tag system
local powerEvents = {["UNIT_POWER_UPDATE"] = true, ["UNIT_POWER_FREQUENT"] = true, ["UNIT_MAXPOWER"] = true}
local frequencyCache, tickOnlyCache = {}, {}

-- A pass is one synchronous run of tag functions, a whole monitor tick or a single font string update, and what it holds is rebuilt at the next one
local tickPass, updatePass, directPass = {groupTargets = {}}, {groupTargets = {}}, {groupTargets = {}}

-- A secret GUID cannot key a table, on restricted maps that is the target of every member aiming at an NPC or an enemy
function Tags:GroupTargetCounts(pass)
	if( not pass ) then
		pass = directPass
		pass.targetsCounted = nil
	end

	local counts = pass.groupTargets
	if( pass.targetsCounted ) then return counts end
	pass.targetsCounted = true
	table.wipe(counts)

	local members = GetNumGroupMembers()
	local inRaid = IsInRaid()
	for i=1, members do
		local member = inRaid and ShadowUF.raidUnits[i] or i == members and "player" or ShadowUF.partyUnits[i]
		local guid = UnitGUID(ShadowUF.unitTarget[member])
		if( not issecretvalue(guid) and guid ) then
			counts[guid] = (counts[guid] or 0) + 1
		end
	end

	return counts
end

-- There's no way to tell if a secret string is empty, WrapString only puts the affixes on when there's something between them
local function addAffixes(str, pre, ap)
	if( issecretvalue(str) and type(str) == "string" ) then
		return C_StringUtil.WrapString(str, pre, ap)
	end

	return (pre or "") .. str .. (ap or "")
end

local function createTagFunction(tags, resetCache)
	if( tagPool[tags] and not resetCache ) then
		return tagPool[tags], frequencyCache[tags]
	end

	-- Using .- prevents supporting tags such as [foo ([)]. Supporting that and having a single pattern
	local formattedText = string.gsub(string.gsub(tags, "%%", "%%%%"), "[[].-[]]", "%%s")
	formattedText = string.gsub(formattedText, "|", "||")
	formattedText = string.gsub(formattedText, "||c", "|c")
	formattedText = string.gsub(formattedText, "||r", "|r")

	local args = {}
	local lowestFrequency = 9999
	local tickOnly

	for tag in string.gmatch(tags, "%[(.-)%]") do
		-- Tags that use pre or appends "foo(|)" etc need special matching, which is what this will handle
		local pooledFunc = not resetCache and functionPool[tag]
		local cachedFunc = pooledFunc or ShadowUF.tagFunc[tag]
		if( not cachedFunc ) then
			local hasPre, hasAp = true, true
			local tagKey = select(2, string.match(tag, "(%b())([%w%p]+)(%b())"))
			if( not tagKey ) then hasPre, hasAp = true, false tagKey = select(2, string.match(tag, "(%b())([%w%p]+)")) end
			if( not tagKey ) then hasPre, hasAp = false, true tagKey = string.match(tag, "([%w%p]+)(%b())") end

			frequencyCache[tag] = tagKey and (Tags.defaultFrequents[tagKey] or ShadowUF.db.profile.tags[tagKey] and ShadowUF.db.profile.tags[tagKey].frequency)
			tickOnlyCache[tag] = tagKey and Tags.tickOnly[tagKey]

			local tagFunc = tagKey and ShadowUF.tagFunc[tagKey]
			if( tagFunc ) then
				local startOff, endOff = string.find(tag, tagKey)
				local pre = hasPre and string.sub(tag, 2, startOff - 2)
				local ap = hasAp and string.sub(tag, endOff + 2, -2)

				if( pre and ap ) then
					cachedFunc = function(...)
						local str = tagFunc(...)
						if( str ) then return addAffixes(str, pre, ap) end
					end
				elseif( pre ) then
					cachedFunc = function(...)
						local str = tagFunc(...)
						if( str ) then return addAffixes(str, pre) end
					end
				elseif( ap ) then
					cachedFunc = function(...)
						local str = tagFunc(...)
						if( str ) then return addAffixes(str, nil, ap) end
					end
				end

				functionPool[tag] = cachedFunc
			end
		-- The pool is keyed by the tag with its affixes, what the bare tag resolves is cached when the wrapper is built
		elseif( not pooledFunc ) then
			frequencyCache[tag] = Tags.defaultFrequents[tag] or ShadowUF.db.profile.tags[tag] and ShadowUF.db.profile.tags[tag].frequency
			tickOnlyCache[tag] = Tags.tickOnly[tag]
		end


		-- Figure out the lowest frequency rate we update at
		if( frequencyCache[tag] ) then
			lowestFrequency = math.min(lowestFrequency, frequencyCache[tag])
		end

		-- It's an invalid tag, simply return the tag itself wrapped in brackets
		if( not cachedFunc ) then
			functionPool[tag] = functionPool[tag] or function() return string.format("[%s-error]", tag) end
			cachedFunc = functionPool[tag]
		end

		table.insert(args, cachedFunc)

		if( tickOnlyCache[tag] ) then
			tickOnly = tickOnly or {}
			tickOnly[#(args)] = true
		end
	end

	frequencyCache[tags] = lowestFrequency < 9999 and lowestFrequency or nil
	tagPool[tags] = function(fontString, frame, event, unit, powerType, pass)
		-- we can only run on frames with units set
		if not fontString.parent.unitSUF or (not fontString.parent.configMode and not UnitExists(fontString.parent.unitSUF)) then
			return
		end

		if( event and powerType and fontString.powerFilters and powerEvents[event] ) then
			if( not fontString.powerFilters[powerType] and ( not fontString.powerFilters.CURRENT or fontString.powerType ~= powerType ) ) then
				return
			end
		end

		-- An event payload can land in the pass slot, only the monitor's own table counts as a shared pass
		if( pass ~= tickPass ) then
			pass = updatePass
			pass.targetsCounted = nil
		end

		local held = tickOnly and event and fontString.tickValues
		for id = 1, #args do
			if( held and tickOnly[id] ) then
				temp[id] = held[id]
			else
				local ok, result = pcall(args[id], fontString.parent.unitSUF, fontString.parent.unitOwner, fontString, pass)
				temp[id] = (ok and result) or ""
			end
		end

		if( tickOnly and not held ) then
			held = fontString.tickValues or {}
			fontString.tickValues = held
			for id in pairs(tickOnly) do
				held[id] = temp[id]
			end
		end

		fontString:SetFormattedText(formattedText, unpack(temp))
	end

	return tagPool[tags], frequencyCache[tags]
end

-- Shared tier-based tag monitor: 3 buckets instead of per-fontstring tickers
local tierBuckets = {
	fast   = {fontStrings = {}, ticker = nil},  -- <= 0.25s
	normal = {fontStrings = {}, ticker = nil},  -- <= 0.50s
	slow   = {fontStrings = {}, ticker = nil},  -- > 0.50s
}

local tierRateKeys = {
	fast   = "tagMonitorFast",
	normal = "tagMonitorNormal",
	slow   = "tagMonitorSlow",
}

local function getFrequencyTier(frequency)
	if frequency <= 0.25 then return "fast"
	elseif frequency <= 0.50 then return "normal"
	else return "slow"
	end
end

local function tierTick(bucket)
	tickPass.targetsCounted = nil
	for fontString in pairs(bucket.fontStrings) do
		if fontString.parent and fontString.parent:IsVisible() and fontString.UpdateTags then
			fontString:UpdateTags(nil, nil, nil, nil, tickPass)
		end
	end
end

local function ensureTierTicker(tierName)
	local bucket = tierBuckets[tierName]
	if not bucket.ticker and next(bucket.fontStrings) then
		local rate = ShadowUF.Performance:GetRate(tierRateKeys[tierName])
		bucket.ticker = C_Timer.NewTicker(rate, function() tierTick(bucket) end)
	end
end

local function stopTierTicker(tierName)
	local bucket = tierBuckets[tierName]
	if bucket.ticker and not next(bucket.fontStrings) then
		bucket.ticker:Cancel()
		bucket.ticker = nil
	end
end

local function createMonitorTimer(fontString, frequency)
	-- Remove from previous tier if any
	if fontString.monitorTier then
		local oldTier = fontString.monitorTier
		tierBuckets[oldTier].fontStrings[fontString] = nil
		stopTierTicker(oldTier)
	end

	local tierName = getFrequencyTier(frequency)
	fontString.monitorTier = tierName
	tierBuckets[tierName].fontStrings[fontString] = true
	ensureTierTicker(tierName)
end

local function cancelMonitorTimer(fontString)
	if fontString.monitorTier then
		local tierName = fontString.monitorTier
		tierBuckets[tierName].fontStrings[fontString] = nil
		fontString.monitorTier = nil
		stopTierTicker(tierName)
	end
end

-- Rebuild tier tickers when rates change via Performance UI
for tierName, rateKey in pairs(tierRateKeys) do
	ShadowUF.Performance:RegisterCallback(rateKey, function(newRate)
		local bucket = tierBuckets[tierName]
		if bucket.ticker then
			bucket.ticker:Cancel()
			bucket.ticker = C_Timer.NewTicker(newRate, function() tierTick(bucket) end)
		end
	end)
end

function Tags:Register(parent, fontString, tags, resetCache)
	-- Unregister the font string first if we did register it already
	if( fontString.UpdateTags ) then
		self:Unregister(fontString)
	end

	fontString.parent = parent
	fontString.tickValues = nil
	regFontStrings[fontString] = tags

	-- And give other frames an easy way to force an update
	local frequency
	fontString.UpdateTags, frequency = createTagFunction(tags, resetCache)

	if( frequency ) then
		createMonitorTimer(fontString, frequency)
	elseif( fontString.monitorTier ) then
		cancelMonitorTimer(fontString)
	end

	-- Register any needed event
	self:RegisterEvents(parent, fontString, tags)
end

function Tags:Unregister(fontString)
	regFontStrings[fontString] = nil

	-- Unregister it as using HC
	for key, module in pairs(self.customEvents) do
		if( fontString[key] ) then
			fontString[key] = nil
			module:DisableTag(fontString.parent, fontString)
		end
	end

	-- Kill any tag data
	cancelMonitorTimer(fontString)
	fontString.parent:UnregisterAll(fontString)
	fontString.powerFilters = nil
	fontString.tickValues = nil
	fontString.UpdateTags = nil
	fontString:SetText("")

	-- See if we need to unregister events
	local parent = fontString.parent
	local hasPowerFilter
	for _, f in pairs(parent.fontStrings) do
		if( f.powerFilters and f.powerFilters.CURRENT ) then
			hasPowerFilter = true
			break
		end
	end

	if( not hasPowerFilter ) then
		parent:UnregisterSingleEvent("UNIT_DISPLAYPOWER", self)
		parent:UnregisterUpdateFunc(self, "UpdatePowerType")
	end
end

-- Helper functions for tags, the reason I store it in ShadowUF is it's easier to type ShadowUF than ShadowUF.modules.Tags, and simpler for users who want to implement it.
function ShadowUF:Hex(r, g, b)
	if( type(r) == "table" ) then
		if( r.GenerateHexColorMarkup ) then
			return r:GenerateHexColorMarkup()
		end
		if( r.r ) then
			r, g, b = r.r, r.g, r.b
		else
			r, g, b = unpack(r)
		end
	end

	if r == nil then return "|cffffffff" end

	if( issecretvalue(r) or issecretvalue(g) or issecretvalue(b) ) then
		local color = CreateColor(r, g, b, 1)
		return color:GenerateHexColorMarkup()
	end

	return string.format("|cff%02x%02x%02x", r * 255, g * 255, b * 255)
end

-- Korean and Chinese clients count in ten thousands, with no options AbbreviateNumbers uses the game's own units for them
local locale = GetLocale()
local westernUnits = locale ~= "koKR" and locale ~= "zhCN" and locale ~= "zhTW"

-- AbbreviateNumbers gives floor(number / significandDivisor) / fractionDivisor with the abbreviation after it
-- abbreviationIsGlobal defaults to true, which reads the abbreviation as a global string name
local largeNumberOptions = westernUnits and {config = CreateAbbreviateConfig({
	{breakpoint = 100000000, abbreviation = "m", significandDivisor = 1000000, fractionDivisor = 1, abbreviationIsGlobal = false},
	{breakpoint = 1000000, abbreviation = "m", significandDivisor = 10000, fractionDivisor = 100, abbreviationIsGlobal = false},
	{breakpoint = 10000, abbreviation = "k", significandDivisor = 100, fractionDivisor = 10, abbreviationIsGlobal = false},
})} or nil

function ShadowUF:FormatLargeNumber(number)
	if( type(number) ~= "number" ) then return number end

	return AbbreviateNumbers(number, largeNumberOptions)
end

-- The Asian side reuses the game's own breakpoints and unit strings, it only drops the ones under a million
local smartNumberOptions = {config = CreateAbbreviateConfig(westernUnits and {
	{breakpoint = 100000000, abbreviation = "m", significandDivisor = 1000000, fractionDivisor = 1, abbreviationIsGlobal = false},
	{breakpoint = 1000000, abbreviation = "m", significandDivisor = 10000, fractionDivisor = 100, abbreviationIsGlobal = false},
} or {
	{breakpoint = 1000000000, abbreviation = "SECOND_NUMBER_CAP_NO_SPACE", significandDivisor = 100000000, fractionDivisor = 1},
	{breakpoint = 100000000, abbreviation = "SECOND_NUMBER_CAP_NO_SPACE", significandDivisor = 10000000, fractionDivisor = 10},
	{breakpoint = 1000000, abbreviation = "FIRST_NUMBER_CAP_NO_SPACE", significandDivisor = 10000, fractionDivisor = 1},
})}

function ShadowUF:SmartFormatNumber(number)
	if( type(number) ~= "number" ) then return number end

	return AbbreviateNumbers(number, smartNumberOptions)
end

-- The digits sit in the link data where they're never drawn, the link still needs a text or the client prints its raw markup
function ShadowUF:HideWhenZero(number, text)
	return C_StringUtil.WrapString(C_StringUtil.TruncateWhenZero(number), "|H", "|h" .. text .. "|h")
end

-- At zero both wraps vanish and the fallback is all that's left, otherwise the fallback lands in the link data and the signed number is the text
function ShadowUF:NumberOrFallback(number, sign, fallback)
	local digits = C_StringUtil.TruncateWhenZero(number)
	return C_StringUtil.WrapString(digits, "|H") .. (fallback or "") .. C_StringUtil.WrapString(digits, "|h" .. sign, "|h")
end

-- Same idea with a formatted text, the second batch of digits needs its own link and the sign is there so the first one has a text
function ShadowUF:TextOrFallback(number, sign, text, fallback)
	local digits = C_StringUtil.TruncateWhenZero(number)
	return C_StringUtil.WrapString(digits, "|H") .. (fallback or "") .. C_StringUtil.WrapString(digits, "|h" .. sign .. "|h|H", "|h" .. text .. "|h")
end

-- UnitClass returns secrets when the unit's identity is secret (target/focus/boss in combat)
-- Comparing or table-indexing those errors, class-driven logic treats them as unknown
function ShadowUF.UnitClassToken(unit)
	local class = select(2, UnitClass(unit))
	if( issecretvalue and issecretvalue(class) ) then return nil end
	return class
end

-- Compound tokens inherit secrecy from every unit in the chain, so targettarget on a boss is secret even when the ToT is a groupmate
-- A secret token can't index the profile palette, C_ClassColor takes it but answers with the Blizzard colors
function ShadowUF:GetClassColor(unit)
	if( not UnitIsPlayer(unit) ) then
		return nil
	end

	local class = select(2, UnitClass(unit))
	if( not issecretvalue(class) ) then
		return class and ShadowUF:Hex(ShadowUF.db.profile.classColors[class])
	end

	local classColor = C_ClassColor.GetClassColor(class)
	if( not classColor ) then
		return nil
	end

	return ShadowUF:Hex(classColor)
end

function ShadowUF:FormatShortTime(seconds)
	if( type(seconds) ~= "number" ) then return seconds end
	if( issecretvalue(seconds) ) then return "" end

	if( seconds >= 3600 ) then
		return string.format("%dh", seconds / 3600)
	elseif( seconds >= 60 ) then
		return string.format("%dm", seconds / 60)
	end
	return string.format("%ds", seconds)
end

-- Name abbreviation
local function abbreviateName(text)
	return (string.utf8sub or string.sub)(text, 1, 1) .. "."
end

Tags.abbrevCache = setmetatable({}, {
	__index = function(tbl, val)
		val = string.gsub(val, "([^%s]+) ", abbreviateName)
		rawset(tbl, val, val)
		return val
end})

-- Forever has no realms, UnitName returns the surname second
-- The tags call UnitName themselves so the config mode placeholders keep their fake names, this only shapes the result
function Tags.Surname(surname)
	if( not RegionalUniqueNamesEnabled or not RegionalUniqueNamesEnabled() ) then return nil end
	if( issecretvalue(surname) ) then return surname end
	return surname ~= "" and surname or nil
end

-- Going to have to start using an env wrapper for tags I think
local Druid = {}
Druid.CatForm = GetSpellName(768)
Druid.MoonkinForm = GetSpellName(24858)
Druid.TravelForm = GetSpellName(783)
Druid.BearForm = GetSpellName(5487)
Druid.DireBearForm = GetSpellName(9634)
Druid.TreeForm = GetSpellName(33891)
Druid.AquaticForm = GetSpellName(1066)
Druid.SwiftFlightForm = GetSpellName(40120)
Druid.FlightForm = GetSpellName(33943)
-- Shapeshift form IDs (DRUID_*_FORM constants, Blizzard_FrameXMLBase/Constants.lua)
-- GetShapeshiftFormID() is combat-safe, unlike aura queries (secret/error in combat)
-- Localization keys resolved through ShadowUF.L at tag runtime
Druid.shortFormKeys = { [1] = "C", [2] = "T", [3] = "T", [4] = "A", [5] = "B", [8] = "B", [27] = "F", [29] = "F", [31] = "M", [35] = "M" }
Druid.formKeys = { [1] = "Cat", [2] = "Tree", [3] = "Travel", [4] = "Aquatic", [5] = "Bear", [8] = "Bear", [27] = "Flight", [29] = "Flight", [31] = "Moonkin", [35] = "Moonkin" }
ShadowUF.Druid = Druid

Tags.defaultTags = {
	["rune:timer"] = [[function(unit, unitOwner, fontString)
		local endTime = fontString.block.endTime
		return endTime and string.format("%.1f", endTime - GetTime()) or nil
	end]],
	["totem:timer"] = [[function(unit, unitOwner, fontString)
		local slot = fontString.block.totemSlot
		if not slot then return nil end
		local timeLeft = GetTotemTimeLeft(slot)
		if type(timeLeft) ~= "number" then return nil end
		return string.format("%.1f", timeLeft)
	end]],
	["hp:color"] = [[function(unit, unitOwner)
		return ShadowUF:Hex(ShadowUF.modules.healthBar.getGradientColor(unit))
	end]],
	["short:druidform"] = [[function(unit, unitOwner)
		if( ShadowUF.UnitClassToken(unit) ~= "DRUID" ) then return nil end

		local Druid = ShadowUF.Druid
		-- Player form ID is combat-safe, aura queries aren't
		if( unitOwner == "player" ) then
			local formID = GetShapeshiftFormID()
			local key = formID and Druid.shortFormKeys[formID]
			return key and ShadowUF.L[key] or nil
		end

		-- Other units have no form API, aura lookup works out of combat only
		if( ShadowUF.UnitAuraBySpell(unit, Druid.CatForm) ) then
			return ShadowUF.L["C"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.TreeForm) ) then
			return ShadowUF.L["T"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.MoonkinForm) ) then
			return ShadowUF.L["M"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.BearForm) or ShadowUF.UnitAuraBySpell(unit, Druid.DireBearForm) ) then
			return ShadowUF.L["B"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.SwiftFlightForm) or ShadowUF.UnitAuraBySpell(unit, Druid.FlightForm) ) then
			return ShadowUF.L["F"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.TravelForm) ) then
			return ShadowUF.L["T"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.AquaticForm) ) then
			return ShadowUF.L["A"]
		end
	end]],
	["druidform"] = [[function(unit, unitOwner)
		if( ShadowUF.UnitClassToken(unit) ~= "DRUID" ) then return nil end

		local Druid = ShadowUF.Druid
		-- Player form ID is combat-safe, aura queries aren't
		if( unitOwner == "player" ) then
			local formID = GetShapeshiftFormID()
			local key = formID and Druid.formKeys[formID]
			return key and ShadowUF.L[key] or nil
		end

		-- Other units have no form API, aura lookup works out of combat only
		if( ShadowUF.UnitAuraBySpell(unit, Druid.CatForm) ) then
			return ShadowUF.L["Cat"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.TreeForm) ) then
			return ShadowUF.L["Tree"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.MoonkinForm) ) then
			return ShadowUF.L["Moonkin"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.BearForm) or ShadowUF.UnitAuraBySpell(unit, Druid.DireBearForm) ) then
			return ShadowUF.L["Bear"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.SwiftFlightForm) or ShadowUF.UnitAuraBySpell(unit, Druid.FlightForm) ) then
			return ShadowUF.L["Flight"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.TravelForm) ) then
			return ShadowUF.L["Travel"]
		elseif( ShadowUF.UnitAuraBySpell(unit, Druid.AquaticForm) ) then
			return ShadowUF.L["Aquatic"]
		end
	end]],
	["guild"] = [[function(unit, unitOwner)
		return (GetGuildInfo(unitOwner))
	end]],
	["abbrev:name"] = [[function(unit, unitOwner)
		local name = (UnitName(unitOwner))
		if not name then return end
		if issecretvalue(name) then return name end
		return string.len(name) > 10 and ShadowUF.Tags.abbrevCache[name] or name
	end]],
	["unit:situation"] = [[function(unit, unitOwner)
		local state = UnitThreatSituation(unit)
		if( state == 3 ) then
			return ShadowUF.L["Aggro"]
		elseif( state == 2 ) then
			return ShadowUF.L["High"]
		elseif( state == 1 ) then
			return ShadowUF.L["Medium"]
		end
	end]],
	["situation"] = [[function(unit, unitOwner)
		local state = UnitThreatSituation("player", "target")
		if( state == 3 ) then
			return ShadowUF.L["Aggro"]
		elseif( state == 2 ) then
			return ShadowUF.L["High"]
		elseif( state == 1 ) then
			return ShadowUF.L["Medium"]
		end
	end]],
	["unit:color:sit"] = [[function(unit, unitOwner)
		local state = UnitThreatSituation(unit)

		return state and state > 0 and ShadowUF:Hex(GetThreatStatusColor(state))
	end]],
	["unit:color:aggro"] = [[function(unit, unitOwner)
		local state = UnitThreatSituation(unit)

		return state and state >= 3 and ShadowUF:Hex(GetThreatStatusColor(state))
	end]],
	["color:sit"] = [[function(unit, unitOwner)
		local state = UnitThreatSituation("player", "target")

		return state and state > 0 and ShadowUF:Hex(GetThreatStatusColor(state))
	end]],
	["color:aggro"] = [[function(unit, unitOwner)
		local state = UnitThreatSituation("player", "target")

		return state and state >= 3 and ShadowUF:Hex(GetThreatStatusColor(state))
	end]],
	["scaled:threat"] = [[function(unit, unitOwner)
		local scaled = select(3, UnitDetailedThreatSituation("player", "target"))
		return scaled and string.format("%d%%", scaled)
	end]],
	["general:sit"] = [[function(unit, unitOwner)
		local state = UnitThreatSituation("player")
		if( state == 3 ) then
			return ShadowUF.L["Aggro"]
		elseif( state == 2 ) then
			return ShadowUF.L["High"]
		elseif( state == 1 ) then
			return ShadowUF.L["Medium"]
		end
	end]],
	["color:gensit"] = [[function(unit, unitOwner)
		local state = UnitThreatSituation("player")

		return state and state > 0 and ShadowUF:Hex(GetThreatStatusColor(state))
	end]],
	["status:time"] = [[function(unit, unitOwner)
		local offlineStatus = ShadowUF.Tags.offlineStatus
		if( not UnitIsConnected(unitOwner) ) then
			offlineStatus[unitOwner] = offlineStatus[unitOwner] or GetTime()
			return string.format(ShadowUF.L["Off:%s"], ShadowUF:FormatShortTime(GetTime() - offlineStatus[unitOwner]))
		end

		offlineStatus[unitOwner] = nil
	end]],
	["afk:time"] = [[function(unit, unitOwner)
		if( not UnitIsConnected(unitOwner) ) then return end

		local afkStatus = ShadowUF.Tags.afkStatus
		local afk = UnitIsAFK(unitOwner)
		if( issecretvalue(afk) ) then afk = nil end
		local dnd = UnitIsDND(unitOwner)
		if( issecretvalue(dnd) ) then dnd = nil end
		local status = afk and ShadowUF.L["AFK:%s"] or dnd and ShadowUF.L["DND:%s"]
		
		if( status ) then
			afkStatus[unitOwner] = afkStatus[unitOwner] or GetTime()
			return string.format(status, ShadowUF:FormatShortTime(GetTime() - afkStatus[unitOwner]))
		end

		afkStatus[unitOwner] = nil
	end]],
	["pvp:time"] = [[function(unit, unitOwner)
		if( GetPVPTimer() >= 300000 ) then
			return nil
		end

		return string.format(ShadowUF.L["PVP:%s"], ShadowUF:FormatShortTime(GetPVPTimer() / 1000))
	end]],
	["afk"] = [[function(unit, unitOwner, fontString)
		local afk = UnitIsAFK(unitOwner)
		if( issecretvalue(afk) ) then afk = nil end
		local dnd = UnitIsDND(unitOwner)
		if( issecretvalue(dnd) ) then dnd = nil end
		return afk and ShadowUF.L["AFK"] or dnd and ShadowUF.L["DND"]
	end]],
	["close"] = [[function(unit, unitOwner) return "|r" end]],
	["smartrace"] = [[function(unit, unitOwner)
		return UnitIsPlayer(unit) and ShadowUF.tagFunc.race(unit) or ShadowUF.tagFunc.creature(unit)
	end]],
	["reactcolor"] = [[function(unit, unitOwner)
		local color
		if( not UnitIsFriend(unit, "player") and UnitPlayerControlled(unit) ) then
			if( UnitCanAttack("player", unit) ) then
				color = ShadowUF.db.profile.healthColors.hostile
			else
				color = ShadowUF.db.profile.healthColors.enemyUnattack
			end
		elseif( UnitReaction(unit, "player") ) then
			local reaction = UnitReaction(unit, "player")
			if( reaction > 4 ) then
				color = ShadowUF.db.profile.healthColors.friendly
			elseif( reaction == 4 ) then
				color = ShadowUF.db.profile.healthColors.neutral
			elseif( reaction < 4 ) then
				color = ShadowUF.db.profile.healthColors.hostile
			end
		end

		return color and ShadowUF:Hex(color)
	end]],
	["class"] = [[function(unit, unitOwner)
		return UnitIsPlayer(unit) and UnitClass(unit)
	end]],
	["classcolor"] = [[function(unit, unitOwner) return ShadowUF:GetClassColor(unit) end]],
	["creature"] = [[function(unit, unitOwner)
		local family = UnitCreatureFamily(unit)
		if issecretvalue(family) then return family end
		return family or UnitCreatureType(unit)
	end]],
	["curhp"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then
			return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then
			return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then
			return ShadowUF.L["Offline"]
		end

		return ShadowUF:FormatLargeNumber(UnitHealth(unit))
	end]],
	["colorname"] = [[function(unit, unitOwner)
		local name = (UnitName(unitOwner))
		local color = ShadowUF:GetClassColor(unitOwner)
		if( not color ) then
			return name
		end

		return string.format("%s%s|r", color, name)
	end]],
	["curpp"] = [[function(unit, unitOwner)
		local maxPower = UnitPowerMax(unit)
		if( not issecretvalue(maxPower) and maxPower <= 0 ) then
			return ShadowUF:SafeFormatLargeNumber(UnitPower(unit))
		elseif( UnitIsDeadOrGhost(unit) ) then
			return 0
		end

		return ShadowUF:SafeFormatLargeNumber(UnitPower(unit))
	end]],
	["curmaxhp"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then
			return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then
			return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then
			return ShadowUF.L["Offline"]
		end
		
		return string.format("%s/%s", ShadowUF:SafeFormatLargeNumber(UnitHealth(unit)), ShadowUF:SafeFormatLargeNumber(UnitHealthMax(unit)))
	end]],
	["smart:curmaxhp"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then
			return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then
			return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then
			return ShadowUF.L["Offline"]
		end

		return string.format("%s/%s", ShadowUF:SmartFormatNumber(UnitHealth(unit)), ShadowUF:SmartFormatNumber(UnitHealthMax(unit)))
	end]],
	["absolutehp"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then
			return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then
			return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then
			return ShadowUF.L["Offline"]
		end

		return string.format("%s/%s", UnitHealth(unit), UnitHealthMax(unit))
	end]],
	["abscurhp"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then
			return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then
			return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then
			return ShadowUF.L["Offline"]
		end

		return UnitHealth(unit)
	end]],
	["absmaxhp"] = [[function(unit, unitOwner) return UnitHealthMax(unit) end]],
	["abscurpp"] = [[function(unit, unitOwner)
		local maxPower = UnitPowerMax(unit)
		if( not issecretvalue(maxPower) and maxPower <= 0 ) then
			return nil
		elseif( UnitIsDeadOrGhost(unit) ) then
			return 0
		end

		return UnitPower(unit)
	end]],
	["absmaxpp"] = [[function(unit, unitOwner)
		local power = UnitPowerMax(unit)
		if issecretvalue(power) then return power end
		return power > 0 and power or nil
	end]],
	["absolutepp"] = [[function(unit, unitOwner)
		local maxPower = UnitPowerMax(unit)
		local power = UnitPower(unit)
		if( UnitIsDeadOrGhost(unit) ) then
			return string.format("0/%s", maxPower)
		elseif( not issecretvalue(maxPower) and maxPower <= 0 ) then
			return nil
		end

		return string.format("%s/%s", power, maxPower)
	end]],
	["curmaxpp"] = [[function(unit, unitOwner)
		local maxPower = UnitPowerMax(unit)
		local power = UnitPower(unit)
		if( UnitIsDeadOrGhost(unit) ) then
			return string.format("0/%s", ShadowUF:SafeFormatLargeNumber(maxPower))
		end

		return string.format("%s/%s", ShadowUF:SafeFormatLargeNumber(power), ShadowUF:SafeFormatLargeNumber(maxPower))
	end]],
	["smart:curmaxpp"] = [[function(unit, unitOwner)
		local maxPower = UnitPowerMax(unit)
		local power = UnitPower(unit)
		if( UnitIsDeadOrGhost(unit) ) then
			return string.format("0/%s", maxPower)
		elseif( not issecretvalue(maxPower) and maxPower <= 0 ) then
			return nil
		end

		return string.format("%s/%s", ShadowUF:SafeSmartFormatNumber(power), ShadowUF:SafeSmartFormatNumber(maxPower))
	end]],
	["levelcolor"] = [[function(unit, unitOwner)
		if( UnitIsWildBattlePet(unit) or UnitIsBattlePetCompanion(unit) ) then
			return nil
		end

		local level = UnitLevel(unit) or 0
		if( level < 0 and UnitClassification(unit) == "worldboss" ) then
			return nil
		end

		if( UnitCanAttack("player", unit) ) then
			local color = ShadowUF:Hex(GetQuestDifficultyColor(level > 0 and level or 99))
			if( not color ) then
				return level > 0 and level or "??"
			end

			return color .. (level > 0 and level or "??") .. "|r"
		else
			return level > 0 and level or "??"
		end
	end]],
	["lvldifficulty"] = [[function(unit, unitOwner)
		if( UnitIsWildBattlePet(unit) or UnitIsBattlePetCompanion(unit) ) then
			return nil
		end

		local level = UnitLevel(unit) or 0
		if( level < 0 and UnitClassification(unit) == "worldboss" ) then
			return nil
		end

		if( not UnitCanAttack("player", unit) ) then
			return level > 0 and level or "??"
		elseif( level <= 0 ) then
			return ShadowUF:Hex(GetDifficultyColor(Enum.RelativeContentDifficulty.Impossible)) .. "??|r"
		end

		-- The server rates the unit for the player, which can disagree with the level difference thresholds behind GetQuestDifficultyColor
		local difficulty = C_PlayerInfo.GetContentDifficultyCreatureForPlayer(unit)
		if( issecretvalue(difficulty) ) then
			return level
		end

		return ShadowUF:Hex(GetDifficultyColor(difficulty)) .. level .. "|r"
	end]],
	["faction"] = [[function(unit, unitOwner) return UnitFactionGroup(unitOwner) end]],
	["level"] = [[function(unit, unitOwner)
		if( UnitIsWildBattlePet(unit) or UnitIsBattlePetCompanion(unit) ) then
			return UnitBattlePetLevel(unit)
		end

		local level = UnitLevel(unit) or 0
		return level > 0 and level or UnitClassification(unit) ~= "worldboss" and "??" or nil
	end]],
	["maxhp"] = [[function(unit, unitOwner) return ShadowUF:SafeFormatLargeNumber(UnitHealthMax(unit)) end]],
	["maxpp"] = [[function(unit, unitOwner)
		local power = UnitPowerMax(unit)
		if( not issecretvalue(power) and power <= 0 ) then
			return ShadowUF:SafeFormatLargeNumber(power)
		elseif( UnitIsDeadOrGhost(unit) ) then
			return 0
		end

		return ShadowUF:SafeFormatLargeNumber(power)
	end]],
	["missinghp"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then
			return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then
			return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then
			return ShadowUF.L["Offline"]
		end

		-- 12.0: Use native API (handles secrets, returns UnitHealthMax - UnitHealth)
		local missing = UnitHealthMissing(unit)
		if issecretvalue(missing) then
			return ShadowUF:HideWhenZero(missing, "-" .. ShadowUF:SafeFormatLargeNumber(missing))
		end
		if( missing <= 0 ) then return nil end
		return "-" .. ShadowUF:SafeFormatLargeNumber(missing)
	end]],
	["missingpp"] = [[function(unit, unitOwner)
		if( UnitIsDeadOrGhost(unit) ) then return nil end

		-- 12.0: Use native API (handles secrets, returns UnitPowerMax - UnitPower)
		local missing = UnitPowerMissing(unit)
		if issecretvalue(missing) then
			return ShadowUF:HideWhenZero(missing, "-" .. ShadowUF:SafeFormatLargeNumber(missing))
		end
		if( missing <= 0 ) then return nil end
		return "-" .. ShadowUF:SafeFormatLargeNumber(missing)
	end]],
	["def:name"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then return ShadowUF.L["Offline"]
		end

		local missing = UnitHealthMissing(unit)
		if issecretvalue(missing) then
			return ShadowUF:TextOrFallback(missing, "-", ShadowUF:SafeFormatLargeNumber(missing), ShadowUF.tagFunc.name(unit, unitOwner))
		end
		if missing > 0 then
			return "-" .. ShadowUF:SafeFormatLargeNumber(missing)
		end

		return ShadowUF.tagFunc.name(unit, unitOwner)
	end]],
	["name"] = [[function(unit, unitOwner) return (UnitName(unitOwner)) end]],
	["nsrt:name"] = [[function(unit, unitOwner)
		local name = (UnitName(unitOwner))
		if not name then return end
		if issecretvalue(name) then return name end
		return NSAPI and NSAPI:GetName(name, "GlobalNickNames") or name
	end]],
	["nsrt:colorname"] = [[function(unit, unitOwner)
		local name = (UnitName(unitOwner))
		if not name then return end
		local nick = name
		if( not issecretvalue(name) and NSAPI ) then
			nick = NSAPI:GetName(name, "GlobalNickNames") or name
		end
		local color = ShadowUF:GetClassColor(unitOwner)
		if not color then return nick end
		return string.format("%s%s|r", color, nick)
	end]],
	["nsrt:abbrev:name"] = [[function(unit, unitOwner)
		local name = (UnitName(unitOwner))
		if not name then return end
		if issecretvalue(name) then return name end
		local nick = NSAPI and NSAPI:GetName(name, "GlobalNickNames") or name
		return string.len(nick) > 10 and ShadowUF.Tags.abbrevCache[nick] or nick
	end]],
	["server"] = [[function(unit, unitOwner)
		if( ShadowUF.isForever ) then return nil end
		local server = select(2, UnitName(unitOwner))
		if issecretvalue(server) then return nil end
		if( UnitRealmRelationship(unitOwner) == LE_REALM_RELATION_VIRTUAL ) then
			return nil
		end

		return server ~= "" and server or nil
	end]],
	["surname"] = [[function(unit, unitOwner) return ShadowUF.Tags.Surname((select(2, UnitName(unitOwner)))) end]],
	["perhp"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then return ShadowUF.L["Offline"]
		end

		local percent = UnitHealthPercent(unit, true, CurveConstants and CurveConstants.ScaleTo100 or 100) -- Fallback if CurveConstants missing? Usually present.
		if percent then
			return ("%d%%"):format(percent)
		end
	
		return "??"
	end]],
	["perpp"] = [[function(unit, unitOwner)
		if UnitIsDead(unit) or UnitIsGhost(unit) or not UnitIsConnected(unit) then
			return "0%"
		end

		local powerType = UnitPowerType(unit)
		local percent = UnitPowerPercent(unit, powerType, true, CurveConstants and CurveConstants.ScaleTo100 or 100)
		if percent then
			return ("%d%%"):format(percent)
		end

		return "??"
	end]],
	["plus"] = [[function(unit, unitOwner) local classif = UnitClassification(unit) return (classif == "elite" or classif == "rareelite") and "+" end]],
	["race"] = [[function(unit, unitOwner) return UnitRace(unit) end]],
	["rare"] = [[function(unit, unitOwner) local classif = UnitClassification(unit) return (classif == "rare" or classif == "rareelite") and ShadowUF.L["Rare"] end]],
	["sex"] = [[function(unit, unitOwner) local sex = UnitSex(unit) if( issecretvalue(sex) ) then return nil end return sex == 2 and ShadowUF.L["Male"] or sex == 3 and ShadowUF.L["Female"] end]],
	["smartclass"] = [[function(unit, unitOwner) return UnitIsPlayer(unit) and ShadowUF.tagFunc.class(unit) or ShadowUF.tagFunc.creature(unit) end]],
	["status"] = [[function(unit, unitOwner)
		if( UnitIsDead(unit) ) then
			return ShadowUF.L["Dead"]
		elseif( UnitIsGhost(unit) ) then
			return ShadowUF.L["Ghost"]
		elseif( not UnitIsConnected(unit) ) then
			return ShadowUF.L["Offline"]
		end
	end]],
	["sshards"] = [[function(unit, unitOwner)
		local points = UnitPower(ShadowUF.playerUnit, Enum.PowerType.SoulShards)
		if issecretvalue(points) then return points end
		return points and points > 0 and points
	end]],
	["hpower"] = [[function(unit, unitOwner)
		local points = UnitPower(ShadowUF.playerUnit, Enum.PowerType.HolyPower)
		if issecretvalue(points) then return points end
		return points and points > 0 and points
	end]],
	["monk:chipoints"] = [[function(unit, unitOwner)
		local points = UnitPower(ShadowUF.playerUnit, Enum.PowerType.Chi)
		if issecretvalue(points) then return points end
		return points and points > 0 and points
	end]],
	["cpoints"] = [[function(unit, unitOwner)
		if( ShadowUF.isForever ) then return GetComboPoints("player", "target") end
		if( UnitHasVehicleUI("player") and UnitHasVehiclePlayerFrameUI("player") ) then
			local points = GetComboPoints("vehicle")
			if( not issecretvalue(points) and points == 0 ) then
				points = GetComboPoints("vehicle", "vehicle")
			end

			return points
		else
			return UnitPower("player", Enum.PowerType.ComboPoints)
		end
	end]],
	["smartlevel"] = [[function(unit, unitOwner)
		local classif = UnitClassification(unit)
		if( classif == "worldboss" ) then
			return ShadowUF.L["Boss"]
		else
			local plus = ShadowUF.tagFunc.plus(unit)
			local level = ShadowUF.tagFunc.level(unit)
			if( plus ) then
				return level .. plus
			else
				return level
			end
		end
	end]],
	["dechp"] = [[function(unit, unitOwner)
		if UnitIsDead(unit) or UnitIsGhost(unit) or not UnitIsConnected(unit) then
			return "0.0%"
		end

		local percent = UnitHealthPercent(unit, true, CurveConstants and CurveConstants.ScaleTo100 or 100)
		if percent then
			return ("%.1f%%"):format(percent)
		end
		
		return "0.0%"
	end]],
	["classification"] = [[function(unit, unitOwner)
		local classif = UnitClassification(unit)
		if( classif == "rare" ) then
			return ShadowUF.L["Rare"]
		elseif( classif == "rareelite" ) then
			return ShadowUF.L["Rare Elite"]
		elseif( classif == "elite" ) then
			return ShadowUF.L["Elite"]
		elseif( classif == "worldboss" ) then
			return ShadowUF.L["Boss"]
		elseif( classif == "minus" ) then
			return ShadowUF.L["Minion"]
		end

		return nil
	end]],
	["shortclassification"] = [[function(unit, unitOwner)
		local classif = UnitClassification(unit)
		return classif == "rare" and "R" or classif == "rareelite" and "R+" or classif == "elite" and "+" or classif == "worldboss" and "B" or classif == "minus" and "M"
	end]],
	["group"] = [[function(unit, unitOwner)
		local index = UnitInRaid(unitOwner)
		if( issecretvalue(index) or not index ) then return nil end
		return (select(3, GetRaidRosterInfo(index)))
	end]],
	["druid:curpp"] = [[function(unit, unitOwner)
		if( ShadowUF.UnitClassToken(unit) ~= "DRUID" ) then return nil end
		local powerType = UnitPowerType(unit)
		if( powerType ~= Enum.PowerType.Rage and powerType ~= Enum.PowerType.Energy and powerType ~= Enum.PowerType.LunarPower ) then return nil end
		return ShadowUF:FormatLargeNumber(UnitPower(unit, Enum.PowerType.Mana))
	end]],
	["druid:abscurpp"] = [[function(unit, unitOwner)
		if( ShadowUF.UnitClassToken(unit) ~= "DRUID" ) then return nil end
		local powerType = UnitPowerType(unit)
		if( powerType ~= Enum.PowerType.Rage and powerType ~= Enum.PowerType.Energy and powerType ~= Enum.PowerType.LunarPower ) then return nil end
		return UnitPower(unit, Enum.PowerType.Mana)
	end]],
	["druid:curmaxpp"] = [[function(unit, unitOwner)
		if( ShadowUF.UnitClassToken(unit) ~= "DRUID" ) then return nil end
		local powerType = UnitPowerType(unit)
		if( powerType ~= Enum.PowerType.Rage and powerType ~= Enum.PowerType.Energy and powerType ~= Enum.PowerType.LunarPower ) then return nil end

		local maxPower = UnitPowerMax(unit, Enum.PowerType.Mana)
		local power = UnitPower(unit, Enum.PowerType.Mana)
		if( UnitIsDeadOrGhost(unit) ) then
			return string.format("0/%s", ShadowUF:FormatLargeNumber(maxPower))
		elseif( not issecretvalue(maxPower) and maxPower == 0 and power == 0 ) then
			return nil
		end

		return string.format("%s/%s", ShadowUF:FormatLargeNumber(power), ShadowUF:FormatLargeNumber(maxPower))
	end]],
	["druid:absolutepp"] = [[function(unit, unitOwner)
		if( ShadowUF.UnitClassToken(unit) ~= "DRUID" ) then return nil end
		local powerType = UnitPowerType(unit)
		if( powerType ~= Enum.PowerType.Rage and powerType ~= Enum.PowerType.Energy and powerType ~= Enum.PowerType.LunarPower ) then return nil end

		return UnitPower(unit, Enum.PowerType.Mana)
	end]],
	["sec:curpp"] = [[function(unit, unitOwner)
		local class = ShadowUF.UnitClassToken(unit)
		local powerType = UnitPowerType(unit)
		if( class == "DRUID" ) then
			if( powerType ~= Enum.PowerType.Rage and powerType ~= Enum.PowerType.Energy and powerType ~= Enum.PowerType.LunarPower ) then return nil end
		elseif( class == "PRIEST" ) then
			if( powerType ~= Enum.PowerType.Insanity ) then return nil end
		elseif( class == "SHAMAN" ) then
			if( powerType ~= Enum.PowerType.Maelstrom ) then return nil end
		else
			return nil
		end
		return ShadowUF:FormatLargeNumber(UnitPower(unit, Enum.PowerType.Mana))
	end]],
	["sec:abscurpp"] = [[function(unit, unitOwner)
		local class = ShadowUF.UnitClassToken(unit)
		local powerType = UnitPowerType(unit)
		if( class == "DRUID" ) then
			if( powerType ~= Enum.PowerType.Rage and powerType ~= Enum.PowerType.Energy and powerType ~= Enum.PowerType.LunarPower ) then return nil end
		elseif( class == "PRIEST" ) then
			if( powerType ~= Enum.PowerType.Insanity ) then return nil end
		elseif( class == "SHAMAN" ) then
			if( powerType ~= Enum.PowerType.Maelstrom ) then return nil end
		else
			return nil
		end
		return UnitPower(unit, Enum.PowerType.Mana)
	end]],
	["sec:curmaxpp"] = [[function(unit, unitOwner)
		local class = ShadowUF.UnitClassToken(unit)
		local powerType = UnitPowerType(unit)
		if( class == "DRUID" ) then
			if( powerType ~= Enum.PowerType.Rage and powerType ~= Enum.PowerType.Energy and powerType ~= Enum.PowerType.LunarPower ) then return nil end
		elseif( class == "PRIEST" ) then
			if( powerType ~= Enum.PowerType.Insanity ) then return nil end
		elseif( class == "SHAMAN" ) then
			if( powerType ~= Enum.PowerType.Maelstrom ) then return nil end
		else
			return nil
		end

		local maxPower = UnitPowerMax(unit, Enum.PowerType.Mana)
		local power = UnitPower(unit, Enum.PowerType.Mana)
		if( UnitIsDeadOrGhost(unit) ) then
			return string.format("0/%s", ShadowUF:FormatLargeNumber(maxPower))
		elseif( not issecretvalue(maxPower) and maxPower == 0 and power == 0 ) then
			return nil
		end

		return string.format("%s/%s", ShadowUF:FormatLargeNumber(power), ShadowUF:FormatLargeNumber(maxPower))
	end]],
	["sec:absolutepp"] = [[function(unit, unitOwner)
		local class = ShadowUF.UnitClassToken(unit)
		local powerType = UnitPowerType(unit)
		if( class == "DRUID" ) then
			if( powerType ~= Enum.PowerType.Rage and powerType ~= Enum.PowerType.Energy and powerType ~= Enum.PowerType.LunarPower ) then return nil end
		elseif( class == "PRIEST" ) then
			if( powerType ~= Enum.PowerType.Insanity ) then return nil end
		elseif( class == "SHAMAN" ) then
			if( powerType ~= Enum.PowerType.Maelstrom ) then return nil end
		else
			return nil
		end

		return UnitPower(unit, Enum.PowerType.Mana)
	end]],
	-- Requires math on secret values.
	--[==[
	["per:incheal"] = [[function(unit, unitOwner, fontString)
		local heal = UnitGetIncomingHeals(unit)
		local maxHealth = UnitHealthMax(unit)
		local success, result = pcall(function()
			return heal and heal > 0 and maxHealth > 0 and (heal / maxHealth) * 100
		end)
		return success and result and string.format("%d%%", result)
	end]],
	]==]--
	["abs:incheal"] = [[function(unit, unitOwner, fontString)
		local heal = UnitGetIncomingHeals(unit)
		if not heal then return nil end
		if issecretvalue(heal) then return C_StringUtil.TruncateWhenZero(heal) end
		return heal > 0 and string.format("%d", heal)
	end]],
	["incheal"] = [[function(unit, unitOwner, fontString)
		local heal = UnitGetIncomingHeals(unit)
		if not heal then return nil end
		if issecretvalue(heal) then return ShadowUF:HideWhenZero(heal, ShadowUF:FormatLargeNumber(heal)) end
		return heal > 0 and ShadowUF:FormatLargeNumber(heal)
	end]],
	["incheal:name"] = [[function(unit, unitOwner, fontString)
		local heal = UnitGetIncomingHeals(unit)
		if heal then
			if issecretvalue(heal) then return ShadowUF:NumberOrFallback(heal, "+", ShadowUF.tagFunc.name(unit, unitOwner, fontString)) end
			if heal > 0 then return string.format("+%d", heal) end
		end
		return ShadowUF.tagFunc.name(unit, unitOwner, fontString)
	end]],
	["monk:abs:stagger"] = [[function(unit, unitOwner)
		local stagger = UnitStagger(unit)
		if not stagger then return nil end
		if issecretvalue(stagger) then return stagger end
		return stagger > 0 and stagger
	end]],
	["monk:stagger"] = [[function(unit, unitOwner)
		local stagger = UnitStagger(unit)
		if not stagger then return nil end
		if issecretvalue(stagger) then return ShadowUF:FormatLargeNumber(stagger) end
		return stagger > 0 and ShadowUF:FormatLargeNumber(stagger)
	end]],
	["abs:incabsorb"] = [[function(unit, unitOwner, fontString)
		local absorb = UnitGetTotalAbsorbs(unit)
		if not absorb then return nil end
		if issecretvalue(absorb) then return C_StringUtil.TruncateWhenZero(absorb) end
		return absorb > 0 and absorb
	end]],
	["incabsorb"] = [[function(unit, unitOwner, fontString)
		local absorb = UnitGetTotalAbsorbs(unit)
		if not absorb then return nil end
		if issecretvalue(absorb) then return ShadowUF:HideWhenZero(absorb, ShadowUF:FormatLargeNumber(absorb)) end
		return absorb > 0 and ShadowUF:FormatLargeNumber(absorb)
	end]],
	["incabsorb:name"] = [[function(unit, unitOwner, fontString)
		local absorb = UnitGetTotalAbsorbs(unit)
		if absorb then
			if issecretvalue(absorb) then return ShadowUF:NumberOrFallback(absorb, "+", ShadowUF.tagFunc.name(unit, unitOwner, fontString)) end
			if absorb > 0 then return string.format("+%d", absorb) end
		end
		return ShadowUF.tagFunc.name(unit, unitOwner, fontString)
	end]],
	["abs:healabsorb"] = [[function(unit, unitOwner, fontString)
		local absorb = UnitGetTotalHealAbsorbs(unit)
		if not absorb then return nil end
		if issecretvalue(absorb) then return C_StringUtil.TruncateWhenZero(absorb) end
		return absorb > 0 and absorb
	end]],
	["healabsorb"] = [[function(unit, unitOwner, fontString)
		local absorb = UnitGetTotalHealAbsorbs(unit)
		if not absorb then return nil end
		if issecretvalue(absorb) then return ShadowUF:HideWhenZero(absorb, ShadowUF:FormatLargeNumber(absorb)) end
		return absorb > 0 and ShadowUF:FormatLargeNumber(absorb)
	end]],
	["unit:raid:targeting"] = [[function(unit, unitOwner, fontString, pass)
		if( GetNumGroupMembers() == 0 ) then return nil end
		local guid = UnitGUID(unit)
		if( issecretvalue(guid) ) then return nil end
		if( not guid ) then return "0" end
		return ShadowUF.Tags:GroupTargetCounts(pass)[guid] or 0
	end]],
	["unit:raid:assist"] = [[function(unit, unitOwner, fontString, pass)
		if( GetNumGroupMembers() == 0 ) then return nil end
		local target = ShadowUF.unitTarget[unit]
		if( not UnitExists(target) ) then return "--" end
		return ShadowUF.tagFunc["unit:raid:targeting"](target, unitOwner, fontString, pass)
	end]],
}

-- Forever has none of these resources, the tags leave the wizard and render empty in texts imported from retail
if( ShadowUF.isForever ) then
	for _, tag in ipairs({"sshards", "hpower", "monk:chipoints", "monk:stagger", "monk:abs:stagger", "rune:timer"}) do
		Tags.defaultTags[tag] = nil
	end
end

-- Retail names carry a realm in that slot instead of a surname, the tag leaves the wizard and renders empty in texts imported from Forever
if( not ShadowUF.isForever ) then
	Tags.defaultTags["surname"] = nil
end

-- Default tag events
Tags.defaultEvents = {
	["totem:timer"]				= "SUF_TOTEM_TIMER",
	["rune:timer"]				= "SUF_RUNE_TIMER",
	["hp:color"]				= "UNIT_HEALTH UNIT_MAXHEALTH",
	["short:druidform"]			= "UNIT_AURA UPDATE_SHAPESHIFT_FORM",
	["druidform"]				= "UNIT_AURA UPDATE_SHAPESHIFT_FORM",
	["guild"]					= "UNIT_NAME_UPDATE",
	-- ["per:incheal"]			= "UNIT_HEAL_PREDICTION", -- 12.0: Disabled
	["abs:incheal"]				= "UNIT_HEAL_PREDICTION",
	["incheal:name"]			= "UNIT_HEAL_PREDICTION",
	["incheal"]					= "UNIT_HEAL_PREDICTION",
	["abs:incabsorb"]			= "UNIT_ABSORB_AMOUNT_CHANGED",
	["incabsorb"]				= "UNIT_ABSORB_AMOUNT_CHANGED",
	["incabsorb:name"]			= "UNIT_ABSORB_AMOUNT_CHANGED",
	["abs:healabsorb"]			= "UNIT_HEAL_ABSORB_AMOUNT_CHANGED",
	["healabsorb"]				= "UNIT_HEAL_ABSORB_AMOUNT_CHANGED",
	-- ["crtabs"]				= "CRTABS",
	-- ["abs:crtabs"]			= "CRTABS",
	-- ["crtabs:name"]			= "CRTABS",
	["afk"]						= "PLAYER_FLAGS_CHANGED", -- Yes, I know it's called PLAYER_FLAGS_CHANGED, but arg1 is the unit including non-players.
	["afk:time"]				= "PLAYER_FLAGS_CHANGED UNIT_CONNECTION",
	["status:time"]				= "UNIT_POWER_FREQUENT UNIT_CONNECTION",
	["pvp:time"]				= "PLAYER_FLAGS_CHANGED",
	["curhp"]               	= "UNIT_HEALTH UNIT_CONNECTION",
	["abscurhp"]				= "UNIT_HEALTH UNIT_CONNECTION",
	["curmaxhp"]				= "UNIT_HEALTH UNIT_MAXHEALTH UNIT_CONNECTION",
	["absolutehp"]				= "UNIT_HEALTH UNIT_MAXHEALTH UNIT_CONNECTION",
	["smart:curmaxhp"]			= "UNIT_HEALTH UNIT_MAXHEALTH UNIT_CONNECTION",
	["curpp"]               	= "SUF_POWERTYPE:CURRENT UNIT_POWER_FREQUENT",
	["abscurpp"]            	= "SUF_POWERTYPE:CURRENT UNIT_POWER_FREQUENT UNIT_MAXPOWER",
	["curmaxpp"]				= "SUF_POWERTYPE:CURRENT UNIT_POWER_FREQUENT UNIT_MAXPOWER",
	["absolutepp"]				= "SUF_POWERTYPE:CURRENT UNIT_POWER_FREQUENT UNIT_MAXPOWER",
	["smart:curmaxpp"]			= "SUF_POWERTYPE:CURRENT UNIT_POWER_FREQUENT UNIT_MAXPOWER",
	["druid:curpp"]  	    	= "SUF_POWERTYPE:MANA UNIT_POWER_FREQUENT UNIT_DISPLAYPOWER",
	["druid:abscurpp"]      	= "SUF_POWERTYPE:MANA UNIT_POWER_FREQUENT UNIT_DISPLAYPOWER",
	["druid:curmaxpp"]			= "SUF_POWERTYPE:MANA UNIT_POWER_FREQUENT UNIT_MAXPOWER UNIT_DISPLAYPOWER",
	["druid:absolutepp"]		= "SUF_POWERTYPE:MANA UNIT_POWER_FREQUENT UNIT_MAXPOWER UNIT_DISPLAYPOWER",
	["sec:curpp"]  	    		= "SUF_POWERTYPE:MANA UNIT_POWER_FREQUENT UNIT_DISPLAYPOWER",
	["sec:abscurpp"]      		= "SUF_POWERTYPE:MANA UNIT_POWER_FREQUENT UNIT_DISPLAYPOWER",
	["sec:curmaxpp"]			= "SUF_POWERTYPE:MANA UNIT_POWER_FREQUENT UNIT_MAXPOWER UNIT_DISPLAYPOWER",
	["sec:absolutepp"]			= "SUF_POWERTYPE:MANA UNIT_POWER_FREQUENT UNIT_MAXPOWER UNIT_DISPLAYPOWER",
	["sshards"]					= "SUF_POWERTYPE:SOUL_SHARDS UNIT_POWER_FREQUENT",
	["hpower"]					= "SUF_POWERTYPE:HOLY_POWER UNIT_POWER_FREQUENT",
	["level"]               	= "UNIT_LEVEL UNIT_FACTION PLAYER_LEVEL_UP",
	["levelcolor"]				= "UNIT_LEVEL UNIT_FACTION PLAYER_LEVEL_UP",
	["lvldifficulty"]			= "UNIT_LEVEL UNIT_FACTION PLAYER_LEVEL_UP",
	["maxhp"]               	= "UNIT_MAXHEALTH",
	["def:name"]				= "UNIT_NAME_UPDATE UNIT_MAXHEALTH UNIT_HEALTH",
	["absmaxhp"]				= "UNIT_MAXHEALTH",
	["maxpp"]               	= "SUF_POWERTYPE:CURRENT UNIT_MAXPOWER",
	["absmaxpp"]				= "SUF_POWERTYPE:CURRENT UNIT_MAXPOWER",
	["missinghp"]           	= "UNIT_HEALTH UNIT_MAXHEALTH UNIT_CONNECTION",
	["missingpp"]           	= "SUF_POWERTYPE:CURRENT UNIT_POWER_FREQUENT UNIT_MAXPOWER",
	["name"]                	= "UNIT_NAME_UPDATE",
	["abbrev:name"]				= "UNIT_NAME_UPDATE",
	["server"]					= "UNIT_NAME_UPDATE",
	["surname"]					= "UNIT_NAME_UPDATE",
	["colorname"]				= "UNIT_NAME_UPDATE",
	["nsrt:name"]				= "UNIT_NAME_UPDATE",
	["nsrt:colorname"]			= "UNIT_NAME_UPDATE",
	["nsrt:abbrev:name"]		= "UNIT_NAME_UPDATE",
	["perhp"]               	= "UNIT_HEALTH UNIT_MAXHEALTH UNIT_CONNECTION",
	["perpp"]               	= "SUF_POWERTYPE:CURRENT UNIT_POWER_FREQUENT UNIT_MAXPOWER UNIT_CONNECTION",
	["status"]              	= "UNIT_HEALTH PLAYER_UPDATE_RESTING UNIT_CONNECTION",
	["smartlevel"]          	= "UNIT_LEVEL PLAYER_LEVEL_UP UNIT_CLASSIFICATION_CHANGED",
	["cpoints"]             	= "UNIT_POWER_FREQUENT PLAYER_TARGET_CHANGED",
	["rare"]                	= "UNIT_CLASSIFICATION_CHANGED",
	["classification"]      	= "UNIT_CLASSIFICATION_CHANGED",
	["shortclassification"] 	= "UNIT_CLASSIFICATION_CHANGED",
	["dechp"]					= "UNIT_HEALTH UNIT_MAXHEALTH",
	["group"]					= "GROUP_ROSTER_UPDATE",
	["unit:color:aggro"]		= "UNIT_THREAT_SITUATION_UPDATE",
	["color:aggro"]				= "UNIT_THREAT_SITUATION_UPDATE",
	["situation"]				= "UNIT_THREAT_SITUATION_UPDATE",
	["color:sit"]				= "UNIT_THREAT_SITUATION_UPDATE",
	["scaled:threat"]			= "UNIT_THREAT_SITUATION_UPDATE",
	["general:sit"]				= "UNIT_THREAT_SITUATION_UPDATE",
	["color:gensit"]			= "UNIT_THREAT_SITUATION_UPDATE",
	["unit:color:sit"]			= "UNIT_THREAT_SITUATION_UPDATE",
	["unit:situation"]			= "UNIT_THREAT_SITUATION_UPDATE",
	["monk:chipoints"]			= "SUF_POWERTYPE:CHI UNIT_POWER_FREQUENT",
}

-- Default update frequencies for tag updating, used if it's needed to override the update speed
-- or it can't be purely event based
Tags.defaultFrequents = {
	["afk"] = 1,
	["afk:time"] = 1,
	["status:time"] = 1,
	["pvp:time"] = 1,
	["scaled:threat"] = 1,
	["unit:raid:targeting"] = 0.50,
	["unit:raid:assist"] = 0.50,
	["monk:stagger"] = 0.25,
	["monk:abs:stagger"] = 0.25
}

-- No event tells when these change, a text updated by an event shows the value of its last tick or full update again
Tags.tickOnly = {
	["unit:raid:targeting"] = true,
	["unit:raid:assist"] = true,
}

-- Default tag categories
Tags.defaultCategories = {
	["totem:timer"]				= "classtimer",
	["rune:timer"]				= "classtimer",
	["hp:color"]				= "health",
	["abs:incabsorb"]			= "health",
	["incabsorb"]				= "health",
	["incabsorb:name"]			= "health",
	-- ["per:incheal"]			= "health", -- 12.0: Disabled
	["abs:incheal"]				= "health",
	["incheal"]					= "health",
	["incheal:name"]			= "health",
	["abs:healabsorb"]			= "health",
	["healabsorb"]				= "health",
	["smart:curmaxhp"]			= "health",
	["smart:curmaxpp"]			= "health",
	["afk"]						= "status",
	["afk:time"]				= "status",
	["status:time"]				= "status",
	["pvp:time"]				= "status",
	["cpoints"]					= "classspec",
	["smartlevel"]				= "classification",
	["classification"]			= "classification",
	["shortclassification"]		= "classification",
	["rare"]					= "classification",
	["plus"]					= "classification",
	["sex"]						= "misc",
	["smartclass"]				= "classification",
	["smartrace"]				= "classification",
	["status"]					= "status",
	["race"]					= "classification",
	["level"]					= "classification",
	["maxhp"]					= "health",
	["maxpp"]					= "power",
	["missinghp"]				= "health",
	["missingpp"]				= "power",
	["name"]					= "misc",
	["abbrev:name"]				= "misc",
	["server"]					= "misc",
	["surname"]					= "misc",
	["perhp"]					= "health",
	["perpp"]					= "power",
	["class"]					= "classification",
	["classcolor"]				= "classification",
	["creature"]				= "classification",
	["short:druidform"]			= "classification",
	["druidform"]				= "classification",
	["curhp"]					= "health",
	["curpp"]					= "power",
	["curmaxhp"]				= "health",
	["curmaxpp"]				= "power",
	["levelcolor"]				= "classification",
	["lvldifficulty"]			= "classification",
	["def:name"]				= "health",
	["faction"]					= "classification",
	["colorname"]				= "misc",
	["nsrt:name"]				= "misc",
	["nsrt:colorname"]			= "misc",
	["nsrt:abbrev:name"]		= "misc",
	["guild"]					= "misc",
	["absolutepp"]				= "power",
	["absolutehp"]				= "health",
	["absmaxhp"]				= "health",
	["abscurhp"]				= "health",
	["absmaxpp"]				= "power",
	["abscurpp"]				= "power",
	["reactcolor"]				= "classification",
	["dechp"]					= "health",
	["group"]					= "misc",
	["close"]					= "misc",
	["druid:curpp"]     	    = "classspec",
	["druid:abscurpp"]  	    = "classspec",
	["druid:curmaxpp"]			= "classspec",
	["druid:absolutepp"]		= "classspec",
	["sec:curpp"]     	    	= "classspec",
	["sec:abscurpp"]  	    	= "classspec",
	["sec:curmaxpp"]			= "classspec",
	["sec:absolutepp"]			= "classspec",
	["sshards"]					= "classspec",
	["hpower"]					= "classspec",
	["situation"]				= "playerthreat",
	["color:sit"]				= "playerthreat",
	["scaled:threat"]			= "playerthreat",
	["general:sit"]				= "playerthreat",
	["color:gensit"]			= "playerthreat",
	["color:aggro"]				= "playerthreat",
	["unit:color:sit"]			= "threat",
	["unit:situation"]			= "threat",
	["unit:color:aggro"]		= "threat",
	["unit:raid:assist"]		= "raid",
	["unit:raid:targeting"] 	= "raid",
	["monk:chipoints"]			= "classspec",
	["monk:stagger"]			= "classspec",
	["monk:abs:stagger"]		= "classspec"
}

-- Default tag help
Tags.defaultHelp = {
	["totem:timer"]				= L["How many seconds a totem has left before disappearing."],
	["rune:timer"]				= L["How many seconds before a rune recharges."],
	["abs:incabsorb"]			= L["Absolute damage absorption value on the unit, if 10,000 damage will be absorbed, it will show 10,000."],
	["incabsorb"]				= L["Shorten damage absorption, if 13,000 damage will be absorbed, it will show 13k."],
	["incabsorb:name"]			= L["If the unit has a damage absorption shield on them, it will show the absolute absorb value, otherwise the units name."],
	["hp:color"]				= L["Color code based on percentage of HP left on the unit, this works the same way as the color by health option. But for text instead of the entire bar."],
	["guild"]					= L["Show's the units guild name if they are in a guild."],
	["short:druidform"]			= L["Short version of [druidform], C = Cat, B = Bear, F = Flight and so on."],
	["druidform"]				= L["Returns the units current form if they are a druid, Cat for Cat Form, Moonkin for Moonkin and so on."],
	-- ["per:incheal"]			= L["..."], -- 12.0: Disabled
	["abs:incheal"]				= L["Absolute incoming heal value, if 10,000 healing is incoming it will show 10,000."],
	["incheal"]					= L["Shorten incoming heal value, if 13,000 healing is incoming it will show 13k."],
	["abs:healabsorb"]			= L["Absolute heal absorb value, if 16,000 healing will be absorbed, it will show 16,000."],
	["healabsorb"]				= L["Shorten heal absorb value, if 17,000 healing will be absorbed, it will show 17k."],
	["incheal:name"]			= L["If the unit has heals incoming, it will show the absolute incoming heal value, otherwise it will show the units name."],
	["smart:curmaxhp"]			= L["Smart number formating for [curmaxhp], numbers below 1,000,000 are left as is, numbers above 1,000,000 will use the short version such as 1m."],
	["smart:curmaxpp"]			= L["Smart number formating for [curmaxpp], numbers below 1,000,000 are left as is, numbers above 1,000,000 will use the short version such as 1m."],
	["pvp:time"]				= L["Shows how long until your PVP flag drops, will not show if the flag is manually on or you are in a hostile zone.|n|nThis will only work for yourself, you cannot use it to see the time left on your party or raid."],
	["afk:time"]				= L["Shows how long an unit has been AFK or DND."],
	["status:time"]				= L["Shows how long an unit has been offline."],
	["afk"]						= L["Shows AFK, DND or nothing depending on the units away status."],
	["cpoints"]					= L["Total number of combo points you have on your target."],
	["hpower"]					= L["Total number of active holy power."],
	["sshards"]					= L["Total number of active soul shards."],
	["smartlevel"]				= L["Smart level, returns Boss for bosses, +50 for a level 50 elite mob, or just 80 for a level 80."],
	["classification"]			= L["Units classification, Rare, Rare Elite, Elite, Boss or Minion nothing is shown if they aren't any of those."],
	["shortclassification"]		= L["Short classifications, R for Rare, R+ for Rare Elite, + for Elite, B for Boss or M for Minion nothing is shown if they aren't any of those."],
	["rare"]					= L["Returns Rare if the unit is a rare or rare elite mob."],
	["plus"]					= L["Returns + if the unit is an elite or rare elite mob."],
	["sex"]						= L["Returns the units sex."],
	["smartclass"]				= L["If the unit is a player then class is returned, if it's a NPC then the creature type."],
	["smartrace"]				= L["If the unit is a player then race is returned, if it's a NPC then the creature type."],
	["status"]					= L["Shows Offline, Dead, Ghost or nothing depending on the units current status."],
	["race"]					= L["Units race, Blood Elf, Tauren, Troll (unfortunately) and so on."],
	["level"]					= L["Level without any coloring."],
	["maxhp"]					= L["Max health, uses a short format, 17750 is formatted as 17.7k, values below 10000 are formatted as is."],
	["maxpp"]					= L["Max power, uses a short format, 16000 is formatted as 16k, values below 10000 are formatted as is."],
	["missinghp"]				= L["Amount of health missing, if none is missing nothing is shown. Uses a short format, -18500 is shown as -18.5k, values below 10000 are formatted as is."],
	["missingpp"]				= L["Amount of power missing,  if none is missing nothing is shown. Uses a short format, -13850 is shown as 13.8k, values below 10000 are formatted as is."],
	["name"]					= L["Unit name"],
	["server"]					= L["Unit server, if they are from your server then nothing is shown."],
	["surname"]					= L["Unit surname, empty when the game has no surnames."],
	["perhp"]					= L["Returns current health as a percentage, if the unit is dead or offline than that is shown instead."],
	["perpp"]					= L["Returns current power as a percentage."],
	["class"]					= L["Class name without coloring, use [classcolor][class][close] if you want the class name to be colored by class."],
	["classcolor"]				= L["Color code for the class, use [classcolor][class][close] if you want the class text to be colored by class"],
	["creature"]				= L["Creature type, returns Felguard if the unit is a Felguard, Wolf if it's a Wolf and so on."],
	["curhp"]					= L["Current health, uses a short format, 11500 is formatted as 11.5k, values below 10000 are formatted as is."],
	["curpp"]					= L["Current power, uses a short format, 12750 is formatted as 12.7k, values below 10000 are formatted as is."],
	["curmaxhp"]				= L["Current and maximum health, formatted as [curhp]/[maxhp], if the unit is dead or offline then that is shown instead."],
	["curmaxpp"]				= L["Current and maximum power, formatted as [curpp]/[maxpp]."],
	["levelcolor"]				= L["Returns the color code based off of the units level compared to yours. If you cannot attack them then no color is returned."],
	["lvldifficulty"]			= L["Level colored by the difficulty the game assigns to the unit for your character, like the default target frame. If you cannot attack them then no color is returned."],
	["def:name"]				= L["When the unit is missing health, the [missinghp] tag is shown, when they are at full health then the [name] tag is shown. This lets you see -1000 when they are missing 1000 HP, but their name when they are not missing any."],
	["faction"]					= L["Units alignment, Thrall will return Horde, Magni Bronzebeard will return Alliance."],
	["colorname"]				= L["Unit name colored by class.|n|nIn combat, shows uncolored name on enemy units."],
	["absolutepp"]				= L["Shows current and maximum power in absolute form, 18000 power will be showed as 18000 power."],
	["absolutehp"]				= L["Shows current and maximum health in absolute form, 17500 health will be showed as 17500 health."],
	["absmaxhp"]				= L["Shows maximum health in absolute form, 14000 health is showed as 14000 health."],
	["abscurhp"]				= L["Shows current health value in absolute form meaning 15000 health is shown as 15000."],
	["absmaxpp"]				= L["Shows maximum power in absolute form, 13000 power is showed as 13000 power."],
	["abscurpp"]				= L["Shows current power value in absolute form, 15000 power will be displayed as 1500 still."],
	["reactcolor"]				= L["Reaction color code, use [reactcolor][name][close] to color the units name by their reaction."],
	["dechp"]					= L["Shows the units health as a percentage rounded to the first decimal, meaning 61 out of 110 health is shown as 55.4%."],
	["abbrev:name"]				= L["Abbreviates unit names above 10 characters, \"Dark Rune Champion\" becomes \"D.R.Champion\" and \"Dark Rune Commoner\" becomes \"D.R.Commoner\".|n|nIn combat, shows full (non-abbreviated) name on enemy units."],
	["nsrt:name"]				= L["Unit name replaced by NSRT nickname if available. Falls back to the regular name if NSRT is not installed or no nickname is set."],
	["nsrt:colorname"]			= L["NSRT nickname colored by class. Falls back to the regular name if NSRT is not installed or no nickname is set.|n|nIn combat, shows uncolored name on enemy units."],
	["nsrt:abbrev:name"]		= L["Abbreviated NSRT nickname (if longer than 10 characters). Falls back to the regular name if NSRT is not installed or no nickname is set.|n|nIn combat, shows full (non-abbreviated) name on enemy units."],
	["group"]					= L["Shows current group number of the unit."],
	["close"]					= L["Closes a color code, prevents colors from showing up on text that you do not want it to."],
	["druid:curpp"]         	= string.format(L["Works the same as [%s], but this is only shown if the unit is in Cat or Bear form."], "currpp"),
	["druid:abscurpp"]      	= string.format(L["Works the same as [%s], but this is only shown if the unit is in Cat or Bear form."], "abscurpp"),
	["druid:curmaxpp"]			= string.format(L["Works the same as [%s], but this is only shown if the unit is in Cat or Bear form."], "curmaxpp"),
	["druid:absolutepp"]		= string.format(L["Works the same as [%s], but this is only shown if the unit is in Cat or Bear form."], "absolutepp"),
	["sec:curpp"]         		= string.format(L["Works the same as [%s], but always shows mana and is only shown if mana is a secondary power."], "curpp"),
	["sec:abscurpp"]      		= string.format(L["Works the same as [%s], but always shows mana and is only shown if mana is a secondary power."], "abscurpp"),
	["sec:curmaxpp"]			= string.format(L["Works the same as [%s], but always shows mana and is only shown if mana is a secondary power."], "curmaxpp"),
	["sec:absolutepp"]			= string.format(L["Works the same as [%s], but always shows mana and is only shown if mana is a secondary power."], "absolutepp"),
	["situation"]				= L["Returns text based on your threat situation with your target: Aggro for Aggro, High for being close to taking aggro, and Medium as a general warning to be wary."],
	["color:sit"]				= L["Returns a color code of the threat situation with your target: Red for Aggro, Orange for High threat and Yellow to be careful."],
	["scaled:threat"]			= L["Returns a scaled threat percent of your aggro on your current target, always 0 - 100%."],
	["general:sit"]				= L["Returns text based on your general threat situation on all units: Aggro for Aggro, High for being near to pulling aggro and Medium as a general warning."],
	["color:gensit"]			= L["Returns a color code of your general threat situation on all units: Red for Aggro, Orange for High threat and Yellow to watch out."],
	["unit:color:sit"]			= L["Returns the color code for the units threat situation in general: Red for Aggro, Orange for High threat and Yellow to watch out.|nThis cannot be used on target of target or focus target types of units."],
	["unit:situation"]			= L["Returns text based on the units general threat situation: Aggro for Aggro, High for being close to taking aggro, and Medium as a warning to be wary.|nThis cannot be used on target of target or focus target types of units."],
	["unit:color:aggro"]		= L["Same as [unit:color:sit] except it only returns red if the unit has aggro, rather than transiting from yellow -> orange -> red."],
	["color:aggro"]				= L["Same as [color:sit] except it only returns red if you have aggro, rather than transiting from yellow -> orange -> red."],
	["unit:raid:targeting"]		= L["How many people in your raid are targeting the unit, for example if you put this on yourself it will show how many people are targeting you. This includes you in the count!"] .. "|n|n" .. L["Works in a party or a raid. Inside dungeons, raids, arenas and battlegrounds only people targeting a friendly player can be counted, the text stays empty for an enemy or an NPC."],
	["unit:raid:assist"]		= L["How many people are assisting the unit, for example if you put this on yourself it will show how many people are targeting your target. This includes you in the count!"] .. "|n|n" .. L["Works in a party or a raid. Inside dungeons, raids, arenas and battlegrounds only people targeting a friendly player can be counted, the text stays empty for an enemy or an NPC."],
	["monk:chipoints"]			= L["How many Chi points you currently have."],
	["monk:stagger"]			= L["Shows the current staggered damage, if 12,000 damage is staggered, shows 12k."],
	["monk:abs:stagger"]		= L["Shows the absolute staggered damage, if 16,000 damage is staggered, shows 16,000."]
}

Tags.defaultNames = {
	["totem:timer"]				= L["Totem Timer"],
	["rune:timer"]				= L["Rune Timer"],
	["abs:incabsorb"]			= L["Damage absorption (Absolute)"],
	["incabsorb"]				= L["Damage absorption (Short)"],
	["incabsorb:name"]			= L["Damage absorption/Name"],
	-- ["per:incheal"]			= L["Incoming heal (Percent)"], -- 12.0: Disabled
	["incheal:name"]			= L["Incoming heal/Name"],
	["abs:healabsorb"]			= L["Heal Absorb (Absolute)"],
	["healabsorb"]				= L["Heal Absorb (Short)"],
	["unit:color:sit"]			= L["Unit colored situation"],
	["unit:situation"]			= L["Unit situation name"],
	["hp:color"]				= L["Health color"],
	["guild"]					= L["Guild name"],
	["druidform"]				= L["Druid form"],
	["short:druidform"]			= L["Druid form (Short)"],
	["abs:incheal"]				= L["Incoming heal (Absolute)"],
	["incheal"]					= L["Incoming heal (Short)"],
	["abbrev:name"]				= L["Name (Abbreviated)"],
	["nsrt:name"]				= L["Name (NSRT Nickname)"],
	["nsrt:colorname"]			= L["Name (NSRT Nickname/Class colored)"],
	["nsrt:abbrev:name"]		= L["Name (NSRT Nickname/Abbreviated)"],
	["smart:curmaxhp"]			= L["Cur/Max HP (Smart)"],
	["smart:curmaxpp"]			= L["Cur/Max PP (Smart)"],
	["pvp:time"]				= L["PVP timer"],
	["afk:time"]				= L["AFK timer"],
	["status:time"]				= L["Offline timer"],
	["afk"]						= L["AFK status"],
	["cpoints"]					= L["Combo points"],
	["hpower"]					= L["Holy power"],
	["sshards"]					= L["Soul shards"],
	["smartlevel"]				= L["Smart level"],
	["classification"]			= L["Classification"],
	["shortclassification"]		= L["Short classification"],
	["rare"]					= L["Rare indicator"],
	["plus"]					= L["Short elite indicator"],
	["sex"]						= L["Sex"],
	["smartclass"]				= L["Class (Smart)"],
	["smartrace"]				= L["Race (Smart)"],
	["status"]					= L["Status"],
	["race"]					= L["Race"],
	["level"]					= L["Level"],
	["maxhp"]					= L["Max HP (Short)"],
	["maxpp"]					= L["Max power (Short)"],
	["missinghp"]				= L["Missing HP (Short)"],
	["missingpp"]				= L["Missing power (Short)"],
	["name"]					= L["Unit name"],
	["server"]					= L["Unit server"],
	["surname"]					= L["Unit surname"],
	["perhp"]					= L["Percent HP"],
	["perpp"]					= L["Percent power"],
	["class"]					= L["Class"],
	["classcolor"]				= L["Class color tag"],
	["creature"]				= L["Creature type"],
	["curhp"]					= L["Current HP (Short)"],
	["curpp"]					= L["Current Power (Short)"],
	["curmaxhp"]				= L["Cur/Max HP (Short)"],
	["curmaxpp"]				= L["Cur/Max Power (Short)"],
	["levelcolor"]				= L["Level (Colored)"],
	["lvldifficulty"]			= L["Level (Colored by difficulty)"],
	["def:name"]				= L["Deficit/Unit Name"],
	["faction"]					= L["Unit faction"],
	["colorname"]				= L["Unit name (Class colored)"],
	["absolutepp"]				= L["Cur/Max power (Absolute)"],
	["absolutehp"]				= L["Cur/Max HP (Absolute)"],
	["absmaxhp"]				= L["Max HP (Absolute)"],
	["abscurhp"]				= L["Current HP (Absolute)"],
	["absmaxpp"]				= L["Max power (Absolute)"],
	["abscurpp"]				= L["Current power (Absolute)"],
	["reactcolor"]				= L["Reaction color tag"],
	["dechp"]					= L["Decimal percent HP"],
	["group"]					= L["Group number"],
	["close"]					= L["Close color"],
	["druid:curpp"]         	= L["Current power (Druid)"],
	["druid:abscurpp"]      	= L["Current power (Druid/Absolute)"],
	["druid:curmaxpp"]			= L["Cur/Max power (Druid)"],
	["druid:absolutepp"]		= L["Cur/Max power (Druid/Absolute)"],
	["sec:curpp"]         		= L["Current power (Secondary)"],
	["sec:abscurpp"]      		= L["Current power (Secondary/Absolute)"],
	["sec:curmaxpp"]			= L["Cur/Max power (Secondary)"],
	["sec:absolutepp"]			= L["Cur/Max power (Secondary/Absolute)"],
	["situation"]				= L["Threat situation"],
	["color:sit"]				= L["Color code for situation"],
	["scaled:threat"]			= L["Scaled threat percent"],
	["general:sit"]				= L["General threat situation"],
	["color:gensit"]			= L["Color code for general situation"],
	["color:aggro"]				= L["Color code on aggro"],
	["unit:color:aggro"]		= L["Unit color code on aggro"],
	["unit:raid:targeting"]		= L["Raid targeting unit"],
	["unit:raid:assist"]		= L["Raid assisting unit"],
	["monk:chipoints"]			= L["Chi Points"],
	["monk:stagger"]			= L["Stagger (Monk)"],
	["monk:abs:stagger"]		= L["Stagger (Monk/Absolute)"]
}

-- NSRT nickname callback, refresh nsrt tags when nicknames change
local nsrtFrame = CreateFrame("Frame")
nsrtFrame:RegisterEvent("PLAYER_LOGIN")
nsrtFrame:SetScript("OnEvent", function()
	if not NSAPI or not NSAPI.RegisterCallback then return end
	NSAPI:RegisterCallback("NSRT_NICKNAME_UPDATED", function()
		for fontString in pairs(regFontStrings) do
			if fontString.UpdateTags then
				fontString:UpdateTags()
			end
		end
	end, Tags)
end)

-- List of event types
Tags.eventType = {
	["UNIT_POWER_FREQUENT"] = "power",
	["UNIT_MAXPOWER"] = "power",
	["UNIT_ABSORB_AMOUNT_CHANGED"] = "health",
	["UNIT_HEALTH"] = "health",
	["UNIT_MAXHEALTH"] = "health",
	["GROUP_ROSTER_UPDATE"] = "unitless",
	["RAID_TARGET_UPDATE"] = "unitless",
	["PLAYER_TARGET_CHANGED"] = "unitless",
	["PARTY_LEADER_CHANGED"] = "unitless",
	["PLAYER_ENTERING_WORLD"] = "unitless",
	["PLAYER_REGEN_DISABLED"] = "unitless",
	["PLAYER_REGEN_ENABLED"] = "unitless",
	["PLAYER_XP_UPDATE"] = "unitless",
	["PLAYER_TOTEM_UPDATE"] = "unitless",
	["UPDATE_SHAPESHIFT_FORM"] = "unitless",
	["PLAYER_LEVEL_UP"] = "unitless",
	["UPDATE_EXHAUSTION"] = "unitless",
	["PLAYER_UPDATE_RESTING"] = "unitless",
	["UNIT_COMBO_POINTS"] = "unitless",
	["PARTY_LOOT_METHOD_CHANGED"] = "unitless",
	["READY_CHECK"] = "unitless",
	["READY_CHECK_FINISHED"] = "unitless",
	["RUNE_POWER_UPDATE"] = "unitless",
	["RUNE_TYPE_UPDATE"] = "unitless",
	["UPDATE_FACTION"] = "unitless",
}

-- Tag groups that have a special filter that can't be used on certain units, like the threat API's
Tags.unitBlacklist = {
	["threat"]	= "%w+target",
}

-- Single tags that can only be used on a single unit
Tags.unitRestrictions = {
	["pvp:time"] = "player",
	["totem:timer"] = "player",
	["rune:timer"] = "player"
}

Tags.anchorRestriction = {
	["totem:timer"] = "$totemBar",
	["rune:timer"] = "$runeBar"
}

-- Event scanner to automatically figure out what events a tag will need
local function loadAPIEvents()
	if( Tags.APIEvents ) then return end
	Tags.APIEvents = {
		["InCombatLockdown"]		= "PLAYER_REGEN_ENABLED PLAYER_REGEN_DISABLED",
		["UnitLevel"]				= "UNIT_LEVEL UNIT_FACTION",
		["UnitBattlePetLevel"]		= "UNIT_LEVEL UNIT_FACTION",
		["UnitName"]				= "UNIT_NAME_UPDATE",
		["UnitClassification"]		= "UNIT_CLASSIFICATION_CHANGED",
		["UnitFactionGroup"]		= "UNIT_FACTION PLAYER_FLAGS_CHANGED",
		["UnitHealth%("]			= "UNIT_HEALTH",
		["UnitHealthMax"]			= "UNIT_MAXHEALTH",
		["UnitPower%("]				= "UNIT_POWER_FREQUENT",
		["UnitPowerMax"]			= "UNIT_MAXPOWER",
		["UnitPowerType"]			= "UNIT_DISPLAYPOWER",
		["UnitIsDead"]				= "UNIT_HEALTH",
		["UnitIsGhost"]				= "UNIT_HEALTH",
		["UnitIsConnected"]			= "UNIT_HEALTH UNIT_CONNECTION",
		["UnitIsAFK"]				= "PLAYER_FLAGS_CHANGED",
		["UnitIsDND"]				= "PLAYER_FLAGS_CHANGED",
		["UnitIsPVP"]				= "PLAYER_FLAGS_CHANGED UNIT_FACTION",
		["UnitIsGroupLeader"]		= "PARTY_LEADER_CHANGED GROUP_ROSTER_UPDATE",
		["UnitIsPVPFreeForAll"]		= "PLAYER_FLAGS_CHANGED UNIT_FACTION",
		["UnitCastingInfo"]			= "UNIT_SPELLCAST_START UNIT_SPELLCAST_STOP UNIT_SPELLCAST_FAILED UNIT_SPELLCAST_INTERRUPTED UNIT_SPELLCAST_DELAYED",
		["UnitChannelInfo"]			= "UNIT_SPELLCAST_CHANNEL_START UNIT_SPELLCAST_CHANNEL_STOP UNIT_SPELLCAST_CHANNEL_INTERRUPTED UNIT_SPELLCAST_CHANNEL_UPDATE",
		["GetAuraDataByIndex"]		= "UNIT_AURA",
		["GetBuffDataByIndex"]		= "UNIT_AURA",
		["GetDebuffDataByIndex"]	= "UNIT_AURA",
		["UnitAuraBySpell"]			= "UNIT_AURA",
		["UnitXPMax"]				= "UNIT_PET_EXPERIENCE PLAYER_XP_UPDATE PLAYER_LEVEL_UP",
		["UnitGetTotalAbsorbs"]		= "UNIT_ABSORB_AMOUNT_CHANGED",
		["UnitXP%("]				= "UNIT_PET_EXPERIENCE PLAYER_XP_UPDATE PLAYER_LEVEL_UP",
		["GetTotemInfo"]			= "PLAYER_TOTEM_UPDATE",
		["GetXPExhaustion"]			= "UPDATE_EXHAUSTION",
		["GetWatchedFactionInfo"]	= "UPDATE_FACTION",
		["GetRuneCooldown"]			= "RUNE_POWER_UPDATE",
		["GetRuneType"]				= "RUNE_TYPE_UPDATE",
		["GetRaidTargetIndex"]		= "RAID_TARGET_UPDATE",
		["GetComboPoints"]			= "UNIT_POWER_FREQUENT",
		["GetNumSubgroupMembers"]	= "GROUP_ROSTER_UPDATE",
		["GetNumGroupMembers"]		= "GROUP_ROSTER_UPDATE",
		["GetRaidRosterInfo"]		= "GROUP_ROSTER_UPDATE",
		["GetReadyCheckStatus"]		= "READY_CHECK READY_CHECK_CONFIRM READY_CHECK_FINISHED",
		["GetLootMethod"]			= "PARTY_LOOT_METHOD_CHANGED",
		["GetThreatStatusColor"]	= "UNIT_THREAT_SITUATION_UPDATE",
		["UnitThreatSituation"]		= "UNIT_THREAT_SITUATION_UPDATE",
		["UnitDetailedThreatSituation"] = "UNIT_THREAT_SITUATION_UPDATE",
	}
end

-- Scan the actual tag code to find the events it uses
local alreadyScanned = {}
function Tags:IdentifyEvents(code, parentTag)
	-- Already scanned this tag, prevents infinite recursion
	if( parentTag and alreadyScanned[parentTag] ) then
		return ""
	-- Flagged that we already took care of this
	elseif( parentTag ) then
		alreadyScanned[parentTag] = true
	else
		for k in pairs(alreadyScanned) do alreadyScanned[k] = nil end
		loadAPIEvents()
	end

	-- Scan our function list to see what APIs are used
	local eventList = ""
	for func, events in pairs(self.APIEvents) do
		if( string.match(code, func) ) then
			eventList = eventList .. events .. " "
		end
	end

	-- Scan if they use any tags, if so we need to check them as well to see what content is used
	for tag in string.gmatch(code, "tagFunc%.(%w+)%(") do
		local c = ShadowUF.Tags.defaultTags[tag] or ShadowUF.db.profile.tags[tag] and ShadowUF.db.profile.tags[tag].func
		eventList = eventList .. " " .. self:IdentifyEvents(c, tag)
	end

	-- Remove any duplicate events
	if( not parentTag ) then
		local tagEvents = {}
		for event in string.gmatch(string.trim(eventList), "%S+") do
			tagEvents[event] = true
		end

		eventList = ""
		for event in pairs(tagEvents) do
			eventList = eventList .. event .. " "
		end
	end

	-- And give them our nicely outputted data
	return string.trim(eventList or "")
end


-- Checker function, makes sure tags are all happy
--[==[@debug@
function Tags:Verify()
	local fine = true
	for tag, events in pairs(self.defaultEvents) do
		if( not self.defaultTags[tag] ) then
			print(string.format("Found event for %s, but no tag associated with it.", tag))
			fine = nil
		end
	end

	for tag, data in pairs(self.defaultTags) do
		if( not self.defaultTags[tag] ) then
			print(string.format("Found tag for %s, but no event associated with it.", tag))
			fine = nil
		end

		if( not self.defaultHelp[tag] ) then
			print(string.format("Found tag for %s, but no help text associated with it.", tag))
			fine = nil
		end

		if( not self.defaultNames[tag] ) then
			print(string.format("Found tag for %s, but no name associated with it.", tag))
			fine = nil
		end

		if( not self.defaultCategories[tag] ) then
			print(string.format("Found tag for %s, but no category associated with it.", tag))
			fine = nil
		end

		local funct, msg = loadstring("return " .. data)
		if( not funct and msg ) then
			print(string.format("Failed to load tag %s.", tag))
			print(msg)
			fine = nil
		else
			funct("player")
		end
	end

	if( fine ) then
		print("Verified tags, everything is fine.")
	end
end
--@end-debug@]==]
