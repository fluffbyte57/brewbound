-- GaugeService (owner: Agent A). Fizz Gauge, points, knockouts and revive for every
-- participant (players and bots). Server-authoritative; mirrors attributes per CONTRACT s2.
--
-- PUBLIC API (other agents)
--   GaugeService.Revive(player, fraction?) -> (boolean, err?)
--       Revives a knocked-out player at fraction*cap (default Config.Revive.RETURN_GAUGE_FRACTION).
--       Checks: knocked out, table live (not Waiting/GameOver), mode ~= Ranked,
--       <= Config.Revive.MAX_PER_MATCH per match. Does NOT charge anything (MonetizationService does).
--   GaugeService.CanRevive(player) -> (boolean, err?)
--   GaugeService.GetParticipant(player) -> participant?   (read-only use please)
--   GaugeService.OnKnockout / OnRevived : {Connect(fn(participant))}
--
-- INTERNAL API (TableService / RoundStateMachine)
--   NewParticipant(opts) / SetupForMatch(p, mode) / Sync(p) / ApplyDrink(p, flask, success, rng, left)
--   ApplySkip(p) / Decay(p) / FinalPoints(p) / Register(player, p) / Unregister(player)
--   IsHostSeat(p) -> boolean   Rosie's seat: NPC Rosie (p.isHostBot) or a human Rosie (p.isHostPlayer,
--       Become Rosie). Human Rosie: base stats only (no upgrades/passes), no revives, gauge mirrored to the seat.
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local GaugeService = {}

local function newSignal()
	local handlers = {}
	local sig = {}
	function sig:Connect(fn)
		table.insert(handlers, fn)
		return { Disconnect = function()
			local i = table.find(handlers, fn)
			if i then table.remove(handlers, i) end
		end }
	end
	function sig:Fire(...)
		for _, fn in table.clone(handlers) do
			task.spawn(fn, ...)
		end
	end
	return sig
end

GaugeService.OnKnockout = newSignal()
GaugeService.OnRevived = newSignal()

local byPlayer: { [Player]: any } = {}

local function round1(x: number): number
	return math.floor(x * 10 + 0.5) / 10
end

local function lazy(name: string)
	local server = ServerScriptService:FindFirstChild("Server")
	local mod = server and server:FindFirstChild(name)
	if not mod then return nil end
	local ok, res = pcall(require, mod)
	return ok and res or nil
end

------------------------------------------------------------------------
-- Participants
------------------------------------------------------------------------
-- opts: {player?, userId, seatIndex, isBot, personality?, displayName, seatInstance?, tbl?}
function GaugeService.NewParticipant(opts)
	return {
		player = opts.player,
		userId = opts.userId,
		seatIndex = opts.seatIndex,
		isBot = opts.isBot == true,
		personality = opts.personality,
		displayName = opts.displayName or "?",
		seatInstance = opts.seatInstance,
		tbl = opts.tbl,
		gauge = 0,
		cap = Config.Gauge.BASE_CAP,
		resistance = Config.Gauge.BASE_RESISTANCE,
		points = 0,
		knockedOut = false,
		left = false,
		skipsLeft = Config.Round.SKIPS_PER_MATCH,
		steadyLeft = 0,
		steadyFlask = nil, -- flaskId boosted this round
		pick = nil, -- flaskId (0 = skip) this round
		hasPicked = false,
		revivesUsed = 0,
		insight = {},
		pendingEffect = nil, -- applied next round
		activeEffect = nil,
		pickDeadline = 0, -- server time() personal pick deadline
		cheeredThisRound = false,
		koCount = 0,
		doublesDrunk = 0,
		biggestGulp = 0,
		streak = 0,
		bestStreak = 0,
	}
end

function GaugeService.IsHostSeat(p): boolean
	return p ~= nil and (p.isHostBot == true or p.isHostPlayer == true)
end

-- Stats for a match. Ranked => fixed Config.Ranked; else UpgradeService (if implemented).
function GaugeService.SetupForMatch(p, mode: string)
	p.gauge, p.points, p.knockedOut, p.left = 0, 0, false, false
	p.skipsLeft = Config.Round.SKIPS_PER_MATCH
	p.revivesUsed = 0
	p.streak, p.bestStreak, p.koCount, p.doublesDrunk, p.biggestGulp = 0, 0, 0, 0, 0
	p.pendingEffect, p.activeEffect = nil, nil
	p.steadyFlask, p.pick, p.hasPicked = nil, nil, false
	p.insight = {}
	if mode == "Ranked" then
		p.cap = Config.Ranked.GAUGE_CAP
		p.resistance = Config.Ranked.RESISTANCE
		p.steadyLeft = Config.Ranked.STEADY_USES
	else
		p.cap = Config.Gauge.BASE_CAP
		p.resistance = Config.Gauge.BASE_RESISTANCE
		p.steadyLeft = Config.Upgrades.steady[0]
		if p.player and not p.isBot and not p.isHostPlayer then
			local us = lazy("UpgradeService")
			if us and type(us.GetEffectiveStats) == "function" then
				local ok, stats = pcall(us.GetEffectiveStats, p.player, mode)
				if ok and type(stats) == "table" then
					p.cap = tonumber(stats.cap) or p.cap
					p.resistance = tonumber(stats.resistance) or p.resistance
					p.steadyLeft = tonumber(stats.steadyUses) or p.steadyLeft
					if type(stats.insight) == "table" then p.insight = stats.insight end
				end
			end
		end
	end
	GaugeService.Sync(p)
end

local function setAttrs(target: Instance?, p)
	if not target then return end
	target:SetAttribute("Gauge", p.gauge)
	target:SetAttribute("GaugeCap", p.cap)
	target:SetAttribute("Points", p.points)
	target:SetAttribute("KnockedOut", p.knockedOut)
	target:SetAttribute("SkipsLeft", p.skipsLeft)
	target:SetAttribute("SteadyLeft", p.steadyLeft)
	target:SetAttribute("HasPicked", p.hasPicked)
end

function GaugeService.Sync(p)
	if p.player and typeof(p.player) == "Instance" and p.player.Parent then
		setAttrs(p.player, p)
	end
	if (p.isBot or p.isHostPlayer) and p.seatInstance then
		setAttrs(p.seatInstance, p)
		p.seatInstance:SetAttribute("BotName", p.displayName)
	end
end

function GaugeService.ClearAttributes(target: Instance?, isBotSeat: boolean?)
	if not target then return end
	for _, k in { "Gauge", "GaugeCap", "Points", "KnockedOut", "SkipsLeft", "SteadyLeft", "HasPicked" } do
		target:SetAttribute(k, nil)
	end
	if isBotSeat then target:SetAttribute("BotName", nil) end
end

function GaugeService.Register(player: Player, p)
	byPlayer[player] = p
end
function GaugeService.Unregister(player: Player)
	byPlayer[player] = nil
end
function GaugeService.GetParticipant(player: Player)
	return byPlayer[player]
end

------------------------------------------------------------------------
-- Gauge math
------------------------------------------------------------------------
local function checkKO(p): boolean
	if not p.knockedOut and p.gauge >= p.cap then
		p.knockedOut = true
		p.koCount += 1
		GaugeService.OnKnockout:Fire(p)
		return true
	end
	return false
end
GaugeService.CheckKO = checkKO

-- Resolves one drink. `left` = left-neighbour participant (Mirror only).
-- Returns {pointsDelta, gauge, cap, knockedOut, effect, mirrorWith, mirrorKO}
function GaugeService.ApplyDrink(p, flask, success: boolean, rng: Random, left)
	local res = { pointsDelta = 0, effect = nil, mirrorWith = nil, mirrorKO = false }
	local kind, t = flask.kind, flask.toxicity
	if kind == "Antidote" then
		p.gauge = math.max(Config.Gauge.MIN, p.gauge + Config.Specials.Antidote.GAUGE_DELTA)
		res.pointsDelta = Config.Specials.Antidote.POINTS
	elseif kind == "Mirror" then
		if left and left ~= p then
			p.gauge, left.gauge = left.gauge, p.gauge
			res.mirrorWith = left
			res.mirrorKO = checkKO(left)
			GaugeService.Sync(left)
		end
	elseif success then
		local pts = t
		if kind == "Double" then
			pts = t * Config.Specials.Double.POINTS_MULT
		elseif kind == "Mystery" then
			pts = math.floor(t * Config.Specials.Mystery.PAYOUT_MULT + 0.5)
		end
		res.pointsDelta = pts
		p.gauge = round1(p.gauge + Config.Gauge.SUCCESS_MULT * t)
	else
		local add = p.resistance * t
		if kind == "Double" then
			add *= Config.Specials.Double.GAUGE_FAIL_MULT
		end
		p.gauge = round1(p.gauge + add)
		res.effect = rng and (function()
			local kinds = Config.FailEffects.KINDS
			return kinds[rng:NextInteger(1, #kinds)]
		end)() or Config.FailEffects.KINDS[1]
		p.pendingEffect = res.effect
	end
	if kind == "Double" then p.doublesDrunk += 1 end
	if success then
		p.streak += 1
		if p.streak > p.bestStreak then p.bestStreak = p.streak end
	else
		p.streak = 0
	end
	if t > p.biggestGulp then p.biggestGulp = t end
	p.points += res.pointsDelta
	res.knockedOut = checkKO(p)
	res.gauge, res.cap = p.gauge, p.cap
	GaugeService.Sync(p)
	return res
end

function GaugeService.ApplySkip(p)
	p.skipsLeft = math.max(0, p.skipsLeft - 1)
	p.points += Config.Round.SKIP_POINTS
	p.gauge = math.max(Config.Gauge.MIN, round1(p.gauge + Config.Round.SKIP_GAUGE_DELTA))
	GaugeService.Sync(p)
	return { pointsDelta = Config.Round.SKIP_POINTS, gauge = p.gauge, cap = p.cap, knockedOut = p.knockedOut }
end

function GaugeService.Decay(p)
	if p.knockedOut or p.left then return end
	p.gauge = math.max(Config.Gauge.MIN, round1(p.gauge - Config.Gauge.DECAY_PER_ROUND))
	GaugeService.Sync(p)
end

-- Final match points: knocked-out players keep KO_POINTS_KEEP.
function GaugeService.FinalPoints(p): number
	if p.knockedOut then
		return math.floor(p.points * Config.Round.KO_POINTS_KEEP + 0.5)
	end
	return p.points
end

------------------------------------------------------------------------
-- Revive hook (MonetizationService.TryRevive calls this after charging / token)
------------------------------------------------------------------------
local LIVE = { Intro = true, Reveal = true, Picking = true, DrinkReveal = true, Settle = true }

function GaugeService.CanRevive(player): (boolean, string?)
	local p = byPlayer[player]
	if not p then return false, "NotSeated" end
	if p.isHostPlayer then return false, "HostNoRevive" end
	if not p.knockedOut then return false, "NotKnockedOut" end
	if p.left then return false, "LeftTable" end
	local tbl = p.tbl
	if not tbl or not LIVE[tbl.state] then return false, "MatchNotLive" end
	if tbl.mode == "Ranked" and not Config.Ranked.ALLOW_REVIVES then return false, "RankedNoRevive" end
	if p.revivesUsed >= Config.Revive.MAX_PER_MATCH then return false, "AlreadyRevived" end
	return true, nil
end

function GaugeService.Revive(player, fraction: number?): (boolean, string?)
	local ok, err = GaugeService.CanRevive(player)
	if not ok then return false, err end
	local p = byPlayer[player]
	local f = tonumber(fraction) or Config.Revive.RETURN_GAUGE_FRACTION
	f = math.clamp(f, 0, 0.95)
	p.revivesUsed += 1
	p.knockedOut = false
	p.gauge = round1(p.cap * f)
	GaugeService.Sync(p)
	GaugeService.OnRevived:Fire(p)
	return true, nil
end
GaugeService.RevivePlayer = GaugeService.Revive

function GaugeService.Init() end

function GaugeService.Start()
	Players.PlayerRemoving:Connect(function(player)
		byPlayer[player] = nil
	end)
end

return GaugeService
