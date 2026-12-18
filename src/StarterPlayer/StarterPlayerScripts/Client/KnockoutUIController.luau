-- KnockoutUIController (owner: Agent C, client match). Built at runtime, Theme styled, minimal:
--   * KnockoutGui: a short "Knocked out!" title (after our drink animation reveals the result), one
--     small revive card (Casual / Solo / Private, once per match; RequestRevive), and in multiplayer a
--     compact spectate pill (< Watching Name >  Cheer). Emoji reactions still float up (keys 1-6).
--   * ResultsGui: one clean results card: winner, your points, Glimmer earned, Rematch + Leave.
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Theme = require(Shared:WaitForChild("Theme"))
local TableUI = require(script.Parent:WaitForChild("TableUIController"))
local U = require(script.Parent.TableUIController:WaitForChild("UIUtil"))
local C = Theme.Color

local player = Players.LocalPlayer
local Remotes: any = nil
local S = TableUI.State

local KnockoutUIController = {}

local ko: ScreenGui, rg: ScreenGui
local R: { [string]: any } = {}
local ready = false
local koShown = false
local offeredThisKO = false
local revivedThisMatch = false
local cheeredRound = -1
local lastReaction = 0
local voteToken = 0
local reviveBusy = false

local REVIVE_ERRORS = {
	ComingSoon = "Revives are coming soon",
	AlreadyRevived = "Only one revive per match",
	RankedNoRevive = "No revives at Ranked tables",
	ModeNoRevive = "No revives at this table",
	MatchNotLive = "The match is over",
	NotKnockedOut = "You're still standing!",
	HostNoRevive = "Rosie can't be revived",
}

local function ctrl(name)
	return U.Controller(name)
end

local function waitForDrinkReveal()
	local H = ctrl("HandsController")
	if H and H.WaitForReveal then
		pcall(H.WaitForReveal)
	end
end

local function pillButton(props)
	local b = U.New("TextButton", {
		Name = props.Name,
		AnchorPoint = props.AnchorPoint or Vector2.zero,
		Position = props.Position,
		Size = props.Size,
		BackgroundColor3 = props.Color or C.Pink,
		Text = props.Text or "",
		FontFace = Theme.Font.Title,
		TextSize = props.TextSize or 22,
		TextColor3 = C.White,
		AutoButtonColor = true,
		Parent = props.Parent,
	}, { U.Corner(UDim.new(1, 0)) })
	return b
end

local function setBtn(b: GuiButton, on: boolean)
	b.Active = on
	b.AutoButtonColor = on
	b.BackgroundTransparency = on and 0 or 0.5
	if b:IsA("TextButton") then b.TextTransparency = on and 0 or 0.4 end
end

--------------------------------------------------------------------------- build
local function build()
	for _, g in { ko, rg } do
		for _, c in g:GetChildren() do
			if not c:IsA("UIScale") then c:Destroy() end
		end
		g.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
		U.MatchScale(g)
	end

	-- knockout title
	local koTitle = U.Label({
		Name = "KOTitle",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.3),
		Size = UDim2.fromOffset(600, 70),
		FontFace = Theme.Font.Title,
		TextSize = 60,
		TextColor3 = C.Pink,
		Text = "Knocked out!",
		Visible = false,
		Parent = ko,
	})
	U.New("UIStroke", { Color = C.Ink, Thickness = 3, Transparency = 0.2, Parent = koTitle })
	R.koScale = U.New("UIScale", { Parent = koTitle })
	R.koSub = U.Label({
		Name = "Sub",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 1, 2),
		Size = UDim2.fromOffset(600, 24),
		FontFace = Theme.Font.Body,
		TextSize = 19,
		TextStrokeColor3 = C.Ink,
		TextStrokeTransparency = 0.6,
		Text = "Your fizz boiled over.",
		Parent = koTitle,
	})
	R.koTitle = koTitle

	-- revive card (bottom centre, small)
	local rev = U.Panel({
		Name = "Revive",
		AnchorPoint = Vector2.new(0.5, 1),
		Position = UDim2.new(0.5, 0, 1, -18),
		Size = UDim2.fromOffset(430, 92),
		BackgroundTransparency = 0.15,
		Visible = false,
		Parent = ko,
	})
	U.Stroke(C.PinkSoft, 1, 0.7).Parent = rev
	U.Label({
		Position = UDim2.new(0, 20, 0, 14),
		Size = UDim2.new(1, -220, 0, 30),
		FontFace = Theme.Font.Title,
		TextSize = 26,
		TextXAlignment = Enum.TextXAlignment.Left,
		Text = "Revive?",
		Parent = rev,
	})
	R.reviveBody = U.Label({
		Position = UDim2.new(0, 20, 0, 46),
		Size = UDim2.new(1, -220, 0, 34),
		FontFace = Theme.Font.Body,
		TextSize = 15,
		TextColor3 = C.Muted,
		TextWrapped = true,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top,
		Text = "",
		Parent = rev,
	})
	R.reviveButton = pillButton({
		Name = "ReviveButton",
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -62, 0.5, 0),
		Size = UDim2.fromOffset(136, 56),
		Text = "Revive",
		Parent = rev,
	})
	local close = U.New("TextButton", {
		Name = "Close",
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -10, 0.5, 0),
		Size = UDim2.fromOffset(44, 44),
		BackgroundColor3 = C.Plum,
		Text = "",
		Parent = rev,
	}, { U.Corner(UDim.new(1, 0)) })
	for _, rot in { 45, -45 } do
		U.New("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromOffset(16, 3),
			Rotation = rot,
			BackgroundColor3 = C.White,
			Parent = close,
		}, { U.Corner(UDim.new(1, 0)) })
	end
	R.reviveClose = close
	R.revive = rev

	-- spectate pill (multiplayer)
	local spec = U.Panel({
		Name = "Spectate",
		AnchorPoint = Vector2.new(0.5, 1),
		Position = UDim2.new(0.5, 0, 1, -18),
		Size = UDim2.fromOffset(440, 64),
		BackgroundTransparency = 0.25,
		Visible = false,
		Parent = ko,
	})
	local function arrow(name, text, x)
		return U.New("TextButton", {
			Name = name,
			AnchorPoint = Vector2.new(x, 0.5),
			Position = UDim2.new(x, x == 0 and 8 or -8, 0.5, 0),
			Size = UDim2.fromOffset(52, 52),
			BackgroundColor3 = C.Plum,
			Text = text,
			FontFace = Theme.Font.Title,
			TextSize = 24,
			TextColor3 = C.White,
			Parent = spec,
		}, { U.Corner(UDim.new(1, 0)) })
	end
	R.prev = arrow("Prev", "<", 0)
	R.cheer = pillButton({
		Name = "Cheer",
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -68, 0.5, 0),
		Size = UDim2.fromOffset(96, 48),
		Text = "Cheer",
		TextSize = 18,
		Parent = spec,
	})
	R.next = arrow("Next", ">", 1)
	R.target = U.Label({
		Position = UDim2.new(0, 68, 0, 0),
		Size = UDim2.new(1, -240, 1, 0),
		TextSize = 17,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Text = "Watching",
		Parent = spec,
	})
	R.spec = spec
	R.floatLayer = U.New("Frame", { Name = "FloatLayer", BackgroundTransparency = 1, Size = UDim2.fromScale(1, 1), Parent = ko })

	-- results card
	local card = U.Panel({
		Name = "Card",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(440, 336),
		BackgroundTransparency = 0.08,
		Parent = rg,
	})
	U.Stroke(C.Pink, 1.5, 0.5).Parent = card
	R.cardScale = U.New("UIScale", { Parent = card })
	R.place = U.Label({
		Position = UDim2.new(0, 0, 0, 18),
		Size = UDim2.new(1, 0, 0, 16),
		TextSize = 13,
		TextColor3 = C.Muted,
		Text = "MATCH OVER",
		Parent = card,
	})
	R.winner = U.Label({
		Position = UDim2.new(0, 16, 0, 36),
		Size = UDim2.new(1, -32, 0, 50),
		FontFace = Theme.Font.Title,
		TextSize = 44,
		TextColor3 = C.Pink,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Text = "You win!",
		Parent = card,
	})
	local function stat(x: number, caption: string)
		local f = U.New("Frame", {
			AnchorPoint = Vector2.new(0.5, 0),
			Position = UDim2.new(x, 0, 0, 104),
			Size = UDim2.fromOffset(170, 78),
			BackgroundColor3 = C.Plum,
			BackgroundTransparency = 0.3,
			Parent = card,
		}, { U.Corner(Theme.CornerSmall) })
		U.Label({
			Position = UDim2.new(0, 0, 0, 10),
			Size = UDim2.new(1, 0, 0, 14),
			TextSize = 12,
			TextColor3 = C.Muted,
			Text = caption,
			Parent = f,
		})
		return U.Label({
			Position = UDim2.new(0, 0, 0, 28),
			Size = UDim2.new(1, 0, 0, 40),
			FontFace = Theme.Font.Title,
			TextSize = 36,
			Text = "0",
			Parent = f,
		})
	end
	R.points = stat(0.29, "YOUR POINTS")
	R.glimmer = stat(0.71, "GLIMMER")
	R.glimmer.TextColor3 = C.PinkSoft
	-- XP row: "+48 XP  ·  Lv 7" (or LEVEL UP!) and a thin bar
	R.xp = U.Label({
		Name = "XP",
		Position = UDim2.new(0, 30, 0, 192),
		Size = UDim2.new(1, -60, 0, 22),
		TextSize = 17,
		RichText = true,
		Text = "",
		Parent = card,
	})
	local xpTrack = U.New("Frame", {
		Name = "XPTrack",
		Position = UDim2.new(0, 30, 0, 220),
		Size = UDim2.new(1, -60, 0, 6),
		BackgroundColor3 = C.White,
		BackgroundTransparency = 0.85,
		Parent = card,
	}, { U.Corner(UDim.new(1, 0)) })
	R.xpFill = U.New("Frame", {
		Size = UDim2.fromScale(0, 1),
		BackgroundColor3 = C.Pink,
		Parent = xpTrack,
	}, { U.Corner(UDim.new(1, 0)) })
	R.xpTrack = xpTrack
	R.yes = pillButton({
		Name = "Rematch",
		AnchorPoint = Vector2.new(0, 1),
		Position = UDim2.new(0, 22, 1, -22),
		Size = UDim2.new(0.5, -30, 0, 60),
		Text = "Rematch",
		Parent = card,
	})
	R.lobby = pillButton({
		Name = "Leave",
		AnchorPoint = Vector2.new(1, 1),
		Position = UDim2.new(1, -22, 1, -22),
		Size = UDim2.new(0.5, -30, 0, 60),
		Color = C.Plum,
		Text = "Leave",
		Parent = card,
	})
	R.card = card
	ko.Enabled = true
	rg.Enabled = false
end

--------------------------------------------------------------------------- spectate
local function currentTargetUserId(): number?
	local called, t = U.CallFirst(ctrl("SpectateController"), { "GetTarget" })
	if called and type(t) == "table" then
		return t.userId, t.displayName
	end
	return nil
end

local function refreshSpectate()
	if not ready then return end
	local multi = #S.seats > 2
	local show = koShown and multi and S.state ~= "GameOver" and S.tableId ~= "" and not R.revive.Visible
	R.spec.Visible = show
	if not show then return end
	local uid, label = currentTargetUserId()
	R.target.Text = "Watching " .. (uid and U.DisplayNameFor(uid, S.seats) or label or "the table")
	setBtn(R.cheer, cheeredRound ~= S.round and S.state == "Picking" and uid ~= nil)
end

local function cycle(dir: number)
	U.CallFirst(ctrl("SpectateController"), { dir > 0 and "Next" or "Prev" })
	U.Sfx("Click")
	task.delay(0.1, refreshSpectate)
end

local function cheer()
	if cheeredRound == S.round or S.state ~= "Picking" then return end
	cheeredRound = S.round
	local called = U.CallFirst(ctrl("SpectateController"), { "Cheer" })
	if not called and Remotes and Remotes.Cheer then
		local uid = currentTargetUserId()
		if uid then Remotes.Cheer:FireServer(uid) end
	end
	U.Toast(string.format("Cheered! +%ds on their timer.", Config.Spectate.CHEER_TIMER_BONUS), "Reward")
	refreshSpectate()
end

local function floatReaction(fromUserId: number, reaction: string)
	if not ready then return end
	local emoji = U.EMOJI[reaction]
	if not emoji then return end
	local l = U.Label({
		Text = emoji,
		TextScaled = true,
		Size = UDim2.fromOffset(48, 48),
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.new(0.25 + math.random() * 0.5, 0, 0.82, 0),
		Parent = R.floatLayer,
	})
	U.Label({
		Size = UDim2.new(2.6, 0, 0.34, 0),
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.fromScale(0.5, 1),
		TextScaled = true,
		TextStrokeTransparency = 0.5,
		Text = U.DisplayNameFor(fromUserId, S.seats),
		Parent = l,
	})
	local t = U.ReducedMotion() and 1.2 or 2.2
	U.Tween(l, t, { Position = l.Position - UDim2.fromScale(0, 0.35), TextTransparency = 1 }, Enum.EasingStyle.Sine)
	task.delay(t, function()
		l:Destroy()
	end)
end

--------------------------------------------------------------------------- knockout / revive
local function hideRevive()
	R.revive.Visible = false
	refreshSpectate()
end

local function isHostRosie(): boolean
	return player:GetAttribute("IsHostRosie") == true
end

local function reviveAllowed(): boolean
	-- Become Rosie: the human Rosie never gets a revive offer (server answers HostNoRevive anyway)
	return S.mode ~= "Ranked" and not revivedThisMatch and not isHostRosie()
end

local function offerRevive()
	if not koShown or offeredThisKO or not reviveAllowed() or S.state == "GameOver" then return end
	offeredThisKO = true
	local tokens = type(S.profile) == "table" and tonumber(S.profile.revives) or 0
	local frac = math.floor(Config.Revive.RETURN_GAUGE_FRACTION * 100)
	R.reviveBody.Text = string.format("Back in at %d%% fizz. Once per match.", frac)
	R.reviveButton.Text = (tokens or 0) > 0 and string.format("Use token (%d)", tokens) or string.format("R$ %d", Config.Products.Revive.price)
	R.reviveButton.TextSize = (tokens or 0) > 0 and 17 or 22
	setBtn(R.reviveButton, true)
	R.revive.Visible = true
	if not U.ReducedMotion() then
		R.revive.Position = UDim2.new(0.5, 0, 1, 120)
		U.Tween(R.revive, 0.35, { Position = UDim2.new(0.5, 0, 1, -18) }, Enum.EasingStyle.Back)
	end
	refreshSpectate()
end

local function tryRevive()
	if reviveBusy or not R.reviveButton.Active then return end
	reviveBusy = true
	R.reviveButton.Text = "..."
	setBtn(R.reviveButton, false)
	task.spawn(function()
		local res = U.Invoke(Remotes and Remotes.RequestRevive)
		reviveBusy = false
		if res.ok then
			revivedThisMatch = true
			hideRevive()
			U.Toast("Back on your feet!", "Reward")
		else
			local code = tostring(res.err or "")
			R.reviveBody.Text = REVIVE_ERRORS[code] or "Couldn't revive right now."
			R.reviveButton.Text = "Revive"
			setBtn(R.reviveButton, false)
			task.delay(2.5, hideRevive)
		end
	end)
end

local function showKO()
	if koShown or not ready then return end
	koShown = true
	offeredThisKO = false
	task.spawn(function()
		waitForDrinkReveal()
		if not koShown then return end
		local t = R.koTitle :: TextLabel
		t.Visible = true
		t.TextTransparency = 0
		R.koSub.TextTransparency = 0
		R.koScale.Scale = U.ReducedMotion() and 1 or 0.5
		U.Tween(R.koScale, 0.4, { Scale = 1 }, Enum.EasingStyle.Back)
		U.Sfx("Fail", 0.8)
		task.delay(3, function()
			U.Tween(t, 0.5, { TextTransparency = 1 })
			U.Tween(R.koSub, 0.5, { TextTransparency = 1 })
			task.delay(0.55, function()
				t.Visible = false
			end)
		end)
		-- offer only after the knockout replay (EffectsController.KnockoutFinished) or a fallback timer
		task.delay(4.5, offerRevive)
	end)
	refreshSpectate()
end

local function clearKO()
	koShown = false
	offeredThisKO = false
	if ready then
		R.koTitle.Visible = false
		hideRevive()
	end
end

--------------------------------------------------------------------------- results
-- XP: server sets player attributes Level, XP (into level), XPNext (needed for next level).
local xpAtStart: number? = nil
local levelAtStart: number? = nil
local function xpFor(level: number): number
	local L = (Config :: any).Levels
	if type(L) == "table" and type(L.XP_FOR) == "function" then
		local ok, v = pcall(L.XP_FOR, level)
		if ok and tonumber(v) then return tonumber(v) :: number end
	end
	return 100 + (level - 1) * 40
end
local function totalXp(): (number?, number?)
	local lv, into = tonumber(player:GetAttribute("Level")), tonumber(player:GetAttribute("XP"))
	if not lv or not into then return nil, nil end
	local sum = 0
	for i = 1, math.floor(lv) - 1 do sum += xpFor(i) end
	return sum + into, lv
end
local function snapshotXp()
	xpAtStart, levelAtStart = totalXp()
end

local function showXpRow(token: number, mine: any)
	R.xp.Text = ""
	R.xpTrack.Visible = false
	-- MatchStanding.xpEarned / level / leveledUp (server level system) win; else diff the attributes
	local earned = type(mine) == "table" and tonumber(mine.xpEarned) or nil
	if earned == nil and xpAtStart == nil then return end
	-- XP is granted at GameOver; give the attributes a moment to replicate
	local t0 = os.clock()
	local now, lv = totalXp()
	while (now == nil or (earned == nil and now <= (xpAtStart :: number))) and os.clock() - t0 < 2.5 do
		task.wait(0.2)
		now, lv = totalXp()
	end
	if token ~= voteToken then return end
	if type(mine) == "table" and tonumber(mine.level) then
		lv = tonumber(mine.level)
	end
	if not lv then return end
	local gained = earned and math.floor(earned + 0.5) or math.max(0, math.floor((now or 0) - (xpAtStart or 0) + 0.5))
	local leveled = (type(mine) == "table" and mine.leveledUp == true) or (levelAtStart ~= nil and lv > levelAtStart)
	local into = tonumber(player:GetAttribute("XP")) or 0
	local need = math.max(tonumber(player:GetAttribute("XPNext")) or xpFor(lv), 1)
	local pinkHex = string.format("#%02X%02X%02X", C.Pink.R * 255, C.Pink.G * 255, C.Pink.B * 255)
	if leveled then
		R.xp.Text = string.format('<font color="%s">LEVEL UP!</font>  Lv %d  ·  +%d XP', pinkHex, lv, gained)
		U.Sfx("Chime", 1.3)
	else
		R.xp.Text = string.format('<font color="%s">+%d XP</font>  ·  Lv %d', pinkHex, gained, lv)
	end
	R.xpTrack.Visible = true
	R.xpFill.Size = UDim2.fromScale(0, 1)
	U.Tween(R.xpFill, 0.8, { Size = UDim2.fromScale(math.clamp(into / need, 0, 1), 1) })
	snapshotXp() -- a rematch counts from here
end

local function hideResults()
	voteToken += 1
	if ready then rg.Enabled = false end
end

local function vote(yes: boolean)
	if Remotes and Remotes.RematchVote then
		Remotes.RematchVote:FireServer(yes)
	end
	setBtn(R.yes, false)
	R.yes.Text = yes and "Waiting..." or "Rematch"
end

local function showResults(tableId: string, standings: any)
	if not ready or type(standings) ~= "table" then return end
	if tableId ~= S.tableId and S.tableId ~= "" then return end
	clearKO()
	table.sort(standings, function(a, b)
		return (a.place or 99) < (b.place or 99)
	end)
	local mine, winner = nil, standings[1]
	for _, st in standings do
		if st.userId == player.UserId then mine = st end
	end
	local function nameOf(st)
		if not st then return "Nobody" end
		-- host seat (NPC or human Rosie): named by the seat's isHost flag; old servers: the bar's bot
		local hostSeat = st.isHost == true
		if not hostSeat then
			for _, s in S.seats do
				if s.userId == st.userId and s.isHost == true then hostSeat = true end
			end
		end
		if not hostSeat and (st.userId or 0) < 0 and S.layout == "Bar" then hostSeat = true end
		if hostSeat then
			local plr = (st.userId or 0) > 0 and Players:GetPlayerByUserId(st.userId) or nil
			if plr then
				local fmt = (Config :: any).HumanRosie and (Config :: any).HumanRosie.NAME_FORMAT or "Rosie (%s)"
				return string.format(fmt, plr.DisplayName)
			end
			return Theme.HOST_NAME
		end
		return tostring(st.displayName or U.DisplayNameFor(st.userId or 0, S.seats))
	end
	if mine and mine.place == 1 then
		R.winner.Text = "You win!"
		R.winner.TextColor3 = C.Pink
	else
		R.winner.Text = nameOf(winner) .. " wins"
		R.winner.TextColor3 = C.White
	end
	if mine and #standings > 2 then
		R.place.Text = string.format("YOU PLACED %s OF %d", string.upper(U.Ordinal(mine.place or 0)), #standings)
	else
		R.place.Text = "MATCH OVER"
	end
	if player:GetAttribute("LabPass") == true then
		R.place.Text ..= "  ·  LAB" -- Lab Pass subscriber tag (MonetizationService)
	end
	R.points.Text = tostring(math.floor(tonumber(mine and mine.points) or 0))
	R.glimmer.Text = "+" .. tostring(math.floor(tonumber(mine and mine.glimmerEarned) or 0))
	setBtn(R.yes, true)
	R.yes.Text = "Rematch"
	rg.Enabled = true
	R.cardScale.Scale = U.ReducedMotion() and 1 or 0.85
	U.Tween(R.cardScale, 0.35, { Scale = 1 }, Enum.EasingStyle.Back)
	U.Sfx("Chime", 0.8)
	voteToken += 1
	local token = voteToken
	task.spawn(showXpRow, token, mine)
	-- Become Rosie: the human Rosie never votes and never leaves from here (Stop being Rosie does that)
	if isHostRosie() then
		setBtn(R.yes, false)
		R.yes.Text = "Next challenger soon"
		R.yes.TextSize = 17
		R.lobby.Text = "Close"
		task.delay(Config.Round.REMATCH_VOTE_TIME + 3, function()
			if token == voteToken then hideResults() end
		end)
		return
	end
	R.lobby.Text = "Leave"
	-- Rosie's bar with people waiting: one match per turn, no rematch (bar attribute NoRematch)
	local noRematch = false
	local bars = workspace:FindFirstChild("RosieBars")
	if bars then
		for _, b in bars:GetChildren() do
			if b:GetAttribute("TableId") == S.tableId and b:GetAttribute("NoRematch") == true then
				noRematch = true
			end
		end
	end
	if noRematch then
		setBtn(R.yes, false)
		R.yes.Text = "Next in line!"
		R.yes.TextSize = 18
		task.delay(Config.Round.REMATCH_VOTE_TIME + 3, function()
			if token == voteToken then hideResults() end
		end)
		return
	end
	R.yes.TextSize = 22
	task.spawn(function()
		local t = Config.Round.REMATCH_VOTE_TIME
		while t > 0 and token == voteToken do
			if R.yes.Active then
				R.yes.Text = string.format("Rematch  %d", t)
			end
			task.wait(1)
			t -= 1
		end
		if token == voteToken then
			setBtn(R.yes, false)
			task.wait(3)
			if token == voteToken then hideResults() end
		end
	end)
end

--------------------------------------------------------------------------- lifecycle
function KnockoutUIController.Init()
	Remotes = require(Shared:WaitForChild("Remotes"))
end

local function bindGui(): boolean
	ko = U.Gui("KnockoutGui") :: ScreenGui
	rg = U.Gui("ResultsGui") :: ScreenGui
	if not ko or not rg then
		warn("[KnockoutUIController] KnockoutGui/ResultsGui missing")
		return false
	end
	build()
	return true
end

function KnockoutUIController.Start()
	if Remotes then
		if Remotes.MatchEnded then
			Remotes.MatchEnded.OnClientEvent:Connect(function(tableId, standings)
				task.spawn(function()
					waitForDrinkReveal()
					showResults(tableId, standings)
				end)
			end)
		end
		if Remotes.SpectateReactionBroadcast then
			Remotes.SpectateReactionBroadcast.OnClientEvent:Connect(function(_tableId, fromUserId, reaction)
				if type(fromUserId) == "number" and type(reaction) == "string" then
					floatReaction(fromUserId, reaction)
				end
			end)
		end
	end

	TableUI.OnStateChanged(function(st)
		if st == "Waiting" or st == "Left" then
			revivedThisMatch = false
			clearKO()
			if st == "Left" then hideResults() end
		elseif st == "Intro" then
			if S.round <= 1 then
				revivedThisMatch = false
				clearKO()
				hideResults()
			end
		elseif st == "GameOver" then
			hideRevive()
		end
		refreshSpectate()
	end)

	task.spawn(function()
		if not bindGui() then return end
		ready = true

		local fx = ctrl("EffectsController")
		if fx and fx.KnockoutFinished then
			fx.KnockoutFinished:Connect(function(uid)
				if uid == nil or uid == player.UserId then
					offerRevive()
				end
			end)
		end
		R.reviveButton.Activated:Connect(tryRevive)
		R.reviveClose.Activated:Connect(hideRevive)
		R.prev.Activated:Connect(function() cycle(-1) end)
		R.next.Activated:Connect(function() cycle(1) end)
		R.cheer.Activated:Connect(cheer)
		R.yes.Activated:Connect(function()
			if R.yes.Active then vote(true) end
		end)
		R.lobby.Activated:Connect(function()
			if isHostRosie() then
				hideResults()
				return
			end
			if R.yes.Active then vote(false) end
			if Remotes and Remotes.LeaveTable then Remotes.LeaveTable:FireServer() end
			hideResults()
		end)

		-- XP snapshot when sitting down (results card shows the difference)
		player:GetAttributeChangedSignal("TableId"):Connect(function()
			local tid = player:GetAttribute("TableId")
			if type(tid) == "string" and tid ~= "" then snapshotXp() end
		end)
		if S.tableId ~= "" then snapshotXp() end
		player:GetAttributeChangedSignal("KnockedOut"):Connect(function()
			if player:GetAttribute("KnockedOut") == true then
				showKO()
			elseif koShown then
				if S.state ~= "Waiting" and S.state ~= "GameOver" then
					revivedThisMatch = true
				end
				clearKO()
			end
		end)
		if player:GetAttribute("KnockedOut") == true then showKO() end
		task.spawn(function()
			while true do
				task.wait(0.5)
				if koShown then refreshSpectate() end
			end
		end)
	end)
end

return KnockoutUIController
