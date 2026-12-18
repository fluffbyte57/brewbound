-- BecomeRosieService (owner: Agent S). "Become Rosie" developer product (Config.Products.BecomeRosie, 499 R$):
-- the buyer's character is replaced by an R6 Rosie body standing behind one of Rosie's lobby bars and they play
-- against the bar's queue as Rosie (a real participant in Seat2, p.isHostPlayer). ONE human Rosie per server.
--
-- Purchase: MonetizationService.ProcessReceipt adds profile.rosiePending += 1 (same transaction as the receipt id)
--   and then calls BecomeRosieService.OnPurchase(player). A purchase prompted in THIS session activates right away
--   (or as soon as the buyer is back in the lobby with a live character); a token found otherwise (receipt
--   redelivered on a later join, "saved for later") is used from the Shop: BecomeRosie("Activate").
--   The token is consumed only at morph time (DataService.Update, atomic); a failed morph refunds it.
-- States: holder = nil | {state "Arming" (waiting for the bar's current call/match to end; tbl.hostPending)
--   | "Active"}. Every transition runs through one serial job queue (two buyers seconds apart never interleave).
--   Latest buyer wins: an Active Rosie is displaced (token spent), an Arming one is cancelled (token kept).
-- Resets (all idempotent): stop (button, confirm required), left, displaced, afk (Config.HumanRosie.
--   AFK_TIMEOUT_STREAK timed-out picks), idle (IDLE_RESET_SECONDS with an empty queue: token refunded), died
--   (> REMORPH_MAX respawns), failed (refunded), timeout (arming > ARM_WAIT_MAX: token kept). Mid-match the
--   participant turns into NPC Rosie in place (TableService.RemoveHostPlayer + RoundStateMachine.BotTakeover); the
--   player gets their own avatar back with Player:LoadCharacterAsync (lobby spawn).
-- Announcement: RosieAnnounce:FireAllClients({userId, displayName}) on this server at morph time, plus
--   MessagingService topic Config.HumanRosie.ANNOUNCE_TOPIC to every other server (best effort, throttled).
-- Remotes: BecomeRosie (RF) "Get" | "Prompt" | "Activate" | "Stop"(confirm) -> Result{data = {isRosie, state
--   "Idle"|"Waiting"|"Active", barId?, pending, waitSeconds?}}; RosieStatus (to that player); RosieAnnounce.
-- Attributes: Player IsHostRosie, HostWaiting, RosiePending; bar model HostUserId / HostName; Workspace
--   HumanRosieUserId (0 = none).
-- PUBLIC API: OnPurchase(player), GetState(player), IsRosie(player), _dev(cmd, ...) (Studio, DevHooks "BR").
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")
local MessagingService = game:GetService("MessagingService")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local HR = Config.HumanRosie

local BecomeRosieService = {}

local TableService: any = nil
local RoundStateMachine: any = nil
local NpcHost: any = nil
local DataService: any = nil
local RosieQueueService: any = nil
local MonetizationService: any = nil
local RemoteGuard: any = nil
local Remotes: any = nil

local PROMPT_VALID_SECONDS = 900 -- a receipt this long after our Prompt still counts as "bought just now"

local holder: any = nil
local lobbyWait: { [Player]: boolean } = {} -- bought while busy: activate when back in the lobby
local promptedAt: { [Player]: number } = {}
local remorphs: { [Player]: number } = {}
local restoring: { [Player]: boolean } = {}
local shuttingDown = false
local warned: { [string]: boolean } = {}

local function warnOnce(key: string, msg: string)
	if warned[key] then return end
	warned[key] = true
	warn("[BecomeRosieService] " .. msg)
end

local function result(ok: boolean, err: string?, data: any?)
	return { ok = ok, err = err, data = data }
end

------------------------------------------------------------------------ serial job queue
local jobs = {}
local working = false
local function runJobs()
	working = true
	while #jobs > 0 do
		local job = table.remove(jobs, 1)
		local ok, a, b = pcall(job.fn, table.unpack(job.args, 1, job.args.n))
		if not ok then warn("[BecomeRosieService] job error: " .. tostring(a)) end
		job.ok, job.a, job.b = ok, a, b
		job.done = true
	end
	working = false
end

local function enqueue(fn, ...)
	local job = { fn = fn, args = table.pack(...), done = false }
	table.insert(jobs, job)
	if not working then task.spawn(runJobs) end
	return job
end

-- Enqueue and wait for the result (never call from inside a job).
local function serial(fn, ...)
	local job = enqueue(fn, ...)
	local t0 = os.clock()
	while not job.done and os.clock() - t0 < 30 do task.wait() end
	if not job.done then return false, "Busy" end
	if not job.ok then return false, "Internal" end
	return job.a, job.b
end

------------------------------------------------------------------------ helpers
local function notify(player: Player?, kind: string, text: string)
	if Remotes and Remotes.Notify and typeof(player) == "Instance" and player.Parent then
		pcall(function() Remotes.Notify:FireClient(player, kind, text) end)
	end
end

local function sendStatus(player: Player?, st)
	if Remotes and Remotes.RosieStatus and typeof(player) == "Instance" and player.Parent then
		pcall(function() Remotes.RosieStatus:FireClient(player, st) end)
	end
end

local function pendingOf(player: Player): number
	local prof = DataService and DataService.GetProfile(player)
	return prof and math.max(0, math.floor(tonumber(prof.rosiePending) or 0)) or 0
end

local function refreshPendingAttr(player: Player)
	if typeof(player) == "Instance" and player.Parent then
		local n = pendingOf(player)
		if player:GetAttribute("RosiePending") ~= n then player:SetAttribute("RosiePending", n) end
	end
end

-- Display names are platform-moderated; we only strip control characters and cap the length (UTF-8 safe).
local function cleanName(s: any): string?
	if type(s) ~= "string" or #s > 400 or utf8.len(s) == nil then return nil end
	s = string.gsub(s, "%c", "")
	local out, n = {}, 0
	for _, code in utf8.codes(s) do
		n += 1
		if n > (HR.NAME_MAX or 40) then break end
		table.insert(out, utf8.char(code))
	end
	local r = table.concat(out)
	return r ~= "" and r or nil
end

local function hostName(name: string): string
	return string.format(HR.NAME_FORMAT or "Rosie (%s)", name)
end

local function bars()
	return (TableService and TableService.GetRosieBars) and TableService.GetRosieBars() or {}
end

local function aliveChar(player: Player): boolean
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	return hum ~= nil and hum.Health > 0 and char:FindFirstChild("HumanoidRootPart") ~= nil
end

local function inLobby(player: Player): boolean
	local tid = player:GetAttribute("TableId")
	return tid == nil or tid == ""
end

local function isMine(h, player): boolean
	return h ~= nil and not h.fake and h.player == player
end

-- (ok, err) for starting an activation now.
local function eligible(player: Player): (boolean, string?)
	if not HR.ENABLED then return false, "Disabled" end
	if #bars() == 0 then return false, "NoBars" end
	if player.Parent ~= Players then return false, "Left" end
	if not inLobby(player) then return false, "InMatch" end
	if restoring[player] or not aliveChar(player) then return false, "NotReady" end
	if not (DataService and DataService.GetProfile(player)) then return false, "NotLoaded" end
	return true, nil
end

local function setBarAttrs(tbl, userId: number, name: string)
	if tbl and tbl.model then
		tbl.model:SetAttribute("HostUserId", userId)
		tbl.model:SetAttribute("HostName", name)
	end
	workspace:SetAttribute("HumanRosieUserId", userId)
end

local function chooseBar()
	local list = bars()
	if #list == 0 then return nil end
	local pref = list[1]
	for _, t in list do
		if t.id == HR.PREFERRED_BAR then pref = t end
	end
	if RosieQueueService.BarIdleForHost(pref) then return pref end
	for _, t in list do
		if t ~= pref and RosieQueueService.BarIdleForHost(t) then return t end
	end
	return pref
end

-- Rough seconds until the bar is free (current match + GameOver).
local function waitEstimate(tbl): number
	if RosieQueueService.BarIdleForHost(tbl) then return 0 end
	local R = Config.Round
	local perRound = R.REVEAL_TIME + R.PICK_TIME + 2 * ((Config.Solo and Config.Solo.DRINK_TIME) or R.DRINK_TIME_PER_PLAYER)
		+ R.SETTLE_TIME
	local maxR = tbl.maxRounds or (tbl.rules and tbl.rules.rounds) or R.ROUNDS_PER_MATCH
	local left = tbl.running and math.max(0, maxR - (tbl.round or 0)) + 1 or maxR
	return math.floor(left * perRound + math.max(R.GAMEOVER_TIME, R.REMATCH_VOTE_TIME) + R.INTRO_TIME + 0.5)
end

local function stateFor(player: Player)
	local h = holder
	local mine = isMine(h, player)
	return {
		isRosie = mine and h.state == "Active" or false,
		state = mine and (h.state == "Active" and "Active" or "Waiting") or "Idle",
		barId = mine and h.bar.id or nil,
		pending = pendingOf(player),
		waitSeconds = (mine and h.state == "Arming") and waitEstimate(h.bar) or nil,
	}
end

------------------------------------------------------------------------ tokens
local function consumeToken(player: Player): boolean
	local ok = DataService.Update(player, function(p)
		local n = math.max(0, math.floor(tonumber(p.rosiePending) or 0))
		if n < 1 then return false end
		p.rosiePending = n - 1
	end)
	if ok then task.spawn(DataService.SaveNow, player) end
	refreshPendingAttr(player)
	return ok
end

local function refundToken(player: Player): boolean
	local ok = DataService.Update(player, function(p)
		p.rosiePending = math.max(0, math.floor(tonumber(p.rosiePending) or 0)) + 1
	end)
	if ok then
		task.spawn(DataService.SaveNow, player)
	else
		warn(("[BecomeRosieService] could not refund a Become Rosie token to %d"):format(player.UserId))
	end
	refreshPendingAttr(player)
	return ok
end

------------------------------------------------------------------------ announcement
local nextPublishSlot = 0

local function publish(payload)
	for attempt = 1, 3 do
		local ok, err = pcall(function()
			MessagingService:PublishAsync(HR.ANNOUNCE_TOPIC, payload)
		end)
		if ok then return end
		if attempt == 3 then
			warnOnce("publish", "MessagingService publish failed (other servers won't see this announcement): " .. tostring(err))
			return
		end
		task.wait(2 ^ (attempt - 1)) -- 1 s, 2 s
	end
end

local function announce(userId: number, name: string)
	local clean = cleanName(name) or "Someone"
	if Remotes and Remotes.RosieAnnounce then
		pcall(function() Remotes.RosieAnnounce:FireAllClients({ userId = userId, displayName = clean }) end)
	end
	local payload = { v = 1, u = userId, n = clean, j = game.JobId, t = os.time() }
	local now = os.clock()
	local slot = math.max(now, nextPublishSlot)
	nextPublishSlot = slot + (HR.ANNOUNCE_MIN_INTERVAL or 5)
	task.delay(slot - now, publish, payload)
end

local function onRemoteAnnounce(message)
	local d = type(message) == "table" and message.Data or nil
	if type(d) ~= "table" or d.v ~= 1 then return end
	if type(d.j) ~= "string" or d.j == game.JobId then return end -- our own echo (local banner already shown)
	if type(d.u) ~= "number" or d.u ~= d.u or d.u % 1 ~= 0 or d.u <= 0 or d.u > 2 ^ 53 then return end
	if type(d.t) ~= "number" or math.abs(os.time() - d.t) > (HR.ANNOUNCE_MAX_AGE or 300) then return end
	if type(d.n) ~= "string" or #d.n > 200 then return end
	local name = cleanName(d.n)
	if not name then return end
	if Remotes and Remotes.RosieAnnounce then
		pcall(function() Remotes.RosieAnnounce:FireAllClients({ userId = d.u, displayName = name }) end)
	end
end

local function subscribe()
	for attempt = 1, 6 do
		if shuttingDown then return end
		local ok, err = pcall(function()
			MessagingService:SubscribeAsync(HR.ANNOUNCE_TOPIC, function(message)
				local okM, errM = pcall(onRemoteAnnounce, message)
				if not okM then warnOnce("announceHandler", "announce handler: " .. tostring(errM)) end
			end)
		end)
		if ok then return end
		warnOnce("subscribe", "MessagingService subscribe failed (retrying): " .. tostring(err))
		task.wait(math.min(60, 5 * 2 ^ (attempt - 1)))
	end
end

------------------------------------------------------------------------ body
local function buildBody(player: Player, tbl): (Model?, string?)
	local template = ServerStorage:FindFirstChild("HostNPC")
	if not template or not tbl.model then return nil, "NoTemplate" end
	local body = template:Clone() :: Model
	NpcHost.PrepareBarBody(body, tbl.model)
	local hum = body:FindFirstChildOfClass("Humanoid")
	local root = body:FindFirstChild("HumanoidRootPart")
	if not hum or not root then
		body:Destroy()
		return nil, "BadTemplate"
	end
	body.Name = player.Name
	body.PrimaryPart = root :: BasePart
	hum.DisplayName = hostName(cleanName(player.DisplayName) or player.Name)
	hum.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.Viewer
	hum.NameDisplayDistance = 60
	hum.BreakJointsOnDeath = false
	body:SetAttribute("HumanRosie", true)
	body:SetAttribute("UserId", player.UserId)
	return body, nil
end

local enqueueRemorph -- forward

-- Health reaching 0 (the Dead state is disabled on the body, so Died may never fire and the engine does not
-- respawn this manual character): build a fresh Rosie body. CharacterAdded covers engine respawns.
local function watchBody(h, body: Model)
	local hum = body:FindFirstChildOfClass("Humanoid")
	if not hum then return end
	local conn
	conn = hum.HealthChanged:Connect(function(hp)
		if hp > 0 then return end
		conn:Disconnect()
		task.delay(1, function()
			if holder == h and h.body == body and h.player.Parent then
				enqueueRemorph(h)
			end
		end)
	end)
	body.Destroying:Once(function()
		if conn.Connected then conn:Disconnect() end
	end)
end

-- Makes `body` the player's character and the bar's Rosie. Yields (streaming). Returns false if the player left.
local function applyBody(h, body: Model): boolean
	local player = h.player
	local prevBody = h.body
	body.Parent = workspace
	pcall(function() player:RequestStreamAroundAsync(body:GetPivot().Position, 5) end)
	if player.Parent ~= Players or holder ~= h then
		body:Destroy()
		return false
	end
	h.applying = true
	h.body = body
	local old = player.Character
	pcall(function()
		local oh = old and old:FindFirstChildOfClass("Humanoid")
		if oh then oh:UnequipTools() end
	end)
	player.Character = body
	if old and old ~= body then old:Destroy() end
	NpcHost.SetHostBody(h.bar, body)
	if prevBody and prevBody ~= body and prevBody.Parent then prevBody:Destroy() end
	if h.p and h.p.knockedOut and h.bar.running then pcall(NpcHost.HostKnockout, h.bar) end
	watchBody(h, body)
	task.delay(1, function()
		if h.body == body then h.applying = false end
	end)
	return true
end

local hasLoadAsync: boolean? = nil
local function loadCharacter(player: Player)
	if hasLoadAsync == nil then
		hasLoadAsync = pcall(function() return (player :: any).LoadCharacterAsync end)
	end
	if hasLoadAsync then
		(player :: any):LoadCharacterAsync()
	else
		player:LoadCharacter()
	end
end

-- Gives the player their own avatar back (lobby spawn). Async; never blocks the job queue.
local function restorePlayer(player: Player, prevBody: Model?)
	if shuttingDown then return end
	restoring[player] = true
	task.spawn(function()
		local ok, err = false, nil
		for attempt = 1, 2 do
			if player.Parent ~= Players then break end
			ok, err = pcall(loadCharacter, player)
			if ok then break end
			task.wait(1)
		end
		if not ok and player.Parent == Players then
			warn("[BecomeRosieService] LoadCharacterAsync failed: " .. tostring(err))
			pcall(function()
				if player.Character == prevBody then player.Character = nil end
			end)
			task.delay(3, function()
				if player.Parent == Players and player.Character == nil then
					pcall(loadCharacter, player)
				end
			end)
		end
		if prevBody and prevBody.Parent then prevBody:Destroy() end
		restoring[player] = nil
	end)
end

------------------------------------------------------------------------ transitions (run inside the job queue)
local RESET_TEXT = {
	stop = "You're no longer Rosie. Thanks for running the bar!",
	displaced = "Someone else just became Rosie! Thanks for running the bar.",
	afk = "You were away for 3 picks, so Rosie went back to her usual self.",
	idle = "No challengers came for a while, so your Become Rosie was refunded.",
	died = "Your Rosie body kept resetting, so Rosie went back to her usual self.",
	failed = "Couldn't make you Rosie. Your Become Rosie is saved - try again from the Shop.",
	timeout = "Rosie's bar stayed busy too long. Your Become Rosie is saved - try again from the Shop.",
	cancelled = "Your Become Rosie is saved for later.",
}

local function doReset(h, reason: string)
	if not h or h.resetting then return end
	h.resetting = true
	if holder == h then holder = nil end
	local tbl = h.bar
	local player: Player? = h.player
	if h.fake then
		local npc = tbl and tbl.model and tbl.model:FindFirstChild("Host")
		local hum = npc and npc:FindFirstChildOfClass("Humanoid")
		if hum then
			hum.DisplayName = ""
			hum.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
		end
	elseif h.state == "Arming" then
		-- Token was never consumed: nothing to refund.
		if player and player.Parent then player:SetAttribute("HostWaiting", false) end
		if player and player.Parent and reason ~= "left" and reason ~= "failed" then
			local text = reason == "displaced" and "Someone else became Rosie first. Your Become Rosie is saved for later."
				or (reason == "timeout" and RESET_TEXT.timeout) or RESET_TEXT.cancelled
			notify(player, "Info", text)
		end
	else
		local p, t, converted = nil, nil, false
		if player then
			p, t, converted = TableService.RemoveHostPlayer(player, h.p)
		end
		if converted and p and t then pcall(RoundStateMachine.BotTakeover, t, p) end
		local prevBody = h.body
		h.body = nil
		local okB, errB = pcall(NpcHost.SetHostBody, tbl, nil)
		if not okB then warn("[BecomeRosieService] SetHostBody(nil): " .. tostring(errB)) end
		if converted and p and p.knockedOut then pcall(NpcHost.HostKnockout, tbl) end
		if player and player.Parent == Players then
			player:SetAttribute("IsHostRosie", false)
			player:SetAttribute("HostWaiting", false)
			if reason == "idle" then refundToken(player) end
			restorePlayer(player, prevBody)
			if RESET_TEXT[reason] then notify(player, reason == "stop" and "Info" or "Error", RESET_TEXT[reason]) end
		elseif prevBody and prevBody.Parent then
			prevBody:Destroy()
		end
	end
	if tbl then
		if player and tbl.hostPending == player then tbl.hostPending = nil end
		setBarAttrs(tbl, 0, "")
	end
	if RosieQueueService and not (holder and holder.state == "Arming") then
		RosieQueueService.hostArmingBlock = false
	end
	if player then sendStatus(player, { state = "Idle", reason = reason }) end
	if RosieQueueService then RosieQueueService.Refresh() end
end

local function resetPlayer(player: Player, reason: string)
	local h = holder
	if isMine(h, player) then doReset(h, reason) end
end

local function doMorph(h)
	h.morphQueued = false
	if holder ~= h or h.state ~= "Arming" then return end
	local player = h.player
	if player.Parent ~= Players then
		doReset(h, "left")
		return
	end
	if restoring[player] or not aliveChar(player) or not inLobby(player) then return end -- keep waiting
	if not RosieQueueService.BarIdleForHost(h.bar) then return end
	if not consumeToken(player) then
		doReset(h, "failed")
		return
	end
	local body, err = buildBody(player, h.bar)
	if not body then
		warn("[BecomeRosieService] buildBody failed: " .. tostring(err))
		refundToken(player)
		doReset(h, "failed")
		return
	end
	h.state = "Active"
	h.since = os.time()
	h.lastActivity = os.clock()
	player:SetAttribute("IsHostRosie", true)
	local ok, perr = pcall(function()
		if not applyBody(h, body) then error("Left") end
		local p, ierr = TableService.InstallHostPlayer(h.bar, player)
		if not p then error("InstallHostPlayer: " .. tostring(ierr)) end
		h.p = p
	end)
	if not ok then
		if player.Parent == Players then
			warn("[BecomeRosieService] morph failed: " .. tostring(perr))
			refundToken(player)
			doReset(h, "failed")
		else
			doReset(h, "left")
		end
		return
	end
	h.bar.hostPending = nil
	RosieQueueService.hostArmingBlock = false
	player:SetAttribute("HostWaiting", false)
	remorphs[player] = 0
	setBarAttrs(h.bar, player.UserId, hostName(h.name))
	sendStatus(player, { state = "Active", barId = h.bar.id })
	notify(player, "Reward", "You are Rosie! Challengers from the queue will take you on at the bar.")
	announce(player.UserId, h.name)
	RosieQueueService.Refresh()
end

local function doActivate(player: Player): (boolean, string?)
	local ok, err = eligible(player)
	if not ok then return false, err end
	if pendingOf(player) < 1 then return false, "NoToken" end
	local h = holder
	if isMine(h, player) then return true, nil end
	lobbyWait[player] = nil
	if h then doReset(h, "displaced") end -- latest buyer wins
	pcall(RosieQueueService.Leave, player)
	local tbl = chooseBar()
	if not tbl then return false, "NoBars" end
	h = {
		player = player,
		userId = player.UserId,
		name = cleanName(player.DisplayName) or player.Name,
		bar = tbl,
		state = "Arming",
		armedAt = os.clock(),
		lastActivity = os.clock(),
	}
	holder = h
	tbl.hostPending = player
	player:SetAttribute("HostWaiting", true)
	RosieQueueService.Refresh()
	if RosieQueueService.BarIdleForHost(tbl) then
		doMorph(h)
	else
		local w = waitEstimate(tbl)
		sendStatus(player, { state = "Waiting", barId = tbl.id, waitSeconds = w })
		notify(player, "Info", ("Rosie is finishing a match. You'll take over the bar in about %d s."):format(w))
	end
	return true, nil
end

-- Activation for a purchase made this session: now, or as soon as the buyer is back in the lobby.
local function activateOrWait(player: Player)
	if player.Parent ~= Players then return end
	local ok, err = doActivate(player)
	if ok then return end
	if err == "InMatch" or err == "NotReady" or err == "NotLoaded" then
		lobbyWait[player] = true
		notify(player, "Reward", "Become Rosie bought! You'll become Rosie as soon as you're back in the lobby.")
	elseif err == "NoBars" then
		notify(player, "Info", "Rosie's bar isn't open right now. Your Become Rosie is saved for later.")
	else
		notify(player, "Info", "Your Become Rosie is saved. Use it from the Shop.")
	end
end

local function doRemorph(h)
	h.remorphQueued = false
	if holder ~= h or h.state ~= "Active" or h.fake then return end
	local player = h.player
	if player.Parent ~= Players then
		doReset(h, "left")
		return
	end
	local cur = player.Character
	if cur == h.body and h.body and h.body.Parent then
		local hum = h.body:FindFirstChildOfClass("Humanoid")
		if hum and hum.Health > 0 then return end -- body is fine
	end
	remorphs[player] = (remorphs[player] or 0) + 1
	if remorphs[player] > (HR.REMORPH_MAX or 3) then
		doReset(h, "died")
		return
	end
	local body = buildBody(player, h.bar)
	if not body then
		doReset(h, "died")
		return
	end
	if not applyBody(h, body) then
		if holder == h then doReset(h, "left") end
	end
end

enqueueRemorph = function(h)
	if h.remorphQueued then return end
	h.remorphQueued = true
	enqueue(doRemorph, h)
end

-- Periodic checks (one queued at a time).
local tickQueued = false
local function tick()
	tickQueued = false
	if shuttingDown then return end
	local h = holder
	if h and not h.fake then
		if h.player.Parent ~= Players then
			doReset(h, "left")
		elseif h.state == "Arming" then
			if os.clock() - h.armedAt > (HR.ARM_WAIT_MAX or 420) then
				doReset(h, "timeout")
			else
				-- Take whichever bar frees up first (never interrupting a running call / match).
				local target = RosieQueueService.BarIdleForHost(h.bar) and h.bar or nil
				if not target then
					for _, t in bars() do
						if t ~= h.bar and t.hostPending == nil and RosieQueueService.BarIdleForHost(t) then
							target = t
							break
						end
					end
				end
				if target and target ~= h.bar then
					if h.bar.hostPending == h.player then h.bar.hostPending = nil end
					h.bar = target
					target.hostPending = h.player
					sendStatus(h.player, { state = "Waiting", barId = target.id, waitSeconds = 0 })
				end
				if target then doMorph(h) end
			end
		elseif h.state == "Active" then
			local tbl = h.bar
			if tbl.running or RosieQueueService.QueueLength() > 0 or RosieQueueService.HasCall(tbl.id)
				or not RosieQueueService.BarIdleForHost(tbl) then
				h.lastActivity = os.clock()
			elseif os.clock() - h.lastActivity > (HR.IDLE_RESET_SECONDS or 900) then
				doReset(h, "idle")
			end
		end
	end
	-- While a ready buyer waits, no bar calls new challengers (the first bar to free up is the buyer's).
	local hb = holder
	local block = hb ~= nil and not hb.fake and hb.state == "Arming" and hb.player.Parent == Players
		and not restoring[hb.player] and aliveChar(hb.player) and inLobby(hb.player)
	if RosieQueueService.hostArmingBlock ~= block then
		RosieQueueService.hostArmingBlock = block
		RosieQueueService.Refresh()
	end
	for player in table.clone(lobbyWait) do
		if player.Parent ~= Players or pendingOf(player) < 1 or isMine(holder, player) then
			lobbyWait[player] = nil
		elseif eligible(player) then
			lobbyWait[player] = nil
			activateOrWait(player)
		end
	end
end

------------------------------------------------------------------------ public
function BecomeRosieService.OnPurchase(player: Player)
	if typeof(player) ~= "Instance" or player.Parent ~= Players then return end
	refreshPendingAttr(player)
	if isMine(holder, player) then
		notify(player, "Reward", "Become Rosie saved for later! You're already Rosie.")
		return
	end
	local t = promptedAt[player]
	if not t or os.clock() - t > PROMPT_VALID_SECONDS then
		-- Not bought from a prompt in this session (e.g. redelivered on join): never auto-applied.
		notify(player, "Reward", "Your Become Rosie is ready! Open the Shop and press Use now.")
		return
	end
	promptedAt[player] = nil
	enqueue(activateOrWait, player)
end

function BecomeRosieService.GetState(player: Player)
	return stateFor(player)
end

function BecomeRosieService.IsRosie(player: Player): boolean
	return isMine(holder, player) and holder.state == "Active"
end

local function handleRemote(player: Player, action: any, confirm: any)
	if action == "Get" then
		return result(true, nil, stateFor(player))
	elseif action == "Prompt" then
		if not HR.ENABLED or #bars() == 0 then return result(false, "NoBars", stateFor(player)) end
		local h = holder
		if isMine(h, player) then
			return result(false, h.state == "Active" and "AlreadyRosie" or "AlreadyWaiting", stateFor(player))
		end
		local ok, err = eligible(player)
		if not ok then return result(false, err, stateFor(player)) end
		if pendingOf(player) >= 1 then
			-- Already owns an unused Become Rosie: use it instead of charging again.
			local okA, errA = serial(doActivate, player)
			return result(okA == true, okA ~= true and (errA or "Failed") or nil, stateFor(player))
		end
		promptedAt[player] = os.clock()
		local prompted = MonetizationService.PromptProduct(player, "BecomeRosie")
		local st = stateFor(player)
		st.prompted = prompted
		return result(prompted, (not prompted) and "PromptFailed" or nil, st)
	elseif action == "Activate" then
		local h = holder
		if isMine(h, player) then return result(true, nil, stateFor(player)) end
		local ok, err = eligible(player)
		if not ok then return result(false, err, stateFor(player)) end
		if pendingOf(player) < 1 then return result(false, "NoToken", stateFor(player)) end
		local okA, errA = serial(doActivate, player)
		return result(okA == true, okA ~= true and (errA or "Failed") or nil, stateFor(player))
	elseif action == "Stop" then
		if confirm ~= true then return result(false, "NeedConfirm", stateFor(player)) end
		if not isMine(holder, player) then return result(false, "NotRosie", stateFor(player)) end
		serial(resetPlayer, player, "stop")
		return result(true, nil, stateFor(player))
	end
	return result(false, "BadAction")
end

------------------------------------------------------------------------ Studio test hooks (DevHooks "BR")
local function doFakeBuyer(fakeUserId: number, name: string)
	local h = holder
	local tbl = h and h.bar or nil
	if h then doReset(h, "displaced") end
	tbl = tbl or chooseBar()
	if not tbl then return false, "NoBars" end
	local clean = cleanName(name) or "Tester"
	local npc = tbl.model and tbl.model:FindFirstChild("Host")
	local hum = npc and npc:FindFirstChildOfClass("Humanoid")
	if hum then
		hum.DisplayName = hostName(clean)
		hum.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.Viewer
	end
	holder = { fake = true, userId = fakeUserId, name = clean, bar = tbl, state = "Active", since = os.time(),
		lastActivity = os.clock() }
	setBarAttrs(tbl, fakeUserId, hostName(clean))
	announce(fakeUserId, clean)
	RosieQueueService.Refresh()
	return true, nil
end

function BecomeRosieService._markPrompted(player: Player)
	promptedAt[player] = os.clock()
end

function BecomeRosieService._dev(cmd: string, a: any, b: any)
	local function plr(userId)
		return type(userId) == "number" and Players:GetPlayerByUserId(userId) or nil
	end
	if cmd == "State" then
		local h = holder
		local barsOut = {}
		for _, t in bars() do
			barsOut[t.id] = { running = t.running, state = t.state, round = t.round,
				hostPending = t.hostPending and t.hostPending.UserId or nil,
				hostUserId = t.model and t.model:GetAttribute("HostUserId"),
				seat2 = t.seats[2] and { userId = t.seats[2].userId, isBot = t.seats[2].isBot,
					isHostPlayer = t.seats[2].isHostPlayer, gauge = t.seats[2].gauge, knockedOut = t.seats[2].knockedOut } or nil,
				seat1 = t.seats[1] and { userId = t.seats[1].userId, name = t.seats[1].displayName } or nil,
				hostModel = (t.hostBody and t.hostBody:GetFullName()) or (t.model and t.model:FindFirstChild("Host")
					and "NPC" or "none") }
		end
		local pend = {}
		for _, p in Players:GetPlayers() do pend[tostring(p.UserId)] = pendingOf(p) end
		return {
			holder = h and { userId = h.userId, name = h.name, state = h.state, bar = h.bar.id, fake = h.fake == true,
				since = h.since, body = h.body and h.body:GetFullName() or nil,
				idleFor = math.floor(os.clock() - (h.lastActivity or os.clock())) } or nil,
			bars = barsOut,
			pending = pend,
			jobs = #jobs,
		}
	elseif cmd == "Activate" then
		local p = plr(a)
		if not p then return false, "NoPlayer" end
		return serial(doActivate, p)
	elseif cmd == "Stop" then
		local p = plr(a)
		if not p then return false, "NoPlayer" end
		return handleRemote(p, "Stop", true)
	elseif cmd == "SimLeave" then
		local p = plr(a)
		if not p then return false, "NoPlayer" end
		return serial(resetPlayer, p, "left")
	elseif cmd == "KillBody" then
		local h = holder
		if not (h and h.body) then return false, "NoBody" end
		local hum = h.body:FindFirstChildOfClass("Humanoid")
		if hum then hum.Health = 0 end
		return true
	elseif cmd == "OtherBuyer" then
		return serial(doFakeBuyer, tonumber(a) or -99, tostring(b or "Tester"))
	elseif cmd == "Announce" then
		announce(1, tostring(a or "Tester"))
		return true
	elseif cmd == "Afk" then -- same path RoundStateMachine uses after AFK_TIMEOUT_STREAK timeouts
		local p = plr(a)
		if not p then return false, "NoPlayer" end
		return serial(resetPlayer, p, "afk")
	elseif cmd == "Idle" then -- pretend the bar has been idle for IDLE_RESET_SECONDS
		local h = holder
		if not h then return false, "NoHolder" end
		h.lastActivity = os.clock() - (HR.IDLE_RESET_SECONDS or 900) - 1
		return true
	end
	return nil
end

------------------------------------------------------------------------ lifecycle
function BecomeRosieService.Init()
	local server = script.Parent
	TableService = require(server:WaitForChild("TableService"))
	RoundStateMachine = require(server:WaitForChild("RoundStateMachine"))
	NpcHost = require(server:WaitForChild("NpcHost"))
	DataService = require(server:WaitForChild("DataService"))
	RosieQueueService = require(server:WaitForChild("RosieQueueService"))
	MonetizationService = require(server:WaitForChild("MonetizationService"))
	RemoteGuard = require(server:WaitForChild("RemoteGuard"))
	local ok, r = pcall(require, Shared:WaitForChild("Remotes"))
	Remotes = ok and r or nil
end

function BecomeRosieService.Start()
	workspace:SetAttribute("HumanRosieUserId", 0)
	if Remotes and Remotes.BecomeRosie then
		RemoteGuard.ConnectFunction(Remotes.BecomeRosie, "BecomeRosie", handleRemote)
	end
	TableService.SetHostHandler(function(player, reason)
		enqueue(resetPlayer, player, reason or "left")
	end)
	RoundStateMachine.SetHostAfkHandler(function(player)
		enqueue(resetPlayer, player, "afk")
	end)

	local function hello(player: Player)
		player:SetAttribute("IsHostRosie", false)
		player:SetAttribute("HostWaiting", false)
		refreshPendingAttr(player)
		player.CharacterAdded:Connect(function(char)
			local h = holder
			if not isMine(h, player) or h.state ~= "Active" then return end
			if char == h.body then return end
			enqueueRemorph(h) -- respawned / reset while Rosie: put the Rosie body back (max REMORPH_MAX)
		end)
	end
	Players.PlayerAdded:Connect(hello)
	for _, p in Players:GetPlayers() do task.spawn(hello, p) end
	Players.PlayerRemoving:Connect(function(player)
		lobbyWait[player] = nil
		promptedAt[player] = nil
		remorphs[player] = nil
		if isMine(holder, player) then enqueue(resetPlayer, player, "left") end
	end)
	if DataService.OnProfileLoaded then
		DataService.OnProfileLoaded:Connect(function(player) refreshPendingAttr(player) end)
	end
	if DataService.ProfileChanged then
		DataService.ProfileChanged:Connect(function(player) refreshPendingAttr(player) end)
	end

	-- Bars registered later (RosieBars added after start) get their attributes on first use.
	task.spawn(function()
		task.wait(2)
		for _, t in bars() do
			if t.model and t.model:GetAttribute("HostUserId") == nil then setBarAttrs(t, 0, "") end
		end
		if not holder then workspace:SetAttribute("HumanRosieUserId", 0) end
	end)

	task.spawn(subscribe)

	task.spawn(function()
		while not shuttingDown do
			task.wait(0.5)
			if not tickQueued and (holder ~= nil or next(lobbyWait) ~= nil) then
				tickQueued = true
				enqueue(tick)
			end
		end
	end)

	game:BindToClose(function()
		-- Tokens are already saved (consumed only at morph); nothing else to persist.
		shuttingDown = true
	end)
end

return BecomeRosieService
