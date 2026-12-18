-- MonetizationService (owner: Agent C). All purchases are deterministic (no paid random items).
--
-- PUBLIC API (see Shared.CONTRACT section 5):
--   HasPass(player, passKey, mode?) -> boolean   effective ownership; false for id 0 and at Ranked tables
--                                                (mode defaults to the player's current table mode).
--   OwnsPass(player, passKey) -> boolean          raw ownership (shop display), ignores Ranked.
--   GetPasses(player) -> {[passKey]: boolean}     raw ownership map (for ProfileView.passes).
--   PromptProduct(player, productKey) -> boolean  false (+ "Coming soon" toast) for placeholder ids.
--   PromptPass(player, passKey) -> boolean
--   ArePaidRandomItemsRestricted(player) -> boolean   PolicyService check (fails closed = true).
--   TryRevive(player) -> Result                   same logic as the RequestRevive remote.
--   Monetization v2 (Agent M; CONTRACT section 8 "Monetization v2"):
--   AdRevivesLeft(player) -> number               rewarded-ad revives left today (UTC day)
--   RequestRewardedAd(player) -> Result           lobby only; shows the ad SERVER side (AdService)
--   ShopAction(player, action, arg?) -> Result    BuyHandSkin(key) | EquipHandSkin(key) | BuyStarterPack |
--                                                 SubscribeLabPass | ClaimLabPass
--   HasSubscription(player, subKey) -> boolean    cached GetUserSubscriptionStatusAsync ("LabPass")
--   GetViewExtras(player, profile) -> table       ProfileView.monetization (DataService.BuildView)
--   Player attributes written: EquippedHandSkin (string, "" = avatar's own), LabPass (boolean).
--
-- Rosie queue skips (Agent S): QueueBoost / QueueFront receipts add a token to profile.queueTokens inside the
-- same Update as the receipt id; RosieQueueService.OnQueueProductGranted then spends it if it helps.
--
-- Become Rosie (Agent S): the BecomeRosie receipt adds 1 to profile.rosiePending inside the same Update as the
-- receipt id; after the save BecomeRosieService.OnPurchase(player) decides (activate now / when back in the lobby /
-- "saved for later"). A human Rosie never gets a revive (reviveBlocker "HostNoRevive": nothing is prompted).
--
-- ProcessReceipt: single handler, idempotent. PurchaseId is appended to
-- profile.processedReceipts in the SAME DataService.Update as the grant, and
-- PurchaseGranted is returned only after the profile is saved (DataService.SaveNow
-- if present; otherwise Update is trusted per CONTRACT).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local Config = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Config"))

local MonetizationService = {}

local PROFILE_WAIT = 10
local REVIVE_MODES = { Casual = true, Solo = true, Private = true, Bots = true } -- Ranked never
local LIVE_STATES = { Intro = true, Reveal = true, Picking = true, DrinkReveal = true, Settle = true }

-- Injectable dependencies (tests replace these with fakes via _setDeps).
local deps = {
	Players = Players,
	MarketplaceService = game:GetService("MarketplaceService"),
	AdService = game:GetService("AdService"),
	now = os.time, -- tests may replace (UTC day = floor(now() / 86400))
	PolicyService = game:GetService("PolicyService"),
	DataService = nil,
	CurrencyService = nil,
	GaugeService = nil,
	Remotes = nil,
	TablesFolder = nil,
}

local passCache: { [Player]: { [string]: boolean } } = {}
local policyCache: { [Player]: any } = {}
local reviveMatchKey: { [Player]: string } = {} -- match the player already used a revive in
local lastReviveCall: { [Player]: number } = {}
local warned: { [string]: boolean } = {}
local subActive: { [Player]: { [string]: boolean } } = {} -- subscription key -> IsSubscribed (cached)
local adBusy: { [Player]: boolean } = {}
local lastShopCall: { [Player]: number } = {}

-- Enum lookups that must never error (older engines / fake receipts in tests).
local function enumItem(enumName: string, item: string): EnumItem?
	local ok, v = pcall(function()
		return (Enum :: any)[enumName][item]
	end)
	return ok and v or nil
end
local AD_REWARD_CHANNEL = enumItem("ProductPurchaseChannel", "AdReward")

local productById: { [number]: string } = {}
local passById: { [number]: string } = {}

------------------------------------------------------------------------
-- helpers
------------------------------------------------------------------------
local function warnOnce(key: string, msg: string)
	if warned[key] then return end
	warned[key] = true
	warn("[MonetizationService] " .. msg)
end

local function rebuildIdMaps()
	table.clear(productById)
	table.clear(passById)
	for key, p in Config.Products do
		if not Config.IsPlaceholderId(p.id) then productById[p.id] = key end
	end
	for key, p in Config.Passes do
		if not Config.IsPlaceholderId(p.id) then passById[p.id] = key end
	end
end

local function notify(player: Player, kind: string, text: string)
	local remotes = deps.Remotes
	local ev = remotes and remotes.Notify
	if ev and typeof(player) == "Instance" and player:IsA("Player") then
		pcall(ev.FireClient, ev, player, kind, text)
	elseif type(player) == "table" and player._notifications then -- test fake
		table.insert(player._notifications, { kind, text })
	end
end

local function lazyServer(name: string)
	if deps[name] then return deps[name] end
	local server = ServerScriptService:FindFirstChild("Server")
	local mod = server and server:FindFirstChild(name)
	if mod then
		local ok, result = pcall(require, mod)
		if ok then deps[name] = result end
	end
	return deps[name]
end

local function getProfile(player)
	local ds = lazyServer("DataService")
	if not ds then return nil end
	local profile = ds.GetProfile and ds.GetProfile(player)
	if not profile and ds.WaitForProfile then
		profile = ds.WaitForProfile(player, PROFILE_WAIT)
	end
	return profile
end

local function attr(player, name)
	if typeof(player) == "Instance" then return player:GetAttribute(name) end
	return player.attributes and player.attributes[name]
end

-- Returns the table instance (or fake) the player sits at, if any.
local function getTable(player)
	local tableId = attr(player, "TableId")
	if type(tableId) ~= "string" or tableId == "" then return nil, nil end
	local folder = deps.TablesFolder or workspace:FindFirstChild("Tables")
	local t = folder and folder:FindFirstChild(tableId)
	if not t and not deps.TablesFolder then
		-- Solo bars live in Workspace.SoloBars (model name = TableId).
		local bars = workspace:FindFirstChild("SoloBars")
		t = bars and bars:FindFirstChild(tableId)
		if not t then
			-- Rosie's lobby bars: Workspace.RosieBars.Bar<n> with attribute TableId = "RosieBar<n>".
			local rosie = workspace:FindFirstChild("RosieBars")
			if rosie then
				for _, m in rosie:GetChildren() do
					if m:GetAttribute("TableId") == tableId then t = m break end
				end
			end
		end
	end
	return t, tableId
end

local function tableAttr(t, name)
	if t == nil then return nil end
	if typeof(t) == "Instance" then return t:GetAttribute(name) end
	return t.attributes and t.attributes[name]
end

local function currentMode(player): string?
	local t = getTable(player)
	return tableAttr(t, "Mode")
end

-- Match identity for the 1-revive-per-match rule. Prefers a table "MatchId" attribute
-- (requested from Agent A); falls back to TableId (reset when the player leaves the table).
local function matchKey(player): string?
	local t, tableId = getTable(player)
	if not tableId then return nil end
	return tableId .. "#" .. tostring(tableAttr(t, "MatchId") or "")
end

------------------------------------------------------------------------
-- PolicyService (future-proofing: nothing random is sold today)
------------------------------------------------------------------------
function MonetizationService.ArePaidRandomItemsRestricted(player): boolean
	local cached = policyCache[player]
	if cached == nil then
		local ok, info = pcall(function()
			return deps.PolicyService:GetPolicyInfoForPlayerAsync(player)
		end)
		if not ok or type(info) ~= "table" then
			return true -- fail closed, do not cache so we retry later
		end
		cached = info
		policyCache[player] = info
	end
	return cached.ArePaidRandomItemsRestricted == true
end

------------------------------------------------------------------------
-- Game passes
------------------------------------------------------------------------
local function refreshPasses(player)
	local owned = passCache[player] or {}
	passCache[player] = owned
	for key, pass in Config.Passes do
		if Config.IsPlaceholderId(pass.id) then
			owned[key] = false
			warnOnce("pass:" .. key, ("pass %s has placeholder id 0 (see PLACEHOLDERS_TODO.md)"):format(key))
		elseif not owned[key] then
			local ok, result = pcall(function()
				return deps.MarketplaceService:UserOwnsGamePassAsync(player.UserId, pass.id)
			end)
			if ok then
				owned[key] = result == true
			else
				warn(("[MonetizationService] UserOwnsGamePassAsync(%s) failed: %s"):format(key, tostring(result)))
			end
		end
	end
	return owned
end

function MonetizationService.OwnsPass(player, passKey: string): boolean
	local pass = Config.Passes[passKey]
	if not pass or Config.IsPlaceholderId(pass.id) then return false end
	local owned = passCache[player]
	return owned ~= nil and owned[passKey] == true
end

function MonetizationService.HasPass(player, passKey: string, mode: string?): boolean
	local m = mode or currentMode(player)
	if m == "Ranked" and not Config.Ranked.ALLOW_PASSES then return false end
	local pass = Config.Passes[passKey]
	if pass and pass.casualOnly and m ~= nil and not REVIVE_MODES[m] then return false end
	return MonetizationService.OwnsPass(player, passKey)
end

function MonetizationService.GetPasses(player): { [string]: boolean }
	local out = {}
	for key in Config.Passes do
		out[key] = MonetizationService.OwnsPass(player, key)
	end
	return out
end

local function syncProfile(player)
	local ds = lazyServer("DataService")
	if ds and type(ds.Sync) == "function" then
		pcall(ds.Sync, player)
	end
end

------------------------------------------------------------------------
-- Prompts (placeholder ids never prompt, never error)
------------------------------------------------------------------------
function MonetizationService.PromptProduct(player, productKey: string): boolean
	local product = Config.Products[productKey]
	if not product then
		warnOnce("unknown:" .. tostring(productKey), "unknown product key " .. tostring(productKey))
		return false
	end
	if Config.IsPlaceholderId(product.id) then
		warnOnce("product:" .. productKey, ("product %s has placeholder id 0; prompt skipped"):format(productKey))
		notify(player, "Info", "Coming soon")
		return false
	end
	local ok, err = pcall(function()
		deps.MarketplaceService:PromptProductPurchase(player, product.id)
	end)
	if not ok then warn("[MonetizationService] PromptProductPurchase failed: " .. tostring(err)) end
	return ok
end

function MonetizationService.PromptPass(player, passKey: string): boolean
	local pass = Config.Passes[passKey]
	if not pass then return false end
	if Config.IsPlaceholderId(pass.id) then
		warnOnce("pass:" .. passKey, ("pass %s has placeholder id 0; prompt skipped"):format(passKey))
		notify(player, "Info", "Coming soon")
		return false
	end
	if MonetizationService.OwnsPass(player, passKey) then return false end
	local ok, err = pcall(function()
		deps.MarketplaceService:PromptGamePassPurchase(player, pass.id)
	end)
	if not ok then warn("[MonetizationService] PromptGamePassPurchase failed: " .. tostring(err)) end
	return ok
end

------------------------------------------------------------------------
-- Revive
------------------------------------------------------------------------
-- Returns nil if the player may be revived right now, else an error code.
local function reviveBlocker(player): string?
	if attr(player, "IsHostRosie") == true then return "HostNoRevive" end
	if attr(player, "KnockedOut") ~= true then return "NotKnockedOut" end
	local t = getTable(player)
	if not t then return "NotSeated" end
	local mode = tableAttr(t, "Mode")
	if mode == "Ranked" and not Config.Ranked.ALLOW_REVIVES then return "RankedNoRevive" end
	if mode ~= nil and not REVIVE_MODES[mode] then return "ModeNoRevive" end
	local state = tableAttr(t, "State")
	if state ~= nil and not LIVE_STATES[state] then return "MatchNotLive" end
	if reviveMatchKey[player] ~= nil and reviveMatchKey[player] == matchKey(player) then
		return "AlreadyRevived"
	end
	return nil
end

local function callReviveApi(player): boolean
	-- Requested contract (Agent A): GaugeService.Revive(player, gaugeFraction) -> boolean.
	local gs = lazyServer("GaugeService")
	local fn = gs and (gs.Revive or gs.RevivePlayer)
	if type(fn) ~= "function" then
		warnOnce("reviveApi", "GaugeService.Revive(player, fraction) not available yet")
		return false
	end
	local ok, result = pcall(fn, player, Config.Revive.RETURN_GAUGE_FRACTION)
	return ok and result ~= false
end

-- Consumes one owned revive token and revives. Assumes eligibility checked.
local function useToken(player): (boolean, string?)
	local ds = lazyServer("DataService")
	if not ds then return false, "DataUnavailable" end
	local consumed = false
	local ok = ds.Update(player, function(profile)
		if (profile.revives or 0) > 0 then
			profile.revives -= 1
			consumed = true
		end
	end)
	if not ok or not consumed then return false, "NoToken" end
	if callReviveApi(player) then
		reviveMatchKey[player] = matchKey(player) or "?"
		notify(player, "Reward", "Revived! Back in the brew.")
		return true, nil
	end
	-- Refund the token if the gameplay side refused.
	ds.Update(player, function(profile)
		profile.revives = (profile.revives or 0) + 1
	end)
	return false, "ReviveFailed"
end

function MonetizationService.TryRevive(player)
	local blocker = reviveBlocker(player)
	if blocker then return { ok = false, err = blocker } end
	local profile = getProfile(player)
	if not profile then return { ok = false, err = "DataUnavailable" } end
	if (profile.revives or 0) > 0 then
		local ok, err = useToken(player)
		return { ok = ok, err = err, data = { usedToken = ok } }
	end
	if Config.IsPlaceholderId(Config.Products.Revive.id) then
		-- No Notify here: the caller (ShopController) shows "Coming soon" from err.
		warnOnce("product:Revive", "product Revive has placeholder id 0; prompt skipped")
		return { ok = false, err = "ComingSoon" }
	end
	MonetizationService.PromptProduct(player, "Revive")
	return { ok = true, data = { prompted = true } }
end

------------------------------------------------------------------------
-- Monetization v2: rewarded ads, Starter Pack, hand skins, Lab Pass
------------------------------------------------------------------------
local function utcDay(): number
	return math.floor(deps.now() / 86400)
end

local function adCountToday(profile): number
	local a = profile and profile.adRewards
	if type(a) ~= "table" or a.day ~= utcDay() then return 0 end
	return tonumber(a.count) or 0
end

local function liveProfile(player)
	local ds = lazyServer("DataService")
	return ds and ds.GetProfile and ds.GetProfile(player) or nil
end

function MonetizationService.AdRevivesLeft(player): number
	return math.max(0, Config.Ads.REWARDED_REVIVE_PER_DAY - adCountToday(liveProfile(player)))
end

local function adsConfigured(): boolean
	if Config.Ads.COMING_SOON then return false end
	local p = Config.Products[Config.Ads.REWARD_PRODUCT]
	return p ~= nil and not Config.IsPlaceholderId(p.id)
end

function MonetizationService.HasSubscription(player, subKey: string): boolean
	local s = subActive[player]
	return s ~= nil and s[subKey] == true
end

-- Does the player own (may equip) this hand skin?
local function ownsSkin(player, profile, skin): boolean
	if not skin then return false end
	if skin.key == "Default" then return true end
	if skin.subscription then
		return MonetizationService.HasSubscription(player, skin.subscription)
	end
	return skin.cosmetic ~= nil and profile ~= nil and type(profile.cosmetics) == "table"
		and profile.cosmetics[skin.cosmetic] == true
end

-- Effective equipped skin key ("" = the avatar's own look), validated against ownership.
local function effectiveSkin(player, profile): string
	local key = profile and type(profile.equipped) == "table" and profile.equipped.handSkin or nil
	local skin = Config.GetHandSkin(key)
	if skin and skin.key ~= "Default" and ownsSkin(player, profile, skin) then
		return skin.key
	end
	return ""
end

local function refreshSkinAttr(player)
	if typeof(player) ~= "Instance" or not player:IsA("Player") then return end
	local profile = liveProfile(player)
	if not profile then return end
	local eff = effectiveSkin(player, profile)
	if player:GetAttribute("EquippedHandSkin") ~= eff then
		player:SetAttribute("EquippedHandSkin", eff)
	end
end

local function refreshSubscriptions(player)
	if typeof(player) ~= "Instance" or not player.Parent then return end
	subActive[player] = subActive[player] or {}
	for key, sub in Config.Subscriptions do
		local active = false
		if Config.IsPlaceholderSubscription(sub.id) then
			warnOnce("sub:" .. key, ("subscription %s has placeholder id \"\"; shop shows 'Coming soon'"):format(key))
		else
			local ok, res = pcall(function()
				return deps.MarketplaceService:GetUserSubscriptionStatusAsync(player, sub.id)
			end)
			if ok and type(res) == "table" then
				active = res.IsSubscribed == true
			else
				warn(("[MonetizationService] GetUserSubscriptionStatusAsync(%s) failed: %s"):format(key, tostring(res)))
				active = subActive[player][key] == true -- keep the last known state
			end
		end
		if not player.Parent then return end
		subActive[player][key] = active
	end
	player:SetAttribute("LabPass", MonetizationService.HasSubscription(player, "LabPass"))
	refreshSkinAttr(player)
	syncProfile(player)
end

-- Currency-type subscription benefit: only while the CURRENT cycle is paid (not during the renewal
-- grace period, per the subscriptions guide).
local function subscriptionCyclePaid(player, subKey: string): boolean
	local sub = Config.Subscriptions[subKey]
	if not sub or Config.IsPlaceholderSubscription(sub.id) then return false end
	local ok, hist = pcall(function()
		return deps.MarketplaceService:GetUserSubscriptionPaymentHistoryAsync(player, sub.id)
	end)
	if not ok or type(hist) ~= "table" or hist[1] == nil then return false end
	local e = hist[1]
	if e.PaymentStatus ~= enumItem("SubscriptionPaymentStatus", "Paid") then return false end
	local endT = e.CycleEndTime
	return typeof(endT) == "DateTime" and endT.UnixTimestamp > deps.now()
end

function MonetizationService.GetViewExtras(player, profile)
	profile = profile or liveProfile(player)
	if not profile then return nil end
	local labSub = Config.Subscriptions.LabPass
	local labOn = MonetizationService.HasSubscription(player, "LabPass")
	local lp = type(profile.labPass) == "table" and profile.labPass or {}
	return {
		adsEnabled = adsConfigured(),
		adRevivesLeft = math.max(0, Config.Ads.REWARDED_REVIVE_PER_DAY - adCountToday(profile)),
		adRevivesMax = Config.Ads.REWARDED_REVIVE_PER_DAY,
		starterPack = profile.starterPack == true,
		handSkin = effectiveSkin(player, profile),
		labPass = {
			available = labSub ~= nil and not Config.IsPlaceholderSubscription(labSub.id),
			active = labOn,
			canClaim = labOn and lp.day ~= utcDay(),
		},
	}
end

function MonetizationService.RequestRewardedAd(player)
	if not adsConfigured() then return { ok = false, err = "ComingSoon" } end
	local tid = attr(player, "TableId")
	if type(tid) == "string" and tid ~= "" then return { ok = false, err = "InMatch" } end -- lobby only
	local profile = liveProfile(player)
	if not profile then return { ok = false, err = "NotLoaded" } end
	if MonetizationService.AdRevivesLeft(player) <= 0 then
		return { ok = false, err = "DailyLimit", data = { left = 0 } }
	end
	if adBusy[player] then return { ok = false, err = "Busy" } end
	adBusy[player] = true
	local product = Config.Products[Config.Ads.REWARD_PRODUCT]
	local done, ok, result = false, false, nil
	task.spawn(function()
		ok, result = pcall(function()
			local reward = deps.AdService:CreateAdRewardFromDevProductId(product.id)
			local placement = Config.Ads.REVIVE_PLACEMENT_ID
			if not Config.IsPlaceholderId(placement) then
				return deps.AdService:ShowRewardedVideoAdAsync(player, reward, placement)
			end
			return deps.AdService:ShowRewardedVideoAdAsync(player, reward)
		end)
		done = true
	end)
	-- Never leave the player (or the button) stuck: e.g. ads not enabled for the universe can hang the call.
	-- A late completion still grants through ProcessReceipt.
	local t0 = os.clock()
	while not done and os.clock() - t0 < (Config.Ads.SHOW_TIMEOUT or 75) and player.Parent do
		task.wait(0.25)
	end
	adBusy[player] = nil
	if not done then
		warnOnce("adTimeout", "ShowRewardedVideoAdAsync did not return in time (are rewarded video ads enabled in Creator Hub?)")
		return { ok = false, err = "AdFailed" }
	end
	if not ok then
		warn("[MonetizationService] rewarded ad failed: " .. tostring(result))
		return { ok = false, err = "AdFailed" }
	end
	-- The reward itself arrives through ProcessReceipt (ProductPurchaseChannel.AdReward).
	return { ok = true, data = {
		result = tostring(result),
		completed = result == enumItem("ShowAdResult", "ShowCompleted"),
		left = MonetizationService.AdRevivesLeft(player),
	} }
end

local function viewOf(player)
	local ds = lazyServer("DataService")
	return ds and ds.BuildView and ds.BuildView(player) or nil
end

local function logEconomy(player, flow: string, amount: number, sku: string)
	local cs = lazyServer("CurrencyService")
	local an = lazyServer("Analytics")
	if cs and type(cs.LogEconomy) == "function" then
		local tx = an and an.TX and (flow == "Sink" and an.TX.Shop or an.TX.Gameplay) or nil
		pcall(cs.LogEconomy, player, flow, amount, tx, sku)
	end
	if cs and type(cs.RefreshAttribute) == "function" then pcall(cs.RefreshAttribute, player) end
end

local SHOP_ACTIONS = {}

SHOP_ACTIONS.BuyHandSkin = function(player, key)
	local skin = Config.GetHandSkin(key)
	if not skin or type(skin.glimmer) ~= "number" or not skin.cosmetic then return { ok = false, err = "NotForSale" } end
	local ds = lazyServer("DataService")
	local cs = lazyServer("CurrencyService")
	local profile = liveProfile(player)
	if not ds or not cs or not profile then return { ok = false, err = "NotLoaded" } end
	if ownsSkin(player, profile, skin) then return { ok = false, err = "AlreadyOwned" } end
	if (profile.glimmer or 0) < skin.glimmer then return { ok = false, err = "NotEnoughGlimmer" } end
	local bought = ds.Update(player, function(p)
		p.cosmetics = p.cosmetics or {}
		if p.cosmetics[skin.cosmetic] then return false end
		if not cs.SpendInProfile(p, skin.glimmer) then return false end
		p.cosmetics[skin.cosmetic] = true
		p.equipped = p.equipped or {}
		p.equipped.handSkin = skin.key -- wear it right away
	end)
	if not bought then return { ok = false, err = "Failed" } end
	logEconomy(player, "Sink", skin.glimmer, skin.cosmetic)
	refreshSkinAttr(player)
	return { ok = true, data = viewOf(player) }
end

SHOP_ACTIONS.EquipHandSkin = function(player, key)
	local skin = Config.GetHandSkin(key)
	if not skin then return { ok = false, err = "BadArgs" } end
	local ds = lazyServer("DataService")
	local profile = liveProfile(player)
	if not ds or not profile then return { ok = false, err = "NotLoaded" } end
	if not ownsSkin(player, profile, skin) then
		return { ok = false, err = skin.subscription and "NeedsLabPass" or "NotOwned" }
	end
	local ok = ds.Update(player, function(p)
		p.equipped = p.equipped or {}
		p.equipped.handSkin = skin.key
	end)
	if not ok then return { ok = false, err = "Failed" } end
	refreshSkinAttr(player)
	return { ok = true, data = viewOf(player) }
end

SHOP_ACTIONS.BuyStarterPack = function(player)
	local profile = liveProfile(player)
	if not profile then return { ok = false, err = "NotLoaded" } end
	if profile.starterPack == true then return { ok = false, err = "AlreadyOwned" } end
	if Config.IsPlaceholderId(Config.Products.StarterPack.id) then
		warnOnce("product:StarterPack", "product StarterPack has placeholder id 0; prompt skipped")
		return { ok = false, err = "ComingSoon" }
	end
	local prompted = MonetizationService.PromptProduct(player, "StarterPack")
	return { ok = prompted, err = (not prompted) and "Failed" or nil, data = { prompted = prompted } }
end

SHOP_ACTIONS.SubscribeLabPass = function(player)
	local sub = Config.Subscriptions.LabPass
	if not sub or Config.IsPlaceholderSubscription(sub.id) then return { ok = false, err = "ComingSoon" } end
	if MonetizationService.HasSubscription(player, "LabPass") then return { ok = false, err = "AlreadyActive" } end
	local ok, err = pcall(function()
		deps.MarketplaceService:PromptSubscriptionPurchase(player, sub.id)
	end)
	if not ok then
		warn("[MonetizationService] PromptSubscriptionPurchase failed: " .. tostring(err))
		return { ok = false, err = "Failed" }
	end
	return { ok = true, data = { prompted = true } }
end

SHOP_ACTIONS.ClaimLabPass = function(player)
	local sub = Config.Subscriptions.LabPass
	if not sub or Config.IsPlaceholderSubscription(sub.id) then return { ok = false, err = "ComingSoon" } end
	if not MonetizationService.HasSubscription(player, "LabPass") then return { ok = false, err = "NotSubscribed" } end
	local ds = lazyServer("DataService")
	local cs = lazyServer("CurrencyService")
	local profile = liveProfile(player)
	if not ds or not cs or not profile then return { ok = false, err = "NotLoaded" } end
	local today = utcDay()
	if type(profile.labPass) == "table" and profile.labPass.day == today then
		return { ok = false, err = "AlreadyClaimed" }
	end
	if not subscriptionCyclePaid(player, "LabPass") then return { ok = false, err = "PaymentPending" } end
	local amount = sub.DAILY_GLIMMER or 200
	local ok = ds.Update(player, function(p)
		p.labPass = type(p.labPass) == "table" and p.labPass or {}
		if p.labPass.day == today then return false end
		p.labPass.day = today
		cs.GrantInProfile(p, amount)
	end)
	if not ok then return { ok = false, err = "AlreadyClaimed" } end
	logEconomy(player, "Source", amount, "LabPassDaily")
	notify(player, "Reward", ("Lab Pass bonus: +%d Glimmer"):format(amount))
	return { ok = true, data = viewOf(player) }
end

function MonetizationService.ShopAction(player, action, arg)
	if type(action) ~= "string" or not SHOP_ACTIONS[action] then return { ok = false, err = "BadAction" } end
	if arg ~= nil and (type(arg) ~= "string" or #arg > 64) then return { ok = false, err = "BadArgs" } end
	return SHOP_ACTIONS[action](player, arg)
end

------------------------------------------------------------------------
-- Receipt processing
------------------------------------------------------------------------
local function hasReceipt(profile, purchaseId: string): boolean
	for _, id in profile.processedReceipts or {} do
		if id == purchaseId then return true end
	end
	return false
end

-- Pure grant applied INSIDE the DataService.Update transaction.
local function applyGrant(profile, product)
	if product.revives then
		profile.revives = (profile.revives or 0) + product.revives
	end
	if product.cosmetic then
		profile.cosmetics = profile.cosmetics or {}
		profile.cosmetics[product.cosmetic] = true
	end
	if product.starterPack then
		profile.starterPack = true
	end
	if product.becomeRosie then
		-- Become Rosie token; BecomeRosieService consumes it at morph time.
		profile.rosiePending = math.max(0, math.floor(tonumber(profile.rosiePending) or 0)) + 1
	end
	if product.queueToken == "boost" or product.queueToken == "front" then
		-- Rosie-queue skip: stored as a token; RosieQueueService spends it (now if queued, else on next join).
		local qt = type(profile.queueTokens) == "table" and profile.queueTokens or {}
		qt.boost = tonumber(qt.boost) or 0
		qt.front = tonumber(qt.front) or 0
		qt[product.queueToken] += 1
		profile.queueTokens = qt
	end
	if product.glimmer then
		local cs = lazyServer("CurrencyService")
		if cs and type(cs.ApplyToProfile) == "function" then
			-- Requested (Agent B): pure in-transaction credit that keeps CurrencyService the
			-- single Glimmer writer while staying atomic with the receipt record.
			cs.ApplyToProfile(profile, product.glimmer, "Purchase")
		else
			profile.glimmer = (profile.glimmer or 0) + product.glimmer
		end
	end
end

local function saveNow(player): boolean
	local ds = lazyServer("DataService")
	local fn = ds and (ds.SaveNow or ds.Save)
	if type(fn) ~= "function" then return true end -- CONTRACT: Update is the commit point
	local ok, result = pcall(fn, player)
	return ok and result ~= false
end

function MonetizationService.ProcessReceipt(receiptInfo)
	local NotYet = Enum.ProductPurchaseDecision.NotProcessedYet
	local Granted = Enum.ProductPurchaseDecision.PurchaseGranted

	local player = deps.Players:GetPlayerByUserId(receiptInfo.PlayerId)
	if not player then return NotYet end

	local productKey = productById[receiptInfo.ProductId]
	if not productKey then
		warn(("[MonetizationService] unknown ProductId %s; leaving unprocessed"):format(tostring(receiptInfo.ProductId)))
		return NotYet
	end
	local product = Config.Products[productKey]

	local profile = getProfile(player)
	if not profile then return NotYet end
	local ds = lazyServer("DataService")
	local purchaseId = tostring(receiptInfo.PurchaseId)

	-- Rewarded video ad (AdService) receipts count toward the daily ad limit; Robux purchases never do.
	local fromAd = AD_REWARD_CHANNEL ~= nil and receiptInfo.ProductPurchaseChannel == AD_REWARD_CHANNEL

	local granted = false
	local ok, updated = pcall(ds.Update, player, function(p)
		p.processedReceipts = p.processedReceipts or {}
		if hasReceipt(p, purchaseId) then return end -- duplicate: no second grant
		applyGrant(p, product)
		if fromAd then
			-- Always grant (the user watched the ad); the limit is enforced before an ad is shown.
			local today = utcDay()
			local a = p.adRewards
			if type(a) ~= "table" or a.day ~= today then
				a = { day = today, count = 0 }
			end
			a.count = (tonumber(a.count) or 0) + 1
			p.adRewards = a
		end
		table.insert(p.processedReceipts, purchaseId)
		local limit = Config.Data.RECEIPT_HISTORY
		while #p.processedReceipts > limit do
			table.remove(p.processedReceipts, 1)
		end
		granted = true
	end)
	if not ok or updated == false then return NotYet end
	if not saveNow(player) then return NotYet end -- receipt stays recorded in memory; retry re-saves

	if granted then
		syncProfile(player)
		if product.revives and productKey == "Revive" and reviveBlocker(player) == nil then
			task.spawn(useToken, player) -- token already granted+saved; auto-use it now
		elseif fromAd then
			local left = MonetizationService.AdRevivesLeft(player)
			notify(player, "Reward", ("Free revive added! %d ad revive%s left today."):format(left, left == 1 and "" or "s"))
		elseif product.queueToken then
			-- RosieQueueService applies the stored token (if the buyer is queued) and sends the toast.
			local rq = lazyServer("RosieQueueService")
			if rq and type(rq.OnQueueProductGranted) == "function" then
				task.spawn(rq.OnQueueProductGranted, player, product.queueToken)
			else
				notify(player, "Reward", "Queue skip saved for Rosie's Bar.")
			end
		elseif product.becomeRosie then
			local br = lazyServer("BecomeRosieService")
			if br and type(br.OnPurchase) == "function" then
				task.spawn(br.OnPurchase, player)
			else
				notify(player, "Reward", "Become Rosie saved! Use it from the Shop.")
			end
		elseif product.starterPack then
			notify(player, "Reward", "Starter Pack unlocked: 3 revives, 1,500 Glimmer and Velvet Night hands!")
		else
			notify(player, "Reward", "Purchase complete. Thank you!")
		end
	end
	return Granted
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------
function MonetizationService._setDeps(overrides)
	for k, v in overrides do deps[k] = v end
end

MonetizationService._refreshPasses = refreshPasses -- test hook

function MonetizationService._reset()
	table.clear(passCache)
	table.clear(policyCache)
	table.clear(reviveMatchKey)
	table.clear(warned)
	table.clear(subActive)
	table.clear(adBusy)
	rebuildIdMaps()
end

MonetizationService._refreshSubscriptions = refreshSubscriptions -- test hook
-- Studio test hook (DevHooks only): map a fake ProductId to a product key (nil key removes it).
function MonetizationService._mapProductForTest(productId: number, productKey: string?)
	productById[productId] = productKey
end
MonetizationService._refreshSkinAttr = refreshSkinAttr -- test hook

local function onPlayerAdded(player)
	task.spawn(function()
		refreshPasses(player)
		syncProfile(player)
	end)
	task.spawn(refreshSubscriptions, player)
	player:GetAttributeChangedSignal("TableId"):Connect(function()
		reviveMatchKey[player] = nil -- new table => new match
	end)
end

function MonetizationService.Init()
	rebuildIdMaps()
end

function MonetizationService.Start()
	local okR, remotes = pcall(require, ReplicatedStorage.Shared.Remotes)
	if okR then deps.Remotes = remotes end

	deps.MarketplaceService.ProcessReceipt = MonetizationService.ProcessReceipt -- the ONLY assignment

	deps.MarketplaceService.PromptGamePassPurchaseFinished:Connect(function(player, passId, purchased)
		local key = passById[passId]
		if purchased and key then
			passCache[player] = passCache[player] or {}
			passCache[player][key] = true
			syncProfile(player)
			notify(player, "Reward", "Pass unlocked. Thank you!")
		end
	end)

	if remotes and remotes.RequestRevive then
		remotes.RequestRevive.OnServerInvoke = function(player)
			local now = os.clock()
			if lastReviveCall[player] and now - lastReviveCall[player] < 1 then
				return { ok = false, err = "RateLimited" }
			end
			lastReviveCall[player] = now
			local ok, result = pcall(MonetizationService.TryRevive, player)
			if not ok then
				warn("[MonetizationService] TryRevive error: " .. tostring(result))
				return { ok = false, err = "Internal" }
			end
			return result
		end
	end

	-- One placeholder summary warning; per-key warnings are then suppressed.
	local missing = {}
	for key, p in Config.Products do
		if Config.IsPlaceholderId(p.id) then
			table.insert(missing, key)
			warned["product:" .. key] = true
		end
	end
	for key, p in Config.Passes do
		if Config.IsPlaceholderId(p.id) then
			table.insert(missing, key)
			warned["pass:" .. key] = true
		end
	end
	if #missing > 0 then
		table.sort(missing)
		warn(("[MonetizationService] %d placeholder IDs (prompts show 'Coming soon'): %s. See PLACEHOLDERS_TODO.md"):format(
			#missing, table.concat(missing, ", ")))
	end

	deps.Players.PlayerAdded:Connect(onPlayerAdded)
	for _, p in deps.Players:GetPlayers() do onPlayerAdded(p) end
	-- Monetization v2 remotes (validated + rate limited by RemoteGuard).
	local guard = lazyServer("RemoteGuard")
	if remotes and remotes.RequestRewardedAd then
		local function onAd(player)
			return MonetizationService.RequestRewardedAd(player)
		end
		if guard and guard.ConnectFunction then
			guard.ConnectFunction(remotes.RequestRewardedAd, "RequestRewardedAd", onAd)
		else
			remotes.RequestRewardedAd.OnServerInvoke = onAd
		end
	end
	if remotes and remotes.ShopAction then
		local function onShop(player, action, arg)
			local now = os.clock()
			if lastShopCall[player] and now - lastShopCall[player] < 0.4 then
				return { ok = false, err = "RateLimited" }
			end
			lastShopCall[player] = now
			return MonetizationService.ShopAction(player, action, arg)
		end
		if guard and guard.ConnectFunction then
			guard.ConnectFunction(remotes.ShopAction, "ShopAction", onShop)
		else
			remotes.ShopAction.OnServerInvoke = onShop
		end
	end

	-- Equipped hand skin attribute follows the profile (load, buy, equip, subscription changes).
	local ds = lazyServer("DataService")
	if ds and ds.OnProfileLoaded then
		ds.OnProfileLoaded:Connect(function(player) refreshSkinAttr(player) end)
	end
	if ds and ds.ProfileChanged then
		ds.ProfileChanged:Connect(function(player) refreshSkinAttr(player) end)
	end
	pcall(function()
		deps.Players.UserSubscriptionStatusChanged:Connect(function(player, subscriptionId)
			for _, sub in Config.Subscriptions do
				if sub.id == subscriptionId and not Config.IsPlaceholderSubscription(sub.id) then
					task.spawn(refreshSubscriptions, player)
					return
				end
			end
		end)
	end)
	pcall(function()
		deps.MarketplaceService.PromptSubscriptionPurchaseFinished:Connect(function(player, _subId, didTry)
			if didTry then
				task.delay(8, refreshSubscriptions, player) -- the purchase can take a moment to register
			end
		end)
	end)

	deps.Players.PlayerRemoving:Connect(function(p)
		subActive[p] = nil
		adBusy[p] = nil
		lastShopCall[p] = nil
		passCache[p] = nil
		policyCache[p] = nil
		reviveMatchKey[p] = nil
		lastReviveCall[p] = nil
	end)
end

return MonetizationService
