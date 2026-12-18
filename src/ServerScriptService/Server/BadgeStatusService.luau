-- BadgeStatusService (Agent L). Answers the GetBadgeStatus RemoteFunction for the Achievements menu.
--   GetBadgeStatus() -> Result { ok = true, data = { FirstKO = bool?, IronBelly = bool?, Daredevil = bool? } }
--   nil value = unknown (placeholder id or BadgeService error). BadgeService:UserHasBadgeAsync per badge,
--   pcall-wrapped, run in parallel. Cache: earned = forever (this server), not earned = FALSE_TTL seconds
--   (BadgeAwards may award mid-session). Calls inside MIN_INTERVAL just return the cache.
-- PUBLIC API: BadgeStatusService.GetStatus(player) -> {[key]=boolean?}
local BadgeService = game:GetService("BadgeService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local BADGE_KEYS = { "FirstKO", "IronBelly", "Daredevil" }
local FALSE_TTL = 30
local MIN_INTERVAL = 2
local CHECK_TIMEOUT = 8

local BadgeStatusService = {}

local cache: { [number]: { [string]: { v: boolean, t: number } } } = {}
local lastCall: { [Player]: number } = {}

local function snapshot(userId: number)
	local out = {}
	local c = cache[userId]
	if c then
		for key, e in c do
			out[key] = e.v
		end
	end
	return out
end

function BadgeStatusService.GetStatus(player: Player)
	local userId = player.UserId
	local c = cache[userId]
	if not c then
		c = {}
		cache[userId] = c
	end
	local now = os.clock()
	local pending = 0
	for _, key in BADGE_KEYS do
		local id = Config.Badges and Config.Badges[key]
		local e = c[key]
		local fresh = e ~= nil and (e.v == true or now - e.t < FALSE_TTL)
		if type(id) == "number" and id > 0 and not fresh then
			pending += 1
			task.spawn(function()
				local ok, has = pcall(BadgeService.UserHasBadgeAsync, BadgeService, userId, id)
				if ok and type(has) == "boolean" then
					c[key] = { v = has, t = os.clock() }
				else
					warn(("[BadgeStatusService] %s check failed: %s"):format(key, tostring(has)))
				end
				pending -= 1
			end)
		end
	end
	local t0 = os.clock()
	while pending > 0 and os.clock() - t0 < CHECK_TIMEOUT do
		task.wait(0.05)
	end
	return snapshot(userId)
end

function BadgeStatusService.Init() end

function BadgeStatusService.Start()
	local Remotes = require(Shared:WaitForChild("Remotes"))
	local rf = Remotes.GetBadgeStatus
	if not rf then
		warn("[BadgeStatusService] GetBadgeStatus remote missing")
		return
	end
	rf.OnServerInvoke = function(player)
		local now = os.clock()
		if lastCall[player] and now - lastCall[player] < MIN_INTERVAL then
			return { ok = true, data = snapshot(player.UserId) }
		end
		lastCall[player] = now
		local ok, res = pcall(BadgeStatusService.GetStatus, player)
		if not ok then
			warn("[BadgeStatusService] " .. tostring(res))
			return { ok = false, err = "Internal" }
		end
		return { ok = true, data = res }
	end
	Players.PlayerRemoving:Connect(function(player)
		lastCall[player] = nil
		cache[player.UserId] = nil
	end)
end

return BadgeStatusService
