-- ShopController (owner: Agent C). Drives StarterGui.ShopGui.
--
-- CLIENT API (require(StarterPlayerScripts.Client.ShopController)):
--   ShopController.Open(tab: "Passes"|"Revives"|"Glimmer"|"Cosmetics"?)
--   ShopController.Close()
--   ShopController.Toggle()
--   ShopController.IsOpen() -> boolean
--   ShopController.OfferRevive()   KnockoutGui calls this AFTER the knockout animation.
--        Shows a dismissable revive offer (one click: "No thanks" or X; no countdown).
--        "Revive" invokes RequestRevive (server uses an owned token first, else prompts
--        the Revive product; placeholder id => "Coming soon").
--   ShopController.HideReviveOffer()
--   ShopController.ShowToast(text)
--   ShopController.ReviveOfferClosed  BindableEvent-like signal: :Connect(fn(revived: boolean))
local GuiService = game:GetService("GuiService")
local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local ShopController = {}

local player = Players.LocalPlayer
local Remotes
local gui: ScreenGui?
local ui = {} :: any
local currentTab = "Passes"
local view = { glimmer = 0, revives = 0, cosmetics = {}, passes = {} } -- last ProfileSync
local reviveBusy = false
local toastToken = 0

local reviveClosedEvent = Instance.new("BindableEvent")
ShopController.ReviveOfferClosed = reviveClosedEvent.Event

local COLORS = {
	parch = Color3.fromRGB(236, 222, 186),
	parchDark = Color3.fromRGB(214, 194, 148),
	brass = Color3.fromRGB(181, 138, 58),
	ink = Color3.fromRGB(58, 38, 22),
	purple = Color3.fromRGB(122, 64, 170),
	green = Color3.fromRGB(70, 160, 90),
	owned = Color3.fromRGB(150, 140, 120),
}
local ROBUX = utf8.char(0xE002)

-- Display catalogue. Keys match Config.Passes / Config.Products.
local CATALOG = {
	Passes = {
		{ kind = "pass", key = "BigBellyVial", name = "Big Belly Vial", desc = "+20 Fizz Gauge cap at Casual tables. Ranked stays fair." },
		{ kind = "pass", key = "GlimmerX2", name = "Glimmer x2", desc = "Double Glimmer from every match, forever." },
		{ kind = "pass", key = "VipLab", name = "VIP Lab", desc = "Host private tables with custom rules, gold name and the VIP lounge." },
		{ kind = "pass", key = "HostVoicePack", name = "Host Voice Pack", desc = "Extra quips from Professor Rosie. Cosmetic only." },
	},
	Revives = {
		{ kind = "info", key = "ReviveTokens", name = "Your Revives", desc = "" },
		{ kind = "product", key = "Revive", name = "Revive", desc = "One revive token. Back at 60% gauge. Casual only, 1 per match." },
		{ kind = "product", key = "Revive5", name = "Revive x5", desc = "Five revive tokens, saved for later matches." },
	},
	Glimmer = {
		{ kind = "product", key = "Glimmer500", name = "Pouch of Glimmer", desc = "500 Glimmer for upgrades." },
		{ kind = "product", key = "Glimmer1500", name = "Jar of Glimmer", desc = "1,500 Glimmer for upgrades." },
		{ kind = "product", key = "Glimmer5000", name = "Cauldron of Glimmer", desc = "5,000 Glimmer for upgrades." },
	},
	Cosmetics = {
		{ kind = "product", key = "FlaskSkin_Emerald", name = "Emerald Flask", desc = "A glowing emerald skin for your flasks." },
		{ kind = "product", key = "KoAnim_Frog", name = "Froggy Knockout", desc = "Turn into a startled frog when you tip over." },
		{ kind = "product", key = "Throne_Gilded", name = "Gilded Throne", desc = "A gold-trimmed seat at every table." },
		{ kind = "product", key = "NewtColour_Azure", name = "Azure Newt", desc = "Recolour Fizz the newt a bright sky blue." },
	},
}
local TAB_ORDER = { "Passes", "Revives", "Glimmer", "Cosmetics" }

------------------------------------------------------------------------
-- helpers
------------------------------------------------------------------------
local function preferredInput(): EnumItem?
	local ok, v = pcall(function() return (UserInputService :: any).PreferredInput end)
	return ok and v or nil
end

function ShopController.ShowToast(text: string)
	if not ui.toast then return end
	toastToken += 1
	local my = toastToken
	ui.toast.Text = text
	ui.toast.Visible = true
	task.delay(2.2, function()
		if toastToken == my and ui.toast then ui.toast.Visible = false end
	end)
end

local function isOwned(item): boolean
	if item.kind == "pass" then return view.passes and view.passes[item.key] == true end
	local p = Config.Products[item.key]
	if p and p.cosmetic then return view.cosmetics and view.cosmetics[p.cosmetic] == true end
	return false
end

local function priceOf(item): number?
	local src = item.kind == "pass" and Config.Passes[item.key] or Config.Products[item.key]
	return src and src.price
end

local function idOf(item): number?
	local src = item.kind == "pass" and Config.Passes[item.key] or Config.Products[item.key]
	return src and src.id
end

local function prompt(item)
	local id = idOf(item)
	if Config.IsPlaceholderId(id) then
		ShopController.ShowToast("Coming soon")
		return
	end
	local ok, err = pcall(function()
		if item.kind == "pass" then
			MarketplaceService:PromptGamePassPurchase(player, id)
		else
			MarketplaceService:PromptProductPurchase(player, id)
		end
	end)
	if not ok then
		warn("[ShopController] prompt failed: " .. tostring(err))
		ShopController.ShowToast("The shop is busy, try again")
	end
end

------------------------------------------------------------------------
-- rendering
------------------------------------------------------------------------
local function renderTabs()
	for _, name in TAB_ORDER do
		local b = ui.tabs:FindFirstChild(name)
		if b then
			local active = name == currentTab
			b.BackgroundColor3 = active and COLORS.purple or COLORS.parchDark
			b.TextColor3 = active and Color3.fromRGB(255, 236, 190) or COLORS.ink
		end
	end
end

local function renderContent()
	if not ui.content then return end
	for _, c in ui.content:GetChildren() do
		if c:IsA("GuiObject") then c:Destroy() end
	end
	for i, item in CATALOG[currentTab] or {} do
		local card = ui.template:Clone()
		card.Name = item.key
		card.LayoutOrder = i
		card.Visible = true
		card.ItemName.Text = item.name
		local buy = card.Buy
		if item.kind == "info" then
			card.Description.Text = ("You own %d revive token%s. Tokens are used before any purchase.")
				:format(view.revives or 0, (view.revives == 1) and "" or "s")
			card.Accent.BackgroundColor3 = COLORS.purple
			buy.Text = tostring(view.revives or 0)
			buy.BackgroundColor3 = COLORS.purple
			buy.AutoButtonColor = false
			buy.Active = false
			buy.Selectable = false
		else
			card.Description.Text = item.desc
			local owned = isOwned(item)
			local placeholder = Config.IsPlaceholderId(idOf(item))
			if owned then
				buy.Text = "Owned"
				buy.BackgroundColor3 = COLORS.owned
				buy.AutoButtonColor = false
			else
				buy.Text = ("%s %d%s"):format(ROBUX, priceOf(item) or 0, placeholder and "  (soon)" or "")
				buy.Activated:Connect(function() prompt(item) end)
			end
		end
		card.Parent = ui.content
	end
	if ui.glimmer then
		ui.glimmer.Text = ("%d Glimmer"):format(view.glimmer or 0)
	end
end

local function applyLayout()
	if not gui then return end
	local cam = workspace.CurrentCamera
	local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
	local minAxis = math.min(vp.X, vp.Y)
	local input = preferredInput()
	local touch = input == Enum.PreferredInput.Touch
	local scale = math.clamp(minAxis / 720, 0.7, 1.25)
	if touch then scale *= 1.1 end
	ui.rootScale.Scale = scale

	-- 2 columns on narrow windows, 3 otherwise
	local width = ui.content.AbsoluteSize.X
	local grid = ui.content:FindFirstChildOfClass("UIGridLayout")
	if grid then
		if width > 0 and width < 560 then
			grid.CellSize = UDim2.new(0.48, 0, 0, touch and 200 or 180)
		else
			grid.CellSize = UDim2.new(0.32, 0, 0, touch and 200 or 190)
		end
	end

	if input == Enum.PreferredInput.Gamepad then
		ui.hint.Text = "B: close   LB/RB: tabs"
		ui.hint.Visible = true
	elseif touch then
		ui.hint.Visible = false
	else
		ui.hint.Text = "Click X to close"
		ui.hint.Visible = true
	end
end

------------------------------------------------------------------------
-- open / close
------------------------------------------------------------------------
local function refreshProfile()
	if not Remotes or not Remotes.GetProfile then return end
	task.spawn(function()
		local ok, res = pcall(Remotes.GetProfile.InvokeServer, Remotes.GetProfile)
		if ok and type(res) == "table" and res.ok and type(res.data) == "table" then
			view = res.data
			view.passes = view.passes or {}
			view.cosmetics = view.cosmetics or {}
			if ShopController.IsOpen() then renderContent() end
		end
	end)
end

function ShopController.IsOpen(): boolean
	return ui.window ~= nil and ui.window.Visible
end

function ShopController.Open(tab: string?)
	if not ui.window then return end
	if tab and CATALOG[tab] then currentTab = tab end
	ui.window.Visible = true
	ui.backdrop.Visible = true
	ui.openScale.Scale = 0.9
	TweenService:Create(ui.openScale, TweenInfo.new(0.22, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1 }):Play()
	renderTabs()
	renderContent()
	applyLayout()
	refreshProfile()
	if preferredInput() == Enum.PreferredInput.Gamepad then
		GuiService.SelectedObject = ui.tabs:FindFirstChild(currentTab)
	end
end

function ShopController.Close()
	if not ui.window then return end
	ui.window.Visible = false
	ui.backdrop.Visible = false
	if GuiService.SelectedObject and GuiService.SelectedObject:IsDescendantOf(ui.window) then
		GuiService.SelectedObject = nil
	end
end

function ShopController.Toggle()
	if ShopController.IsOpen() then ShopController.Close() else ShopController.Open() end
end

------------------------------------------------------------------------
-- revive offer
------------------------------------------------------------------------
function ShopController.HideReviveOffer(revived: boolean?)
	if ui.offer and ui.offer.Visible then
		ui.offer.Visible = false
		reviveClosedEvent:Fire(revived == true)
	end
end

function ShopController.OfferRevive()
	if not ui.offer then return end
	local tokens = view.revives or 0
	ui.offer.Body.Text = tokens > 0
		and ("Use 1 of your %d revive tokens to return at 60%% gauge. One revive per match."):format(tokens)
		or "Return to the table at 60% gauge. One revive per match."
	local price = Config.Products.Revive.price
	ui.offer.Revive.Text = tokens > 0 and "Use token" or ("Revive  %s %d"):format(ROBUX, price)
	ui.offer.Visible = true
	if preferredInput() == Enum.PreferredInput.Gamepad then
		GuiService.SelectedObject = ui.offer.Revive
	end
end

local REVIVE_ERRORS = {
	ComingSoon = "Coming soon",
	AlreadyRevived = "Only one revive per match",
	RankedNoRevive = "No revives at Ranked tables",
	ModeNoRevive = "No revives at this table",
	MatchNotLive = "The match is over",
	NotKnockedOut = "You're still standing!",
}

local function onReviveClicked()
	if reviveBusy or not Remotes or not Remotes.RequestRevive then return end
	reviveBusy = true
	ui.offer.Revive.Text = "..."
	task.spawn(function()
		local ok, res = pcall(Remotes.RequestRevive.InvokeServer, Remotes.RequestRevive)
		reviveBusy = false
		if ok and type(res) == "table" and res.ok then
			local revived = res.data and res.data.usedToken == true
			ShopController.HideReviveOffer(revived)
		else
			local code = ok and type(res) == "table" and res.err or "Internal"
			ShopController.ShowToast(REVIVE_ERRORS[code] or "Couldn't revive right now")
			ShopController.HideReviveOffer(false)
		end
	end)
end

------------------------------------------------------------------------
-- lifecycle
------------------------------------------------------------------------
function ShopController.Init()
	local pg = player:WaitForChild("PlayerGui")
	gui = pg:WaitForChild("ShopGui", 10) :: ScreenGui?
	if not gui then
		warn("[ShopController] ShopGui missing")
		return
	end
	local win = gui:WaitForChild("Window")
	ui.window = win
	ui.backdrop = gui:WaitForChild("Backdrop")
	ui.shopButton = gui:WaitForChild("ShopButton")
	ui.rootScale = gui:WaitForChild("RootScale")
	ui.openScale = win:WaitForChild("OpenScale")
	ui.tabs = win:WaitForChild("Tabs")
	ui.content = win:WaitForChild("Content")
	ui.template = win:WaitForChild("CardTemplate")
	ui.glimmer = win:WaitForChild("Header"):WaitForChild("Glimmer")
	ui.close = win.Header:WaitForChild("Close")
	ui.hint = win:WaitForChild("InputHint")
	ui.toast = gui:WaitForChild("Toast")
	ui.offer = gui:WaitForChild("ReviveOffer")
	win.Visible = false
	ui.backdrop.Visible = false
	ui.offer.Visible = false
	ui.toast.Visible = false
end

function ShopController.Start()
	if not gui then return end
	local okR, r = pcall(require, Shared:WaitForChild("Remotes"))
	if okR then Remotes = r end

	ui.shopButton.Activated:Connect(ShopController.Toggle)
	ui.close.Activated:Connect(ShopController.Close)
	ui.backdrop.Activated:Connect(ShopController.Close)
	for _, name in TAB_ORDER do
		local b = ui.tabs:FindFirstChild(name)
		if b then
			b.Activated:Connect(function()
				currentTab = name
				renderTabs()
				renderContent()
			end)
		end
	end

	ui.offer.Revive.Activated:Connect(onReviveClicked)
	ui.offer.Dismiss.Activated:Connect(function() ShopController.HideReviveOffer(false) end)
	ui.offer.Close.Activated:Connect(function() ShopController.HideReviveOffer(false) end)

	-- Gamepad: B closes, bumpers switch tabs (UI navigation only; gameplay uses the IAS).
	UserInputService.InputBegan:Connect(function(input, processed)
		if input.KeyCode == Enum.KeyCode.ButtonB then
			if ui.offer.Visible then ShopController.HideReviveOffer(false)
			elseif ShopController.IsOpen() then ShopController.Close() end
		elseif ShopController.IsOpen() and (input.KeyCode == Enum.KeyCode.ButtonL1 or input.KeyCode == Enum.KeyCode.ButtonR1) then
			local idx = table.find(TAB_ORDER, currentTab) or 1
			idx += input.KeyCode == Enum.KeyCode.ButtonR1 and 1 or -1
			currentTab = TAB_ORDER[(idx - 1) % #TAB_ORDER + 1]
			renderTabs()
			renderContent()
		end
	end)

	if Remotes and Remotes.ProfileSync then
		Remotes.ProfileSync.OnClientEvent:Connect(function(v)
			if type(v) ~= "table" then return end
			view = v
			view.passes = view.passes or {}
			view.cosmetics = view.cosmetics or {}
			if ShopController.IsOpen() then renderContent() end
		end)
	end

	MarketplaceService.PromptGamePassPurchaseFinished:Connect(function(plr, passId, purchased)
		if plr ~= player or not purchased then return end
		for key, pass in Config.Passes do
			if pass.id == passId and not Config.IsPlaceholderId(passId) then
				view.passes[key] = true
			end
		end
		ShopController.ShowToast("Pass unlocked!")
		if ShopController.IsOpen() then renderContent() end
	end)
	MarketplaceService.PromptProductPurchaseFinished:Connect(function(userId, _productId, purchased)
		if userId == player.UserId and purchased then
			ShopController.HideReviveOffer(false)
			refreshProfile()
		end
	end)

	pcall(function()
		UserInputService:GetPropertyChangedSignal("PreferredInput"):Connect(applyLayout)
	end)
	local cam = workspace.CurrentCamera
	if cam then cam:GetPropertyChangedSignal("ViewportSize"):Connect(applyLayout) end
	ui.content:GetPropertyChangedSignal("AbsoluteSize"):Connect(applyLayout)
	applyLayout()
	renderTabs()
	refreshProfile()
end

return ShopController
