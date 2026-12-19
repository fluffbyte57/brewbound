-- TableService (owner: Agent A). Table registry (Workspace.Tables), seating, bot fill,
-- match start rules, leave/rematch, attribute mirroring (TableId / SeatIndex).
--
-- PUBLIC API
--   TableService.JoinQueue(player, mode) -> Result{data={tableId, seatIndex}}
--       NOT bound to a remote here: LobbyQueue is the single owner of the JoinQueue /
--       CreatePrivateTable / JoinByCode RemoteFunctions and delegates to this function.
--   TableService.RankedAllowed(player) -> boolean  (Config.IsRankedUnlocked on UpgradeService levels)
--   TableService.SeatPlayer(player, tableId, seatIndex?, opts?{bypassLock}) -> Result
--   TableService.LeaveTable(player) -> Result
--   TableService.ReserveTable(mode, rules?{rounds, specials}) -> tableId?   (locked; private tables)
--   TableService.ReleaseTable(tableId)
--   TableService.GetTable(tableId) -> tbl?     TableService.GetTables() -> {tbl}
--   TableService.GetTableForPlayer(player) -> (tbl?, participant?)
--   TableService.Revive(player, fraction?) -> (boolean, err?)  (= GaugeService.Revive)
--   TableService.OnMatchEnded:Connect(fn(tableId, standings, mode, matchId))
--   TableService.CreateTable(cframe) -> tbl?   clone of ServerStorage.TableTemplate
--   TableService.GetTables() -> {tbl}   lobby ROUND tables only (Workspace.Tables); Solo bars excluded.
--   TableService.GetSoloBars() -> {tbl}  TableService.GetAllTables() -> {tbl}
--   TableService.CreateSoloBar() -> tbl?  (yields up to Config.Solo.TEMPLATE_WAIT for the template)
-- SOLO BAR (Agent S): JoinQueue(player, "Solo") never uses lobby tables. It reuses a free bar or clones
--   ServerStorage.SoloBarTemplate into Workspace.SoloBars as "Solo<n>" (TableId "Solo<n>", Mode "Solo",
--   Layout "Bar", floor at y = 0, Center at x = Config.Solo.BAR_X0 - BAR_SPACING*(n-1), z = 0),
--   spawns Rosie (NpcHost.SpawnBarHost) at HostMark, registers it with tbl.layout = "Bar", tbl.isBar = true,
--   tbl.locked = true forever (Casual/Ranked/Private/ReserveTable/LobbyQueue never pick a bar). One human
--   max, always Seat1 (streamed in + seated). Bot fill = exactly one bot: Rosie in Seat2 (userId -2,
--   Config.Solo.OPPONENT_NAME / OPPONENT_PERSONALITY, p.isHostBot = true, no apprentice body).
--   Leaving a bar (LeaveTable, post-match "no rematch") teleports the character to the lobby SpawnLocation.
--   A player who respawns mid-match at a bar is put back on the stool.
-- ROSIE'S LOBBY BARS (Agent S): every valid model in Workspace.RosieBars (attribute TableId "RosieBar<n>") is
--   registered as a bar table with tbl.rosieBar = true (Rosie spawned at HostMark at server start, idle between
--   matches). They are entered ONLY through Server.RosieQueueService (SeatPlayer with bypassLock); joinSolo
--   (the private SoloBars fallback) never picks them. Seat1 stays Disabled while nobody is seated (no walk-up
--   sitting); it is enabled just for the seated player. Leaving puts the player a few studs behind the stool
--   (or at the model's optional "ExitMark" part). TableService.GetRosieBars() -> {tbl}.
--   TableService.SetRematchBlocker(fn(tbl) -> boolean): when it returns true after a match, nobody stays
--   (RosieQueueService: one match per turn while the queue is non-empty).
-- BOTS (Agent S): JoinQueue(player, "Bots") reserves a free lobby round table (locked, mode "Bots", Casual
--   rules, Glimmer x SOLO_MULT), seats the player and starts at once with 3 apprentice bots.
-- BECOME ROSIE (Agent S): a human Rosie (Server.BecomeRosieService) is a real participant in a Rosie bar's Seat2
--   (p.isHostPlayer = true, displayName "Rosie", userId = her UserId) created by InstallHostPlayer and kept between
--   matches. She is never a "human" for start / abort / rematch / leave logic (humans() excludes her), never
--   seated physically (her body stands at HostMark), and cannot SeatPlayer / JoinQueue / LeaveTable
--   (err "YouAreRosie"). TableService.RemoveHostPlayer turns her participant into NPC Rosie in place when a match
--   is running (gauge/points/KO kept). PlayerRemoving routes to the handler set by SetHostHandler(fn(player, reason)).
--   TableService.IsHostPlayer(player) -> boolean. Studio: TableService._devStartMatch(tbl, fakeChallenger?).
--   Lobby round tables get no Host NPC (Config.RoundTables.HOST_NPC = false); HostSeat is never used for anything.
-- Start rules: Solo / Bots start at once. Otherwise: full (6 humans) = now; 2+ humans = 15 s
--   (Config.Table.MATCH_START_DELAY) after the 2nd sits; a lone human starts with bots after
--   SOLO_FALLBACK_DELAY. Empty seats are filled with bots up to FILL_TO participants.
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local GaugeService = require(script.Parent:WaitForChild("GaugeService"))
local RoundStateMachine = require(script.Parent:WaitForChild("RoundStateMachine"))
local RemoteGuard = require(script.Parent:WaitForChild("RemoteGuard"))
local NpcHost = require(script.Parent:WaitForChild("NpcHost"))

local TableService = {}

local FILL_TO = 4 -- participants after bot fill (1 human + 3 bots in Solo)
local SOLO_FALLBACK_DELAY = 20
local VALID_MODES = { Casual = true, Ranked = true, Solo = true, Private = true, Bots = true }
local rematchBlocker: ((any) -> boolean)? = nil

local tables: { [string]: any } = {}
local order: { string } = {}
local seatOf: { [Player]: any } = {} -- player -> participant
local hostHandler: ((Player, string) -> ())? = nil -- BecomeRosieService: human Rosie left the server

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
		for _, fn in table.clone(handlers) do task.spawn(fn, ...) end
	end
	return sig
end
TableService.OnMatchEnded = newSignal()

local remotesCache
local function remotes()
	if remotesCache == nil then
		local ok, r = pcall(require, Shared:WaitForChild("Remotes"))
		remotesCache = ok and r or false
	end
	return remotesCache or nil
end

local function result(ok, err, data)
	return { ok = ok, err = err, data = data }
end

------------------------------------------------------------------------
-- Table objects
------------------------------------------------------------------------
local function humans(tbl)
	local list = {}
	for i = 1, Config.Table.MAX_PLAYERS do
		local p = tbl.seats[i]
		if p and not p.isBot and not p.isHostPlayer and not p.left then table.insert(list, p) end
	end
	return list
end

local function isHostPlayerAttr(player): boolean
	return typeof(player) == "Instance"
		and (player:GetAttribute("IsHostRosie") == true or player:GetAttribute("HostWaiting") == true)
end

function TableService.IsHostPlayer(player): boolean
	local p = seatOf[player]
	return (p ~= nil and p.isHostPlayer == true) or isHostPlayerAttr(player)
end

local function seatPart(tbl, i)
	return tbl.model and tbl.model:FindFirstChild("Seat" .. i)
end

local function updateSeatAttrs(tbl, i)
	local seat = seatPart(tbl, i)
	if not seat then return end
	local p = tbl.seats[i]
	seat:SetAttribute("UserId", p and not p.left and p.userId or 0)
	seat:SetAttribute("IsBot", p ~= nil and p.isBot or false)
	seat:SetAttribute("DisplayName", p and not p.left and p.displayName or "")
	seat:SetAttribute("IsHost", p ~= nil and not p.left and (p.isHostBot == true or p.isHostPlayer == true))
	if not (p and (p.isBot or p.isHostPlayer)) then
		GaugeService.ClearAttributes(seat, true)
	end
	local prompt = seat:FindFirstChild("SeatPrompt")
	if prompt then
		-- empty seats are only offered before a match; once it starts the table is closed until it ends
		prompt.Enabled = (p == nil) and tbl.state == "Waiting" and not tbl.running and not tbl.locked
	end
end

local function refreshAllSeats(tbl)
	for i = 1, Config.Table.MAX_PLAYERS do updateSeatAttrs(tbl, i) end
end

local function broadcastWaiting(tbl, duration)
	tbl.state = "Waiting"
	RoundStateMachine.SetState(tbl, "Waiting", duration or 0)
	refreshAllSeats(tbl)
end

local function newTable(model: Instance)
	local id = model:GetAttribute("TableId") or model.Name
	local layout = model:GetAttribute("Layout") == "Bar" and "Bar" or "Round"
	local tbl = {
		id = id,
		model = model,
		layout = layout,
		isBar = layout == "Bar",
		mode = model:GetAttribute("Mode") or "Casual",
		defaultMode = model:GetAttribute("Mode") or "Casual",
		rules = { rounds = Config.Round.ROUNDS_PER_MATCH, specials = Config.Specials.ENABLED_DEFAULT },
		seats = {},
		state = "Waiting",
		round = 0,
		firstSeat = 1,
		endsAt = 0,
		phaseEnd = 0,
		timeScale = 1,
		running = false,
		locked = layout == "Bar", -- bars are private to the player Solo routing puts there
		countdownToken = 0,
		matchId = "",
	}
	if tbl.isBar then
		tbl.mode, tbl.defaultMode = "Solo", "Solo"
	end
	tbl.GetAudience = function()
		local list = {}
		for i = 1, Config.Table.MAX_PLAYERS do
			local p = tbl.seats[i]
			if p and not p.isBot and not p.left and p.player and p.player.Parent then
				table.insert(list, p.player)
			end
		end
		return list
	end
	tbl.onMatchEnded = function(t, standings)
		TableService.OnMatchEnded:Fire(t.id, standings, t.mode, t.matchId)
	end
	return tbl
end

------------------------------------------------------------------------
-- Physical seats
------------------------------------------------------------------------
local function characterHumanoid(player: Player): Humanoid?
	local char = player.Character
	return char and char:FindFirstChildOfClass("Humanoid") or nil
end

local function sitCharacter(tbl, p)
	local seat = seatPart(tbl, p.seatIndex)
	local hum = p.player and characterHumanoid(p.player)
	if seat and seat:IsA("Seat") and hum and hum.Health > 0 then
		if tbl.rosieBar and seat.Disabled then
			seat.Disabled = false -- lobby bar stool: only enabled for the queued player being seated
		end
		if seat.Occupant ~= hum then
			local root = hum.RootPart
			if root then
				root.CFrame = seat.CFrame * CFrame.new(0, 2, 0)
			end
			seat:Sit(hum)
		end
	end
end

local function ejectHumanoid(seat: Seat, hum: Humanoid)
	task.defer(function()
		if seat.Occupant == hum then
			local weld = seat:FindFirstChild("SeatWeld")
			if weld then weld:Destroy() end
			hum.Sit = false
			hum.Jump = true
		end
	end)
end

------------------------------------------------------------------------
-- Seating
------------------------------------------------------------------------
local function setPlayerAttrs(player: Player, tableId: string, seatIndex: number)
	player:SetAttribute("TableId", tableId)
	player:SetAttribute("SeatIndex", seatIndex)
end

-- Solo bar exit: put the character back at the lobby spawn (bars are far from the lobby).
local lobbyRng = Random.new()
local function returnToLobby(player: Player, fromTbl: any?)
	task.delay(0.25, function()
		if player.Parent ~= Players then return end
		local tid = player:GetAttribute("TableId")
		if type(tid) == "string" and tid ~= "" then return end -- already seated somewhere else
		local char = player.Character
		if not char or not char.PrimaryPart then return end
		local spawnLoc: BasePart? = nil
		local direct = workspace:FindFirstChild("SpawnLocation")
		if direct and direct:IsA("SpawnLocation") then
			spawnLoc = direct
		else
			local bars = workspace:FindFirstChild("SoloBars")
			for _, d in workspace:GetDescendants() do
				if d:IsA("SpawnLocation") and not (bars and d:IsDescendantOf(bars)) then
					spawnLoc = d
					break
				end
			end
		end
		local target = spawnLoc
			and (spawnLoc.CFrame + Vector3.new(lobbyRng:NextNumber(-3, 3), spawnLoc.Size.Y / 2 + 3, lobbyRng:NextNumber(-3, 3)))
			or CFrame.new(0, 5, 30)
		if fromTbl and fromTbl.rosieBar and fromTbl.model then
			-- Lobby bar: step off the stool, away from the counter (or onto the model's ExitMark).
			local exit = fromTbl.model:FindFirstChild("ExitMark")
			local seat = fromTbl.model:FindFirstChild("Seat1")
			if exit and exit:IsA("BasePart") then
				target = exit.CFrame + Vector3.new(0, 3, 0)
			elseif seat and seat:IsA("BasePart") then
				local back = -seat.CFrame.LookVector
				back = Vector3.new(back.X, 0, back.Z)
				back = back.Magnitude > 0.01 and back.Unit or Vector3.new(0, 0, 1)
				local pos = seat.Position + back * 6 + Vector3.new(0, 3, 0)
				target = CFrame.lookAt(pos, pos + back)
			end
		end
		pcall(function()
			player:RequestStreamAroundAsync(target.Position, 3)
		end)
		if player.Character == char and char.Parent then
			local hum = char:FindFirstChildOfClass("Humanoid")
			if hum and hum.SeatPart then
				local w = hum.SeatPart:FindFirstChild("SeatWeld")
				if w then w:Destroy() end
				hum.Sit = false
			end
			char:PivotTo(target)
		end
	end)
end

local function clearPlayerAttrs(player: Player)
	setPlayerAttrs(player, "", 0)
	for _, k in { "Gauge", "GaugeCap", "Points", "KnockedOut", "SkipsLeft", "SteadyLeft", "HasPicked",
		"PickEndsAt", "NextSpecialSlot", "SteadyFlask", "ActiveEffect" } do
		player:SetAttribute(k, nil)
	end
end

local scheduleStart -- forward

function TableService.SeatPlayer(player: Player, tableId: string, seatIndex: number?, opts)
	if TableService.IsHostPlayer(player) then return result(false, "YouAreRosie") end
	local tbl = tables[tableId]
	if not tbl then return result(false, "NoTable") end
	local existing = seatOf[player]
	if existing then
		if existing.tbl == tbl and not existing.left then
			return result(true, nil, { tableId = tbl.id, seatIndex = existing.seatIndex })
		end
		TableService.LeaveTable(player)
	end
	if tbl.state ~= "Waiting" or tbl.running then return result(false, "MatchInProgress") end
	if tbl.locked and not (opts and opts.bypassLock) then return result(false, "TableLocked") end
	if tbl.isBar then
		-- One human per bar, always on the stool (Seat1); Seat2 is Rosie's.
		if seatIndex ~= nil and seatIndex ~= 1 then return result(false, "BadSeat") end
		if #humans(tbl) > 0 or tbl.seats[1] then return result(false, "TableFull") end
		seatIndex = 1
	end
	if seatIndex ~= nil then
		if type(seatIndex) ~= "number" or seatIndex % 1 ~= 0 or seatIndex < 1 or seatIndex > Config.Table.MAX_PLAYERS then
			return result(false, "BadSeat")
		end
		if tbl.seats[seatIndex] then return result(false, "SeatTaken") end
	else
		for i = 1, Config.Table.MAX_PLAYERS do
			if not tbl.seats[i] then
				seatIndex = i
				break
			end
		end
		if not seatIndex then return result(false, "TableFull") end
	end
	local p = GaugeService.NewParticipant({
		player = player,
		userId = player.UserId,
		seatIndex = seatIndex,
		isBot = false,
		displayName = player.DisplayName,
		seatInstance = seatPart(tbl, seatIndex),
		tbl = tbl,
	})
	tbl.seats[seatIndex] = p
	seatOf[player] = p
	GaugeService.Register(player, p)
	setPlayerAttrs(player, tbl.id, seatIndex)
	GaugeService.Sync(p)
	updateSeatAttrs(tbl, seatIndex)
	sitCharacter(tbl, p)
	scheduleStart(tbl)
	return result(true, nil, { tableId = tbl.id, seatIndex = seatIndex })
end

local function removeBots(tbl)
	for i = 1, Config.Table.MAX_PLAYERS do
		local p = tbl.seats[i]
		if p and p.isBot then
			tbl.seats[i] = nil
			GaugeService.ClearAttributes(p.seatInstance, true)
			pcall(NpcHost.RemoveBotBody, tbl, i)
		end
	end
end

function TableService.LeaveTable(player: Player)
	local p = seatOf[player]
	if not p then return result(false, "NotSeated") end
	-- A human Rosie only leaves through BecomeRosieService (Stop / reset / PlayerRemoving -> hostHandler).
	if p.isHostPlayer then return result(false, "YouAreRosie") end
	local tbl = p.tbl
	seatOf[player] = nil
	GaugeService.Unregister(player)
	if player.Parent then clearPlayerAttrs(player) end
	p.left = true
	if tbl then
		if not tbl.running then
			tbl.seats[p.seatIndex] = nil
		end
		local seat = seatPart(tbl, p.seatIndex)
		local hum = characterHumanoid(player)
		p.unseating = true
		if seat and hum and seat.Occupant == hum then ejectHumanoid(seat, hum) end
		if tbl.isBar and player.Parent then returnToLobby(player, tbl) end
		updateSeatAttrs(tbl, p.seatIndex)
		if not tbl.running then
			if #humans(tbl) == 0 then
				tbl.countdownToken += 1
				if tbl.rosieBar and seat and seat:IsA("Seat") then
					task.delay(0.5, function()
						if #humans(tbl) == 0 then seat.Disabled = true end
					end)
				end
				tbl.locked = tbl.isBar
				tbl.mode = tbl.defaultMode
				tbl.rules = { rounds = Config.Round.ROUNDS_PER_MATCH, specials = Config.Specials.ENABLED_DEFAULT }
				broadcastWaiting(tbl, 0)
			else
				scheduleStart(tbl)
			end
		end
	end
	return result(true)
end

local function fillBots(tbl)
	if tbl.isBar then
		-- Solo bar: exactly one opponent, Rosie (the bar's host), in Seat2.
		local S = Config.Solo
		local i = S.OPPONENT_SEAT
		if not tbl.seats[i] then
			local p = GaugeService.NewParticipant({
				player = nil,
				userId = -i,
				seatIndex = i,
				isBot = true,
				personality = S.OPPONENT_PERSONALITY,
				displayName = S.OPPONENT_NAME,
				seatInstance = seatPart(tbl, i),
				tbl = tbl,
			})
			p.isHostBot = true
			tbl.seats[i] = p
		end
		return
	end
	local count = 0
	for i = 1, Config.Table.MAX_PLAYERS do
		if tbl.seats[i] then count += 1 end
	end
	local botN = 0
	local personalities = Config.Table.BOT_PERSONALITIES
	-- Bots wear the first seated human's friends (prefetched; never yields). Missing/short list -> apprentices.
	local friends = {}
	do
		local okFB, FB = pcall(require, script.Parent:FindFirstChild("FriendBots"))
		local host = humans(tbl)[1]
		if okFB and type(FB) == "table" and host and host.player then
			local okTake, list = pcall(FB.Take, host.player, math.max(FILL_TO - count, 0))
			if okTake and type(list) == "table" then friends = list end
		end
	end
	for i = 1, Config.Table.MAX_PLAYERS do
		if count >= FILL_TO then break end
		if not tbl.seats[i] then
			botN += 1
			count += 1
			local friend = friends[botN]
			tbl.seats[i] = GaugeService.NewParticipant({
				player = nil,
				userId = -i,
				seatIndex = i,
				isBot = true,
				personality = personalities[((botN - 1) % #personalities) + 1],
				displayName = friend and friend.displayName or Config.Table.BOT_NAMES[i] or ("Apprentice " .. i),
				seatInstance = seatPart(tbl, i),
				tbl = tbl,
			})
			if friend then
				tbl.seats[i].friendModel = friend.model -- consumed by NpcHost.SpawnBotBody
				tbl.seats[i].friendUserId = friend.userId
			end
		end
	end
	-- destroy any prebuilt clones we did not use
	for k = botN + 1, #friends do
		if friends[k].model then friends[k].model:Destroy() end
	end
end

local function startMatch(tbl)
	if tbl.running then return end
	tbl.running = true
	tbl.countdownToken += 1
	fillBots(tbl)
	refreshAllSeats(tbl)
	for i = 1, Config.Table.MAX_PLAYERS do
		local p = tbl.seats[i]
		if p and p.isBot and not p.isHostBot then
			local ok, err = pcall(NpcHost.SpawnBotBody, tbl, p)
			if not ok then warn("[TableService] bot body failed: " .. tostring(err)) end
		end
	end
	for _, p in humans(tbl) do sitCharacter(tbl, p) end
	task.spawn(function()
		local ok, res = pcall(RoundStateMachine.RunMatch, tbl)
		if not ok then
			warn("[TableService] RunMatch error on " .. tbl.id .. ": " .. tostring(res))
			res = { stayers = {} }
		end
		-- Post-match: drop bots and anyone who left; non-stayers go back to the lobby.
		local stay = {}
		local blocked = false
		if rematchBlocker then
			local okB, b = pcall(rematchBlocker, tbl)
			blocked = okB and b == true
		end
		if not blocked then
			for _, p in res.stayers or {} do stay[p] = true end
		end
		tbl.running = false
		removeBots(tbl)
		for i = 1, Config.Table.MAX_PLAYERS do
			local p = tbl.seats[i]
			if p and p.left then tbl.seats[i] = nil end
		end
		for _, p in humans(tbl) do
			if not stay[p] and p.player then
				TableService.LeaveTable(p.player)
			end
		end
		tbl.state = "Waiting"
		if #humans(tbl) > 0 then
			pcall(NpcHost.Quip, tbl, "Rematch")
			for _, p in humans(tbl) do
				GaugeService.SetupForMatch(p, tbl.mode)
			end
			broadcastWaiting(tbl, 0)
			startMatch(tbl) -- rematch with the same table/mode
		else
			tbl.locked = tbl.isBar
			tbl.mode = tbl.defaultMode
			if tbl.rosieBar then
				local s1 = seatPart(tbl, 1)
				if s1 and s1:IsA("Seat") and not s1.Occupant then s1.Disabled = true end
			end
			broadcastWaiting(tbl, 0)
		end
	end)
end

scheduleStart = function(tbl)
	if tbl.running then return end
	local hs = #humans(tbl)
	if hs == 0 then return end
	if tbl.mode == "Solo" or tbl.mode == "Bots" or hs >= Config.Table.MAX_PLAYERS then
		startMatch(tbl)
		return
	end
	local delay = (hs >= 2) and Config.Table.MATCH_START_DELAY or SOLO_FALLBACK_DELAY
	-- Countdown restarts only when the human count changes to 2 (or the first player sits).
	if tbl.countdownHumans == hs or (hs > 2 and tbl.countdownHumans and tbl.countdownHumans >= 2) then
		tbl.countdownHumans = hs
		-- countdown keeps running; re-send Waiting so everyone at the table sees the new seat list
		local left = math.max(0, (tbl.endsAt or 0) - workspace:GetServerTimeNow())
		pcall(RoundStateMachine.SetState, tbl, "Waiting", left)
		refreshAllSeats(tbl)
		return
	end
	tbl.countdownHumans = hs
	tbl.countdownToken += 1
	local token = tbl.countdownToken
	broadcastWaiting(tbl, delay)
	task.delay(delay, function()
		if tbl.countdownToken == token and not tbl.running and #humans(tbl) > 0 then
			tbl.countdownHumans = nil
			startMatch(tbl)
		end
	end)
end

------------------------------------------------------------------------
-- Queue
------------------------------------------------------------------------
-- Ranked gate: PLAYER level (XP, Config.LevelFromXP) >= Config.Ranked.MIN_LEVEL, shared with the client
-- through Config.IsRankedUnlocked.
function TableService.RankedAllowed(player: Player): boolean
	local ds = script.Parent:FindFirstChild("DataService")
	local ok, mod = pcall(require, ds)
	if ok and mod and type(mod.GetProfile) == "function" then
		local profile = mod.GetProfile(player)
		if profile then
			return Config.IsRankedUnlocked({ xp = tonumber(profile.xp) or 0 })
		end
	end
	return false
end

function TableService.SetRematchBlocker(fn)
	rematchBlocker = fn
end

local function soloFolder(): Folder
	local f = workspace:FindFirstChild("SoloBars")
	if not f then
		f = Instance.new("Folder")
		f.Name = "SoloBars"
		f.Parent = workspace
	end
	return f :: Folder
end

local warnedNoTemplate = false
function TableService.CreateSoloBar()
	local S = Config.Solo
	local template = ServerStorage:FindFirstChild("SoloBarTemplate")
	local deadline = os.clock() + (S.TEMPLATE_WAIT or 0)
	while not template and os.clock() < deadline do
		task.wait(0.5)
		template = ServerStorage:FindFirstChild("SoloBarTemplate")
	end
	if not template or not template:IsA("Model") then
		if not warnedNoTemplate then
			warnedNoTemplate = true
			warn("[TableService] ServerStorage.SoloBarTemplate missing: Solo unavailable")
		end
		return nil
	end
	local n = 1
	while tables["Solo" .. n] do n += 1 end
	if n > (S.MAX_BARS or 12) then return nil end
	local m = template:Clone()
	m.Name = "Solo" .. n
	m:SetAttribute("TableId", m.Name)
	m:SetAttribute("Mode", "Solo")
	m:SetAttribute("Layout", "Bar")
	m.ModelStreamingMode = Enum.ModelStreamingMode.Atomic
	for _, d in m:GetDescendants() do
		if d:IsA("Script") or d:IsA("LocalScript") then d:Destroy() end
	end
	-- Centre at x = BAR_X0 - BAR_SPACING*(n-1), z = 0; bottom of the bar room on y = 0.
	local pivot = m:GetPivot()
	local bb, size = m:GetBoundingBox()
	local bottom = bb.Position.Y - size.Y / 2
	local x = S.BAR_X0 - S.BAR_SPACING * (n - 1)
	m:PivotTo(pivot + Vector3.new(x - pivot.X, -bottom, -pivot.Z))
	local ok, err = pcall(NpcHost.SpawnBarHost, m)
	if not ok then warn("[TableService] SpawnBarHost failed: " .. tostring(err)) end
	m.Parent = soloFolder()
	local tbl = TableService.RegisterTable(m)
	broadcastWaiting(tbl, 0)
	return tbl
end

local function joinSolo(player: Player)
	local now = os.clock()
	local function freeBar(tbl)
		return tbl.isBar and not tbl.rosieBar and tbl.state == "Waiting" and not tbl.running and #humans(tbl) == 0
			and not (tbl.reservedBy and tbl.reservedBy ~= player and now < (tbl.reservedUntil or 0))
	end
	local pick
	for _, id in order do
		if freeBar(tables[id]) then
			pick = tables[id]
			break
		end
	end
	if not pick then pick = TableService.CreateSoloBar() end
	if not pick then return result(false, "SoloUnavailable") end
	pick.reservedBy, pick.reservedUntil = player, os.clock() + 15
	local seat = seatPart(pick, 1)
	if seat then
		pcall(function()
			player:RequestStreamAroundAsync(seat.Position, 5)
		end)
	end
	if player.Parent ~= Players then
		pick.reservedBy = nil
		return result(false, "Left")
	end
	local current = seatOf[player]
	if current and current.tbl and current.tbl.running and not current.left then
		pick.reservedBy = nil
		return result(false, "InMatch")
	end
	local res = TableService.SeatPlayer(player, pick.id, 1, { bypassLock = true })
	pick.reservedBy = nil
	return res
end

function TableService.JoinQueue(player: Player, mode)
	if TableService.IsHostPlayer(player) then return result(false, "YouAreRosie") end
	if type(mode) ~= "string" or not VALID_MODES[mode] then return result(false, "BadMode") end
	if mode == "Private" then return result(false, "UseJoinByCode") end
	local current = seatOf[player]
	if current and current.tbl and current.tbl.running and not current.left then
		return result(false, "InMatch")
	end
	if mode == "Solo" then
		return joinSolo(player) -- private bar (fallback when Workspace.RosieBars has no valid bar)
	end
	if mode == "Bots" then
		-- One human + 3 apprentice bots at a free lobby round table, reserved (locked) for this player.
		local pick
		for _, id in order do
			local tbl = tables[id]
			if not tbl.isBar and tbl.state == "Waiting" and not tbl.running and not tbl.locked and #humans(tbl) == 0 then
				pick = tbl
				break
			end
		end
		if not pick then return result(false, "TablesBusy") end
		pick.mode = "Bots"
		pick.locked = true
		pick.rules = { rounds = Config.Round.ROUNDS_PER_MATCH, specials = Config.Specials.ENABLED_DEFAULT }
		if pick.model then pick.model:SetAttribute("Mode", "Bots") end
		local res = TableService.SeatPlayer(player, pick.id, nil, { bypassLock = true })
		if not res.ok and #humans(pick) == 0 and not pick.running then
			pick.locked = false
			pick.mode = pick.defaultMode
			if pick.model then pick.model:SetAttribute("Mode", pick.mode) end
		end
		return res
	end
	if mode == "Ranked" and not TableService.RankedAllowed(player) then
		return result(false, "RankedLocked")
	end
	local function free(tbl)
		for i = 1, Config.Table.MAX_PLAYERS do
			if not tbl.seats[i] then return true end
		end
		return false
	end
	local pick
	for _, id in order do
		local tbl = tables[id]
		if not tbl.isBar and tbl.state == "Waiting" and not tbl.running and not tbl.locked and tbl.mode == mode
			and #humans(tbl) > 0 and free(tbl) then
			pick = tbl
			break
		end
	end
	if not pick then
		for _, id in order do
			local tbl = tables[id]
			if not tbl.isBar and tbl.state == "Waiting" and not tbl.running and not tbl.locked and #humans(tbl) == 0 then
				pick = tbl
				break
			end
		end
	end
	if not pick then return result(false, "TablesBusy") end
	if #humans(pick) == 0 then
		pick.mode = mode
		pick.locked = false
		if pick.model then pick.model:SetAttribute("Mode", mode) end
	end
	return TableService.SeatPlayer(player, pick.id, nil, { bypassLock = true })
end

function TableService.ReserveTable(mode, rules)
	if type(mode) ~= "string" or not VALID_MODES[mode] then return nil end
	for _, id in order do
		local tbl = tables[id]
		if not tbl.isBar and tbl.state == "Waiting" and not tbl.running and not tbl.locked and #humans(tbl) == 0 then
			tbl.mode = mode
			tbl.locked = true
			tbl.rules = {
				rounds = (rules and table.find(Config.VipLab.ROUND_OPTIONS, rules.rounds)) and rules.rounds
					or Config.Round.ROUNDS_PER_MATCH,
				specials = (rules and type(rules.specials) == "boolean") and rules.specials or Config.Specials.ENABLED_DEFAULT,
			}
			if tbl.model then tbl.model:SetAttribute("Mode", mode) end
			refreshAllSeats(tbl)
			return tbl.id
		end
	end
	return nil
end

function TableService.ReleaseTable(tableId)
	local tbl = tables[tableId]
	if not tbl or tbl.running or tbl.isBar then return end
	tbl.locked = false
	tbl.mode = tbl.defaultMode
	if tbl.model then tbl.model:SetAttribute("Mode", tbl.mode) end
	refreshAllSeats(tbl)
end

function TableService.GetTable(tableId) return tables[tableId] end
function TableService.GetTables()
	local list = {}
	for _, id in order do
		if not tables[id].isBar then table.insert(list, tables[id]) end
	end
	return list
end
function TableService.GetSoloBars()
	local list = {}
	for _, id in order do
		if tables[id].isBar then table.insert(list, tables[id]) end
	end
	return list
end
function TableService.GetRosieBars()
	local list = {}
	for _, id in order do
		if tables[id].rosieBar then table.insert(list, tables[id]) end
	end
	return list
end

-- Registers one Workspace.RosieBars child (must follow the Solo bar contract). Returns tbl or nil.
local ROSIE_REQUIRED = { "Seat1", "Seat2", "HostMark", "FlaskSpawns", "CamPoints" }
function TableService.RegisterRosieBar(m: Instance)
	if not m:IsA("Model") then return nil end
	local id = m:GetAttribute("TableId")
	if type(id) ~= "string" or id == "" then
		id = "Rosie" .. m.Name
	end
	if tables[id] then return tables[id] end
	for _, n in ROSIE_REQUIRED do
		if not m:FindFirstChild(n) then
			warn(("[TableService] RosieBars.%s is missing %s; not used"):format(m.Name, n))
			return nil
		end
	end
	local s1 = m:FindFirstChild("Seat1")
	if not (s1 and s1:IsA("Seat")) then return nil end
	m:SetAttribute("TableId", id)
	m:SetAttribute("Layout", "Bar")
	m:SetAttribute("Mode", "Solo")
	m:SetAttribute("RosieBar", true)
	local ok, err = pcall(NpcHost.SpawnBarHost, m)
	if not ok then warn("[TableService] SpawnBarHost (RosieBars) failed: " .. tostring(err)) end
	local tbl = TableService.RegisterTable(m)
	tbl.rosieBar = true
	s1.Disabled = true
	broadcastWaiting(tbl, 0)
	return tbl
end

function TableService.GetAllTables()
	local list = {}
	for _, id in order do table.insert(list, tables[id]) end
	return list
end
function TableService.GetTableForPlayer(player)
	local p = seatOf[player]
	if not p then return nil, nil end
	return p.tbl, p
end
function TableService.Revive(player, fraction)
	return GaugeService.Revive(player, fraction)
end

------------------------------------------------------------------------
-- Registration
------------------------------------------------------------------------
local function hookSeats(tbl)
	for i = 1, Config.Table.MAX_PLAYERS do
		local seat = seatPart(tbl, i)
		if seat and seat:IsA("Seat") then
			seat:SetAttribute("SeatIndex", i)
			local prompt = seat:FindFirstChild("SeatPrompt")
			if tbl.isBar then
				-- Bars are entered only through JoinQueue("Solo"): no walk-up prompt.
				if prompt then prompt:Destroy() end
				prompt = nil
			elseif not prompt then
				prompt = Instance.new("ProximityPrompt")
				prompt.Name = "SeatPrompt"
				prompt.ActionText = "Take Seat"
				prompt.ObjectText = "Brewbound Table"
				prompt.HoldDuration = 0
				prompt.MaxActivationDistance = 10
				prompt.RequiresLineOfSight = false
				prompt.Parent = seat
			end
			if prompt then prompt.Triggered:Connect(function(player)
				if not RemoteGuard.Allow(player, "SeatPrompt") then return end
				local res = TableService.SeatPlayer(player, tbl.id, i)
				if not res.ok then
					local r = remotes()
					local why = ({
						MatchInProgress = "A match is in progress at this table. Try another one!",
						TableLocked = "This table is reserved.",
						SeatTaken = "That seat is taken.",
						TableFull = "This table is full.",
					})[res.err] or ("Can't sit: " .. tostring(res.err))
					if r and r.Notify then r.Notify:FireClient(player, "Error", why) end
				end
			end) end
			local lastHum: Humanoid? = nil
			seat:GetPropertyChangedSignal("Occupant"):Connect(function()
				local hum = seat.Occupant
				if hum then
					lastHum = hum
					local player = Players:GetPlayerFromCharacter(hum.Parent)
					if not player then return end -- NPCs never sit here
					local p = tbl.seats[i]
					if p and p.player == player and not p.left then return end
					if p == nil and tbl.state == "Waiting" and not tbl.running and not tbl.locked then
						local res = TableService.SeatPlayer(player, tbl.id, i)
						if res.ok then return end
					end
					ejectHumanoid(seat, hum)
				else
					-- Seat emptied: standing up while Waiting = leave; mid-match = sit back down.
					local p = tbl.seats[i]
					local hum0 = lastHum
					lastHum = nil
					if p and not p.isBot and not p.left and p.player and hum0
						and Players:GetPlayerFromCharacter(hum0.Parent) == p.player then
						if p.unseating then
							p.unseating = nil
						elseif tbl.running then
							task.delay(0.3, function()
								if tbl.seats[i] == p and not p.left and tbl.running then sitCharacter(tbl, p) end
							end)
						else
							TableService.LeaveTable(p.player)
						end
					end
				end
			end)
		end
	end
end

function TableService.RegisterTable(model: Instance)
	local id = model:GetAttribute("TableId") or model.Name
	if tables[id] then return tables[id] end
	local tbl = newTable(model)
	tables[id] = tbl
	table.insert(order, id)
	model:SetAttribute("TableId", id)
	model:SetAttribute("State", "Waiting")
	model:SetAttribute("MatchId", "")
	model:SetAttribute("Mode", tbl.mode)
	hookSeats(tbl)
	refreshAllSeats(tbl)
	pcall(NpcHost.Setup, tbl)
	return tbl
end

function TableService.CreateTable(cframe: CFrame)
	local template = ServerStorage:FindFirstChild("TableTemplate")
	local folder = workspace:FindFirstChild("Tables")
	if not template or not folder then return nil end
	local n = #order + 1
	local m = template:Clone()
	m.Name = "Table" .. n
	while folder:FindFirstChild(m.Name) do
		n += 1
		m.Name = "Table" .. n
	end
	m:SetAttribute("TableId", m.Name)
	if not (Config.RoundTables and Config.RoundTables.HOST_NPC) then
		-- Lobby round tables have no host NPC.
		local h = m:FindFirstChild("Host")
		if h then h:Destroy() end
	elseif not m:FindFirstChild("Host") then
		local hostTemplate = ServerStorage:FindFirstChild("HostNPC")
		local seatPart = m:FindFirstChild("HostSeat")
		if hostTemplate and seatPart then
			local host = hostTemplate:Clone()
			host.Name = "Host"
			-- HostNPC pivot = HumanoidRootPart; R6 seated root sits 1.5 above the seat top
			-- (SeatBootstrap applies the sit pose and Sit()s her on start).
			host:PivotTo(seatPart.CFrame * CFrame.new(0, seatPart.Size.Y / 2 + 1.5, 0))
			host.Parent = m
		end
	end
	m:PivotTo(cframe)
	m.Parent = folder
	return TableService.RegisterTable(m)
end

------------------------------------------------------------------------
-- Become Rosie (human Rosie in a bar's Seat2; Server.BecomeRosieService is the only caller)
------------------------------------------------------------------------
function TableService.SetHostHandler(fn)
	hostHandler = fn
end

-- Seats `player` as Rosie (seat Config.Solo.OPPONENT_SEAT) at an idle bar. Returns participant or (nil, err).
function TableService.InstallHostPlayer(tbl, player: Player)
	if not tbl or not tbl.isBar then return nil, "NoBar" end
	if tbl.running then return nil, "MatchInProgress" end
	if seatOf[player] then return nil, "Seated" end
	local i = Config.Solo.OPPONENT_SEAT
	local cur = tbl.seats[i]
	if cur and not cur.isBot then return nil, "SeatTaken" end
	if cur then
		tbl.seats[i] = nil
		GaugeService.ClearAttributes(cur.seatInstance, true)
	end
	local p = GaugeService.NewParticipant({
		player = player,
		userId = player.UserId,
		seatIndex = i,
		isBot = false,
		displayName = Config.Solo.OPPONENT_NAME,
		seatInstance = seatPart(tbl, i),
		tbl = tbl,
	})
	p.isHostPlayer = true
	p.timeoutStreak = 0
	tbl.seats[i] = p
	seatOf[player] = p
	GaugeService.Register(player, p)
	setPlayerAttrs(player, tbl.id, i)
	GaugeService.SetupForMatch(p, tbl.mode)
	updateSeatAttrs(tbl, i)
	if tbl.state == "Waiting" then broadcastWaiting(tbl, 0) end
	return p
end

-- Takes a human Rosie off her bar. Mid-match her participant becomes NPC Rosie in place (gauge, points, KO and
-- skips kept); otherwise the seat is emptied. Returns (participant?, tbl?, convertedMidMatch).
function TableService.RemoveHostPlayer(player: Player, p)
	p = p or seatOf[player]
	if not p or not p.isHostPlayer then return nil, nil, false end
	local tbl = p.tbl
	if seatOf[player] == p then seatOf[player] = nil end
	if GaugeService.GetParticipant(player) == p then GaugeService.Unregister(player) end
	if player.Parent then clearPlayerAttrs(player) end
	local converted = false
	if tbl and tbl.seats[p.seatIndex] == p then
		if tbl.running then
			p.player = nil
			p.isHostPlayer = nil
			p.isBot = true
			p.isHostBot = true
			p.userId = Config.Solo.OPPONENT_USER_ID or -p.seatIndex
			p.displayName = Config.Solo.OPPONENT_NAME
			p.personality = Config.Solo.OPPONENT_PERSONALITY
			p.timeoutStreak = nil
			converted = true
			GaugeService.Sync(p)
		else
			tbl.seats[p.seatIndex] = nil
			GaugeService.ClearAttributes(p.seatInstance, true)
		end
		updateSeatAttrs(tbl, p.seatIndex)
		if not tbl.running and tbl.state == "Waiting" then broadcastWaiting(tbl, 0) end
	end
	return p, tbl, converted
end

-- Studio only (DevHooks): start a match now; fakeChallenger seats a bot "challenger" on Seat1 and lets the
-- match run without a human challenger (tbl.allowBotsOnly until it ends).
function TableService._devStartMatch(tbl, fakeChallenger: boolean?)
	if not tbl or tbl.running then return false, "Busy" end
	if fakeChallenger then
		if tbl.seats[1] then return false, "Seat1Taken" end
		tbl.seats[1] = GaugeService.NewParticipant({
			player = nil,
			userId = -1,
			seatIndex = 1,
			isBot = true,
			personality = "Balanced",
			displayName = "Test Challenger",
			seatInstance = seatPart(tbl, 1),
			tbl = tbl,
		})
		tbl.allowBotsOnly = true
	end
	startMatch(tbl)
	if fakeChallenger then
		task.spawn(function()
			while tbl.running do task.wait(0.5) end
			tbl.allowBotsOnly = nil
		end)
	end
	return true
end

function TableService.Init()
	local folder = workspace:FindFirstChild("Tables")
	if folder then
		for _, m in folder:GetChildren() do
			if m:IsA("Model") then TableService.RegisterTable(m) end
		end
	end
end

function TableService.Start()
	local r = remotes()
	if r then
		-- JoinQueue / CreatePrivateTable / JoinByCode are owned by LobbyQueue (single binding).
		RemoteGuard.Connect(r.LeaveTable, "LeaveTable", function(player)
			local p = seatOf[player]
			if p and p.isHostPlayer then
				if r.Notify then
					r.Notify:FireClient(player, "Info", "You're Rosie! Use \"Stop being Rosie\" to leave the bar.")
				end
				return
			end
			TableService.LeaveTable(player)
		end)
		RemoteGuard.Connect(r.SpectateReaction, "SpectateReaction", function(player, reaction)
			if type(reaction) ~= "string" or not table.find(Config.Spectate.REACTIONS, reaction) then return end
			local tbl = select(1, TableService.GetTableForPlayer(player))
			if not tbl then return end
			for _, plr in tbl.GetAudience() do
				r.SpectateReactionBroadcast:FireClient(plr, tbl.id, player.UserId, reaction)
			end
		end)
	end
	Players.PlayerRemoving:Connect(function(player)
		local p = seatOf[player]
		if p and p.isHostPlayer then
			if hostHandler then task.spawn(hostHandler, player, "left") end
		elseif p then
			TableService.LeaveTable(player)
		end
	end)
	for _, p in Players:GetPlayers() do
		if p:GetAttribute("TableId") == nil then setPlayerAttrs(p, "", 0) end
	end
	-- Solo bar: a player who respawns mid-session goes straight back to their stool.
	local function hookCharacter(player: Player)
		player.CharacterAdded:Connect(function()
			local p = seatOf[player]
			if not (p and p.tbl and p.tbl.isBar and not p.left and not p.isHostPlayer) then return end
			task.delay(0.5, function()
				if seatOf[player] ~= p or p.left then return end
				local seat = seatPart(p.tbl, p.seatIndex)
				if seat then
					pcall(function()
						player:RequestStreamAroundAsync(seat.Position, 3)
					end)
				end
				if seatOf[player] == p and not p.left then sitCharacter(p.tbl, p) end
			end)
		end)
	end
	for _, p in Players:GetPlayers() do hookCharacter(p) end
	Players.PlayerAdded:Connect(function(player)
		setPlayerAttrs(player, "", 0)
		hookCharacter(player)
	end)
	for _, tbl in TableService.GetTables() do
		broadcastWaiting(tbl, 0)
	end
	-- Rosie's lobby bars (Agent W builds Workspace.RosieBars; late additions are picked up too).
	local function hookRosieFolder(folder: Instance)
		for _, m in folder:GetChildren() do
			local okR, err = pcall(TableService.RegisterRosieBar, m)
			if not okR then warn("[TableService] RegisterRosieBar: " .. tostring(err)) end
		end
		folder.ChildAdded:Connect(function(m)
			task.wait(1) -- let the model finish replicating its children
			local okR, err = pcall(TableService.RegisterRosieBar, m)
			if not okR then warn("[TableService] RegisterRosieBar: " .. tostring(err)) end
		end)
	end
	local rosie = workspace:FindFirstChild("RosieBars")
	if rosie then
		hookRosieFolder(rosie)
	else
		local conn
		conn = workspace.ChildAdded:Connect(function(c)
			if c.Name == "RosieBars" then
				conn:Disconnect()
				task.wait(1)
				hookRosieFolder(c)
			end
		end)
	end
end

return TableService
