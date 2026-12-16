-- RemoteGuard (owner: Agent A). Validation for every client -> server gameplay remote.
-- Pure checks (unit-testable with fake tables) + a per-player, per-remote rate limiter.
--
-- PUBLIC API
--   RemoteGuard.Allow(player, key, now?) -> boolean       <= Config.RemoteGuard.MAX_CALLS_PER_SECOND / 1s window
--   RemoteGuard.IsFlaskId(x) -> boolean                    integer 1..Config.Flask.COUNT
--   RemoteGuard.CheckPick(tbl, p, action, flaskId?, now?) -> (ok, err?)
--       action: "ChooseFlask" | "UseSkip" | "UseSteadyHand"
--       tbl: {state, flasks}; p: participant or nil (= not seated at that table)
--   RemoteGuard.Connect(remote, key, handler(player, ...)) -> RBXScriptConnection
--       Rate-limits then pcalls handler. Handler does its own CheckPick.
--   RemoteGuard.ConnectFunction(remoteFunction, key, handler) sets OnServerInvoke,
--       returns {ok=false, err="RateLimited"} when throttled; always returns a Result.
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Config = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Config"))

local RemoteGuard = {}

local WINDOW = 1
local history: { [any]: { [string]: { number } } } = {}

function RemoteGuard.Allow(player, key: string, now: number?): boolean
	local t = now or os.clock()
	local perPlayer = history[player]
	if not perPlayer then
		perPlayer = {}
		history[player] = perPlayer
	end
	local list = perPlayer[key]
	if not list then
		list = {}
		perPlayer[key] = list
	end
	-- drop old stamps
	local keep = 1
	for i = 1, #list do
		if t - list[i] < WINDOW then
			list[keep] = list[i]
			keep += 1
		end
	end
	for i = #list, keep, -1 do list[i] = nil end
	if #list >= Config.RemoteGuard.MAX_CALLS_PER_SECOND then
		return false
	end
	table.insert(list, t)
	return true
end

function RemoteGuard.IsFlaskId(x): boolean
	return type(x) == "number" and x == x and x % 1 == 0 and x >= 1 and x <= Config.Flask.COUNT
end

function RemoteGuard.CheckPick(tbl, p, action: string, flaskId, now: number?): (boolean, string?)
	if action ~= "ChooseFlask" and action ~= "UseSkip" and action ~= "UseSteadyHand" then
		return false, "BadAction"
	end
	if not tbl or not p then return false, "NotSeated" end
	if p.isBot then return false, "NotSeated" end
	if p.tbl ~= nil and p.tbl ~= tbl then return false, "WrongTable" end
	if tbl.state ~= "Picking" then return false, "WrongPhase" end
	if p.knockedOut or p.left then return false, "KnockedOut" end
	if p.hasPicked then return false, "AlreadyPicked" end
	local t = now or time()
	if p.pickDeadline and p.pickDeadline > 0 and t > p.pickDeadline + 0.25 then
		return false, "TooLate"
	end
	if action == "ChooseFlask" then
		if not RemoteGuard.IsFlaskId(flaskId) then return false, "BadFlaskId" end
		if tbl.flasks and not tbl.flasks[flaskId] then return false, "BadFlaskId" end
	elseif action == "UseSteadyHand" then
		if not RemoteGuard.IsFlaskId(flaskId) then return false, "BadFlaskId" end
		if (p.steadyLeft or 0) <= 0 then return false, "NoSteadyHand" end
		if p.steadyFlask ~= nil then return false, "SteadyAlreadyUsed" end
		local f = tbl.flasks and tbl.flasks[flaskId]
		if not f then return false, "BadFlaskId" end
	elseif action == "UseSkip" then
		if flaskId ~= nil then return false, "BadArgs" end
		if (p.skipsLeft or 0) <= 0 then return false, "NoSkips" end
	end
	return true, nil
end

function RemoteGuard.Connect(remote: RemoteEvent, key: string, handler)
	return remote.OnServerEvent:Connect(function(player, ...)
		if not RemoteGuard.Allow(player, key) then
			return
		end
		local ok, err = pcall(handler, player, ...)
		if not ok then
			warn(("[RemoteGuard] %s handler error: %s"):format(key, tostring(err)))
		end
	end)
end

function RemoteGuard.ConnectFunction(remote: RemoteFunction, key: string, handler)
	remote.OnServerInvoke = function(player, ...)
		if not RemoteGuard.Allow(player, key) then
			return { ok = false, err = "RateLimited" }
		end
		local ok, result = pcall(handler, player, ...)
		if not ok then
			warn(("[RemoteGuard] %s handler error: %s"):format(key, tostring(result)))
			return { ok = false, err = "Internal" }
		end
		if type(result) ~= "table" then
			return { ok = false, err = "Internal" }
		end
		return result
	end
end

function RemoteGuard._reset()
	table.clear(history)
end

function RemoteGuard.Init() end

function RemoteGuard.Start()
	Players.PlayerRemoving:Connect(function(player)
		history[player] = nil
	end)
end

return RemoteGuard
