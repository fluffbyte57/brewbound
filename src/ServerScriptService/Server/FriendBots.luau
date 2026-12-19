-- FriendBots (owner: Lead). Round-table bots wear the avatars and display names of the seated human's
-- Roblox friends. Everything is prefetched when a player joins (friends list + avatar models built off-screen),
-- so filling bots at match start never yields. Falls back to the normal apprentices when the player has no
-- friends, the lookups fail, or the cache isn't ready yet.
--
-- PUBLIC API
--   FriendBots.Take(player, n) -> { {userId, displayName, model} }   up to n distinct friends (model = a fresh
--       clone, caller parents/destroys it). Rotates through the cached friends so rematches vary.
--   Config.FriendBots { ENABLED, CACHE_SIZE, FETCH_PAGES }
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Config = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Config"))

local FriendBots = {}

local cache: { [number]: { { userId: number, displayName: string, model: Model } } } = {}
local cursor: { [number]: number } = {}

local function cfg()
	return Config.FriendBots or { ENABLED = true, CACHE_SIZE = 6, FETCH_PAGES = 2 }
end

local function stripScripts(model: Instance)
	for _, d in model:GetDescendants() do
		if d:IsA("BaseScript") then
			d:Destroy()
		end
	end
end

local function prefetch(player: Player)
	if not cfg().ENABLED then return end
	local userId = player.UserId
	if userId <= 0 then return end
	local friends = {}
	local ok, pages = pcall(function()
		return Players:GetFriendsAsync(userId)
	end)
	if not ok or not pages then return end
	for _ = 1, cfg().FETCH_PAGES do
		local okPage, page = pcall(function()
			return pages:GetCurrentPage()
		end)
		if not okPage or type(page) ~= "table" then break end
		for _, f in page do
			if type(f) == "table" and type(f.Id) == "number" and f.Id > 0 then
				-- skip deleted / moderated accounts ("Account Deleted", "[ Content Deleted ]")
				local label = string.lower(tostring(f.DisplayName or "") .. " " .. tostring(f.Username or ""))
				if not (string.find(label, "deleted", 1, true) or string.find(label, "banned", 1, true)) then
					table.insert(friends, f)
				end
			end
		end
		if pages.IsFinished then break end
		if not pcall(function() pages:AdvanceToNextPageAsync() end) then break end
	end
	if #friends == 0 then return end
	-- shuffle, then build up to CACHE_SIZE avatar models
	local rng = Random.new()
	for i = #friends, 2, -1 do
		local j = rng:NextInteger(1, i)
		friends[i], friends[j] = friends[j], friends[i]
	end
	local list = {}
	for _, f in friends do
		if #list >= cfg().CACHE_SIZE or not player.Parent then break end
		local okModel, model = pcall(function()
			local desc = Players:GetHumanoidDescriptionFromUserIdAsync(f.Id)
			return Players:CreateHumanoidModelFromDescriptionAsync(desc, Enum.HumanoidRigType.R15)
		end)
		if okModel and typeof(model) == "Instance" and model:IsA("Model") then
			stripScripts(model)
			local name = (type(f.DisplayName) == "string" and f.DisplayName ~= "") and f.DisplayName or tostring(f.Username or "Friend")
			model.Name = "Friend_" .. f.Id
			table.insert(list, { userId = f.Id, displayName = name, model = model })
		end
	end
	if player.Parent and #list > 0 then
		cache[userId] = list
		cursor[userId] = 0
	else
		for _, e in list do e.model:Destroy() end
	end
end

function FriendBots.Take(player: Player?, n: number)
	local out = {}
	if not player or not cfg().ENABLED then return out end
	local list = cache[player.UserId]
	if not list or #list == 0 then return out end
	local c = cursor[player.UserId] or 0
	for k = 1, math.min(n, #list) do
		local e = list[((c + k - 1) % #list) + 1]
		table.insert(out, { userId = e.userId, displayName = e.displayName, model = e.model:Clone() })
	end
	cursor[player.UserId] = (c + math.min(n, #list)) % #list
	return out
end

function FriendBots.Init() end

function FriendBots.Start()
	Players.PlayerAdded:Connect(function(p)
		task.spawn(prefetch, p)
	end)
	for _, p in Players:GetPlayers() do
		task.spawn(prefetch, p)
	end
	Players.PlayerRemoving:Connect(function(p)
		local list = cache[p.UserId]
		cache[p.UserId] = nil
		cursor[p.UserId] = nil
		if list then
			for _, e in list do e.model:Destroy() end
		end
	end)
end

return FriendBots
