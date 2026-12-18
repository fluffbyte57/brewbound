-- QueueUIController (Agent U). Rosie's Bar queue UI in its own ScreenGui "QueueGui" (built at runtime) plus the
-- "You're up!" call card (ScreenGui "QueueCallGui", above everything).
--   * compact left-side panel in the lobby whenever the queue or a bar is active (or you are queued):
--     "Now playing" rows (headshot + Round 3/10), then the line: position, round headshot, display name, Lv,
--     pink boost / crown badges; your own row highlighted. Footer: ETA, Join/Leave, Move up 3 / Jump to front.
--   * collapsible to a pill "Rosie's queue: 4". Hidden while seated at any table (TableId attribute).
-- Server contract (BRIEF_QUEUE / CONTRACT 8): RemoteFunction RosieQueue("Join"|"Leave"|"Get") -> Result{data=QueueState},
--   RemoteEvent RosieQueueState(state) to all, RemoteEvent RosieQueueCall(barTableId, seatsAt) to the called player,
--   player attribute QueuePos (0 = not queued). Remotes are looked up by name in Shared.RemoteInstances (polled), so
--   the UI tolerates them being missing (joining then falls back to JoinQueue("Solo")).
--   QueueState = { entries = {{userId, displayName, level, boosted, front}}, playing = {{barId, userId, displayName,
--   level, round, maxRounds}}, bars = n, estimatedTurnSeconds = n }
-- PUBLIC API
--   QueueUIController.GetState() -> QueueState           QueueUIController.Changed (signal, fires (state))
--   QueueUIController.MyPosition() -> number (0 = not queued)
--   QueueUIController.Join() -> (ok, err?) / Leave() -> (ok, err?)   (yield; used by the Play menu)
--   QueueUIController.Expand() / Collapse()
--   QueueUIController.EtaText(pos?) -> string              e.g. "Your turn in ~2 min"
-- Debug (playtest): LocalPlayer attributes
--   DebugQueueState = JSON QueueState (fake data; "" clears), DebugQueueCall = seconds (shows the call card).
local HttpService = game:GetService("HttpService")
local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Theme = require(Shared:WaitForChild("Theme"))
local U = require(script.Parent:WaitForChild("TableUIController"):WaitForChild("UIUtil"))
local Kit = require(script.Parent:WaitForChild("LobbyUIController"):WaitForChild("LobbyKit"))

local C = Theme.Color
local player = Players.LocalPlayer
local HOST = tostring(Theme.HOST_NAME or "Rosie")

local QueueUIController = {}
local changed = Instance.new("BindableEvent")
QueueUIController.Changed = changed.Event

local EMPTY = { entries = {}, playing = {}, bars = 0, estimatedTurnSeconds = 0 }
local realState: any = EMPTY
local fakeState: any = nil
local remotes: { [string]: Instance } = {}
local gui: ScreenGui, callGui: ScreenGui
local R: { [string]: any } = {}
local ready = false
local collapsed = false
local userCollapsed: boolean? = nil
local busy = false
local callToken = 0

local PANEL_W = 320
local ROW_H = 50
local PLAY_H = 54
local TOP = 72 -- design units from the top (Roblox menu button lives in the top-left 60x60)
local BOTTOM_FREE = 190 -- keep the bottom-left free (ShopGui StarterOffer card, chat on phones)

--------------------------------------------------------------------------- state
local function sanitize(s: any): any
	if type(s) ~= "table" then
		return EMPTY
	end
	return {
		entries = type(s.entries) == "table" and s.entries or {},
		playing = type(s.playing) == "table" and s.playing or {},
		bars = tonumber(s.bars) or 0,
		estimatedTurnSeconds = tonumber(s.estimatedTurnSeconds) or 0,
		secondsPerSpot = tonumber(s.secondsPerSpot) or 0,
		yourPosition = tonumber(s.yourPosition),
		-- Become Rosie: { [barId] = { userId, displayName } } for bars run by a human Rosie
		hosts = type(s.hosts) == "table" and s.hosts or {},
	}
end

-- "Rosie (Name)" for a human Rosie, else "Rosie".
local function hostLabel(name: any): string
	if type(name) == "string" and name ~= "" then
		if string.find(name, HOST, 1, true) == 1 then
			return name -- server already formatted it
		end
		local hr = (Config :: any).HumanRosie
		local fmt = type(hr) == "table" and type(hr.NAME_FORMAT) == "string" and hr.NAME_FORMAT or (HOST .. " (%s)")
		return string.format(fmt, name)
	end
	return HOST
end

-- Lazy: BecomeRosieUIController (Client) owns the Become Rosie state and actions.
local function rosieUI(): any
	local inst = script.Parent:FindFirstChild("BecomeRosieUIController")
	if not inst then return nil end
	local ok, m = pcall(require, inst)
	return ok and type(m) == "table" and m or nil
end

function QueueUIController.GetState(): any
	return fakeState or realState
end

function QueueUIController.MyPosition(): number
	local st = QueueUIController.GetState()
	for i, e in st.entries do
		if type(e) == "table" and e.userId == player.UserId then
			return i
		end
	end
	if fakeState then
		return 0
	end
	if st.yourPosition and st.yourPosition > 0 then
		return math.floor(st.yourPosition)
	end
	local qp = tonumber(player:GetAttribute("QueuePos")) or 0
	return math.max(0, math.floor(qp))
end

local function myEntry(): any
	local st = QueueUIController.GetState()
	local pos = QueueUIController.MyPosition()
	return pos > 0 and st.entries[pos] or nil
end

local function seated(): boolean
	local tid = player:GetAttribute("TableId")
	return type(tid) == "string" and tid ~= ""
end

local function fmtMinutes(sec: number): string
	if sec < 60 then
		return "less than a minute"
	end
	local m = math.floor(sec / 60 + 0.5)
	return string.format("~%d min", m)
end

-- Wait estimate: secondsPerSpot (avg Rosie match / bars) x position; else the server's personalised
-- estimatedTurnSeconds; else a default from Config.
function QueueUIController.WaitSeconds(pos: number?): number
	local st = QueueUIController.GetState()
	pos = pos or QueueUIController.MyPosition()
	local n = (pos and pos > 0) and pos or (#st.entries + 1)
	if (st.secondsPerSpot or 0) > 0 then
		return st.secondsPerSpot * n
	end
	if (st.estimatedTurnSeconds or 0) > 0 then
		return st.estimatedTurnSeconds
	end
	local rounds = (Config.Round and Config.Round.ROUNDS_PER_MATCH) or 10
	return n * rounds * 22 / math.max(st.bars or 1, 1)
end

function QueueUIController.EtaText(pos: number?): string
	local st = QueueUIController.GetState()
	pos = pos or QueueUIController.MyPosition()
	if not pos or pos <= 0 then
		return ""
	end
	local freeBar = (st.bars or 0) > #st.playing
	if pos == 1 and freeBar then
		return "You're next!"
	end
	local wait = QueueUIController.WaitSeconds(pos)
	if wait < 60 then
		return "Your turn in under a minute"
	end
	return "Your turn in " .. fmtMinutes(wait)
end

--------------------------------------------------------------------------- remotes
local function remote(name: string): any
	local r = remotes[name]
	if r and r.Parent then
		return r
	end
	local folder = Shared:FindFirstChild("RemoteInstances")
	r = folder and folder:FindFirstChild(name)
	if r then
		remotes[name] = r
	end
	return r
end

local ERRORS = {
	QueueFull = "Rosie's line is full right now.",
	InMatch = "You're already at a table.",
	AlreadyQueued = "You're already in line.",
	NotQueued = "You're not in line.",
	NotLoaded = "Still loading your profile...",
	RateLimited = "Slow down a little!",
	TablesBusy = "Every bar is busy. Try again in a moment.",
}
local function errText(err: any, fallback: string): string
	return (type(err) == "string" and ERRORS[err]) or fallback
end

local function lobbyToast(text: string, kind: string?)
	local lobby = U.Controller("LobbyUIController")
	if not U.CallFirst(lobby, { "Toast" }, text, kind) then
		U.Toast(text, kind)
	end
end

--------------------------------------------------------------------------- headshots
local thumbCache: { [number]: string } = {}
local thumbPending: { [number]: boolean } = {}
local thumbWaiters: { [number]: { ImageLabel } } = {}

local function applyThumb(img: ImageLabel, uri: string)
	img.Image = uri
	local init = img:FindFirstChild("Initial")
	if init then
		init.Visible = uri == ""
	end
end

local function setHeadshot(img: ImageLabel, userId: number?, name: string?)
	local init = img:FindFirstChild("Initial") :: TextLabel?
	if init then
		init.Text = string.upper(string.sub(tostring(name or "?"), 1, 1))
	end
	local uid = tonumber(userId) or 0
	img:SetAttribute("Uid", uid)
	if uid <= 0 then
		applyThumb(img, "")
		return
	end
	local cached = thumbCache[uid]
	if cached then
		applyThumb(img, cached)
		return
	end
	applyThumb(img, "")
	thumbWaiters[uid] = thumbWaiters[uid] or {}
	table.insert(thumbWaiters[uid], img)
	if thumbPending[uid] then
		return
	end
	thumbPending[uid] = true
	task.spawn(function()
		local ok, uri = pcall(function()
			return Players:GetUserThumbnailAsync(uid, Enum.ThumbnailType.HeadShot, Enum.ThumbnailSize.Size48x48)
		end)
		thumbPending[uid] = nil
		if ok and type(uri) == "string" and uri ~= "" then
			thumbCache[uid] = uri
		end
		local waiters = thumbWaiters[uid] or {}
		thumbWaiters[uid] = nil
		for _, im in waiters do
			if im.Parent and im:GetAttribute("Uid") == uid then
				applyThumb(im, thumbCache[uid] or "")
			end
		end
	end)
end

--------------------------------------------------------------------------- build
local function label(props: { [string]: any }): TextLabel
	local base = {
		BackgroundTransparency = 1,
		FontFace = Theme.Font.Bold,
		TextColor3 = C.White,
		TextSize = 16,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Text = "",
	}
	for k, v in props do
		base[k] = v
	end
	return U.New("TextLabel", base)
end

local function button(props: { [string]: any }): TextButton
	local b = U.New("TextButton", {
		Name = props.Name,
		AnchorPoint = props.AnchorPoint or Vector2.zero,
		Position = props.Position or UDim2.new(),
		Size = props.Size,
		BackgroundColor3 = props.Color or C.Pink,
		Text = props.Text or "",
		FontFace = props.Font or Theme.Font.Title,
		TextSize = props.TextSize or 20,
		TextColor3 = C.White,
		TextWrapped = true,
		AutoButtonColor = true,
		Parent = props.Parent,
	}, { U.Corner(UDim.new(0, 14)) })
	return b
end

local function setEnabled(b: TextButton, on: boolean)
	b.Active = on
	b.AutoButtonColor = on
	b.BackgroundTransparency = on and 0 or 0.55
	b.TextTransparency = on and 0 or 0.45
end

local function headshot(parent: Instance, size: number, x: number): ImageLabel
	local img = U.New("ImageLabel", {
		Name = "Headshot",
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.new(0, x, 0.5, 0),
		Size = UDim2.fromOffset(size, size),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0,
		Image = "",
		ScaleType = Enum.ScaleType.Crop,
		Parent = parent,
	}, { U.Corner(UDim.new(1, 0)) })
	U.New("UIStroke", { Color = C.PinkSoft, Thickness = 1.5, Transparency = 0.45, Parent = img })
	label({
		Name = "Initial",
		Size = UDim2.fromScale(1, 1),
		FontFace = Theme.Font.Title,
		TextSize = math.floor(size * 0.5),
		TextColor3 = C.PinkSoft,
		TextXAlignment = Enum.TextXAlignment.Center,
		Text = "?",
		Parent = img,
	})
	return img
end

local function build()
	for _, c in gui:GetChildren() do
		if not c:IsA("UIScale") then
			c:Destroy()
		end
	end
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 5
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

	local root = U.New("Frame", { Name = "Root", BackgroundTransparency = 1, Size = UDim2.fromScale(1, 1), Parent = gui })
	R.root = root

	-- expanded panel (left edge, below the Roblox menu corner; the bottom-left stays free for the shop's offer card)
	local panel = U.New("Frame", {
		Name = "Panel",
		AnchorPoint = Vector2.new(0, 0),
		Position = UDim2.new(0, 16, 0, TOP),
		Size = UDim2.fromOffset(PANEL_W, 300),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0.12,
		ClipsDescendants = true,
		Parent = root,
	}, { U.Corner(Theme.Corner) })
	U.New("UIStroke", { Color = C.Pink, Thickness = 1.5, Transparency = 0.55, Parent = panel })
	U.New("UIGradient", {
		Rotation = 90,
		Color = ColorSequence.new(Color3.new(1, 1, 1), Color3.fromRGB(205, 190, 200)),
		Parent = panel,
	})
	R.panel = panel

	local header = U.New("Frame", { Name = "Header", BackgroundTransparency = 1, Size = UDim2.new(1, 0, 0, 52), Parent = panel })
	label({
		Name = "Title",
		Position = UDim2.new(0, 16, 0, 0),
		Size = UDim2.new(1, -150, 1, 0),
		FontFace = Theme.Font.Title,
		TextSize = 22,
		Text = HOST .. "'s Bar",
		Parent = header,
	})
	R.count = label({
		Name = "Count",
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -62, 0.5, 0),
		Size = UDim2.fromOffset(90, 20),
		FontFace = Theme.Font.Body,
		TextSize = 14,
		TextColor3 = C.Muted,
		TextXAlignment = Enum.TextXAlignment.Right,
		Parent = header,
	})
	R.collapse = button({
		Name = "Collapse",
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -8, 0.5, 0),
		Size = UDim2.fromOffset(44, 44),
		Color = C.Plum,
		Text = "–",
		TextSize = 26,
		Parent = header,
	})
	U.New("Frame", {
		Name = "Rule",
		Position = UDim2.new(0, 14, 1, -1),
		Size = UDim2.new(1, -28, 0, 1),
		BackgroundColor3 = C.Pink,
		BackgroundTransparency = 0.7,
		Parent = header,
	})

	R.playing = U.New("Frame", {
		Name = "Playing",
		Position = UDim2.new(0, 10, 0, 58),
		Size = UDim2.new(1, -20, 0, 0),
		BackgroundTransparency = 1,
		Parent = panel,
	}, { U.New("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }) })

	R.lineCaption = label({
		Name = "LineCaption",
		Position = UDim2.new(0, 16, 0, 0),
		Size = UDim2.new(1, -32, 0, 20),
		FontFace = Theme.Font.Bold,
		TextSize = 12,
		TextColor3 = C.Muted,
		Text = "IN LINE",
		Parent = panel,
	})

	R.list = U.New("ScrollingFrame", {
		Name = "List",
		Position = UDim2.new(0, 10, 0, 0),
		Size = UDim2.new(1, -20, 0, 100),
		BackgroundTransparency = 1,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		ScrollBarThickness = 4,
		ScrollBarImageColor3 = C.Pink,
		ScrollBarImageTransparency = 0.3,
		Parent = panel,
	}, { U.New("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }) })

	R.empty = label({
		Name = "Empty",
		Position = UDim2.new(0, 16, 0, 0),
		Size = UDim2.new(1, -32, 0, 36),
		FontFace = Theme.Font.Body,
		TextSize = 15,
		TextColor3 = C.Muted,
		TextWrapped = true,
		Text = "Nobody in line. Jump in!",
		Parent = panel,
	})

	local footer = U.New("Frame", {
		Name = "Footer",
		AnchorPoint = Vector2.new(0, 1),
		Position = UDim2.new(0, 10, 1, -10),
		Size = UDim2.new(1, -20, 0, 150),
		BackgroundTransparency = 1,
		Parent = panel,
	})
	R.footer = footer
	R.eta = label({
		Name = "Eta",
		Size = UDim2.new(1, 0, 0, 22),
		FontFace = Theme.Font.Bold,
		TextSize = 15,
		TextColor3 = C.PinkSoft,
		TextXAlignment = Enum.TextXAlignment.Center,
		Parent = footer,
	})
	R.joinLeave = button({ Name = "JoinLeave", Size = UDim2.new(1, 0, 0, 56), Text = "Join the line", TextSize = 22, Parent = footer })
	-- Become Rosie (499 R$ developer product, or "Use now" for a saved one); state from BecomeRosieUIController
	R.rosie = button({
		Name = "BecomeRosie",
		Size = UDim2.new(1, 0, 0, 56),
		Color = C.Plum,
		Font = Theme.Font.Title,
		Text = "Become " .. HOST,
		TextSize = 19,
		Parent = footer,
	})
	U.New("UIStroke", { Color = C.Pink, Thickness = 1.5, Transparency = 0.25, ApplyStrokeMode = Enum.ApplyStrokeMode.Border, Parent = R.rosie })
	R.rosie.Visible = false
	R.buyRow = U.New("Frame", { Name = "BuyRow", Size = UDim2.new(1, 0, 0, 56), BackgroundTransparency = 1, Parent = footer })
	R.boost = button({
		Name = "Boost",
		Size = UDim2.new(0.5, -4, 1, 0),
		Color = C.Rose,
		Font = Theme.Font.Bold,
		TextSize = 15,
		Parent = R.buyRow,
	})
	R.front = button({
		Name = "Front",
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.new(1, 0, 0, 0),
		Size = UDim2.new(0.5, -4, 1, 0),
		Color = C.Pink,
		Font = Theme.Font.Bold,
		TextSize = 15,
		Parent = R.buyRow,
	})
	for _, b in { R.boost, R.front } do
		U.New("UIPadding", { PaddingLeft = UDim.new(0, 6), PaddingRight = UDim.new(0, 6), Parent = b })
	end

	-- collapsed pill
	local pill = button({
		Name = "Pill",
		AnchorPoint = Vector2.new(0, 0),
		Position = UDim2.new(0, 16, 0, TOP),
		Size = UDim2.fromOffset(0, 56),
		Color = C.Ink,
		Font = Theme.Font.Title,
		TextSize = 19,
		Text = "",
		Parent = root,
	})
	pill.AutomaticSize = Enum.AutomaticSize.X
	pill.BackgroundTransparency = 0.12
	pill.TextWrapped = false
	U.New("UIPadding", { PaddingLeft = UDim.new(0, 18), PaddingRight = UDim.new(0, 18), Parent = pill })
	U.New("UIStroke", { Color = C.Pink, Thickness = 1.5, Transparency = 0.45, ApplyStrokeMode = Enum.ApplyStrokeMode.Border, Parent = pill })
	pill.Visible = false
	R.pill = pill

	-- "You're up!" call card, in its own gui above every lobby layer
	callGui = U.PlayerGui():FindFirstChild("QueueCallGui") :: ScreenGui
	if callGui then
		callGui:Destroy()
	end
	callGui = U.New("ScreenGui", {
		Name = "QueueCallGui",
		ResetOnSpawn = false,
		DisplayOrder = 30,
		IgnoreGuiInset = true,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		Enabled = false,
		Parent = U.PlayerGui(),
	})
	local scrim = U.New("Frame", {
		Name = "Scrim",
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0.35,
		Parent = callGui,
	})
	local card = U.New("Frame", {
		Name = "Card",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(460, 270),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0.05,
		Parent = scrim,
	}, { U.Corner(UDim.new(0, 22)) })
	U.New("UIStroke", { Color = C.Pink, Thickness = 2.5, Transparency = 0.15, Parent = card })
	U.New("UIGradient", {
		Rotation = 90,
		Color = ColorSequence.new(C.Plum, C.Ink),
		Parent = card,
	})
	R.callScale = U.New("UIScale", { Parent = card })
	label({
		Name = "Title",
		Position = UDim2.new(0, 0, 0, 22),
		Size = UDim2.new(1, 0, 0, 60),
		FontFace = Theme.Font.Title,
		TextSize = 54,
		TextColor3 = C.Pink,
		TextXAlignment = Enum.TextXAlignment.Center,
		Text = "You're up!",
		Parent = card,
	})
	R.callSub = label({
		Name = "Sub",
		Position = UDim2.new(0, 20, 0, 86),
		Size = UDim2.new(1, -40, 0, 26),
		FontFace = Theme.Font.Body,
		TextSize = 19,
		TextXAlignment = Enum.TextXAlignment.Center,
		Text = "Taking your seat at " .. HOST .. "'s bar…",
		Parent = card,
	})
	local ring = U.New("Frame", {
		Name = "Ring",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 126),
		Size = UDim2.fromOffset(110, 110),
		BackgroundColor3 = C.Pink,
		BackgroundTransparency = 0.82,
		Parent = card,
	}, { U.Corner(UDim.new(1, 0)) })
	U.New("UIStroke", { Color = C.Pink, Thickness = 3, Transparency = 0.1, Parent = ring })
	R.callNum = label({
		Name = "Count",
		Size = UDim2.fromScale(1, 1),
		FontFace = Theme.Font.Title,
		TextSize = 64,
		TextXAlignment = Enum.TextXAlignment.Center,
		Text = "5",
		Parent = ring,
	})
	R.callNumScale = U.New("UIScale", { Parent = R.callNum })

	Kit.Register(gui)
	Kit.Register(callGui)
end

--------------------------------------------------------------------------- render
local function product(key: string): (any, number?)
	local p = Config.Products and (Config.Products :: any)[key]
	local id = p and tonumber(p.id) or 0
	if id and id > 0 and not Config.IsPlaceholderId(id) then
		return p, id
	end
	return p, nil
end

local function availHeight(): number
	return Kit.Viewport(gui).Y / math.max(Kit.Scale(gui), 0.01)
end

local function clearRows(frame: Instance)
	for _, c in frame:GetChildren() do
		if c:IsA("GuiObject") then
			c:Destroy()
		end
	end
end

local function playingRow(i: number, p: any)
	local row = U.New("Frame", {
		Name = "Playing" .. i,
		LayoutOrder = i,
		Size = UDim2.new(1, 0, 0, PLAY_H - 4),
		BackgroundColor3 = C.Rose,
		BackgroundTransparency = 0.55,
		Parent = R.playing,
	}, { U.Corner(UDim.new(0, 12)) })
	local img = headshot(row, 38, 7)
	setHeadshot(img, p.userId, p.displayName)
	local vsName = hostLabel(p.hostName)
	label({
		Name = "Name",
		Position = UDim2.new(0, 54, 0, 5),
		Size = UDim2.new(1, -124, 0, 22),
		TextSize = 16,
		Text = tostring(p.displayName or "Player"),
		Parent = row,
	})
	local rnd, max = tonumber(p.round), tonumber(p.maxRounds)
	label({
		Name = "Round",
		Position = UDim2.new(0, 54, 0, 27),
		Size = UDim2.new(1, -124, 0, 18),
		FontFace = Theme.Font.Body,
		TextSize = 13,
		TextColor3 = C.PinkSoft,
		Text = p.idleHost and "Behind the bar · waiting for a challenger"
			or (rnd and rnd > 0) and (max and string.format("Round %d/%d vs %s", rnd, max, vsName) or string.format("Round %d vs %s", rnd, vsName))
			or ("Sitting down with " .. vsName),
		Parent = row,
	})
	local live = U.New("Frame", {
		Name = "Live",
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -8, 0.5, 0),
		Size = UDim2.fromOffset(56, 24),
		BackgroundColor3 = C.Pink,
		Parent = row,
	}, { U.Corner(UDim.new(1, 0)) })
	label({
		Size = UDim2.fromScale(1, 1),
		TextSize = 12,
		TextXAlignment = Enum.TextXAlignment.Center,
		Text = p.idleHost and "HOST" or "LIVE",
		Parent = live,
	})
end

-- Bars whose human Rosie has no match running get an idle "Rosie (Name)" row under Now playing.
local function idleHosts(st: any): { any }
	local out = {}
	if type(st.hosts) ~= "table" then return out end
	local busyBars = {}
	for _, p in st.playing do
		if type(p) == "table" and p.barId ~= nil then busyBars[p.barId] = true end
	end
	for barId, h in st.hosts do
		if type(h) == "table" and not busyBars[barId] then
			table.insert(out, { barId = barId, userId = tonumber(h.userId), displayName = hostLabel(h.displayName), idleHost = true })
		end
	end
	table.sort(out, function(a, b) return tostring(a.barId) < tostring(b.barId) end)
	return out
end

local function entryRow(i: number, e: any, mine: boolean)
	local row = U.New("Frame", {
		Name = "Entry" .. i,
		LayoutOrder = i,
		Size = UDim2.new(1, -6, 0, ROW_H - 4),
		BackgroundColor3 = mine and C.Pink or C.Plum,
		BackgroundTransparency = mine and 0.55 or 0.35,
		Parent = R.list,
	}, { U.Corner(UDim.new(0, 12)) })
	if mine then
		U.New("UIStroke", { Color = C.PinkSoft, Thickness = 1.5, Transparency = 0.1, Parent = row })
	end
	label({
		Name = "Pos",
		Position = UDim2.new(0, 4, 0, 0),
		Size = UDim2.new(0, 28, 1, 0),
		FontFace = Theme.Font.Title,
		TextSize = 18,
		TextColor3 = mine and C.White or C.PinkSoft,
		TextXAlignment = Enum.TextXAlignment.Center,
		TextTruncate = Enum.TextTruncate.None,
		Text = tostring(i),
		Parent = row,
	})
	local img = headshot(row, 34, 34)
	setHeadshot(img, e.userId, e.displayName)
	local hasBadge = e.front == true or e.boosted == true
	label({
		Name = "Name",
		Position = UDim2.new(0, 76, 0, 4),
		Size = UDim2.new(1, hasBadge and -116 or -84, 0, 21),
		TextSize = 16,
		Text = tostring(e.displayName or "Player") .. (mine and " (you)" or ""),
		Parent = row,
	})
	local lv = tonumber(e.level)
	label({
		Name = "Level",
		Position = UDim2.new(0, 76, 0, 25),
		Size = UDim2.new(1, -116, 0, 16),
		FontFace = Theme.Font.Body,
		TextSize = 13,
		TextColor3 = mine and C.White or C.Muted,
		Text = lv and string.format("Lv %d", lv) or "",
		Parent = row,
	})
	if hasBadge then
		local b = U.New("Frame", {
			Name = "Badge",
			AnchorPoint = Vector2.new(1, 0.5),
			Position = UDim2.new(1, -8, 0.5, 0),
			Size = UDim2.fromOffset(30, 30),
			BackgroundColor3 = e.front and C.Pink or C.Rose,
			Parent = row,
		}, { U.Corner(UDim.new(1, 0)) })
		U.New("UIStroke", { Color = C.PinkSoft, Thickness = 1, Transparency = 0.4, Parent = b })
		label({
			Size = UDim2.fromScale(1, 1),
			TextSize = 16,
			TextXAlignment = Enum.TextXAlignment.Center,
			TextTruncate = Enum.TextTruncate.None,
			Text = e.front and "👑" or "⚡",
			Parent = b,
		})
	end
end

local lastPos = 0
local function render()
	if not ready then
		return
	end
	local st = QueueUIController.GetState()
	local entries, playing = st.entries, st.playing
	local pos = QueueUIController.MyPosition()
	if (pos > 0) ~= (lastPos > 0) then
		userCollapsed = nil -- joining / leaving resets the manual toggle
	end
	lastPos = pos
	local idle = idleHosts(st)
	-- Always reachable in the lobby (at least the collapsed pill): the panel holds Join + Become Rosie.
	local show = not seated()
	gui.Enabled = show
	if userCollapsed ~= nil then
		collapsed = userCollapsed
	else
		collapsed = pos == 0 -- declutter: only expanded by default while you're in line
	end
	R.panel.Visible = show and not collapsed
	R.pill.Visible = show and collapsed
	R.pill.Text = string.format("💗 %s's queue: %d", HOST, #entries) .. (pos > 0 and string.format("  ·  you're #%d", pos) or "")
	if not show or collapsed then
		return
	end

	-- now playing
	clearRows(R.playing)
	local rowsShown = 0
	for i, p in playing do
		if type(p) == "table" then
			playingRow(i, p)
			rowsShown += 1
		end
	end
	for k, h in idle do
		playingRow(#playing + k, h)
		rowsShown += 1
	end
	local playingH = rowsShown > 0 and (rowsShown * PLAY_H) or 0
	R.playing.Size = UDim2.new(1, -20, 0, playingH)
	local y = 58 + playingH + (playingH > 0 and 4 or 0)
	R.lineCaption.Position = UDim2.new(0, 16, 0, y)
	R.lineCaption.Text = #entries > 0 and string.format("IN LINE  ·  %d", #entries) or "IN LINE"
	y += 22
	R.count.Text = #playing > 0 and string.format("%d playing", #playing) or ""

	-- footer
	local queued = pos > 0
	local fy = 0
	R.eta.Visible = queued
	if queued then
		R.eta.Text = QueueUIController.EtaText(pos)
		fy += 28
	end
	R.joinLeave.Position = UDim2.new(0, 0, 0, fy)
	fy += 56
	local rui = rosieUI()
	local rb = rui and type(rui.GetButtonState) == "function" and rui.GetButtonState() or nil
	R.rosie.Visible = rb ~= nil and rb.visible == true
	if R.rosie.Visible then
		R.rosie.Position = UDim2.new(0, 0, 0, fy + 8)
		R.rosie.Text = rb.longText or rb.text or ("Become " .. HOST)
		setEnabled(R.rosie, rb.enabled == true)
		fy += 64
	end
	R.buyRow.Visible = queued
	if queued then
		R.buyRow.Position = UDim2.new(0, 0, 0, fy + 8)
		fy += 64
	end
	R.footer.Size = UDim2.new(1, -20, 0, fy)
	if busy then
		R.joinLeave.Text = "..."
	else
		R.joinLeave.Text = queued and "Leave line" or "Join the line"
	end
	R.joinLeave.BackgroundColor3 = queued and C.Plum or C.Pink

	local me = myEntry()
	local aheadOpen = 0
	for i = 1, pos - 1 do
		local e = entries[i]
		if type(e) == "table" and e.front ~= true then
			aheadOpen += 1
		end
	end
	local boostP, boostId = product("QueueBoost")
	local frontP, frontId = product("QueueFront")
	local spots = (boostP and tonumber(boostP.spots)) or 3
	local bPrice = (boostP and tonumber(boostP.price)) or 25
	local fPrice = (frontP and tonumber(frontP.price)) or 75
	R.boost.Text = boostId and string.format("Move up %d\n%s %d", spots, Kit.ROBUX, bPrice) or string.format("Move up %d\nComing soon", spots)
	R.front.Text = frontId and string.format("Jump to front\n%s %d", Kit.ROBUX, fPrice) or "Jump to front\nComing soon"
	local frontNow = type(me) == "table" and me.front == true
	setEnabled(R.boost, boostId ~= nil and queued and aheadOpen > 0 and not frontNow)
	setEnabled(R.front, frontId ~= nil and queued and aheadOpen > 0 and not frontNow)

	-- the line
	clearRows(R.list)
	local maxH = math.clamp(availHeight() - TOP - BOTTOM_FREE, 250, 640)
	local listH
	if #entries == 0 then
		R.list.Visible = false
		R.empty.Visible = true
		R.empty.Position = UDim2.new(0, 16, 0, y)
		listH = 36
	else
		R.list.Visible = true
		R.empty.Visible = false
		for i, e in entries do
			if type(e) == "table" then
				entryRow(i, e, e.userId == player.UserId)
			end
		end
		local need = #entries * ROW_H
		listH = math.max(math.min(need, maxH - y - fy - 30), ROW_H)
		R.list.Position = UDim2.new(0, 10, 0, y)
		R.list.Size = UDim2.new(1, -14, 0, listH)
		if pos > 0 then
			R.list.CanvasPosition = Vector2.new(0, math.max(0, (pos - 1) * ROW_H - listH / 2 + ROW_H / 2))
		end
	end
	local panelH = y + listH + 12 + fy + 10
	R.panel.Size = UDim2.fromOffset(PANEL_W, panelH)
	-- small screens: if the shop's bottom-left offer card is up and we'd overlap it, start as the pill instead
	if userCollapsed == nil then
		local shopGui = U.PlayerGui():FindFirstChild("ShopGui")
		local offer = shopGui and shopGui:FindFirstChild("StarterOffer", true)
		if offer and offer:IsA("GuiObject") and offer.Visible and shopGui.Enabled then
			local sc = shopGui:FindFirstChild("AutoScale") :: UIScale?
			local offerTop = availHeight() - (offer.AbsoluteSize.Y / ((sc and sc.Scale > 0) and sc.Scale or 1)) - 24
			if TOP + panelH > offerTop then
				R.panel.Visible = false
				R.pill.Visible = true
			end
		end
	end
end

local function onChanged()
	render()
	changed:Fire(QueueUIController.GetState())
end

local function applyReal(state: any)
	realState = sanitize(state)
	onChanged()
end

function QueueUIController.Expand()
	userCollapsed = false
	render()
end

function QueueUIController.Collapse()
	userCollapsed = true
	render()
end

--------------------------------------------------------------------------- actions
function QueueUIController.Join(): (boolean, string?)
	if busy then
		return false, "Busy"
	end
	busy = true
	render()
	local rq = remote("RosieQueue")
	local res
	if rq then
		res = U.Invoke(rq :: RemoteFunction, "Join")
	else
		res = U.Invoke(remote("JoinQueue"), "Solo") -- before the queue server exists: today's private bar
	end
	busy = false
	if res.ok and rq and type(res.data) == "table" then
		realState = sanitize(res.data)
	end
	if res.ok then
		userCollapsed = nil
	end
	onChanged()
	return res.ok == true, res.err
end

function QueueUIController.Leave(): (boolean, string?)
	if busy then
		return false, "Busy"
	end
	local rq = remote("RosieQueue")
	if not rq then
		return false, "NotQueued"
	end
	busy = true
	render()
	local res = U.Invoke(rq :: RemoteFunction, "Leave")
	busy = false
	if res.ok and type(res.data) == "table" then
		realState = sanitize(res.data)
	end
	onChanged()
	return res.ok == true, res.err
end

local function prompt(key: string)
	local _, id = product(key)
	if not id then
		lobbyToast("Coming soon!", "Info")
		return
	end
	U.Sfx("Click")
	pcall(MarketplaceService.PromptProductPurchase, MarketplaceService, player, id)
end

--------------------------------------------------------------------------- "You're up!"
local function hideCall(tok: number)
	if tok == callToken and callGui then
		callGui.Enabled = false
	end
end

local function showCall(_barId: any, seatsAt: any)
	if not ready then
		return
	end
	callToken += 1
	local tok = callToken
	local lobby = U.Controller("LobbyUIController")
	U.CallFirst(lobby, { "CloseSheets" })
	U.CallFirst(lobby, { "CloseSettings" })
	local shop = U.Controller("ShopController")
	if shop and type(shop.IsOpen) == "function" and shop.IsOpen() then
		U.CallFirst(shop, { "Close" })
	end
	local secs = 5
	if type(seatsAt) == "number" then
		if seatsAt > 1e6 then
			secs = seatsAt - Workspace:GetServerTimeNow()
		else
			secs = seatsAt
		end
	end
	secs = math.clamp(secs, 0, 15)
	local endAt = os.clock() + secs
	R.callSub.Text = "Taking your seat at " .. HOST .. "'s bar…"
	R.callNum.Text = tostring(math.ceil(secs))
	callGui.Enabled = true
	R.callScale.Scale = Kit.ReducedMotion() and 1 or 0.6
	Kit.Tween(R.callScale, 0.35, { Scale = 1 }, Enum.EasingStyle.Back)
	U.Sfx("Chime", 1.15)
	task.spawn(function()
		local shown = math.ceil(secs)
		while tok == callToken do
			local remain = math.ceil(endAt - os.clock())
			if remain <= 0 then
				break
			end
			if remain ~= shown then
				shown = remain
				R.callNum.Text = tostring(remain)
				U.Sfx("Click")
				if not Kit.ReducedMotion() then
					R.callNumScale.Scale = 1.35
					Kit.Tween(R.callNumScale, 0.3, { Scale = 1 }, Enum.EasingStyle.Back)
				end
			end
			task.wait(0.1)
		end
		if tok ~= callToken then
			return
		end
		R.callNum.Text = "♥"
		R.callSub.Text = HOST .. " is pouring your first round…"
		local t0 = os.clock()
		while tok == callToken and not seated() and os.clock() - t0 < 4 do
			task.wait(0.1)
		end
		task.wait(seated() and 0.4 or 0)
		hideCall(tok)
	end)
end

--------------------------------------------------------------------------- lifecycle
local connected = { state = false, call = false, get = false }
local function tryConnect(): boolean
	local st = remote("RosieQueueState")
	if st and not connected.state and st:IsA("RemoteEvent") then
		connected.state = true
		st.OnClientEvent:Connect(applyReal)
	end
	local call = remote("RosieQueueCall")
	if call and not connected.call and call:IsA("RemoteEvent") then
		connected.call = true
		call.OnClientEvent:Connect(showCall)
	end
	local rq = remote("RosieQueue")
	if rq and not connected.get and rq:IsA("RemoteFunction") then
		connected.get = true
		task.spawn(function()
			local res = U.Invoke(rq :: RemoteFunction, "Get")
			if res.ok and type(res.data) == "table" then
				applyReal(res.data)
			end
		end)
	end
	return connected.state and connected.call and connected.get
end

local function applyDebugState()
	local raw = player:GetAttribute("DebugQueueState")
	if type(raw) ~= "string" or raw == "" then
		fakeState = nil
	else
		local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
		fakeState = ok and sanitize(decoded) or nil
	end
	onChanged()
end

function QueueUIController.Start()
	task.spawn(function()
		local g = U.PlayerGui():WaitForChild("QueueGui", 10) :: ScreenGui?
		if not g then
			g = U.New("ScreenGui", { Name = "QueueGui", ResetOnSpawn = false, Parent = U.PlayerGui() })
		end
		gui = g :: ScreenGui
		build()
		ready = true

		R.collapse.Activated:Connect(function()
			U.Sfx("Click")
			QueueUIController.Collapse()
		end)
		R.pill.Activated:Connect(function()
			U.Sfx("Click")
			QueueUIController.Expand()
		end)
		R.joinLeave.Activated:Connect(function()
			if busy then
				return
			end
			U.Sfx("Click")
			if QueueUIController.MyPosition() > 0 then
				local ok, err = QueueUIController.Leave()
				if not ok then
					lobbyToast(errText(err, "Couldn't leave the line."), "Error")
				end
			else
				local ok, err = QueueUIController.Join()
				if not ok then
					lobbyToast(errText(err, "Couldn't join the line."), "Error")
				end
			end
		end)
		R.boost.Activated:Connect(function()
			if R.boost.Active then
				prompt("QueueBoost")
			end
		end)
		R.front.Activated:Connect(function()
			if R.front.Active then
				prompt("QueueFront")
			end
		end)
		R.rosie.Activated:Connect(function()
			local rui = rosieUI()
			if R.rosie.Active and rui and type(rui.Trigger) == "function" then
				U.Sfx("Click")
				task.spawn(rui.Trigger)
			end
		end)
		task.spawn(function()
			local rui = rosieUI()
			if rui and rui.Changed then
				rui.Changed:Connect(function()
					task.defer(render)
				end)
			end
		end)

		player:GetAttributeChangedSignal("TableId"):Connect(function()
			render()
			if seated() and callGui and callGui.Enabled then
				local tok = callToken
				task.delay(0.4, hideCall, tok)
			end
		end)
		player:GetAttributeChangedSignal("QueuePos"):Connect(onChanged)
		player:GetAttributeChangedSignal("DebugQueueState"):Connect(applyDebugState)
		player:GetAttributeChangedSignal("DebugQueueCall"):Connect(function()
			local n = player:GetAttribute("DebugQueueCall")
			if type(n) == "number" and n > 0 then
				showCall("Debug", n)
			end
		end)
		gui:GetPropertyChangedSignal("AbsoluteSize"):Connect(render)
		player:GetAttributeChangedSignal("DebugViewport"):Connect(function()
			task.defer(render)
		end)
		local autoScale = gui:FindFirstChild("AutoScale")
		if autoScale then
			autoScale:GetPropertyChangedSignal("Scale"):Connect(render)
		end
		-- re-check the overlap rule when the shop's offer card appears / goes away
		task.spawn(function()
			local shopGui = U.PlayerGui():WaitForChild("ShopGui", 20)
			local sroot = shopGui and shopGui:WaitForChild("Root", 10)
			local offer = sroot and sroot:WaitForChild("StarterOffer", 30)
			if offer and offer:IsA("GuiObject") then
				offer:GetPropertyChangedSignal("Visible"):Connect(render)
				render()
			end
		end)
		applyDebugState()

		local i = 0
		while not tryConnect() do
			i += 1
			task.wait(i < 60 and 1 or 5)
		end
	end)
end

return QueueUIController
