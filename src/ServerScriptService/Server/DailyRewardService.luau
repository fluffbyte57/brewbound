-- DailyRewardService (owner: Agent B, Data/Economy). 7-day login loop (Config.Daily), UTC days.
--
-- profile.daily = { day = last claimed reward day (0 = never, 1..7), lastClaim = unix time of last claim }
-- Rules (UTC day index = floor(os.time() / DAY_SECONDS)):
--   * one claim per UTC day
--   * claimed yesterday            -> next = day % 7 + 1 (7 loops back to 1)
--   * missed m >= 1 whole days     -> progress steps back MISS_STEP_BACK per missed day (min 0),
--                                     then advances one: next = max(0, day - m*STEP) + 1
--     e.g. claimed day 4, skipped one day -> next claim is day 4 again (not a reset to 1).
--
-- PUBLIC API (dot calls):
--   DailyRewardService.ComputeClaim(daily, now?) -> {canClaim, nextDay, missedDays, todayIndex}   pure
--   DailyRewardService.CanClaim(profile, now?) -> boolean
--   DailyRewardService.Claim(player, now?) -> Result {ok, err?, data = {day, reward}}
--       err: "NotLoaded" | "AlreadyClaimed" | "Failed". Bound to the ClaimDaily RemoteFunction (now ignored).
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local DataService = require(script.Parent.DataService)
local CurrencyService = require(script.Parent.CurrencyService)
local Analytics = require(script.Parent.Analytics)

local D = Config.Daily
local LOOP = #D.REWARDS

local DailyRewardService = {}

local function dayIndex(t: number): number
	return math.floor(t / D.DAY_SECONDS)
end
DailyRewardService.DayIndex = dayIndex

function DailyRewardService.ComputeClaim(daily, now: number?)
	now = now or os.time()
	daily = daily or {}
	local day = math.clamp(math.floor(tonumber(daily.day) or 0), 0, LOOP)
	local lastClaim = tonumber(daily.lastClaim) or 0
	local today = dayIndex(now)
	if lastClaim <= 0 or day == 0 then
		return { canClaim = true, nextDay = 1, missedDays = 0, todayIndex = today }
	end
	local lastIdx = dayIndex(lastClaim)
	if today <= lastIdx then
		return { canClaim = false, nextDay = day % LOOP + 1, missedDays = 0, todayIndex = today }
	end
	local missed = today - lastIdx - 1
	local progress = math.max(0, day - missed * D.MISS_STEP_BACK)
	return { canClaim = true, nextDay = progress % LOOP + 1, missedDays = missed, todayIndex = today }
end

function DailyRewardService.CanClaim(profile, now: number?): boolean
	if type(profile) ~= "table" then return false end
	return DailyRewardService.ComputeClaim(profile.daily, now).canClaim
end

local function applyReward(prof, reward)
	if reward.kind == "Glimmer" then
		CurrencyService.GrantInProfile(prof, reward.amount)
	elseif reward.kind == "ReviveToken" then
		prof.revives = (prof.revives or 0) + (reward.amount or 1)
	elseif reward.kind == "Cosmetic" and reward.id then
		prof.cosmetics[reward.id] = true
	end
	if reward.extra then applyReward(prof, reward.extra) end
end

function DailyRewardService.Claim(player, now: number?)
	if not DataService.GetProfile(player) then return { ok = false, err = "NotLoaded" } end
	now = now or os.time()
	local claimedDay
	local committed = DataService.Update(player, function(prof)
		local c = DailyRewardService.ComputeClaim(prof.daily, now)
		if not c.canClaim then return false end
		applyReward(prof, D.REWARDS[c.nextDay])
		prof.daily.day = c.nextDay
		prof.daily.lastClaim = now
		prof.stats.dailyClaims = (prof.stats.dailyClaims or 0) + 1
		claimedDay = c.nextDay
	end)
	if not committed then
		local c = DailyRewardService.ComputeClaim(DataService.GetProfile(player) and DataService.GetProfile(player).daily, now)
		return { ok = false, err = c.canClaim and "Failed" or "AlreadyClaimed" }
	end
	local reward = D.REWARDS[claimedDay]
	if reward.kind == "Glimmer" then
		CurrencyService.LogEconomy(player, "Source", reward.amount, Analytics.TX.TimedReward, "Daily_" .. claimedDay)
	end
	Analytics.Custom(player, "DailyClaim", claimedDay)
	return { ok = true, data = { day = claimedDay, reward = table.clone(reward) } }
end

function DailyRewardService.Init() end

function DailyRewardService.Start()
	local Remotes = require(Shared:WaitForChild("Remotes"))
	Remotes.ClaimDaily.OnServerInvoke = function(player)
		local ok, res = pcall(DailyRewardService.Claim, player)
		if not ok then
			warn("[DailyRewardService] Claim error: " .. tostring(res))
			return { ok = false, err = "Failed" }
		end
		return res
	end
end

return DailyRewardService
