-- FlaskRng (owner: Agent A). Server-only flask generation + the single drink roll.
-- One Random per table (FlaskRng.NewRng). Pure functions: safe to require/test in edit mode.
--
-- PUBLIC API
--   FlaskRng.NewRng(seed?) -> Random
--   FlaskRng.Generate(rng, round, specialsEnabled?) -> { Flask }   (3 entries, id 1..3)
--       Flask = { id, kind, chance, toxicity, modelName }   (server truth; never hidden)
--   FlaskRng.EffectiveChance(flask, steadyApplied) -> integer 0..100
--       The ONLY number used both for display and for the roll.
--   FlaskRng.Roll(rng, chance) -> (success, roll)   roll = NextInteger(0,99); success = roll < chance
--   FlaskRng.PickFailEffect(rng) -> FailEffect
--   FlaskRng.LowestToxicityId(flasks) -> flaskId   (timeout auto-pick; never Mirror)
--
-- Rules (Config.Flask / Config.Specials):
--   T = randint(TOX_MIN, TOX_MAX); at least one slot has base T <= SAFE_TOX_MAX;
--   from round LATE_ROUND_START every flask gets +LATE_ROUND_TOX_BONUS T;
--   C = Config.ComputeChance(T, randint(-JITTER, JITTER)) on the final T.
--   Specials: each slot 15% (CHANCE_PER_SLOT), at most MAX_PER_ROUND per round.
--     Double / Mystery keep their rolled T and C (modifiers apply on resolve).
--     Antidote / Mirror are certain effects: chance 100, toxicity 0 (no roll can fail).
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local FlaskCatalog = require(Shared:WaitForChild("FlaskCatalog"))

local FlaskRng = {}

FlaskRng.SPECIAL_KINDS = { "Antidote", "Mystery", "Double", "Mirror" }
FlaskRng.CERTAIN_KINDS = { Antidote = true, Mirror = true }

function FlaskRng.NewRng(seed: number?): Random
	if seed then
		return Random.new(seed)
	end
	return Random.new()
end

local function rollNormal(rng: Random, round: number, forceSafe: boolean)
	local F = Config.Flask
	local t
	if forceSafe then
		t = rng:NextInteger(F.TOX_MIN, F.SAFE_TOX_MAX)
	else
		t = rng:NextInteger(F.TOX_MIN, F.TOX_MAX)
	end
	return t
end

function FlaskRng.Generate(rng: Random, round: number, specialsEnabled: boolean?)
	local F = Config.Flask
	local S = Config.Specials
	if specialsEnabled == nil then
		specialsEnabled = S.ENABLED_DEFAULT
	end
	local count = F.COUNT

	-- 1. Base toxicities, with the safe-flask guarantee.
	local tox = table.create(count, 0)
	local hasSafe = false
	for i = 1, count do
		tox[i] = rollNormal(rng, round, false)
		if tox[i] <= F.SAFE_TOX_MAX then
			hasSafe = true
		end
	end
	local safeSlot = nil
	if not hasSafe then
		safeSlot = rng:NextInteger(1, count)
		tox[safeSlot] = rollNormal(rng, round, true)
	end

	-- 2. Specials (max per round). The guaranteed-safe slot is never turned into Double/Mystery.
	local kinds = table.create(count, "Normal")
	if specialsEnabled then
		local specials = 0
		for i = 1, count do
			if specials >= S.MAX_PER_ROUND then
				break
			end
			if rng:NextNumber() < S.CHANCE_PER_SLOT then
				local kind = FlaskRng.SPECIAL_KINDS[rng:NextInteger(1, #FlaskRng.SPECIAL_KINDS)]
				if i == safeSlot and (kind == "Double" or kind == "Mystery") then
					kind = "Antidote"
				end
				kinds[i] = kind
				specials += 1
			end
		end
	end

	-- 3. Late-round bonus + chance.
	local lateBonus = (round >= F.LATE_ROUND_START) and F.LATE_ROUND_TOX_BONUS or 0
	local flasks = table.create(count)
	for i = 1, count do
		local kind = kinds[i]
		local t, c
		if FlaskRng.CERTAIN_KINDS[kind] then
			t, c = 0, 100
		else
			t = tox[i] + lateBonus
			c = Config.ComputeChance(t, rng:NextInteger(-F.CHANCE_JITTER, F.CHANCE_JITTER))
		end
		flasks[i] = {
			id = i,
			kind = kind,
			chance = c,
			toxicity = t,
			modelName = FlaskCatalog.MODEL_NAMES[i] or FlaskCatalog.MODEL_NAMES[1],
		}
	end
	return flasks
end

-- Displayed chance == rolled chance. Steady Hand adds CHANCE_BONUS (capped at 100).
function FlaskRng.EffectiveChance(flask, steadyApplied: boolean?): number
	local c = flask.chance
	if steadyApplied and not FlaskRng.CERTAIN_KINDS[flask.kind] then
		c += Config.SteadyHand.CHANCE_BONUS
	end
	return math.clamp(math.floor(c), 0, 100)
end

-- roll in [0,99]; P(success) = chance/100 exactly for integer chance.
function FlaskRng.Roll(rng: Random, chance: number): (boolean, number)
	local roll = rng:NextInteger(0, 99)
	return roll < chance, roll
end

function FlaskRng.PickFailEffect(rng: Random): string
	local kinds = Config.FailEffects.KINDS
	return kinds[rng:NextInteger(1, #kinds)]
end

function FlaskRng.LowestToxicityId(flasks): number
	local bestId, bestT = nil, math.huge
	for _, f in flasks do
		if f.kind ~= "Mirror" and f.toxicity < bestT then
			bestId, bestT = f.id, f.toxicity
		end
	end
	return bestId or 1
end

function FlaskRng.Init() end
function FlaskRng.Start() end

return FlaskRng
