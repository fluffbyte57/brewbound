-- LevelService (owner: Agent S). Simple player level from XP (Config.Levels / Config.LevelFromXP).
--
-- PUBLIC API
--   LevelService.ComputeMatchXP(standing, participants) -> number   (pure)
--   LevelService.AwardMatch(player, standing, participants) -> (xpGained, newLevel, leveledUp)
--       Called by RoundStateMachine at GameOver for every human (all modes; bots get nothing; aborted
--       matches award nothing). XP is committed with DataService.Update; each level reached grants
--       Config.Levels.LEVEL_UP_GLIMMER * level Glimmer via CurrencyService.Add and fires
--       Remotes.LevelUp(newLevel, glimmerReward) once. Also writes standing.xpEarned / level / leveledUp.
--   LevelService.GetLevel(player) -> number
-- Player attributes (server): Level, XP (xp into the current level), XPNext (xp needed for the next one).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local LevelService = {}

local DataService: any = nil
local CurrencyService: any = nil
local Remotes: any = nil

local function refresh(player: Player)
	if typeof(player) ~= "Instance" or not player.Parent then return end
	local profile = DataService and DataService.GetProfile(player)
	if not profile then return end
	local lv, into, need = Config.LevelFromXP(profile.xp)
	if player:GetAttribute("Level") ~= lv then player:SetAttribute("Level", lv) end
	if player:GetAttribute("XP") ~= into then player:SetAttribute("XP", into) end
	if player:GetAttribute("XPNext") ~= need then player:SetAttribute("XPNext", need) end
end
LevelService.Refresh = refresh

function LevelService.GetLevel(player): number
	local profile = DataService and DataService.GetProfile(player)
	if profile then return (Config.LevelFromXP(profile.xp)) end
	return Config.PlayerLevel(player)
end

function LevelService.ComputeMatchXP(s, participants: number?): number
	local L = Config.Levels
	if type(s) ~= "table" then return 0 end
	local xp = L.XP_MATCH + math.floor(math.max(0, tonumber(s.points) or 0) * L.XP_PER_POINT)
	if s.place == 1 and (participants or 2) >= 2 then xp += L.XP_WIN end
	if not s.knockedOut then xp += L.XP_NO_KO end
	return math.max(0, math.floor(xp))
end

function LevelService.AwardMatch(player, s, participants: number?)
	if typeof(player) ~= "Instance" or not player:IsA("Player") or not DataService then return 0, 1, false end
	local gain = LevelService.ComputeMatchXP(s, participants)
	local profile = DataService.GetProfile(player)
	if not profile or gain <= 0 then return 0, LevelService.GetLevel(player), false end
	local before = (Config.LevelFromXP(profile.xp))
	local ok = DataService.Update(player, function(p)
		p.xp = math.max(0, math.floor(tonumber(p.xp) or 0)) + gain
	end)
	if not ok then return 0, before, false end
	local after = (Config.LevelFromXP(DataService.GetProfile(player).xp))
	refresh(player)
	local reward = 0
	if after > before then
		for lv = before + 1, after do
			reward += Config.Levels.LEVEL_UP_GLIMMER * lv
		end
		if reward > 0 and CurrencyService and type(CurrencyService.Add) == "function" then
			if not CurrencyService.Add(player, reward, "LevelUp", nil, "LevelUp_" .. after) then reward = 0 end
		end
		if Remotes and Remotes.LevelUp then
			pcall(function() Remotes.LevelUp:FireClient(player, after, reward) end)
		end
	end
	if type(s) == "table" then
		s.xpEarned = gain
		s.level = after
		s.leveledUp = after > before
	end
	return gain, after, after > before
end

function LevelService.Init()
	DataService = require(script.Parent:WaitForChild("DataService"))
	CurrencyService = require(script.Parent:WaitForChild("CurrencyService"))
	local ok, r = pcall(require, Shared:WaitForChild("Remotes"))
	Remotes = ok and r or nil
end

function LevelService.Start()
	DataService.OnProfileLoaded:Connect(function(player) refresh(player) end)
	DataService.ProfileChanged:Connect(function(player) refresh(player) end)
	for _, p in Players:GetPlayers() do task.spawn(refresh, p) end
end

return LevelService
