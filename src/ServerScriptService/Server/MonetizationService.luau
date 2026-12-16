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
local REVIVE_MODES = { Casual = true, Solo = true, Private = true } -- Ranked never
local LIVE_STATES = { Intro = true, Reveal = true, Picking = true, DrinkReveal = true, Settle = true }

-- Injectable dependencies (tests replace these with fakes via _setDeps).
local deps = {
	Players = Players,
	MarketplaceService = game:GetService("MarketplaceService"),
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

	local granted = false
	local ok, updated = pcall(ds.Update, player, function(p)
		p.processedReceipts = p.processedReceipts or {}
		if hasReceipt(p, purchaseId) then return end -- duplicate: no second grant
		applyGrant(p, product)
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
	rebuildIdMaps()
end

local function onPlayerAdded(player)
	task.spawn(function()
		refreshPasses(player)
		syncProfile(player)
	end)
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
	deps.Players.PlayerRemoving:Connect(function(p)
		passCache[p] = nil
		policyCache[p] = nil
		reviveMatchKey[p] = nil
		lastReviveCall[p] = nil
	end)
end

return MonetizationService
