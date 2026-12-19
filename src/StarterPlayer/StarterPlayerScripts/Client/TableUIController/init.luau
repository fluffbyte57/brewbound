-- TableUIController (owner: Agent C, client match). Minimal in-match HUD, built at runtime into TableGui.
-- On screen during a match, at most:
--   * odds IN THE WORLD: a small BillboardGui above each flask ("72%" + toxicity pip); the hovered /
--     selected flask's label grows and shows its points ("+18 pts"); specials get a tiny name.
--   * top centre: Solo = versus strip (Rosie | Round 3/10 + timer line | You), each side with a thin
--     fizz bar and points. Multiplayer = round pill + small opponent pips, your own bar bottom-left.
--   * bottom-right: one pink Drink button (+ small Skip / Steady icon buttons while uses remain).
--   * one line of Rosie's quips as a subtitle; a small leave "x" top-left (with a confirm).
--   * drink feedback (timed with HandsController's drink animation): pink flash + "+18", or red pulse
--     + fizz bar shake.
-- While seated it hides HUD.Stats / HUD.Buttons and ShopGui.ShopButton, restoring afterwards whatever
-- visibility their owners last set. The in-match leave button is TableGui...LeaveButton (Agent L's
-- lobby leave button hides itself when a descendant with that name exists).
--
-- Public API (unchanged):
--   TableUIController.State                       read-only snapshot of the current table/round
--   TableUIController.OnStateChanged(fn(state, tableId, info))   ("Left" when leaving the table)
--   TableUIController.SetHighlighted(i, fromSelection?)  highlight flask i (drives SelectionController)
--   TableUIController.MarkPicked(i)               mark our pick (0 = skipped)
--   TableUIController.Commit(i?)                  drink the highlighted / given flask
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local FlaskCatalog = require(Shared:WaitForChild("FlaskCatalog"))
local Theme = require(Shared:WaitForChild("Theme"))
local U = require(script:WaitForChild("UIUtil"))
local C = Theme.Color

local player = Players.LocalPlayer
local Remotes: any = nil

local TableUIController = {}

local S = {
	tableId = "",
	state = "Waiting",
	endsAt = 0,
	duration = 0,
	round = 0,
	maxRounds = Config.Round.ROUNDS_PER_MATCH,
	mode = "Casual",
	layout = "Round", -- "Bar" at a solo bar
	seats = {},
	firstSeat = 1,
	drinkerUserId = nil :: number?,
	flasks = {},
	highlighted = nil :: number?,
	picked = nil :: number?,
	steadyFlask = nil :: number?,
	flipLabels = false,
	profile = nil :: any,
}
TableUIController.State = S

local listeners = {}
function TableUIController.OnStateChanged(fn)
	table.insert(listeners, fn)
end
local function emit(...)
	for _, fn in listeners do
		task.spawn(fn, ...)
	end
end

local tg: ScreenGui, hud: ScreenGui
local fxGui: ScreenGui
local ui: { [string]: any } = {}
local labels: { [number]: any } = {}
local ready = false
local holdMineUntil = 0
local holdOppUntil = 0
local shownGauge = 0
local labelsShownRound = -1

--------------------------------------------------------------------------- helpers
local function ctrl(name: string): any
	return U.Controller(name)
end
local function sel(): any
	return ctrl("SelectionController")
end

local function seated(): boolean
	local tid = player:GetAttribute("TableId")
	return type(tid) == "string" and tid ~= ""
end

local function knockedOut(): boolean
	return player:GetAttribute("KnockedOut") == true
end

local function canAct(): boolean
	return ready and S.state == "Picking" and S.picked == nil and seated() and not knockedOut()
		and player:GetAttribute("HasPicked") ~= true
end

local function tableModel(): Instance?
	local Cam = ctrl("CameraController")
	if Cam and Cam.GetTableModel then
		return Cam.GetTableModel()
	end
	local tables = Workspace:FindFirstChild("Tables")
	return tables and tables:FindFirstChild(S.tableId)
end

local function seatPart(seatIndex: number): Instance?
	local t = tableModel()
	return t and t:FindFirstChild("Seat" .. tostring(seatIndex))
end

local function attrFor(seat, key: string): any
	if seat.isBot or (seat.userId or 0) < 0 then
		local p = seatPart(seat.seatIndex)
		return p and p:GetAttribute(key)
	end
	local plr = Players:GetPlayerByUserId(seat.userId)
	return plr and plr:GetAttribute(key)
end

local function opponents()
	local list = {}
	for _, s in S.seats do
		if s.userId ~= player.UserId then
			table.insert(list, s)
		end
	end
	table.sort(list, function(a, b)
		return (a.seatIndex or 0) < (b.seatIndex or 0)
	end)
	return list
end

local function isHostRosie(): boolean
	return player:GetAttribute("IsHostRosie") == true
end

-- Host seat = Rosie (NPC or a "Become Rosie" player). Server flags it with seats[i].isHost; older
-- servers: the bot at a bar. Round tables never have a host, so their bots keep their own names.
local function isHostSeat(seat): boolean
	if type(seat) ~= "table" then return false end
	if seat.isHost ~= nil then return seat.isHost == true end
	return (seat.isBot == true or (seat.userId or 0) < 0) and S.layout == "Bar"
end

local function isHostUser(uid: number?): boolean
	if type(uid) ~= "number" then return false end
	for _, s in S.seats do
		if s.userId == uid then return isHostSeat(s) end
	end
	return uid < 0 and S.layout == "Bar"
end

local function seatName(seat): string
	if isHostSeat(seat) then
		local plr = (seat.userId or 0) > 0 and Players:GetPlayerByUserId(seat.userId) or nil
		if plr then
			local hr = (Config :: any).HumanRosie
			local fmt = type(hr) == "table" and type(hr.NAME_FORMAT) == "string" and hr.NAME_FORMAT or "Rosie (%s)"
			return string.format(fmt, plr.DisplayName)
		end
		return Theme.HOST_NAME
	end
	return tostring(seat.displayName or U.DisplayNameFor(seat.userId or 0, S.seats))
end

-- The human Rosie between matches: no challenger at her bar (or the last match is over and the table
-- went back to Waiting). The strip then shows a clean "waiting" state instead of the old round/points.
local function rosieIdle(): boolean
	if not isHostRosie() then return false end
	if #opponents() == 0 then return true end
	return S.state == "Waiting"
end

local function isVersus(): boolean
	-- Rosie's bar is always a 1v1. At a round table only an actual single opponent gets the versus
	-- strip; sitting alone while waiting must not show a phantom "Rosie".
	if S.mode == "Solo" or S.layout == "Bar" then return true end
	return #opponents() == 1
end

local function hex(c: Color3): string
	return string.format("#%02X%02X%02X", math.floor(c.R * 255), math.floor(c.G * 255), math.floor(c.B * 255))
end

local function hands(): any
	return ctrl("HandsController")
end

--------------------------------------------------------------------------- builders
local function fizzSide(parent: Instance, right: boolean, nameColor: Color3, accent: Color3)
	local f = U.New("Frame", {
		Name = right and "RightSide" or "LeftSide",
		BackgroundTransparency = 1,
		AnchorPoint = Vector2.new(right and 1 or 0, 0),
		Position = right and UDim2.new(1, -14, 0, 0) or UDim2.new(0, 14, 0, 0),
		Size = UDim2.new(0, 196, 1, 0),
		Parent = parent,
	})
	local name = U.Label({
		Name = "PlayerName",
		Position = right and UDim2.new(0, 58, 0, 8) or UDim2.new(0, 0, 0, 8),
		Size = UDim2.new(1, -58, 0, 20),
		TextXAlignment = right and Enum.TextXAlignment.Right or Enum.TextXAlignment.Left,
		TextSize = 16,
		TextColor3 = nameColor,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Parent = f,
	})
	local pts = U.Label({
		Name = "Points",
		AnchorPoint = Vector2.new(right and 0 or 1, 0),
		Position = right and UDim2.new(0, 0, 0, 3) or UDim2.new(1, 0, 0, 3),
		Size = UDim2.new(0, 58, 0, 28),
		TextXAlignment = right and Enum.TextXAlignment.Left or Enum.TextXAlignment.Right,
		FontFace = Theme.Font.Title,
		TextSize = 26,
		Text = "0",
		Parent = f,
	})
	local track = U.New("Frame", {
		Name = "Track",
		Position = UDim2.new(0, 0, 0, 36),
		Size = UDim2.new(1, 0, 0, 8),
		BackgroundColor3 = C.White,
		BackgroundTransparency = 0.86,
		Parent = f,
	}, { U.Corner(UDim.new(1, 0)) })
	local fill = U.New("Frame", {
		Name = "Fill",
		AnchorPoint = Vector2.new(right and 1 or 0, 0),
		Position = right and UDim2.fromScale(1, 0) or UDim2.fromScale(0, 0),
		Size = UDim2.fromScale(0, 1),
		BackgroundColor3 = accent,
		Parent = track,
	}, { U.Corner(UDim.new(1, 0)) })
	local fizz = U.Label({
		Name = "FizzLabel",
		Position = UDim2.new(0, 0, 0, 46),
		Size = UDim2.new(1, 0, 0, 12),
		TextSize = 11,
		FontFace = Theme.Font.Bold,
		TextColor3 = C.Muted,
		TextXAlignment = right and Enum.TextXAlignment.Right or Enum.TextXAlignment.Left,
		Text = "FIZZ",
		Parent = f,
	})
	return { frame = f, name = name, points = pts, track = track, fill = fill, fizz = fizz, accent = accent, right = right, basePos = f.Position }
end

local function roundBlock(parent: Instance)
	local f = U.New("Frame", {
		Name = "Round",
		BackgroundTransparency = 1,
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.fromScale(0.5, 0),
		Size = UDim2.new(0, 96, 1, 0),
		Parent = parent,
	})
	U.Label({
		Name = "Caption",
		Position = UDim2.new(0, 0, 0, 7),
		Size = UDim2.new(1, 0, 0, 12),
		TextSize = 11,
		TextColor3 = C.Muted,
		Text = "ROUND",
		Parent = f,
	})
	local num = U.Label({
		Name = "Num",
		Position = UDim2.new(0, 0, 0, 19),
		Size = UDim2.new(1, 0, 0, 24),
		FontFace = Theme.Font.Title,
		TextSize = 24,
		Text = "1/10",
		Parent = f,
	})
	local track = U.New("Frame", {
		Name = "Timer",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 48),
		Size = UDim2.new(0, 70, 0, 4),
		BackgroundColor3 = C.White,
		BackgroundTransparency = 0.85,
		Visible = false,
		Parent = f,
	}, { U.Corner(UDim.new(1, 0)) })
	local fill = U.New("Frame", {
		Name = "Fill",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.fromScale(0.5, 0),
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = C.Pink,
		Parent = track,
	}, { U.Corner(UDim.new(1, 0)) })
	return { frame = f, num = num, timer = track, timerFill = fill }
end

local function iconButton(name: string, text: string, order: number)
	local b = U.New("TextButton", {
		Name = name,
		LayoutOrder = order,
		Size = UDim2.fromOffset(64, 64),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0.25,
		AutoButtonColor = true,
		Text = text,
		FontFace = Theme.Font.Bold,
		TextSize = 14,
		TextColor3 = C.White,
		Visible = false,
	}, { U.Corner(UDim.new(1, 0)), U.Stroke(C.PinkSoft, 1.5, 0.55) })
	local badge = U.New("Frame", {
		Name = "Badge",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.new(1, -8, 0, 8),
		Size = UDim2.fromOffset(24, 24),
		BackgroundColor3 = C.Pink,
		Parent = b,
	}, { U.Corner(UDim.new(1, 0)) })
	U.Label({ Name = "Count", Size = UDim2.fromScale(1, 1), TextSize = 14, Text = "2", Parent = badge })
	U.Label({
		Name = "Hint",
		AnchorPoint = Vector2.new(0.5, 1),
		Position = UDim2.new(0.5, 0, 0, -4),
		Size = UDim2.new(1, 0, 0, 14),
		TextSize = 12,
		TextColor3 = C.Muted,
		Text = "",
		Parent = b,
	})
	return b
end

-- Odds labels live in their own full-screen ScreenGui and are placed every frame at the flask's
-- projected position (just above the cork): they behave like billboards but stay crisp, sized to the
-- viewport, and never hide behind the arms.
local labelsGui: ScreenGui
local function buildLabel(i: number)
	local bb = U.New("Frame", {
		Name = "FlaskLabel" .. i,
		AnchorPoint = Vector2.new(0.5, 0.5),
		BackgroundTransparency = 1,
		Size = UDim2.fromOffset(150, 90),
		Visible = false,
		Parent = labelsGui,
	})
	local root = U.New("Frame", { Name = "Root", BackgroundTransparency = 1, Size = UDim2.fromScale(1, 1), Parent = bb })
	local grow = U.New("UIScale", { Name = "Grow", Scale = 1, Parent = root })
	local tag = U.Label({
		Name = "Tag",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.fromScale(0.5, 0),
		Size = UDim2.fromScale(1.4, 0.22),
		TextScaled = true,
		TextColor3 = C.PinkSoft,
		Text = "",
		Parent = root,
	})
	local tagStroke = U.New("UIStroke", { Color = C.Ink, Thickness = 1.5, Transparency = 0.35, Parent = tag })
	local chance = U.Label({
		Name = "Chance",
		Position = UDim2.fromScale(0, 0.2),
		Size = UDim2.fromScale(1, 0.56),
		TextScaled = true,
		FontFace = Theme.Font.Title,
		Text = "",
		Parent = root,
	})
	local chanceStroke = U.New("UIStroke", { Color = C.Ink, Thickness = 2.5, Transparency = 0.25, Parent = chance })
	local sub = U.Label({
		Name = "Sub",
		Position = UDim2.fromScale(0, 0.76),
		Size = UDim2.fromScale(1, 0.24),
		TextScaled = true,
		RichText = true,
		FontFace = Theme.Font.Bold,
		Text = "",
		Parent = root,
	})
	local subStroke = U.New("UIStroke", { Color = C.Ink, Thickness = 1.5, Transparency = 0.3, Parent = sub })
	labels[i] = {
		bb = bb, root = root, grow = grow, tag = tag, chance = chance, sub = sub,
		strokes = { tagStroke, chanceStroke, subStroke }, alpha = 0, expanded = 0,
	}
end

local function buildUi()
	local root = U.New("Frame", { Name = "MatchHud", BackgroundTransparency = 1, Size = UDim2.fromScale(1, 1), Parent = tg })
	ui.root = root

	-- top strip
	local strip = U.Panel({
		Name = "Strip",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 8),
		Size = UDim2.fromOffset(540, 62),
		BackgroundTransparency = 0.3,
		Parent = root,
	})
	U.Stroke(C.PinkSoft, 1, 0.82).Parent = strip
	ui.strip = strip
	ui.round = roundBlock(strip)
	ui.opp = fizzSide(strip, false, C.PinkSoft, C.Rose)
	ui.me = fizzSide(strip, true, C.White, C.Pink)

	-- multiplayer: opponents row + own panel bottom-left
	ui.oppRow = U.New("Frame", {
		Name = "Opponents",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 76),
		Size = UDim2.fromOffset(700, 40),
		BackgroundTransparency = 1,
		Visible = false,
		Parent = root,
	}, {
		U.New("UIListLayout", {
			FillDirection = Enum.FillDirection.Horizontal,
			HorizontalAlignment = Enum.HorizontalAlignment.Center,
			Padding = UDim.new(0, 8),
			SortOrder = Enum.SortOrder.LayoutOrder,
		}),
	})
	ui.pips = {}
	local mePanel = U.Panel({
		Name = "Me",
		AnchorPoint = Vector2.new(0, 1),
		Position = UDim2.new(0, 14, 1, -14),
		Size = UDim2.fromOffset(240, 62),
		BackgroundTransparency = 0.3,
		Visible = false,
		Parent = root,
	})
	ui.mePanel = mePanel
	ui.meMulti = fizzSide(mePanel, false, C.White, C.Pink)
	ui.meMulti.frame.Size = UDim2.new(1, -28, 1, 0)

	-- quip subtitle
	ui.quip = U.Label({
		Name = "Quip",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 80),
		Size = UDim2.new(0.6, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		TextWrapped = true,
		RichText = true,
		FontFace = Theme.Font.Body,
		TextSize = 19,
		TextStrokeColor3 = C.Ink,
		TextStrokeTransparency = 1,
		TextTransparency = 1,
		Parent = root,
	})
	U.New("UISizeConstraint", { MaxSize = Vector2.new(720, 200), Parent = ui.quip })

	-- pre-match status card: Waiting = who's seated + countdown; Intro = "Name vs Name" (seats now locked)
	ui.status = U.Panel({
		Name = "MatchStatus",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 150),
		Size = UDim2.fromOffset(460, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		Visible = false,
		Parent = root,
	})
	U.New("UIPadding", {
		PaddingTop = UDim.new(0, 12), PaddingBottom = UDim.new(0, 14),
		PaddingLeft = UDim.new(0, 18), PaddingRight = UDim.new(0, 18), Parent = ui.status,
	})
	U.New("UIListLayout", {
		SortOrder = Enum.SortOrder.LayoutOrder, HorizontalAlignment = Enum.HorizontalAlignment.Center,
		Padding = UDim.new(0, 4), Parent = ui.status,
	})
	ui.statusTitle = U.Label({
		Name = "Title", LayoutOrder = 1, Size = UDim2.new(1, 0, 0, 32),
		FontFace = Theme.Font.Title, TextSize = 28, TextColor3 = C.White, Text = "", Parent = ui.status,
	})
	ui.statusNames = U.Label({
		Name = "Names", LayoutOrder = 2, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y,
		TextWrapped = true, FontFace = Theme.Font.Bold, TextSize = 19, TextColor3 = C.PinkSoft, Text = "",
		Parent = ui.status,
	})
	ui.statusSub = U.Label({
		Name = "Sub", LayoutOrder = 3, Size = UDim2.new(1, 0, 0, 22),
		FontFace = Theme.Font.Body, TextSize = 16, TextColor3 = C.Muted, Text = "", Parent = ui.status,
	})
	-- quick rules reminder shown before every match
	ui.statusRules = U.Label({
		Name = "Rules", LayoutOrder = 4, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y,
		TextWrapped = true, RichText = true, FontFace = Theme.Font.Bold, TextSize = 16, TextColor3 = C.White,
		Text = string.format(
			'<font color="%s">More fizz is worse</font>, more points means you\'re winning. Try not to fill your fizz meter or you lose!!',
			string.format("#%02X%02X%02X", math.floor(C.Bad.R * 255), math.floor(C.Bad.G * 255), math.floor(C.Bad.B * 255))),
		Parent = ui.status,
	})

	-- actions (bottom-right)
	local actions = U.New("Frame", {
		Name = "Actions",
		AnchorPoint = Vector2.new(1, 1),
		Position = UDim2.new(1, -16, 1, -16),
		Size = UDim2.fromOffset(360, 72),
		BackgroundTransparency = 1,
		Visible = false,
		Parent = root,
	}, {
		U.New("UIListLayout", {
			FillDirection = Enum.FillDirection.Horizontal,
			HorizontalAlignment = Enum.HorizontalAlignment.Right,
			VerticalAlignment = Enum.VerticalAlignment.Center,
			Padding = UDim.new(0, 12),
			SortOrder = Enum.SortOrder.LayoutOrder,
		}),
	})
	ui.actions = actions
	ui.steady = iconButton("Steady", "Steady", 1)
	ui.steady.Parent = actions
	ui.skip = iconButton("Skip", "Skip", 2)
	ui.skip.Parent = actions
	local drink = U.New("TextButton", {
		Name = "Drink",
		LayoutOrder = 3,
		Size = UDim2.fromOffset(176, 68),
		BackgroundColor3 = C.Pink,
		AutoButtonColor = true,
		Text = "Drink",
		FontFace = Theme.Font.Title,
		TextSize = 28,
		TextColor3 = C.White,
		Parent = actions,
	}, { U.Corner(UDim.new(1, 0)) })
	U.Label({
		Name = "Hint",
		AnchorPoint = Vector2.new(0.5, 1),
		Position = UDim2.new(0.5, 0, 0, -4),
		Size = UDim2.new(1, 0, 0, 14),
		TextSize = 12,
		TextColor3 = C.Muted,
		Parent = drink,
	})
	ui.drink = drink

	-- leave (top-left, below the Roblox bar) + confirm
	local leave = U.New("TextButton", {
		Name = "LeaveButton", -- exact name: LobbyUIController hides its own leave button when this exists
		Position = UDim2.new(0, 14, 0, 10),
		Size = UDim2.fromOffset(48, 48),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0.35,
		Text = "",
		AutoButtonColor = true,
		Parent = root,
	}, { U.Corner(UDim.new(1, 0)), U.Stroke(C.PinkSoft, 1, 0.75) })
	for _, rot in { 45, -45 } do
		U.New("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromOffset(18, 3),
			Rotation = rot,
			BackgroundColor3 = C.White,
			Parent = leave,
		}, { U.Corner(UDim.new(1, 0)) })
	end
	ui.leave = leave
	local confirm = U.Panel({
		Name = "LeaveConfirm",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.45),
		Size = UDim2.fromOffset(340, 150),
		BackgroundTransparency = 0.1,
		Visible = false,
		ZIndex = 10,
		Parent = root,
	})
	U.Stroke(C.PinkSoft, 1, 0.7).Parent = confirm
	U.Label({
		Position = UDim2.new(0, 0, 0, 18),
		Size = UDim2.new(1, 0, 0, 30),
		FontFace = Theme.Font.Title,
		TextSize = 26,
		Text = "Leave the match?",
		ZIndex = 10,
		Parent = confirm,
	})
	local function cbtn(name, text, color, x)
		return U.New("TextButton", {
			Name = name,
			AnchorPoint = Vector2.new(x, 1),
			Position = UDim2.new(x, x == 0 and 16 or -16, 1, -16),
			Size = UDim2.new(0.5, -24, 0, 56),
			BackgroundColor3 = color,
			Text = text,
			FontFace = Theme.Font.Title,
			TextSize = 22,
			TextColor3 = C.White,
			ZIndex = 10,
			Parent = confirm,
		}, { U.Corner(UDim.new(1, 0)) })
	end
	ui.leaveYes = cbtn("Yes", "Leave", C.Rose, 0)
	ui.leaveNo = cbtn("No", "Stay", C.Plum, 1)
	ui.confirm = confirm

	-- feedback layer (full screen, ignores the top inset)
	local old = U.PlayerGui():FindFirstChild("BrewFeedbackGui")
	if old then old:Destroy() end
	fxGui = U.New("ScreenGui", {
		Name = "BrewFeedbackGui",
		ResetOnSpawn = false,
		IgnoreGuiInset = true,
		DisplayOrder = 3,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		Parent = U.PlayerGui(),
	})
	ui.flash = U.New("Frame", {
		Name = "Flash",
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = C.PinkSoft,
		BackgroundTransparency = 1,
		Active = false,
		Parent = fxGui,
	})
	ui.pop = U.Label({
		Name = "Pop",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.62), -- below Rosie's face, above the flasks
		Size = UDim2.fromOffset(420, 90),
		FontFace = Theme.Font.Title,
		TextSize = 64,
		TextTransparency = 1,
		Parent = fxGui,
	})
	ui.popStroke = U.New("UIStroke", { Color = C.Pink, Thickness = 3, Transparency = 1, Parent = ui.pop })
	ui.popScale = U.New("UIScale", { Parent = ui.pop })

	local oldLabels = U.PlayerGui():FindFirstChild("BrewFlaskLabels")
	if oldLabels then oldLabels:Destroy() end
	labelsGui = U.New("ScreenGui", {
		Name = "BrewFlaskLabels",
		ResetOnSpawn = false,
		IgnoreGuiInset = true,
		DisplayOrder = 2,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		Enabled = false,
		Parent = U.PlayerGui(),
	})
	for i = 1, Config.Flask.COUNT do
		buildLabel(i)
	end
end

--------------------------------------------------------------------------- fizz / points
local function setSide(side, points: number?, gauge: number?, cap: number?)
	if not side then return end
	side.points.Text = tostring(math.floor(tonumber(points) or 0))
	local c = math.max(tonumber(cap) or Config.Gauge.BASE_CAP, 1)
	local g = tonumber(gauge) or 0
	local frac = math.clamp(g / c, 0, 1)
	if side.lastFrac ~= frac then
		side.lastFrac = frac
		U.Tween(side.fill, 0.45, { Size = UDim2.fromScale(frac, 1) }, Enum.EasingStyle.Quad)
	end
	side.fill.BackgroundColor3 = frac >= 0.8 and side.accent:Lerp(C.Bad, 0.55) or side.accent
	side.fizz.Text = string.format("FIZZ %d/%d", math.floor(g + 0.5), math.floor(c + 0.5))
end

local function refreshMine(force: boolean?)
	if not ready then return end
	if not force and os.clock() < holdMineUntil then return end
	local g = tonumber(player:GetAttribute("Gauge")) or 0
	shownGauge = g
	local pts, cap = player:GetAttribute("Points"), player:GetAttribute("GaugeCap")
	if rosieIdle() then
		-- last match's numbers are stale while Rosie waits for the next challenger
		pts, g = 0, 0
		shownGauge = 0
	end
	setSide(ui.me, pts, g, cap)
	setSide(ui.meMulti, pts, g, cap)
	-- Lab Pass subscribers get a small pink LAB tag (attribute set by MonetizationService)
	local you = player:GetAttribute("LabPass") == true
		and ('You  <font color="' .. hex(C.Pink) .. '" size="12">LAB</font>') or "You"
	if isHostRosie() then
		you = 'You  <font color="' .. hex(C.Pink) .. '" size="12">' .. Theme.HOST_NAME:upper() .. '</font>'
	end
	-- player XP level (attribute "Level" from the server level system)
	local lvl = tonumber(player:GetAttribute("Level"))
	if lvl then
		you ..= '  <font color="' .. hex(C.PinkSoft) .. '" size="12">Lv ' .. math.floor(lvl) .. '</font>'
	end
	ui.me.name.RichText = true
	ui.meMulti.name.RichText = true
	ui.me.name.Text = you
	ui.meMulti.name.Text = you
end

local function rebuildPips()
	for _, p in ui.pips do
		p.frame:Destroy()
	end
	ui.pips = {}
	if isVersus() then return end
	for k, seat in opponents() do
		local f = U.Panel({
			Name = "Pip" .. seat.seatIndex,
			LayoutOrder = k,
			Size = UDim2.fromOffset(140, 40),
			BackgroundTransparency = 0.35,
			Parent = ui.oppRow,
		})
		local name = U.Label({
			Position = UDim2.new(0, 10, 0, 4),
			Size = UDim2.new(1, -20, 0, 16),
			TextSize = 12,
			TextXAlignment = Enum.TextXAlignment.Left,
			TextTruncate = Enum.TextTruncate.AtEnd,
			Text = seatName(seat),
			Parent = f,
		})
		local track = U.New("Frame", {
			Position = UDim2.new(0, 10, 0, 26),
			Size = UDim2.new(1, -20, 0, 5),
			BackgroundColor3 = C.White,
			BackgroundTransparency = 0.86,
			Parent = f,
		}, { U.Corner(UDim.new(1, 0)) })
		local fill = U.New("Frame", {
			Size = UDim2.fromScale(0, 1),
			BackgroundColor3 = C.Rose,
			Parent = track,
		}, { U.Corner(UDim.new(1, 0)) })
		ui.pips[seat.userId] = { frame = f, name = name, fill = fill, seat = seat }
	end
end

local function refreshOpponents()
	if not ready then return end
	local opps = opponents()
	local picking = S.state == "Picking"
	if isVersus() then
		local seat = opps[1]
		if seat then
			if os.clock() < holdOppUntil then return end -- Rosie's drink hasn't landed yet
			local picked = picking and attrFor(seat, "HasPicked") == true
			local ko = attrFor(seat, "KnockedOut") == true
			ui.opp.name.Text = seatName(seat) .. (ko and "  KO" or (picked and "  \u{2713}" or ""))
			setSide(ui.opp, attrFor(seat, "Points"), attrFor(seat, "Gauge"), attrFor(seat, "GaugeCap"))
		else
			-- the human Rosie waits for a challenger; everyone else is waiting for Rosie
			ui.opp.name.Text = isHostRosie() and "Next challenger" or (S.layout == "Bar" and Theme.HOST_NAME or "")
			setSide(ui.opp, 0, 0, 100)
		end
		return
	end
	for _, pip in ui.pips do
		local seat = pip.seat
		local ko = attrFor(seat, "KnockedOut") == true
		local picked = picking and attrFor(seat, "HasPicked") == true
		pip.name.Text = seatName(seat) .. (ko and " KO" or (picked and " \u{2713}" or ""))
		pip.name.TextColor3 = ko and C.Muted or C.White
		local c = math.max(tonumber(attrFor(seat, "GaugeCap")) or 100, 1)
		local frac = math.clamp((tonumber(attrFor(seat, "Gauge")) or 0) / c, 0, 1)
		pip.fill.Size = UDim2.fromScale(frac, 1)
	end
end

local function applyLayout()
	if not ready then return end
	local versus = isVersus()
	ui.opp.frame.Visible = versus
	ui.me.frame.Visible = versus
	ui.strip.Size = versus and UDim2.fromOffset(540, 62) or UDim2.fromOffset(112, 62)
	ui.oppRow.Visible = not versus
	ui.mePanel.Visible = not versus
	ui.quip.Position = versus and UDim2.new(0.5, 0, 0, 80) or UDim2.new(0.5, 0, 0, 124)
	rebuildPips()
	refreshOpponents()
	refreshMine()
end

local function refreshStatus()
	if not ready or not ui.status then return end
	local st = S.state
	local show = seated() and not isHostRosie()
		and ((st == "Waiting" and S.layout ~= "Bar") or st == "Intro")
	ui.status.Visible = show
	if not show then return end
	local names, humansN = {}, 0
	for _, s in S.seats do
		if type(s) == "table" and s.displayName then
			local n = s.isHost and Theme.HOST_NAME or tostring(s.displayName)
			if s.userId == player.UserId then n = n .. " (you)" end
			table.insert(names, n)
			if not s.isBot and (tonumber(s.userId) or 0) > 0 then humansN += 1 end
		end
	end
	local remaining = math.max(0, math.ceil(S.endsAt - Workspace:GetServerTimeNow()))
	if st == "Intro" then
		ui.statusTitle.Text = "Match starting!"
		ui.statusNames.Text = table.concat(names, "  vs  ")
		ui.statusSub.Text = "Seats are locked until this match ends."
	else
		ui.statusTitle.Text = remaining > 0 and string.format("Starting in %ds", remaining) or "Starting..."
		ui.statusNames.Text = table.concat(names, ",  ")
		ui.statusSub.Text = humansN <= 1 and "Waiting for players. Bots fill empty seats if nobody joins."
			or "More players can still sit down."
	end
end

local function updateRound()
	if not ready then return end
	local cap = ui.round.num.Parent and ui.round.num.Parent:FindFirstChild("Caption")
	if rosieIdle() then
		ui.round.num.Text = "—"
		if cap then cap.Text = "NEXT MATCH" end
		return
	end
	if S.state == "Waiting" then
		ui.round.num.Text = "—"
		if cap then cap.Text = "WAITING" end
		return
	end
	if cap then cap.Text = "ROUND" end
	ui.round.num.Text = string.format("%d/%d", math.max(S.round, 1), S.maxRounds)
end

--------------------------------------------------------------------------- flask labels
local function flaskModels(): { [number]: Model }
	local s = sel()
	if s and s.GetFlaskModels then
		local ok, m = pcall(s.GetFlaskModels)
		if ok and type(m) == "table" then return m end
	end
	return {}
end

local function labelAnchor(m: Model): BasePart?
	local cork = m:FindFirstChild("Cork", true)
	if cork and cork:IsA("BasePart") then return cork end
	if m.PrimaryPart then return m.PrimaryPart end
	return m:FindFirstChildWhichIsA("BasePart", true)
end

-- true while the server spins/swaps the flasks at the end of Reveal (table model attribute)
local lastShuffling = false
local function shuffling(): boolean
	local cam = ctrl("CameraController")
	local ok, m = pcall(function() return cam and cam.GetTableModel and cam.GetTableModel() end)
	return ok and m ~= nil and m:GetAttribute("Shuffling") == true
end

local function renderLabel(i: number)
	local L = labels[i]
	local f = S.flasks[i]
	if not L or not f then return end
	local info = FlaskCatalog.Get(f.kind)
	local selected = S.highlighted == i
	local mine = S.picked == i
	-- Odds are shown during Reveal, then hidden while picking (Config.Flask.HIDE_ODDS_WHILE_PICKING):
	-- players must remember them.
	local moving = shuffling()
	local hidden = moving or (S.state == "Picking" and Config.Flask.HIDE_ODDS_WHILE_PICKING)
	if hidden then
		L.chance.Text = "?"
	else
		L.chance.Text = f.chance and (tostring(f.chance) .. "%") or "??%"
	end
	L.chance.Rotation = S.flipLabels and 180 or 0
	local tox = f.toxicity
	local toxCol = tox and FlaskCatalog.ColorForToxicity(tox) or C.Muted
	local pts = tox
	if pts and f.kind == "Mystery" then pts = math.floor(pts * (Config.Specials.Mystery.PAYOUT_MULT or 1.5)) end
	if pts and f.kind == "Double" then pts *= (Config.Specials.Double.POINTS_MULT or 2) end
	if hidden then
		L.sub.Text = "" -- points/toxicity are hidden while picking too (memory test)
	elseif selected or mine then
		L.sub.Text = (pts and pts > 0) and string.format('<font color="%s">+%d pts</font>', hex(C.PinkSoft), pts)
			or (f.kind == "Mystery" and "x1.5 pts" or "")
	elseif tox and tox > 0 then
		L.sub.Text = string.format('<font color="%s">\u{25CF}</font> %d', hex(toxCol), tox)
	else
		L.sub.Text = tox and "" or "??"
	end
	L.sub.Rotation = S.flipLabels and 180 or 0
	local tag = ""
	if mine then
		tag = "your pick"
	elseif S.steadyFlask == i then
		tag = string.format("steady +%d%%", Config.SteadyHand.CHANCE_BONUS)
	elseif info.special then
		tag = info.displayName
	end
	L.tag.Text = moving and "" or tag
	L.tag.TextColor3 = mine and C.Pink or C.PinkSoft
end

local function renderLabels()
	for i = 1, Config.Flask.COUNT do
		renderLabel(i)
	end
end

local function labelsWanted(): boolean
	return seated() and (S.state == "Reveal" or S.state == "Picking") and next(S.flasks) ~= nil
end

local function stepLabels(dt: number)
	local cam = Workspace.CurrentCamera
	local vpY = cam and cam.ViewportSize.Y or 720
	local h = math.clamp(vpY * 0.095, 40, 120)
	local want = labelsWanted()
	local nowShuffling = want and shuffling() or false
	if nowShuffling ~= lastShuffling then
		lastShuffling = nowShuffling
		renderLabels()
	end
	local models = want and flaskModels() or {}
	local s = sel()
	local hovered = (s and s.GetHovered and s.IsActive and s.IsActive()) and s.GetHovered() or nil
	labelsGui.Enabled = true
	for i, L in labels do
		local m = models[i]
		local anchor = m and labelAnchor(m)
		if anchor and m:GetAttribute("Hidden") == true then anchor = nil end
		local show = want and anchor ~= nil and S.flasks[i] ~= nil
		if show and cam and anchor then
			L.anchor = anchor
			-- on the glass, a little below the neck: keeps Rosie's face (behind the flasks) clear
			local c, size = m:GetBoundingBox()
			local spot = c.Position + Vector3.new(0, size.Y * 0.08, 0)
			local p, onScreen = cam:WorldToViewportPoint(spot)
			if onScreen and p.Z > 0 then
				L.bb.Position = UDim2.fromOffset(p.X, p.Y)
				L.bb.Size = UDim2.fromOffset(h * 1.6, h)
				L.bb.Visible = true
			else
				show = false
			end
		end
		local targetAlpha = show and 1 or 0
		if show and S.picked ~= nil and S.picked ~= i then targetAlpha = 0.45 end
		L.alpha += (targetAlpha - L.alpha) * math.min(dt * 10, 1)
		if not show and L.alpha < 0.02 then
			L.bb.Visible = false
			L.alpha = 0
		end
		local exp = (show and (S.highlighted == i or hovered == i or S.picked == i)) and 1 or 0
		L.expanded += (exp - L.expanded) * math.min(dt * 12, 1)
		local target = 0.92 + 0.3 * L.expanded
		L.grow.Scale += (target - L.grow.Scale) * math.min(dt * 12, 1)
		local tr = 1 - L.alpha
		L.chance.TextTransparency = tr
		L.sub.TextTransparency = tr
		L.tag.TextTransparency = tr
		for _, st in L.strokes do
			st.Transparency = 0.25 + 0.75 * tr
		end
	end
end

--------------------------------------------------------------------------- actions
local function preferred(): any
	local ok, pref = pcall(function()
		return UserInputService.PreferredInput
	end)
	return ok and pref or nil
end

local function hintFor(key: string): string
	local pref = preferred()
	if pref == Enum.PreferredInput.KeyboardAndMouse then
		return ({ Drink = "Space", Skip = "X", Steady = "F" })[key] or ""
	elseif pref == Enum.PreferredInput.Gamepad then
		return ({ Drink = "A", Skip = "X", Steady = "Y" })[key] or ""
	end
	return ""
end

local function refreshActions()
	if not ready then return end
	local showActions = seated() and not knockedOut() and S.state == "Picking"
	ui.actions.Visible = showActions
	if not showActions then return end
	local act = canAct()
	local s = sel()
	local selected = (s and s.GetSelected and s.GetSelected()) or S.highlighted
	local drink = ui.drink :: TextButton
	if not act then
		drink.Text = S.picked == 0 and "Skipped" or "Locked in"
		drink.BackgroundColor3 = C.Plum
		drink.TextColor3 = C.Muted
		drink.TextSize = 22
		drink.AutoButtonColor = false
	elseif selected then
		drink.Text = "Drink"
		drink.BackgroundColor3 = C.Pink
		drink.TextColor3 = C.White
		drink.TextSize = 28
		drink.AutoButtonColor = true
	else
		drink.Text = preferred() == Enum.PreferredInput.Touch and "Tap a flask" or "Pick a flask"
		drink.BackgroundColor3 = C.Ink
		drink.TextColor3 = C.PinkSoft
		drink.TextSize = 20
		drink.AutoButtonColor = false
	end
	drink.BackgroundTransparency = (act and selected) and 0 or 0.25
	drink.Hint.Text = (act and selected) and hintFor("Drink") or ""
	local skips = player:GetAttribute("SkipsLeft")
	skips = skips == nil and Config.Round.SKIPS_PER_MATCH or skips
	ui.skip.Visible = act and skips > 0
	ui.skip.Badge.Count.Text = tostring(skips)
	ui.skip.Hint.Text = hintFor("Skip")
	local steady = player:GetAttribute("SteadyLeft")
	ui.steady.Visible = act and type(steady) == "number" and steady > 0 and S.steadyFlask == nil and S.mode ~= "Ranked"
	ui.steady.Badge.Count.Text = tostring(steady or 0)
	ui.steady.Hint.Text = hintFor("Steady")
end

local function refreshAll()
	renderLabels()
	refreshActions()
end

function TableUIController.SetHighlighted(i: number, fromSelection: boolean?)
	if type(i) ~= "number" or i < 1 or i > Config.Flask.COUNT then
		return
	end
	S.highlighted = i
	if not fromSelection then
		U.CallFirst(sel(), { "SelectFlask" }, i)
	end
	if ready then refreshAll() end
end

function TableUIController.MarkPicked(i: number)
	S.picked = i
	if ready then refreshAll() end
end

function TableUIController.Commit(i: number?)
	local s = sel()
	local idx = i or (s and s.GetSelected and s.GetSelected()) or S.highlighted
	if not canAct() or type(idx) ~= "number" or idx < 1 or idx > Config.Flask.COUNT then
		return
	end
	S.highlighted = idx
	local called = U.CallFirst(s, { "Confirm" }, idx)
	if not called and Remotes and Remotes.ChooseFlask then
		Remotes.ChooseFlask:FireServer(idx)
	end
	S.picked = idx
	U.Sfx("Click")
	refreshAll()
end

local function doSkip()
	if not canAct() then return end
	local skips = player:GetAttribute("SkipsLeft")
	if skips ~= nil and skips <= 0 then return end
	local called = U.CallFirst(sel(), { "Skip" })
	if not called and Remotes and Remotes.UseSkip then
		Remotes.UseSkip:FireServer()
	end
	S.picked = 0
	U.Sfx("Click")
	refreshAll()
end

local function doSteady()
	if not canAct() or S.steadyFlask ~= nil then return end
	local s = sel()
	local idx = (s and s.GetSelected and s.GetSelected()) or S.highlighted
	if not idx then
		U.Toast("Pick a flask first, then Steady Hand.", "Info")
		return
	end
	S.steadyFlask = idx
	local called = U.CallFirst(s, { "UseSteadyHand" }, idx)
	if not called and Remotes and Remotes.UseSteadyHand then
		Remotes.UseSteadyHand:FireServer(idx)
	end
	U.Sfx("Click", 1.1)
	refreshAll()
end

--------------------------------------------------------------------------- feedback
local popToken = 0
local function pop(text: string, color: Color3, strokeColor: Color3, size: number?)
	popToken += 1
	local my = popToken
	local l = ui.pop :: TextLabel
	l.Text = text
	l.TextColor3 = color
	l.TextSize = size or 72
	ui.popStroke.Color = strokeColor
	l.Position = UDim2.fromScale(0.5, 0.62) -- below Rosie's face, over the (now empty) flask row
	l.TextTransparency = 0
	ui.popStroke.Transparency = 0.1
	local rm = U.ReducedMotion()
	ui.popScale.Scale = rm and 1 or 0.55
	if not rm then
		U.Tween(ui.popScale, 0.35, { Scale = 1 }, Enum.EasingStyle.Back)
		U.Tween(l, 1.3, { Position = UDim2.fromScale(0.5, 0.55) }, Enum.EasingStyle.Sine)
	end
	task.delay(0.85, function()
		if my ~= popToken then return end
		TweenService:Create(l, TweenInfo.new(0.45), { TextTransparency = 1 }):Play()
		TweenService:Create(ui.popStroke, TweenInfo.new(0.45), { Transparency = 1 }):Play()
	end)
end

local function flash(color: Color3, from: number, t: number)
	if U.ReducedMotion() then
		from = math.max(from, 0.85)
	end
	local f = ui.flash :: Frame
	f.BackgroundColor3 = color
	f.BackgroundTransparency = from
	TweenService:Create(f, TweenInfo.new(t, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { BackgroundTransparency = 1 }):Play()
end

local function shake(side)
	if not side or U.ReducedMotion() then return end
	task.spawn(function()
		local f = side.frame
		local base = side.basePos or f.Position
		for k = 1, 8 do
			local amp = (8 - k) * 1.4
			f.Position = base + UDim2.fromOffset((k % 2 == 0 and 1 or -1) * amp, 0)
			task.wait(0.03)
		end
		f.Position = base
	end)
end

local function myFeedback(flaskId: number, success: boolean, pointsDelta: number, gaugeBefore: number, ko: boolean)
	refreshMine(true)
	if ko then return end -- knockout flow takes over
	local after = tonumber(player:GetAttribute("Gauge")) or gaugeBefore
	local side = isVersus() and ui.me or ui.meMulti
	if flaskId == 0 then
		pop("Skipped", C.White, C.Plum, 44)
		return
	end
	if success then
		flash(C.PinkSoft, 0.55, 0.6)
		local txt = pointsDelta > 0 and ("+" .. pointsDelta) or "Safe!"
		pop(txt, C.White, C.Pink)
		U.Sfx("Chime", 1.35)
	else
		flash(C.Bad, 0.7, 0.55)
		local d = math.floor(after - gaugeBefore + 0.5)
		pop(d > 0 and string.format("+%d fizz", d) or "Fizzled", C.Bad, C.Ink, 48)
		shake(side)
		U.Sfx("Fail")
	end
end

local function opponentFeedback(flaskId: number, success: boolean, pointsDelta: number)
	if isVersus() then
		local side = ui.opp
		if flaskId ~= 0 and not success then
			shake(side)
		end
		if flaskId ~= 0 and success and pointsDelta > 0 then
			local l = U.Label({
				Position = UDim2.new(1, 4, 0, 4),
				Size = UDim2.fromOffset(60, 24),
				FontFace = Theme.Font.Title,
				TextSize = 22,
				TextColor3 = C.PinkSoft,
				TextXAlignment = Enum.TextXAlignment.Left,
				Text = "+" .. pointsDelta,
				Parent = side.points,
			})
			U.Tween(l, 1.2, { Position = UDim2.new(1, 4, 0, -14), TextTransparency = 1 }, Enum.EasingStyle.Sine)
			task.delay(1.3, function()
				l:Destroy()
			end)
		end
	end
	refreshOpponents()
end

--------------------------------------------------------------------------- quips
local quipToken = 0
local function showQuip(text: string?)
	if not ready or type(text) ~= "string" or text == "" then return end
	if not seated() then return end
	quipToken += 1
	local my = quipToken
	local l = ui.quip :: TextLabel
	l.Text = string.format('<font color="%s">%s</font>   %s', hex(C.PinkSoft), Theme.HOST_NAME, text)
	l.TextTransparency = 1
	l.TextStrokeTransparency = 1
	U.Tween(l, 0.25, { TextTransparency = 0, TextStrokeTransparency = 0.6 })
	local hold = math.clamp(#text / 18, 2.5, 5)
	task.delay(hold, function()
		if my == quipToken then
			U.Tween(l, 0.5, { TextTransparency = 1, TextStrokeTransparency = 1 })
		end
	end)
end

local QUIP_FALLBACK = {
	Welcome = "Welcome! Mind the fumes.",
	Reveal = "Three fresh brews. The odds are honest!",
	Picking = "Choose wisely... or boldly!",
	Success = "A splendid gulp!",
	Fail = "Hmm. That one fizzed the wrong way.",
	Fascinating = "FASCINATING!",
	GameOver = "And that concludes today's experiment!",
}
local function quipText(key: any, serverText: any): string?
	if type(serverText) == "string" and serverText ~= "" then return serverText end
	if type(key) ~= "string" then return nil end
	local cat = key:match("^(%a+)_%d+$") or key
	return QUIP_FALLBACK[cat]
end

--------------------------------------------------------------------------- hide lobby UI while seated
local suppressed: { [GuiObject]: any } = {}
local suppressing = false
local function suppressTargets(): { GuiObject }
	local pg = U.PlayerGui()
	local list = {}
	local function add(guiName: string, childName: string)
		local g = pg:FindFirstChild(guiName)
		local c = g and g:FindFirstChild(childName)
		if c and c:IsA("GuiObject") then table.insert(list, c) end
	end
	add("HUD", "Stats")
	add("HUD", "Buttons")
	add("ShopGui", "ShopButton")
	return list
end

local function setSuppressed(on: boolean)
	suppressing = on
	if on then
		for _, obj in suppressTargets() do
			if not suppressed[obj] then
				local entry = { desired = obj.Visible, internal = false, conn = nil :: any }
				entry.conn = obj:GetPropertyChangedSignal("Visible"):Connect(function()
					if entry.internal then return end
					entry.desired = obj.Visible
					if suppressing and obj.Visible then
						entry.internal = true
						obj.Visible = false
						entry.internal = false
					end
				end)
				suppressed[obj] = entry
				entry.internal = true
				obj.Visible = false
				entry.internal = false
			end
		end
	else
		for obj, entry in suppressed do
			entry.conn:Disconnect()
			if obj.Parent then obj.Visible = entry.desired end
		end
		table.clear(suppressed)
	end
end

--------------------------------------------------------------------------- remote handlers
local function effectsFlipped(): boolean
	local fx = ctrl("EffectsController")
	if type(fx) == "table" and type(fx.AreLabelsFlipped) == "function" then
		local ok, v = pcall(fx.AreLabelsFlipped)
		if ok then return v == true end
	end
	return false
end

local function newRound()
	S.picked = nil
	S.steadyFlask = nil
	S.highlighted = nil
	S.flipLabels = effectsFlipped()
end

local function onTableState(tableId: string, st: string, endsAt: number, info: any)
	if type(tableId) ~= "string" or type(st) ~= "string" then return end
	local myTable = player:GetAttribute("TableId")
	if type(myTable) == "string" and myTable ~= "" and myTable ~= tableId then return end
	info = type(info) == "table" and info or {}
	local prev = S.state
	local seatsChanged = false
	S.tableId = tableId
	S.state = st
	S.endsAt = tonumber(endsAt) or 0
	S.duration = tonumber(info.duration) or math.max(0, S.endsAt - Workspace:GetServerTimeNow())
	S.round = tonumber(info.round) or S.round
	S.maxRounds = tonumber(info.maxRounds) or S.maxRounds
	S.mode = info.mode or S.mode
	if type(info.layout) == "string" then
		S.layout = info.layout
	else
		local Cam = ctrl("CameraController")
		S.layout = (Cam and Cam.GetLayout) and Cam.GetLayout() or "Round"
	end
	S.firstSeat = info.firstSeat or S.firstSeat
	S.drinkerUserId = info.drinkerUserId
	if type(info.seats) == "table" then
		seatsChanged = #info.seats ~= #S.seats
		if not seatsChanged then
			for k, s in info.seats do
				if not S.seats[k] or S.seats[k].userId ~= s.userId then seatsChanged = true end
			end
		end
		S.seats = info.seats
	end
	if not ready then
		emit(st, tableId, info)
		return
	end
	tg.Enabled = seated()
	if st == "Waiting" or st == "Intro" then
		newRound()
		if st == "Waiting" then S.flasks = {} end
	elseif st == "Reveal" then
		if prev ~= "Intro" and prev ~= "Reveal" then newRound() end
	elseif st == "Picking" then
		if prev ~= "Picking" then U.Sfx("Whoosh") end
		renderLabels() -- swap the odds to "?" right away
	elseif st == "DrinkReveal" and type(info.drinkerUserId) == "number" then
		-- The server writes Points/Gauge just before DrinkResult: hold the drinker's numbers until the
		-- drink lands (our hands animation / Rosie's own drink). DrinkResult sets the exact time.
		local uid = info.drinkerUserId
		local H = hands()
		if uid == player.UserId and H and H.GetRevealDelay and H.GetRevealDelay(uid, 1) > 0 then
			holdMineUntil = os.clock() + 2.5
		elseif uid ~= player.UserId and S.layout == "Bar" and isHostUser(uid) then
			holdOppUntil = os.clock() + 2.5
		end
	elseif st == "GameOver" then
		S.flasks = {}
	end
	if seatsChanged then applyLayout() end
	-- the results card takes over at GameOver: only the leave button stays
	local over = st == "GameOver"
	ui.strip.Visible = not over
	ui.oppRow.Visible = not over and not isVersus()
	ui.mePanel.Visible = not over and not isVersus()
	if over then ui.quip.TextTransparency = 1 end
	updateRound()
	refreshStatus()
	refreshAll()
	refreshOpponents()
	refreshMine()
	emit(st, tableId, info)
end

local function onFlasksRevealed(tableId: string, flasks: any)
	if type(flasks) ~= "table" then return end
	local myTable = player:GetAttribute("TableId")
	if type(myTable) == "string" and myTable ~= "" and myTable ~= tableId then return end
	S.flasks = {}
	for _, f in flasks do
		if type(f) == "table" and type(f.id) == "number" then
			S.flasks[f.id] = f
		end
	end
	if not ready then return end
	if labelsShownRound ~= S.round then
		labelsShownRound = S.round
		for i, L in labels do
			L.alpha = 0
			if not U.ReducedMotion() then
				L.grow.Scale = 0.5
			end
			task.delay((i - 1) * 0.12, function()
				U.Sfx("Chime", 1 + (i - 1) * 0.12)
			end)
		end
	end
	renderLabels()
end

local function onDrinkResult(tableId, userId, flaskId, success, pointsDelta, _gauge, _cap, ko, effect)
	if type(userId) ~= "number" or not ready then return end
	if tableId ~= S.tableId then return end
	pointsDelta = tonumber(pointsDelta) or 0
	flaskId = tonumber(flaskId) or 0
	if userId == player.UserId then
		local H = hands()
		local delay = (H and H.GetRevealDelay) and H.GetRevealDelay(userId, flaskId) or 0
		local before = shownGauge
		holdMineUntil = os.clock() + delay + 0.05
		task.delay(delay, function()
			holdMineUntil = 0
			myFeedback(flaskId, success == true, pointsDelta, before, ko == true)
			if ko == true or not seated() or S.state == "GameOver" or S.round >= S.maxRounds then return end
			if effect == "FlipLabels" then
				U.Toast("Your eyes swim... labels flip next round!", "Info")
			elseif effect == "PickTimerMinus1" then
				U.Toast("Shaky hands: -1s to pick next round.", "Info")
			elseif effect == "Blur" then
				U.Toast("Everything's gone blurry...", "Info")
			end
		end)
	else
		-- at a solo bar Rosie's drink is animated server-side: land her result with her reaction
		local delay = 0
		if S.layout == "Bar" and isHostUser(userId) and flaskId ~= 0 and Config.Solo then
			delay = Config.Solo.HOST_DRINK_REACT_AT or 0
		end
		holdOppUntil = os.clock() + delay
		task.delay(delay, function()
			holdOppUntil = 0
			opponentFeedback(flaskId, success == true, pointsDelta)
		end)
	end
end

local function onSeatChanged()
	local s = seated()
	setSuppressed(s)
	if not ready then return end
	tg.Enabled = s
	if s then
		applyLayout()
		updateRound()
	else
		S.tableId = ""
		S.state = "Waiting"
		S.round = 0
		S.seats = {}
		S.flasks = {}
		newRound()
		ui.confirm.Visible = false
		for _, L in labels do
			L.bb.Visible = false
			L.anchor = nil
			L.alpha = 0
		end
		emit("Left", "", {})
	end
	refreshAll()
end

--------------------------------------------------------------------------- lobby HUD stats (glimmer only)
local function updateStats()
	local stats = hud and hud:FindFirstChild("Stats")
	if not stats then return end
	local g = player:GetAttribute("Glimmer")
	if g == nil and S.profile then g = S.profile.glimmer end
	local gl = stats:FindFirstChild("Glimmer")
	if gl and gl:IsA("TextLabel") then gl.Text = "\u{2726} " .. tostring(math.floor(tonumber(g) or 0)) end
end

--------------------------------------------------------------------------- lifecycle
function TableUIController.Init()
	Remotes = require(Shared:WaitForChild("Remotes"))
end

local function bindGui(): boolean
	hud = U.Gui("HUD") :: ScreenGui
	tg = U.Gui("TableGui") :: ScreenGui
	if not hud or not tg then
		warn("[TableUIController] HUD/TableGui missing")
		return false
	end
	U.AutoScale(hud)
	tg.Enabled = false
	tg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	-- runtime-built UI: clear anything left in the ScreenGui except its scale
	for _, c in tg:GetChildren() do
		if not c:IsA("UIScale") then c:Destroy() end
	end
	U.MatchScale(tg)
	buildUi()
	U.MatchScale(fxGui)
	local buttons = hud:FindFirstChild("Buttons")
	local shop = buttons and buttons:FindFirstChild("ShopButton")
	if shop and shop:IsA("GuiButton") then
		shop.Activated:Connect(function()
			U.Sfx("Click")
			U.CallFirst(ctrl("ShopController"), { "Open", "Toggle" })
		end)
	end
	return true
end

function TableUIController.Start()
	if Remotes then
		if Remotes.TableState then Remotes.TableState.OnClientEvent:Connect(onTableState) end
		if Remotes.FlasksRevealed then Remotes.FlasksRevealed.OnClientEvent:Connect(onFlasksRevealed) end
		if Remotes.DrinkResult then Remotes.DrinkResult.OnClientEvent:Connect(onDrinkResult) end
		if Remotes.HostQuip then
			Remotes.HostQuip.OnClientEvent:Connect(function(tableId, key, text)
				if tableId == S.tableId then
					showQuip(quipText(key, text))
				end
			end)
		end
		if Remotes.Notify then
			Remotes.Notify.OnClientEvent:Connect(function(kind, text)
				if type(text) ~= "string" then return end
				-- the big "You are Rosie!" banner (BecomeRosieUIController) already says this one
				if string.find(text, "You are " .. Theme.HOST_NAME .. "!", 1, true) == 1 then return end
				U.Toast(text, kind)
			end)
		end
		if Remotes.ProfileSync then
			Remotes.ProfileSync.OnClientEvent:Connect(function(view)
				if type(view) == "table" then
					S.profile = view
					updateStats()
				end
			end)
		end
	end

	task.spawn(function()
		if not bindGui() then return end
		ready = true

		local s = sel()
		if s and s.Changed then
			s.Changed:Connect(function(selected, reason)
				if type(selected) == "number" and (reason == "select" or reason == "steady") then
					S.highlighted = selected
				end
				if reason == "confirm" and type(selected) == "number" then
					S.picked = selected
				elseif reason == "skip" then
					S.picked = 0
				elseif reason == "reset" then
					S.highlighted = nil
				end
				refreshAll()
			end)
		end
		if s and s.ActiveChanged then
			s.ActiveChanged:Connect(refreshActions)
		end
		local fx = ctrl("EffectsController")
		if fx and fx.FlipLabelsChanged then
			fx.FlipLabelsChanged:Connect(function(v)
				S.flipLabels = v == true
				renderLabels()
			end)
		end

		ui.drink.Activated:Connect(function()
			TableUIController.Commit()
		end)
		ui.skip.Activated:Connect(doSkip)
		ui.steady.Activated:Connect(doSteady)
		ui.leave.Activated:Connect(function()
			ui.confirm.Visible = not ui.confirm.Visible
			U.Sfx("Click")
		end)
		ui.leaveNo.Activated:Connect(function()
			ui.confirm.Visible = false
		end)
		ui.leaveYes.Activated:Connect(function()
			ui.confirm.Visible = false
			if isHostRosie() then
				U.Toast("Use \"Stop being Rosie\" to leave the bar", "Info")
				return
			end
			if Remotes and Remotes.LeaveTable then Remotes.LeaveTable:FireServer() end
		end)
		-- Become Rosie: the human Rosie leaves only through "Stop being Rosie" (BecomeRosieUIController)
		local function applyRosieLeave()
			local r = isHostRosie()
			ui.leave.Visible = not r
			if r then ui.confirm.Visible = false end
			refreshMine(true)
			refreshOpponents()
			updateRound()
		end
		player:GetAttributeChangedSignal("IsHostRosie"):Connect(applyRosieLeave)
		applyRosieLeave()

		for _, a in { "Points", "Gauge", "GaugeCap" } do
			player:GetAttributeChangedSignal(a):Connect(function()
				refreshMine()
			end)
		end
		player:GetAttributeChangedSignal("Glimmer"):Connect(updateStats)
		for _, a in { "SkipsLeft", "SteadyLeft", "KnockedOut", "HasPicked" } do
			player:GetAttributeChangedSignal(a):Connect(refreshActions)
		end
		player:GetAttributeChangedSignal("TableId"):Connect(onSeatChanged)
		pcall(function()
			UserInputService:GetPropertyChangedSignal("PreferredInput"):Connect(refreshActions)
		end)
		onSeatChanged()
		updateStats()
		if S.tableId ~= "" then
			onTableState(S.tableId, S.state, S.endsAt, { duration = S.duration, seats = S.seats, round = S.round })
			applyLayout()
		end

		-- odds labels track the flasks after the camera has moved this frame
		RunService:BindToRenderStep("BrewFlaskLabels", Enum.RenderPriority.Camera.Value + 3, function(dt)
			if tg.Enabled then
				stepLabels(dt)
			elseif labelsGui.Enabled then
				labelsGui.Enabled = false
			end
		end)
		local oppClock = 0
		RunService.Heartbeat:Connect(function(dt)
			if not tg.Enabled then return end
			local remaining = math.max(0, S.endsAt - Workspace:GetServerTimeNow())
			local picking = S.state == "Picking" and S.duration > 0
			ui.round.timer.Visible = picking
			if picking then
				local frac = math.clamp(remaining / S.duration, 0, 1)
				ui.round.timerFill.Size = UDim2.fromScale(frac, 1)
				ui.round.timerFill.BackgroundColor3 = frac < 0.3 and C.Bad or C.Pink
			end
			oppClock += dt
			if oppClock > 0.25 then
				oppClock = 0
				refreshStatus()
				refreshOpponents()
				refreshMine()
			end
		end)
	end)
end

return TableUIController
