-- LevelUIController (Agent U). Level-up celebration popup (runtime ScreenGui "LevelGui", top centre).
-- Listens to RemoteEvent LevelUp(newLevel, glimmerReward) (looked up by name in Shared.RemoteInstances, polled, so it
-- tolerates the remote not existing yet). The lobby badge lives in LobbyUIController; "+XP" on the results card lives
-- in KnockoutUIController. Player attributes from the server: Level, XP (into level), XPNext (needed for next).
-- PUBLIC API
--   LevelUIController.Show(level, glimmer?)   show the popup (also used by the debug attribute)
--   LevelUIController.Level() -> number?      current player level (attribute "Level")
-- Debug: LocalPlayer attribute DebugLevelUp = number -> popup for that level (reward = Config.Levels.LEVEL_UP_GLIMMER x lv).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Theme = require(Shared:WaitForChild("Theme"))
local U = require(script.Parent:WaitForChild("TableUIController"):WaitForChild("UIUtil"))
local Kit = require(script.Parent:WaitForChild("LobbyUIController"):WaitForChild("LobbyKit"))

local C = Theme.Color
local player = Players.LocalPlayer

local LevelUIController = {}

local gui: ScreenGui
local R: { [string]: any } = {}
local ready = false
local token = 0
local queue: { { number } } = {}
local showing = false

function LevelUIController.Level(): number?
	return tonumber(player:GetAttribute("Level"))
end

local function build()
	local old = U.PlayerGui():FindFirstChild("LevelGui")
	if old then
		old:Destroy()
	end
	gui = U.New("ScreenGui", {
		Name = "LevelGui",
		ResetOnSpawn = false,
		DisplayOrder = 28,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		Enabled = false,
		Parent = U.PlayerGui(),
	})
	local card = U.New("Frame", {
		Name = "Card",
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(0.5, 0, 0, 16),
		Size = UDim2.fromOffset(380, 132),
		BackgroundColor3 = C.Ink,
		BackgroundTransparency = 0.06,
		Parent = gui,
	}, { U.Corner(UDim.new(0, 22)) })
	U.New("UIStroke", { Color = C.Pink, Thickness = 2.5, Transparency = 0.1, Parent = card })
	U.New("UIGradient", { Rotation = 90, Color = ColorSequence.new(C.Plum, C.Ink), Parent = card })
	R.scale = U.New("UIScale", { Parent = card })
	R.card = card
	local badge = U.New("Frame", {
		Name = "Badge",
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.new(0, 18, 0.5, 0),
		Size = UDim2.fromOffset(96, 96),
		BackgroundColor3 = C.Pink,
		Parent = card,
	}, { U.Corner(UDim.new(1, 0)) })
	U.New("UIStroke", { Color = C.PinkSoft, Thickness = 3, Transparency = 0.1, Parent = badge })
	U.Label({
		Name = "Lv",
		Position = UDim2.new(0, 0, 0, 14),
		Size = UDim2.new(1, 0, 0, 18),
		FontFace = Theme.Font.Bold,
		TextSize = 15,
		Text = "LV",
		Parent = badge,
	})
	R.num = U.Label({
		Name = "Num",
		Position = UDim2.new(0, 0, 0, 30),
		Size = UDim2.new(1, 0, 0, 50),
		FontFace = Theme.Font.Title,
		TextSize = 46,
		Text = "2",
		Parent = badge,
	})
	R.badgeScale = U.New("UIScale", { Parent = badge })
	U.Label({
		Name = "Title",
		Position = UDim2.new(0, 132, 0, 22),
		Size = UDim2.new(1, -148, 0, 44),
		FontFace = Theme.Font.Title,
		TextSize = 38,
		TextColor3 = C.Pink,
		TextXAlignment = Enum.TextXAlignment.Left,
		Text = "Level up!",
		Parent = card,
	})
	R.reward = U.Label({
		Name = "Reward",
		Position = UDim2.new(0, 132, 0, 70),
		Size = UDim2.new(1, -148, 0, 24),
		FontFace = Theme.Font.Bold,
		TextSize = 18,
		TextColor3 = C.White,
		TextXAlignment = Enum.TextXAlignment.Left,
		Text = "",
		Parent = card,
	})
	R.note = U.Label({
		Name = "Note",
		Position = UDim2.new(0, 132, 0, 96),
		Size = UDim2.new(1, -148, 0, 18),
		FontFace = Theme.Font.Body,
		TextSize = 13,
		TextColor3 = C.Muted,
		TextXAlignment = Enum.TextXAlignment.Left,
		Text = "",
		Parent = card,
	})
	Kit.Register(gui)
end

local function play(level: number, glimmer: number?)
	showing = true
	token += 1
	local tok = token
	R.num.Text = tostring(level)
	R.reward.Text = (glimmer and glimmer > 0) and string.format("+%s ✨ Glimmer", Kit.Comma(glimmer)) or "Nice brewing!"
	local minRanked = Config.Ranked and Config.Ranked.MIN_LEVEL or 5
	R.note.Text = level == minRanked and "Ranked is now unlocked!" or string.format("Keep playing to reach Lv %d", level + 1)
	gui.Enabled = true
	local reduced = Kit.ReducedMotion()
	R.card.Position = reduced and UDim2.new(0.5, 0, 0, 16) or UDim2.new(0.5, 0, 0, -160)
	Kit.Tween(R.card, 0.45, { Position = UDim2.new(0.5, 0, 0, 16) }, Enum.EasingStyle.Back)
	R.badgeScale.Scale = reduced and 1 or 0.4
	task.delay(0.2, function()
		Kit.Tween(R.badgeScale, 0.5, { Scale = 1 }, Enum.EasingStyle.Elastic)
	end)
	U.Sfx("Chime", 1.3)
	task.delay(3.8, function()
		if tok ~= token then
			return
		end
		Kit.Tween(R.card, 0.35, { Position = UDim2.new(0.5, 0, 0, -160) })
		task.wait(Kit.ReducedMotion() and 0 or 0.4)
		if tok == token then
			gui.Enabled = false
			showing = false
			local nxt = table.remove(queue, 1)
			if nxt then
				play(nxt[1], nxt[2])
			end
		end
	end)
end

function LevelUIController.Show(level: number, glimmer: number?)
	if not ready or type(level) ~= "number" then
		return
	end
	if showing then
		table.insert(queue, { level, glimmer })
		return
	end
	play(math.floor(level), tonumber(glimmer))
end

function LevelUIController.Start()
	task.spawn(function()
		build()
		ready = true
		player:GetAttributeChangedSignal("DebugLevelUp"):Connect(function()
			local lv = player:GetAttribute("DebugLevelUp")
			if type(lv) == "number" and lv > 0 then
				local L = (Config :: any).Levels
				local per = (type(L) == "table" and tonumber(L.LEVEL_UP_GLIMMER)) or 25
				LevelUIController.Show(lv, per * lv)
			end
		end)
		local i = 0
		while true do
			local folder = Shared:FindFirstChild("RemoteInstances")
			local r = folder and folder:FindFirstChild("LevelUp")
			if r and r:IsA("RemoteEvent") then
				r.OnClientEvent:Connect(function(newLevel, reward)
					LevelUIController.Show(tonumber(newLevel) or 0, tonumber(reward))
				end)
				break
			end
			i += 1
			task.wait(i < 60 and 1 or 5)
		end
	end)
end

return LevelUIController
