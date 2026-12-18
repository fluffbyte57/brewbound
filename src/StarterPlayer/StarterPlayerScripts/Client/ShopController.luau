-- ShopController (owner: Agent L; Monetization v2 by Agent M). Drives StarterGui.ShopGui: ONE shop sheet, four tabs.
--   Passes   : Lab Pass subscription card (Subscribe / Active + daily claim), then Big Belly Vial, Glimmer x2,
--              VIP Lab, Host Voice Pack (Robux price / Owned).
--   Items    : opt-in rewarded-ad card "Watch an ad: free Revive" (only when AdService says an ad is available
--              AND uses are left today; checked only when this tab opens), Starter Pack, Revives, Glimmer packs,
--              cosmetics (Robux developer products).
--   Hands    : first-person hand & sleeve skins (Glimmer / Robux / Lab Pass), colour preview, Equip.
--   Upgrades : the four Glimmer upgrade tracks (BuyUpgrade remote) + Ranked level progress.
-- Also: a small dismissible Starter Pack offer card (bottom-left of the lobby) once per session for players who
-- don't own it; hidden while a lobby sheet, the shop or a table is open.
-- Server calls: ShopAction(action, arg) and RequestRewardedAd() (Server.MonetizationService).
-- Purchases use MarketplaceService prompts exactly as before (server grants in MonetizationService).
--
-- CLIENT API (require(StarterPlayerScripts.Client.ShopController)):
--   ShopController.Open(tab: "Passes"|"Items"|"Upgrades"?)   (legacy "Revives"/"Glimmer"/"Cosmetics" -> "Items")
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
local AdService = game:GetService("AdService")
local GuiService = game:GetService("GuiService")
local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Theme = require(Shared:WaitForChild("Theme"))
local Kit = require(script.Parent:WaitForChild("LobbyUIController"):WaitForChild("LobbyKit"))

local C = Theme.Color
local ShopController = {}

local player = Players.LocalPlayer
local Remotes
local gui: ScreenGui?
local ui = {} :: any
local currentTab = "Passes"
local view = { glimmer = 0, revives = 0, cosmetics = {}, passes = {}, upgrades = {} } -- last ProfileSync
local reviveBusy = false
local upgradeBusy = false

local reviveClosedEvent = Instance.new("BindableEvent")
ShopController.ReviveOfferClosed = reviveClosedEvent.Event

local ROBUX = Kit.ROBUX
local GEM = "✨" -- Glimmer glyph (emoji renders in every font)
local HOST = tostring(Theme.HOST_NAME or "Rosie")

-- Display catalogue. Keys match Config.Passes / Config.Products.
local PASSES = {
	{ kind = "pass", key = "BigBellyVial", icon = "🧪", name = "Big Belly Vial", desc = "+20 Fizz Gauge cap at Casual and Solo tables. Ranked stays fair." },
	{ kind = "pass", key = "GlimmerX2", icon = "✨", name = "Glimmer x2", desc = "Double Glimmer from every match, forever." },
	{ kind = "pass", key = "VipLab", icon = "👑", name = "VIP Lab", desc = "Private tables with custom rounds and specials." },
	{ kind = "pass", key = "HostVoicePack", icon = "🎙️", name = "Host Voice Pack", desc = "Extra quips from " .. HOST .. ". Cosmetic only." },
}
local ITEMS = {
	{ section = "Revives" },
	{ kind = "info", key = "ReviveTokens", icon = "💖", name = "Your revives", desc = "" },
	{ kind = "product", key = "Revive", icon = "💖", name = "Revive", desc = "Back in the match at 60% gauge. Casual and Solo, 1 per match." },
	{ kind = "product", key = "Revive5", icon = "💞", name = "Revive x5", desc = "Five revive tokens, saved for later matches." },
	{ section = "Glimmer" },
	{ kind = "product", key = "Glimmer500", icon = "✨", name = "Pouch of Glimmer", desc = "500 Glimmer for upgrades." },
	{ kind = "product", key = "Glimmer1500", icon = "💎", name = "Jar of Glimmer", desc = "1,500 Glimmer for upgrades." },
	{ kind = "product", key = "Glimmer5000", icon = "💰", name = "Cauldron of Glimmer", desc = "5,000 Glimmer for upgrades." },
	{ section = "Cosmetics" },
	{ kind = "product", key = "FlaskSkin_Emerald", icon = "💚", name = "Emerald Flask", desc = "A glowing emerald skin for your flasks." },
	{ kind = "product", key = "KoAnim_Frog", icon = "🐸", name = "Froggy Knockout", desc = "Turn into a startled frog when you tip over." },
	{ kind = "product", key = "Throne_Gilded", icon = "🪑", name = "Gilded Throne", desc = "A gold-trimmed seat at every table." },
	{ kind = "product", key = "NewtColour_Azure", icon = "🦎", name = "Azure Newt", desc = "Recolour Fizz the newt a bright sky blue." },
}
local UPGRADES = {
	{ track = "cap", icon = "⚗️", name = "Fizz Cap" },
	{ track = "resist", icon = "🛡️", name = "Resistance" },
	{ track = "steady", icon = "✋", name = "Steady Hand" },
	{ track = "insight", icon = "👁️", name = "Insight" },
}
local TAB_ORDER = { "Passes", "Items", "Hands", "Upgrades" }
local LEGACY_TABS = { Revives = "Items", Glimmer = "Items", Cosmetics = "Items" }

------------------------------------------------------------------------
-- helpers
------------------------------------------------------------------------
function ShopController.ShowToast(text: string, kind: string?)
	Kit.Toast(ui.toast, text, kind)
end

local function sfx(key: string)
	local ok, U = pcall(function()
		return require(script.Parent.TableUIController.UIUtil)
	end)
	if ok and U and U.Sfx then
		U.Sfx(key)
	end
end

local function isOwned(item): boolean
	if item.kind == "pass" then
		return view.passes ~= nil and view.passes[item.key] == true
	end
	local p = Config.Products[item.key]
	if p and p.cosmetic then
		return view.cosmetics ~= nil and view.cosmetics[p.cosmetic] == true
	end
	return false
end

local function srcOf(item)
	return item.kind == "pass" and Config.Passes[item.key] or Config.Products[item.key]
end

local function prompt(item)
	local src = srcOf(item)
	local id = src and src.id
	if Config.IsPlaceholderId(id) then
		ShopController.ShowToast("Coming soon")
		return
	end
	sfx("Click")
	local ok, err = pcall(function()
		if item.kind == "pass" then
			MarketplaceService:PromptGamePassPurchase(player, id)
		else
			MarketplaceService:PromptProductPurchase(player, id)
		end
	end)
	if not ok then
		warn("[ShopController] prompt failed: " .. tostring(err))
		ShopController.ShowToast("The shop is busy, try again", "Error")
	end
end

local function glimmer(): number
	local g = player:GetAttribute("Glimmer")
	if typeof(g) ~= "number" then
		g = view.glimmer
	end
	return tonumber(g) or 0
end

local function levelOf(track: string): number
	local up = type(view.upgrades) == "table" and view.upgrades or {}
	return math.clamp(math.floor(tonumber(up[track]) or 0), 0, Config.Upgrades.MAX_LEVEL)
end

local function perkText(perks): string
	if type(perks) ~= "table" then
		return ""
	end
	local parts = {}
	if (perks.peekMysteries or 0) > 0 then
		table.insert(parts, ("peek %d Mystery"):format(perks.peekMysteries))
	end
	if perks.seeNextSpecialSlot then
		table.insert(parts, "see next special")
	end
	if perks.seeOpponentGauge then
		table.insert(parts, "see rival gauge")
	end
	if (perks.pickTimerBonus or 0) > 0 then
		table.insert(parts, ("+%ds to pick"):format(perks.pickTimerBonus))
	end
	return table.concat(parts, ", ")
end

local function upgradeDesc(track: string, lvl: number): string
	local U = Config.Upgrades
	local maxed = lvl >= U.MAX_LEVEL
	local nxt = math.min(lvl + 1, U.MAX_LEVEL)
	if track == "cap" then
		return maxed and ("Gauge cap %d (max)"):format(U.cap[lvl]) or ("Gauge cap %d → %d"):format(U.cap[lvl], U.cap[nxt])
	elseif track == "resist" then
		return maxed and ("Fizz per sip x%.2f (max)"):format(U.resist[lvl])
			or ("Fizz per sip x%.2f → x%.2f"):format(U.resist[lvl], U.resist[nxt])
	elseif track == "steady" then
		if maxed then
			return ("%d Steady Hands per match (max)"):format(U.steady[lvl])
		end
		-- steady only changes every few levels: name the level that adds the next use
		for l = nxt, U.MAX_LEVEL do
			if U.steady[l] ~= U.steady[lvl] then
				local when = l == nxt and "Next level" or ("Lv %d"):format(l)
				return ("Steady Hands per match %d → %d (%s)"):format(U.steady[lvl], U.steady[l], when)
			end
		end
		return ("%d Steady Hands per match"):format(U.steady[lvl])
	elseif track == "insight" then
		local now = perkText(U.insight[lvl])
		if maxed then
			return "Now: " .. now
		end
		local nextP = perkText(U.insight[nxt])
		if nextP ~= now and nextP ~= "" then
			return "Next level: " .. nextP
		end
		-- find the next level that changes something
		for l = nxt + 1, U.MAX_LEVEL do
			local p = perkText(U.insight[l])
			if p ~= now then
				return ("Lv %d: %s"):format(l, p)
			end
		end
		return now ~= "" and ("Now: " .. now) or "Read the flasks better."
	end
	return ""
end

------------------------------------------------------------------------
-- rendering
------------------------------------------------------------------------
local function renderTabs()
	for _, name in TAB_ORDER do
		local b = ui.tabs:FindFirstChild(name)
		if b then
			local active = name == currentTab
			b.BackgroundColor3 = active and C.Pink or C.Ink
			b.BackgroundTransparency = active and 0 or 0.2
			b.TextColor3 = active and C.White or C.Muted
		end
	end
end

local unregisterAd -- forward (Monetization v2)
local setTab -- forward
local checkAdsFwd -- forward

local function clearContent()
	if unregisterAd then
		unregisterAd()
	end
	for _, c in ui.content:GetChildren() do
		if c:IsA("GuiObject") then
			c:Destroy()
		end
	end
end

local function addSection(text: string, order: number)
	local s = ui.section:Clone()
	s.Text = text
	s.LayoutOrder = order
	s.Visible = true
	s.Parent = ui.content
end

local function addNote(text: string, order: number)
	local n = ui.note:Clone()
	n.Text = text
	n.LayoutOrder = order
	n.Visible = true
	n.Parent = ui.content
end

local function newRow(order: number, icon: string, name: string, desc: string)
	local row = ui.template:Clone()
	row.LayoutOrder = order
	row.Visible = true
	row.IconBg.Icon.Text = icon
	row.ItemName.Text = name
	row.Description.Text = desc
	row.Parent = ui.content
	return row
end

local function styleBuy(buy: TextButton, mode: string)
	-- mode: "buy" (pink), "owned" (dim plum), "disabled"
	if mode == "buy" then
		buy.BackgroundColor3 = C.Pink
		buy.TextTransparency = 0
		buy.AutoButtonColor = true
	else
		buy.BackgroundColor3 = C.Ink
		buy.TextTransparency = mode == "owned" and 0 or 0.35
		buy.AutoButtonColor = mode ~= "owned"
	end
end

local function renderCatalogRow(item, order: number)
	if item.section then
		addSection(item.section, order)
		return
	end
	local row = newRow(order, item.icon, item.name, item.desc)
	row.Name = item.key
	local buy = row.Buy
	if item.kind == "info" then
		local n = tonumber(view.revives) or 0
		row.Description.Text = ("Tokens are used before any purchase.")
		row.ItemName.Text = ("You have %d revive%s"):format(n, n == 1 and "" or "s")
		buy.Visible = false
		return
	end
	local src = srcOf(item)
	if isOwned(item) then
		buy.Text = "Owned ✓"
		styleBuy(buy, "owned")
		buy.TextColor3 = C.PinkSoft
	else
		local placeholder = Config.IsPlaceholderId(src and src.id)
		buy.Text = placeholder and "Soon" or ("%s %d"):format(ROBUX, src and src.price or 0)
		styleBuy(buy, placeholder and "disabled" or "buy")
		buy.Activated:Connect(function()
			prompt(item)
		end)
	end
end

local function buyUpgrade(track: string, name: string)
	if upgradeBusy or not Remotes or not Remotes.BuyUpgrade then
		return
	end
	local lvl = levelOf(track)
	if lvl >= Config.Upgrades.MAX_LEVEL then
		ShopController.ShowToast(name .. " is maxed out!")
		return
	end
	local cost = Config.Upgrades.COST[lvl + 1]
	if glimmer() < cost then
		ShopController.ShowToast(("Need %s%s more Glimmer"):format(GEM, Kit.Comma(cost - glimmer())), "Error")
		return
	end
	upgradeBusy = true
	sfx("Click")
	task.spawn(function()
		local ok, res = pcall(Remotes.BuyUpgrade.InvokeServer, Remotes.BuyUpgrade, track)
		upgradeBusy = false
		if ok and type(res) == "table" and res.ok then
			if type(res.data) == "table" then
				view = res.data
				view.passes = view.passes or {}
				view.cosmetics = view.cosmetics or {}
			end
			sfx("Chime")
			ShopController.ShowToast(("%s → Lv %d"):format(name, levelOf(track)), "Reward")
		else
			local err = ok and type(res) == "table" and res.err or "Failed"
			ShopController.ShowToast(err == "NotEnoughGlimmer" and "Not enough Glimmer" or err == "MaxLevel" and "Already maxed"
				or err == "RateLimited" and "One at a time!" or "Couldn't upgrade right now", "Error")
		end
		if ShopController.IsOpen() and currentTab == "Upgrades" then
			ShopController.Render()
		end
	end)
end

local function renderUpgrades()
	-- Ranked gate = player XP level (attribute "Level", set by the server's level system).
	local pl = game:GetService("Players").LocalPlayer
	local level = tonumber(pl:GetAttribute("Level"))
		or (type(view) == "table" and type(view.level) == "table" and tonumber(view.level.level)) or 1
	local need = Config.Ranked.MIN_LEVEL
	addNote(level >= need and ("Player Lv %d · Ranked unlocked. Upgrades count at Casual, Bots, Solo and Private tables."):format(level)
		or ("Player Lv %d · Ranked unlocks at Lv %d. Play matches to earn XP."):format(level, need), 1)
	for i, u in UPGRADES do
		local lvl = levelOf(u.track)
		local maxed = lvl >= Config.Upgrades.MAX_LEVEL
		local row = newRow(i + 1, u.icon, ("%s  ·  Lv %d"):format(u.name, lvl), upgradeDesc(u.track, lvl))
		row.Name = "Upgrade_" .. u.track
		row.Description.Size = UDim2.new(1, -240, 0, 22)
		local pips = row.Pips
		pips.Visible = true
		for p = 1, Config.Upgrades.MAX_LEVEL do
			local pip = pips:FindFirstChild("P" .. p)
			if pip then
				pip.BackgroundColor3 = p <= lvl and C.Pink or C.Ink
			end
		end
		local buy = row.Buy
		if maxed then
			buy.Text = "MAX"
			styleBuy(buy, "owned")
			buy.TextColor3 = C.PinkSoft
		else
			local cost = Config.Upgrades.COST[lvl + 1]
			buy.Text = GEM .. " " .. Kit.Comma(cost)
			styleBuy(buy, glimmer() >= cost and "buy" or "disabled")
			buy.Activated:Connect(function()
				buyUpgrade(u.track, u.name)
			end)
		end
	end
end

------------------------------------------------------------------------
-- Monetization v2: Lab Pass, rewarded ad, Starter Pack, hand skins
------------------------------------------------------------------------
local adState = { available = nil :: boolean?, checking = false, busy = false, button = nil :: GuiButton? }
local actionBusy = false
local labPrice: string? = nil
local labPriceFetched = false
local adWarned = false

local ACTION_ERRORS = {
	NotEnoughGlimmer = "Not enough Glimmer",
	AlreadyOwned = "You already own that",
	ComingSoon = "Coming soon",
	NeedsLabPass = "Lab Pass members only",
	NotOwned = "You don't own that yet",
	AlreadyClaimed = "Already claimed today",
	PaymentPending = "Your Lab Pass payment is still processing",
	NotSubscribed = "Subscribe to Lab Pass first",
	AlreadyActive = "Your Lab Pass is already active",
	RateLimited = "One at a time!",
	InMatch = "Ads are only in the lobby",
	DailyLimit = "No more ad revives today. Come back tomorrow!",
	AdFailed = "No ad right now. Try again later",
	Busy = "One at a time!",
	NotLoaded = "Still loading your profile...",
}

local function mon(): any
	return type(view.monetization) == "table" and view.monetization or {}
end

local function seated(): boolean
	local tid = player:GetAttribute("TableId")
	return type(tid) == "string" and tid ~= ""
end

local function applyResultView(res)
	if type(res) == "table" and type(res.data) == "table" and res.data.glimmer ~= nil then
		view = res.data
		view.passes = view.passes or {}
		view.cosmetics = view.cosmetics or {}
		view.upgrades = view.upgrades or {}
	end
end

-- ShopAction(action, arg) on the server; okText toast on success; re-renders the open tab.
local function shopAction(action: string, arg: string?, okText: string?)
	if actionBusy or not Remotes or not Remotes.ShopAction then
		return
	end
	actionBusy = true
	sfx("Click")
	task.spawn(function()
		local ok, res = pcall(Remotes.ShopAction.InvokeServer, Remotes.ShopAction, action, arg)
		actionBusy = false
		if ok and type(res) == "table" and res.ok then
			applyResultView(res)
			if okText then
				sfx("Chime")
				ShopController.ShowToast(okText, "Reward")
			end
		else
			local err = ok and type(res) == "table" and res.err or "Failed"
			ShopController.ShowToast(ACTION_ERRORS[err] or "Couldn't do that right now", err == "ComingSoon" and "Info" or "Error")
		end
		if ShopController.IsOpen() then
			ShopController.Render()
		end
	end)
end

-- Second button on a row (to the left of Buy). Description shrinks to make room.
local function addSecondButton(row): TextButton
	local b2 = row.Buy:Clone() :: TextButton
	b2.Name = "Buy2"
	b2.Position = UDim2.new(1, -148, 0.5, 0)
	b2.Parent = row
	row.ItemName.Size = UDim2.new(1, -370, 0, 26)
	row.Description.Size = UDim2.new(1, -370, 0, 40)
	return b2
end

local function highlight(row)
	local st = row:FindFirstChildOfClass("UIStroke")
	if st then
		st.Color = C.Pink
		st.Thickness = 2
		st.Transparency = 0
	end
	row.BackgroundColor3 = C.Plum
end

local function fetchLabPrice()
	local sub = Config.Subscriptions and Config.Subscriptions.LabPass
	if labPriceFetched or not sub or Config.IsPlaceholderSubscription(sub.id) then
		return
	end
	labPriceFetched = true
	task.spawn(function()
		local ok, info = pcall(function()
			return MarketplaceService:GetSubscriptionProductInfoAsync(sub.id)
		end)
		if ok and type(info) == "table" and type(info.DisplayPrice) == "string" then
			labPrice = info.DisplayPrice .. tostring(info.DisplaySubscriptionPeriod or "")
			if ShopController.IsOpen() and currentTab == "Passes" then
				ShopController.Render()
			end
		end
	end)
end

local function renderLabPass(order: number)
	local sub = Config.Subscriptions and Config.Subscriptions.LabPass
	if not sub then
		return
	end
	local lp = type(mon().labPass) == "table" and mon().labPass or {}
	local available = not Config.IsPlaceholderSubscription(sub.id)
	local daily = sub.DAILY_GLIMMER or 200
	local desc = ("+%d Glimmer every day, Lab Coat hands, LAB tag."):format(daily)
	if available and not lp.active and labPrice then
		desc ..= "  " .. labPrice .. ", cancel anytime."
	end
	local row = newRow(order, "🧬", lp.active and "Lab Pass  ·  Active ✓" or "Lab Pass", desc)
	row.Name = "LabPass"
	highlight(row)
	local buy = row.Buy
	if not available then
		buy.Text = "Coming soon"
		buy.TextScaled = false
		buy.TextSize = 15
		styleBuy(buy, "disabled")
	elseif lp.active then
		if lp.canClaim then
			buy.Text = ("Claim %s%d"):format(GEM, daily)
			styleBuy(buy, "buy")
			buy.Activated:Connect(function()
				shopAction("ClaimLabPass", nil, nil)
			end)
		else
			buy.Text = "Claimed ✓"
			styleBuy(buy, "owned")
			buy.TextColor3 = C.PinkSoft
		end
	else
		buy.Text = "Subscribe"
		styleBuy(buy, "buy")
		buy.Activated:Connect(function()
			shopAction("SubscribeLabPass", nil, nil)
		end)
	end
end

function unregisterAd()
	local b = adState.button
	adState.button = nil
	if b then
		pcall(function()
			AdService:UnregisterAdOpportunity(b)
		end)
	end
end

local function registerAd(btn: GuiButton)
	adState.button = btn
	task.spawn(function()
		local placement = Config.Ads and Config.Ads.REVIVE_PLACEMENT_ID or 0
		local ok, err = pcall(function()
			if Config.IsPlaceholderId(placement) then
				AdService:RegisterAdOpportunityAsync(btn)
			else
				AdService:RegisterAdOpportunityAsync(btn, placement)
			end
		 end)
		if not ok and not adWarned then
			adWarned = true
			warn("[ShopController] RegisterAdOpportunityAsync failed: " .. tostring(err))
		end
	end)
end

-- Ask AdService whether a rewarded video is ready. Called ONLY when the Items tab is shown (and again after
-- an ad if uses are left), per the rewarded-video guidelines.
local function checkAds()
	local m = mon()
	if Config.Ads and Config.Ads.COMING_SOON then
		return -- placeholder card only; never ask AdService for an ad
	end
	if adState.checking or adState.busy or not m.adsEnabled or (tonumber(m.adRevivesLeft) or 0) <= 0 or seated() then
		return
	end
	adState.checking = true
	task.spawn(function()
		local ok, res = pcall(function()
			return AdService:GetAdAvailabilityNowAsync(Enum.AdFormat.RewardedVideo)
		end)
		adState.checking = false
		local avail = ok and type(res) == "table" and res.AdAvailabilityResult == Enum.AdAvailabilityResult.IsAvailable
		adState.available = avail == true
		if avail and ShopController.IsOpen() and currentTab == "Items" then
			ShopController.Render()
		end
	end)
end

local function watchAd()
	if adState.busy or not Remotes or not Remotes.RequestRewardedAd then
		return
	end
	adState.busy = true
	adState.available = nil -- an available ad is good for one play only
	sfx("Click")
	if adState.button then
		adState.button.Text = "..."
	end
	task.spawn(function()
		local ok, res = pcall(Remotes.RequestRewardedAd.InvokeServer, Remotes.RequestRewardedAd)
		adState.busy = false
		if ok and type(res) == "table" and res.ok then
			if res.data and res.data.completed then
				ShopController.ShowToast("Thanks for watching! Your free revive is on its way", "Reward")
			end
		else
			local err = ok and type(res) == "table" and res.err or "AdFailed"
			ShopController.ShowToast(ACTION_ERRORS[err] or "No ad right now. Try again later", "Error")
		end
		if ShopController.IsOpen() and currentTab == "Items" then
			ShopController.Render()
			task.delay(1.5, function()
				if ShopController.IsOpen() and currentTab == "Items" then
					checkAds() -- offer another one only while uses are left
				end
			end)
		end
	end)
end

checkAdsFwd = checkAds

local function renderAdRow(order: number)
	local m = mon()
	local left = tonumber(m.adRevivesLeft) or 0
	local max = tonumber(m.adRevivesMax) or (Config.Ads and Config.Ads.REWARDED_REVIVE_PER_DAY) or 5
	if Config.Ads and Config.Ads.COMING_SOON then
		if seated() then return end
		local soon = newRow(order, "📺", "Watch an ad: free Revive",
			("Watch a short video for a free revive, up to %d a day."):format(max))
		soon.Name = "RewardedAd"
		soon.Buy.Text = "Coming next update"
		soon.Buy.TextScaled = true
		styleBuy(soon.Buy, "disabled")
		return
	end
	if adState.available ~= true or left <= 0 or not m.adsEnabled or seated() then
		return
	end
	local row = newRow(order, "📺", "Watch an ad: free Revive",
		("%d/%d left today. Watch a short video to get 1 revive token."):format(left, max))
	row.Name = "RewardedAd"
	highlight(row)
	local buy = row.Buy
	buy.Text = "Watch ad"
	styleBuy(buy, "buy")
	buy.Activated:Connect(watchAd)
	registerAd(buy)
end

local function renderStarterPack(order: number)
	local p = Config.Products.StarterPack
	if not p then
		return
	end
	local owned = mon().starterPack == true
	local row = newRow(order, "🎁", "Starter Pack",
		("%d revives, %s Glimmer and Velvet Night hands. One per player."):format(p.revives or 3, Kit.Comma(p.glimmer or 1500)))
	row.Name = "StarterPack"
	local buy = row.Buy
	if owned then
		buy.Text = "Owned ✓"
		styleBuy(buy, "owned")
		buy.TextColor3 = C.PinkSoft
	elseif Config.IsPlaceholderId(p.id) then
		buy.Text = "Soon"
		styleBuy(buy, "disabled")
	else
		highlight(row)
		buy.Text = ("%s %d"):format(ROBUX, p.price)
		styleBuy(buy, "buy")
		buy.Activated:Connect(function()
			shopAction("BuyStarterPack", nil, nil)
		end)
	end
end

local DEFAULT_SLEEVE = C.Rose:Lerp(C.Ink, 0.5)

local function skinPreview(row, skin)
	local bg = row.IconBg
	bg.ClipsDescendants = true
	if skin.key == "Default" then
		bg.Icon.Text = "👕"
		return
	end
	bg.Icon.Text = ""
	bg.BackgroundColor3 = skin.sleeve or DEFAULT_SLEEVE
	local cuffBand = Instance.new("Frame")
	cuffBand.Name = "Cuff"
	cuffBand.BorderSizePixel = 0
	cuffBand.BackgroundColor3 = skin.cuff or C.PinkSoft
	cuffBand.Position = UDim2.fromScale(0, 0.56)
	cuffBand.Size = UDim2.new(1, 0, 0, 12)
	cuffBand.Parent = bg
	if skin.cuffMaterial == "Foil" or skin.cuffMaterial == "Metal" or skin.cuffMaterial == "Neon" then
		local g = Instance.new("UIGradient")
		g.Color = ColorSequence.new(skin.cuff:Lerp(Color3.new(1, 1, 1), 0.45), skin.cuff)
		g.Rotation = 90
		g.Parent = cuffBand
	end
	local hand = Instance.new("Frame")
	hand.Name = "Hand"
	hand.BorderSizePixel = 0
	hand.AnchorPoint = Vector2.new(0.5, 0)
	hand.BackgroundColor3 = Color3.fromRGB(234, 184, 146)
	hand.Position = UDim2.new(0.5, 0, 0.56, 12)
	hand.Size = UDim2.new(0.62, 0, 0, 30)
	hand.Parent = bg
	local hc = Instance.new("UICorner")
	hc.CornerRadius = UDim.new(0.45, 0)
	hc.Parent = hand
end

local function ownsSkin(skin): boolean
	if skin.key == "Default" then
		return true
	end
	if skin.subscription then
		local lp = mon().labPass
		return type(lp) == "table" and lp.active == true
	end
	return skin.cosmetic ~= nil and view.cosmetics ~= nil and view.cosmetics[skin.cosmetic] == true
end

local function renderHands()
	addNote("Your hands in first person. Only you see them.", 1)
	local equipped = mon().handSkin
	if type(equipped) ~= "string" or equipped == "" then
		equipped = "Default"
	end
	for i, skin in Config.HandSkins or {} do
		local isOn = skin.key == equipped
		local row = newRow(i + 1, "", skin.name .. (isOn and "  ·  Equipped" or ""), skin.desc or "")
		row.Name = "Skin_" .. skin.key
		skinPreview(row, skin)
		if isOn then
			highlight(row)
		end
		local buy = row.Buy
		if ownsSkin(skin) then
			if isOn then
				buy.Text = "Equipped ✓"
				styleBuy(buy, "owned")
				buy.TextColor3 = C.PinkSoft
			else
				buy.Text = "Equip"
				styleBuy(buy, "buy")
				buy.Activated:Connect(function()
					shopAction("EquipHandSkin", skin.key, skin.name .. " equipped")
				end)
			end
		elseif skin.subscription then
			buy.Text = "Lab Pass"
			styleBuy(buy, "buy")
			buy.Activated:Connect(function()
				sfx("Click")
				setTab("Passes")
			end)
		else
			-- Robux on the right (Buy), Glimmer on its left (Buy2) when both are offered
			local product = skin.product and Config.Products[skin.product]
			local robuxBtn, gemBtn = nil, nil
			if product and skin.glimmer then
				robuxBtn, gemBtn = buy, addSecondButton(row)
			elseif product then
				robuxBtn = buy
			else
				gemBtn = buy
			end
			if robuxBtn and product then
				local placeholder = Config.IsPlaceholderId(product.id)
				robuxBtn.Text = placeholder and "Soon" or ("%s %d"):format(ROBUX, product.price)
				styleBuy(robuxBtn, placeholder and "disabled" or "buy")
				if not placeholder then
					robuxBtn.Activated:Connect(function()
						prompt({ kind = "product", key = skin.product })
					end)
				end
			end
			if gemBtn and skin.glimmer then
				gemBtn.Text = GEM .. " " .. Kit.Comma(skin.glimmer)
				styleBuy(gemBtn, glimmer() >= skin.glimmer and "buy" or "disabled")
				gemBtn.Activated:Connect(function()
					if glimmer() < skin.glimmer then
						ShopController.ShowToast(("Need %s%s more Glimmer"):format(GEM, Kit.Comma(skin.glimmer - glimmer())), "Error")
						return
					end
					shopAction("BuyHandSkin", skin.key, skin.name .. " unlocked and equipped!")
				end)
			end
		end
	end
end

-- Become Rosie card (Items tab, top). State + actions live in BecomeRosieUIController.
local function rosieUI(): any
	local inst = script.Parent:FindFirstChild("BecomeRosieUIController")
	if not inst then
		return nil
	end
	local ok, m = pcall(require, inst)
	return ok and type(m) == "table" and m or nil
end

local function renderBecomeRosie(order: number)
	local rui = rosieUI()
	local st = rui and type(rui.GetButtonState) == "function" and rui.GetButtonState() or nil
	if not st or st.shopVisible ~= true then
		return
	end
	local row = newRow(order, "🎩", "Become " .. HOST,
		st.desc or ("Take " .. HOST .. "'s place behind the bar and play every challenger. Everyone hears about it!"))
	row.Name = "BecomeRosie"
	highlight(row)
	local buy = row.Buy
	buy.Text = st.text or ""
	if st.owned then
		styleBuy(buy, "owned")
		buy.TextColor3 = C.PinkSoft
	else
		styleBuy(buy, st.enabled and "buy" or "disabled")
	end
	buy.Activated:Connect(function()
		local now = rui.GetButtonState()
		if now and now.enabled then
			sfx("Click")
			task.spawn(rui.Trigger)
		elseif now and now.why then
			ShopController.ShowToast(now.why, "Info")
		end
	end)
end

function ShopController.Render()
	if not ui.content then
		return
	end
	clearContent()
	if currentTab == "Passes" then
		renderLabPass(0)
		fetchLabPrice()
		for i, item in PASSES do
			renderCatalogRow(item, i)
		end
	elseif currentTab == "Items" then
		renderBecomeRosie(-3)
		renderAdRow(-2)
		renderStarterPack(-1)
		for i, item in ITEMS do
			renderCatalogRow(item, i)
		end
	elseif currentTab == "Hands" then
		renderHands()
	else
		renderUpgrades()
	end
	ui.glimmer.Text = GEM .. " " .. Kit.Comma(glimmer())
	ui.content.CanvasPosition = Vector2.zero
end
local renderContent = ShopController.Render

function setTab(name: string)
	currentTab = name
	renderTabs()
	renderContent()
	if name == "Items" and checkAdsFwd then
		checkAdsFwd() -- ad availability is checked only when the Items tab is opened
	end
	if Kit.IsGamepad() then
		GuiService.SelectedObject = ui.tabs:FindFirstChild(currentTab)
	end
end

------------------------------------------------------------------------
-- open / close
------------------------------------------------------------------------
local function applyView(v)
	if type(v) ~= "table" then
		return
	end
	view = v
	view.passes = view.passes or {}
	view.cosmetics = view.cosmetics or {}
	view.upgrades = view.upgrades or {}
	if ShopController.IsOpen() then
		renderContent()
		if currentTab == "Items" and adState.available == nil then
			checkAds()
		end
	end
end

local function refreshProfile()
	if not Remotes or not Remotes.GetProfile then
		return
	end
	task.spawn(function()
		local ok, res = pcall(Remotes.GetProfile.InvokeServer, Remotes.GetProfile)
		if ok and type(res) == "table" and res.ok then
			applyView(res.data)
		end
	end)
end

function ShopController.IsOpen(): boolean
	return ui.window ~= nil and ui.window.Visible
end

function ShopController.Open(tab: string?)
	if not ui.window then
		return
	end
	tab = tab and (LEGACY_TABS[tab] or tab)
	if tab and table.find(TAB_ORDER, tab) then
		currentTab = tab
	end
	local lobby = require(script.Parent.LobbyUIController)
	if type(lobby.CloseSheets) == "function" then
		pcall(lobby.CloseSheets)
	end
	ui.backdrop.Visible = true
	Kit.Show(ui.window)
	renderTabs()
	renderContent()
	refreshProfile()
	if currentTab == "Items" then
		checkAds()
	end
	if Kit.IsGamepad() then
		GuiService.SelectedObject = ui.tabs:FindFirstChild(currentTab)
	end
end

function ShopController.Close()
	if not ui.window then
		return
	end
	ui.window.Visible = false
	ui.backdrop.Visible = false
	unregisterAd()
	if GuiService.SelectedObject and GuiService.SelectedObject:IsDescendantOf(ui.window) then
		GuiService.SelectedObject = nil
	end
end

function ShopController.Toggle()
	if ShopController.IsOpen() then
		ShopController.Close()
	else
		ShopController.Open()
	end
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
	if not ui.offer then
		return
	end
	local tokens = tonumber(view.revives) or 0
	ui.offer.Body.Text = tokens > 0
			and ("Use 1 of your %d revive tokens to return at 60%% gauge. One revive per match."):format(tokens)
		or "Return to the table at 60% gauge. One revive per match."
	local price = Config.Products.Revive.price
	ui.offer.Revive.Text = tokens > 0 and "Use token" or ("Revive  %s %d"):format(ROBUX, price)
	Kit.Show(ui.offer)
	if Kit.IsGamepad() then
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
	if reviveBusy or not Remotes or not Remotes.RequestRevive then
		return
	end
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
			ShopController.ShowToast(REVIVE_ERRORS[code] or "Couldn't revive right now", "Error")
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
	local root = gui:WaitForChild("Root")
	local win = root:WaitForChild("Window")
	ui.window = win
	ui.backdrop = root:WaitForChild("Backdrop")
	ui.tabs = win:WaitForChild("Tabs")
	ui.content = win:WaitForChild("Content")
	ui.template = win:WaitForChild("RowTemplate")
	ui.section = win:WaitForChild("SectionTemplate")
	ui.note = win:WaitForChild("NoteTemplate")
	ui.glimmer = win:WaitForChild("Header"):WaitForChild("Glimmer")
	ui.close = win.Header:WaitForChild("Close")
	ui.toast = root:WaitForChild("Toast")
	ui.offer = root:WaitForChild("ReviveOffer")
	-- Hands tab (Monetization v2): built in Studio; recreate if an older ShopGui lacks it.
	if not ui.tabs:FindFirstChild("Hands") and ui.tabs:FindFirstChild("Items") then
		local h = ui.tabs.Items:Clone()
		h.Name = "Hands"
		h.Text = "Hands"
		h.Parent = ui.tabs
	end
	for i, name in TAB_ORDER do
		local b = ui.tabs:FindFirstChild(name)
		if b then
			b.LayoutOrder = i
			b.Size = UDim2.new(1 / #TAB_ORDER, -6, 1, 0)
		end
	end
	gui.Enabled = true
	win.Visible = false
	ui.backdrop.Visible = false
	ui.offer.Visible = false
	ui.toast.Visible = false
end

function ShopController.Start()
	if not gui then
		return
	end
	local okR, r = pcall(require, Shared:WaitForChild("Remotes"))
	if okR then
		Remotes = r
	end
	Kit.Register(gui)

	ui.close.Activated:Connect(function()
		sfx("Click")
		ShopController.Close()
	end)
	ui.backdrop.Activated:Connect(ShopController.Close)
	-- Getting seated at a table (e.g. Solo started from the play menu) must never leave the
	-- shop covering the match.
	player:GetAttributeChangedSignal("TableId"):Connect(function()
		local tid = player:GetAttribute("TableId")
		if type(tid) == "string" and tid ~= "" and ShopController.IsOpen() then
			ShopController.Close()
		end
	end)
	for _, name in TAB_ORDER do
		local b = ui.tabs:FindFirstChild(name)
		if b then
			b.Activated:Connect(function()
				sfx("Click")
				setTab(name)
			end)
		end
	end

	ui.offer.Revive.Activated:Connect(onReviveClicked)
	ui.offer.Dismiss.Activated:Connect(function()
		ShopController.HideReviveOffer(false)
	end)
	ui.offer.Close.Activated:Connect(function()
		ShopController.HideReviveOffer(false)
	end)

	-- Gamepad: B closes, bumpers switch tabs (UI navigation only; gameplay uses the IAS).
	UserInputService.InputBegan:Connect(function(input)
		if input.KeyCode == Enum.KeyCode.ButtonB then
			if ui.offer.Visible then
				ShopController.HideReviveOffer(false)
			elseif ShopController.IsOpen() then
				ShopController.Close()
			end
		elseif ShopController.IsOpen() and (input.KeyCode == Enum.KeyCode.ButtonL1 or input.KeyCode == Enum.KeyCode.ButtonR1) then
			local idx = table.find(TAB_ORDER, currentTab) or 1
			idx += input.KeyCode == Enum.KeyCode.ButtonR1 and 1 or -1
			setTab(TAB_ORDER[(idx - 1) % #TAB_ORDER + 1])
		end
	end)

	if Remotes and Remotes.ProfileSync then
		Remotes.ProfileSync.OnClientEvent:Connect(applyView)
	end
	player:GetAttributeChangedSignal("Glimmer"):Connect(function()
		if ShopController.IsOpen() then
			ui.glimmer.Text = GEM .. " " .. Kit.Comma(glimmer())
			if currentTab == "Upgrades" then
				renderContent()
			end
		end
	end)

	MarketplaceService.PromptGamePassPurchaseFinished:Connect(function(plr, passId, purchased)
		if plr ~= player or not purchased then
			return
		end
		for key, pass in Config.Passes do
			if pass.id == passId and not Config.IsPlaceholderId(passId) then
				view.passes[key] = true
			end
		end
		ShopController.ShowToast("Pass unlocked!", "Reward")
		if ShopController.IsOpen() then
			renderContent()
		end
	end)
	MarketplaceService.PromptProductPurchaseFinished:Connect(function(userId, _productId, purchased)
		if userId == player.UserId and purchased then
			ShopController.HideReviveOffer(false)
			refreshProfile()
		end
	end)

	renderTabs()
	refreshProfile()
	ShopController._StartOfferCard()
	-- Become Rosie state changes (purchase, pending token, became / stopped being Rosie): refresh the card
	task.spawn(function()
		local rui = rosieUI()
		if rui and rui.Changed then
			local lastKey = ""
			rui.Changed:Connect(function()
				-- only when the card itself changes: a full re-render recreates the row (and can eat a click)
				local st = rui.GetButtonState()
				local key = tostring(st.text) .. "|" .. tostring(st.enabled) .. "|" .. tostring(st.shopVisible) .. "|" .. tostring(st.owned)
				if key == lastKey then
					return
				end
				lastKey = key
				if ShopController.IsOpen() and currentTab == "Items" then
					task.defer(renderContent)
				end
			end)
		end
	end)
end

------------------------------------------------------------------------
-- Starter Pack offer card (lobby, once per session, dismissible, no timers)
------------------------------------------------------------------------
local offer = { card = nil :: Frame?, dismissed = false, shown = false }

local function lobbySheetOpen(): boolean
	local pg = player:FindFirstChild("PlayerGui")
	local lg = pg and pg:FindFirstChild("LobbyGui")
	local root = lg and lg:FindFirstChild("Root")
	local scrim = root and root:FindFirstChild("Scrim")
	return scrim ~= nil and scrim:IsA("GuiObject") and scrim.Visible
end

local function buildOfferCard(): Frame
	local p = Config.Products.StarterPack
	local card = Instance.new("Frame")
	card.Name = "StarterOffer"
	card.AnchorPoint = Vector2.new(0, 1)
	card.Position = UDim2.new(0, 16, 1, -16)
	card.Size = UDim2.fromOffset(316, 142)
	card.BackgroundColor3 = C.Ink
	card.BackgroundTransparency = Theme.Transparency.Panel
	card.Visible = false
	local corner = Instance.new("UICorner")
	corner.CornerRadius = Theme.Corner
	corner.Parent = card
	local stroke = Instance.new("UIStroke")
	stroke.Color = C.Pink
	stroke.Thickness = 1.5
	stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	stroke.Parent = card
	local os = Instance.new("UIScale")
	os.Name = "OpenScale"
	os.Parent = card
	local function label(name, text, font, size, color, pos, sz)
		local l = Instance.new("TextLabel")
		l.Name = name
		l.BackgroundTransparency = 1
		l.Text = text
		l.FontFace = font
		l.TextSize = size
		l.TextColor3 = color
		l.TextXAlignment = Enum.TextXAlignment.Left
		l.TextWrapped = true
		l.Position = pos
		l.Size = sz
		l.Parent = card
		return l
	end
	label("Title", "🎁 Starter Pack", Theme.Font.Title, 22, C.White, UDim2.fromOffset(16, 12), UDim2.new(1, -72, 0, 28))
	label("Body", ("%d revives · %s Glimmer · Velvet Night hands"):format(p and p.revives or 3, Kit.Comma(p and p.glimmer or 1500)),
		Theme.Font.Body, 14, C.Muted, UDim2.fromOffset(16, 42), UDim2.new(1, -32, 0, 36))
	local view = Instance.new("TextButton")
	view.Name = "View"
	view.AnchorPoint = Vector2.new(0, 1)
	view.Position = UDim2.new(0, 16, 1, -12)
	view.Size = UDim2.new(1, -32, 0, 48)
	view.BackgroundColor3 = C.Pink
	view.Text = (p and not Config.IsPlaceholderId(p.id)) and ("See the pack  %s %d"):format(ROBUX, p.price) or "See the pack"
	view.FontFace = Theme.Font.Bold
	view.TextSize = 17
	view.TextColor3 = C.White
	view.Parent = card
	local vc = Instance.new("UICorner")
	vc.CornerRadius = Theme.CornerSmall
	vc.Parent = view
	local close = Instance.new("TextButton")
	close.Name = "Close"
	close.AnchorPoint = Vector2.new(1, 0)
	close.Position = UDim2.new(1, -8, 0, 8)
	close.Size = UDim2.fromOffset(44, 44)
	close.BackgroundTransparency = 1
	close.Text = "X"
	close.FontFace = Theme.Font.Bold
	close.TextSize = 18
	close.TextColor3 = C.Muted
	close.Parent = card
	view.Activated:Connect(function()
		sfx("Click")
		offer.dismissed = true
		card.Visible = false
		ShopController.Open("Items")
	end)
	close.Activated:Connect(function()
		sfx("Click")
		offer.dismissed = true
		card.Visible = false
	end)
	return card
end

function ShopController._StartOfferCard()
	if offer.card or not gui then
		return
	end
	local card = buildOfferCard()
	card.Parent = gui:FindFirstChild("Root") or gui
	offer.card = card
	task.spawn(function()
		while card.Parent and not offer.dismissed do
			local m = view.monetization
			local owned = type(m) == "table" and m.starterPack == true
			if owned or seated() then
				-- owning it, or starting a match, retires the card for this session
				if offer.shown or owned then
					offer.dismissed = true
				end
				card.Visible = false
			else
				local canShow = type(m) == "table" and player:GetAttribute("DataLoaded") ~= false
					and not ShopController.IsOpen() and not lobbySheetOpen() and not ui.offer.Visible
				if canShow and not card.Visible then
					offer.shown = true
					Kit.Show(card)
				elseif not canShow and card.Visible then
					card.Visible = false
				end
			end
			task.wait(0.5)
		end
		card.Visible = false
	end)
end

return ShopController
