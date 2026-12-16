-- BotBrain (owner: Agent A). NPC apprentice decisions. Pure: no instances touched.
--
-- PUBLIC API
--   BotBrain.Decide(p, flasks, left?, rng?) -> (flaskId, useSteady)   flaskId 0 = skip
--       p: participant {gauge, cap, resistance, skipsLeft, steadyLeft, personality}
--       flasks: server flasks {id, kind, chance, toxicity}; Mystery odds are NOT used (bots don't cheat).
--       left: left-neighbour participant (for Mirror), may be nil.
--   BotBrain.ThinkDelay(rng?) -> seconds (cosmetic delay before a bot locks in)
--   BotBrain.PERSONALITIES = {Cautious, Greedy, Balanced} tuning
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Config = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Config"))

local BotBrain = {}

BotBrain.PERSONALITIES = {
	-- lambda: weight on expected gauge gain; koPenalty: points-equivalent of a knockout
	Cautious = { lambda = 0.7, koPenalty = 80, noise = 1.5 },
	Greedy = { lambda = 0.1, koPenalty = 18, noise = 3 },
	Balanced = { lambda = 0.35, koPenalty = 40, noise = 2 },
}

-- Bots' guess for a Mystery brew (they never read hidden odds).
local MYSTERY_GUESS_CHANCE = 58
local MYSTERY_GUESS_TOX = 21

local function score(p, f, left, tune)
	local gauge, cap = p.gauge or 0, p.cap or Config.Gauge.BASE_CAP
	local res = p.resistance or Config.Gauge.BASE_RESISTANCE
	local pressure = 1 + gauge / math.max(cap, 1) * 2 -- gauge-aware caution
	local lambda = tune.lambda * pressure

	if f.kind == "Antidote" then
		local relief = math.min(gauge, -Config.Specials.Antidote.GAUGE_DELTA)
		return Config.Specials.Antidote.POINTS + lambda * relief * 1.2
	elseif f.kind == "Mirror" then
		if not left or left == p then return -math.huge end
		local newGauge = left.gauge or 0
		if newGauge >= cap then return -math.huge end
		return lambda * (gauge - newGauge)
	end

	local c, t = f.chance, f.toxicity
	if f.kind == "Mystery" then
		c, t = MYSTERY_GUESS_CHANCE, MYSTERY_GUESS_TOX
	end
	c = math.clamp((c or 50) / 100, 0, 1)
	t = t or 20
	local mult = 1
	local failMult = 1
	if f.kind == "Double" then
		mult = Config.Specials.Double.POINTS_MULT
		failMult = Config.Specials.Double.GAUGE_FAIL_MULT
	elseif f.kind == "Mystery" then
		mult = Config.Specials.Mystery.PAYOUT_MULT
	end
	local successGauge = Config.Gauge.SUCCESS_MULT * t
	local failGauge = res * t * failMult
	if gauge + successGauge >= cap then
		return -math.huge -- certain knockout
	end
	local pKO = (gauge + failGauge >= cap) and (1 - c) or 0
	local ep = c * t * mult
	local eGauge = c * successGauge + (1 - c) * failGauge
	return ep - lambda * eGauge - tune.koPenalty * pKO
end

function BotBrain.Decide(p, flasks, left, rng: Random?): (number, boolean)
	local tune = BotBrain.PERSONALITIES[p.personality or "Balanced"] or BotBrain.PERSONALITIES.Balanced
	local r = rng or Random.new()
	local bestId, bestScore = 0, -math.huge
	for _, f in flasks do
		local s = score(p, f, left, tune)
		if s > -math.huge then
			s += (r:NextNumber() - 0.5) * tune.noise
		end
		if s > bestScore then
			bestId, bestScore = f.id, s
		end
	end
	-- Skip: gauge -3, no points. Worth it when every flask looks bad.
	if (p.skipsLeft or 0) > 0 then
		local pressure = 1 + (p.gauge or 0) / math.max(p.cap or 100, 1) * 2
		local skipScore = tune.lambda * pressure * -Config.Round.SKIP_GAUGE_DELTA - 2
		if skipScore > bestScore then
			return 0, false
		end
	end
	if bestId == 0 then
		-- Nothing safe and no skips: drink the lowest-toxicity non-Mirror flask.
		local lowT = math.huge
		for _, f in flasks do
			if f.kind ~= "Mirror" and (f.toxicity or 99) < lowT then
				bestId, lowT = f.id, f.toxicity
			end
		end
		if bestId == 0 then bestId = 1 end
	end
	local useSteady = false
	if (p.steadyLeft or 0) > 0 then
		local f = flasks[bestId]
		useSteady = f ~= nil and f.kind ~= "Antidote" and f.kind ~= "Mirror" and (f.toxicity or 0) >= 20
	end
	return bestId, useSteady
end

function BotBrain.ThinkDelay(rng: Random?): number
	local r = rng or Random.new()
	return 1 + r:NextNumber() * 4
end

function BotBrain.Init() end
function BotBrain.Start() end

return BotBrain
