--[[--------------------------------------------------------------------------
	RaidReplayUI — Clean Obsidian In-Game Control Panel & Floating Pill
	WotLK 3.3.5a (Interface 30300, Lua 5.1) • Council of Nerds
--------------------------------------------------------------------------]]

local RR = _G.RaidReplay
if not RR then return end

local floor, max, min = math.floor, math.max, math.min
local format = string.format
local tinsert = table.insert

local STUDIO_URL = "https://31-70-102-188.sslip.io/replay/"
local FONT_PATH  = "Fonts\\FRIZQT__.TTF"
local VISIBLE_ROWS = 8
local ROW_HEIGHT   = 32

local BACKDROP_SOLID = {
	bgFile   = "Interface\\Buttons\\WHITE8X8",
	edgeFile = "Interface\\Buttons\\WHITE8X8",
	tile     = false,
	edgeSize = 1,
	insets   = { left = 0, right = 0, top = 0, bottom = 0 },
}

local pillFrame  = nil
local mainFrame  = nil
local urlPopup   = nil
local scrollOffset = 0
local clearConfirmUntil = 0

local function FormatDuration(sec)
	sec = max(0, floor((sec or 0) + 0.5))
	return format("%d:%02d", floor(sec / 60), sec % 60)
end

local function StyleBox(frame, bgR, bgG, bgB, bgA, bdR, bdG, bdB, bdA)
	frame:SetBackdrop(BACKDROP_SOLID)
	frame:SetBackdropColor(bgR, bgG, bgB, bgA or 0.96)
	frame:SetBackdropBorderColor(bdR or 0.16, bdG or 0.16, bdB or 0.20, bdA or 1)
end

local function MakeButton(parent, width, height, text)
	local btn = CreateFrame("Button", nil, parent)
	btn:SetSize(width, height)
	StyleBox(btn, 0.10, 0.10, 0.13, 0.98, 0.22, 0.22, 0.27, 1)

	local fs = btn:CreateFontString(nil, "OVERLAY")
	fs:SetFont(FONT_PATH, 11, "")
	fs:SetPoint("CENTER", 0, 0)
	fs:SetText(text or "")
	fs:SetTextColor(0.92, 0.92, 0.94)
	btn.fs = fs

	btn:SetScript("OnEnter", function(self)
		if self._bgHover then
			self:SetBackdropColor(self._bgHover[1], self._bgHover[2], self._bgHover[3], 1)
		else
			self:SetBackdropColor(0.15, 0.15, 0.19, 1)
		end
	end)
	btn:SetScript("OnLeave", function(self)
		if self._bgNorm then
			self:SetBackdropColor(self._bgNorm[1], self._bgNorm[2], self._bgNorm[3], 0.98)
		else
			self:SetBackdropColor(0.10, 0.10, 0.13, 0.98)
		end
	end)
	return btn
end

-- Web Studio URL Copy Popup -----------------------------------------

local function ShowURLPopup()
	if not urlPopup then
		local f = CreateFrame("Frame", "RaidReplayURLPopup", UIParent)
		f:SetSize(370, 96)
		f:SetPoint("CENTER", UIParent, "CENTER", 0, 40)
		f:SetFrameStrata("DIALOG")
		f:EnableMouse(true)
		StyleBox(f, 0.06, 0.06, 0.08, 0.98, 0.30, 0.30, 0.36, 1)
		tinsert(UISpecialFrames, "RaidReplayURLPopup")

		local title = f:CreateFontString(nil, "OVERLAY")
		title:SetFont(FONT_PATH, 11, "")
		title:SetPoint("TOPLEFT", 12, -10)
		title:SetText("|cff38bdf8RaidReplay Web Studio|r  |cff888894(Ctrl+C to copy)|r")

		local closeBtn = MakeButton(f, 20, 20, "x")
		closeBtn:SetPoint("TOPRIGHT", -8, -7)
		closeBtn:SetScript("OnClick", function() f:Hide() end)

		local eb = CreateFrame("EditBox", nil, f)
		eb:SetSize(346, 24)
		eb:SetPoint("TOPLEFT", 12, -34)
		eb:SetFont(FONT_PATH, 11, "")
		eb:SetTextColor(0.95, 0.95, 0.98)
		eb:SetAutoFocus(true)
		eb:SetTextInsets(6, 6, 0, 0)
		StyleBox(eb, 0.03, 0.03, 0.04, 1, 0.25, 0.25, 0.32, 1)
		eb:SetScript("OnEscapePressed", function() f:Hide() end)
		eb:SetScript("OnEnterPressed", function() f:Hide() end)
		f.eb = eb

		local hint = f:CreateFontString(nil, "OVERLAY")
		hint:SetFont(FONT_PATH, 10, "")
		hint:SetPoint("BOTTOMLEFT", 12, 10)
		hint:SetText("|cff888894Open in browser -> Upload WTF/Account/.../SavedVariables/RaidReplay.lua|r")

		urlPopup = f
	end
	urlPopup:Show()
	urlPopup.eb:SetText(STUDIO_URL)
	urlPopup.eb:SetFocus()
	urlPopup.eb:HighlightText()
end

-- Floating Draggable Mini Pill --------------------------------------

local function BuildPill()
	if pillFrame then return pillFrame end
	local f = CreateFrame("Button", "RaidReplayPill", UIParent)
	f:SetSize(84, 22)
	f:SetFrameStrata("HIGH")
	f:SetClampedToScreen(true)
	f:SetMovable(true)
	f:EnableMouse(true)
	f:RegisterForClicks("LeftButtonUp", "RightButtonUp")
	f:RegisterForDrag("LeftButton")
	StyleBox(f, 0.06, 0.06, 0.08, 0.92, 0.22, 0.22, 0.28, 1)

	local db = RR:GetDB()
	if db and db.pillPos then
		f:SetPoint(db.pillPos.p or "TOP", UIParent, db.pillPos.rp or "TOP", db.pillPos.x or 0, db.pillPos.y or -14)
	else
		f:SetPoint("TOP", UIParent, "TOP", 0, -14)
	end

	local dot = f:CreateTexture(nil, "ARTWORK")
	dot:SetSize(7, 7)
	dot:SetPoint("LEFT", 8, 0)
	dot:SetTexture("Interface\\Buttons\\WHITE8X8")
	dot:SetVertexColor(0.45, 0.45, 0.52, 1)
	f.dot = dot

	local fs = f:CreateFontString(nil, "OVERLAY")
	fs:SetFont(FONT_PATH, 10, "OUTLINE")
	fs:SetPoint("LEFT", dot, "RIGHT", 6, 0)
	fs:SetText("Replay")
	fs:SetTextColor(0.88, 0.88, 0.92)
	f.fs = fs

	f:SetScript("OnDragStart", function(self)
		self._dragging = true
		self:StartMoving()
	end)
	f:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		self._dragging = false
		local curDb = RR:GetDB()
		if curDb then
			local p, _, rp, x, y = self:GetPoint()
			curDb.pillPos = { p = p, rp = rp, x = floor(x + 0.5), y = floor(y + 0.5) }
		end
	end)
	f:SetScript("OnClick", function(self, button)
		if self._dragging then return end
		if button == "RightButton" then
			local isRec = RR:IsRecording()
			if isRec then
				RR:StopRecording(true)
			else
				RR:StartRecording(nil, true)
			end
		else
			RR:ToggleUI()
		end
	end)
	f:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
		GameTooltip:AddLine("|cff38bdf8RaidReplay|r", 1, 1, 1)
		local isRec, curFight = RR:IsRecording()
		local curDb = RR:GetDB()
		if isRec and curFight then
			GameTooltip:AddLine("Recording: |cffff5555" .. (curFight.boss or "Encounter") .. "|r", 1, 1, 1)
		else
			GameTooltip:AddLine("Status: |cff8899aaIdle|r", 1, 1, 1)
		end
		if curDb then
			local n = curDb.fights and #curDb.fights or 0
			GameTooltip:AddDoubleLine("Saved Fights:", format("%d / %d", n, RR:GetMaxFights()), 0.7, 0.7, 0.75, 1, 0.85, 0.2)
			GameTooltip:AddDoubleLine("Auto Raid / DG:", format("%s / %s",
				curDb.autoRaid and "|cff4ade80ON|r" or "|cfff87171OFF|r",
				curDb.autoDG and "|cff4ade80ON|r" or "|cfff87171OFF|r"), 0.7, 0.7, 0.75, 1, 1, 1)
		end
		GameTooltip:AddLine(" ")
		GameTooltip:AddLine("|cff9ca3afLeft-Click:|r Open Control Panel", 1, 1, 1)
		GameTooltip:AddLine("|cff9ca3afRight-Click:|r Start / Stop Recording", 1, 1, 1)
		GameTooltip:AddLine("|cff9ca3afDrag:|r Move button", 1, 1, 1)
		GameTooltip:Show()
	end)
	f:SetScript("OnLeave", function() GameTooltip:Hide() end)

	pillFrame = f
	return f
end

-- Main Obsidian Control Panel ---------------------------------------

local function BuildMainFrame()
	if mainFrame then return mainFrame end
	local f = CreateFrame("Frame", "RaidReplayMainFrame", UIParent)
	f:SetSize(434, 428)
	f:SetFrameStrata("HIGH")
	f:SetClampedToScreen(true)
	f:SetMovable(true)
	f:EnableMouse(true)
	f:RegisterForDrag("LeftButton")
	StyleBox(f, 0.05, 0.05, 0.07, 0.97, 0.18, 0.18, 0.23, 1)
	tinsert(UISpecialFrames, "RaidReplayMainFrame")

	local db = RR:GetDB()
	if db and db.winPos then
		f:SetPoint(db.winPos.p or "CENTER", UIParent, db.winPos.rp or "CENTER", db.winPos.x or 0, db.winPos.y or 0)
	else
		f:SetPoint("CENTER", UIParent, "CENTER", 0, 20)
	end

	f:SetScript("OnDragStart", function(self) self:StartMoving() end)
	f:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local curDb = RR:GetDB()
		if curDb then
			local p, _, rp, x, y = self:GetPoint()
			curDb.winPos = { p = p, rp = rp, x = floor(x + 0.5), y = floor(y + 0.5) }
		end
	end)

	-- Header bar
	local head = CreateFrame("Frame", nil, f)
	head:SetHeight(32)
	head:SetPoint("TOPLEFT", 1, -1)
	head:SetPoint("TOPRIGHT", -1, -1)
	StyleBox(head, 0.08, 0.08, 0.10, 1, 0.14, 0.14, 0.18, 1)

	local title = head:CreateFontString(nil, "OVERLAY")
	title:SetFont(FONT_PATH, 12, "OUTLINE")
	title:SetPoint("LEFT", 12, 0)
	title:SetText("|cfffacc15RAID|r|cfffafafaREPLAY|r  |cff71717a2D Fight Recorder|r")

	local closeBtn = MakeButton(head, 22, 20, "x")
	closeBtn:SetPoint("RIGHT", -6, 0)
	closeBtn:SetScript("OnClick", function() f:Hide() end)

	-- Recording Status + Action Bar
	local recBar = CreateFrame("Frame", nil, f)
	recBar:SetHeight(44)
	recBar:SetPoint("TOPLEFT", 10, -40)
	recBar:SetPoint("TOPRIGHT", -10, -40)
	StyleBox(recBar, 0.08, 0.08, 0.10, 1, 0.16, 0.16, 0.21, 1)

	local statusDot = recBar:CreateTexture(nil, "ARTWORK")
	statusDot:SetSize(8, 8)
	statusDot:SetPoint("LEFT", 10, 0)
	statusDot:SetTexture("Interface\\Buttons\\WHITE8X8")
	f.statusDot = statusDot

	local statusText = recBar:CreateFontString(nil, "OVERLAY")
	statusText:SetFont(FONT_PATH, 11, "")
	statusText:SetPoint("LEFT", statusDot, "RIGHT", 8, 0)
	statusText:SetWidth(205)
	statusText:SetJustifyH("LEFT")
	f.statusText = statusText

	local reloadBtn = MakeButton(recBar, 82, 26, "Save /reload")
	reloadBtn:SetPoint("RIGHT", -8, 0)
	reloadBtn:SetScript("OnClick", function()
		if InCombatLockdown() then
			DEFAULT_CHAT_FRAME:AddMessage("|cff00e5ff[RaidReplay]|r Cannot reload during combat.")
		else
			ReloadUI()
		end
	end)
	reloadBtn:SetScript("OnEnter", function(self)
		self:SetBackdropColor(0.15, 0.15, 0.19, 1)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:AddLine("Flush recordings to disk", 1, 1, 1)
		GameTooltip:AddLine("Runs /reload so RaidReplay.lua updates immediately.", 0.7, 0.7, 0.75, true)
		GameTooltip:Show()
	end)
	reloadBtn:SetScript("OnLeave", function(self)
		self:SetBackdropColor(0.10, 0.10, 0.13, 0.98)
		GameTooltip:Hide()
	end)

	local recBtn = MakeButton(recBar, 92, 26, "Start Rec")
	recBtn:SetPoint("RIGHT", reloadBtn, "LEFT", -6, 0)
	recBtn:SetScript("OnClick", function()
		local isRec = RR:IsRecording()
		if isRec then
			RR:StopRecording(true)
		else
			RR:StartRecording(nil, true)
		end
	end)
	f.recBtn = recBtn

	-- Settings Toggle Strip (Auto Raid, Auto DG, Mini Pill)
	local togRaid = MakeButton(f, 134, 24, "Auto Raid: ON")
	togRaid:SetPoint("TOPLEFT", 10, -92)
	togRaid:SetScript("OnClick", function() RR:ToggleAutoRaid() end)
	f.togRaid = togRaid

	local togDG = MakeButton(f, 138, 24, "Auto DG (5m): ON")
	togDG:SetPoint("LEFT", togRaid, "RIGHT", 6, 0)
	togDG:SetScript("OnClick", function() RR:ToggleAutoDG() end)
	f.togDG = togDG

	local togPill = MakeButton(f, 130, 24, "Mini Pill: ON")
	togPill:SetPoint("LEFT", togDG, "RIGHT", 6, 0)
	togPill:SetScript("OnClick", function() RR:TogglePill() end)
	f.togPill = togPill

	-- Saved Fights List Header
	local listHead = f:CreateFontString(nil, "OVERLAY")
	listHead:SetFont(FONT_PATH, 10, "")
	listHead:SetPoint("TOPLEFT", 12, -124)
	listHead:SetTextColor(0.62, 0.62, 0.68)
	f.listHead = listHead

	local scrollHint = f:CreateFontString(nil, "OVERLAY")
	scrollHint:SetFont(FONT_PATH, 10, "")
	scrollHint:SetPoint("TOPRIGHT", -12, -124)
	scrollHint:SetTextColor(0.48, 0.48, 0.54)
	f.scrollHint = scrollHint

	-- Saved Fights Container (Pooled Rows + Mousewheel)
	local listBox = CreateFrame("Frame", nil, f)
	listBox:SetPoint("TOPLEFT", 10, -138)
	listBox:SetPoint("TOPRIGHT", -10, -138)
	listBox:SetHeight(VISIBLE_ROWS * ROW_HEIGHT + 4)
	listBox:EnableMouseWheel(true)
	StyleBox(listBox, 0.03, 0.03, 0.04, 1, 0.14, 0.14, 0.18, 1)

	listBox:SetScript("OnMouseWheel", function(_, delta)
		local curDb = RR:GetDB()
		local total = curDb and curDb.fights and #curDb.fights or 0
		local maxOff = max(0, total - VISIBLE_ROWS)
		scrollOffset = max(0, min(maxOff, scrollOffset - delta))
		RR:RefreshUI()
	end)

	local emptyText = listBox:CreateFontString(nil, "OVERLAY")
	emptyText:SetFont(FONT_PATH, 11, "")
	emptyText:SetPoint("CENTER", 0, 0)
	emptyText:SetTextColor(0.50, 0.50, 0.56)
	emptyText:SetText("No fights recorded yet.\nPull a Raid or 5-man boss, or click Start Rec.")
	f.emptyText = emptyText

	f.rows = {}
	for i = 1, VISIBLE_ROWS do
		local row = CreateFrame("Button", nil, listBox)
		row:SetHeight(ROW_HEIGHT - 2)
		row:SetPoint("TOPLEFT", 2, -2 - (i - 1) * ROW_HEIGHT)
		row:SetPoint("TOPRIGHT", -2, -2 - (i - 1) * ROW_HEIGHT)
		StyleBox(row, 0.07, 0.07, 0.09, 0.95, 0.12, 0.12, 0.16, 1)

		local modeFS = row:CreateFontString(nil, "OVERLAY")
		modeFS:SetFont(FONT_PATH, 9, "OUTLINE")
		modeFS:SetPoint("LEFT", 7, 0)
		modeFS:SetWidth(36)
		modeFS:SetJustifyH("CENTER")
		row.modeFS = modeFS

		local bossFS = row:CreateFontString(nil, "OVERLAY")
		bossFS:SetFont(FONT_PATH, 11, "")
		bossFS:SetPoint("TOPLEFT", 48, -4)
		bossFS:SetWidth(200)
		bossFS:SetJustifyH("LEFT")
		bossFS:SetTextColor(0.95, 0.95, 0.97)
		row.bossFS = bossFS

		local zoneFS = row:CreateFontString(nil, "OVERLAY")
		zoneFS:SetFont(FONT_PATH, 9, "")
		zoneFS:SetPoint("BOTTOMLEFT", 48, 4)
		zoneFS:SetWidth(200)
		zoneFS:SetJustifyH("LEFT")
		zoneFS:SetTextColor(0.55, 0.55, 0.62)
		row.zoneFS = zoneFS

		local delBtn = MakeButton(row, 20, 20, "x")
		delBtn:SetPoint("RIGHT", -5, 0)
		delBtn:SetScript("OnClick", function(self)
			local idx = self:GetParent()._fightIdx
			if idx then RR:DeleteFight(idx) end
		end)
		row.delBtn = delBtn

		local resFS = row:CreateFontString(nil, "OVERLAY")
		resFS:SetFont(FONT_PATH, 10, "OUTLINE")
		resFS:SetPoint("TOPRIGHT", delBtn, "TOPLEFT", -8, -1)
		resFS:SetJustifyH("RIGHT")
		row.resFS = resFS

		local metaFS = row:CreateFontString(nil, "OVERLAY")
		metaFS:SetFont(FONT_PATH, 9, "")
		metaFS:SetPoint("BOTTOMRIGHT", delBtn, "BOTTOMLEFT", -8, 1)
		metaFS:SetJustifyH("RIGHT")
		metaFS:SetTextColor(0.66, 0.66, 0.72)
		row.metaFS = metaFS

		row:SetScript("OnEnter", function(self)
			self:SetBackdropColor(0.11, 0.11, 0.15, 1)
			local curDb = RR:GetDB()
			local fight = curDb and curDb.fights and curDb.fights[self._fightIdx]
			if not fight then return end
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:AddLine(fight.boss or "Encounter", 1, 0.85, 0.2)
			GameTooltip:AddDoubleLine("Zone:", format("%s (Floor %d)", fight.zone or "?", fight.floor or 0), 0.7, 0.7, 0.75, 1, 1, 1)
			GameTooltip:AddDoubleLine("Recorded:", fight.ts or "?", 0.7, 0.7, 0.75, 0.9, 0.9, 0.95)
			GameTooltip:AddDoubleLine("Players / Ticks:", format("%d / %d", #(fight.roster or {}), #(fight.ticks or {})), 0.7, 0.7, 0.75, 0.9, 0.9, 0.95)
			GameTooltip:AddDoubleLine("Events / Stats:", format("%d / %s", #(fight.events or {}), (fight.statTicks and #fight.statTicks > 0) and "|cff4ade80Full DMG+Heal+Aggro|r" or "|cff9ca3afBasic|r"), 0.7, 0.7, 0.75, 1, 1, 1)
			GameTooltip:Show()
		end)
		row:SetScript("OnLeave", function(self)
			self:SetBackdropColor(0.07, 0.07, 0.09, 0.95)
			GameTooltip:Hide()
		end)

		f.rows[i] = row
	end

	-- Footer Action Bar
	local urlBtn = MakeButton(f, 162, 24, "Copy Web Studio URL")
	urlBtn:SetPoint("BOTTOMLEFT", 10, 10)
	urlBtn._bgNorm  = { 0.08, 0.14, 0.11 }
	urlBtn._bgHover = { 0.11, 0.20, 0.15 }
	urlBtn:SetBackdropColor(0.08, 0.14, 0.11, 0.98)
	urlBtn:SetBackdropBorderColor(0.14, 0.45, 0.26, 1)
	urlBtn.fs:SetTextColor(0.55, 0.95, 0.70)
	urlBtn:SetScript("OnClick", function() ShowURLPopup() end)

	local clearBtn = MakeButton(f, 114, 24, "Clear All")
	clearBtn:SetPoint("BOTTOMRIGHT", -10, 10)
	clearBtn:SetScript("OnClick", function(self)
		local now = GetTime()
		if clearConfirmUntil > now then
			clearConfirmUntil = 0
			RR:ClearFights()
		else
			clearConfirmUntil = now + 4.0
			self.fs:SetText("|cffff6666Click to Confirm|r")
		end
	end)
	f.clearBtn = clearBtn

	f:Hide()
	mainFrame = f
	return f
end

-- Live UI Refresh & Timer Sync --------------------------------------

local function StyleToggle(btn, label, isOn)
	if isOn then
		btn._bgNorm  = { 0.08, 0.15, 0.11 }
		btn._bgHover = { 0.11, 0.20, 0.15 }
		btn:SetBackdropColor(0.08, 0.15, 0.11, 0.98)
		btn:SetBackdropBorderColor(0.14, 0.45, 0.26, 1)
		btn.fs:SetText(label .. ": |cff4ade80ON|r")
	else
		btn._bgNorm  = { 0.10, 0.10, 0.12 }
		btn._bgHover = { 0.15, 0.15, 0.18 }
		btn:SetBackdropColor(0.10, 0.10, 0.12, 0.98)
		btn:SetBackdropBorderColor(0.24, 0.24, 0.28, 1)
		btn.fs:SetText(label .. ": |cff9ca3afOFF|r")
	end
end

function RR:UpdateRecTimer(sec)
	local txt = format("REC %d:%02d", floor(sec / 60), sec % 60)
	if pillFrame and pillFrame:IsShown() then
		pillFrame.fs:SetText(txt)
	end
	if mainFrame and mainFrame:IsShown() then
		local isRec, curFight = RR:IsRecording()
		if isRec and curFight then
			mainFrame.statusText:SetText(format("|cffff6666REC %d:%02d|r  %s", floor(sec / 60), sec % 60, curFight.boss or "Encounter"))
		end
	end
end

function RR:RefreshUI()
	local db = RR:GetDB()
	if not db then return end
	local isRec, curFight, startT = RR:IsRecording()

	-- Update floating Mini Pill
	if pillFrame then
		if isRec then
			local sec = max(0, floor(GetTime() - (startT or GetTime())))
			pillFrame:SetBackdropColor(0.16, 0.04, 0.05, 0.95)
			pillFrame:SetBackdropBorderColor(0.88, 0.22, 0.24, 1)
			pillFrame.dot:SetVertexColor(1, 0.22, 0.22, 1)
			pillFrame.fs:SetTextColor(1, 0.88, 0.88)
			pillFrame.fs:SetText(format("REC %d:%02d", floor(sec / 60), sec % 60))
			pillFrame:Show()
		else
			pillFrame:SetBackdropColor(0.06, 0.06, 0.08, 0.92)
			pillFrame:SetBackdropBorderColor(0.22, 0.22, 0.28, 1)
			pillFrame.dot:SetVertexColor(0.22, 0.74, 0.97, 1)
			pillFrame.fs:SetTextColor(0.88, 0.88, 0.92)
			pillFrame.fs:SetText("Replay")
			if db.showPill ~= false then
				pillFrame:Show()
			else
				pillFrame:Hide()
			end
		end
	end

	-- Update Main Panel only if built & visible
	if not mainFrame or not mainFrame:IsShown() then return end

	local fights = db.fights or {}
	local total = #fights
	if clearConfirmUntil <= GetTime() then
		mainFrame.clearBtn.fs:SetText("Clear All")
	end

	if isRec and curFight then
		local sec = max(0, floor(GetTime() - (startT or GetTime())))
		mainFrame.statusDot:SetVertexColor(1, 0.22, 0.22, 1)
		mainFrame.statusText:SetText(format("|cffff6666REC %d:%02d|r  %s", floor(sec / 60), sec % 60, curFight.boss or "Encounter"))
		mainFrame.recBtn._bgNorm  = { 0.35, 0.08, 0.09 }
		mainFrame.recBtn._bgHover = { 0.48, 0.11, 0.12 }
		mainFrame.recBtn:SetBackdropColor(0.35, 0.08, 0.09, 1)
		mainFrame.recBtn:SetBackdropBorderColor(0.85, 0.22, 0.24, 1)
		mainFrame.recBtn.fs:SetText("Stop & Save")
	else
		mainFrame.statusDot:SetVertexColor(0.22, 0.80, 0.45, 1)
		mainFrame.statusText:SetText(format("|cffd4d4d8Idle — Ready|r  |cff71717a(%d/%d)|r", total, RR:GetMaxFights()))
		mainFrame.recBtn._bgNorm  = { 0.08, 0.22, 0.14 }
		mainFrame.recBtn._bgHover = { 0.11, 0.30, 0.19 }
		mainFrame.recBtn:SetBackdropColor(0.08, 0.22, 0.14, 1)
		mainFrame.recBtn:SetBackdropBorderColor(0.18, 0.58, 0.34, 1)
		mainFrame.recBtn.fs:SetText("Start Rec")
	end

	StyleToggle(mainFrame.togRaid, "Auto Raid", db.autoRaid)
	StyleToggle(mainFrame.togDG,   "Auto DG (5m)", db.autoDG)
	StyleToggle(mainFrame.togPill, "Mini Pill", db.showPill ~= false)

	local maxOff = max(0, total - VISIBLE_ROWS)
	if scrollOffset > maxOff then scrollOffset = maxOff end

	mainFrame.listHead:SetText(format("SAVED FIGHTS (%d / %d)", total, RR:GetMaxFights()))
	if total > VISIBLE_ROWS then
		mainFrame.scrollHint:SetText(format("Scroll: %d-%d of %d", scrollOffset + 1, min(total, scrollOffset + VISIBLE_ROWS), total))
	else
		mainFrame.scrollHint:SetText("Hover row for details")
	end

	if total == 0 then
		mainFrame.emptyText:Show()
	else
		mainFrame.emptyText:Hide()
	end

	for i = 1, VISIBLE_ROWS do
		local row = mainFrame.rows[i]
		local idx = scrollOffset + i
		local fight = fights[idx]
		if fight then
			row._fightIdx = idx
			local m = fight.mode or "SOLO"
			if m == "RAID" then
				row.modeFS:SetText("|cff38bdf8RAID|r")
			elseif m == "DG" then
				row.modeFS:SetText("|cffc084fcDG|r")
			else
				row.modeFS:SetText("|cff9ca3afSOLO|r")
			end
			row.bossFS:SetText(fight.boss or "Encounter")
			row.zoneFS:SetText(fight.zone or "")

			local res = fight.result or ""
			if res == "KILL" then
				row.resFS:SetText("|cff4ade80KILL|r")
			elseif res == "WIPE" then
				row.resFS:SetText("|cfff87171WIPE|r")
			else
				row.resFS:SetText("|cfffacc15" .. res .. "|r")
			end
			local deaths = fight.deaths or 0
			local dCol = deaths > 0 and "|cfff87171" or "|cff9ca3af"
			row.metaFS:SetText(format("%s  •  %s%d dead|r", FormatDuration(fight.duration), dCol, deaths))
			row:Show()
		else
			row._fightIdx = nil
			row:Hide()
		end
	end
end

function RR:InitUI()
	BuildPill()
	RR:RefreshUI()
end

function RR:ToggleUI()
	local f = BuildMainFrame()
	if f:IsShown() then
		f:Hide()
	else
		clearConfirmUntil = 0
		f:Show()
		RR:RefreshUI()
	end
end
