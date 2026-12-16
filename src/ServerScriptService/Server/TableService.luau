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
-- Start rules: Solo starts at once. Otherwise: full (6 humans) = now; 2+ humans = 15 s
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
local VALID_MODES = { Casual = true, Ranked = true, Solo = true, Private = true }

local tables: { [string]: any } = {}
local order: { string } = {}
local seatOf: { [Player]: any } = {} -- player -> participant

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
		if p and not p.isBot and not p.left then table.insert(list, p) end
	end
	return list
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
	if not (p and p.isBot) then
		GaugeService.ClearAttributes(seat, true)
	end
	local prompt = seat:FindFirstChild("SeatPrompt")
	if prompt then
		prompt.Enabled = (p == nil) and tbl.state == "Waiting" and not tbl.locked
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
	local tbl = {
		id = id,
		model = model,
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
		locked = false,
		countdownToken = 0,
		matchId = "",
	}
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

local function clearPlayerAttrs(player: Player)
	setPlayerAttrs(player, "", 0)
	for _, k in { "Gauge", "GaugeCap", "Points", "KnockedOut", "SkipsLeft", "SteadyLeft", "HasPicked",
		"PickEndsAt", "NextSpecialSlot", "SteadyFlask", "ActiveEffect" } do
		player:SetAttribute(k, nil)
	end
end

local scheduleStart -- forward

function TableService.SeatPlayer(player: Player, tableId: string, seatIndex: number?, opts)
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
		updateSeatAttrs(tbl, p.seatIndex)
		if not tbl.running then
			if #humans(tbl) == 0 then
				tbl.countdownToken += 1
				tbl.locked = false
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
	local count = 0
	for i = 1, Config.Table.MAX_PLAYERS do
		if tbl.seats[i] then count += 1 end
	end
	local botN = 0
	local personalities = Config.Table.BOT_PERSONALITIES
	for i = 1, Config.Table.MAX_PLAYERS do
		if count >= FILL_TO then break end
		if not tbl.seats[i] then
			botN += 1
			count += 1
			tbl.seats[i] = GaugeService.NewParticipant({
				player = nil,
				userId = -i,
				seatIndex = i,
				isBot = true,
				personality = personalities[((botN - 1) % #personalities) + 1],
				displayName = Config.Table.BOT_NAMES[i] or ("Apprentice " .. i),
				seatInstance = seatPart(tbl, i),
				tbl = tbl,
			})
		end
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
		if p and p.isBot then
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
		for _, p in res.stayers or {} do stay[p] = true end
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
			tbl.locked = false
			tbl.mode = tbl.defaultMode
			broadcastWaiting(tbl, 0)
		end
	end)
end

scheduleStart = function(tbl)
	if tbl.running then return end
	local hs = #humans(tbl)
	if hs == 0 then return end
	if tbl.mode == "Solo" or hs >= Config.Table.MAX_PLAYERS then
		startMatch(tbl)
		return
	end
	local delay = (hs >= 2) and Config.Table.MATCH_START_DELAY or SOLO_FALLBACK_DELAY
	-- Countdown restarts only when the human count changes to 2 (or the first player sits).
	if tbl.countdownHumans == hs or (hs > 2 and tbl.countdownHumans and tbl.countdownHumans >= 2) then
		tbl.countdownHumans = hs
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
-- Ranked gate: level = Config.LevelFromUpgrades (sum of upgrade levels), shared with the client.
function TableService.RankedAllowed(player: Player): boolean
	local us = script.Parent:FindFirstChild("UpgradeService")
	local ok, mod = pcall(require, us)
	if ok and mod and type(mod.GetLevels) == "function" then
		local ok2, lv = pcall(mod.GetLevels, player)
		if ok2 and type(lv) == "table" then
			return Config.IsRankedUnlocked(lv)
		end
	end
	return false
end

function TableService.JoinQueue(player: Player, mode)
	if type(mode) ~= "string" or not VALID_MODES[mode] then return result(false, "BadMode") end
	if mode == "Private" then return result(false, "UseJoinByCode") end
	local current = seatOf[player]
	if current and current.tbl and current.tbl.running and not current.left then
		return result(false, "InMatch")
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
	if mode ~= "Solo" then
		for _, id in order do
			local tbl = tables[id]
			if tbl.state == "Waiting" and not tbl.running and not tbl.locked and tbl.mode == mode
				and #humans(tbl) > 0 and free(tbl) then
				pick = tbl
				break
			end
		end
	end
	if not pick then
		for _, id in order do
			local tbl = tables[id]
			if tbl.state == "Waiting" and not tbl.running and not tbl.locked and #humans(tbl) == 0 then
				pick = tbl
				break
			end
		end
	end
	if not pick then return result(false, "TablesBusy") end
	if #humans(pick) == 0 then
		pick.mode = mode
		pick.locked = (mode == "Solo")
		if pick.model then pick.model:SetAttribute("Mode", mode) end
	end
	return TableService.SeatPlayer(player, pick.id, nil, { bypassLock = true })
end

function TableService.ReserveTable(mode, rules)
	if type(mode) ~= "string" or not VALID_MODES[mode] then return nil end
	for _, id in order do
		local tbl = tables[id]
		if tbl.state == "Waiting" and not tbl.running and not tbl.locked and #humans(tbl) == 0 then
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
	if not tbl or tbl.running then return end
	tbl.locked = false
	tbl.mode = tbl.defaultMode
	if tbl.model then tbl.model:SetAttribute("Mode", tbl.mode) end
	refreshAllSeats(tbl)
end

function TableService.GetTable(tableId) return tables[tableId] end
function TableService.GetTables()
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
			if not prompt then
				prompt = Instance.new("ProximityPrompt")
				prompt.Name = "SeatPrompt"
				prompt.ActionText = "Take Seat"
				prompt.ObjectText = "Brewbound Table"
				prompt.HoldDuration = 0
				prompt.MaxActivationDistance = 10
				prompt.RequiresLineOfSight = false
				prompt.Parent = seat
			end
			prompt.Triggered:Connect(function(player)
				if not RemoteGuard.Allow(player, "SeatPrompt") then return end
				local res = TableService.SeatPlayer(player, tbl.id, i)
				if not res.ok then
					local r = remotes()
					if r and r.Notify then r.Notify:FireClient(player, "Error", "Can't sit: " .. tostring(res.err)) end
				end
			end)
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
	if not m:FindFirstChild("Host") then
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
		if seatOf[player] then TableService.LeaveTable(player) end
	end)
	for _, p in Players:GetPlayers() do
		if p:GetAttribute("TableId") == nil then setPlayerAttrs(p, "", 0) end
	end
	Players.PlayerAdded:Connect(function(player)
		setPlayerAttrs(player, "", 0)
	end)
	for _, tbl in TableService.GetTables() do
		broadcastWaiting(tbl, 0)
	end
end

return TableService
