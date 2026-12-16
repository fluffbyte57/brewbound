-- TableUIController (Agent E). HUD (Fizz vial, points, Glimmer, round, Shop/Settings buttons) and
-- TableGui (odds cards, pick timer, touch actions, seat status chips, host quip bubble, drink feed).
-- Knockout/Spectate/Results live in KnockoutUIController; Lobby/Daily/Settings in LobbyUIController.
--
-- Public API (for Agent D / other UI controllers):
--   TableUIController.State                       read-only snapshot of the current table/round
--   TableUIController.OnStateChanged(fn(state, tableId, info))
--   TableUIController.SetHighlighted(i, fromSelection?)  card highlight sync (1..3)
--   TableUIController.MarkPicked(i)               show "YOUR PICK" stamp (0 = skipped)
--   TableUIController.Commit(i?)                  drink highlighted/given flask
-- Drives Agent D's SelectionController (duck-typed, remote fallbacks if absent):
--   SelectFlask(i) highlight, SelectNext(), Confirm(i?) commit (fallback ChooseFlask),
--   Skip() (fallback UseSkip), UseSteadyHand(i?) (fallback UseSteadyHand remote),
--   Changed(selected, reason) signal -> card highlight.
-- EffectsController.AreLabelsFlipped()/FlipLabelsChanged drive flipped odds labels.
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local FlaskCatalog = require(Shared:WaitForChild("FlaskCatalog"))
local U = require(script:WaitForChild("UIUtil"))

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
	seats = {},
	firstSeat = 1,
	drinkerUserId = nil :: number?,
	flasks = {},
	highlighted = 1,
	picked = nil :: number?,
	steadyFlask = nil :: number?,
	flipLabels = false,
	flipNext = false,
	revealedRound = -1,
	revealGen = 0,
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

local hud: ScreenGui, tg: ScreenGui
local R: { [string]: any } = {}
local actionButtons: { [string]: TextButton } = {}
local chipFolder: Folder
local chips: { [number]: BillboardGui } = {}
local chipFinal: { [number]: { text: string, color: Color3 } } = {}
local feedOrder = 0
local ready = false

local QUIPS = {
	Welcome = "Welcome, apprentices! Mind the fumes, and do sit down.",
	Reveal = "Behold! Three fresh brews. The odds are on the cards!",
	Pick = "Choose wisely... or boldly!",
	Gasp = "Oh my whiskers!",
	Fascinating = "FASCINATING!",
	Success = "A splendid gulp!",
	Fail = "Hmm. That one fizzed the wrong way.",
	LastStanding = "A sole survivor! Remarkable constitution!",
	GameOver = "And that concludes today's experiment!",
}

local PHASE_TEXT = {
	Waiting = "Waiting for apprentices",
	Intro = "Settle in",
	Reveal = "The Professor reveals the brews",
	Picking = "Pick your brew!",
	DrinkReveal = "Bottoms up",
	Settle = "Settling the fizz",
	GameOver = "Match over",
}

--------------------------------------------------------------------------- helpers
local function child(inst: Instance?, name: string): any
	return inst and inst:FindFirstChild(name)
end

local function sel()
	return U.Controller("SelectionController")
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
end

local function tableModel(): Instance?
	local tables = Workspace:FindFirstChild("Tables")
	return tables and tables:FindFirstChild(S.tableId)
end

local function seatPart(seatIndex: number): Instance?
	return child(tableModel(), "Seat" .. tostring(seatIndex))
end

local function attrFor(seat, key: string): any
	if seat.isBot or (seat.userId or 0) < 0 then
		local p = seatPart(seat.seatIndex)
		return p and p:GetAttribute(key)
	end
	local plr = Players:GetPlayerByUserId(seat.userId)
	return plr and plr:GetAttribute(key)
end

local function setBtn(b: GuiButton, on: boolean)
	b.Active = on
	b.AutoButtonColor = on
	b.BackgroundTransparency = on and 0 or 0.45
	if b:IsA("TextButton") then
		b.TextTransparency = on and 0 or 0.5
	end
end

local function banner(text: string)
	local b = R.banner :: TextLabel
	b.Text = text
	b.TextTransparency = 0
	b.TextStrokeTransparency = 0.2
	if not U.ReducedMotion() then
		b.Size = UDim2.fromOffset(520, 56)
		U.Tween(b, 0.3, { Size = UDim2.fromOffset(620, 70) }, Enum.EasingStyle.Back)
	end
	local token = text .. tostring(os.clock())
	b:SetAttribute("Token", token)
	task.delay(1.4, function()
		if b:GetAttribute("Token") == token then
			U.Tween(b, 0.4, { TextTransparency = 1, TextStrokeTransparency = 1 })
		end
	end)
end

--------------------------------------------------------------------------- HUD
local function updateStats()
	if not ready then
		return
	end
	local pts = player:GetAttribute("Points")
	R.points.Text = string.format("%d pts", math.floor(tonumber(pts) or 0))
	local g = player:GetAttribute("Glimmer")
	if g == nil and S.profile then
		g = S.profile.glimmer
	end
	R.glimmer.Text = "✦ " .. tostring(math.floor(tonumber(g) or 0))
	R.round.Text = (seated() and S.round > 0) and string.format("Round %d/%d", S.round, S.maxRounds) or "Lobby"
end

local VIAL_HEADROOM = 1.1 -- vial shows 0..110% of cap so the cap marker sits below the cork
local vialFrac = 0
local function gaugeColor(frac: number): Color3
	local a = math.clamp(frac, 0, 1)
	local low, mid, high = Color3.fromRGB(120, 255, 200), Color3.fromRGB(255, 200, 80), Color3.fromRGB(190, 80, 255)
	if a < 0.6 then
		return low:Lerp(mid, a / 0.6)
	end
	return mid:Lerp(high, (a - 0.6) / 0.4)
end

local function setVial(gauge: number?, cap: number?)
	if not ready then
		return
	end
	local g = tonumber(gauge) or 0
	local c = math.max(tonumber(cap) or Config.Gauge.BASE_CAP, 1)
	vialFrac = g / c
	U.Tween(R.liquid, 0.6, { Size = UDim2.new(1, 0, math.clamp(vialFrac / VIAL_HEADROOM, 0, 1), 0) }, Enum.EasingStyle.Back)
	local col = gaugeColor(vialFrac)
	R.fill.Color = ColorSequence.new(col:Lerp(Color3.new(1, 1, 1), 0.35), col)
	R.gaugeText.Text = string.format("%d / %d", math.floor(g + 0.5), math.floor(c + 0.5))
	R.gaugeText.TextColor3 = vialFrac >= 0.85 and U.Colors.red or U.Colors.cream
end

local function syncVialFromAttributes()
	setVial(player:GetAttribute("Gauge"), player:GetAttribute("GaugeCap"))
end

local function spawnBubble()
	local holder = R.bubbles :: Frame
	local d = math.random(5, 10)
	local b = Instance.new("Frame")
	b.BackgroundColor3 = Color3.new(1, 1, 1)
	b.BackgroundTransparency = 0.35
	b.BorderSizePixel = 0
	b.AnchorPoint = Vector2.new(0.5, 0.5)
	b.Size = UDim2.fromOffset(d, d)
	b.Position = UDim2.new(math.random(15, 85) / 100, 0, 1, -4)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(1, 0)
	c.Parent = b
	b.Parent = holder
	local t = 0.9 + math.random() * 0.6
	U.Tween(b, t, { Position = UDim2.new(b.Position.X.Scale + (math.random() - 0.5) * 0.15, 0, 0, 2), BackgroundTransparency = 0.9 }, Enum.EasingStyle.Sine)
	task.delay(t, function()
		b:Destroy()
	end)
end

--------------------------------------------------------------------------- cards
local function cardFor(i: number): Frame?
	return R.cards and R.cards:FindFirstChild("Card" .. i)
end

local function refreshHighlight()
	for i = 1, 3 do
		local c = cardFor(i)
		if c then
			local on = i == S.highlighted and S.state == "Picking"
			local border = c:FindFirstChild("Border") :: UIStroke
			border.Color = (S.picked == i) and U.Colors.chance or (on and U.Colors.glimmer or U.Colors.brass)
			border.Thickness = (on or S.picked == i) and 6 or 3
			if c.Visible then
				U.Tween(c:FindFirstChild("Pop"), 0.15, { Scale = on and 1.06 or 1 })
			end
			;(c:FindFirstChild("Picked") :: TextLabel).Visible = S.picked == i
		end
	end
end

local function renderCard(c: Frame, f)
	local info = FlaskCatalog.Get(f.kind)
	local liquid = info.liquidColor or (f.toxicity and FlaskCatalog.ColorForToxicity(f.toxicity)) or U.Colors.tox
	local badge = c:FindFirstChild("Badge") :: Frame
	badge.BackgroundColor3 = liquid:Lerp(Color3.new(0, 0, 0), 0.4)
	;(badge:FindFirstChild("Text") :: TextLabel).Text = info.displayName
	local dial = c:FindFirstChild("Dial") :: Frame
	local chanceText = dial:FindFirstChild("ChanceText") :: TextLabel
	chanceText.Text = f.chance and (tostring(f.chance) .. "%") or "??"
	local lit = f.chance and math.floor(f.chance / 100 * 24 + 0.5) or 0
	local ticks = dial:FindFirstChild("Ticks") :: Frame
	for t = 1, 24 do
		local tick = ticks:FindFirstChild("T" .. t) :: Frame
		tick.BackgroundColor3 = (t <= lit) and U.Colors.chance or (f.chance and U.Colors.dim or Color3.fromRGB(80, 50, 110))
	end
	local tox = c:FindFirstChild("Tox") :: Frame
	local toxValue = tox:FindFirstChild("Value") :: TextLabel
	toxValue.Text = f.toxicity and tostring(f.toxicity) or "??"
	local desc = c:FindFirstChild("Desc") :: TextLabel
	if info.special then
		desc.Text = info.description
	elseif f.toxicity then
		desc.Text = string.format("Win: +%d pts", f.toxicity)
	else
		desc.Text = ""
	end
	if S.steadyFlask == f.id then
		desc.Text = string.format("Steady Hand +%d%%", Config.SteadyHand.CHANCE_BONUS)
	end
	local rot = S.flipLabels and 180 or 0
	chanceText.Rotation = rot
	toxValue.Rotation = rot
	;(c:FindFirstChild("Slot") :: TextLabel).Text = tostring(f.id or 0)
end

local function hideCards()
	S.revealGen += 1
	for i = 1, 3 do
		local c = cardFor(i)
		if c then
			c.Visible = false
		end
	end
	if R.infoButton then
		R.infoButton.Visible = false
	end
end

local function popCards()
	S.revealGen += 1
	local gen = S.revealGen
	for i = 1, 3 do
		local c = cardFor(i)
		if c then
			c.Visible = false
		end
	end
	R.infoButton.Visible = true
	for i = 1, 3 do
		if S.revealGen ~= gen then
			return
		end
		local c = cardFor(i)
		local f = S.flasks[i]
		if c and f then
			renderCard(c, f)
			local pop = c:FindFirstChild("Pop") :: UIScale
			pop.Scale = U.ReducedMotion() and 1 or 0.2
			c.Visible = true
			U.Tween(pop, 0.35, { Scale = 1 }, Enum.EasingStyle.Back)
			U.Sfx("Chime", 1 + (i - 1) * 0.12)
		end
		if i < 3 then
			task.wait(Config.Round.CARD_STAGGER)
		end
	end
	refreshHighlight()
end

--------------------------------------------------------------------------- actions
local HINTS = {
	KeyboardAndMouse = { SelectButton = "A / D", DrinkButton = "Space", SkipButton = "X", SteadyButton = "F" },
	Gamepad = { SelectButton = "LB / RB", DrinkButton = "Ⓐ", SkipButton = "Ⓧ", SteadyButton = "Ⓨ" },
}

local function refreshActions()
	if not ready then
		return
	end
	local act = canAct()
	local show = seated() and not knockedOut() and (S.state == "Reveal" or S.state == "Picking")
	R.actions.Visible = show
	setBtn(actionButtons.SelectButton, act)
	setBtn(actionButtons.DrinkButton, act)
	local skips = player:GetAttribute("SkipsLeft")
	actionButtons.SkipButton.Text = string.format("Skip (%s)", tostring(skips ~= nil and skips or Config.Round.SKIPS_PER_MATCH))
	setBtn(actionButtons.SkipButton, act and (skips == nil or skips > 0))
	local steady = player:GetAttribute("SteadyLeft")
	actionButtons.SteadyButton.Text = steady ~= nil and string.format("Steady (%d)", steady) or "Steady Hand"
	setBtn(actionButtons.SteadyButton, act and S.steadyFlask == nil and (steady == nil or steady > 0) and S.mode ~= "Ranked")
end

local function applyInputHints()
	if not ready then
		return
	end
	local ok, pref = pcall(function()
		return UserInputService.PreferredInput
	end)
	local key = nil
	local touch = false
	if ok then
		if pref == Enum.PreferredInput.KeyboardAndMouse then
			key = "KeyboardAndMouse"
		elseif pref == Enum.PreferredInput.Gamepad then
			key = "Gamepad"
		elseif pref == Enum.PreferredInput.Touch then
			touch = true
		end
	end
	for name, b in actionButtons do
		local h = b:FindFirstChild("Hint") :: TextLabel?
		if h then
			h.Text = key and HINTS[key][name] or ""
		end
		b.Size = touch and UDim2.fromOffset(160, 108) or UDim2.fromOffset(152, 90)
	end
	R.actions.Size = touch and UDim2.fromOffset(716, 130) or UDim2.fromOffset(680, 112)
	R.cards.Position = touch and UDim2.new(0.5, 0, 1, -156) or UDim2.new(0.5, 0, 1, -138)
end

local inSet = false
function TableUIController.SetHighlighted(i: number, fromSelection: boolean?)
	if type(i) ~= "number" or i < 1 or i > 3 or inSet then
		return
	end
	local changed = S.highlighted ~= i
	S.highlighted = i
	if ready then
		refreshHighlight()
	end
	if changed and not fromSelection then
		inSet = true
		U.CallFirst(sel(), { "SelectFlask" }, i)
		inSet = false
	end
end

function TableUIController.MarkPicked(i: number)
	S.picked = i
	if ready then
		refreshHighlight()
		refreshActions()
	end
end

function TableUIController.Commit(i: number?)
	local idx = i or S.highlighted
	if not canAct() or type(idx) ~= "number" or idx < 1 or idx > 3 then
		return
	end
	S.highlighted = idx
	S.picked = idx
	local called = U.CallFirst(sel(), { "Confirm" }, idx)
	if not called and Remotes and Remotes.ChooseFlask then
		Remotes.ChooseFlask:FireServer(idx)
	end
	U.Sfx("Click")
	refreshHighlight()
	refreshActions()
end

local function doSkip()
	if not canAct() then
		return
	end
	local skips = player:GetAttribute("SkipsLeft")
	if skips ~= nil and skips <= 0 then
		U.Toast("No skips left this match.", "Error")
		return
	end
	S.picked = 0
	local called = U.CallFirst(sel(), { "Skip" })
	if not called and Remotes and Remotes.UseSkip then
		Remotes.UseSkip:FireServer()
	end
	U.Toast("You pass this round (Fizz −3).", "Info")
	refreshHighlight()
	refreshActions()
end

local function doSteady()
	if not canAct() or S.steadyFlask ~= nil then
		return
	end
	local idx = S.highlighted
	S.steadyFlask = idx
	local called = U.CallFirst(sel(), { "UseSteadyHand" }, idx)
	if not called and Remotes and Remotes.UseSteadyHand then
		Remotes.UseSteadyHand:FireServer(idx)
	end
	U.Toast(string.format("Steady Hand on flask %d: +%d%% chance.", idx, Config.SteadyHand.CHANCE_BONUS), "Info")
	local c = cardFor(idx)
	if c and S.flasks[idx] then
		renderCard(c, S.flasks[idx])
	end
	refreshActions()
end

--------------------------------------------------------------------------- chips
local function setChip(userId: number, text: string, color: Color3?)
	local b = chips[userId]
	if not b then
		return
	end
	local chip = b:FindFirstChild("Chip")
	local st = chip and chip:FindFirstChild("Status") :: TextLabel?
	if st then
		st.Text = text
		st.TextColor3 = color or U.Colors.glimmer
	end
end

local function rebuildChips()
	for _, b in chips do
		b:Destroy()
	end
	table.clear(chips)
	if not ready or S.tableId == "" then
		return
	end
	for _, seat in S.seats do
		local part = seatPart(seat.seatIndex)
		if part and part:IsA("BasePart") then
			local b = R.chipTemplate:Clone() :: BillboardGui
			b.Name = "Chip" .. tostring(seat.seatIndex)
			b.Adornee = part
			b.Enabled = true
			local chip = b:FindFirstChild("Chip")
			local nameLabel = chip:FindFirstChild("Name") :: TextLabel
			nameLabel.Text = seat.displayName or "?"
			if seat.userId == player.UserId then
				nameLabel.TextColor3 = U.Colors.glimmer
			end
			b.Parent = chipFolder
			chips[seat.userId] = b
		end
	end
end

local function refreshChips()
	for _, seat in S.seats do
		local uid = seat.userId
		local b = chips[uid]
		if b then
			local stroke = b:FindFirstChild("Chip") and b.Chip:FindFirstChildOfClass("UIStroke")
			if stroke then
				local drinking = S.state == "DrinkReveal" and S.drinkerUserId == uid
				stroke.Color = drinking and U.Colors.chance or U.Colors.brass
				stroke.Thickness = drinking and 5 or 3
			end
			if attrFor(seat, "KnockedOut") == true then
				setChip(uid, "KO 💤", U.Colors.tox)
			elseif chipFinal[uid] then
				setChip(uid, chipFinal[uid].text, chipFinal[uid].color)
			elseif S.state == "Picking" or S.state == "DrinkReveal" then
				if attrFor(seat, "HasPicked") == true or (uid == player.UserId and S.picked ~= nil) then
					setChip(uid, "picked ✔", U.Colors.chance)
				else
					setChip(uid, "thinking...", U.Colors.glimmer)
				end
			else
				local pts = attrFor(seat, "Points")
				setChip(uid, pts and (tostring(math.floor(pts)) .. " pts") or "", U.Colors.cream)
			end
		end
	end
end

--------------------------------------------------------------------------- feed / quips
local function feed(text: string, color: Color3?)
	feedOrder += 1
	local f = R.feedTemplate:Clone()
	f.Name = "Entry"
	f.LayoutOrder = feedOrder
	f.Visible = true
	local l = f:FindFirstChild("Text") :: TextLabel
	l.Text = text
	l.TextColor3 = color or U.Colors.cream
	f.Parent = R.feed
	local entries = {}
	for _, e in R.feed:GetChildren() do
		if e.Name == "Entry" then
			table.insert(entries, e)
		end
	end
	table.sort(entries, function(a, b)
		return a.LayoutOrder < b.LayoutOrder
	end)
	for k = 1, #entries - 6 do
		entries[k]:Destroy()
	end
end

local function clearFeed()
	for _, e in R.feed:GetChildren() do
		if e.Name == "Entry" then
			e:Destroy()
		end
	end
end

local function quipText(key: any, serverText: any): string
	-- HostQuip 3rd arg (NpcHost line text) wins; keys look like "Picking_1".
	if type(serverText) == "string" and serverText ~= "" then
		return serverText
	end
	if type(key) ~= "string" then
		return "..."
	end
	if QUIPS[key] then
		return QUIPS[key]
	end
	local category = key:match("^(%a+)_%d+$")
	if category then
		key = category
		if QUIPS[key] then
			return QUIPS[key]
		end
	end
	if key:find(" ") then
		return key
	end
	local spaced = (key:gsub("(%l)(%u)", "%1 %2"))
	return spaced .. "!"
end

local function showQuip(key: any, serverText: any)
	local bubble = R.bubble :: Frame
	local lbl = bubble:FindFirstChild("Text") :: TextLabel
	local text = quipText(key, serverText)
	lbl.Text = text
	bubble.Visible = bubble:GetAttribute("HiddenByKO") ~= true
	local token = (bubble:GetAttribute("Token") or 0) + 1
	bubble:SetAttribute("Token", token)
	if U.ReducedMotion() then
		lbl.MaxVisibleGraphemes = -1
	else
		task.spawn(function()
			local n = utf8.len(text) or #text
			for k = 0, n do
				if bubble:GetAttribute("Token") ~= token then
					return
				end
				lbl.MaxVisibleGraphemes = k
				task.wait(0.02)
			end
			lbl.MaxVisibleGraphemes = -1
		end)
	end
	task.delay(3.8, function()
		if bubble:GetAttribute("Token") == token then
			bubble.Visible = false
		end
	end)
end

--------------------------------------------------------------------------- remote handlers
local function effectsFlipped(): boolean?
	local fx = U.Controller("EffectsController")
	if type(fx) == "table" and type(fx.AreLabelsFlipped) == "function" then
		local ok, v = pcall(fx.AreLabelsFlipped)
		if ok then
			return v == true
		end
	end
	return nil
end

local function newRound()
	S.picked = nil
	S.steadyFlask = nil
	local fxFlip = effectsFlipped()
	if fxFlip ~= nil then
		S.flipLabels = fxFlip
	else
		S.flipLabels = S.flipNext
	end
	S.flipNext = false
	table.clear(chipFinal)
	hideCards()
end

local function onTableState(tableId: string, st: string, endsAt: number, info: any)
	if type(tableId) ~= "string" or type(st) ~= "string" then
		return
	end
	info = type(info) == "table" and info or {}
	local prev = S.state
	local tableChanged = S.tableId ~= tableId
	S.tableId = tableId
	S.state = st
	S.endsAt = tonumber(endsAt) or 0
	S.duration = tonumber(info.duration) or math.max(0, S.endsAt - Workspace:GetServerTimeNow())
	S.round = tonumber(info.round) or S.round
	S.maxRounds = tonumber(info.maxRounds) or S.maxRounds
	S.mode = info.mode or S.mode
	S.firstSeat = info.firstSeat or S.firstSeat
	S.drinkerUserId = info.drinkerUserId
	if type(info.seats) == "table" then
		S.seats = info.seats
		rebuildChips()
	elseif tableChanged then
		rebuildChips()
	end
	if not ready then
		emit(st, tableId, info)
		return
	end
	tg.Enabled = true
	if st == "Waiting" then
		newRound()
		clearFeed()
	elseif st == "Intro" then
		newRound()
		if S.round <= 1 then
			clearFeed()
		end
		banner(string.format("Round %d of %d", S.round, S.maxRounds))
	elseif st == "Reveal" then
		if prev ~= "Intro" and prev ~= "Reveal" then
			newRound()
		end
	elseif st == "Picking" then
		banner("Pick your brew!")
		U.Sfx("Whoosh")
	elseif st == "DrinkReveal" then
		if prev ~= "DrinkReveal" then
			banner("Bottoms up!")
		end
	elseif st == "GameOver" then
		banner("Match over!")
		hideCards()
	end
	-- Lead (Phase 2): odds cards step aside during the drink cinematics so face cuts are visible.
	if R.cards then
		R.cards.Visible = not (st == "DrinkReveal" or st == "Settle")
	end
	refreshHighlight()
	refreshActions()
	refreshChips()
	updateStats()
	emit(st, tableId, info)
end

local function onFlasksRevealed(tableId: string, flasks: any)
	if type(flasks) ~= "table" then
		return
	end
	S.tableId = tableId or S.tableId
	S.flasks = {}
	for _, f in flasks do
		if type(f) == "table" and type(f.id) == "number" then
			S.flasks[f.id] = f
		end
	end
	if not ready then
		return
	end
	tg.Enabled = true
	local anyVisible = false
	for i = 1, 3 do
		local c = cardFor(i)
		if c and c.Visible then
			anyVisible = true
		end
	end
	if S.revealedRound == S.round and anyVisible then
		-- per-player refresh (e.g. Steady Hand boost): update in place, no re-pop
		for i = 1, 3 do
			local c = cardFor(i)
			if c and S.flasks[i] then
				renderCard(c, S.flasks[i])
			end
		end
		return
	end
	S.revealedRound = S.round
	task.spawn(popCards)
end

local function onDrinkResult(tableId, userId, flaskId, success, pointsDelta, gauge, cap, ko, effect)
	if type(userId) ~= "number" or not ready then
		return
	end
	local name = U.DisplayNameFor(userId, S.seats)
	local text, col, chipText
	pointsDelta = tonumber(pointsDelta) or 0
	if flaskId == 0 then
		text, col, chipText = name .. " skipped", U.Colors.cream, "skipped"
	elseif success then
		text = string.format("%s drank #%d ✔ +%d", name, flaskId, pointsDelta)
		col, chipText = U.Colors.chance, string.format("✔ +%d", pointsDelta)
	else
		text = string.format("%s drank #%d ✖ fizzled", name, flaskId)
		col, chipText = U.Colors.red, "✖ fizzled"
	end
	if ko then
		text ..= "  KO!"
		col, chipText = U.Colors.tox, "KO 💤"
	end
	feed(text, col)
	chipFinal[userId] = { text = chipText, color = col }
	setChip(userId, chipText, col)
	if userId == player.UserId then
		setVial(gauge, cap)
		if flaskId ~= 0 then
			U.Sfx(success and "Chime" or "Fail", success and 1.35 or 1)
		end
		if effect == "FlipLabels" then
			S.flipNext = true
			U.Toast("Your eyes swim... labels flip next round!", "Info")
		elseif effect == "PickTimerMinus1" then
			U.Toast("Shaky hands: -1s pick time next round.", "Info")
		elseif effect == "Blur" then
			U.Toast("Everything's gone blurry...", "Info")
		end
	end
	updateStats()
end

local function onLeftTable()
	S.tableId = ""
	S.state = "Waiting"
	S.round = 0
	S.seats = {}
	rebuildChips()
	hideCards()
	clearFeed()
	tg.Enabled = false
	R.vial.Visible = false
	updateStats()
	emit("Left", "", {})
end

--------------------------------------------------------------------------- info panel
local function infoText(): string
	local F = Config.Flask
	local avgT = (F.TOX_MIN + F.TOX_MAX) / 2
	local avgC = math.clamp(F.CHANCE_BASE - F.CHANCE_PER_TOX * avgT, F.CHANCE_MIN, F.CHANCE_MAX)
	return table.concat({
		string.format("CHANCE (green) is the exact server roll: you succeed if a roll of 0-99 is below it. Toxicity T (purple) is %d-%d (+%d from round %d).", F.TOX_MIN, F.TOX_MAX, F.LATE_ROUND_TOX_BONUS, F.LATE_ROUND_START),
		string.format("Chance = %d - %.1f x T, +/- up to %d, kept within %d-%d%%. At least one flask per round has T <= %d.", F.CHANCE_BASE, F.CHANCE_PER_TOX, F.CHANCE_JITTER, F.CHANCE_MIN, F.CHANCE_MAX, F.SAFE_TOX_MAX),
		string.format("Success: +T points, Fizz +%.1f x T. Fail: no points, Fizz + Resistance x T (base %.1f). Fizz drops %d each round; reaching your cap knocks you out.", Config.Gauge.SUCCESS_MULT, Config.Gauge.BASE_RESISTANCE, Config.Gauge.DECAY_PER_ROUND),
		string.format("Mystery Brew: odds hidden. Its T is drawn the same way (avg ~%d), so its Chance averages ~%d%% (range %d-%d%%). Pays x%.1f.", math.floor(avgT + 0.5), math.floor(avgC + 0.5), F.CHANCE_MIN, F.CHANCE_MAX, Config.Specials.Mystery.PAYOUT_MULT),
		string.format("Specials appear in %d%% of slots, at most %d per round.", math.floor(Config.Specials.CHANCE_PER_SLOT * 100 + 0.5), Config.Specials.MAX_PER_ROUND),
	}, "\n")
end

--------------------------------------------------------------------------- lifecycle
function TableUIController.Init()
	Remotes = require(Shared:WaitForChild("Remotes"))
end

local function bindGui()
	hud = U.Gui("HUD") :: ScreenGui
	tg = U.Gui("TableGui") :: ScreenGui
	if not hud or not tg then
		warn("[TableUIController] HUD/TableGui missing")
		return false
	end
	U.AutoScale(hud)
	U.AutoScale(tg)
	local stats = hud:WaitForChild("Stats")
	R.points = stats:WaitForChild("Points")
	R.glimmer = stats:WaitForChild("Glimmer")
	R.round = stats:WaitForChild("Round")
	R.shopButton = hud:WaitForChild("Buttons"):WaitForChild("ShopButton")
	R.vial = hud:WaitForChild("FizzVial")
	local glass = R.vial:WaitForChild("Glass")
	R.liquid = glass:WaitForChild("Liquid")
	R.fill = R.liquid:WaitForChild("Fill")
	R.bubbles = R.liquid:WaitForChild("Bubbles")
	R.gaugeText = R.vial:WaitForChild("GaugeText")

	R.timerFill = tg:WaitForChild("TimerBar"):WaitForChild("Track"):WaitForChild("Fill")
	R.phase = tg.TimerBar:WaitForChild("PhaseLabel")
	R.bubble = tg:WaitForChild("HostBubble")
	R.banner = tg:WaitForChild("StateBanner")
	R.cards = tg:WaitForChild("Cards")
	R.cardTemplate = tg:WaitForChild("CardTemplate")
	R.infoButton = tg:WaitForChild("InfoButton")
	R.infoPanel = tg:WaitForChild("InfoPanel")
	R.actions = tg:WaitForChild("Actions")
	R.feed = tg:WaitForChild("DrinkFeed")
	R.feedTemplate = tg:WaitForChild("FeedTemplate")
	R.chipTemplate = tg:WaitForChild("SeatChipTemplate")
	for _, n in { "SelectButton", "DrinkButton", "SkipButton", "SteadyButton" } do
		actionButtons[n] = R.actions:WaitForChild(n)
	end

	chipFolder = Instance.new("Folder")
	chipFolder.Name = "SeatChips"
	chipFolder.Parent = U.PlayerGui()

	for i = 1, 3 do
		if not cardFor(i) then
			local c = R.cardTemplate:Clone()
			c.Name = "Card" .. i
			c.LayoutOrder = i
			c.Visible = false
			c.Parent = R.cards
			;(c:FindFirstChild("Hit") :: TextButton).Activated:Connect(function()
				if S.highlighted == i and canAct() then
					TableUIController.Commit(i)
				else
					TableUIController.SetHighlighted(i)
					U.Sfx("Click", 1.2)
				end
			end)
		end
	end
	R.infoButton.Visible = false
	;(R.infoPanel:WaitForChild("Body") :: TextLabel).Text = infoText()
	return true
end

function TableUIController.Start()
	-- Remote handlers connect immediately (state is buffered until the GUI is bound).
	if Remotes then
		if Remotes.TableState then
			Remotes.TableState.OnClientEvent:Connect(onTableState)
		end
		if Remotes.FlasksRevealed then
			Remotes.FlasksRevealed.OnClientEvent:Connect(onFlasksRevealed)
		end
		if Remotes.DrinkResult then
			Remotes.DrinkResult.OnClientEvent:Connect(onDrinkResult)
		end
		if Remotes.HostQuip then
			Remotes.HostQuip.OnClientEvent:Connect(function(_tableId, key, text)
				if ready then
					showQuip(key, text)
				end
			end)
		end
		if Remotes.Notify then
			Remotes.Notify.OnClientEvent:Connect(function(kind, text)
				if type(text) == "string" then
					U.Toast(text, kind)
				end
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
		if not bindGui() then
			return
		end
		ready = true

		-- SelectionController.Changed(selected, reason) -> card highlight
		local function connectSignal(mod, sigName, fn)
			local sig = type(mod) == "table" and mod[sigName]
			if typeof(sig) == "RBXScriptSignal" or (type(sig) == "table" and type(sig.Connect) == "function") then
				pcall(function()
					sig:Connect(fn)
				end)
				return true
			end
			return false
		end
		connectSignal(sel(), "Changed", function(selected)
			if type(selected) == "number" then
				TableUIController.SetHighlighted(selected, true)
			end
		end)
		connectSignal(U.Controller("EffectsController"), "FlipLabelsChanged", function(flipped)
			local v = flipped
			if type(v) ~= "boolean" then
				v = effectsFlipped()
			end
			S.flipLabels = v == true
			for i = 1, 3 do
				local c = cardFor(i)
				if c and c.Visible and S.flasks[i] then
					renderCard(c, S.flasks[i])
				end
			end
		end)

		actionButtons.SelectButton.Activated:Connect(function()
			if canAct() then
				local called = U.CallFirst(sel(), { "SelectNext" })
				if not called then
					TableUIController.SetHighlighted(S.highlighted % 3 + 1)
				end
				U.Sfx("Click", 1.2)
			end
		end)
		actionButtons.DrinkButton.Activated:Connect(function()
			TableUIController.Commit()
		end)
		actionButtons.SkipButton.Activated:Connect(doSkip)
		actionButtons.SteadyButton.Activated:Connect(doSteady)
		R.infoButton.Activated:Connect(function()
			R.infoPanel.Visible = not R.infoPanel.Visible
		end)
		;(R.infoPanel:WaitForChild("Close") :: TextButton).Activated:Connect(function()
			R.infoPanel.Visible = false
		end)
		R.shopButton.Activated:Connect(function()
			U.Sfx("Click")
			local shop = U.Controller("ShopController")
			local called = U.CallFirst(shop, { "Open", "Toggle" })
			if not called then
				local g = U.PlayerGui():FindFirstChild("ShopGui") :: ScreenGui?
				if g then
					g.Enabled = not g.Enabled
				end
			end
		end)

		for _, a in { "Points", "Glimmer" } do
			player:GetAttributeChangedSignal(a):Connect(updateStats)
		end
		for _, a in { "Gauge", "GaugeCap" } do
			player:GetAttributeChangedSignal(a):Connect(syncVialFromAttributes)
		end
		for _, a in { "SkipsLeft", "SteadyLeft", "KnockedOut", "HasPicked" } do
			player:GetAttributeChangedSignal(a):Connect(function()
				refreshActions()
				refreshChips()
			end)
		end
		local function onTableAttr()
			if seated() then
				R.vial.Visible = true
				tg.Enabled = true
				syncVialFromAttributes()
			else
				onLeftTable()
			end
			refreshActions()
			updateStats()
		end
		player:GetAttributeChangedSignal("TableId"):Connect(onTableAttr)
		onTableAttr()

		pcall(function()
			UserInputService:GetPropertyChangedSignal("PreferredInput"):Connect(applyInputHints)
		end)
		applyInputHints()

		-- replay buffered state
		if S.tableId ~= "" then
			onTableState(S.tableId, S.state, S.endsAt, { duration = S.duration, seats = S.seats })
		end

		-- per-frame: pick timer bar, vial shimmer, bubbles, chips
		local bubbleClock, chipClock = 0, 0
		RunService.Heartbeat:Connect(function(dt)
			if tg.Enabled then
				local remaining = math.max(0, S.endsAt - Workspace:GetServerTimeNow())
				local frac = S.duration > 0 and math.clamp(remaining / S.duration, 0, 1) or 0
				R.timerFill.Size = UDim2.fromScale(frac, 1)
				R.timerFill.BackgroundColor3 = (S.state == "Picking" and frac < 0.3) and U.Colors.red
					or (S.state == "Picking" and U.Colors.chance or U.Colors.brass)
				local label = PHASE_TEXT[S.state] or S.state
				if remaining > 0 then
					label ..= string.format("  %ds", math.ceil(remaining))
				end
				R.phase.Text = label
				chipClock += dt
				if chipClock > 0.25 then
					chipClock = 0
					refreshChips()
				end
			end
			if R.vial.Visible and not U.ReducedMotion() then
				R.fill.Offset = Vector2.new(0, math.sin(os.clock() * 2.2) * 0.06)
				bubbleClock += dt
				local interval = 0.55 - 0.4 * math.clamp(vialFrac, 0, 1)
				if bubbleClock > interval and vialFrac > 0.02 then
					bubbleClock = 0
					spawnBubble()
				end
			end
		end)
		updateStats()
		refreshActions()
	end)
end

return TableUIController
