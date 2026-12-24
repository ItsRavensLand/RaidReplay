--[[--------------------------------------------------------------------------
	RaidReplay — Ultra-Light 2D Raid & Dungeon (DG) Fight Recorder
	WotLK 3.3.5a (Interface 30300, Lua 5.1) • Council of Nerds

	Zero UI overhead during combat. Samples group (x, y) + HP% at 4 Hz into
	flat compact strings and logs deaths, revives, boss casts (with cast time),
	big AoE hits, Bloodlust/Heroism, and iconic WotLK Raid & DG mechanics.
--------------------------------------------------------------------------]]

local ADDON_NAME = ...
local RR = {}
_G.RaidReplay = RR

local floor, max, min = math.floor, math.max, math.min
local format, lower = string.format, string.lower
local tinsert, tremove, tconcat = table.insert, table.remove, table.concat
local band = bit.band

local SAMPLE_INTERVAL   = 0.25   -- 4 Hz position/HP snapshots
local MAX_SAVED_FIGHTS  = 25
local BIG_HIT_THRESHOLD = 1800   -- Log hits >= 1800 dmg for floating combat numbers
local END_GRACE_SEC     = 4.5    -- Wait after combat drops before finalizing fight

local COMBATLOG_OBJECT_AFFILIATION_MINE  = 0x00000001
local COMBATLOG_OBJECT_AFFILIATION_PARTY = 0x00000002
local COMBATLOG_OBJECT_AFFILIATION_RAID  = 0x00000004
local COMBATLOG_OBJECT_TYPE_PLAYER       = 0x00000400
local COMBATLOG_OBJECT_REACTION_HOSTILE  = 0x00000040
local GROUP_MASK = COMBATLOG_OBJECT_AFFILIATION_MINE + COMBATLOG_OBJECT_AFFILIATION_PARTY + COMBATLOG_OBJECT_AFFILIATION_RAID

-- O(1) lookup of iconic WotLK 3.3.5a Raid & 5-man DG mechanics (debuffs to highlight on players)
local TRACKED_DEBUFFS = {
	-- Icecrown Citadel
	["Defile"] = true,
	["Necrotic Plague"] = true,
	["Infest"] = true,
	["Harvest Soul"] = true,
	["Frost Beacon"] = true,
	["Unchained Magic"] = true,
	["Instability"] = true,
	["Ice Tomb"] = true,
	["Chilled to the Bone"] = true,
	["Pact of the Darkfallen"] = true,
	["Swarming Shadows"] = true,
	["Essence of the Blood Queen"] = true,
	["Frenzied Bloodthirst"] = true,
	["Boiling Blood"] = true,
	["Mark of the Fallen Champion"] = true,
	["Impaled"] = true,
	["Coldflame"] = true,
	["Mutated Infection"] = true,
	["Gas Spore"] = true,
	["Vile Gas"] = true,
	["Unbound Plague"] = true,
	["Malleable Goo"] = true,
	["Gaseous Bloat"] = true,
	["Volatile Ooze Adhesive"] = true,
	["Shadow Prison"] = true,
	-- Ruby Sanctum
	["Fiery Combustion"] = true,
	["Soul Consumption"] = true,
	-- Trial of the Crusader / VoA / Ulduar / Naxx / Onyxia / DG
	["Legion Flame"] = true,
	["Incinerate Flesh"] = true,
	["Penetrating Cold"] = true,
	["Snobolled!"] = true,
	["Pursued by Anub'arak"] = true,
	["Frozen Orb"] = true,
	["Gravity Bomb"] = true,
	["Searing Light"] = true,
	["Frost Blast"] = true,
	["Hoarfrost"] = true,
	["Overlord's Brand"] = true,
	["Mirrored Soul"] = true,
}

local LUST_SPELLS = {
	[2825]  = "Bloodlust",
	[32182] = "Heroism",
}

local db = nil
local isRecording = false
local isManualRec = false
local currentFight = nil
local fightStart = 0
local sampleAccum = 0
local combatEndAt = nil

local nameToIdx = {}
local guidToIdx = {}
local petGuidToOwnerIdx = {}
local lastHitByIdx = {}
local dmgDoneByIdx = {}
local dmgTakenByIdx = {}
local healDoneByIdx = {}
local interruptsByIdx = {}
local dispelsByIdx = {}
local statTickCounter = 0
local scratchParts = {}
local scratchStatParts = {}
local recDot = nil

local function PrintMsg(msg)
	DEFAULT_CHAT_FRAME:AddMessage("|cff00e5ff[RaidReplay]|r " .. tostring(msg))
end

local function EnsureRecDot()
	if recDot then return recDot end
	local f = CreateFrame("Frame", "RaidReplayRecIndicator", UIParent)
	f:SetSize(74, 20)
	f:SetPoint("TOP", UIParent, "TOP", 0, -14)
	f:SetFrameStrata("HIGH")
	f:SetBackdrop({
		bgFile = "Interface\\Buttons\\WHITE8X8",
		edgeFile = "Interface\\Buttons\\WHITE8X8",
		tile = false,
		edgeSize = 1,
		insets = { left = 0, right = 0, top = 0, bottom = 0 },
	})
	f:SetBackdropColor(0.08, 0.04, 0.05, 0.88)
	f:SetBackdropBorderColor(0.85, 0.20, 0.22, 0.95)

	local dot = f:CreateTexture(nil, "ARTWORK")
	dot:SetSize(8, 8)
	dot:SetPoint("LEFT", f, "LEFT", 7, 0)
	dot:SetTexture("Interface\\Buttons\\WHITE8X8")
	dot:SetVertexColor(1, 0.22, 0.22, 1)

	local fs = f:CreateFontString(nil, "OVERLAY")
	fs:SetFont("Fonts\\FRIZQT__.TTF", 10, "OUTLINE")
	fs:SetPoint("LEFT", dot, "RIGHT", 6, 0)
	fs:SetText("REC 0:00")
	fs:SetTextColor(1, 0.88, 0.88)
	f.fs = fs

	f:Hide()
	recDot = f
	return f
end

local function StripRealm(name)
	if not name then return "Unknown" end
	return (name:match("^([^%-]+)")) or name
end

local function EscapeField(s)
	if not s then return "" end
	return tostring(s):gsub("[|;,\r\n]", " ")
end

-- Instance & Boss Detection (3.3.5a Native) -------------------------

local function GetGroupMode()
	local inInst, instType = IsInInstance()
	if inInst then
		if instType == "raid" then return "RAID" end
		if instType == "party" then return "DG" end
		if instType == "pvp" then return "BG" end
		if instType == "arena" then return "ARENA" end
	end
	if GetNumRaidMembers() > 0 then return "RAID" end
	if GetNumPartyMembers() > 0 then return "DG" end
	return "SOLO"
end

local function IsBossUnit(unit)
	if not unit or not UnitExists(unit) or not UnitCanAttack("player", unit) then
		return false
	end
	local cls = UnitClassification(unit)
	if cls == "worldboss" then return true end
	local lvl = UnitLevel(unit)
	if lvl == -1 then return true end
	local inInst, instType = IsInInstance()
	if inInst and instType == "party" and cls == "elite" then
		local pLvl = UnitLevel("player") or 80
		if lvl and lvl >= (pLvl + 2) and (UnitHealthMax(unit) or 0) >= 120000 then
			return true
		end
	end
	return false
end

local function FindActiveBossUnit()
	for i = 1, 4 do
		local u = "boss" .. i
		if UnitExists(u) and not UnitIsDead(u) then
			return u
		end
	end
	if IsBossUnit("target") and UnitAffectingCombat("target") then return "target" end
	if IsBossUnit("focus") and UnitAffectingCombat("focus") then return "focus" end

	local numRaid = GetNumRaidMembers()
	if numRaid > 0 then
		for i = 1, numRaid do
			local u = "raid" .. i .. "target"
			if IsBossUnit(u) and UnitAffectingCombat(u) then
				return u
			end
		end
	else
		local numParty = GetNumPartyMembers()
		for i = 1, numParty do
			local u = "party" .. i .. "target"
			if IsBossUnit(u) and UnitAffectingCombat(u) then
				return u
			end
		end
	end
	return nil
end

local function IsAnyoneInGroupInCombat()
	if UnitAffectingCombat("player") then return true end
	local numRaid = GetNumRaidMembers()
	if numRaid > 0 then
		for i = 1, numRaid do
			if UnitAffectingCombat("raid" .. i) then return true end
		end
	else
		local numParty = GetNumPartyMembers()
		for i = 1, numParty do
			if UnitAffectingCombat("party" .. i) then return true end
		end
	end
	return false
end

-- Roster Snapshot ---------------------------------------------------

local function AddRosterUnit(unit, roster)
	if not UnitExists(unit) then return nil end
	local name = StripRealm(UnitName(unit))
	if nameToIdx[name] then return nameToIdx[name] end

	local _, classFile = UnitClass(unit)
	local guid = UnitGUID(unit) or ""
	local maxHP = UnitHealthMax(unit) or 1
	local isTank, isHeal = false, false
	if UnitGroupRolesAssigned then
		isTank, isHeal = UnitGroupRolesAssigned(unit)
	end
	local role = isTank and "TANK" or (isHeal and "HEAL" or "DPS")

	local idx = #roster + 1
	roster[idx] = {
		n = name,
		c = classFile or "WARRIOR",
		r = role,
		m = maxHP,
	}
	nameToIdx[name] = idx
	if guid ~= "" then guidToIdx[guid] = idx end
	return idx
end

local function RefreshPetGuidMap()
	local numRaid = GetNumRaidMembers()
	if numRaid > 0 then
		for i = 1, numRaid do
			local idx = nameToIdx[StripRealm(UnitName("raid" .. i))]
			if idx then
				local pGuid = UnitGUID("raidpet" .. i)
				if pGuid and pGuid ~= "" then petGuidToOwnerIdx[pGuid] = idx end
			end
		end
	else
		local pIdx = nameToIdx[StripRealm(UnitName("player"))]
		if pIdx then
			local g1 = UnitGUID("pet")
			if g1 and g1 ~= "" then petGuidToOwnerIdx[g1] = pIdx end
			local g2 = UnitGUID("vehicle")
			if g2 and g2 ~= "" then petGuidToOwnerIdx[g2] = pIdx end
		end
		local numParty = GetNumPartyMembers()
		for i = 1, numParty do
			local idx = nameToIdx[StripRealm(UnitName("party" .. i))]
			if idx then
				local pGuid = UnitGUID("party" .. i .. "pet")
				if pGuid and pGuid ~= "" then petGuidToOwnerIdx[pGuid] = idx end
			end
		end
	end
end

local function ResolveGroupIdx(guid, name)
	if guid then
		local idx = guidToIdx[guid] or petGuidToOwnerIdx[guid]
		if idx then return idx end
	end
	if name then
		return nameToIdx[StripRealm(name)]
	end
	return nil
end

local function BuildRoster()
	nameToIdx = {}
	guidToIdx = {}
	petGuidToOwnerIdx = {}
	lastHitByIdx = {}
	dmgDoneByIdx = {}
	dmgTakenByIdx = {}
	healDoneByIdx = {}
	interruptsByIdx = {}
	dispelsByIdx = {}
	statTickCounter = 0
	local roster = {}

	local numRaid = GetNumRaidMembers()
	if numRaid > 0 then
		for i = 1, numRaid do
			AddRosterUnit("raid" .. i, roster)
		end
	else
		AddRosterUnit("player", roster)
		local numParty = GetNumPartyMembers()
		for i = 1, numParty do
			AddRosterUnit("party" .. i, roster)
		end
	end
	RefreshPetGuidMap()
	return roster
end

-- Recording Lifecycle -----------------------------------------------

local driver = CreateFrame("Frame")

local function ResolveBossTargetIdx(bossUnit)
	if not bossUnit or not UnitExists(bossUnit) then return 0 end
	local bTarget = bossUnit .. "target"
	if UnitExists(bTarget) then
		local tName = StripRealm(UnitName(bTarget))
		if nameToIdx[tName] then
			return nameToIdx[tName]
		end
		-- Handle vehicles (e.g. Oculus Drakes, Malygos, Flame Leviathan) & pets
		if UnitIsUnit(bTarget, "vehicle") or UnitIsUnit(bTarget, "pet") then
			local pIdx = nameToIdx[StripRealm(UnitName("player"))]
			if pIdx then return pIdx end
		end
		local numRaid = GetNumRaidMembers()
		if numRaid > 0 then
			for i = 1, numRaid do
				local petU = "raidpet" .. i
				if UnitExists(petU) and UnitIsUnit(bTarget, petU) then
					local idx = nameToIdx[StripRealm(UnitName("raid" .. i))]
					if idx then return idx end
				end
			end
		else
			local numParty = GetNumPartyMembers()
			for i = 1, numParty do
				local petU = "party" .. i .. "pet"
				if UnitExists(petU) and UnitIsUnit(bTarget, petU) then
					local idx = nameToIdx[StripRealm(UnitName("party" .. i))]
					if idx then return idx end
				end
			end
		end
	end
	-- Fallback: highest-threat party/raid member tanking the boss
	if UnitThreatSituation then
		local numRaid = GetNumRaidMembers()
		if numRaid > 0 then
			for i = 1, numRaid do
				local u = "raid" .. i
				if UnitExists(u) and UnitThreatSituation(u, bossUnit) == 3 then
					local idx = nameToIdx[StripRealm(UnitName(u))]
					if idx then return idx end
				end
			end
		else
			local units = { "player", "party1", "party2", "party3", "party4" }
			for i = 1, #units do
				local u = units[i]
				if UnitExists(u) and UnitThreatSituation(u, bossUnit) == 3 then
					local idx = nameToIdx[StripRealm(UnitName(u))]
					if idx then return idx end
				end
			end
		end
	end
	return 0
end

local function SampleUnitThreatPct(unit, petUnit, bossUnit)
	if not bossUnit or not UnitExists(bossUnit) or not UnitDetailedThreatSituation then return 0 end
	local isTanking, _, pct = UnitDetailedThreatSituation(unit, bossUnit)
	if isTanking then return 100 end
	if pct and pct > 0 then return floor(min(100, pct) + 0.5) end
	if petUnit and UnitExists(petUnit) then
		local pTank, _, pPct = UnitDetailedThreatSituation(petUnit, bossUnit)
		if pTank then return 100 end
		if pPct and pPct > 0 then return floor(min(100, pPct) + 0.5) end
	end
	return 0
end

local function RecordStatSnapshot(t, bossUnit, tankIdx)
	if not currentFight then return end
	RefreshPetGuidMap()
	local sCount = 0
	local numRaid = GetNumRaidMembers()
	if numRaid > 0 then
		for i = 1, numRaid do
			local u = "raid" .. i
			local idx = nameToIdx[StripRealm(UnitName(u))]
			if idx then
				local thr = SampleUnitThreatPct(u, "raidpet" .. i, bossUnit)
				if idx == tankIdx and thr == 0 then thr = 100 end
				sCount = sCount + 1
				scratchStatParts[sCount] = format("%d:%d,%d,%d,%d",
					idx,
					floor(dmgDoneByIdx[idx] or 0),
					floor(dmgTakenByIdx[idx] or 0),
					floor(healDoneByIdx[idx] or 0),
					thr)
			end
		end
	else
		local units = { "player", "party1", "party2", "party3", "party4" }
		local pets = { "vehicle", "party1pet", "party2pet", "party3pet", "party4pet" }
		for i = 1, #units do
			local u = units[i]
			if UnitExists(u) then
				local idx = nameToIdx[StripRealm(UnitName(u))]
				if idx then
					local pU = (i == 1 and UnitExists("vehicle")) and "vehicle" or (i == 1 and "pet" or pets[i])
					local thr = SampleUnitThreatPct(u, pU, bossUnit)
					if idx == tankIdx and thr == 0 then thr = 100 end
					sCount = sCount + 1
					scratchStatParts[sCount] = format("%d:%d,%d,%d,%d",
						idx,
						floor(dmgDoneByIdx[idx] or 0),
						floor(dmgTakenByIdx[idx] or 0),
						floor(healDoneByIdx[idx] or 0),
						thr)
				end
			end
		end
	end
	for i = sCount + 1, #scratchStatParts do
		scratchStatParts[i] = nil
	end
	if sCount > 0 then
		currentFight.statTicks[#currentFight.statTicks + 1] = format("%.1f|%s", t, tconcat(scratchStatParts, ";"))
	end
end

local function SampleTick()
	if not isRecording or not currentFight then return end
	local now = GetTime()
	local t = floor((now - fightStart) * 10 + 0.5) / 10

	local bossUnit = FindActiveBossUnit()
	local bossHP = currentFight._lastBossHP or 100
	local tankIdx = currentFight._lastTankIdx or 0

	if bossUnit and UnitExists(bossUnit) then
		local bName = UnitName(bossUnit)
		if bName and (currentFight.boss == "Encounter" or currentFight.boss == "Manual Recording") then
			currentFight.boss = bName
		end
		local bMax = UnitHealthMax(bossUnit) or 0
		if bMax > 0 then
			bossHP = floor((UnitHealth(bossUnit) / bMax) * 1000 + 0.5) / 10
		end
		local resolvedTank = ResolveBossTargetIdx(bossUnit)
		if resolvedTank > 0 then
			tankIdx = resolvedTank
		end
		currentFight._lastBossHP = bossHP
		currentFight._lastTankIdx = tankIdx
	end

	local pCount = 0
	local numRaid = GetNumRaidMembers()
	if numRaid > 0 then
		for i = 1, numRaid do
			local u = "raid" .. i
			local idx = nameToIdx[StripRealm(UnitName(u))]
			if idx then
				local x, y = GetPlayerMapPosition(u)
				local xi = floor((x or 0) * 10000 + 0.5)
				local yi = floor((y or 0) * 10000 + 0.5)
				local hp = 0
				if not UnitIsDeadOrGhost(u) then
					local mh = UnitHealthMax(u) or 1
					hp = mh > 0 and floor((UnitHealth(u) / mh) * 100 + 0.5) or 0
				end
				pCount = pCount + 1
				scratchParts[pCount] = format("%d:%d,%d,%d", idx, xi, yi, hp)
			end
		end
	else
		local units = { "player", "party1", "party2", "party3", "party4" }
		for i = 1, #units do
			local u = units[i]
			if UnitExists(u) then
				local idx = nameToIdx[StripRealm(UnitName(u))]
				if idx then
					local x, y = GetPlayerMapPosition(u)
					local xi = floor((x or 0) * 10000 + 0.5)
					local yi = floor((y or 0) * 10000 + 0.5)
					local hp = 0
					if not UnitIsDeadOrGhost(u) then
						local mh = UnitHealthMax(u) or 1
						hp = mh > 0 and floor((UnitHealth(u) / mh) * 100 + 0.5) or 0
					end
					pCount = pCount + 1
					scratchParts[pCount] = format("%d:%d,%d,%d", idx, xi, yi, hp)
				end
			end
		end
	end

	for i = pCount + 1, #scratchParts do
		scratchParts[i] = nil
	end

	local line = format("%.1f|%.1f|%d|%s", t, bossHP, tankIdx, tconcat(scratchParts, ";"))
	currentFight.ticks[#currentFight.ticks + 1] = line

	-- Sample combat stats (Damage Done / Taken / Healing Done / Threat %) at 1 Hz
	statTickCounter = statTickCounter + 1
	if statTickCounter == 1 or (statTickCounter % 4) == 0 then
		RecordStatSnapshot(t, bossUnit, tankIdx)
	end

	if RR.UpdateRecTimer then
		RR:UpdateRecTimer(floor(now - fightStart))
	elseif recDot and recDot:IsShown() then
		local sec = floor(now - fightStart)
		recDot.fs:SetText(format("REC %d:%02d", floor(sec / 60), sec % 60))
	end
end

local function OnRecordUpdate(_, elapsed)
	sampleAccum = sampleAccum + elapsed
	if sampleAccum >= SAMPLE_INTERVAL then
		sampleAccum = sampleAccum - SAMPLE_INTERVAL
		SampleTick()

		if not isManualRec then
			if IsAnyoneInGroupInCombat() then
				combatEndAt = nil
			else
				if not combatEndAt then
					combatEndAt = GetTime()
				elseif (GetTime() - combatEndAt) >= END_GRACE_SEC then
					RR:StopRecording(false)
				end
			end
		end
	end
end

function RR:StartRecording(label, manual)
	if isRecording then return end
	if not db then return end

	if not (WorldMapFrame and WorldMapFrame:IsShown()) then
		SetMapToCurrentZone()
	end

	local mode = GetGroupMode()
	local bossUnit = FindActiveBossUnit()
	local bossName = (label and label ~= "" and label)
		or (bossUnit and UnitName(bossUnit))
		or (manual and "Manual Recording" or "Encounter")

	local _, _, diff = GetInstanceInfo()
	local zoneName = GetRealZoneText() or GetZoneText() or "Unknown"
	local areaID = GetCurrentMapAreaID and GetCurrentMapAreaID() or 0
	local floorLvl = GetCurrentMapDungeonLevel and GetCurrentMapDungeonLevel() or 0
	local mapFile = GetMapInfo and GetMapInfo() or ""

	fightStart = GetTime()
	sampleAccum = 0
	combatEndAt = nil
	isRecording = true
	isManualRec = manual and true or false

	currentFight = {
		id = time(),
		ts = date("%Y-%m-%d %H:%M:%S"),
		mode = mode,
		zone = zoneName,
		areaID = areaID,
		floor = floorLvl,
		mapFile = mapFile,
		diff = diff or 0,
		boss = bossName,
		result = "IN_PROGRESS",
		duration = 0,
		deaths = 0,
		roster = BuildRoster(),
		ticks = {},
		statTicks = {},
		totals = {},
		events = {},
		_lastBossHP = 100,
		_lastTankIdx = 0,
	}

	SampleTick()
	driver:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
	driver:SetScript("OnUpdate", OnRecordUpdate)

	if RR.RefreshUI then
		RR:RefreshUI()
	else
		local dot = EnsureRecDot()
		dot.fs:SetText("REC 0:00")
		dot:Show()
	end

	PrintMsg(format("Recording started: |cffffd100%s|r (%s — %s)", bossName, mode, zoneName))
end

function RR:StopRecording(manualStop)
	if not isRecording or not currentFight then return end

	driver:UnregisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
	driver:SetScript("OnUpdate", nil)
	if recDot then recDot:Hide() end

	local dur = floor((GetTime() - fightStart) * 10 + 0.5) / 10
	currentFight.duration = dur

	-- Final 1 Hz stats snapshot + per-player summary totals
	RecordStatSnapshot(dur, FindActiveBossUnit(), currentFight._lastTankIdx or 0)
	local totals = {}
	for i = 1, #(currentFight.roster or {}) do
		totals[i] = format("%d,%d,%d,%d,%d",
			floor(dmgDoneByIdx[i] or 0),
			floor(dmgTakenByIdx[i] or 0),
			floor(healDoneByIdx[i] or 0),
			interruptsByIdx[i] or 0,
			dispelsByIdx[i] or 0)
	end
	currentFight.totals = totals

	if manualStop then
		currentFight.result = (currentFight._bossDied or (currentFight._lastBossHP and currentFight._lastBossHP <= 1.0)) and "KILL" or "MANUAL"
	else
		currentFight.result = (currentFight._bossDied or (currentFight._lastBossHP and currentFight._lastBossHP <= 1.5)) and "KILL" or "WIPE"
	end

	currentFight._lastBossHP = nil
	currentFight._lastTankIdx = nil
	currentFight._bossDied = nil

	if not isManualRec and dur < 5.0 then
		currentFight = nil
		isRecording = false
		isManualRec = false
		if RR.RefreshUI then RR:RefreshUI() end
		return
	end

	db.fights = db.fights or {}
	tinsert(db.fights, 1, currentFight)
	while #db.fights > MAX_SAVED_FIGHTS do
		tremove(db.fights)
	end

	PrintMsg(format("Saved |cffffd100%s|r (%s, %.1fs, %d deaths, %d ticks). Type |cff00ff88/reload|r to flush to disk.",
		currentFight.boss, currentFight.result, dur, currentFight.deaths, #currentFight.ticks))

	currentFight = nil
	isRecording = false
	isManualRec = false
	if RR.RefreshUI then RR:RefreshUI() end
end

-- Public State Accessors for RaidReplayUI.lua -----------------------

function RR:GetDB()
	return db
end

function RR:GetMaxFights()
	return MAX_SAVED_FIGHTS
end

function RR:IsRecording()
	return isRecording, currentFight, fightStart
end

function RR:DeleteFight(index)
	if not db or not db.fights or not db.fights[index] then return end
	local f = tremove(db.fights, index)
	PrintMsg(format("Deleted |cffffd100%s|r.", f and f.boss or "fight"))
	if RR.RefreshUI then RR:RefreshUI() end
end

function RR:ClearFights()
	if not db then return end
	db.fights = {}
	PrintMsg("Cleared all saved fight recordings.")
	if RR.RefreshUI then RR:RefreshUI() end
end

function RR:ToggleAutoRaid()
	if not db then return end
	db.autoRaid = not db.autoRaid
	PrintMsg("Auto-record Raids: " .. (db.autoRaid and "|cff33ff66ON|r" or "|cffff5555OFF|r"))
	if RR.RefreshUI then RR:RefreshUI() end
end

function RR:ToggleAutoDG()
	if not db then return end
	db.autoDG = not db.autoDG
	PrintMsg("Auto-record 5-man Dungeons (DG): " .. (db.autoDG and "|cff33ff66ON|r" or "|cffff5555OFF|r"))
	if RR.RefreshUI then RR:RefreshUI() end
end

function RR:TogglePill()
	if not db then return end
	db.showPill = not db.showPill
	if RR.RefreshUI then RR:RefreshUI() end
end

-- Combat Log Event Handler (3.3.5a direct args) ---------------------

local function HandleCLEU(timestamp, subEvent, srcGUID, srcName, srcFlags, dstGUID, dstName, dstFlags, ...)
	if not isRecording or not currentFight then return end
	local t = floor((GetTime() - fightStart) * 10 + 0.5) / 10

	if subEvent == "SPELL_DAMAGE" or subEvent == "SPELL_PERIODIC_DAMAGE" or subEvent == "RANGE_DAMAGE" or subEvent == "DAMAGE_SHIELD" then
		local spellId, spellName, _, amount = ...
		if amount and amount > 0 then
			if srcFlags and band(srcFlags, GROUP_MASK) > 0 then
				local sIdx = ResolveGroupIdx(srcGUID, srcName)
				if sIdx then
					dmgDoneByIdx[sIdx] = (dmgDoneByIdx[sIdx] or 0) + amount
				end
			end
			if dstFlags and band(dstFlags, GROUP_MASK) > 0 then
				local dIdx = ResolveGroupIdx(dstGUID, dstName)
				if dIdx then
					dmgTakenByIdx[dIdx] = (dmgTakenByIdx[dIdx] or 0) + amount
					if band(dstFlags, COMBATLOG_OBJECT_TYPE_PLAYER) > 0 then
						lastHitByIdx[dIdx] = { spell = spellName or "Melee", dmg = amount, src = StripRealm(srcName) }
						if amount >= BIG_HIT_THRESHOLD then
							currentFight.events[#currentFight.events + 1] = format("%.1f|HIT|%d|%d|%s|%s",
								t, dIdx, amount, EscapeField(spellName or "Spell"), EscapeField(StripRealm(srcName)))
						end
					end
				end
			end
		end
	elseif subEvent == "SWING_DAMAGE" then
		local amount = ...
		if amount and amount > 0 then
			if srcFlags and band(srcFlags, GROUP_MASK) > 0 then
				local sIdx = ResolveGroupIdx(srcGUID, srcName)
				if sIdx then
					dmgDoneByIdx[sIdx] = (dmgDoneByIdx[sIdx] or 0) + amount
				end
			end
			if dstFlags and band(dstFlags, GROUP_MASK) > 0 then
				local dIdx = ResolveGroupIdx(dstGUID, dstName)
				if dIdx then
					dmgTakenByIdx[dIdx] = (dmgTakenByIdx[dIdx] or 0) + amount
					if band(dstFlags, COMBATLOG_OBJECT_TYPE_PLAYER) > 0 then
						lastHitByIdx[dIdx] = { spell = "Melee", dmg = amount, src = StripRealm(srcName) }
						if amount >= (BIG_HIT_THRESHOLD * 2) then
							currentFight.events[#currentFight.events + 1] = format("%.1f|HIT|%d|%d|Melee|%s",
								t, dIdx, amount, EscapeField(StripRealm(srcName)))
						end
					end
				end
			end
		end
	elseif subEvent == "SPELL_HEAL" or subEvent == "SPELL_PERIODIC_HEAL" then
		if srcFlags and band(srcFlags, GROUP_MASK) > 0 then
			local _, _, _, amount, overheal = ...
			local eff = (amount or 0) - (overheal or 0)
			if eff > 0 then
				local sIdx = ResolveGroupIdx(srcGUID, srcName)
				if sIdx then
					healDoneByIdx[sIdx] = (healDoneByIdx[sIdx] or 0) + eff
				end
			end
		end
	elseif subEvent == "SPELL_INTERRUPT" then
		if srcFlags and band(srcFlags, GROUP_MASK) > 0 then
			local _, _, _, _, extraSpellName = ...
			local sIdx = ResolveGroupIdx(srcGUID, srcName)
			if sIdx then
				interruptsByIdx[sIdx] = (interruptsByIdx[sIdx] or 0) + 1
				currentFight.events[#currentFight.events + 1] = format("%.1f|INT|%d|0|%s|%s",
					t, sIdx, EscapeField(extraSpellName or "Spell"), EscapeField(StripRealm(dstName)))
			end
		end
	elseif subEvent == "SPELL_DISPEL" then
		if srcFlags and band(srcFlags, GROUP_MASK) > 0 then
			local sIdx = ResolveGroupIdx(srcGUID, srcName)
			if sIdx then
				dispelsByIdx[sIdx] = (dispelsByIdx[sIdx] or 0) + 1
			end
		end
	elseif subEvent == "UNIT_DIED" then
		if dstFlags and band(dstFlags, GROUP_MASK) > 0 and band(dstFlags, COMBATLOG_OBJECT_TYPE_PLAYER) > 0 then
			local idx = (dstGUID and guidToIdx[dstGUID]) or (dstName and nameToIdx[StripRealm(dstName)])
			if idx then
				currentFight.deaths = currentFight.deaths + 1
				local lh = lastHitByIdx[idx]
				local spell = lh and lh.spell or "Unknown"
				local dmg = lh and lh.dmg or 0
				local src = lh and lh.src or "Boss"
				currentFight.events[#currentFight.events + 1] = format("%.1f|DEATH|%d|%d|%s|%s",
					t, idx, dmg, EscapeField(spell), EscapeField(src))
			end
		elseif dstName and currentFight.boss and dstName == currentFight.boss then
			if not dstFlags or band(dstFlags, COMBATLOG_OBJECT_TYPE_PLAYER) == 0 then
				currentFight._bossDied = true
				currentFight._lastBossHP = 0
			end
		end
	elseif subEvent == "SPELL_RESURRECT" then
		if dstFlags and band(dstFlags, GROUP_MASK) > 0 and band(dstFlags, COMBATLOG_OBJECT_TYPE_PLAYER) > 0 then
			local spellId, spellName = ...
			local idx = (dstGUID and guidToIdx[dstGUID]) or (dstName and nameToIdx[StripRealm(dstName)])
			if idx then
				currentFight.events[#currentFight.events + 1] = format("%.1f|REZ|%d|0|%s|%s",
					t, idx, EscapeField(spellName or "Resurrect"), EscapeField(StripRealm(srcName)))
			end
		end
	elseif subEvent == "SPELL_AURA_APPLIED" or subEvent == "SPELL_AURA_REMOVED" then
		if dstFlags and band(dstFlags, GROUP_MASK) > 0 and band(dstFlags, COMBATLOG_OBJECT_TYPE_PLAYER) > 0 then
			local spellId, spellName = ...
			if spellName and TRACKED_DEBUFFS[spellName] then
				local idx = (dstGUID and guidToIdx[dstGUID]) or (dstName and nameToIdx[StripRealm(dstName)])
				if idx then
					local onOff = (subEvent == "SPELL_AURA_APPLIED") and 1 or 0
					currentFight.events[#currentFight.events + 1] = format("%.1f|DEBUFF|%d|%d|%s|%s",
						t, idx, onOff, EscapeField(spellName), EscapeField(StripRealm(srcName)))
				end
			end
		end
	elseif subEvent == "SPELL_CAST_START" or subEvent == "SPELL_CAST_SUCCESS" then
		local spellId, spellName = ...
		-- Hostile boss casts (with real 3.3.5a cast time in ms for boss cast bar!)
		if srcFlags and band(srcFlags, COMBATLOG_OBJECT_REACTION_HOSTILE) > 0 and srcName and srcName == currentFight.boss then
			if spellName then
				local castMs = 2000
				if subEvent == "SPELL_CAST_START" and spellId and GetSpellInfo then
					local ct = select(7, GetSpellInfo(spellId))
					if ct and ct > 0 then castMs = ct end
				elseif subEvent == "SPELL_CAST_SUCCESS" then
					castMs = 1200
				end
				currentFight.events[#currentFight.events + 1] = format("%.1f|CAST|0|%d|%s|%s",
					t, castMs, EscapeField(spellName), EscapeField(srcName))
			end
		end
		-- Friendly Bloodlust / Heroism & Shaman Reincarnation
		if subEvent == "SPELL_CAST_SUCCESS" and srcFlags and band(srcFlags, GROUP_MASK) > 0 then
			if spellId and LUST_SPELLS[spellId] then
				currentFight.events[#currentFight.events + 1] = format("%.1f|LUST|0|40000|%s|%s",
					t, LUST_SPELLS[spellId], EscapeField(StripRealm(srcName)))
			elseif spellId == 20608 or spellName == "Reincarnation" then
				local idx = (srcGUID and guidToIdx[srcGUID]) or (srcName and nameToIdx[StripRealm(srcName)])
				if idx then
					currentFight.events[#currentFight.events + 1] = format("%.1f|REZ|%d|0|Reincarnation|%s",
						t, idx, EscapeField(StripRealm(srcName)))
				end
			end
		end
	end
end

-- Main Event Driver -------------------------------------------------

driver:RegisterEvent("ADDON_LOADED")
driver:RegisterEvent("PLAYER_REGEN_DISABLED")
driver:RegisterEvent("PLAYER_TARGET_CHANGED")
driver:RegisterEvent("INSTANCE_ENCOUNTER_ENGAGE_UNIT")

driver:SetScript("OnEvent", function(_, event, ...)
	if event == "ADDON_LOADED" then
		local addon = ...
		if addon == ADDON_NAME then
			RaidReplayDB = RaidReplayDB or {}
			RaidReplayDB.fights = RaidReplayDB.fights or {}
			if RaidReplayDB.autoRaid == nil then RaidReplayDB.autoRaid = true end
			if RaidReplayDB.autoDG == nil then RaidReplayDB.autoDG = true end
			if RaidReplayDB.showPill == nil then RaidReplayDB.showPill = true end
			db = RaidReplayDB
			if RR.InitUI then RR:InitUI() end
			PrintMsg(format("Ready! Auto-Rec: Raid=%s, DG=%s  •  Click the |cff00e5ffReplay|r pill or type |cffffff00/replay|r.",
				db.autoRaid and "|cff33ff66ON|r" or "|cffff5555OFF|r",
				db.autoDG and "|cff33ff66ON|r" or "|cffff5555OFF|r"))
		end
	elseif event == "COMBAT_LOG_EVENT_UNFILTERED" then
		HandleCLEU(...)
	elseif event == "PLAYER_REGEN_DISABLED" or event == "PLAYER_TARGET_CHANGED" or event == "INSTANCE_ENCOUNTER_ENGAGE_UNIT" then
		if isRecording or not db then return end
		local inInst, instType = IsInInstance()
		if not inInst then return end
		if instType == "raid" and not db.autoRaid then return end
		if instType == "party" and not db.autoDG then return end
		if instType ~= "raid" and instType ~= "party" then return end

		if event == "INSTANCE_ENCOUNTER_ENGAGE_UNIT" or FindActiveBossUnit() then
			RR:StartRecording(nil, false)
		end
	end
end)

-- Slash Commands (/replay, /rrec) -----------------------------------

SLASH_RAIDREPLAY1 = "/replay"
SLASH_RAIDREPLAY2 = "/rrec"
SlashCmdList["RAIDREPLAY"] = function(msg)
	msg = (msg or ""):gsub("^%s+", ""):gsub("%s+$", "")
	local cmd, rest = msg:match("^(%S+)%s*(.*)$")
	cmd = lower(cmd or "")

	if cmd == "" or cmd == "ui" or cmd == "show" or cmd == "config" then
		if RR.ToggleUI then
			RR:ToggleUI()
		end
	elseif cmd == "start" or cmd == "rec" then
		if isRecording then
			PrintMsg("Already recording! Use |cffffff00/replay stop|r to finish.")
		else
			RR:StartRecording(rest ~= "" and rest or nil, true)
		end
	elseif cmd == "stop" then
		if isRecording then
			RR:StopRecording(true)
		else
			PrintMsg("Not currently recording.")
		end
	elseif cmd == "dg" or cmd == "dungeon" then
		RR:ToggleAutoDG()
	elseif cmd == "raid" then
		RR:ToggleAutoRaid()
	elseif cmd == "pill" or cmd == "btn" then
		RR:TogglePill()
	elseif cmd == "list" then
		local fights = db and db.fights or {}
		PrintMsg(format("Saved fights (%d):", #fights))
		for i = 1, min(#fights, 10) do
			local f = fights[i]
			PrintMsg(format("  #%d [%s] %s — %s (%.1fs, %d deaths)", i, f.mode or "?", f.boss or "?", f.result or "?", f.duration or 0, f.deaths or 0))
		end
	elseif cmd == "clear" then
		RR:ClearFights()
	else
		local n = (db and db.fights) and #db.fights or 0
		PrintMsg(format("Status: %s  |  Saved fights: |cffffd100%d|r  |  Auto Raid: %s  |  Auto DG: %s",
			isRecording and "|cffff4444RECORDING|r" or "|cff8899aaIdle|r",
			n,
			(db and db.autoRaid) and "|cff33ff66ON|r" or "|cffff5555OFF|r",
			(db and db.autoDG) and "|cff33ff66ON|r" or "|cffff5555OFF|r"))
		print("  |cffffff00/replay|r — Open the RaidReplay UI panel")
		print("  |cffffff00/replay start|r (or |cffffff00/replay start ICC25|r) — Start recording now")
		print("  |cffffff00/replay stop|r — Stop & save recording")
		print("  |cffffff00/replay dg|r | |cffffff00/replay raid|r | |cffffff00/replay pill|r — Toggle options")
		print("  |cffffff00/replay list|r | |cffffff00/replay clear|r — Manage saved fights")
	end
end
