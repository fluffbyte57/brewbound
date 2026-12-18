-- LobbyUIController (Agent L). Minimal lobby in the pink/black Theme:
--   * one big PLAY button (bottom centre) -> Play sheet: Rosie's Bar (featured; queue length / your place,
--     Join / Leave queue via QueueUIController), Play vs Bots (instant), Quick Play, Ranked (lock + "Lv 5" until the
--     player XP level reaches Config.Ranked.MIN_LEVEL), Private Table (sub-sheet, VIP rules), Join with code.
--   * Glimmer pill (top right; tap = Shop > Items) with the level badge ("Lv 7" + thin XP bar) to its left.
--     Level = player attributes Level / XP (into level) / XPNext (needed), set by the server level system.
--   * icon rail (right edge): Shop, Awards (AchievementsController), Daily (pink dot when claimable), Settings.
--   * the whole lobby hides while seated at a table and comes back when TableId clears.
-- PUBLIC API
--   LobbyUIController.LevelFromProfile(view) -> number   (= Config.LevelFromUpgrades; upgrade total, NOT the XP level)
--   LobbyUIController.PlayerLevel() -> number            player XP level (attribute Level / ProfileView.level)
--   LobbyUIController.GetProfile() -> ProfileView?       last ProfileSync / GetProfile
--   LobbyUIController.ProfileChanged                     RBXScriptSignal (view)
--   LobbyUIController.ShowSheet(name) / CloseSheets()    LobbyGui.Root.<name> ("PlaySheet", "DailySheet", ...)
--   LobbyUIController.OpenSettings() / CloseSettings() / ToggleSettings()   (works in lobby and at a table;
--       also bound to HUD.Buttons.SettingsButton if that button exists)
--   LobbyUIController.Toast(text, kind?)                 lobby toast ("Error" | "Reward" | "Info")
-- Settings are LocalPlayer attributes read by other controllers:
--   ReducedMotion: boolean (also EffectsController.SetReducedMotion(b)), MusicVolume 0..1, SfxVolume 0..1.
-- In-match leave: LobbyGui.Root.LeaveSmall shows while seated UNLESS TableGui has a descendant named
--   "LeaveButton" (Agent C's own leave control), so there is never a second one.
local GuiService = game:GetService("GuiService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Theme = require(Shared:WaitForChild("Theme"))
local U = require(script.Parent:WaitForChild("TableUIController"):WaitForChild("UIUtil"))
local Kit = require(script:WaitForChild("LobbyKit"))

local C = Theme.Color
local player = Players.LocalPlayer
local Remotes: any = nil

local LobbyUIController = {}

local profileEvent = Instance.new("BindableEvent")
LobbyUIController.ProfileChanged = profileEvent.Event

local lg: ScreenGui, sg: ScreenGui
local R: { [string]: any } = {}
local ready = false
local busy = false
local profile: any = nil
local privOpts = { rounds = Config.Round.ROUNDS_PER_MATCH, specials = true }
local openSheet: GuiObject? = nil
local hudHidden: { [GuiObject]: boolean } = {}

-- forward declarations (defined below, used by refreshLobby / connectButtons)
local refreshLevelBadge, refreshRosieCard, joinQueue
local soloTagColor: Color3?, soloTagTextColor: Color3?

local ERRORS = {
	TablesBusy = "Every table is busy. Try again in a moment.",
	RankedLocked = string.format("Ranked unlocks at Lv %d. Play matches to earn XP!", Config.Ranked.MIN_LEVEL),
	InMatch = "You're already at a table.",
	NoSuchCode = "No table with that code.",
	BadCode = "That code doesn't look right.",
	TableFull = "That table is full.",
	MatchInProgress = "That match already started.",
	CodeServiceDown = "Codes are down right now. Try again soon.",
	AlreadyClaimed = "Already claimed today.",
	NotLoaded = "Still loading your profile...",
	RateLimited = "Slow down a little!",
}
local function errText(err: any, fallback: string): string
	if type(err) == "string" and ERRORS[err] then
		return ERRORS[err]
	end
	return fallback
end

function LobbyUIController.LevelFromProfile(view: any): number
	return Config.LevelFromUpgrades(view)
end

function LobbyUIController.GetProfile(): any
	return profile
end

-- Player XP level (server level system). nil before the server sends it.
local function xpLevel(): number?
	local lv = tonumber(player:GetAttribute("Level"))
	if not lv and type(profile) == "table" and type(profile.level) == "table" then
		lv = tonumber(profile.level.level)
	end
	return lv
end

function LobbyUIController.PlayerLevel(): number
	return xpLevel() or 1
end

-- Ranked gate: player XP level >= Config.Ranked.MIN_LEVEL (old upgrade-sum rule only if no XP level exists yet).
local function rankedUnlocked(): boolean
	local lv = xpLevel()
	if lv then
		return lv >= Config.Ranked.MIN_LEVEL
	end
	return Config.IsRankedUnlocked(profile)
end

function LobbyUIController.Toast(text: string, kind: string?)
	if ready then
		Kit.Toast(R.toast, text, kind)
	end
end
local toast = LobbyUIController.Toast

local function seated(): boolean
	local tid = player:GetAttribute("TableId")
	return type(tid) == "string" and tid ~= ""
end

local function hasVip(): boolean
	return type(profile) == "table" and type(profile.passes) == "table" and profile.passes.VipLab == true
end

local function ctrl(name: string): any
	return U.Controller(name)
end

local function click()
	U.Sfx("Click")
end

--------------------------------------------------------------------------- sheets
function LobbyUIController.CloseSheets()
	if not ready then
		return
	end
	for _, s in R.sheets do
		s.Visible = false
	end
	openSheet = nil
	R.scrim.Visible = false
	if GuiService.SelectedObject and GuiService.SelectedObject:IsDescendantOf(lg) then
		GuiService.SelectedObject = nil
	end
end

function LobbyUIController.ShowSheet(name: string)
	if not ready then
		return
	end
	local sheet = R.root:FindFirstChild(name)
	if not sheet then
		return
	end
	for _, s in R.sheets do
		if s ~= sheet then
			s.Visible = false
		end
	end
	local shop = ctrl("ShopController")
	if shop and type(shop.IsOpen) == "function" and shop.IsOpen() then
		pcall(shop.Close)
	end
	R.scrim.Visible = true
	Kit.Show(sheet)
	openSheet = sheet
	if Kit.IsGamepad() then
		local first = sheet:FindFirstChild("Body") and sheet.Body:FindFirstChildWhichIsA("GuiButton", true)
		GuiService.SelectedObject = first or sheet.Header.Close
	end
end

--------------------------------------------------------------------------- HUD overlap
-- HUD.Stats / HUD.Buttons (Agent C) duplicate the lobby pill + rail: hide them while in the lobby only.
local function setHudLobbyMode(inLobby: boolean)
	local hud = U.PlayerGui():FindFirstChild("HUD")
	if not hud then
		return
	end
	for _, n in { "Stats", "Buttons" } do
		local o = hud:FindFirstChild(n)
		if o and o:IsA("GuiObject") then
			if inLobby then
				if hudHidden[o] == nil then
					hudHidden[o] = o.Visible
				end
				o.Visible = false
			elseif hudHidden[o] ~= nil then
				o.Visible = hudHidden[o]
				hudHidden[o] = nil
			end
		end
	end
end

--------------------------------------------------------------------------- main screen
local function glimmerValue(): number
	local g = player:GetAttribute("Glimmer")
	if typeof(g) ~= "number" and type(profile) == "table" then
		g = profile.glimmer
	end
	return tonumber(g) or 0
end

local function canClaimDaily(): boolean
	return type(profile) == "table" and type(profile.daily) == "table" and profile.daily.canClaim == true
end

local function hasForeignLeave(): boolean
	local tg = U.PlayerGui():FindFirstChild("TableGui")
	return tg ~= nil and tg:FindFirstChild("LeaveButton", true) ~= nil
end

--------------------------------------------------------------------------- level badge
function refreshLevelBadge()
	if not ready or not R.levelBadge then
		return
	end
	local lv = xpLevel()
	R.levelBadge.Visible = lv ~= nil
	if not lv then
		return
	end
	R.levelText.Text = string.format("Lv %d", lv)
	local into = tonumber(player:GetAttribute("XP")) or (type(profile) == "table" and type(profile.level) == "table" and tonumber(profile.level.into)) or 0
	local need = tonumber(player:GetAttribute("XPNext")) or (type(profile) == "table" and type(profile.level) == "table" and tonumber(profile.level.need)) or 0
	local frac = need > 0 and math.clamp(into / need, 0, 1) or 1
	Kit.Tween(R.levelFill, 0.4, { Size = UDim2.fromScale(math.max(frac, 0.04), 1) })
end

-- keep the badge just left of the auto-sized Glimmer pill (offsets are in unscaled design units)
local function placeLevelBadge()
	if not R.levelBadge then
		return
	end
	local sc = lg:FindFirstChild("AutoScale") :: UIScale?
	local s = (sc and sc.Scale > 0) and sc.Scale or 1
	local w = R.pill.AbsoluteSize.X / s
	R.levelBadge.Position = UDim2.new(1, -16 - math.max(w, 60) - 10, 0, 12)
end

--------------------------------------------------------------------------- Rosie's Bar card
local function queueCtrl(): any
	return ctrl("QueueUIController")
end

function refreshRosieCard()
	if not ready or not R.solo then
		return
	end
	local q = queueCtrl()
	local st = q and type(q.GetState) == "function" and q.GetState() or nil
	local pos = q and type(q.MyPosition) == "function" and q.MyPosition() or 0
	local n = st and type(st.entries) == "table" and #st.entries or 0
	local playing = st and type(st.playing) == "table" and #st.playing or 0
	local bars = st and tonumber(st.bars) or 0
	if pos > 0 then
		R.solo.Sub.Text = string.format("You're #%d of %d in line", pos, n) .. (q.EtaText and ("  ·  " .. q.EtaText(pos):gsub("^Your turn in ", "")) or "")
		R.soloTag.Text = "LEAVE"
		R.solo.Tag.BackgroundColor3 = C.Plum
		R.soloTag.TextColor3 = C.White
	else
		if n == 0 and (bars == 0 or playing < bars) then
			R.solo.Sub.Text = string.format("%s is free! One-on-one at the bar", Theme.HOST_NAME or "Rosie")
		else
			local waitS = type(q.WaitSeconds) == "function" and q.WaitSeconds(0) or 0
			R.solo.Sub.Text = string.format("%d in line", n)
				.. (waitS >= 60 and string.format("  ·  ~%d min wait", math.floor(waitS / 60 + 0.5)) or "  ·  first come, first served")
		end
		R.soloTag.Text = "JOIN  ▶"
		R.solo.Tag.BackgroundColor3 = soloTagColor or C.White
		R.soloTag.TextColor3 = soloTagTextColor or C.Pink
	end
end

local function toggleRosieQueue()
	local q = queueCtrl()
	if not q or type(q.Join) ~= "function" then
		joinQueue("Solo", R.solo)
		return
	end
	if busy then
		return
	end
	busy = true
	local okRun, runErr = pcall(function()
		click()
		local queued = q.MyPosition() > 0
		local old = R.solo.Sub.Text
		R.solo.Sub.Text = queued and "Leaving the line..." or "Joining the line..."
		local ok, err
		if queued then
			ok, err = q.Leave()
		else
			ok, err = q.Join()
		end
		R.solo.Sub.Text = old
		if ok then
			if not queued then
				LobbyUIController.CloseSheets()
				U.CallFirst(q, { "Expand" })
				toast("You're in line for " .. tostring(Theme.HOST_NAME or "Rosie") .. "'s bar!", "Reward")
			else
				toast("You left the line.", "Info")
			end
		else
			toast(errText(err, queued and "Couldn't leave the line." or "Couldn't join the line."), "Error")
		end
	end)
	busy = false
	if not okRun then
		warn("[LobbyUIController] " .. tostring(runErr))
	end
	refreshRosieCard()
end

local function refreshLobby()
	if not ready then
		return
	end
	local s = seated()
	R.main.Visible = not s
	R.leave.Visible = s and not hasForeignLeave()
	if s then
		LobbyUIController.CloseSheets()
	end
	setHudLobbyMode(not s)
	R.amount.Text = Kit.Comma(glimmerValue())
	R.dailyDot.Visible = canClaimDaily()
	local locked = not rankedUnlocked()
	R.rankedLock.Visible = locked
	R.rankedLock.Text.Text = string.format("🔒 Lv %d", Config.Ranked.MIN_LEVEL)
	R.ranked.Title.TextTransparency = locked and 0.35 or 0
	R.ranked.Icon.TextTransparency = locked and 0.35 or 0
	local lv = xpLevel()
	R.ranked.Sub.Text = locked and (lv and string.format("Unlocks at Lv %d (you're Lv %d)", Config.Ranked.MIN_LEVEL, lv)
		or string.format("Unlocks at player Lv %d", Config.Ranked.MIN_LEVEL)) or "Fixed stats. Pure nerve."
	refreshLevelBadge()
	refreshRosieCard()
end

local function withBusy(fn)
	if busy then
		return
	end
	busy = true
	local ok, err = pcall(fn)
	if not ok then
		warn("[LobbyUIController] " .. tostring(err))
	end
	busy = false
end

function joinQueue(mode: string, row: GuiObject)
	if mode == "Ranked" and not rankedUnlocked() then
		toast(string.format("Ranked unlocks at Lv %d. Play matches to earn XP!", Config.Ranked.MIN_LEVEL), "Info")
		return
	end
	withBusy(function()
		click()
		local sub = row:FindFirstChild("Sub") :: TextLabel?
		local old = sub and sub.Text
		if sub then
			sub.Text = (mode == "Solo" or mode == "Bots") and "Pouring your table..." or "Finding a table..."
		end
		local res = U.Invoke(Remotes and Remotes.JoinQueue, mode)
		if sub and old then
			sub.Text = old
		end
		if res.ok then
			LobbyUIController.CloseSheets()
		else
			toast(errText(res.err, "Couldn't join. Try again."), "Error")
		end
	end)
end

--------------------------------------------------------------------------- private table
local function refreshPrivate()
	local vip = hasVip()
	for _, n in Config.VipLab.ROUND_OPTIONS do
		local b = R.rounds:FindFirstChild("R" .. n) :: TextButton?
		if b then
			local on = privOpts.rounds == n
			b.BackgroundColor3 = on and C.Pink or C.Plum
			b.TextTransparency = (vip or n == Config.Round.ROUNDS_PER_MATCH) and 0 or 0.5
		end
	end
	R.specials.Text = privOpts.specials and "Special flasks: ON" or "Special flasks: OFF"
	R.specials.TextTransparency = vip and 0 or 0.5
	R.vipNote.Visible = not vip
end

local function openPrivate()
	click()
	R.createButton.Visible = true
	R.codeLabel.Visible = false
	if not hasVip() then
		privOpts.rounds = Config.Round.ROUNDS_PER_MATCH
		privOpts.specials = true
	end
	refreshPrivate()
	LobbyUIController.ShowSheet("PrivateSheet")
end

local function createPrivate()
	withBusy(function()
		click()
		local opts = hasVip() and { rounds = privOpts.rounds, specials = privOpts.specials } or {}
		R.createButton.Text = "Creating..."
		local res = U.Invoke(Remotes and Remotes.CreatePrivateTable, opts)
		R.createButton.Text = "Create table"
		if res.ok and type(res.data) == "table" then
			R.createButton.Visible = false
			R.codeLabel.Visible = true
			R.codeLabel.Text = "Code: " .. tostring(res.data.code)
			toast("Table ready! Share code " .. tostring(res.data.code), "Reward")
		else
			toast(errText(res.err, "Couldn't create a table."), "Error")
		end
	end)
end

local function sanitizeCode(text: string): string
	local up = string.upper(text or "")
	local out = {}
	for ch in up:gmatch("%w") do
		if string.find(Config.Queue.PRIVATE_CODE_ALPHABET, ch, 1, true) then
			table.insert(out, ch)
		end
	end
	return table.concat(out):sub(1, Config.Queue.PRIVATE_CODE_LENGTH)
end

local function joinByCode()
	local code = sanitizeCode(R.codeBox.Text)
	R.codeBox.Text = code
	if #code ~= Config.Queue.PRIVATE_CODE_LENGTH then
		toast(string.format("Codes are %d characters.", Config.Queue.PRIVATE_CODE_LENGTH), "Error")
		return
	end
	withBusy(function()
		click()
		R.joinCode.Text = "..."
		local res = U.Invoke(Remotes and Remotes.JoinByCode, code)
		R.joinCode.Text = "Join"
		if res.ok then
			LobbyUIController.CloseSheets()
		else
			toast(errText(res.err, "No table with that code."), "Error")
		end
	end)
end

--------------------------------------------------------------------------- daily
local function rewardText(r): string
	if type(r) ~= "table" then
		return "?"
	end
	local t
	if r.kind == "Glimmer" then
		t = string.format("✨ %d", r.amount or 0)
	elseif r.kind == "ReviveToken" then
		t = string.format("%d Revive", r.amount or 1)
	elseif r.kind == "Cosmetic" then
		t = (r.id and r.id:find("Hat")) and "Rosie hat" or "Flask skin"
	else
		t = tostring(r.kind)
	end
	if r.extra then
		t ..= " + " .. rewardText(r.extra)
	end
	return t
end

local function refreshDaily()
	if not ready then
		return
	end
	local daily = type(profile) == "table" and profile.daily or {}
	local day = tonumber(daily.day) or 0
	local canClaim = daily.canClaim == true
	local nextDay = canClaim and ((day % 7) + 1) or day
	for d = 1, 7 do
		local cell = R.track:FindFirstChild("Day" .. d)
		if cell then
			cell.Reward.Text = rewardText(Config.Daily.REWARDS[d])
			local stroke = cell:FindFirstChildOfClass("UIStroke")
			local done = (canClaim and d < nextDay) or (not canClaim and d <= day)
			local today = canClaim and d == nextDay
			cell.Check.Text = today and "TODAY" or (done and "✔" or "")
			cell.BackgroundColor3 = today and C.Rose or C.Plum
			cell.Reward.TextTransparency = done and 0.45 or 0
			if stroke then
				stroke.Color = today and C.PinkSoft or C.Pink
				stroke.Transparency = today and 0 or 0.8
				stroke.Thickness = today and 2.5 or 1.5
			end
		end
	end
	R.claim.Text = canClaim and "Claim" or "Come back tomorrow"
	R.claim.TextTransparency = canClaim and 0 or 0.35
	R.claim.AutoButtonColor = canClaim
	R.claim.BackgroundColor3 = canClaim and C.Pink or C.Plum
end

local function openDaily()
	click()
	refreshDaily()
	LobbyUIController.ShowSheet("DailySheet")
end

local function claimDaily()
	if not canClaimDaily() then
		toast("Come back tomorrow for the next reward.", "Info")
		return
	end
	withBusy(function()
		local res = U.Invoke(Remotes and Remotes.ClaimDaily)
		if res.ok then
			local d = type(res.data) == "table" and res.data or {}
			U.Sfx("Chime", 1.2)
			toast(string.format("Day %s: %s", tostring(d.day or "?"), rewardText(d.reward)), "Reward")
			if type(profile) == "table" and type(profile.daily) == "table" then
				profile.daily.canClaim = false
				profile.daily.day = tonumber(d.day) or profile.daily.day
			end
			refreshDaily()
			refreshLobby()
		else
			toast(errText(res.err, "Nothing to claim yet."), "Error")
		end
	end)
end

local function onProfile(view: any)
	if type(view) ~= "table" then
		return
	end
	profile = view
	refreshLobby()
	if ready and R.daily.Visible then
		refreshDaily()
	end
	if ready and R.private.Visible then
		refreshPrivate()
	end
	profileEvent:Fire(view)
end

--------------------------------------------------------------------------- settings
local function getVol(attr: string): number
	local v = player:GetAttribute(attr)
	return typeof(v) == "number" and v or 0.8
end

local function refreshSettings()
	if not ready then
		return
	end
	local on = player:GetAttribute("ReducedMotion") == true
	local sw = R.reduced.Switch
	sw.BackgroundColor3 = on and C.Pink or C.Ink
	sw.Knob.BackgroundColor3 = on and C.White or C.Muted
	Kit.Tween(sw.Knob, 0.15, { Position = on and UDim2.new(1, -30, 0.5, 0) or UDim2.new(0, 4, 0.5, 0) })
	for attr, frame in { MusicVolume = R.music, SfxVolume = R.sfx } do
		local fill = frame:FindFirstChild("Bar") and frame.Bar:FindFirstChild("Fill")
		if fill then
			fill.Size = UDim2.fromScale(getVol(attr), 1)
			fill.Visible = getVol(attr) > 0.001
		end
	end
end

local function setReducedMotion(on: boolean)
	player:SetAttribute("ReducedMotion", on)
	U.CallFirst(ctrl("EffectsController"), { "SetReducedMotion" }, on)
	refreshSettings()
end

local function stepVol(attr: string, delta: number)
	local v = math.clamp(math.floor((getVol(attr) + delta) * 10 + 0.5) / 10, 0, 1)
	player:SetAttribute(attr, v)
	if attr == "SfxVolume" then
		click()
	end
	refreshSettings()
end

function LobbyUIController.OpenSettings()
	if not ready then
		return
	end
	refreshSettings()
	sg.Enabled = true
	Kit.Show(R.settingsPanel)
	if Kit.IsGamepad() then
		GuiService.SelectedObject = R.reduced
	end
end

function LobbyUIController.CloseSettings()
	if not ready then
		return
	end
	sg.Enabled = false
	if GuiService.SelectedObject and GuiService.SelectedObject:IsDescendantOf(sg) then
		GuiService.SelectedObject = nil
	end
end

function LobbyUIController.ToggleSettings()
	if sg and sg.Enabled then
		LobbyUIController.CloseSettings()
	else
		LobbyUIController.OpenSettings()
	end
end

--------------------------------------------------------------------------- lifecycle
function LobbyUIController.Init()
	Remotes = require(Shared:WaitForChild("Remotes"))
	-- defaults so other controllers can read them right away
	if player:GetAttribute("ReducedMotion") == nil then
		player:SetAttribute("ReducedMotion", false)
	end
	if player:GetAttribute("MusicVolume") == nil then
		player:SetAttribute("MusicVolume", 0.6)
	end
	if player:GetAttribute("SfxVolume") == nil then
		player:SetAttribute("SfxVolume", 0.8)
	end
end

local function bindGui(): boolean
	lg = U.Gui("LobbyGui") :: ScreenGui
	sg = U.Gui("SettingsGui") :: ScreenGui
	if not lg or not sg then
		warn("[LobbyUIController] LobbyGui/SettingsGui missing")
		return false
	end
	local root = lg:WaitForChild("Root")
	R.root = root
	R.main = root:WaitForChild("Main")
	R.play = R.main:WaitForChild("Play")
	R.pill = R.main:WaitForChild("GlimmerPill")
	R.amount = R.pill:WaitForChild("Amount")
	R.rail = R.main:WaitForChild("Rail")
	R.dailyDot = R.rail:WaitForChild("Daily"):WaitForChild("Dot")
	R.leave = root:WaitForChild("LeaveSmall")
	R.scrim = root:WaitForChild("Scrim")
	R.toast = root:WaitForChild("Toast")
	R.playSheet = root:WaitForChild("PlaySheet")
	local pb = R.playSheet:WaitForChild("Body")
	R.solo = pb:WaitForChild("Solo")
	R.soloTag = R.solo:WaitForChild("Tag"):WaitForChild("Text")
	soloTagColor = R.solo.Tag.BackgroundColor3
	soloTagTextColor = R.soloTag.TextColor3
	R.bots = pb:WaitForChild("Bots", 5)
	R.levelBadge = R.main:WaitForChild("LevelBadge", 5)
	if R.levelBadge then
		R.levelText = R.levelBadge:WaitForChild("Level")
		R.levelFill = R.levelBadge:WaitForChild("Track"):WaitForChild("Fill")
	end
	R.quick = pb:WaitForChild("QuickPlay")
	R.ranked = pb:WaitForChild("Ranked")
	R.rankedLock = R.ranked:WaitForChild("Lock")
	R.privateRow = pb:WaitForChild("Private")
	local codeRow = pb:WaitForChild("CodeRow")
	R.codeBox = codeRow:WaitForChild("CodeBox")
	R.joinCode = codeRow:WaitForChild("Join")
	R.private = root:WaitForChild("PrivateSheet")
	local prb = R.private:WaitForChild("Body")
	R.rounds = prb:WaitForChild("Rounds")
	R.specials = prb:WaitForChild("SpecialsToggle")
	R.vipNote = prb:WaitForChild("VipNote")
	R.createButton = prb:WaitForChild("CreateButton")
	R.codeLabel = prb:WaitForChild("CodeLabel")
	R.daily = root:WaitForChild("DailySheet")
	R.track = R.daily:WaitForChild("Body"):WaitForChild("Track")
	R.claim = R.daily.Body:WaitForChild("ClaimButton")
	R.achievements = root:WaitForChild("AchievementsSheet")
	R.sheets = { R.playSheet, R.private, R.daily, R.achievements }

	local sroot = sg:WaitForChild("Root")
	R.settingsScrim = sroot:WaitForChild("Scrim")
	R.settingsPanel = sroot:WaitForChild("Panel")
	local sb = R.settingsPanel:WaitForChild("Body")
	R.reduced = sb:WaitForChild("ReducedMotion")
	R.music = sb:WaitForChild("Music")
	R.sfx = sb:WaitForChild("Sfx")
	R.settingsClose = R.settingsPanel:WaitForChild("Header"):WaitForChild("Close")

	Kit.Register(lg)
	Kit.Register(sg)
	lg.Enabled = true
	sg.Enabled = false
	for _, s in R.sheets do
		s.Visible = false
	end
	R.scrim.Visible = false
	R.toast.Visible = false
	return true
end

local function startPulse()
	local pulse = R.play:FindFirstChild("Pulse") :: UIScale?
	if not pulse then
		return
	end
	local tw = TweenService:Create(pulse, TweenInfo.new(1.1, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true), { Scale = 1.04 })
	local function update()
		if Kit.ReducedMotion() then
			tw:Cancel()
			pulse.Scale = 1
		else
			tw:Play()
		end
	end
	player:GetAttributeChangedSignal("ReducedMotion"):Connect(update)
	update()
end

local function connectButtons()
	R.play.Activated:Connect(function()
		click()
		LobbyUIController.ShowSheet("PlaySheet")
	end)
	R.pill.Activated:Connect(function()
		click()
		LobbyUIController.CloseSheets()
		U.CallFirst(ctrl("ShopController"), { "Open" }, "Items")
	end)
	R.rail.Shop.Activated:Connect(function()
		click()
		LobbyUIController.CloseSheets()
		U.CallFirst(ctrl("ShopController"), { "Open" })
	end)
	R.rail.Achievements.Activated:Connect(function()
		click()
		local called = U.CallFirst(ctrl("AchievementsController"), { "Open" })
		if not called then
			LobbyUIController.ShowSheet("AchievementsSheet")
		end
	end)
	R.rail.Daily.Activated:Connect(openDaily)
	R.rail.Settings.Activated:Connect(function()
		click()
		LobbyUIController.CloseSheets()
		LobbyUIController.OpenSettings()
	end)
	R.scrim.Activated:Connect(LobbyUIController.CloseSheets)
	for _, s in R.sheets do
		local header = s:FindFirstChild("Header")
		local close = header and header:FindFirstChild("Close")
		if close then
			close.Activated:Connect(function()
				click()
				LobbyUIController.CloseSheets()
			end)
		end
	end
	R.private.Header.Back.Activated:Connect(function()
		click()
		LobbyUIController.ShowSheet("PlaySheet")
	end)

	-- play sheet
	R.solo.Activated:Connect(toggleRosieQueue)
	if R.bots then
		R.bots.Activated:Connect(function()
			joinQueue("Bots", R.bots)
		end)
	end
	if R.levelBadge then
		R.levelBadge.Activated:Connect(function()
			click()
			local lv = xpLevel() or 1
			local into = tonumber(player:GetAttribute("XP")) or 0
			local need = tonumber(player:GetAttribute("XPNext")) or 0
			toast(need > 0 and string.format("Lv %d  ·  %d / %d XP to Lv %d", lv, into, need, lv + 1) or string.format("Lv %d", lv), "Info")
		end)
	end
	R.quick.Activated:Connect(function()
		joinQueue("Casual", R.quick)
	end)
	R.ranked.Activated:Connect(function()
		joinQueue("Ranked", R.ranked)
	end)
	R.privateRow.Activated:Connect(openPrivate)
	R.joinCode.Activated:Connect(joinByCode)
	R.codeBox:GetPropertyChangedSignal("Text"):Connect(function()
		local t = R.codeBox.Text
		if #t > Config.Queue.PRIVATE_CODE_LENGTH + 2 then
			R.codeBox.Text = t:sub(1, Config.Queue.PRIVATE_CODE_LENGTH + 2)
		end
	end)
	R.codeBox.FocusLost:Connect(function(enter)
		R.codeBox.Text = sanitizeCode(R.codeBox.Text)
		if enter and #R.codeBox.Text > 0 then
			joinByCode()
		end
	end)

	-- private sheet
	for _, n in Config.VipLab.ROUND_OPTIONS do
		local b = R.rounds:FindFirstChild("R" .. n)
		if b then
			b.Activated:Connect(function()
				if not hasVip() and n ~= Config.Round.ROUNDS_PER_MATCH then
					toast("Custom round counts need the VIP Lab pass.", "Info")
					return
				end
				click()
				privOpts.rounds = n
				refreshPrivate()
			end)
		end
	end
	R.specials.Activated:Connect(function()
		if not hasVip() then
			toast("Toggling specials needs the VIP Lab pass.", "Info")
			return
		end
		click()
		privOpts.specials = not privOpts.specials
		refreshPrivate()
	end)
	R.createButton.Activated:Connect(createPrivate)

	-- daily
	R.claim.Activated:Connect(claimDaily)

	-- leave (seated)
	R.leave.Activated:Connect(function()
		click()
		if Remotes and Remotes.LeaveTable then
			Remotes.LeaveTable:FireServer()
		end
	end)

	-- settings
	R.settingsClose.Activated:Connect(function()
		click()
		LobbyUIController.CloseSettings()
	end)
	R.settingsScrim.Activated:Connect(LobbyUIController.CloseSettings)
	R.reduced.Activated:Connect(function()
		click()
		setReducedMotion(player:GetAttribute("ReducedMotion") ~= true)
	end)
	for attr, frame in { MusicVolume = R.music, SfxVolume = R.sfx } do
		frame:WaitForChild("Minus").Activated:Connect(function()
			stepVol(attr, -0.1)
		end)
		frame:WaitForChild("Plus").Activated:Connect(function()
			stepVol(attr, 0.1)
		end)
	end
	-- HUD gear (Agent C's HUD) opens the same settings, if that button exists.
	task.spawn(function()
		local hud = U.PlayerGui():WaitForChild("HUD", 20)
		local buttons = hud and hud:WaitForChild("Buttons", 5)
		local gear = buttons and buttons:WaitForChild("SettingsButton", 5)
		if gear and gear:IsA("GuiButton") then
			gear.Activated:Connect(function()
				click()
				LobbyUIController.ToggleSettings()
			end)
		end
	end)

	-- gamepad B closes the top-most lobby layer
	UserInputService.InputBegan:Connect(function(input)
		if input.KeyCode ~= Enum.KeyCode.ButtonB then
			return
		end
		if sg.Enabled then
			LobbyUIController.CloseSettings()
		elseif openSheet then
			LobbyUIController.CloseSheets()
		end
	end)
end

function LobbyUIController.Start()
	if Remotes and Remotes.ProfileSync then
		Remotes.ProfileSync.OnClientEvent:Connect(onProfile)
	end
	task.spawn(function()
		if not bindGui() then
			return
		end
		ready = true
		connectButtons()
		startPulse()
		R.solo.Title.Text = tostring(Theme.HOST_NAME or "Rosie") .. "'s Bar"
		for _, a in { "Level", "XP", "XPNext" } do
			player:GetAttributeChangedSignal(a):Connect(refreshLobby)
		end
		R.pill:GetPropertyChangedSignal("AbsoluteSize"):Connect(placeLevelBadge)
		lg:FindFirstChild("AutoScale"):GetPropertyChangedSignal("Scale"):Connect(placeLevelBadge)
		placeLevelBadge()
		-- queue state from QueueUIController (auto-loaded sibling)
		task.spawn(function()
			for _ = 1, 50 do
				local q = queueCtrl()
				if q and q.Changed then
					q.Changed:Connect(refreshRosieCard)
					break
				end
				task.wait(0.2)
			end
			refreshRosieCard()
		end)
		-- push initial reduced-motion state to EffectsController
		U.CallFirst(ctrl("EffectsController"), { "SetReducedMotion" }, player:GetAttribute("ReducedMotion") == true)

		player:GetAttributeChangedSignal("TableId"):Connect(refreshLobby)
		player:GetAttributeChangedSignal("Glimmer"):Connect(refreshLobby)
		player:GetAttributeChangedSignal("ReducedMotion"):Connect(refreshSettings)
		player:GetAttributeChangedSignal("MusicVolume"):Connect(refreshSettings)
		player:GetAttributeChangedSignal("SfxVolume"):Connect(refreshSettings)
		refreshLobby()
		refreshSettings()

		local res = U.Invoke(Remotes and Remotes.GetProfile)
		if res.ok then
			onProfile(res.data)
		end
	end)
end

return LobbyUIController
