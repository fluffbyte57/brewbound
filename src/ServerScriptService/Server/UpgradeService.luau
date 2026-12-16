-- UpgradeService (owner: Agent B, Data/Economy). Four tracks (cap, resist, insight, steady),
-- costs/levels from Config.Upgrades. Upgrades apply on Casual-rule tables only.
--
-- PUBLIC API (dot calls):
--   UpgradeService.GetLevels(player) -> UpgradeLevels {cap, resist, insight, steady}
--   UpgradeService.GetCost(trackId, currentLevel) -> number?   cost of the NEXT level (nil at max/bad track)
--   UpgradeService.Validate(levels, glimmer, trackId) -> (ok, err?, cost?)   pure
--       err: "BadTrack" | "MaxLevel" | "NotEnoughGlimmer"
--   UpgradeService.BuyUpgrade(player, trackId) -> Result {ok, err?, data = ProfileView}
--       (also bound to the BuyUpgrade RemoteFunction; err adds "NotLoaded" | "RateLimited" | "Failed")
--   UpgradeService.ComputeStats(levels, mode, hasBigBelly) -> EffectiveStats   pure
--   UpgradeService.GetEffectiveStats(player, mode) -> EffectiveStats
--     EffectiveStats = { cap, resistance, steadyUses, insight = {peekMysteries?, seeNextSpecialSlot?,
--                        seeOpponentGauge?, pickTimerBonus?}, insightLevel, pickTimerBonus }
--     mode "Ranked" -> Config.Ranked fixed (cap 120, res 1.40, steady 0, no insight, no passes).
--     Any other mode (Casual/Solo/Private) -> upgrade levels + BigBellyVial +20 cap if owned.
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local DataService = require(script.Parent.DataService)
local CurrencyService = require(script.Parent.CurrencyService)
local Analytics = require(script.Parent.Analytics)

local U = Config.Upgrades
local RATE_LIMIT_SECONDS = 0.3

local UpgradeService = {}

local VALID_TRACK = {}
for _, id in U.TRACK_IDS do VALID_TRACK[id] = true end

local lastCall = setmetatable({}, { __mode = "k" })

function UpgradeService.GetLevels(player)
	local p = DataService.GetProfile(player)
	local up = p and p.upgrades or {}
	return { cap = up.cap or 0, resist = up.resist or 0, insight = up.insight or 0, steady = up.steady or 0 }
end

function UpgradeService.GetCost(trackId: string, currentLevel: number): number?
	if not VALID_TRACK[trackId] or type(currentLevel) ~= "number" then return nil end
	if currentLevel >= U.MAX_LEVEL or currentLevel < 0 then return nil end
	return U.COST[currentLevel + 1]
end

function UpgradeService.Validate(levels, glimmer: number, trackId: any)
	if type(trackId) ~= "string" or not VALID_TRACK[trackId] then return false, "BadTrack" end
	local lvl = (levels and levels[trackId]) or 0
	if lvl >= U.MAX_LEVEL then return false, "MaxLevel" end
	local cost = U.COST[lvl + 1]
	if (glimmer or 0) < cost then return false, "NotEnoughGlimmer", cost end
	return true, nil, cost
end

local function clampLevel(n): number
	return math.clamp(math.floor(tonumber(n) or 0), 0, U.MAX_LEVEL)
end

function UpgradeService.ComputeStats(levels, mode: string?, hasBigBelly: boolean?)
	if mode == "Ranked" then
		local R = Config.Ranked
		return { cap = R.GAUGE_CAP, resistance = R.RESISTANCE, steadyUses = R.STEADY_USES,
			insight = {}, insightLevel = 0, pickTimerBonus = 0 }
	end
	levels = levels or {}
	local capL, resL, insL, stL = clampLevel(levels.cap), clampLevel(levels.resist), clampLevel(levels.insight), clampLevel(levels.steady)
	local cap = U.cap[capL]
	if hasBigBelly then cap += Config.Passes.BigBellyVial.capBonus end
	local perks = table.clone(U.insight[insL] or {})
	return {
		cap = cap,
		resistance = U.resist[resL],
		steadyUses = U.steady[stL],
		insight = perks,
		insightLevel = insL,
		pickTimerBonus = perks.pickTimerBonus or 0,
	}
end

function UpgradeService.GetEffectiveStats(player, mode: string?)
	local hasBigBelly = false
	if mode ~= "Ranked" then
		hasBigBelly = CurrencyService.HasPass(player, "BigBellyVial")
	end
	return UpgradeService.ComputeStats(UpgradeService.GetLevels(player), mode, hasBigBelly)
end

function UpgradeService.BuyUpgrade(player, trackId)
	if type(trackId) ~= "string" or not VALID_TRACK[trackId] then
		return { ok = false, err = "BadTrack" }
	end
	local p = DataService.GetProfile(player)
	if not p then return { ok = false, err = "NotLoaded" } end
	local valid, err = UpgradeService.Validate(p.upgrades, p.glimmer, trackId)
	if not valid then return { ok = false, err = err } end

	local cost, newLevel
	local committed = DataService.Update(player, function(prof)
		local ok2, _, c = UpgradeService.Validate(prof.upgrades, prof.glimmer, trackId)
		if not ok2 then return false end
		if not CurrencyService.SpendInProfile(prof, c) then return false end
		prof.upgrades[trackId] += 1
		prof.stats.upgradesBought = (prof.stats.upgradesBought or 0) + 1
		cost, newLevel = c, prof.upgrades[trackId]
	end)
	if not committed then return { ok = false, err = "Failed" } end

	-- Glimmer attribute is refreshed by CurrencyService's ProfileChanged listener.
	CurrencyService.LogEconomy(player, "Sink", cost, Analytics.TX.Shop, "Upgrade_" .. trackId .. "_" .. newLevel)
	Analytics.Onboarding(player, "FirstUpgrade")
	return { ok = true, data = DataService.BuildView(player) }
end

function UpgradeService.Init() end

function UpgradeService.Start()
	local Remotes = require(Shared:WaitForChild("Remotes"))
	Remotes.BuyUpgrade.OnServerInvoke = function(player, trackId)
		local now = os.clock()
		if lastCall[player] and now - lastCall[player] < RATE_LIMIT_SECONDS then
			return { ok = false, err = "RateLimited" }
		end
		lastCall[player] = now
		local ok, res = pcall(UpgradeService.BuyUpgrade, player, trackId)
		if not ok then
			warn("[UpgradeService] BuyUpgrade error: " .. tostring(res))
			return { ok = false, err = "Failed" }
		end
		return res
	end
end

return UpgradeService
