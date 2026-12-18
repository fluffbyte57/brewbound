-- DataService (owner: Agent B, Data/Economy).
-- Session-locked player profiles in DataStore "Profiles_v1", key "User_<UserId>",
-- written with UpdateAsync and {UserId} as userIds (RTBF). In-memory mock store when
-- Config.USE_MOCK_DATASTORE (resolved by Server.Main before Init).
--
-- PUBLIC API (dot calls; valid after Init):
--   DataService.GetProfile(player) -> Profile?          live table, READ ONLY for callers
--   DataService.WaitForProfile(player, timeout?) -> Profile?
--   DataService.IsLoaded(player) -> boolean
--   DataService.Update(player, fn(profileCopy) -> false?) -> boolean
--       fn runs on a deep copy; if it errors or returns false nothing changes. On success the
--       copy is committed, profile marked dirty, ProfileChanged fires, ProfileSync is queued.
--       Glimmer must only change via CurrencyService helpers (Add/Spend/GrantInProfile/SpendInProfile).
--   DataService.SaveNow(player) -> boolean               immediate UpdateAsync (keeps lock)
--   DataService.GrantReceipt(player, purchaseId, grantFn(profileCopy)) -> (granted: boolean, duplicate: boolean)
--       RECEIPT-SAFE PATH for MonetizationService.ProcessReceipt:
--         * if purchaseId is already in processedReceipts -> grantFn NOT run (duplicate = true)
--         * else grantFn + PurchaseId are committed in ONE in-memory commit (same document)
--         * then the profile is saved with UpdateAsync; granted = true ONLY if that save succeeded.
--       Return PurchaseGranted iff granted == true, otherwise NotProcessedYet.
--       Because grant and PurchaseId live in the same document they are always persisted
--       together, so a retry after a failed save never double-grants.
--       Player not in server / profile not loaded within 10 s -> (false, false).
--   DataService.HasProcessedReceipt(player, purchaseId) -> boolean
--   DataService.BuildView(player) -> ProfileView?   (passes from MonetizationService.GetPasses if present,
--       else HasPass per Config.Passes key; all pcall'd)
--   DataService.Sync(player)  refreshes Glimmer attribute (via CurrencyService) + queues ProfileSync
--   DataService.OnProfileLoaded:Connect(fn(player, profile))
--   DataService.ProfileChanged:Connect(fn(player, profile))
--   DataService.OnProfileReleased:Connect(fn(player))
--   Stats / leaderboards:
--   DataService.RecordMatchStats(player, {points, place, knockedOut, longestStreak?, biggestGulp?})
--   DataService.SubmitScore(userId, boardKey, value, mode "max"|"set")   throttled (flush 60 s)
--   DataService.GetTop(boardKey, count?) -> {{rank, userId, value}}   (yields; cached 60 s)
--       boardKey in Config.Data.LEADERBOARD_STORES: MostPoints, LongestStreak, BiggestGulp, Ranked
--   Elo (K = Config.Ranked.ELO_K, start 1000):
--   DataService.Elo.Expected(ra, rb) -> number
--   DataService.Elo.Compute(entries {{id, rating, place}}) -> {[id] = newRating}
--   DataService.ApplyRankedMatch(standings {{userId, place}}) -> {[userId] = {old, new}}
--
-- Player attributes written here: "DataLoaded" (boolean). Glimmer attribute is CurrencyService.
local Players = game:GetService("Players")
local DataStoreService = game:GetService("DataStoreService")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local DataCfg = Config.Data

local DataService = {}

local LOAD_ATTEMPTS = 3
local LOAD_BACKOFF = { 2, 4, 8 }
local SAVE_ATTEMPTS = 3
local SAVE_BACKOFF = { 1, 2, 4 }
local LEADERBOARD_FLUSH_INTERVAL = 60
local LEADERBOARD_WRITES_PER_FLUSH = 40
local LEADERBOARD_CACHE_SECONDS = 60
local SHUTDOWN_TIMEOUT = 25

-- Unique per server session. In Studio JobId is "" so we mint one; Studio locks are
-- stealable from other Studio sessions so a crashed test never blocks the next one.
local SESSION_ID = (game.JobId ~= "" and game.JobId) or ("Studio-" .. HttpService:GenerateGUID(false))
DataService.SESSION_ID = SESSION_ID
DataService._keyPrefix = DataCfg.KEY_PREFIX -- tests may override (e.g. "TEST_User_")

------------------------------------------------------------------------
-- Utilities
------------------------------------------------------------------------
local function deepCopy(v)
	if type(v) ~= "table" then return v end
	local t = {}
	for k, x in v do t[k] = deepCopy(x) end
	return t
end
DataService.DeepCopy = deepCopy

local function newSignal()
	local signal = { _fns = {} }
	function signal:Connect(fn)
		local conn = { Connected = true }
		signal._fns[conn] = fn
		function conn:Disconnect()
			conn.Connected = false
			signal._fns[conn] = nil
		end
		return conn
	end
	function signal:Fire(...)
		for _, fn in signal._fns do task.spawn(fn, ...) end
	end
	return signal
end

DataService.OnProfileLoaded = newSignal()
DataService.ProfileChanged = newSignal()
DataService.OnProfileReleased = newSignal()

local function keyFor(userId: number): string
	return DataService._keyPrefix .. tostring(userId)
end
DataService.KeyFor = keyFor

------------------------------------------------------------------------
-- Mock store (in-memory, same method surface we use)
------------------------------------------------------------------------
local mockData = {}
local function makeMockStore(name: string)
	local data = mockData[name] or {}
	mockData[name] = data
	local store = {}
	function store:GetAsync(key) return deepCopy(data[key]) end
	function store:SetAsync(key, value) data[key] = deepCopy(value) end
	function store:RemoveAsync(key) local old = data[key]; data[key] = nil; return old end
	function store:UpdateAsync(key, fn)
		local new = fn(deepCopy(data[key]), nil)
		if new ~= nil then data[key] = deepCopy(new) end
		return deepCopy(new)
	end
	function store:GetSortedAsync(ascending, pageSize)
		local list = {}
		for k, v in data do table.insert(list, { key = k, value = v }) end
		table.sort(list, function(a, b)
			if ascending then return a.value < b.value end
			return a.value > b.value
		end)
		local page = {}
		for i = 1, math.min(pageSize or 10, #list) do page[i] = list[i] end
		return { IsFinished = true, GetCurrentPage = function() return page end }
	end
	return store
end

local profileStore
local orderedStores = {}

local function resolveStores()
	if Config.USE_MOCK_DATASTORE then
		profileStore = makeMockStore(DataCfg.STORE_NAME)
	else
		profileStore = DataStoreService:GetDataStore(DataCfg.STORE_NAME)
	end
	orderedStores = {}
end

local function getOrderedStore(boardKey: string)
	local name = DataCfg.LEADERBOARD_STORES[boardKey]
	if not name then return nil end
	if not orderedStores[boardKey] then
		if Config.USE_MOCK_DATASTORE then
			orderedStores[boardKey] = makeMockStore(name)
		else
			orderedStores[boardKey] = DataStoreService:GetOrderedDataStore(name)
		end
	end
	return orderedStores[boardKey]
end

function DataService.GetStore() return profileStore end
function DataService.IsMock(): boolean return Config.USE_MOCK_DATASTORE == true end

-- Studio safety net: Config.DetectDataStoreAccess only probes a READ; when Studio API access
-- forbids WRITES, the first write fails with 403/502 "Access forbidden". In Studio we then
-- switch to the mock store instead of kicking the tester. Live servers never fall back.
local function isAccessError(err): boolean
	local s = string.lower(tostring(err))
	return string.find(s, "forbidden", 1, true) ~= nil or string.find(s, "403", 1, true) ~= nil
		or string.find(s, "studio access", 1, true) ~= nil
end

local function maybeFallBackToMock(err): boolean
	if Config.USE_MOCK_DATASTORE or not RunService:IsStudio() or not isAccessError(err) then return false end
	warn("[DataService] DataStore writes forbidden in Studio -> using in-memory mock store for this session")
	Config.USE_MOCK_DATASTORE = true
	resolveStores()
	return true
end

------------------------------------------------------------------------
-- Schema + migrations
------------------------------------------------------------------------
local function defaultProfile()
	return {
		v = DataCfg.SCHEMA_VERSION,
		glimmer = 0,
		upgrades = { cap = 0, resist = 0, insight = 0, steady = 0 },
		revives = 0,
		cosmetics = {},
		equipped = {},
		daily = { day = 0, lastClaim = 0 },
		ranked = { elo = Config.Ranked.ELO_START },
		stats = {
			matches = 0, wins = 0, totalPoints = 0, bestPoints = 0, knockouts = 0,
			longestStreak = 0, biggestGulp = 0, dailyClaims = 0, upgradesBought = 0,
		},
		processedReceipts = {},
		-- Monetization v2 (Agent M): rewarded-ad revives today (UTC day number), Starter Pack owned,
		-- last UTC day the Lab Pass daily bonus was claimed.
		adRewards = { day = 0, count = 0 },
		starterPack = false,
		labPass = { day = 0 },
		-- Agent S: player XP (level = Config.LevelFromXP(xp)) and unused paid Rosie-queue skips.
		xp = 0,
		queueTokens = { boost = 0, front = 0 },
		-- Agent S: unused "Become Rosie" purchases (Server.BecomeRosieService spends one per morph).
		rosiePending = 0,
	}
end
DataService.DefaultProfile = defaultProfile

-- MIGRATIONS[n] upgrades a profile from version n to n+1.
local MIGRATIONS = {
	[0] = function(p) -- pre-versioned data: nothing to rename yet
		return p
	end,
}

local function reconcile(data, template)
	for k, dv in template do
		local cur = data[k]
		if cur == nil or type(cur) ~= type(dv) then
			data[k] = deepCopy(dv)
		elseif type(dv) == "table" and next(dv) ~= nil and k ~= "processedReceipts" then
			reconcile(cur, dv)
		end
	end
end

local function migrate(old)
	if type(old) ~= "table" then
		return defaultProfile(), true
	end
	local data = old
	local v = tonumber(data.v) or 0
	while v < DataCfg.SCHEMA_VERSION do
		local step = MIGRATIONS[v]
		if step then data = step(data) or data end
		v += 1
	end
	if v > DataCfg.SCHEMA_VERSION then
		warn(("[DataService] profile v%d is newer than schema v%d; keeping as-is"):format(v, DataCfg.SCHEMA_VERSION))
	end
	data.v = math.max(v, DataCfg.SCHEMA_VERSION)
	reconcile(data, defaultProfile())
	return data, false
end
DataService.Migrate = migrate

------------------------------------------------------------------------
-- Session lock + raw load/save
------------------------------------------------------------------------
local function isLockActive(lock, now: number): boolean
	if type(lock) ~= "table" then return false end
	if lock.jobId == SESSION_ID then return false end
	if type(lock.ts) ~= "number" or now - lock.ts >= DataCfg.LOCK_TIMEOUT then return false end
	if RunService:IsStudio() and type(lock.jobId) == "string" and string.sub(lock.jobId, 1, 7) == "Studio-" then
		return false
	end
	return true
end
DataService.IsLockActive = isLockActive

-- One attempt. Returns (ok, lockedElsewhere, profile, isNew, err)
local function loadAttempt(userId: number)
	local locked, result, isNew = false, nil, false
	local ok, err = pcall(function()
		profileStore:UpdateAsync(keyFor(userId), function(old)
			local now = os.time()
			locked, result, isNew = false, nil, false
			if type(old) == "table" and isLockActive(old.lock, now) then
				locked = true
				return nil -- cancel write: another server owns this profile
			end
			local data, fresh = migrate(old)
			data.lock = { jobId = SESSION_ID, ts = now }
			result, isNew = data, fresh
			return data, { userId }
		end)
	end)
	if not ok then return false, false, nil, false, err end
	return result ~= nil, locked, result, isNew, nil
end

-- Returns (ok, lostLock)
local function saveAttempt(userId: number, profile, release: boolean)
	local snapshot = deepCopy(profile)
	snapshot.lock = (not release) and { jobId = SESSION_ID, ts = os.time() } or nil
	local stolen = false
	local ok, err = pcall(function()
		profileStore:UpdateAsync(keyFor(userId), function(old)
			stolen = false
			if type(old) == "table" and isLockActive(old.lock, os.time()) then
				stolen = true
				return nil
			end
			return snapshot, { userId }
		end)
	end)
	if not ok then
		warn(("[DataService] save %d failed: %s"):format(userId, tostring(err)))
		return false, false
	end
	return not stolen, stolen
end

-- Exposed for tests / tooling (raw, no player needed).
DataService._Raw = {
	LoadAttempt = loadAttempt,
	SaveAttempt = saveAttempt,
	ResolveStores = resolveStores,
	FallBackToMock = function(err) return maybeFallBackToMock(err) end,
}

------------------------------------------------------------------------
-- Session state
------------------------------------------------------------------------
-- entries[player] = {userId, profile, dirty, saving, releasing, lost}
local entries = {}
local loading = {}
local remotes = nil
local pendingSync = {}
local shuttingDown = false

function DataService.GetProfile(player)
	local e = entries[player]
	return e and e.profile or nil
end

function DataService.IsLoaded(player): boolean
	return entries[player] ~= nil
end

function DataService.WaitForProfile(player, timeout: number?)
	local deadline = os.clock() + (timeout or 15)
	while not entries[player] do
		if not player.Parent or os.clock() > deadline then return nil end
		task.wait(0.1)
	end
	return entries[player].profile
end

local function lazyModule(name: string)
	local inst = script.Parent:FindFirstChild(name)
	if not inst then return nil end
	local ok, mod = pcall(require, inst)
	return ok and type(mod) == "table" and mod or nil
end

function DataService.BuildView(player)
	local e = entries[player]
	if not e then return nil end
	local p = e.profile
	local canClaim = false
	local daily = lazyModule("DailyRewardService")
	if daily and daily.CanClaim then
		local ok, res = pcall(daily.CanClaim, p)
		canClaim = ok and res == true
	end
	local passes = {}
	local mon = lazyModule("MonetizationService")
	local fromGetPasses = nil
	if mon and type(mon.GetPasses) == "function" then
		local ok, res = pcall(mon.GetPasses, player)
		if ok and type(res) == "table" then fromGetPasses = res end
	end
	for passKey in Config.Passes do
		local owned = false
		if fromGetPasses then
			owned = fromGetPasses[passKey] == true
		elseif mon and type(mon.HasPass) == "function" then
			local ok, res = pcall(mon.HasPass, player, passKey)
			owned = ok and res == true
		end
		passes[passKey] = owned
	end
	return {
		glimmer = p.glimmer,
		upgrades = deepCopy(p.upgrades),
		revives = p.revives,
		cosmetics = deepCopy(p.cosmetics),
		equipped = deepCopy(p.equipped),
		daily = { day = p.daily.day, lastClaim = p.daily.lastClaim, canClaim = canClaim },
		ranked = deepCopy(p.ranked),
		stats = deepCopy(p.stats),
		passes = passes,
		level = (function()
			local lv, into, need = Config.LevelFromXP(p.xp)
			return { level = lv, xp = p.xp or 0, into = into, need = need }
		end)(),
		queueTokens = deepCopy(p.queueTokens),
		rosie = { pending = math.max(0, math.floor(tonumber(p.rosiePending) or 0)) },
		monetization = (function()
			if mon and type(mon.GetViewExtras) == "function" then
				local ok, res = pcall(mon.GetViewExtras, player, p)
				if ok and type(res) == "table" then return res end
			end
			return nil
		end)(),
	}
end

-- Pushes ProfileSync (deferred, coalesced) and refreshes profile-backed attributes now.
function DataService.Sync(player)
	local cur = lazyModule("CurrencyService")
	if cur and cur.RefreshAttribute then pcall(cur.RefreshAttribute, player) end
	if pendingSync[player] then return end
	pendingSync[player] = true
	task.defer(function()
		pendingSync[player] = nil
		if not remotes or not entries[player] or not player.Parent then return end
		local view = DataService.BuildView(player)
		if view then
			pcall(function() remotes.ProfileSync:FireClient(player, view) end)
		end
	end)
end

local function commit(player, e, copy)
	local live = e.profile
	for k in live do
		if copy[k] == nil then live[k] = nil end
	end
	for k, v in copy do live[k] = v end
	e.dirty = true
	DataService.ProfileChanged:Fire(player, live)
	DataService.Sync(player)
end

function DataService.Update(player, fn): boolean
	local e = entries[player]
	if not e or e.releasing or e.lost then return false end
	local copy = deepCopy(e.profile)
	local ok, res = pcall(fn, copy)
	if not ok then
		warn("[DataService] Update fn error: " .. tostring(res))
		return false
	end
	if res == false then return false end
	commit(player, e, copy)
	return true
end

local function saveEntry(player, e, release: boolean): boolean
	-- serialise saves per player
	local waited = 0
	while e.saving and waited < 30 do
		task.wait(0.1)
		waited += 0.1
	end
	if e.lost then return false end
	e.saving = true
	local okAll = false
	for attempt = 1, SAVE_ATTEMPTS do
		e.dirty = false
		local ok, stolen = saveAttempt(e.userId, e.profile, release)
		if ok then okAll = true break end
		if stolen then
			e.lost = true
			warn(("[DataService] session lock for %d taken by another server"):format(e.userId))
			if typeof(player) == "Instance" and player.Parent then
				pcall(function() player:Kick("Your profile was opened on another server. Please rejoin.") end)
			end
			break
		end
		e.dirty = true
		if attempt < SAVE_ATTEMPTS then task.wait(SAVE_BACKOFF[attempt]) end
	end
	e.saving = false
	return okAll
end

function DataService.SaveNow(player): boolean
	local e = entries[player]
	if not e then return false end
	return saveEntry(player, e, false)
end

function DataService.HasProcessedReceipt(player, purchaseId: string): boolean
	local p = DataService.GetProfile(player)
	if not p then return false end
	return table.find(p.processedReceipts, tostring(purchaseId)) ~= nil
end

function DataService.GrantReceipt(player, purchaseId: string, grantFn): (boolean, boolean)
	purchaseId = tostring(purchaseId)
	if not entries[player] and not DataService.WaitForProfile(player, 10) then return false, false end
	local e = entries[player]
	if not e or e.releasing or e.lost then return false, false end
	local duplicate = table.find(e.profile.processedReceipts, purchaseId) ~= nil
	if not duplicate then
		local copy = deepCopy(e.profile)
		local ok, res = pcall(grantFn, copy)
		if not ok or res == false then
			warn("[DataService] GrantReceipt grantFn failed: " .. tostring(res))
			return false, false
		end
		table.insert(copy.processedReceipts, purchaseId)
		while #copy.processedReceipts > DataCfg.RECEIPT_HISTORY do
			table.remove(copy.processedReceipts, 1)
		end
		commit(player, e, copy) -- grant + PurchaseId in one commit
	end
	-- Persist now; grant only counts once the document holding it is saved.
	local saved = saveEntry(player, e, false)
	return saved, duplicate
end

------------------------------------------------------------------------
-- Stats, leaderboards, Elo
------------------------------------------------------------------------
local pendingScores = {} -- [boardKey][userId] = {value, mode}
local topCache = {}

function DataService.SubmitScore(userId: number, boardKey: string, value: number, mode: string?)
	if type(userId) ~= "number" or userId <= 0 then return end
	if not DataCfg.LEADERBOARD_STORES[boardKey] or type(value) ~= "number" then return end
	mode = mode or "max"
	value = math.floor(value)
	pendingScores[boardKey] = pendingScores[boardKey] or {}
	local cur = pendingScores[boardKey][userId]
	if cur and mode == "max" and cur.value >= value then return end
	pendingScores[boardKey][userId] = { value = value, mode = mode }
end

function DataService.FlushLeaderboards(maxWrites: number?)
	local budget = maxWrites or LEADERBOARD_WRITES_PER_FLUSH
	for boardKey, board in pendingScores do
		local store = getOrderedStore(boardKey)
		for userId, entry in board do
			if budget <= 0 then return end
			budget -= 1
			board[userId] = nil
			local ok, err = pcall(function()
				if entry.mode == "set" then
					store:SetAsync(keyFor(userId), entry.value)
				else
					store:UpdateAsync(keyFor(userId), function(old)
						if type(old) == "number" and old >= entry.value then return nil end
						return entry.value
					end)
				end
			end)
			if not ok then
				warn(("[DataService] leaderboard %s write failed: %s"):format(boardKey, tostring(err)))
				board[userId] = board[userId] or entry -- retry next flush
			end
		end
	end
end

function DataService.GetTop(boardKey: string, count: number?)
	count = math.clamp(count or 10, 1, 100)
	local cached = topCache[boardKey]
	if cached and os.clock() - cached.at < LEADERBOARD_CACHE_SECONDS and cached.count >= count then
		return table.move(cached.list, 1, math.min(count, #cached.list), 1, {})
	end
	local store = getOrderedStore(boardKey)
	if not store then return {} end
	local list = {}
	local ok, err = pcall(function()
		local page = store:GetSortedAsync(false, count):GetCurrentPage()
		for i, item in page do
			local id = tonumber(string.match(tostring(item.key), "(%-?%d+)$"))
			list[i] = { rank = i, userId = id, value = item.value }
		end
	end)
	if not ok then
		warn(("[DataService] GetTop %s failed: %s"):format(boardKey, tostring(err)))
		return cached and cached.list or {}
	end
	topCache[boardKey] = { at = os.clock(), count = count, list = list }
	return list
end

function DataService.RecordMatchStats(player, info)
	if type(info) ~= "table" then return false end
	local points = math.max(0, math.floor(tonumber(info.points) or 0))
	local ok = DataService.Update(player, function(p)
		local s = p.stats
		s.matches += 1
		if info.place == 1 then s.wins += 1 end
		s.totalPoints += points
		s.bestPoints = math.max(s.bestPoints, points)
		if info.knockedOut then s.knockouts += 1 end
		s.longestStreak = math.max(s.longestStreak, math.floor(tonumber(info.longestStreak) or 0))
		s.biggestGulp = math.max(s.biggestGulp, math.floor(tonumber(info.biggestGulp) or 0))
	end)
	if ok then
		local s = entries[player].profile.stats
		DataService.SubmitScore(player.UserId, "MostPoints", s.totalPoints, "set")
		DataService.SubmitScore(player.UserId, "LongestStreak", s.longestStreak, "max")
		DataService.SubmitScore(player.UserId, "BiggestGulp", s.biggestGulp, "max")
	end
	return ok
end

local Elo = {}
function Elo.Expected(ra: number, rb: number): number
	return 1 / (1 + 10 ^ ((rb - ra) / 400))
end
-- list: {{id, rating, place}}; pairwise vs every other entry, averaged over n-1 opponents.
function Elo.Compute(list)
	local K = Config.Ranked.ELO_K
	local n = #list
	local out = {}
	for _, a in list do
		if n < 2 then
			out[a.id] = a.rating
		else
			local sum = 0
			for _, b in list do
				if b ~= a then
					local s = (a.place < b.place) and 1 or (a.place == b.place and 0.5 or 0)
					sum += s - Elo.Expected(a.rating, b.rating)
				end
			end
			out[a.id] = math.floor(a.rating + K * sum / (n - 1) + 0.5)
		end
	end
	return out
end
DataService.Elo = Elo

function DataService.ApplyRankedMatch(standings)
	local list, byId = {}, {}
	for _, st in standings do
		local plr = (st.userId and st.userId > 0) and Players:GetPlayerByUserId(st.userId) or nil
		local prof = plr and DataService.GetProfile(plr)
		local rating = prof and prof.ranked.elo or Config.Ranked.ELO_START
		table.insert(list, { id = st.userId, rating = rating, place = st.place })
		byId[st.userId] = plr
	end
	local new = Elo.Compute(list)
	local result = {}
	for _, item in list do
		result[item.id] = { old = item.rating, new = new[item.id] }
		local plr = byId[item.id]
		if plr then
			DataService.Update(plr, function(p) p.ranked.elo = new[item.id] end)
			DataService.SubmitScore(plr.UserId, "Ranked", new[item.id], "set")
		end
	end
	return result
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------
local function onPlayerAdded(player)
	if entries[player] or loading[player] then return end
	loading[player] = true
	local profile, isNew
	for attempt = 1, LOAD_ATTEMPTS do
		if not player.Parent then break end
		local ok, locked, data, fresh, err = loadAttempt(player.UserId)
		if not ok and not locked and maybeFallBackToMock(err) then
			ok, locked, data, fresh, err = loadAttempt(player.UserId)
		end
		if ok then
			profile, isNew = data, fresh
			break
		end
		warn(("[DataService] load %d attempt %d failed (%s)"):format(player.UserId, attempt,
			locked and "locked by another server" or tostring(err)))
		if attempt < LOAD_ATTEMPTS then task.wait(LOAD_BACKOFF[attempt]) end
	end
	loading[player] = nil
	if not profile then
		if player.Parent then
			player:Kick("Brewbound couldn't load your save (it may still be closing on another server). Please rejoin in a minute.")
		end
		return
	end
	local e = { userId = player.UserId, profile = profile, dirty = false, saving = false, releasing = false, lost = false }
	if not player.Parent then
		saveAttempt(e.userId, profile, true) -- left while loading: release our lock
		return
	end
	entries[player] = e
	player:SetAttribute("DataLoaded", true)
	DataService.OnProfileLoaded:Fire(player, profile)
	DataService.Sync(player)
	local analytics = lazyModule("Analytics")
	if analytics and isNew then analytics.Onboarding(player, 1, "Joined") end
end

local function onPlayerRemoving(player)
	local e = entries[player]
	if not e then return end
	e.releasing = true
	saveEntry(player, e, true)
	entries[player] = nil
	pendingSync[player] = nil
	DataService.OnProfileReleased:Fire(player)
end

local function onShutdown()
	shuttingDown = true
	local remaining = 0
	for player, e in entries do
		remaining += 1
		task.spawn(function()
			e.releasing = true
			saveEntry(player, e, true)
			remaining -= 1
		end)
	end
	task.spawn(function() pcall(DataService.FlushLeaderboards, 200) end)
	local start = os.clock()
	while remaining > 0 and os.clock() - start < SHUTDOWN_TIMEOUT do
		task.wait(0.1)
	end
end

-- Test hook: attach a fake player entry (any table/Instance key) with a given profile.
function DataService._AttachForTest(key, userId: number, profile)
	entries[key] = { userId = userId, profile = profile, dirty = false, saving = false, releasing = false, lost = false }
end
function DataService._DetachForTest(key)
	entries[key] = nil
end

function DataService.Init()
	resolveStores()
end

function DataService.Start()
	remotes = require(Shared:WaitForChild("Remotes"))

	remotes.GetProfile.OnServerInvoke = function(player)
		if not DataService.WaitForProfile(player, 10) then
			return { ok = false, err = "NotLoaded" }
		end
		return { ok = true, data = DataService.BuildView(player) }
	end

	Players.PlayerAdded:Connect(onPlayerAdded)
	Players.PlayerRemoving:Connect(onPlayerRemoving)
	for _, player in Players:GetPlayers() do
		task.spawn(onPlayerAdded, player)
	end
	game:BindToClose(onShutdown)

	-- Autosave every interval (also refreshes the lock ts), staggered across players.
	task.spawn(function()
		while not shuttingDown do
			task.wait(DataCfg.AUTOSAVE_INTERVAL)
			local list = {}
			for player, e in entries do table.insert(list, { player, e }) end
			local gap = #list > 0 and math.min(1, (DataCfg.AUTOSAVE_INTERVAL * 0.5) / #list) or 0
			for _, pair in list do
				if shuttingDown then break end
				local player, e = pair[1], pair[2]
				if entries[player] == e and not e.releasing then
					task.spawn(saveEntry, player, e, false)
				end
				task.wait(gap)
			end
		end
	end)

	task.spawn(function()
		while not shuttingDown do
			task.wait(LEADERBOARD_FLUSH_INTERVAL)
			pcall(DataService.FlushLeaderboards)
		end
	end)
end

return DataService
