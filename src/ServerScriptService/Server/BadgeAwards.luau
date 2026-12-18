-- BadgeAwards. Awards the Brewbound badges (IDs in Config.Badges).
--   FirstKO   : the player is knocked out for the first time (GaugeService.OnKnockout).
--   IronBelly : the player finishes a match (not aborted) without being knocked out.
--   Daredevil : the player drinks Config.Badges.DAREDEVIL_DOUBLES Double flasks in one match.
-- RoundStateMachine calls BadgeAwards.OnMatchFinished(participant, standing) for each human.
-- Placeholder IDs (0) are skipped. Awards are fire-and-forget and never block gameplay.
local BadgeService = game:GetService("BadgeService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local Config = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Config"))

local BadgeAwards = {}

local awarded: { [number]: { [string]: boolean } } = {} -- userId -> badgeKey -> true (this server)

function BadgeAwards.Award(player: Player?, key: string)
	local id = Config.Badges[key]
	if not player or typeof(player) ~= "Instance" or not player.Parent then return end
	if type(id) ~= "number" or id <= 0 then return end
	local seen = awarded[player.UserId]
	if not seen then
		seen = {}
		awarded[player.UserId] = seen
	end
	if seen[key] then return end
	seen[key] = true
	task.spawn(function()
		local okHas, has = pcall(BadgeService.UserHasBadgeAsync, BadgeService, player.UserId, id)
		if okHas and has then return end
		local ok, err = pcall(BadgeService.AwardBadge, BadgeService, player.UserId, id)
		if not ok then
			seen[key] = nil -- allow a retry later this session
			warn(("[BadgeAwards] %s for %d failed: %s"):format(key, player.UserId, tostring(err)))
		end
	end)
end

local function isHuman(p): boolean
	-- A human Rosie (Become Rosie, p.isHostPlayer) never earns badges.
	return p ~= nil and not p.isBot and not p.isHostPlayer and p.player ~= nil and typeof(p.player) == "Instance"
end

function BadgeAwards.OnMatchFinished(p, standing)
	if not isHuman(p) or p.left then return end
	local knockedOut = (standing and standing.knockedOut) or p.knockedOut
	if not knockedOut then
		BadgeAwards.Award(p.player, "IronBelly")
	end
	if (p.doublesDrunk or 0) >= (Config.Badges.DAREDEVIL_DOUBLES or 5) then
		BadgeAwards.Award(p.player, "Daredevil")
	end
end

function BadgeAwards.Init() end

function BadgeAwards.Start()
	local GaugeService = require(ServerScriptService.Server.GaugeService)
	GaugeService.OnKnockout:Connect(function(p)
		if isHuman(p) then BadgeAwards.Award(p.player, "FirstKO") end
	end)
	game:GetService("Players").PlayerRemoving:Connect(function(player)
		awarded[player.UserId] = nil
	end)
end

return BadgeAwards
