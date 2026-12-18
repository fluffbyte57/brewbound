-- LobbyUIController (Agent L). Minimal lobby in the pink/black Theme:
--   * one big PLAY button (bottom centre) -> Play sheet: Solo vs Rosie (featured), Quick Play,
--     Ranked (lock + "Lv 5" until unlocked), Private Table (sub-sheet, VIP rules), Join with code.
--   * Glimmer pill (top right; tap = Shop > Items).
--   * icon rail (right edge): Shop, Awards (AchievementsController), Daily (pink dot when claimable), Settings.
--   * the whole lobby hides while seated at a table and comes back when TableId clears.
-- PUBLIC API
--   LobbyUIController.LevelFromProfile(view) -> number   (= Config.LevelFromUpgrades)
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

local SOLO_SUB = "One-on-one at the bar"

local ERRORS = {
	TablesBusy = "Every table is busy. Try again in a moment.",
	RankedLocked = string.format("Ranked unlocks at Level %d.", Config.Ranked.MIN_LEVEL),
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
	local locked = not Config.IsRankedUnlocked(profile)
	R.rankedLock.Visible = locked
	R.rankedLock.Text.Text = string.format("🔒 Lv %d", Config.Ranked.MIN_LEVEL)
	R.ranked.Title.TextTransparency = locked and 0.35 or 0
	R.ranked.Icon.TextTransparency = locked and 0.35 or 0
	R.ranked.Sub.Text = locked and string.format("Reach Level %d with upgrades", Config.Ranked.MIN_LEVEL) or "Fixed stats. Pure nerve."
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

local function joinQueue(mode: string, row: GuiObject)
	if mode == "Ranked" and not Config.IsRankedUnlocked(profile) then
		toast(string.format("Ranked unlocks at Level %d. Buy upgrades in the Shop!", Config.Ranked.MIN_LEVEL), "Info")
		return
	end
	withBusy(function()
		click()
		local sub = row:FindFirstChild("Sub") :: TextLabel?
		local old = sub and sub.Text
		if sub then
			sub.Text = mode == "Solo" and "Pouring your table..." or "Finding a table..."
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
	R.solo.Activated:Connect(function()
		joinQueue("Solo", R.solo)
	end)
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
		R.solo.Sub.Text = SOLO_SUB
		R.solo.Title.Text = "Solo vs " .. tostring(Theme.HOST_NAME or "Rosie")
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
