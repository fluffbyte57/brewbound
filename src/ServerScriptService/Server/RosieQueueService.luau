-- RosieQueueService (owner: Agent S). ONE server-wide, first-come-first-served queue for Rosie's lobby bars
-- (Workspace.RosieBars -> TableService tables with tbl.rosieBar = true).
--
-- Flow: Join -> wait in line -> when a bar is free (no match running, nobody seated, no pending call) the
--   first eligible entry is popped, gets RosieQueueCall(barId, seatsAt) and is seated on Seat1 after
--   Config.RosieQueue.CALL_SECONDS (TableService.SeatPlayer, bypassLock). Entries whose player left are dropped;
--   entries whose player is busy (seated at any table / no live character) are skipped but KEEP their place.
--   One match per turn: while the queue is non-empty nobody stays for a rematch at a Rosie bar
--   (TableService.SetRematchBlocker); with an empty queue the normal rematch vote applies.
--   No valid Rosie bar -> Join falls back to TableService.JoinQueue(player, "Solo") (private SoloBars).
-- Paid skips (Config.Products.QueueBoost / QueueFront): MonetizationService.ProcessReceipt stores a token in
--   profile.queueTokens and calls OnQueueProductGranted. Tokens are spent here (DataService.Update, atomic)
--   only when they help: Boost moves you up Config.Products.QueueBoost.spots places but never above a
--   front-buyer; Front puts you right after earlier front-buyers (ordered by purchase time). Unused tokens
--   stay in the profile and are applied automatically on your next Join.
--
-- PUBLIC API
--   RosieQueueService.Join(player) -> Result{data = QueueState (+ queued, position | fallback={tableId,seatIndex})}
--   RosieQueueService.Leave(player) -> Result{data = QueueState}
--   RosieQueueService.GetState(player?) -> QueueState   (personalised: yourPosition, estimatedTurnSeconds)
--   RosieQueueService.IsQueued(player) -> boolean;  QueueLength() -> number
--   RosieQueueService.OnQueueProductGranted(player, kind "boost"|"front")   (MonetizationService only)
--   RosieQueueService.HasValidBars() -> boolean
--   Become Rosie (Agent S): RosieQueueService.Refresh() (re-broadcast + pump), BarIdleForHost(tbl) -> boolean
--   (no match, no challenger, no pending call), HasCall(barId). A bar with tbl.hostPending (a buyer waiting to
--   become Rosie there) gets no new calls and no rematch. A human Rosie (p.isHostPlayer) is never the bar's
--   "human": QueueState.hosts = {[barId] = {userId, displayName}}, playing[i].hostName. A Rosie (or a buyer
--   waiting to become one) cannot Join (err "YouAreRosie").
-- Remotes: RosieQueue (RF, RemoteGuard), RosieQueueState (broadcast, debounced), RosieQueueCall.
-- Player attribute QueuePos (0 = not queued). Bar model attribute NoRematch (true while the queue is non-empty).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local RosieQueueService = {}

local RQ = Config.RosieQueue

local TableService: any = nil
local DataService: any = nil
local RemoteGuard: any = nil
local Remotes: any = nil

-- entry = {player: Player?, userId, displayName, joinedAt, boosted, front, frontAt, fake?, fakeLevel?, fails}
local queue: { any } = {}
local calls: { [string]: any } = {} -- barId -> {player, entry, seatsAt, token}
local frontSeq = 0
local durations: { number } = {}
local barSeen: { [string]: any } = {} -- barId -> {running, round, since, who}
local scheduled = false

local function result(ok: boolean, err: string?, data: any?)
	return { ok = ok, err = err, data = data }
end

local function notify(player: Player, kind: string, text: string)
	if Remotes and Remotes.Notify and typeof(player) == "Instance" and player.Parent then
		pcall(function() Remotes.Notify:FireClient(player, kind, text) end)
	end
end

local function bars()
	return (TableService and TableService.GetRosieBars) and TableService.GetRosieBars() or {}
end

function RosieQueueService.HasValidBars(): boolean
	return #bars() > 0
end

local function indexOf(player): number?
	for i, e in queue do
		if e.player == player then return i end
	end
	return nil
end

function RosieQueueService.IsQueued(player): boolean
	return indexOf(player) ~= nil
end

function RosieQueueService.QueueLength(): number
	return #queue
end

local function levelOf(e): number
	if e.fake then return e.fakeLevel or 1 end
	local v = e.player and e.player:GetAttribute("Level")
	return type(v) == "number" and v or 1
end

local function barHuman(tbl)
	for i = 1, Config.Table.MAX_PLAYERS do
		local p = tbl.seats[i]
		if p and not p.isBot and not p.isHostPlayer and not p.left and p.player then return p end
	end
	return nil
end

local function hostOf(tbl)
	for i = 1, Config.Table.MAX_PLAYERS do
		local p = tbl.seats[i]
		if p and p.isHostPlayer and not p.left and p.player then return p end
	end
	return nil
end

-- No match, nobody seated, no call pending (a human Rosie may take over now).
function RosieQueueService.BarIdleForHost(tbl): boolean
	return tbl ~= nil and not tbl.running and tbl.state == "Waiting" and barHuman(tbl) == nil
		and calls[tbl.id] == nil
end

function RosieQueueService.HasCall(barId: string): boolean
	return calls[barId] ~= nil
end

-- Set by BecomeRosieService while a ready buyer waits to become Rosie: the FIRST bar that frees up is theirs,
-- so no bar calls a new challenger meanwhile (running matches / calls are never interrupted).
RosieQueueService.hostArmingBlock = false

local function barFree(tbl): boolean
	return tbl.rosieBar == true and not tbl.running and tbl.state == "Waiting" and barHuman(tbl) == nil
		and calls[tbl.id] == nil and tbl.hostPending == nil and not RosieQueueService.hostArmingBlock
end

local function avgMatchSeconds(): number
	if #durations == 0 then return RQ.DEFAULT_MATCH_SECONDS end
	local s = 0
	for _, d in durations do s += d end
	return s / #durations
end

local function frontCount(exclude): number
	local n = 0
	for _, e in queue do
		if e.front and e ~= exclude then n += 1 end
	end
	return n
end

-- Busy = can't take a seat right now, but keeps the place in line.
local function isBusy(player: Player): boolean
	local tid = player:GetAttribute("TableId")
	if type(tid) == "string" and tid ~= "" then return true end
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	return not (hum and hum.Health > 0 and char.PrimaryPart)
end

------------------------------------------------------------------------ state + broadcast
local function buildBase()
	local entries = {}
	for _, e in queue do
		table.insert(entries, {
			userId = e.userId,
			displayName = e.displayName,
			level = levelOf(e),
			boosted = e.boosted == true,
			front = e.front == true,
		})
	end
	local playing = {}
	local hosts = {}
	local list = bars()
	for _, tbl in list do
		local host = hostOf(tbl)
		local hostName = Config.Solo.OPPONENT_NAME
		if host then
			local dn = host.player.DisplayName
			hosts[tbl.id] = { userId = host.userId, displayName = dn }
			hostName = string.format((Config.HumanRosie and Config.HumanRosie.NAME_FORMAT) or "Rosie (%s)", dn)
		end
		local p = barHuman(tbl)
		if p then
			table.insert(playing, {
				barId = tbl.id,
				userId = p.userId,
				displayName = p.displayName,
				level = (p.player and type(p.player:GetAttribute("Level")) == "number") and p.player:GetAttribute("Level") or 1,
				round = tbl.running and (tbl.round or 0) or 0,
				maxRounds = tbl.maxRounds or (tbl.rules and tbl.rules.rounds) or Config.Round.ROUNDS_PER_MATCH,
				hostName = hostName,
			})
		else
			local c = calls[tbl.id]
			if c and c.player and c.player.Parent then
				-- Called and walking up to the stool: shown as playing, round 0.
				table.insert(playing, {
					barId = tbl.id,
					userId = c.player.UserId,
					displayName = c.player.DisplayName,
					level = levelOf(c.entry),
					round = 0,
					maxRounds = Config.Round.ROUNDS_PER_MATCH,
					hostName = hostName,
				})
			end
		end
	end
	return { entries = entries, playing = playing, bars = #list, hosts = hosts }
end

local function personalise(base, player: Player?)
	local st = table.clone(base)
	local pos = player and indexOf(player) or 0
	local perSpot = avgMatchSeconds() / math.max(1, base.bars)
	st.yourPosition = pos
	st.secondsPerSpot = math.floor(perSpot + 0.5)
	st.estimatedTurnSeconds = math.floor(perSpot * (pos > 0 and pos or (#base.entries + 1)) + 0.5)
	return st
end

function RosieQueueService.GetState(player: Player?)
	return personalise(buildBase(), player)
end

local function broadcast()
	scheduled = false
	if not (Remotes and Remotes.RosieQueueState) then return end
	local base = buildBase()
	for _, plr in Players:GetPlayers() do
		local st = personalise(base, plr)
		pcall(function() Remotes.RosieQueueState:FireClient(plr, st) end)
	end
end

local function markDirty()
	for i, e in queue do
		if e.player and e.player.Parent and e.player:GetAttribute("QueuePos") ~= i then
			e.player:SetAttribute("QueuePos", i)
		end
	end
	local block = #queue > 0
	for _, tbl in bars() do
		if tbl.model and tbl.model:GetAttribute("NoRematch") ~= block then
			tbl.model:SetAttribute("NoRematch", block)
		end
	end
	if not scheduled then
		scheduled = true
		task.delay(RQ.BROADCAST_DEBOUNCE, broadcast)
	end
end

local function clearPos(player)
	if typeof(player) == "Instance" and player.Parent then player:SetAttribute("QueuePos", 0) end
end

------------------------------------------------------------------------ ordering
-- Moves queue[i] up to `spots` places, never above a front-buyer. Returns places moved.
local function applyBoost(i: number): number
	local e = queue[i]
	if not e or e.front then return 0 end
	local spots = (Config.Products.QueueBoost and Config.Products.QueueBoost.spots) or RQ.BOOST_SPOTS
	local target = math.max(frontCount(e) + 1, i - spots)
	if target >= i then return 0 end
	table.remove(queue, i)
	table.insert(queue, target, e)
	e.boosted = true
	return i - target
end

local function canBoost(i: number): boolean
	local e = queue[i]
	return e ~= nil and not e.front and i > frontCount(e) + 1
end

-- Front: right after the earlier front-buyers (purchase order). Returns true if applied.
local function applyFront(i: number): boolean
	local e = queue[i]
	if not e or e.front then return false end
	frontSeq += 1
	e.front = true
	e.frontAt = frontSeq
	local target = frontCount(e) + 1
	table.remove(queue, i)
	table.insert(queue, math.min(target, #queue + 1), e)
	return true
end

-- Re-insert a called entry that could not be seated: back at the head, behind any front-buyers
-- (unless it is a front-buyer itself).
local function requeueHead(e)
	if indexOf(e.player) then return end
	local at = e.front and 1 or (frontCount(nil) + 1)
	table.insert(queue, math.min(at, #queue + 1), e)
end

local function tokens(player)
	local prof = DataService and DataService.GetProfile(player)
	local qt = prof and type(prof.queueTokens) == "table" and prof.queueTokens or {}
	return tonumber(qt.boost) or 0, tonumber(qt.front) or 0
end

local function consumeToken(player, kind: string): boolean
	return DataService.Update(player, function(p)
		local qt = type(p.queueTokens) == "table" and p.queueTokens or nil
		if not qt or (tonumber(qt[kind]) or 0) <= 0 then return false end
		qt[kind] -= 1
	end)
end

-- Spends stored tokens that help right now. Returns {front = bool, moved = n}.
local function applyTokens(player)
	local out = { front = false, moved = 0 }
	if not DataService or not indexOf(player) then return out end
	local _, front = tokens(player)
	local i = indexOf(player)
	-- Front always helps a non-front entry: even at #1 it protects you from later front-buyers.
	if front > 0 and i and not queue[i].front then
		if consumeToken(player, "front") then
			out.front = applyFront(indexOf(player) :: number)
		end
	end
	for _ = 1, 20 do
		i = indexOf(player)
		local boost = tokens(player)
		if not i or boost <= 0 or not canBoost(i) then break end
		if not consumeToken(player, "boost") then break end
		out.moved += applyBoost(indexOf(player) :: number)
	end
	return out
end

local function announce(player, applied)
	local pos = indexOf(player)
	if applied.front then
		notify(player, "Reward", ("You jumped to the front of Rosie's queue! You're #%d."):format(pos or 1))
	elseif applied.moved > 0 then
		notify(player, "Reward", ("Moved up %d place%s in Rosie's queue! You're #%d."):format(
			applied.moved, applied.moved == 1 and "" or "s", pos or 1))
	end
end

function RosieQueueService.OnQueueProductGranted(player: Player, kind: string)
	if not indexOf(player) then
		notify(player, "Reward", kind == "front" and "Front-of-line pass saved! It's used next time you join Rosie's queue."
			or "Queue boost saved! It's used next time you join Rosie's queue.")
		return
	end
	local applied = applyTokens(player)
	if applied.front or applied.moved > 0 then
		announce(player, applied)
	else
		notify(player, "Reward", "You're already as far up as that can take you, so it's saved for your next turn.")
	end
	markDirty()
end

------------------------------------------------------------------------ turns
local pump -- forward

local function callPlayer(tbl, e)
	local player = e.player
	local token = {}
	local seatsAt = workspace:GetServerTimeNow() + RQ.CALL_SECONDS
	calls[tbl.id] = { player = player, entry = e, seatsAt = seatsAt, token = token }
	clearPos(player)
	if Remotes and Remotes.RosieQueueCall then
		pcall(function() Remotes.RosieQueueCall:FireClient(player, tbl.id, seatsAt) end)
	end
	local seat = tbl.model and tbl.model:FindFirstChild("Seat1")
	if seat then
		task.spawn(function()
			pcall(function() player:RequestStreamAroundAsync(seat.Position, RQ.CALL_SECONDS) end)
		end)
	end
	task.delay(RQ.CALL_SECONDS, function()
		local c = calls[tbl.id]
		if not c or c.token ~= token then return end
		local function done()
			if calls[tbl.id] == c then calls[tbl.id] = nil end
			markDirty()
			task.defer(pump)
		end
		if player.Parent ~= Players then
			done()
			return
		end
		local stillFree = not tbl.running and tbl.state == "Waiting" and barHuman(tbl) == nil
		if isBusy(player) or not stillFree then
			requeueHead(e) -- got busy meanwhile (or the bar is somehow taken): keep the head spot
			done()
			return
		end
		local res = TableService.SeatPlayer(player, tbl.id, 1, { bypassLock = true })
		if not res.ok then
			warn(("[RosieQueueService] seating %s at %s failed: %s"):format(player.Name, tbl.id, tostring(res.err)))
			e.fails = (e.fails or 0) + 1
			if e.fails < 3 then
				requeueHead(e)
			else
				notify(player, "Error", "Couldn't seat you at Rosie's bar. Please join the queue again.")
			end
		end
		done()
	end)
	markDirty()
end

pump = function()
	for _, tbl in bars() do
		if barFree(tbl) then
			local i = 1
			while i <= #queue do
				local e = queue[i]
				if e.fake then
					i += 1 -- Studio test entries: always busy
				elseif not e.player or e.player.Parent ~= Players then
					table.remove(queue, i)
					markDirty()
				elseif isBusy(e.player) then
					i += 1
				else
					table.remove(queue, i)
					callPlayer(tbl, e)
					break
				end
			end
		end
	end
end

------------------------------------------------------------------------ join / leave
function RosieQueueService.Join(player: Player)
	if player:GetAttribute("IsHostRosie") == true or player:GetAttribute("HostWaiting") == true
		or (TableService.IsHostPlayer and TableService.IsHostPlayer(player)) then
		return result(false, "YouAreRosie")
	end
	if not RosieQueueService.HasValidBars() then
		local res = TableService.JoinQueue(player, "Solo") -- private SoloBars fallback
		if not res.ok then return res end
		local st = RosieQueueService.GetState(player)
		st.fallback = res.data
		st.queued = false
		return result(true, nil, st)
	end
	local function ok()
		local st = RosieQueueService.GetState(player)
		st.queued = true
		st.position = indexOf(player) or 0
		return result(true, nil, st)
	end
	if indexOf(player) then return ok() end
	for _, c in calls do
		if c.player == player then
			local st = RosieQueueService.GetState(player)
			st.queued, st.position, st.called = true, 0, true
			return result(true, nil, st)
		end
	end
	local tbl, p = TableService.GetTableForPlayer(player)
	if tbl and tbl.rosieBar and p and not p.left then
		return result(false, "AlreadyPlaying")
	end
	if #queue >= RQ.MAX_QUEUE then return result(false, "QueueFull") end
	table.insert(queue, {
		player = player,
		userId = player.UserId,
		displayName = player.DisplayName,
		joinedAt = os.clock(),
		boosted = false,
		front = false,
	})
	local applied = applyTokens(player)
	announce(player, applied)
	markDirty()
	task.defer(pump)
	return ok()
end

function RosieQueueService.Leave(player: Player)
	local i = indexOf(player)
	if i then table.remove(queue, i) end
	for id, c in calls do
		if c.player == player then calls[id] = nil end
	end
	clearPos(player)
	markDirty()
	task.defer(pump)
	return result(true, nil, RosieQueueService.GetState(player))
end

-- Re-broadcast QueueState and hand out turns (Become Rosie state changed).
function RosieQueueService.Refresh()
	markDirty()
	task.defer(pump)
end

local function handleRemote(player: Player, action: any)
	if action == "Join" then
		return RosieQueueService.Join(player)
	elseif action == "Leave" then
		return RosieQueueService.Leave(player)
	elseif action == "Get" then
		return result(true, nil, RosieQueueService.GetState(player))
	end
	return result(false, "BadAction")
end

------------------------------------------------------------------------ Studio test hooks (DevHooks only)
function RosieQueueService._injectFake(userId: number, displayName: string, level: number?)
	table.insert(queue, { fake = true, userId = userId, displayName = displayName, fakeLevel = level or 1,
		joinedAt = os.clock(), boosted = false, front = false })
	markDirty()
	return #queue
end
function RosieQueueService._fakeSkip(userId: number, kind: string)
	for i, e in queue do
		if e.userId == userId then
			if kind == "front" then return applyFront(i) end
			return applyBoost(i)
		end
	end
	return nil
end
function RosieQueueService._clearFakes()
	for i = #queue, 1, -1 do
		if queue[i].fake then table.remove(queue, i) end
	end
	markDirty()
end
function RosieQueueService._snapshot()
	local out = {}
	for i, e in queue do
		out[i] = { userId = e.userId, name = e.displayName, boosted = e.boosted, front = e.front, fake = e.fake == true }
	end
	local c = {}
	for id, call in calls do c[id] = call.player and call.player.UserId end
	return { queue = out, calls = c, avg = avgMatchSeconds(), durations = table.clone(durations) }
end

------------------------------------------------------------------------ lifecycle
function RosieQueueService.Init()
	TableService = require(script.Parent:WaitForChild("TableService"))
	DataService = require(script.Parent:WaitForChild("DataService"))
	RemoteGuard = require(script.Parent:WaitForChild("RemoteGuard"))
	local ok, r = pcall(require, Shared:WaitForChild("Remotes"))
	Remotes = ok and r or nil
end

function RosieQueueService.Start()
	if Remotes and Remotes.RosieQueue then
		RemoteGuard.ConnectFunction(Remotes.RosieQueue, "RosieQueue", handleRemote)
	end
	TableService.SetRematchBlocker(function(tbl)
		return tbl.rosieBar == true and (#queue > 0 or tbl.hostPending ~= nil or RosieQueueService.hostArmingBlock)
	end)
	Players.PlayerRemoving:Connect(function(player)
		local i = indexOf(player)
		if i then table.remove(queue, i) end
		for id, c in calls do
			if c.player == player then calls[id] = nil end
		end
		markDirty()
	end)
	local function hello(player)
		player:SetAttribute("QueuePos", 0)
		task.delay(3, function()
			if player.Parent and Remotes and Remotes.RosieQueueState then
				pcall(function() Remotes.RosieQueueState:FireClient(player, RosieQueueService.GetState(player)) end)
			end
		end)
	end
	Players.PlayerAdded:Connect(hello)
	for _, p in Players:GetPlayers() do hello(p) end
	-- Watch the bars (match start/end, round changes) and hand turns over.
	task.spawn(function()
		while true do
			local ok, err = pcall(function()
				local changed = false
				for _, tbl in bars() do
					local seen = barSeen[tbl.id]
					local running = tbl.running == true
					local round = tbl.round or 0
					local human = barHuman(tbl)
					local host = hostOf(tbl)
					local who = (human and human.userId or 0) + (host and host.userId or 0) * 1e-3
					if not seen then
						barSeen[tbl.id] = { running = running, round = round, since = os.clock(), who = who }
						changed = true
					elseif seen.running ~= running or seen.round ~= round or seen.who ~= who then
						if seen.running and not running then
							local d = os.clock() - seen.since
							if d > 20 then
								table.insert(durations, d)
								if #durations > 10 then table.remove(durations, 1) end
							end
						end
						if running and not seen.running then seen.since = os.clock() end
						seen.running, seen.round, seen.who = running, round, who
						changed = true
					end
				end
				if changed then markDirty() end
				pump()
			end)
			if not ok then warn("[RosieQueueService] loop error: " .. tostring(err)) end
			task.wait(0.5)
		end
	end)
end

return RosieQueueService
