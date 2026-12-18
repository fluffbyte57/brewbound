-- RoundStateMachine (owner: Agent A). Runs one match on a table object (see TableService):
-- Waiting -> Intro -> Reveal -> Picking -> DrinkReveal -> Settle -> (next | GameOver).
--
-- PUBLIC API
--   RoundStateMachine.RunMatch(tbl) -> { stayers = {participant} }   yields until GameOver ends.
--   RoundStateMachine.HandleChoose / HandleSkip / HandleSteady(player, flaskId?)  (remote handlers)
--   RoundStateMachine.BuildStandings(tbl) -> {Types.MatchStanding}
--   RoundStateMachine.LeftNeighbour(tbl, p) -> participant?
--   RoundStateMachine.FlasksFor(tbl, p) -> {Types.FlaskInfo}   (per-player payload)
--   RoundStateMachine._setClock(fn)   tests only (edit mode has no advancing time())
--   RoundStateMachine.BotTakeover(tbl, p)   p was just converted from a human Rosie to NPC Rosie mid-match:
--       if it is Picking and p has not picked, BotBrain decides within the round (no stall, no double pick).
--   RoundStateMachine.SetHostAfkHandler(fn(player))   called when a human Rosie (p.isHostPlayer) reaches
--       Config.HumanRosie.AFK_TIMEOUT_STREAK consecutive timed-out picks (BecomeRosieService resets her).
-- Human Rosie (Become Rosie, p.isHostPlayer): a real participant in seat 2 but never counted as a "human" for
--   abort / rematch votes / rewards (no Glimmer, XP, stats, badges, ranked); her drink animates her body
--   (NpcHost.HostDrink with PickedBy = her userId). TableState seats carry isHost (NPC or human Rosie).
--
-- tbl fields used: id, model?, mode, rules{rounds, specials}, seats[1..6], state, round,
--   firstSeat, rng, flasks, timeScale (1), silent (tests), allowBotsOnly (tests),
--   recordRolls (tests -> tbl.rollLog), aborted, rematchVotes, GetAudience().
--   layout ("Round" | "Bar"): at a Solo bar (tbl.layout == "Bar", 2 participants: the player in
--   seat 1, Rosie bot in seat 2) DrinkReveal uses Config.Solo.DRINK_TIME per drinker, Rosie's drink is
--   animated (NpcHost.HostDrink), a human's picked counter flask is hidden (NpcHost.MarkPicked), quips
--   use the Solo/Rosie line sets. TableState info also carries `layout`.
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local FlaskRng = require(script.Parent:WaitForChild("FlaskRng"))
local GaugeService = require(script.Parent:WaitForChild("GaugeService"))
local BotBrain = require(script.Parent:WaitForChild("BotBrain"))
local NpcHost = require(script.Parent:WaitForChild("NpcHost"))
local RemoteGuard = require(script.Parent:WaitForChild("RemoteGuard"))

local RoundStateMachine = {}

local now = time
function RoundStateMachine._setClock(fn)
	now = fn or time
end

local PRESENCE_TIMEOUT = 30
local QUIP_CHANCE = 0.4

local remotesCache = nil
local function remotes()
	if remotesCache == nil then
		local ok, r = pcall(require, Shared:WaitForChild("Remotes"))
		remotesCache = ok and r or false
	end
	return remotesCache or nil
end

local function audience(tbl)
	if tbl.silent or not tbl.GetAudience then return {} end
	return tbl.GetAudience()
end

local function fireAll(tbl, name, ...)
	local list = audience(tbl)
	if #list == 0 then return end
	local r = remotes()
	local ev = r and r[name]
	if not ev then return end
	for _, plr in list do
		ev:FireClient(plr, ...)
	end
end

local function scaled(tbl, s: number): number
	return s * (tbl.timeScale or 1)
end

local function participants(tbl)
	local list = {}
	for i = 1, Config.Table.MAX_PLAYERS do
		local p = tbl.seats[i]
		if p then table.insert(list, p) end
	end
	return list
end

local function living(tbl)
	local list = {}
	for _, p in participants(tbl) do
		if not p.knockedOut and not p.left then table.insert(list, p) end
	end
	return list
end

local function humansPresent(tbl): number
	local n = 0
	for _, p in participants(tbl) do
		if not p.isBot and not p.isHostPlayer and not p.left then n += 1 end
	end
	return n
end

-- "Human" for votes / rewards = a real challenger (a human Rosie is excluded).
local function isChallenger(p): boolean
	return not p.isBot and not p.isHostPlayer
end

local hostAfkHandler = nil
function RoundStateMachine.SetHostAfkHandler(fn)
	hostAfkHandler = fn
end

local function seatsInfo(tbl)
	local out = {}
	for _, p in participants(tbl) do
		if not p.left then
			table.insert(out, {
				seatIndex = p.seatIndex,
				userId = p.userId,
				isBot = p.isBot,
				personality = p.personality,
				displayName = p.displayName,
				isHost = GaugeService.IsHostSeat(p),
			})
		end
	end
	return out
end

local function setModelAttrs(tbl)
	local m = tbl.model
	if not m then return end
	m:SetAttribute("State", tbl.state)
	m:SetAttribute("Round", tbl.round or 0)
	m:SetAttribute("MaxRounds", tbl.maxRounds or Config.Round.ROUNDS_PER_MATCH)
	m:SetAttribute("EndsAt", tbl.endsAt or 0)
	m:SetAttribute("FirstSeat", tbl.firstSeat or 1)
	m:SetAttribute("Mode", tbl.mode)
	m:SetAttribute("MatchId", tbl.matchId or "")
end

-- Changes state, sets timers (server clock) and broadcasts TableState.
local function setState(tbl, state: string, duration: number, drinkerUserId: number?)
	local d = scaled(tbl, duration)
	tbl.state = state
	tbl.phaseEnd = now() + d
	tbl.endsAt = workspace:GetServerTimeNow() + d
	setModelAttrs(tbl)
	fireAll(tbl, "TableState", tbl.id, state, tbl.endsAt, {
		duration = d,
		round = tbl.round or 0,
		maxRounds = tbl.maxRounds or Config.Round.ROUNDS_PER_MATCH,
		firstSeat = tbl.firstSeat or 1,
		mode = tbl.mode,
		seats = seatsInfo(tbl),
		drinkerUserId = drinkerUserId,
		layout = tbl.layout or "Round",
	})
end
RoundStateMachine.SetState = setState

local function waitPhase(tbl, earlyExit)
	while not tbl.aborted and now() < tbl.phaseEnd do
		if earlyExit and earlyExit() then break end
		task.wait(math.min(0.1, math.max(0, tbl.phaseEnd - now())))
	end
end

local function checkAbort(tbl)
	if not tbl.allowBotsOnly and humansPresent(tbl) == 0 then
		tbl.aborted = true
	end
	return tbl.aborted
end

local function quip(tbl, category, chance)
	if chance and tbl.rng and tbl.rng:NextNumber() > chance then return end
	pcall(NpcHost.Quip, tbl, category)
end

------------------------------------------------------------------------
-- Helpers exposed for tests / other modules
------------------------------------------------------------------------
-- Left neighbour of p: next occupied, non-KO, present seat in increasing SeatIndex (wraps).
function RoundStateMachine.LeftNeighbour(tbl, p)
	local n = Config.Table.MAX_PLAYERS
	for k = 1, n - 1 do
		local idx = ((p.seatIndex - 1 + k) % n) + 1
		local q = tbl.seats[idx]
		if q and q ~= p and not q.knockedOut and not q.left then
			return q
		end
	end
	return nil
end

-- Per-player FlasksRevealed payload. Steady Hand boost shown == boost rolled.
function RoundStateMachine.FlasksFor(tbl, p)
	local peeks = (p and p.insight and tonumber(p.insight.peekMysteries)) or 0
	local out = {}
	for _, f in tbl.flasks or {} do
		local info = { id = f.id, kind = f.kind, modelName = f.modelName, chance = nil, toxicity = nil }
		local hidden = f.kind == "Mystery" and Config.Specials.Mystery.HIDE_ODDS
		if hidden and peeks > 0 then
			peeks -= 1
			hidden = false
		end
		if not hidden then
			info.chance = FlaskRng.EffectiveChance(f, p ~= nil and p.steadyFlask == f.id)
			info.toxicity = f.toxicity
		end
		table.insert(out, info)
	end
	return out
end

local function sendFlasks(tbl, onlyPlayer: Player?)
	local list = onlyPlayer and { onlyPlayer } or audience(tbl)
	if #list == 0 or tbl.silent then return end
	local r = remotes()
	local ev = r and r.FlasksRevealed
	if not ev then return end
	for _, plr in list do
		local p = GaugeService.GetParticipant(plr)
		if p and p.tbl ~= tbl then p = nil end
		ev:FireClient(plr, tbl.id, RoundStateMachine.FlasksFor(tbl, p))
	end
end

function RoundStateMachine.BuildStandings(tbl)
	local rows = {}
	for _, p in participants(tbl) do
		if not p.left then
			table.insert(rows, { p = p, final = GaugeService.FinalPoints(p) })
		end
	end
	local duel = tbl.layout == "Bar" -- 1v1 vs Rosie: whoever stays standing wins outright
	table.sort(rows, function(a, b)
		if duel and a.p.knockedOut ~= b.p.knockedOut then return not a.p.knockedOut end
		if a.final ~= b.final then return a.final > b.final end
		if a.p.knockedOut ~= b.p.knockedOut then return not a.p.knockedOut end
		if a.p.gauge ~= b.p.gauge then return a.p.gauge < b.p.gauge end
		return a.p.seatIndex < b.p.seatIndex
	end)
	local G = Config.Glimmer
	local standings = {}
	for place, row in rows do
		local p = row.p
		local glimmer = 0
		if isChallenger(p) then
			glimmer = G.JOIN_MATCH + math.floor(row.final / G.POINTS_PER_GLIMMER) + (G.PLACE_BONUS[place] or 0)
			if tbl.mode == "Solo" or tbl.mode == "Bots" then
				glimmer = math.floor(glimmer * G.SOLO_MULT)
			end
		end
		table.insert(standings, {
			userId = p.userId,
			displayName = p.displayName,
			points = row.final,
			place = place,
			knockedOut = p.knockedOut,
			glimmerEarned = glimmer,
			isHost = GaugeService.IsHostSeat(p) or nil,
		})
	end
	return standings
end

------------------------------------------------------------------------
-- Remote handlers (validated by RemoteGuard.CheckPick)
------------------------------------------------------------------------
local function lookup(player)
	local p = GaugeService.GetParticipant(player)
	return p and p.tbl, p
end

function RoundStateMachine.HandleChoose(player, flaskId)
	local tbl, p = lookup(player)
	local ok, err = RemoteGuard.CheckPick(tbl, p, "ChooseFlask", flaskId, now())
	if not ok then return false, err end
	p.pick = flaskId
	p.hasPicked = true
	p.timeoutStreak = 0
	GaugeService.Sync(p)
	return true
end

function RoundStateMachine.HandleSkip(player, arg)
	local tbl, p = lookup(player)
	local ok, err = RemoteGuard.CheckPick(tbl, p, "UseSkip", arg, now())
	if not ok then return false, err end
	p.pick = 0
	p.hasPicked = true
	p.timeoutStreak = 0
	GaugeService.Sync(p)
	return true
end

function RoundStateMachine.HandleSteady(player, flaskId)
	local tbl, p = lookup(player)
	local ok, err = RemoteGuard.CheckPick(tbl, p, "UseSteadyHand", flaskId, now())
	if not ok then return false, err end
	p.steadyFlask = flaskId
	p.steadyLeft -= 1
	GaugeService.Sync(p)
	if p.player and typeof(p.player) == "Instance" then
		p.player:SetAttribute("SteadyFlask", flaskId)
		sendFlasks(tbl, p.player)
	end
	return true
end

-- Spectator cheer: KO'd participant gives a living one +CHEER_TIMER_BONUS on their pick timer.
function RoundStateMachine.HandleCheer(player, targetUserId)
	local tbl, p = lookup(player)
	if not tbl or not p or not p.knockedOut or p.left or p.isHostPlayer then return false, "NotSpectating" end
	if tbl.state ~= "Picking" then return false, "WrongPhase" end
	if type(targetUserId) ~= "number" then return false, "BadArgs" end
	if p.cheersThisRound and p.cheersThisRound >= Config.Spectate.CHEERS_PER_ROUND then return false, "NoCheers" end
	for _, q in participants(tbl) do
		if q.userId == targetUserId and not q.knockedOut and not q.left and not q.hasPicked then
			p.cheersThisRound = (p.cheersThisRound or 0) + 1
			local bonus = scaled(tbl, Config.Spectate.CHEER_TIMER_BONUS)
			q.pickDeadline += bonus
			if q.player and typeof(q.player) == "Instance" then
				q.player:SetAttribute("PickEndsAt", (q.player:GetAttribute("PickEndsAt") or 0) + bonus)
			end
			if q.pickDeadline > tbl.phaseEnd then
				tbl.phaseEnd = q.pickDeadline
			end
			return true
		end
	end
	return false, "BadTarget"
end

function RoundStateMachine.HandleRematchVote(player, yes)
	local tbl, p = lookup(player)
	if not tbl or not p or p.left then return false, "NotSeated" end
	if tbl.state ~= "GameOver" then return false, "WrongPhase" end
	if type(yes) ~= "boolean" then return false, "BadArgs" end
	tbl.rematchVotes = tbl.rematchVotes or {}
	tbl.rematchVotes[p.userId] = yes
	return true
end

------------------------------------------------------------------------
-- Match
------------------------------------------------------------------------
local function isConnected(player): boolean
	local ok, result = pcall(function()
		return player.Presence == Enum.PlayerPresence.Connected
	end)
	if not ok then return true end -- property unavailable: fallback = ready
	return result
end

local function waitForPresence(tbl)
	local deadline = now() + scaled(tbl, PRESENCE_TIMEOUT)
	while not tbl.aborted and now() < deadline do
		local all = true
		for _, p in participants(tbl) do
			if p.player and not p.left and typeof(p.player) == "Instance" and not isConnected(p.player) then
				all = false
				break
			end
		end
		if all then return end
		task.wait(0.25)
	end
end

local function nextOccupiedSeat(tbl, from: number): number
	local n = Config.Table.MAX_PLAYERS
	for k = 1, n do
		local idx = ((from - 1 + k) % n) + 1
		local q = tbl.seats[idx]
		if q and not q.left then return idx end
	end
	return from
end

local function specialSlot(flasks): number
	for _, f in flasks or {} do
		if f.kind ~= "Normal" then return f.id end
	end
	return 0
end

-- FlaskRng.Generate + the Solo bar Mirror switch (Config.Solo.MIRROR_ENABLED = false turns a
-- Mirror Tonic into an Antidote at bars; same certain-flask stats).
local function generateFlasks(tbl, round, specials)
	local flasks = FlaskRng.Generate(tbl.rng, round, specials)
	if tbl.layout == "Bar" and Config.Solo and Config.Solo.MIRROR_ENABLED == false then
		for _, f in flasks do
			if f.kind == "Mirror" then f.kind = "Antidote" end
		end
	end
	return flasks
end

local function beginRound(tbl)
	for _, p in participants(tbl) do
		p.activeEffect = p.pendingEffect
		p.pendingEffect = nil
		p.pick, p.hasPicked, p.steadyFlask = nil, false, nil
		p.cheersThisRound = 0
		if p.player and typeof(p.player) == "Instance" then
			p.player:SetAttribute("SteadyFlask", 0)
			p.player:SetAttribute("ActiveEffect", p.activeEffect or "")
		end
		GaugeService.Sync(p)
	end
end

local function runPicking(tbl)
	local base = Config.Round.PICK_TIME
	local t0 = now()
	local maxD = 0
	for _, p in participants(tbl) do
		local d = base
		if p.insight and tonumber(p.insight.pickTimerBonus) then d += p.insight.pickTimerBonus end
		if p.activeEffect == "PickTimerMinus1" then d -= Config.FailEffects.PICK_TIMER_PENALTY end
		d = math.max(1, d)
		p.pickDeadline = t0 + scaled(tbl, d)
		if not p.knockedOut and not p.left and d > maxD then maxD = d end
		if p.player and typeof(p.player) == "Instance" then
			p.player:SetAttribute("PickEndsAt", workspace:GetServerTimeNow() + scaled(tbl, d))
		end
	end
	setState(tbl, "Picking", math.max(maxD, 1))
	tbl.phaseEnd = math.max(tbl.phaseEnd, t0 + scaled(tbl, maxD))
	quip(tbl, "Picking", 0.25)

	-- Bots think, then lock in.
	for _, p in living(tbl) do
		if p.isBot then
			local delayS = math.min(BotBrain.ThinkDelay(tbl.rng), base - 1)
			task.delay(scaled(tbl, delayS), function()
				if tbl.state ~= "Picking" or p.hasPicked or p.knockedOut then return end
				local id, steady = BotBrain.Decide(p, tbl.flasks, RoundStateMachine.LeftNeighbour(tbl, p), tbl.rng)
				if steady and p.steadyLeft > 0 and id > 0 then
					p.steadyFlask = id
					p.steadyLeft -= 1
				end
				p.pick = id
				p.hasPicked = true
				GaugeService.Sync(p)
			end)
		end
	end

	waitPhase(tbl, function()
		for _, p in living(tbl) do
			if not p.hasPicked then return false end
		end
		return true
	end)

	-- Timeout: lowest-toxicity flask.
	local auto = FlaskRng.LowestToxicityId(tbl.flasks)
	for _, p in living(tbl) do
		if not p.hasPicked then
			p.pick = auto
			p.hasPicked = true
			p.timedOut = true
			GaugeService.Sync(p)
			if p.isHostPlayer and p.player then
				-- Human Rosie AFK guard: N timed-out picks in a row -> NPC Rosie takes over.
				p.timeoutStreak = (p.timeoutStreak or 0) + 1
				local limit = (Config.HumanRosie and Config.HumanRosie.AFK_TIMEOUT_STREAK) or 3
				if p.timeoutStreak >= limit and hostAfkHandler then
					task.spawn(hostAfkHandler, p.player)
				end
			end
		end
	end
end

-- A human Rosie was just turned back into NPC Rosie mid-match (Become Rosie reset): if her pick is still open,
-- let BotBrain choose within this Picking phase. Never picks twice (hasPicked / phase checks).
function RoundStateMachine.BotTakeover(tbl, p)
	if not tbl or not p or not p.isBot then return end
	if tbl.state ~= "Picking" or p.hasPicked or p.knockedOut or p.left or not tbl.flasks then return end
	local remaining = math.max(0, (tbl.phaseEnd or now()) - now())
	local delayS = math.clamp(remaining * 0.4, 0.3, 2)
	local flasks = tbl.flasks
	task.delay(delayS, function()
		if tbl.state ~= "Picking" or tbl.flasks ~= flasks or p.hasPicked or p.knockedOut or p.left or not p.isBot then
			return
		end
		local id, steady = BotBrain.Decide(p, tbl.flasks, RoundStateMachine.LeftNeighbour(tbl, p), tbl.rng)
		if steady and p.steadyLeft > 0 and id > 0 then
			p.steadyFlask = id
			p.steadyLeft -= 1
		end
		p.pick = id
		p.hasPicked = true
		GaugeService.Sync(p)
	end)
end

-- Solo bar: Rosie's drink animation / the human's flask leaving the counter, and rival quips.
local function barDrinkFx(tbl, p, pick, flask, success, res)
	if not tbl.model then return end
	local reactAt = Config.Solo.HOST_DRINK_REACT_AT
	if GaugeService.IsHostSeat(p) then
		-- Rosie drinks (NPC, or a human Rosie's body: PickedBy = her userId).
		local outcome = res.knockedOut and "ko" or (success and "success" or "fail")
		pcall(NpcHost.HostDrink, tbl, pick, outcome, p.userId)
		local cat
		if res.knockedOut then
			cat = "RosieKO"
		elseif res.mirrorKO then
			cat = "Fascinating"
		elseif flask.kind == "Mirror" then
			cat = "Mirror"
		elseif flask.kind == "Antidote" then
			cat = "RosieSuccess"
		else
			cat = success and "RosieSuccess" or "RosieFail"
		end
		task.delay(reactAt, function()
			if tbl.aborted then return end
			if res.mirrorKO then pcall(NpcHost.Gasp, tbl) end
			local chance = 0.75
			if res.knockedOut or res.mirrorKO then chance = nil end -- always say KO lines
			quip(tbl, cat, chance)
		end)
	else
		pcall(NpcHost.MarkPicked, tbl, pick, p.userId)
		if res.knockedOut then
			pcall(NpcHost.Gasp, tbl)
			quip(tbl, "Fascinating")
		elseif res.mirrorKO then
			-- The player's Mirror Tonic knocked Rosie out.
			pcall(NpcHost.HostKnockout, tbl)
			quip(tbl, "RosieKO")
		elseif flask.kind ~= "Normal" then
			quip(tbl, flask.kind, 0.8)
		else
			quip(tbl, success and "Success" or "Fail", 0.6)
		end
	end
end

local function resolveDrinker(tbl, p)
	local bar = tbl.layout == "Bar"
	local pick = p.pick or FlaskRng.LowestToxicityId(tbl.flasks)
	if pick == 0 and p.skipsLeft > 0 then
		local res = GaugeService.ApplySkip(p)
		fireAll(tbl, "DrinkResult", tbl.id, p.userId, 0, true, 0, res.gauge, res.cap, false, nil)
		if bar and GaugeService.IsHostSeat(p) then
			pcall(NpcHost.HostDrink, tbl, 0, "skip", p.userId)
			quip(tbl, "RosieSkip", 0.8)
		else
			quip(tbl, "Skip", QUIP_CHANCE)
		end
		return
	elseif pick == 0 then
		pick = FlaskRng.LowestToxicityId(tbl.flasks)
	end
	local flask = tbl.flasks[pick]
	local chance = FlaskRng.EffectiveChance(flask, p.steadyFlask == pick)
	local success, roll = FlaskRng.Roll(tbl.rng, chance)
	if FlaskRng.CERTAIN_KINDS[flask.kind] then success = true end
	if tbl.recordRolls then
		tbl.rollLog = tbl.rollLog or {}
		table.insert(tbl.rollLog, { chance = chance, success = success, roll = roll, kind = flask.kind })
	end
	local left = RoundStateMachine.LeftNeighbour(tbl, p)
	local res = GaugeService.ApplyDrink(p, flask, success, tbl.rng, left)
	fireAll(tbl, "DrinkResult", tbl.id, p.userId, pick, success, res.pointsDelta, res.gauge, res.cap, res.knockedOut, res.effect)
	if res.mirrorWith then
		-- Neighbour's gauge changed too: send them a 0-point update so UIs refresh.
		local q = res.mirrorWith
		fireAll(tbl, "DrinkResult", tbl.id, q.userId, pick, true, 0, q.gauge, q.cap, q.knockedOut, nil)
	end
	if bar then
		barDrinkFx(tbl, p, pick, flask, success, res)
		return
	end
	if res.knockedOut or res.mirrorKO then
		if tbl.model then pcall(NpcHost.Gasp, tbl) end
		quip(tbl, "Fascinating")
	elseif flask.kind ~= "Normal" then
		quip(tbl, flask.kind, 0.8)
	else
		quip(tbl, success and "Success" or "Fail", QUIP_CHANCE)
	end
end

local function runDrinkReveal(tbl)
	local n = Config.Table.MAX_PLAYERS
	local order = {}
	for k = 0, n - 1 do
		local idx = ((tbl.firstSeat - 1 + k) % n) + 1
		local p = tbl.seats[idx]
		if p and not p.knockedOut and not p.left and p.hasPicked then
			table.insert(order, p)
		end
	end
	local per = Config.Round.DRINK_TIME_PER_PLAYER
	if tbl.layout == "Bar" and Config.Solo and Config.Solo.DRINK_TIME then
		per = Config.Solo.DRINK_TIME
	end
	setState(tbl, "DrinkReveal", math.max(per * #order, per))
	for _, p in order do
		if tbl.aborted then return end
		if not p.knockedOut and not p.left then
			setState(tbl, "DrinkReveal", per, p.userId)
			resolveDrinker(tbl, p)
			waitPhase(tbl)
		end
	end
end

-- Returns true when the match should end after this Settle.
local function runSettle(tbl)
	setState(tbl, "Settle", Config.Round.SETTLE_TIME)
	for _, p in living(tbl) do
		GaugeService.Decay(p)
	end
	waitPhase(tbl)
	if tbl.model then pcall(NpcHost.ClearFlasks, tbl) end
	local alive = living(tbl)
	local present = 0
	for _, p in participants(tbl) do
		if not p.left then present += 1 end
	end
	if #alive == 1 and present >= 2 then
		local winner = alive[1]
		winner.points += Config.Round.LAST_STANDING_BONUS
		winner.lastStanding = true
		GaugeService.Sync(winner)
		if tbl.layout ~= "Bar" then quip(tbl, "LastStanding") end -- bar: GameOver line follows
		return true
	elseif #alive == 0 then
		return true
	end
	return false
end

local function awardAndRecord(tbl, standings)
	local server = script.Parent
	local function lazy(name)
		local mod = server:FindFirstChild(name)
		if not mod then return nil end
		local ok, r = pcall(require, mod)
		return ok and r or nil
	end
	local Currency = lazy("CurrencyService")
	local Data = lazy("DataService")
	local Badges = lazy("BadgeAwards")
	local Levels = lazy("LevelService")
	local matchPlayers = {}
	for _, q in participants(tbl) do
		if q.player and isChallenger(q) and not q.left then table.insert(matchPlayers, q.player) end
	end
	for _, s in standings do
		local p
		for _, q in participants(tbl) do
			if q.userId == s.userId then p = q end
		end
		local player = p and p.player
		if s.userId > 0 and player and typeof(player) == "Instance" and player.Parent and isChallenger(p) then
			-- Agent B computes Glimmer (Solo x0.5, GlimmerX2 pass, party friend bonus) and grants it.
			if Currency and type(Currency.AwardMatch) == "function" then
				local ok, granted = pcall(Currency.AwardMatch, player, {
					points = s.points, place = s.place, mode = tbl.mode, matchPlayers = matchPlayers,
				})
				if ok and type(granted) == "number" then
					s.glimmerEarned = granted
				else
					warn("[RoundStateMachine] AwardMatch failed: " .. tostring(granted))
				end
			elseif Currency and type(Currency.Add) == "function" and s.glimmerEarned > 0 then
				pcall(Currency.Add, player, s.glimmerEarned, "MatchReward")
			end
			-- Agent S: XP / level (writes s.xpEarned, s.level, s.leveledUp into the standing).
			if Levels and type(Levels.AwardMatch) == "function" then
				local ok, err = pcall(Levels.AwardMatch, player, s, #standings)
				if not ok then warn("[RoundStateMachine] LevelService.AwardMatch failed: " .. tostring(err)) end
			end
			if Data and type(Data.RecordMatchStats) == "function" then
				local ok, err = pcall(Data.RecordMatchStats, player, {
					points = s.points, place = s.place, knockedOut = s.knockedOut, mode = tbl.mode,
					longestStreak = p.bestStreak or 0, biggestGulp = p.biggestGulp or 0,
					doubles = p.doublesDrunk or 0, koCount = p.koCount or 0,
				})
				if not ok then warn("[RoundStateMachine] RecordMatchStats failed: " .. tostring(err)) end
			end
			if Badges and type(Badges.OnMatchFinished) == "function" then
				pcall(Badges.OnMatchFinished, p, s)
			end
		end
	end
	if tbl.mode == "Ranked" and Data and type(Data.ApplyRankedMatch) == "function" then
		local humansOnly = {}
		for _, s in standings do
			local sp = nil
			for _, q in participants(tbl) do
				if q.userId == s.userId then sp = q end
			end
			if s.userId > 0 and not (sp and sp.isHostPlayer) then table.insert(humansOnly, s) end
		end
		if #humansOnly >= 2 then
			local ok, err = pcall(Data.ApplyRankedMatch, humansOnly)
			if not ok then warn("[RoundStateMachine] ApplyRankedMatch failed: " .. tostring(err)) end
		end
	end
end

function RoundStateMachine.RunMatch(tbl)
	tbl.aborted = false
	tbl.matchId = HttpService:GenerateGUID(false)
	tbl.rng = tbl.rng or FlaskRng.NewRng()
	tbl.maxRounds = (tbl.rules and tbl.rules.rounds) or Config.Round.ROUNDS_PER_MATCH
	local specials = Config.Specials.ENABLED_DEFAULT
	if tbl.rules and tbl.rules.specials ~= nil then specials = tbl.rules.specials end
	tbl.round = 0
	tbl.rematchVotes = {}
	tbl.flasks, tbl.nextFlasks = nil, nil
	for _, p in participants(tbl) do
		p.tbl = tbl
		GaugeService.SetupForMatch(p, tbl.mode)
	end
	tbl.firstSeat = nextOccupiedSeat(tbl, Config.Table.MAX_PLAYERS)

	if tbl.model then pcall(NpcHost.Setup, tbl) end
	setState(tbl, "Waiting", PRESENCE_TIMEOUT)
	waitForPresence(tbl)

	setState(tbl, "Intro", Config.Round.INTRO_TIME)
	quip(tbl, "Welcome")
	waitPhase(tbl)

	for round = 1, tbl.maxRounds do
		if checkAbort(tbl) then break end
		tbl.round = round
		beginRound(tbl)

		tbl.flasks = tbl.nextFlasks or generateFlasks(tbl, round, specials)
		tbl.nextFlasks = (round < tbl.maxRounds) and generateFlasks(tbl, round + 1, specials) or nil
		local nextSlot = specialSlot(tbl.nextFlasks)
		for _, p in participants(tbl) do
			if p.player and typeof(p.player) == "Instance" then
				local sees = p.insight and p.insight.seeNextSpecialSlot
				p.player:SetAttribute("NextSpecialSlot", sees and nextSlot or 0)
			end
		end

		-- Reveal = odds on show, then (Config.Flask.SHUFFLE) the flasks spin and swap places in the last
		-- SHUFFLE.TIME seconds of the phase, so players have to track where each one went.
		local SH = Config.Flask.SHUFFLE
		local shuffleT = (SH and SH.ENABLED and tbl.model) and SH.TIME or 0
		setState(tbl, "Reveal", Config.Round.REVEAL_TIME + shuffleT)
		if tbl.model then pcall(NpcHost.SpawnFlasks, tbl, tbl.flasks) end
		if shuffleT > 0 then
			local phaseEnd, myFlasks = tbl.phaseEnd, tbl.flasks
			local d = scaled(tbl, shuffleT)
			task.spawn(function()
				while now() < phaseEnd - d and not tbl.aborted do task.wait(0.05) end
				if tbl.aborted or tbl.flasks ~= myFlasks or tbl.state ~= "Reveal" then return end
				pcall(NpcHost.ShuffleFlasks, tbl, math.max(phaseEnd - now() - 0.1, 0.3), SH.SWAPS)
			end)
		end
		sendFlasks(tbl)
		if round == Config.Flask.LATE_ROUND_START then
			quip(tbl, "LateRound")
		else
			quip(tbl, "Reveal", 0.5)
		end
		waitPhase(tbl)
		if checkAbort(tbl) then break end

		runPicking(tbl)
		if checkAbort(tbl) then break end

		runDrinkReveal(tbl)
		if checkAbort(tbl) then break end

		local ended = runSettle(tbl)
		if Config.Round.FIRST_SEAT_ROTATES then
			tbl.firstSeat = nextOccupiedSeat(tbl, tbl.firstSeat)
		end
		if ended or checkAbort(tbl) then break end
	end

	if tbl.model then pcall(NpcHost.ClearFlasks, tbl) end
	tbl.flasks, tbl.nextFlasks = nil, nil

	local standings = RoundStateMachine.BuildStandings(tbl)
	tbl.lastStandings = standings
	if not tbl.aborted then
		awardAndRecord(tbl, standings)
	end

	local voteTime = math.max(Config.Round.GAMEOVER_TIME, Config.Round.REMATCH_VOTE_TIME)
	setState(tbl, "GameOver", voteTime)
	fireAll(tbl, "MatchEnded", tbl.id, standings)
	if tbl.onMatchEnded then
		pcall(tbl.onMatchEnded, tbl, standings)
	end
	if tbl.layout == "Bar" and standings[1] then
		local top = standings[1]
		local topIsHost = top.isHost == true or (top.userId or 0) <= 0
		if not topIsHost then
			quip(tbl, "SoloPlayerWins")
		else
			quip(tbl, top.knockedOut and "SoloRosieWinsKO" or "SoloRosieWins")
		end
	else
		quip(tbl, "GameOver")
	end
	if not tbl.aborted then
		waitPhase(tbl, function()
			for _, p in participants(tbl) do
				if isChallenger(p) and not p.left and tbl.rematchVotes[p.userId] == nil then
					return false
				end
			end
			return humansPresent(tbl) > 0
		end)
	end

	-- Rematch: yes-voters stay if yes >= no and at least one yes.
	local yes, no, stayers = 0, 0, {}
	for _, p in participants(tbl) do
		if isChallenger(p) and not p.left then
			local v = tbl.rematchVotes[p.userId]
			if v == true then
				yes += 1
				table.insert(stayers, p)
			else
				no += 1
			end
		end
	end
	if yes == 0 or yes < no or tbl.aborted then
		stayers = {}
	end
	return { stayers = stayers, standings = standings, aborted = tbl.aborted }
end

function RoundStateMachine.Init() end

function RoundStateMachine.Start()
	local r = remotes()
	if not r then return end
	RemoteGuard.Connect(r.ChooseFlask, "ChooseFlask", function(player, flaskId)
		RoundStateMachine.HandleChoose(player, flaskId)
	end)
	RemoteGuard.Connect(r.UseSkip, "UseSkip", function(player, arg)
		RoundStateMachine.HandleSkip(player, arg)
	end)
	RemoteGuard.Connect(r.UseSteadyHand, "UseSteadyHand", function(player, flaskId)
		RoundStateMachine.HandleSteady(player, flaskId)
	end)
	RemoteGuard.Connect(r.Cheer, "Cheer", function(player, targetUserId)
		RoundStateMachine.HandleCheer(player, targetUserId)
	end)
	RemoteGuard.Connect(r.RematchVote, "RematchVote", function(player, yes)
		RoundStateMachine.HandleRematchVote(player, yes)
	end)
end

return RoundStateMachine
