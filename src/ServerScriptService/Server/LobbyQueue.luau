-- LobbyQueue (owner: Agent E). Queueing, Party grouping, private 5-char codes, extra tables,
-- teleport path, and the 3D leaderboard board (Workspace.LeaderboardBoard).
--
-- Remotes bound here (via RemoteGuard.ConnectFunction):
--   JoinQueue(mode)            SINGLE owner (TableService does not bind it); Party grouping + extra
--                              tables, delegates to TableService.JoinQueue / SeatPlayer.
--                              "Solo" -> RosieQueueService.Join (Rosie's Bar queue; data = QueueState).
--                              "Bots" -> TableService.JoinQueue (1 human + 3 bots, starts at once).
--   CreatePrivateTable(opts)   -> {code, tableId}; custom rules only with the VipLab pass
--   JoinByCode(code)           -> {tableId}
-- SINGLE_PLACE = true : routes into Workspace.Tables via TableService (JoinQueue / SeatPlayer /
--   ReserveTable / ReleaseTable / CreateTable). The lobby has Config.Queue.LOBBY_TABLES (3) Quick Play round
--   tables; when they are all taken, Quick Play / Ranked / Bots / Private spill to extra off-lobby tables (up to
--   Config.Queue.TABLES_PER_MATCH_SERVER tables in total), each with a clone of Workspace.Room, placed at
--   x = Table1.X + EXTRA_X0 + EXTRA_SPACING*(k-1) so clones never overlap the lobby or each other.
--   A Become Rosie player (IsHostRosie / HostWaiting) is refused everywhere with err "YouAreRosie".
-- SINGLE_PLACE = false: groups (parties kept together) are teleported with ONE TeleportAsync call
--   to Config.PlaceIds.Match with TeleportOptions.ReservedServerId = GUID and teleport data
--   {mode, rules, code}. Private codes map to a ReservedServerId in MemoryStore "BB_PrivateCodes".
-- Public API:
--   LobbyQueue.ReportScore(userId, displayName, points)  feed the session leaderboard
--   LobbyQueue.GetCodeForTable(tableId) -> string?
--   LobbyQueue.GetTop10() -> {{rank, userId, name, score}}
-- Leaderboard: DataService owns the leaderboard stores. Scores are submitted at GameOver by
--   RoundStateMachine -> DataService.RecordMatchStats -> SubmitScore("MostPoints", stats.totalPoints)
--   (flushed every 60 s). This board reads DataService.GetTop("MostPoints", 10) every 60 s (works with
--   the mock store too); falls back to session bests (TableService.OnMatchEnded) while that is empty.
--   Result mirrored to Workspace.LeaderboardBoard attribute Top10Json.
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SocialService = game:GetService("SocialService")
local TeleportService = game:GetService("TeleportService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local LobbyQueue = {}

local TableService: any = nil
local RemoteGuard: any = nil
local Remotes: any = nil

local MAX_TABLES = Config.Queue.TABLES_PER_MATCH_SERVER
local LOBBY_TABLES = Config.Queue.LOBBY_TABLES or 3
local EXTRA_X0 = Config.Queue.EXTRA_X0 or 320
local EXTRA_TABLE_SPACING = Config.Queue.EXTRA_SPACING or 240
local LEADERBOARD_REFRESH = 60

local codes: { [string]: string } = {} -- code -> tableId (single place)
local tableCode: { [string]: string } = {} -- tableId -> code
local sessionBest: { [number]: { name: string, score: number } } = {}
local nameCache: { [number]: string } = {}
local top10 = {}
local rng = Random.new()

local function result(ok: boolean, err: string?, data: any?)
	return { ok = ok, err = err, data = data }
end

local function tryRequire(name: string)
	local inst = script.Parent:FindFirstChild(name)
	if not inst then
		return nil
	end
	local ok, mod = pcall(require, inst)
	return ok and mod or nil
end

local function notify(player: Player, kind: string, text: string)
	if Remotes and Remotes.Notify then
		Remotes.Notify:FireClient(player, kind, text)
	end
end

--------------------------------------------------------------------------- table helpers
local function humansAt(tbl): number
	local n = 0
	for i = 1, Config.Table.MAX_PLAYERS do
		local p = tbl.seats[i]
		if p and not p.isBot and not p.left then
			n += 1
		end
	end
	return n
end

local function freeSeats(tbl): number
	local n = 0
	for i = 1, Config.Table.MAX_PLAYERS do
		if not tbl.seats[i] then
			n += 1
		end
	end
	return n
end

local function joinable(tbl): boolean
	return tbl.state == "Waiting" and not tbl.running
end

local function tableCount(): number
	return #TableService.GetTables()
end

-- Clone another table (TableService.CreateTable) east of Table1, on its own floor.
local function createExtraTable()
	if not TableService or type(TableService.CreateTable) ~= "function" then
		return nil
	end
	local count = tableCount()
	if count >= MAX_TABLES then
		return nil
	end
	local folder = workspace:FindFirstChild("Tables")
	local first = folder and folder:FindFirstChild("Table1")
	local base = (first and first:IsA("Model")) and first:GetPivot() or CFrame.new()
	local k = math.max(1, count - LOBBY_TABLES + 1) -- 1st, 2nd... extra table
	local cf = base + Vector3.new(EXTRA_X0 + EXTRA_TABLE_SPACING * (k - 1), 0, 0)
	local tbl = TableService.CreateTable(cf)
	-- Decor: clone the whole study (Workspace.Room incl. AlchemistStudy) around the extra table.
	local room = workspace:FindFirstChild("Room")
	if tbl and tbl.model and room and room:IsA("Model") then
		local ok = pcall(function()
			local copy = room:Clone()
			copy.Name = "Room_" .. tbl.id
			copy:PivotTo(room:GetPivot() + (cf.Position - base.Position))
			copy.Parent = workspace
		end)
		if ok then
			return tbl
		end
	end
	if tbl and tbl.model then
		local _, size = tbl.model:GetBoundingBox()
		local floor = Instance.new("Part")
		floor.Name = "LobbyFloor"
		floor.Anchored = true
		floor.Size = Vector3.new(48, 1, 48)
		floor.Material = Enum.Material.Slate
		floor.Color = Color3.fromRGB(70, 64, 72)
		local pivot = tbl.model:GetPivot()
		local bottom = pivot.Position.Y - size.Y / 2
		floor.CFrame = CFrame.new(pivot.Position.X, bottom - 0.5, pivot.Position.Z)
		local light = Instance.new("PointLight")
		light.Color = Color3.fromRGB(255, 190, 120)
		light.Range = 40
		light.Brightness = 1.5
		light.Parent = floor
		floor.Parent = tbl.model
	end
	return tbl
end

--------------------------------------------------------------------------- party / ranked
local function partyMembers(player: Player): { Player }
	local list = { player }
	local ok, partyId = pcall(function()
		return (player :: any).PartyId
	end)
	if not ok or type(partyId) ~= "string" or partyId == "" then
		return list
	end
	local ok2, members = pcall(function()
		return SocialService:GetPlayersByPartyId(partyId)
	end)
	if ok2 and type(members) == "table" then
		for _, m in members do
			if typeof(m) == "Instance" and m:IsA("Player") and m ~= player and m.Parent == Players then
				local tid = m:GetAttribute("TableId")
				if tid == nil or tid == "" then
					table.insert(list, m)
				end
			end
		end
	end
	return list
end

local function rankedAllowed(player: Player): boolean
	-- Shared rule: player (XP) level >= Config.Ranked.MIN_LEVEL (TableService.RankedAllowed).
	if TableService and type(TableService.RankedAllowed) == "function" then
		return TableService.RankedAllowed(player)
	end
	return false
end

-- Seat `members` (leader first) together at one table. Returns Result for the leader.
local function seatGroup(members: { Player }, mode: string)
	local leader = members[1]
	local need = #members
	local pick = nil
	for _, tbl in TableService.GetTables() do -- lobby round tables only (Solo bars excluded)
		if not tbl.isBar and joinable(tbl) and not tbl.locked and tbl.mode == mode and humansAt(tbl) > 0 and freeSeats(tbl) >= need then
			pick = tbl
			break
		end
	end
	if not pick then
		for _, tbl in TableService.GetTables() do
			if not tbl.isBar and joinable(tbl) and not tbl.locked and humansAt(tbl) == 0 then
				pick = tbl
				break
			end
		end
	end
	if not pick then
		pick = createExtraTable()
	end
	if not pick then
		return result(false, "TablesBusy")
	end
	if humansAt(pick) == 0 then
		pick.mode = mode
		if pick.model then
			pick.model:SetAttribute("Mode", mode)
		end
	end
	local res = TableService.SeatPlayer(leader, pick.id, nil, { bypassLock = true })
	if res.ok then
		for k = 2, #members do
			local r2 = TableService.SeatPlayer(members[k], pick.id, nil, { bypassLock = true })
			if r2.ok then
				notify(members[k], "Info", leader.DisplayName .. " brought your party to " .. pick.id)
			end
		end
	end
	return res
end

--------------------------------------------------------------------------- teleport path (SINGLE_PLACE = false)
local pending: { [string]: { { players: { Player }, since: number } } } = {}

local function teleportGroup(players: { Player }, data: any, reservedId: string?)
	if Config.IsPlaceholderId(Config.PlaceIds.Match) then
		warn("[LobbyQueue] Config.PlaceIds.Match is a placeholder; cannot teleport")
		for _, p in players do
			notify(p, "Error", "Match servers aren't set up yet.")
		end
		return false
	end
	local options = Instance.new("TeleportOptions")
	options.ReservedServerId = reservedId or HttpService:GenerateGUID(false)
	options:SetTeleportData(data)
	local ok, err = pcall(function()
		TeleportService:TeleportAsync(Config.PlaceIds.Match, players, options)
	end)
	if not ok then
		warn("[LobbyQueue] TeleportAsync failed: " .. tostring(err))
		for _, p in players do
			notify(p, "Error", "Teleport failed, please try again.")
		end
	end
	return ok
end

local function inPending(player: Player): boolean
	for _, groups in pending do
		for _, g in groups do
			if table.find(g.players, player) then
				return true
			end
		end
	end
	return false
end

local function pumpTeleportQueues()
	for mode, groups in pending do
		-- drop players who left
		for gi = #groups, 1, -1 do
			local g = groups[gi]
			for k = #g.players, 1, -1 do
				if g.players[k].Parent ~= Players then
					table.remove(g.players, k)
				end
			end
			if #g.players == 0 then
				table.remove(groups, gi)
			end
		end
		if #groups > 0 then
			local total = 0
			for _, g in groups do
				total += #g.players
			end
			local oldest = groups[1].since
			if mode == "Solo" or total >= Config.Table.MAX_PLAYERS or os.clock() - oldest >= Config.Table.MATCH_START_DELAY then
				local batch, taken = {}, 0
				local gi = 1
				while gi <= #groups do
					local g = groups[gi]
					local cap = mode == "Solo" and #g.players or Config.Table.MAX_PLAYERS
					if taken + #g.players <= cap and (mode ~= "Solo" or taken == 0) then
						for _, p in g.players do
							table.insert(batch, p)
						end
						taken += #g.players
						table.remove(groups, gi)
					else
						gi += 1
					end
				end
				if #batch > 0 then
					task.spawn(teleportGroup, batch, { mode = mode })
				end
			end
		end
	end
end

local privateMap: any = nil
local function getPrivateMap()
	if privateMap == nil then
		local ok, map = pcall(function()
			return game:GetService("MemoryStoreService"):GetHashMap("BB_PrivateCodes")
		end)
		privateMap = ok and map or false
	end
	return privateMap or nil
end

--------------------------------------------------------------------------- codes
local function generateCode(): string
	local alphabet = Config.Queue.PRIVATE_CODE_ALPHABET
	for _ = 1, 50 do
		local chars = {}
		for i = 1, Config.Queue.PRIVATE_CODE_LENGTH do
			local k = rng:NextInteger(1, #alphabet)
			chars[i] = alphabet:sub(k, k)
		end
		local code = table.concat(chars)
		if not codes[code] then
			return code
		end
	end
	return HttpService:GenerateGUID(false):gsub("-", ""):sub(1, Config.Queue.PRIVATE_CODE_LENGTH):upper()
end

local function validCode(code: any): string?
	if type(code) ~= "string" or #code ~= Config.Queue.PRIVATE_CODE_LENGTH then
		return nil
	end
	code = code:upper()
	for i = 1, #code do
		if not string.find(Config.Queue.PRIVATE_CODE_ALPHABET, code:sub(i, i), 1, true) then
			return nil
		end
	end
	return code
end

local function dropCode(tableId: string)
	local code = tableCode[tableId]
	if code then
		codes[code] = nil
		tableCode[tableId] = nil
	end
	local tbl = TableService and TableService.GetTable(tableId)
	if tbl and tbl.model then
		tbl.model:SetAttribute("PrivateCode", nil)
	end
end

local function sweepCodes()
	for tableId in table.clone(tableCode) do
		local tbl = TableService.GetTable(tableId)
		if not tbl or (not tbl.running and humansAt(tbl) == 0) or tbl.mode ~= "Private" then
			if tbl and not tbl.running and humansAt(tbl) == 0 and tbl.locked then
				TableService.ReleaseTable(tableId)
			end
			dropCode(tableId)
		end
	end
end

function LobbyQueue.GetCodeForTable(tableId: string): string?
	return tableCode[tableId]
end

--------------------------------------------------------------------------- remote handlers
local function inRunningMatch(player: Player): boolean
	local tbl, p = TableService.GetTableForPlayer(player)
	return tbl ~= nil and tbl.running == true and p ~= nil and not p.left
end

local function isRosie(player: Player): boolean
	return player:GetAttribute("IsHostRosie") == true or player:GetAttribute("HostWaiting") == true
		or (TableService and type(TableService.IsHostPlayer) == "function" and TableService.IsHostPlayer(player))
end

local function handleJoinQueue(player: Player, mode: any)
	if isRosie(player) then
		return result(false, "YouAreRosie")
	end
	if type(mode) ~= "string" or not table.find(Config.Queue.MODES, mode) then
		return result(false, "BadMode")
	end
	if mode == "Private" then
		return result(false, "UseJoinByCode")
	end
	if not Config.SINGLE_PLACE then
		if inPending(player) then
			return result(true, nil, { queued = true })
		end
		local members = (mode == "Solo" or mode == "Bots") and { player } or partyMembers(player)
		if mode == "Ranked" then
			for _, m in members do
				if not rankedAllowed(m) then
					return result(false, "RankedLocked")
				end
			end
		end
		pending[mode] = pending[mode] or {}
		table.insert(pending[mode], { players = members, since = os.clock() })
		return result(true, nil, { queued = true })
	end
	if mode == "Solo" then
		-- Rosie's Bar: one server-wide queue (Server.RosieQueueService; it falls back to a private SoloBar
		-- when Workspace.RosieBars has no valid bar). Queueing is allowed while playing elsewhere.
		local rq = tryRequire("RosieQueueService")
		if rq and type(rq.Join) == "function" then
			return rq.Join(player)
		end
	end
	if inRunningMatch(player) then
		return result(false, "InMatch")
	end
	local members = (mode == "Solo" or mode == "Bots") and { player } or partyMembers(player)
	if #members > 1 then
		if mode == "Ranked" then
			for _, m in members do
				if not rankedAllowed(m) then
					return result(false, "RankedLocked")
				end
			end
		end
		return seatGroup(members, mode)
	end
	-- Solo fallback: TableService routes to a private Solo bar (never a lobby table, never an extra table).
	-- Bots: TableService reserves a free lobby round table (extra table created below if all are busy).
	local res = TableService.JoinQueue(player, mode)
	if mode ~= "Solo" and not res.ok and res.err == "TablesBusy" and createExtraTable() then
		res = TableService.JoinQueue(player, mode)
	end
	return res
end

local function sanitizeRules(player: Player, opts: any)
	local vip = false
	local ms = tryRequire("MonetizationService")
	if ms and type(ms.HasPass) == "function" then
		local ok, has = pcall(ms.HasPass, player, "VipLab")
		vip = ok and has == true
	end
	local rules = { rounds = Config.Round.ROUNDS_PER_MATCH, specials = Config.Specials.ENABLED_DEFAULT }
	if vip and type(opts) == "table" then
		if type(opts.rounds) == "number" and table.find(Config.VipLab.ROUND_OPTIONS, opts.rounds) then
			rules.rounds = opts.rounds
		end
		if Config.VipLab.SPECIALS_TOGGLE and type(opts.specials) == "boolean" then
			rules.specials = opts.specials
		end
	end
	return rules
end

local function handleCreatePrivate(player: Player, opts: any)
	if isRosie(player) then
		return result(false, "YouAreRosie")
	end
	if opts ~= nil and type(opts) ~= "table" then
		return result(false, "BadOptions")
	end
	local rules = sanitizeRules(player, opts)
	if not Config.SINGLE_PLACE then
		local map = getPrivateMap()
		local code = generateCode()
		local reservedId = HttpService:GenerateGUID(false)
		if map then
			local ok = pcall(function()
				map:SetAsync(code, HttpService:JSONEncode({ id = reservedId, rules = rules }), 3600)
			end)
			if not ok then
				return result(false, "CodeServiceDown")
			end
		end
		task.spawn(teleportGroup, partyMembers(player), { mode = "Private", rules = rules, code = code }, reservedId)
		return result(true, nil, { code = code, tableId = "" })
	end
	if inRunningMatch(player) then
		return result(false, "InMatch")
	end
	local tableId = TableService.ReserveTable("Private", rules)
	if not tableId and createExtraTable() then
		tableId = TableService.ReserveTable("Private", rules)
	end
	if not tableId then
		return result(false, "TablesBusy")
	end
	local code = generateCode()
	codes[code] = tableId
	tableCode[tableId] = code
	local tbl = TableService.GetTable(tableId)
	if tbl and tbl.model then
		tbl.model:SetAttribute("PrivateCode", code)
	end
	local members = partyMembers(player)
	local res = TableService.SeatPlayer(player, tableId, nil, { bypassLock = true })
	if not res.ok then
		TableService.ReleaseTable(tableId)
		dropCode(tableId)
		return res
	end
	for k = 2, #members do
		TableService.SeatPlayer(members[k], tableId, nil, { bypassLock = true })
	end
	return result(true, nil, { code = code, tableId = tableId })
end

local function handleJoinByCode(player: Player, raw: any)
	if isRosie(player) then
		return result(false, "YouAreRosie")
	end
	local code = validCode(raw)
	if not code then
		return result(false, "BadCode")
	end
	if not Config.SINGLE_PLACE then
		local map = getPrivateMap()
		if not map then
			return result(false, "CodeServiceDown")
		end
		local ok, raw2 = pcall(function()
			return map:GetAsync(code)
		end)
		if not ok or type(raw2) ~= "string" then
			return result(false, "NoSuchCode")
		end
		local ok2, entry = pcall(HttpService.JSONDecode, HttpService, raw2)
		if not ok2 or type(entry) ~= "table" then
			return result(false, "NoSuchCode")
		end
		task.spawn(teleportGroup, partyMembers(player), { mode = "Private", rules = entry.rules, code = code }, entry.id)
		return result(true, nil, { tableId = "" })
	end
	local tableId = codes[code]
	if not tableId then
		return result(false, "NoSuchCode")
	end
	if inRunningMatch(player) then
		return result(false, "InMatch")
	end
	local tbl = TableService.GetTable(tableId)
	if not tbl or tbl.mode ~= "Private" then
		dropCode(tableId)
		return result(false, "NoSuchCode")
	end
	if tbl.running then
		return result(false, "MatchInProgress")
	end
	local members = partyMembers(player)
	if freeSeats(tbl) < 1 then
		return result(false, "TableFull")
	end
	local res = TableService.SeatPlayer(player, tableId, nil, { bypassLock = true })
	if res.ok then
		for k = 2, #members do
			TableService.SeatPlayer(members[k], tableId, nil, { bypassLock = true })
		end
		return result(true, nil, { tableId = tableId })
	end
	return res
end

--------------------------------------------------------------------------- leaderboard
local function nameFor(userId: number): string
	if nameCache[userId] then
		return nameCache[userId]
	end
	local p = Players:GetPlayerByUserId(userId)
	if p then
		nameCache[userId] = p.DisplayName
		return p.DisplayName
	end
	local ok, n = pcall(function()
		return Players:GetNameFromUserIdAsync(userId)
	end)
	nameCache[userId] = ok and n or ("Alchemist " .. userId)
	return nameCache[userId]
end

function LobbyQueue.ReportScore(userId: number, displayName: string?, points: number)
	if type(userId) ~= "number" or userId <= 0 or type(points) ~= "number" then
		return
	end
	local cur = sessionBest[userId]
	if not cur or points > cur.score then
		sessionBest[userId] = { name = displayName or nameFor(userId), score = math.floor(points) }
	end
end

function LobbyQueue.GetTop10()
	return top10
end

local function renderBoard(source: string)
	local board = workspace:FindFirstChild("LeaderboardBoard")
	if not board then
		return
	end
	local ok, enc = pcall(HttpService.JSONEncode, HttpService, top10)
	if ok then
		board:SetAttribute("Top10Json", enc)
	end
	local display = board:FindFirstChild("Display", true)
	local bg = display and display:FindFirstChildOfClass("Frame")
	if not bg then
		return
	end
	local src = bg:FindFirstChild("Source")
	if src then
		src.Text = source
	end
	local rows = bg:FindFirstChild("Rows")
	if not rows then
		return
	end
	for i = 1, 10 do
		local row = rows:FindFirstChild("Row" .. i)
		if row then
			local e = top10[i]
			local nameLabel = row:FindFirstChild("Name")
			local score = row:FindFirstChild("Score")
			if nameLabel then
				nameLabel.Text = e and e.name or "-"
			end
			if score then
				score.Text = e and tostring(e.score) or ""
			end
		end
	end
end

local function refreshLeaderboard()
	local list = {}
	local source = "This server's best matches"
	local Data = tryRequire("DataService")
	if Data and type(Data.GetTop) == "function" then
		local ok, top = pcall(Data.GetTop, "MostPoints", 10)
		if ok and type(top) == "table" and #top > 0 then
			for i, entry in top do
				local uid = tonumber(entry.userId)
				table.insert(list, {
					rank = i,
					userId = uid or 0,
					name = (uid and uid > 0) and nameFor(uid) or "?",
					score = math.floor(tonumber(entry.value) or 0),
				})
			end
			source = Config.USE_MOCK_DATASTORE and "Total points (test store)" or "Total points, all servers"
		end
	end
	if #list == 0 then
		for uid, e in sessionBest do
			table.insert(list, { userId = uid, name = e.name, score = e.score })
		end
		table.sort(list, function(a, b)
			return a.score > b.score
		end)
		for i = #list, 11, -1 do
			table.remove(list, i)
		end
		for i, e in list do
			e.rank = i
		end
	end
	top10 = list
	renderBoard(source)
end

--------------------------------------------------------------------------- lifecycle
function LobbyQueue.Init()
	TableService = tryRequire("TableService")
	RemoteGuard = tryRequire("RemoteGuard")
	local ok, r = pcall(require, Shared:WaitForChild("Remotes"))
	Remotes = ok and r or nil
end

local function bind(remote: RemoteFunction?, key: string, handler)
	if not remote then
		return
	end
	if RemoteGuard and type(RemoteGuard.ConnectFunction) == "function" then
		RemoteGuard.ConnectFunction(remote, key, handler)
	else
		remote.OnServerInvoke = function(player, ...)
			local ok, res = pcall(handler, player, ...)
			return (ok and type(res) == "table") and res or result(false, "Internal")
		end
	end
end

function LobbyQueue.Start()
	if not TableService or type(TableService.SeatPlayer) ~= "function" then
		warn("[LobbyQueue] TableService API unavailable; queue disabled")
		return
	end
	if Remotes then
		-- Single owner of these three RemoteFunctions (TableService no longer binds JoinQueue).
		bind(Remotes.JoinQueue, "JoinQueue", handleJoinQueue)
		bind(Remotes.CreatePrivateTable, "CreatePrivateTable", handleCreatePrivate)
		bind(Remotes.JoinByCode, "JoinByCode", handleJoinByCode)
	end

	if TableService.OnMatchEnded and type(TableService.OnMatchEnded.Connect) == "function" then
		TableService.OnMatchEnded:Connect(function(_tableId, standings)
			if type(standings) ~= "table" then
				return
			end
			for _, st in standings do
				if type(st) == "table" then
					LobbyQueue.ReportScore(st.userId, st.displayName, tonumber(st.points) or 0)
				end
			end
			task.defer(refreshLeaderboard)
		end)
	end

	task.spawn(function()
		local lbClock = LEADERBOARD_REFRESH
		while true do
			local ok, err = pcall(function()
				if Config.SINGLE_PLACE then
					sweepCodes()
				else
					pumpTeleportQueues()
				end
				if lbClock >= LEADERBOARD_REFRESH then
					lbClock = 0
					refreshLeaderboard()
				end
			end)
			if not ok then
				warn("[LobbyQueue] loop error: " .. tostring(err))
			end
			task.wait(2)
			lbClock += 2
		end
	end)
end

return LobbyQueue
