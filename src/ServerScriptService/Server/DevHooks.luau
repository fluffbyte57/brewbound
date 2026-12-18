-- DevHooks (owner: Lead). STUDIO-ONLY test hooks for play-testing (never active on live servers).
-- ServerStorage.BrewDevHook (BindableFunction, server-side only; clients cannot reach it):
--   Invoke("SetGauge", userId, value, tableId?)  set a seated player's gauge (next drink can KO);
--                                          bots (userId < 0, e.g. Rosie = -2) need tableId (or first match)
--   Invoke("SetSkips", userId, n, tableId?)  set skips left (bots skip instead of a certain KO)
--   Invoke("DrinkSlowMo", k)              Rosie's bar drink animation k times slower (1 = normal)
--   Invoke("HostDrink", tableId, flaskId, outcome)  play Rosie's drink ("success"|"fail"|"ko"|"skip")
--   Invoke("HostReset", tableId)           Rosie back to her standing pose
--   Invoke("TimeScale", tableId, scale)     scale phase timers of one table (1 = normal)
--   Invoke("State", tableId) -> {state, round, mode, seats}
--   Monetization v2 (Agent M):
--   Invoke("MonSnapshot", userId) -> {glimmer, revives, cosmetics, equipped, adRewards, starterPack, labPass,
--        processedReceipts, extras}  (deep copy)
--   Invoke("MonReceipt", userId, productKey, {ad = bool, purchaseId = string?}) -> decision string
--        calls MonetizationService.ProcessReceipt with a FAKE receipt (no Robux; placeholder ids are mapped
--        to a temporary fake ProductId for the call)
--   Invoke("MonRestore", userId, snapshot) -> boolean   writes the snapshot fields back + SaveNow
--   Invoke("MonAd", userId) -> Result                   MonetizationService.RequestRewardedAd checks
--   (MonSnapshot / MonRestore also cover xp and queueTokens.)
--   Rosie queue (Agent S):
--   Invoke("RQ", "Snapshot") -> {queue, calls, avg, durations}
--   Invoke("RQ", "Fake", userId(<0), name, level?) -> position   fake entry (always "busy", never called)
--   Invoke("RQ", "FakeSkip", userId, "boost"|"front")             apply a skip to a fake entry
--   Invoke("RQ", "ClearFakes")
--   Invoke("RQ", "Join"|"Leave"|"State", userId) -> Result / QueueState
--   Invoke("XP", userId, standing{points, place, knockedOut}, participants) -> {gain, level, leveledUp}
--   Become Rosie (Agent S; Server.BecomeRosieService):
--   Invoke("BR", "Receipt", userId [, purchaseId]) -> decision  fake BecomeRosie receipt (= MonReceipt), counted as
--        bought from a prompt this session (so it activates like a real purchase). No Robux.
--   Invoke("BR", "Activate", userId) -> (ok, err)   use a stored token (= Shop "Use now")
--   Invoke("BR", "Stop", userId) -> Result            Stop being Rosie (confirmed)
--   Invoke("BR", "State") -> {holder, bars, pending, jobs}
--   Invoke("BR", "FakeChallenger", barId) -> ok        bot challenger on Seat1 + a full match (tbl.allowBotsOnly)
--   Invoke("BR", "OtherBuyer", fakeUserId, name)       displace the current Rosie with a fake (no Player) holder:
--        NPC Rosie renamed, announcement sent, bar attributes set
--   Invoke("BR", "SimLeave", userId)                   Reset("left") path (player keeps playing, avatar restored)
--   Invoke("BR", "KillBody", userId)                   Rosie body Humanoid.Health = 0 (re-morph path)
--   Invoke("BR", "Announce", name)                     local banner + MessagingService publish test
--   Invoke("BR", "Afk", userId) / Invoke("BR", "Idle")  AFK reset now / make the idle timer expire (refund)
--   Invoke("BR", "SetPending", userId, n)              set profile.rosiePending (restore test profiles!)
--   (MonSnapshot / MonRestore also cover rosiePending.)
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")

local DevHooks = {}

function DevHooks.Init() end

function DevHooks.Start()
	if not RunService:IsStudio() then return end
	local GaugeService = require(script.Parent:WaitForChild("GaugeService"))
	local TableService = require(script.Parent:WaitForChild("TableService"))
	local bf = ServerStorage:FindFirstChild("BrewDevHook") or Instance.new("BindableFunction")
	bf.Name = "BrewDevHook"
	local function findParticipant(userId, tableId)
		if type(userId) ~= "number" then return nil end
		if userId > 0 then
			local plr = Players:GetPlayerByUserId(userId)
			return plr and GaugeService.GetParticipant(plr)
		end
		local list = TableService.GetAllTables and TableService.GetAllTables() or TableService.GetTables()
		for _, tbl in list do
			if tableId == nil or tbl.id == tableId then
				for _, p in tbl.seats do
					if p and p.userId == userId and not p.left then return p end
				end
			end
		end
		return nil
	end
	local function monReceipt(userId, productKey, opts)
		local Mon = require(script.Parent:WaitForChild("MonetizationService"))
		local Config = require(game:GetService("ReplicatedStorage").Shared.Config)
		local product = Config.Products[productKey]
		if not product then return "unknown product" end
		opts = type(opts) == "table" and opts or {}
		local pid = product.id
		local mapped = false
		if Config.IsPlaceholderId(pid) then
			pid = 900000000 + #productKey
			Mon._mapProductForTest(pid, productKey)
			mapped = true
		end
		local channel = nil
		pcall(function()
			channel = opts.ad and Enum.ProductPurchaseChannel.AdReward or Enum.ProductPurchaseChannel.InExperience
		end)
		local decision = Mon.ProcessReceipt({
			PlayerId = userId,
			ProductId = pid,
			PurchaseId = opts.purchaseId or ("TEST-" .. game:GetService("HttpService"):GenerateGUID(false)),
			CurrencySpent = 0,
			PlaceIdWherePurchased = game.PlaceId,
			ProductPurchaseChannel = channel,
		})
		if mapped then Mon._mapProductForTest(pid, nil) end
		return tostring(decision)
	end
	bf.OnInvoke = function(cmd, a, b, c)
		if cmd == "SetGauge" then
			local p = findParticipant(a, c)
			if not p then return false end
			p.gauge = b
			GaugeService.Sync(p)
			return true
		elseif cmd == "DrinkSlowMo" or cmd == "HostDrink" or cmd == "HostReset" then
			local NpcHost = require(script.Parent:WaitForChild("NpcHost"))
			if cmd == "DrinkSlowMo" then
				NpcHost.DrinkSlowMo = tonumber(a) or 1
				return true
			end
			local tbl = TableService.GetTable(a)
			if not tbl then return false end
			if cmd == "HostDrink" then
				NpcHost.HostDrink(tbl, b, c or "success")
			else
				NpcHost.ResetPose(tbl)
			end
			return true
		elseif cmd == "SetSkips" then
			local p = findParticipant(a, c)
			if not p then return false end
			p.skipsLeft = b
			GaugeService.Sync(p)
			return true
		elseif cmd == "TimeScale" then
			local tbl = TableService.GetTable(a)
			if not tbl then return false end
			tbl.timeScale = b
			return true
		elseif cmd == "MonSnapshot" or cmd == "MonReceipt" or cmd == "MonRestore" or cmd == "MonAd" then
			local DataService = require(script.Parent:WaitForChild("DataService"))
			local Mon = require(script.Parent:WaitForChild("MonetizationService"))
			local Config = require(game:GetService("ReplicatedStorage").Shared.Config)
			local plr = Players:GetPlayerByUserId(a)
			if not plr then return nil end
			if cmd == "MonSnapshot" then
				local p = DataService.GetProfile(plr)
				if not p then return nil end
				return DataService.DeepCopy({ glimmer = p.glimmer, revives = p.revives, cosmetics = p.cosmetics,
					equipped = p.equipped, adRewards = p.adRewards, starterPack = p.starterPack, labPass = p.labPass,
					processedReceipts = p.processedReceipts, extras = Mon.GetViewExtras(plr, p),
					xp = p.xp, queueTokens = p.queueTokens, rosiePending = p.rosiePending,
					attr = plr:GetAttribute("EquippedHandSkin") })
			elseif cmd == "MonAd" then
				return Mon.RequestRewardedAd(plr)
			elseif cmd == "MonRestore" then
				local snap = b
				if type(snap) ~= "table" then return false end
				local ok = DataService.Update(plr, function(p)
					for _, k in { "glimmer", "revives", "cosmetics", "equipped", "adRewards", "starterPack", "labPass", "processedReceipts", "xp", "queueTokens", "rosiePending" } do
						if snap[k] ~= nil then p[k] = DataService.DeepCopy(snap[k]) end
					end
				end)
				return ok and DataService.SaveNow(plr)
			end
			-- MonReceipt
			local _ = Config
			return monReceipt(a, b, c)
		elseif cmd == "BR" then
			local BR = require(script.Parent:WaitForChild("BecomeRosieService"))
			if a == "Receipt" then
				local plr = Players:GetPlayerByUserId(b)
				if not plr then return "no player" end
				BR._markPrompted(plr)
				return monReceipt(b, "BecomeRosie", { purchaseId = c })
			elseif a == "SetPending" then
				local DataService = require(script.Parent:WaitForChild("DataService"))
				local plr = Players:GetPlayerByUserId(b)
				if not plr then return false end
				local ok = DataService.Update(plr, function(p) p.rosiePending = math.max(0, math.floor(tonumber(c) or 0)) end)
				return ok and DataService.SaveNow(plr)
			elseif a == "FakeChallenger" then
				local tbl = TableService.GetTable(b)
				if not tbl then return false, "NoTable" end
				return TableService._devStartMatch(tbl, true)
			end
			return BR._dev(a, b, c)
		elseif cmd == "RQ" then
			local RQ = require(script.Parent:WaitForChild("RosieQueueService"))
			if a == "Snapshot" then return RQ._snapshot() end
			if a == "Fake" then return RQ._injectFake(b, c, nil) end
			if a == "FakeSkip" then return RQ._fakeSkip(b, c) end
			if a == "ClearFakes" then RQ._clearFakes() return true end
			local plr = Players:GetPlayerByUserId(b)
			if not plr then return nil end
			if a == "Join" then return RQ.Join(plr) end
			if a == "Leave" then return RQ.Leave(plr) end
			if a == "State" then return RQ.GetState(plr) end
			return nil
		elseif cmd == "XP" then
			local LS = require(script.Parent:WaitForChild("LevelService"))
			local plr = Players:GetPlayerByUserId(a)
			if not plr then return nil end
			local gain, level, up = LS.AwardMatch(plr, b, c)
			return { gain = gain, level = level, leveledUp = up }
		elseif cmd == "State" then
			local tbl = TableService.GetTable(a)
			if not tbl then return nil end
			local seats = {}
			for i, p in tbl.seats do
				seats[i] = { userId = p.userId, name = p.displayName, gauge = p.gauge, points = p.points,
					knockedOut = p.knockedOut, isBot = p.isBot, left = p.left }
			end
			return { state = tbl.state, round = tbl.round, mode = tbl.mode, running = tbl.running,
				layout = tbl.layout, firstSeat = tbl.firstSeat, seats = seats }
		end
		return nil
	end
	bf.Parent = ServerStorage
end

return DevHooks
