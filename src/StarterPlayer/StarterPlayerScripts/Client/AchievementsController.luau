-- AchievementsController (Agent L). Fills LobbyGui.Root.AchievementsSheet (opened from the lobby rail):
-- the three badges from Config.Badges with earned / locked state (server: GetBadgeStatus RemoteFunction,
-- Server.BadgeStatusService) and simple profile stats (matches, wins, best score).
-- PUBLIC API: AchievementsController.Open(), Close(), IsOpen(), Refresh()
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Theme = require(Shared:WaitForChild("Theme"))

local C = Theme.Color
local player = Players.LocalPlayer

local AchievementsController = {}

local BADGES = {
	{ key = "FirstKO", icon = "💫", name = "First Knockout", desc = "Get knocked out for the very first time." },
	{ key = "IronBelly", icon = "🛡️", name = "Iron Belly", desc = "Finish a match without being knocked out." },
	{
		key = "Daredevil",
		icon = "🔥",
		name = "Daredevil",
		desc = ("Drink %d Double flasks in one match."):format(Config.Badges.DAREDEVIL_DOUBLES or 5),
	},
}

local Remotes: any = nil
local sheet: Frame? = nil
local rows: { [string]: Frame } = {}
local status: { [string]: boolean } = {}
local fetching = false

local function lobby(): any
	local ok, mod = pcall(require, script.Parent:WaitForChild("LobbyUIController"))
	return ok and mod or nil
end

local function setStatus(row: Frame, state: boolean?)
	local pill = row:FindFirstChild("Status") :: Frame
	local text = pill and pill:FindFirstChild("Text") :: TextLabel
	local medal = row:FindFirstChild("Medal") :: Frame
	local stroke = medal and medal:FindFirstChildOfClass("UIStroke")
	if state == true then
		text.Text = "Earned ✓"
		text.TextColor3 = C.White
		pill.BackgroundColor3 = C.Pink
		pill.BackgroundTransparency = 0
		medal.BackgroundColor3 = C.Rose
		medal.Icon.TextTransparency = 0
		if stroke then
			stroke.Color = C.PinkSoft
			stroke.Transparency = 0
		end
	else
		text.Text = state == false and "Locked" or (fetching and "..." or "Locked")
		text.TextColor3 = C.Muted
		pill.BackgroundColor3 = C.Ink
		pill.BackgroundTransparency = 0.25
		medal.BackgroundColor3 = C.Ink
		medal.Icon.TextTransparency = 0.55
		if stroke then
			stroke.Color = C.Pink
			stroke.Transparency = 0.7
		end
	end
end

local function renderStats()
	if not sheet then
		return
	end
	local L = lobby()
	local view = L and type(L.GetProfile) == "function" and L.GetProfile() or nil
	local s = type(view) == "table" and type(view.stats) == "table" and view.stats or {}
	local box = sheet:FindFirstChild("Body") and sheet.Body:FindFirstChild("Stats")
	if not box then
		return
	end
	box.Matches.Value.Text = tostring(math.floor(tonumber(s.matches) or 0))
	box.Wins.Value.Text = tostring(math.floor(tonumber(s.wins) or 0))
	box.Best.Value.Text = tostring(math.floor(tonumber(s.bestPoints) or 0))
end

local function render()
	for _, b in BADGES do
		local row = rows[b.key]
		if row then
			setStatus(row, status[b.key])
		end
	end
	renderStats()
end

function AchievementsController.Refresh()
	if fetching or not Remotes or not Remotes.GetBadgeStatus then
		render()
		return
	end
	fetching = true
	render()
	task.spawn(function()
		local ok, res = pcall(Remotes.GetBadgeStatus.InvokeServer, Remotes.GetBadgeStatus)
		fetching = false
		if ok and type(res) == "table" and res.ok and type(res.data) == "table" then
			for _, b in BADGES do
				local v = res.data[b.key]
				if type(v) == "boolean" then
					status[b.key] = v
				end
			end
		end
		render()
	end)
end

function AchievementsController.IsOpen(): boolean
	return sheet ~= nil and sheet.Visible
end

function AchievementsController.Open()
	local L = lobby()
	if L and type(L.ShowSheet) == "function" then
		L.ShowSheet("AchievementsSheet")
	elseif sheet then
		sheet.Visible = true
	end
	AchievementsController.Refresh()
end

function AchievementsController.Close()
	local L = lobby()
	if L and type(L.CloseSheets) == "function" then
		L.CloseSheets()
	elseif sheet then
		sheet.Visible = false
	end
end

function AchievementsController.Init()
	Remotes = require(Shared:WaitForChild("Remotes"))
end

function AchievementsController.Start()
	task.spawn(function()
		local pg = player:WaitForChild("PlayerGui")
		local lg = pg:WaitForChild("LobbyGui", 20)
		local root = lg and lg:WaitForChild("Root", 10)
		sheet = root and root:WaitForChild("AchievementsSheet", 10) :: Frame?
		if not sheet then
			warn("[AchievementsController] AchievementsSheet missing")
			return
		end
		local body = sheet:WaitForChild("Body")
		local template = sheet:WaitForChild("RowTemplate") :: Frame
		for i, b in BADGES do
			local row = template:Clone()
			row.Name = b.key
			row.LayoutOrder = i
			row.Visible = true
			;(row:FindFirstChild("Name") :: TextLabel).Text = b.name
			;(row:FindFirstChild("Desc") :: TextLabel).Text = b.desc
			row.Medal.Icon.Text = b.icon
			row.Parent = body
			rows[b.key] = row
		end
		local L = lobby()
		if L and L.ProfileChanged then
			L.ProfileChanged:Connect(function()
				if AchievementsController.IsOpen() then
					renderStats()
				end
			end)
		end
		render()
	end)
end

return AchievementsController
