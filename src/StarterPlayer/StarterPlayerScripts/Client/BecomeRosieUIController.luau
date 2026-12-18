-- BecomeRosieUIController (Client, Coder U). "Become Rosie" (499 R$ developer product) on the client:
--   * global announcement banner: big top-centre card "<Name> became Rosie!" (RosieAnnounce, every server),
--     FIFO, ~Config.HumanRosie.BANNER_SECONDS each, at most 4 waiting (extras -> "+N more"), non-interactive,
--     also shown while seated; self variant "You are Rosie!". ReducedMotion = fade only.
--   * the human Rosie's HUD: "Stop being Rosie" button (top-left, replaces the table leave x) + confirm dialog,
--     chip "Waiting for a challenger · N in line" while no challenger sits at her bar, Reset button disabled.
--   * lobby chip while a purchase is arming ("Rosie is finishing a match...").
--   * Become Rosie state + actions for the Shop card (ShopController) and the queue panel (QueueUIController).
-- Server contract (SPEC_BECOME_ROSIE section 5): RemoteFunction BecomeRosie("Get"|"Prompt"|"Activate"|"Stop", confirm?)
--   -> Result{data={isRosie, state="Idle"|"Waiting"|"Active", barId?, pending, waitSeconds?}};
--   RemoteEvent RosieAnnounce({userId, displayName}) to all; RemoteEvent RosieStatus({state, barId?, reason?, waitSeconds?}).
--   Player attributes IsHostRosie, HostWaiting, RosiePending. Remotes are looked up by name (polled), so this module
--   works before the server side exists. The purchase prompt is shown by the server ("Prompt"); if the server answers
--   data.clientPrompt = true the client prompts Config.Products.BecomeRosie itself.
-- PUBLIC API
--   BecomeRosieUIController.GetButtonState() -> { visible, shopVisible, enabled, owned, text, longText, desc, why, action }
--   BecomeRosieUIController.Trigger()            run the current action (Prompt / Activate); yields
--   BecomeRosieUIController.Changed               signal, fires on any state change
--   BecomeRosieUIController.ShowBanner(name, isSelf?)  queue a banner locally (testing)
--   BecomeRosieUIController.OpenStopConfirm()
-- Debug (playtest): LocalPlayer attribute DebugRosieAnnounce = "<name>" shows a banner ("!self" = self variant).
local GuiService = game:GetService("GuiService")
local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local StarterGui = game:GetService("StarterGui")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Theme = require(Shared:WaitForChild("Theme"))
local U = require(script.Parent:WaitForChild("TableUIController"):WaitForChild("UIUtil"))
local Kit = require(script.Parent:WaitForChild("LobbyUIController"):WaitForChild("LobbyKit"))

local C = Theme.Color
local HOST = tostring(Theme.HOST_NAME or "Rosie")
local ROBUX = Kit.ROBUX
local DEFAULT_PRODUCT_ID = 3747649366
local DEFAULT_PRICE = 499
local MAX_QUEUED = 4

local player = Players.LocalPlayer

local M = {}
local changed = Instance.new("BindableEvent")
M.Changed = changed.Event

local data = { state = "Idle", pending = 0, barId = nil :: any, waitUntil = nil :: number? }
local busy = false
local gui: ScreenGui? = nil
local R: { [string]: any } = {}
local ready = false
local remotes: { [string]: Instance } = {}

--------------------------------------------------------------------------- config / state
local function hr(): { [string]: any }
	local h = (Config :: any).HumanRosie
	return type(h) == "table" and h or {}
end

local function product(): (number, number)
	local p = Config.Products and (Config.Products :: any).BecomeRosie
	local id = type(p) == "table" and tonumber(p.id) or nil
	local price = type(p) == "table" and tonumber(p.price) or nil
	return id or DEFAULT_PRODUCT_ID, price or DEFAULT_PRICE
end

local function isRosie(): boolean
	return player:GetAttribute("IsHostRosie") == true
end

local function waiting(): boolean
	if isRosie() then
		return false
	end
	return player:GetAttribute("HostWaiting") == true or data.state == "Waiting"
end

local function pending(): number
	local a = player:GetAttribute("RosiePending")
	if type(a) == "number" then
		return math.max(0, math.floor(a))
	end
	return math.max(0, math.floor(tonumber(data.pending) or 0))
end

local function seated(): boolean
	local tid = player:GetAttribute("TableId")
	return type(tid) == "string" and tid ~= ""
end

local function alive(): boolean
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	return hum ~= nil and hum.Health > 0
end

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

local function toast(text: string, kind: string?)
	-- the shop sheet covers the lobby / HUD toasts: speak through the shop while it is open
	local shop = U.Controller("ShopController")
	if shop and type(shop.IsOpen) == "function" and shop.IsOpen() and type(shop.ShowToast) == "function" then
		shop.ShowToast(text, kind)
		return
	end
	if not seated() then
		local lobby = U.Controller("LobbyUIController")
		if U.CallFirst(lobby, { "Toast" }, text, kind) then
			return
		end
	end
	U.Toast(text, kind)
end

local ERRORS = {
	YouAreRosie = "You're already " .. HOST .. "!",
	AlreadyRosie = "You're already " .. HOST .. "!",
	AlreadyActive = "You're already " .. HOST .. "!",
	Arming = HOST .. " is finishing a match. You're next!",
	Waiting = HOST .. " is finishing a match. You're next!",
	InMatch = "Leave your table first.",
	NotInLobby = "Only from the lobby. Leave your table first.",
	Seated = "Only from the lobby. Leave your table first.",
	Dead = "Wait until you respawn.",
	NoCharacter = "Wait until you respawn.",
	NoBars = HOST .. "'s bar isn't open right now.",
	BarsClosed = HOST .. "'s bar isn't open right now.",
	Disabled = HOST .. "'s bar isn't open right now.",
	ComingSoon = "Become " .. HOST .. " is coming soon!",
	NoPending = "You don't have a Become " .. HOST .. " ready.",
	NotRosie = "You're not " .. HOST .. " right now.",
	NeedConfirm = "Please confirm first.",
	RateLimited = "Slow down a little!",
	NotLoaded = "Still loading your profile...",
	AlreadyWaiting = HOST .. " is finishing a match. You're next!",
	NotReady = "Wait until you respawn.",
	NoToken = "You don't have a Become " .. HOST .. " ready.",
	PromptFailed = "The shop is busy, try again.",
	Busy = "One moment, try again.",
}
local function errText(err: any): string
	return (type(err) == "string" and ERRORS[err]) or "Couldn't do that right now."
end

local refreshHud -- forward
local function fire()
	changed:Fire()
	if refreshHud then
		refreshHud()
	end
end

local function applyData(d: any)
	if type(d) ~= "table" then
		return
	end
	if type(d.state) == "string" then
		data.state = d.state
	end
	if tonumber(d.pending) then
		data.pending = tonumber(d.pending)
	end
	data.barId = d.barId
	if tonumber(d.waitSeconds) then
		data.waitUntil = os.clock() + math.max(0, tonumber(d.waitSeconds) :: number)
	elseif data.state ~= "Waiting" then
		data.waitUntil = nil
	end
end

--------------------------------------------------------------------------- button state (Shop card / queue panel)
function M.GetButtonState()
	local _, price = product()
	local st = {
		visible = true,
		shopVisible = true,
		enabled = false,
		owned = false,
		text = "",
		longText = nil :: string?,
		desc = nil :: string?,
		why = nil :: string?,
		action = nil :: string?,
	}
	if hr().ENABLED == false then
		st.visible, st.shopVisible = false, false
		return st
	end
	if isRosie() then
		st.visible = false
		st.owned = true
		st.text = "You're " .. HOST
		st.why = "You're already " .. HOST .. "!"
	elseif waiting() then
		st.text = "Starting..."
		st.longText = HOST .. " is finishing a match..."
		st.desc = HOST .. " is finishing a match. You take over right after it."
		st.why = st.desc
	elseif seated() then
		st.visible = false
		st.text = "Lobby only"
		st.why = "Only from the lobby. Leave your table first."
	elseif not alive() then
		st.visible = false
		st.text = "Respawning"
		st.why = "Wait until you respawn."
	elseif busy then
		st.text = "..."
		st.longText = "..."
	elseif pending() > 0 then
		st.enabled = true
		st.action = "Activate"
		st.text = "Use now"
		st.longText = "Become " .. HOST .. "  ·  Use now"
		st.desc = "Your Become " .. HOST .. " is ready. Take her place behind the bar now!"
	else
		st.enabled = true
		st.action = "Prompt"
		st.text = ("%s %d"):format(ROBUX, price)
		st.longText = ("Become %s  %s %d"):format(HOST, ROBUX, price)
	end
	return st
end

local function clientPrompt()
	local id = product()
	if Config.IsPlaceholderId and Config.IsPlaceholderId(id) then
		toast(ERRORS.ComingSoon, "Info")
		return
	end
	local ok, err = pcall(MarketplaceService.PromptProductPurchase, MarketplaceService, player, id)
	if not ok then
		warn("[BecomeRosieUIController] prompt failed: " .. tostring(err))
		toast("The shop is busy, try again", "Error")
	end
end

function M.Trigger()
	local st = M.GetButtonState()
	if busy then
		return
	end
	if not st.enabled or not st.action then
		if st.why then
			toast(st.why, "Info")
		end
		return
	end
	local rf = remote("BecomeRosie")
	if not rf or not rf:IsA("RemoteFunction") then
		toast(ERRORS.ComingSoon, "Info")
		return
	end
	busy = true
	fire()
	local res = U.Invoke(rf :: RemoteFunction, st.action)
	if res.ok then
		applyData(res.data)
		-- server-side prompt is the default; the server's own Notify messages cover activation
		if st.action == "Prompt" and type(res.data) == "table" and res.data.clientPrompt == true then
			clientPrompt()
		elseif st.action == "Activate" then
			-- feedback: the server's Notify (waiting) and the "You are Rosie!" banner (active)
			-- get the shop sheet out of the way so the player sees the bar / their new view
			local shop = U.Controller("ShopController")
			if shop and type(shop.IsOpen) == "function" and shop.IsOpen() then
				U.CallFirst(shop, { "Close" })
			end
		end
	else
		toast(errText(res.err), res.err == "ComingSoon" and "Info" or "Error")
	end
	-- the Robux prompt takes a moment to appear: don't let a second click queue another one
	task.delay(st.action == "Prompt" and 1.5 or 0.2, function()
		busy = false
		fire()
	end)
end

local function refreshFromServer()
	local rf = remote("BecomeRosie")
	if not rf or not rf:IsA("RemoteFunction") then
		return
	end
	task.spawn(function()
		local res = U.Invoke(rf :: RemoteFunction, "Get")
		if res.ok then
			applyData(res.data)
			fire()
		end
	end)
end

--------------------------------------------------------------------------- build
local scales: { UIScale } = {}
local function fit(obj: GuiObject): UIScale
	local s = Instance.new("UIScale")
	s.Name = "Fit"
	s.Parent = obj
	table.insert(scales, s)
	return s
end

local function currentScale(): number
	return Kit.Scale(gui)
end

local function label(props: { [string]: any }): TextLabel
	local base = {
		BackgroundTransparency = 1,
		FontFace = Theme.Font.Bold,
		TextColor3 = C.White,
		TextSize = 18,
		Text = "",
	}
	for k, v in props do
		base[k] = v
	end
	return U.New("TextLabel", base)
end

local function pill(props: { [string]: any }): TextButton
	return U.New("TextButton", {
		Name = props.Name,
		AnchorPoint = props.AnchorPoint or Vector2.zero,
		Position = props.Position or UDim2.new(),
		Size = props.Size,
		BackgroundColor3 = props.Color or C.Pink,
		Text = props.Text or "",
		FontFace = Theme.Font.Title,
		TextSize = props.TextSize or 20,
		TextColor3 = C.White,
		AutoButtonColor = true,
		ZIndex = props.ZIndex or 1,
		Parent = props.Parent,
	}, { U.Corner(UDim.new(1, 0)) })
end

local function build()
	local g = gui :: ScreenGui
	for _, c in g:GetChildren() do
		c:Destroy()
	end
	g.ResetOnSpawn = false
	g.DisplayOrder = 28
	g.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	g.Enabled = true

	-- banner ---------------------------------------------------------------
	local banner = U.New("Frame", {
		Name = "Banner",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0.19, 0),
		Size = UDim2.fromOffset(620, 118),
		BackgroundTransparency = 1,
		Active = false,
		Visible = false,
		Parent = g,
	})
	R.bannerFit = fit(banner)
	R.bannerSlide = U.New("Frame", {
		Name = "Slide",
		Size = UDim2.fromScale(1, 1),
		BackgroundTransparency = 1,
		Parent = banner,
	})
	R.glow = U.New("Frame", {
		Name = "Glow",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.new(1, 22, 1, 22),
		BackgroundColor3 = C.Pink,
		BackgroundTransparency = 0.7,
		Parent = R.bannerSlide,
	}, { U.Corner(UDim.new(0, 32)) })
	local card = U.New("CanvasGroup", {
		Name = "Card",
		Size = UDim2.fromScale(1, 1),
		BackgroundTransparency = 1,
		Parent = R.bannerSlide,
	}, { U.Corner(UDim.new(0, 24)) })
	-- background on its own frame: a UIGradient on the CanvasGroup itself would tint the text too
	local bg = U.New("Frame", {
		Name = "Bg",
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = C.White,
		BackgroundTransparency = 0.04,
		Parent = card,
	}, { U.Corner(UDim.new(0, 24)) })
	U.New("UIGradient", { Rotation = 90, Color = ColorSequence.new(C.Plum, C.Ink), Parent = bg })
	local edge = U.New("Frame", {
		Name = "Edge",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.new(1, -4, 1, -4),
		BackgroundTransparency = 1,
		Parent = card,
	}, { U.Corner(UDim.new(0, 22)) })
	U.New("UIStroke", { Color = C.Pink, Thickness = 2, Transparency = 0.1, Parent = edge })
	R.card = card
	label({
		Name = "Icon",
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.new(0, 18, 0.5, 0),
		Size = UDim2.fromOffset(70, 70),
		TextSize = 54,
		Text = "🎩",
		Parent = card,
	})
	R.bTitle = label({
		Name = "Title",
		Position = UDim2.new(0, 98, 0, 14),
		Size = UDim2.new(1, -118, 0, 52),
		FontFace = Theme.Font.Title,
		TextScaled = true,
		RichText = true,
		TextXAlignment = Enum.TextXAlignment.Left,
		Parent = card,
	})
	U.New("UITextSizeConstraint", { MaxTextSize = 44, MinTextSize = 18, Parent = R.bTitle })
	R.bSub = label({
		Name = "Sub",
		Position = UDim2.new(0, 98, 0, 70),
		Size = UDim2.new(1, -190, 0, 28),
		FontFace = Theme.Font.Body,
		TextSize = 21,
		TextColor3 = C.PinkSoft,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Parent = card,
	})
	R.bMore = label({
		Name = "More",
		AnchorPoint = Vector2.new(1, 1),
		Position = UDim2.new(1, -20, 1, -14),
		Size = UDim2.fromOffset(110, 22),
		FontFace = Theme.Font.Bold,
		TextSize = 15,
		TextColor3 = C.Muted,
		TextXAlignment = Enum.TextXAlignment.Right,
		Parent = card,
	})
	R.banner = banner

	-- chip (waiting for a challenger / arming) --------------------------------
	local chip = U.New("Frame", {
		Name = "Chip",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 10),
		Size = UDim2.fromOffset(0, 46),
		AutomaticSize = Enum.AutomaticSize.X,
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0.15,
		Visible = false,
		Parent = g,
	}, { U.Corner(UDim.new(1, 0)) })
	U.New("UIStroke", { Color = C.Pink, Thickness = 1.5, Transparency = 0.4, ApplyStrokeMode = Enum.ApplyStrokeMode.Border, Parent = chip })
	U.New("UIPadding", { PaddingLeft = UDim.new(0, 20), PaddingRight = UDim.new(0, 20), Parent = chip })
	R.chipText = label({
		Name = "Text",
		Size = UDim2.new(0, 0, 1, 0),
		AutomaticSize = Enum.AutomaticSize.X,
		FontFace = Theme.Font.Bold,
		TextSize = 18,
		Parent = chip,
	})
	R.chipFit = fit(chip)
	R.chip = chip

	-- Stop being Rosie (top-left, below the Roblox top bar; replaces the table's leave x) ----------
	R.stop = pill({
		Name = "StopBeingRosie",
		Position = UDim2.new(0, 14, 0, 10),
		Size = UDim2.fromOffset(230, 56),
		Color = C.Plum,
		Text = "Stop being " .. HOST,
		TextSize = 20,
		Parent = g,
	})
	U.New("UIStroke", { Color = C.Pink, Thickness = 1.5, Transparency = 0.3, ApplyStrokeMode = Enum.ApplyStrokeMode.Border, Parent = R.stop })
	R.stop.Visible = false
	R.stopFit = fit(R.stop)

	-- confirm dialog --------------------------------------------------------
	local scrim = U.New("TextButton", {
		Name = "ConfirmScrim",
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = Theme.Transparency.Scrim,
		AutoButtonColor = false,
		Text = "",
		Visible = false,
		ZIndex = 20,
		Parent = g,
	})
	local box = U.New("Frame", {
		Name = "Confirm",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(420, 236),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0.04,
		Active = true,
		ZIndex = 21,
		Parent = scrim,
	}, { U.Corner(UDim.new(0, 22)) })
	U.New("UIStroke", { Color = C.Pink, Thickness = 2, Transparency = 0.2, Parent = box })
	U.New("UIGradient", { Rotation = 90, Color = ColorSequence.new(C.Plum, C.Ink), Parent = box })
	R.confirmFit = fit(box)
	R.confirmOpen = U.New("UIScale", { Name = "OpenScale", Parent = box })
	label({
		Name = "Title",
		Position = UDim2.new(0, 0, 0, 20),
		Size = UDim2.new(1, 0, 0, 36),
		FontFace = Theme.Font.Title,
		TextSize = 30,
		Text = "Stop being " .. HOST .. "?",
		ZIndex = 22,
		Parent = box,
	})
	label({
		Name = "Body",
		Position = UDim2.new(0, 26, 0, 62),
		Size = UDim2.new(1, -52, 0, 70),
		FontFace = Theme.Font.Body,
		TextSize = 17,
		TextWrapped = true,
		TextColor3 = C.Muted,
		Text = "You get your own avatar back and " .. HOST .. " returns to the bar. This ends your Become " .. HOST .. ".",
		ZIndex = 22,
		Parent = box,
	})
	R.confirmYes = pill({
		Name = "Stop",
		AnchorPoint = Vector2.new(0, 1),
		Position = UDim2.new(0, 18, 1, -18),
		Size = UDim2.new(0.5, -26, 0, 58),
		Color = C.Rose,
		Text = "Stop",
		TextSize = 22,
		ZIndex = 22,
		Parent = box,
	})
	R.confirmNo = pill({
		Name = "Keep",
		AnchorPoint = Vector2.new(1, 1),
		Position = UDim2.new(1, -18, 1, -18),
		Size = UDim2.new(0.5, -26, 0, 58),
		Color = C.Pink,
		Text = "Keep playing",
		TextSize = 20,
		ZIndex = 22,
		Parent = box,
	})
	R.scrim = scrim
	R.box = box
end

local function applyScale()
	if not ready then
		return
	end
	local s = currentScale()
	for _, sc in scales do
		sc.Scale = s
	end
	-- the banner must fit narrow phones: shrink further when 620 design px would overflow
	local vp = Kit.Viewport(gui)
	local maxW = vp.X * 0.94
	if 620 * s > maxW then
		R.bannerFit.Scale = maxW / 620
	end
end

--------------------------------------------------------------------------- banner
local bannerQueue: { { title: string, sub: string } } = {}
local overflow = 0
local showingBanner = false
local lastByUser: { [number]: number } = {}

local function esc(s: string): string
	return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&apos;"))
end

local function cleanName(n: any): string?
	if type(n) ~= "string" then
		return nil
	end
	n = n:gsub("%c", "")
	if utf8.len(n) == nil then
		return nil
	end
	if utf8.len(n) > 40 then
		n = string.sub(n, 1, utf8.offset(n, 41) - 1)
	end
	n = n:match("^%s*(.-)%s*$") or n
	return n ~= "" and n or nil
end

local function pinkHex(): string
	return string.format("#%02X%02X%02X", math.floor(C.Pink.R * 255), math.floor(C.Pink.G * 255), math.floor(C.Pink.B * 255))
end

local function bannerSeconds(): number
	return math.clamp(tonumber(hr().BANNER_SECONDS) or 5, 2, 12)
end

local function showOne(item)
	R.bTitle.Text = item.title
	R.bSub.Text = item.sub
	local reduced = Kit.ReducedMotion()
	R.card.GroupTransparency = 1
	R.glow.BackgroundTransparency = 1
	R.bannerSlide.Position = reduced and UDim2.new() or UDim2.fromOffset(0, -30)
	R.banner.Visible = true
	U.Tween(R.card, 0.35, { GroupTransparency = 0 })
	U.Tween(R.glow, 0.5, { BackgroundTransparency = 0.7 })
	if not reduced then
		U.Tween(R.bannerSlide, 0.45, { Position = UDim2.new() }, Enum.EasingStyle.Back)
	end
	U.Sfx("Chime", 1.2)
	local t0 = os.clock()
	local hold = bannerSeconds() - 0.8
	while os.clock() - t0 < hold do
		local extra = overflow
		R.bMore.Text = extra > 0 and ("+%d more"):format(extra) or ""
		task.wait(0.1)
	end
	U.Tween(R.card, 0.4, { GroupTransparency = 1 })
	U.Tween(R.glow, 0.4, { BackgroundTransparency = 1 })
	task.wait(0.45)
	R.banner.Visible = false
end

local function runBanners()
	if showingBanner then
		return
	end
	showingBanner = true
	while ready and #bannerQueue > 0 do
		local item = table.remove(bannerQueue, 1)
		local ok, err = pcall(showOne, item)
		if not ok then
			warn("[BecomeRosieUIController] banner: " .. tostring(err))
			R.banner.Visible = false
		end
	end
	overflow = 0
	R.bMore.Text = ""
	showingBanner = false
end

function M.ShowBanner(name: string, isSelf: boolean?)
	if not ready then
		return
	end
	local item
	if isSelf then
		item = {
			title = ('You are <font color="%s">%s</font>!'):format(pinkHex(), HOST),
			sub = "Challengers are on their way. Good luck!",
		}
	else
		local n = cleanName(name) or "Someone"
		item = {
			title = ('<font color="%s">%s</font> became %s!'):format(pinkHex(), esc(n), HOST),
			sub = "Beat her at the bar!",
		}
	end
	if isSelf then
		-- your own banner jumps the line
		table.insert(bannerQueue, 1, item)
		if #bannerQueue > MAX_QUEUED then
			table.remove(bannerQueue)
			overflow += 1
		end
	elseif #bannerQueue >= MAX_QUEUED then
		overflow += 1
	else
		table.insert(bannerQueue, item)
	end
	task.spawn(runBanners)
end

local function onAnnounce(payload: any)
	if type(payload) ~= "table" then
		return
	end
	local uid = tonumber(payload.userId or payload.u)
	local name = cleanName(payload.displayName or payload.n)
	if not uid or not name then
		return
	end
	-- the same person twice within a few seconds (local + cross-server echo) shows once
	local last = lastByUser[uid]
	if last and os.clock() - last < 4 then
		return
	end
	lastByUser[uid] = os.clock()
	M.ShowBanner(name, uid == player.UserId)
end

--------------------------------------------------------------------------- Rosie HUD
local function queueCount(): number
	local Q = U.Controller("QueueUIController")
	if Q and type(Q.GetState) == "function" then
		local ok, st = pcall(Q.GetState)
		if ok and type(st) == "table" and type(st.entries) == "table" then
			return #st.entries
		end
	end
	return 0
end

local function hasChallenger(): boolean
	local T = U.Controller("TableUIController")
	local S = T and T.State
	if type(S) ~= "table" or type(S.seats) ~= "table" then
		return false
	end
	for _, s in S.seats do
		if type(s) == "table" and s.userId ~= player.UserId then
			return true
		end
	end
	return false
end

local resetLocked: boolean? = nil
local function setResetLocked(locked: boolean)
	if resetLocked == locked then
		return
	end
	resetLocked = locked
	task.spawn(function()
		for _ = 1, 20 do
			if resetLocked ~= locked then
				return
			end
			if pcall(StarterGui.SetCore, StarterGui, "ResetButtonCallback", not locked) then
				return
			end
			task.wait(0.5)
		end
	end)
end

local function closeConfirm()
	if not ready then
		return
	end
	R.scrim.Visible = false
	if GuiService.SelectedObject and GuiService.SelectedObject:IsDescendantOf(R.scrim) then
		GuiService.SelectedObject = nil
	end
end

function M.OpenStopConfirm()
	if not ready or not isRosie() then
		return
	end
	R.confirmYes.Text = "Stop"
	R.scrim.Visible = true
	R.confirmOpen.Scale = Kit.ReducedMotion() and 1 or 0.9
	U.Tween(R.confirmOpen, 0.2, { Scale = 1 }, Enum.EasingStyle.Back)
	if Kit.IsGamepad() then
		GuiService.SelectedObject = R.confirmNo
	end
end

local stopBusy = false
local function confirmStop()
	if stopBusy then
		return
	end
	local rf = remote("BecomeRosie")
	if not rf or not rf:IsA("RemoteFunction") then
		closeConfirm()
		toast("Couldn't do that right now.", "Error")
		return
	end
	stopBusy = true
	R.confirmYes.Text = "..."
	local res = U.Invoke(rf :: RemoteFunction, "Stop", true)
	stopBusy = false
	closeConfirm()
	if res.ok then
		applyData(res.data)
		fire()
	else
		toast(errText(res.err), "Error")
	end
end

local function fmtWait(): string
	if not data.waitUntil then
		return ""
	end
	local s = math.max(0, math.ceil(data.waitUntil - os.clock()))
	if s <= 0 then
		return ""
	end
	if s < 60 then
		return ("  ~%ds"):format(s)
	end
	return ("  ~%d min"):format(math.floor(s / 60 + 0.5))
end

function refreshHud()
	if not ready then
		return
	end
	local rosie = isRosie()
	setResetLocked(rosie)
	R.stop.Visible = rosie
	if not rosie and R.scrim.Visible then
		closeConfirm()
	end
	local chipText: string? = nil
	local underStrip = false
	if rosie then
		if not hasChallenger() then
			local n = queueCount()
			chipText = n > 0 and ("Waiting for a challenger  ·  %d in line"):format(n) or "Waiting for a challenger  ·  nobody in line yet"
			underStrip = true
		end
	elseif waiting() and not seated() then
		chipText = "🎩  " .. HOST .. " is finishing a match. You're next!" .. fmtWait()
	end
	R.chip.Visible = chipText ~= nil
	if chipText then
		R.chipText.Text = chipText
		-- while seated as Rosie the versus strip owns the very top: sit just below it
		R.chip.Position = UDim2.new(0.5, 0, 0, underStrip and math.floor(84 * currentScale()) or 10)
	end
end

local function onStatus(status: any)
	if type(status) ~= "table" then
		return
	end
	-- The server sends its own Notify text for every transition (waiting / active / each reset reason), so
	-- the status only drives state here: no second toast.
	applyData(status)
	if status.state == "Idle" then
		closeConfirm()
	end
	fire()
end

--------------------------------------------------------------------------- lifecycle
local connected = { announce = false, status = false, get = false }
local function tryConnect(): boolean
	local ann = remote("RosieAnnounce")
	if ann and not connected.announce and ann:IsA("RemoteEvent") then
		connected.announce = true
		ann.OnClientEvent:Connect(onAnnounce)
	end
	local st = remote("RosieStatus")
	if st and not connected.status and st:IsA("RemoteEvent") then
		connected.status = true
		st.OnClientEvent:Connect(onStatus)
	end
	local rf = remote("BecomeRosie")
	if rf and not connected.get and rf:IsA("RemoteFunction") then
		connected.get = true
		refreshFromServer()
	end
	return connected.announce and connected.status and connected.get
end

function M.Start()
	task.spawn(function()
		local pg = U.PlayerGui()
		local g = pg:WaitForChild("BecomeRosieGui", 10) :: ScreenGui?
		if not g then
			g = U.New("ScreenGui", { Name = "BecomeRosieGui", ResetOnSpawn = false, Parent = pg })
		end
		gui = g
		build()
		ready = true
		applyScale()
		;(gui :: ScreenGui):GetPropertyChangedSignal("AbsoluteSize"):Connect(applyScale)
		player:GetAttributeChangedSignal("DebugViewport"):Connect(applyScale)
		pcall(function()
			UserInputService:GetPropertyChangedSignal("PreferredInput"):Connect(applyScale)
		end)

		R.stop.Activated:Connect(function()
			U.Sfx("Click")
			M.OpenStopConfirm()
		end)
		R.confirmNo.Activated:Connect(function()
			U.Sfx("Click")
			closeConfirm()
		end)
		R.scrim.Activated:Connect(closeConfirm)
		R.confirmYes.Activated:Connect(function()
			U.Sfx("Click")
			task.spawn(confirmStop)
		end)
		UserInputService.InputBegan:Connect(function(input)
			if input.KeyCode == Enum.KeyCode.ButtonB and R.scrim.Visible then
				closeConfirm()
			end
		end)

		for _, a in { "IsHostRosie", "HostWaiting", "RosiePending", "TableId", "SeatIndex" } do
			player:GetAttributeChangedSignal(a):Connect(fire)
		end
		player:GetAttributeChangedSignal("IsHostRosie"):Connect(function()
			if not isRosie() then
				refreshFromServer()
			end
		end)
		player:GetAttributeChangedSignal("DebugRosieAnnounce"):Connect(function()
			local v = player:GetAttribute("DebugRosieAnnounce")
			if type(v) == "string" and v ~= "" then
				M.ShowBanner(v, v == "!self")
			end
		end)
		local function hookChar(char: Model)
			local hum = char:WaitForChild("Humanoid", 10) :: Humanoid?
			if hum then
				hum.Died:Connect(fire)
			end
			fire()
		end
		player.CharacterAdded:Connect(function(char)
			task.spawn(hookChar, char)
		end)
		if player.Character then
			task.spawn(hookChar, player.Character)
		end

		local T = U.Controller("TableUIController")
		if T and type(T.OnStateChanged) == "function" then
			T.OnStateChanged(function()
				refreshHud()
			end)
		end
		local Q = U.Controller("QueueUIController")
		if Q and Q.Changed then
			Q.Changed:Connect(function()
				refreshHud()
			end)
		end

		MarketplaceService.PromptProductPurchaseFinished:Connect(function(userId, productId, purchased)
			if userId ~= player.UserId or productId ~= product() then
				return
			end
			if purchased then
				task.delay(2, refreshFromServer)
			end
			fire()
		end)

		fire()
		-- countdown / queue count refresh + remote discovery (the server side may appear later)
		local i = 0
		local allConnected = false
		while true do
			if not allConnected then
				allConnected = tryConnect()
			end
			if R.chip.Visible or waiting() then
				refreshHud()
			end
			i += 1
			task.wait((allConnected or i < 60) and 1 or 5)
		end
	end)
end

return M
