-- LobbyUIController (Agent E). LobbyGui (Quick Play / Ranked (level-locked) / Solo / Private table /
-- Join by code / Leave), daily reward popup with 7-day track, SettingsGui.
-- Settings are LocalPlayer attributes read by other controllers:
--   ReducedMotion: boolean (also EffectsController.SetReducedMotion(b)), MusicVolume 0..1, SfxVolume 0..1.
-- Level for the Ranked lock = LobbyUIController.LevelFromProfile(view) = Config.LevelFromUpgrades(view)
--   (sum of upgrade levels across tracks; the exact helper the server's Ranked gate uses).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local TableUI = require(script.Parent:WaitForChild("TableUIController"))
local U = require(script.Parent.TableUIController:WaitForChild("UIUtil"))

local player = Players.LocalPlayer
local Remotes: any = nil

local LobbyUIController = {}

local lg: ScreenGui, sg: ScreenGui
local R: { [string]: any } = {}
local ready = false
local busy = false
local profile: any = nil
local dailyAutoShown = false
local privOpts = { rounds = 10, specials = true }

function LobbyUIController.LevelFromProfile(view: any): number
	return Config.LevelFromUpgrades(view)
end

local function seated(): boolean
	local tid = player:GetAttribute("TableId")
	return type(tid) == "string" and tid ~= ""
end

local function hasVip(): boolean
	return type(profile) == "table" and type(profile.passes) == "table" and profile.passes.VipLab == true
end

local function status(text: string)
	if ready then
		R.status.Text = text
	end
end

--------------------------------------------------------------------------- lobby
local function refreshLobby()
	if not ready then
		return
	end
	local s = seated()
	R.panel.Visible = not s
	R.leaveSmall.Visible = s
	local locked = not Config.IsRankedUnlocked(profile)
	R.rankedLock.Visible = locked
	R.rankedLock.Text = string.format("🔒 Level %d", Config.Ranked.MIN_LEVEL)
	R.ranked.BackgroundTransparency = locked and 0.4 or 0
	local canClaim = type(profile) == "table" and type(profile.daily) == "table" and profile.daily.canClaim == true
	R.dailyButton.Text = canClaim and "Daily Reward ✦" or "Daily Reward"
	if s then
		R.privateDialog.Visible = false
		R.daily.Visible = false -- never cover the table; reopen from the lobby panel
	end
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

local function joinQueue(mode: string)
	if mode == "Ranked" and not Config.IsRankedUnlocked(profile) then
		U.Toast(string.format("Ranked unlocks at level %d. Keep brewing!", Config.Ranked.MIN_LEVEL), "Info")
		return
	end
	withBusy(function()
		U.Sfx("Click")
		status(mode == "Solo" and "Setting a table for you and the apprentices..." or "Finding a table...")
		local res = U.Invoke(Remotes and Remotes.JoinQueue, mode)
		if res.ok then
			local d = res.data or {}
			status(string.format("Seated at %s%s", tostring(d.tableId or "a table"), d.seatIndex and (", seat " .. d.seatIndex) or ""))
		else
			status("Pick a table, apprentice.")
			U.Toast(tostring(res.err or "Couldn't join"), "Error")
		end
	end)
end

local function refreshPrivateDialog()
	local vip = hasVip()
	for _, n in Config.VipLab.ROUND_OPTIONS do
		local b = R.rounds:FindFirstChild("R" .. n) :: TextButton?
		if b then
			local on = privOpts.rounds == n
			b.BackgroundColor3 = on and U.Colors.green or U.Colors.woodLight
			b.BackgroundTransparency = (vip or n == Config.Round.ROUNDS_PER_MATCH) and 0 or 0.5
		end
	end
	R.specials.Text = privOpts.specials and "Specials: ON" or "Specials: OFF"
	R.vipNote.Visible = not vip
end

local function createPrivate()
	withBusy(function()
		U.Sfx("Click")
		local opts = hasVip() and { rounds = privOpts.rounds, specials = privOpts.specials } or {}
		local res = U.Invoke(Remotes and Remotes.CreatePrivateTable, opts)
		if res.ok and type(res.data) == "table" then
			R.createButton.Visible = false
			R.codeLabel.Visible = true
			R.codeLabel.Text = "Code: " .. tostring(res.data.code)
			status("Share code " .. tostring(res.data.code) .. " with friends!")
			U.Toast("Private table brewed! Code " .. tostring(res.data.code), "Reward")
		else
			U.Toast(tostring(res.err or "Couldn't create a table"), "Error")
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
		U.Toast(string.format("Codes are %d characters.", Config.Queue.PRIVATE_CODE_LENGTH), "Error")
		return
	end
	withBusy(function()
		U.Sfx("Click")
		status("Looking for table " .. code .. "...")
		local res = U.Invoke(Remotes and Remotes.JoinByCode, code)
		if res.ok then
			status("Joined private table " .. code)
		else
			status("Pick a table, apprentice.")
			U.Toast(tostring(res.err or "No table with that code"), "Error")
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
		t = string.format("✦ %d", r.amount or 0)
	elseif r.kind == "ReviveToken" then
		t = string.format("%d Revive", r.amount or 1)
	elseif r.kind == "Cosmetic" then
		t = (r.id and r.id:find("Hat")) and "Host hat" or "Flask skin"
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
		local slot = R.track:FindFirstChild("Day" .. d)
		if slot then
			local rewardLabel = slot:FindFirstChild("Reward") :: TextLabel
			rewardLabel.Text = rewardText(Config.Daily.REWARDS[d])
			local check = slot:FindFirstChild("Check") :: TextLabel
			local stroke = slot:FindFirstChildOfClass("UIStroke")
			if d < nextDay or (not canClaim and d <= day) then
				check.Text = "✔"
			elseif d == nextDay and canClaim then
				check.Text = "TODAY"
			else
				check.Text = ""
			end
			if stroke then
				stroke.Color = (d == nextDay and canClaim) and U.Colors.glimmer or U.Colors.brass
				stroke.Thickness = (d == nextDay and canClaim) and 5 or 3
			end
		end
	end
	R.claim.Text = canClaim and "Claim" or "Come back tomorrow"
	R.claim.BackgroundTransparency = canClaim and 0 or 0.45
	R.claim.Active = canClaim
end

local function openDaily()
	refreshDaily()
	R.daily.Visible = true
end

local function claimDaily()
	if not R.claim.Active then
		return
	end
	withBusy(function()
		local res = U.Invoke(Remotes and Remotes.ClaimDaily)
		if res.ok then
			local d = type(res.data) == "table" and res.data or {}
			U.Sfx("Chime", 1.2)
			U.Toast(string.format("Day %s reward: %s", tostring(d.day or "?"), rewardText(d.reward)), "Reward")
			if type(profile) == "table" and type(profile.daily) == "table" then
				profile.daily.canClaim = false
				profile.daily.day = tonumber(d.day) or profile.daily.day
			end
			refreshDaily()
			refreshLobby()
		else
			U.Toast(tostring(res.err or "Nothing to claim yet"), "Error")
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
	if ready and not dailyAutoShown and type(view.daily) == "table" and view.daily.canClaim == true and not seated() then
		dailyAutoShown = true
		openDaily()
	end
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
	R.reduced.Text = player:GetAttribute("ReducedMotion") == true and "Reduced motion: ON" or "Reduced motion: OFF"
	for attr, frame in { MusicVolume = R.music, SfxVolume = R.sfx } do
		local fill = frame:FindFirstChild("Bar") and frame.Bar:FindFirstChild("Fill")
		if fill then
			fill.Size = UDim2.fromScale(getVol(attr), 1)
		end
	end
end

local function setReducedMotion(on: boolean)
	player:SetAttribute("ReducedMotion", on)
	U.CallFirst(U.Controller("EffectsController"), { "SetReducedMotion" }, on)
	refreshSettings()
end

local function stepVol(attr: string, delta: number)
	local v = math.clamp(math.floor((getVol(attr) + delta) * 10 + 0.5) / 10, 0, 1)
	player:SetAttribute(attr, v)
	if attr == "SfxVolume" then
		U.Sfx("Click")
	end
	refreshSettings()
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
	local hud = U.Gui("HUD")
	if not lg or not sg or not hud then
		warn("[LobbyUIController] LobbyGui/SettingsGui/HUD missing")
		return false
	end
	U.AutoScale(lg)
	U.AutoScale(sg)
	R.panel = lg:WaitForChild("Panel")
	local modes = R.panel:WaitForChild("Modes")
	R.ranked = modes:WaitForChild("Ranked")
	R.rankedLock = R.ranked:WaitForChild("Lock")
	R.dailyButton = modes:WaitForChild("DailyButton")
	R.codeBox = modes:WaitForChild("CodeBox")
	R.modes = modes
	R.status = R.panel:WaitForChild("Status")
	R.leaveSmall = lg:WaitForChild("LeaveSmall")
	R.privateDialog = lg:WaitForChild("PrivateDialog")
	R.rounds = R.privateDialog:WaitForChild("Rounds")
	R.specials = R.privateDialog:WaitForChild("SpecialsToggle")
	R.vipNote = R.privateDialog:WaitForChild("VipNote")
	R.createButton = R.privateDialog:WaitForChild("CreateButton")
	R.codeLabel = R.privateDialog:WaitForChild("CodeLabel")
	R.daily = lg:WaitForChild("DailyPopup")
	R.track = R.daily:WaitForChild("Track")
	R.claim = R.daily:WaitForChild("ClaimButton")
	local sp = sg:WaitForChild("Panel")
	R.reduced = sp:WaitForChild("ReducedMotion")
	R.music = sp:WaitForChild("Music")
	R.sfx = sp:WaitForChild("Sfx")
	R.settingsClose = sp:WaitForChild("Close")
	R.settingsButton = hud:WaitForChild("Buttons"):WaitForChild("SettingsButton")
	lg.Enabled = true
	sg.Enabled = false
	return true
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

		R.modes.QuickPlay.Activated:Connect(function()
			joinQueue("Casual")
		end)
		R.ranked.Activated:Connect(function()
			joinQueue("Ranked")
		end)
		R.modes.Solo.Activated:Connect(function()
			joinQueue("Solo")
		end)
		R.modes.CreatePrivate.Activated:Connect(function()
			R.createButton.Visible = true
			R.codeLabel.Visible = false
			refreshPrivateDialog()
			R.privateDialog.Visible = true
		end)
		R.modes.JoinCode.Activated:Connect(joinByCode)
		R.codeBox.FocusLost:Connect(function(enter)
			R.codeBox.Text = sanitizeCode(R.codeBox.Text)
			if enter then
				joinByCode()
			end
		end)
		R.dailyButton.Activated:Connect(openDaily)
		R.leaveSmall.Activated:Connect(function()
			if Remotes and Remotes.LeaveTable then
				Remotes.LeaveTable:FireServer()
			end
			U.Sfx("Click")
		end)

		for _, n in Config.VipLab.ROUND_OPTIONS do
			local b = R.rounds:FindFirstChild("R" .. n)
			if b then
				b.Activated:Connect(function()
					if not hasVip() and n ~= Config.Round.ROUNDS_PER_MATCH then
						U.Toast("Custom round counts need the VIP Lab pass.", "Info")
						return
					end
					privOpts.rounds = n
					refreshPrivateDialog()
				end)
			end
		end
		R.specials.Activated:Connect(function()
			if not hasVip() then
				U.Toast("Toggling specials needs the VIP Lab pass.", "Info")
				return
			end
			privOpts.specials = not privOpts.specials
			refreshPrivateDialog()
		end)
		R.createButton.Activated:Connect(createPrivate)
		;(R.privateDialog:WaitForChild("Close") :: TextButton).Activated:Connect(function()
			R.privateDialog.Visible = false
		end)
		;(R.daily:WaitForChild("Close") :: TextButton).Activated:Connect(function()
			R.daily.Visible = false
		end)
		R.claim.Activated:Connect(claimDaily)

		R.settingsButton.Activated:Connect(function()
			refreshSettings()
			sg.Enabled = not sg.Enabled
			U.Sfx("Click")
		end)
		R.settingsClose.Activated:Connect(function()
			sg.Enabled = false
		end)
		R.reduced.Activated:Connect(function()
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
		-- push initial reduced-motion state to EffectsController
		U.CallFirst(U.Controller("EffectsController"), { "SetReducedMotion" }, player:GetAttribute("ReducedMotion") == true)

		player:GetAttributeChangedSignal("TableId"):Connect(refreshLobby)
		player:GetAttributeChangedSignal("ReducedMotion"):Connect(refreshSettings)
		refreshLobby()
		refreshSettings()

		local res = U.Invoke(Remotes and Remotes.GetProfile)
		if res.ok then
			onProfile(res.data)
		end
	end)
end

return LobbyUIController
