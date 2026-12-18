-- Client.SpectateController (owner: Agent D, client feel)
-- When the local player is KnockedOut: cycle living seats' first-person views (their CamPoints),
-- plus a host-cam overview and the host's view. Floating emoji reactions via SpectateReaction /
-- SpectateReactionBroadcast; Cheer gives the watched living player +1 s (server-validated).
-- EffectsController calls Begin() after the KO replay; a fallback starts it 4.5 s after KnockedOut.
--
-- Controls (runtime InputContext "BrewSpectateContext", enabled only while spectating):
--   Prev: Q / Left / DPadLeft / L1     Next: E / Right / DPadRight / R1
--   Overview toggle: O / ButtonY        Cheer: C / ButtonX
--   Reactions: keys 1..6 (Config.Spectate.REACTIONS order), DPadUp = Clap, DPadDown = Laugh
--   Touch: horizontal swipe = prev/next (plus API below for on-screen buttons)
--
-- PUBLIC API (for KnockoutGui / spectate UI, Agent E):
--   SpectateController.Begin(), End(), IsActive()
--   SpectateController.Next(), Prev(), ToggleOverview(), ShowOverview(), ShowHost()
--   SpectateController.GetTarget() -> {kind="seat"|"overview"|"host", seatIndex?, userId?, displayName}
--   SpectateController.GetTargets() -> {target}
--   SpectateController.SendReaction(name) -> boolean   name in Config.Spectate.REACTIONS
--   SpectateController.Cheer() -> boolean               cheer current seat target (1/round client-side)
--   SpectateController.ReactionEmoji : {[name]: string}
--   SpectateController.TargetChanged : RBXScriptSignal(target)
--   SpectateController.ActiveChanged : RBXScriptSignal(active)
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local Debris = game:GetService("Debris")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local SpectateController = {}

local REACTIONS = Config.Spectate.REACTIONS
local REACTION_COOLDOWN = 0.4
local SWIPE_PIXELS = 80
local FALLBACK_BEGIN_DELAY = 4.5

SpectateController.ReactionEmoji = {
	Laugh = "\u{1F602}",
	Gasp = "\u{1F62E}",
	Clap = "\u{1F44F}",
	Skull = "\u{1F480}",
	Heart = "\u{2764}\u{FE0F}",
	Fire = "\u{1F525}",
}

local targetChanged = Instance.new("BindableEvent")
SpectateController.TargetChanged = targetChanged.Event
local activeChanged = Instance.new("BindableEvent")
SpectateController.ActiveChanged = activeChanged.Event

local player: Player? = nil
local Remotes = nil
local context: InputContext? = nil
local active = false
local targets = {}
local current = nil
local lastNonOverview = nil
local lastReactionAt = 0
local cheeredRound = -1
local currentRound = 0

local function mod(name: string)
	local inst = script.Parent:FindFirstChild(name)
	if not inst then return nil end
	local ok, m = pcall(require, inst)
	return ok and m or nil
end

------------------------------------------------------------------------
-- Targets
------------------------------------------------------------------------
local function seatAlive(seatIndex: number, userId: number): boolean
	if userId > 0 then
		local p = Players:GetPlayerByUserId(userId)
		return p ~= nil and p:GetAttribute("KnockedOut") ~= true
	end
	local Cam = mod("CameraController")
	local t = Cam and Cam.GetTableModel()
	local seat = t and t:FindFirstChild("Seat" .. seatIndex)
	return not (seat and seat:GetAttribute("KnockedOut") == true)
end

-- Pure-ish: build ordered target list from TableState seats (excluding self and KO'd seats).
function SpectateController.BuildTargets(seats: { any }?, selfUserId: number?, isAlive: ((number, number) -> boolean)?)
	local list = {}
	local sorted = {}
	for _, s in seats or {} do table.insert(sorted, s) end
	table.sort(sorted, function(a, b) return a.seatIndex < b.seatIndex end)
	for _, s in sorted do
		if s.userId ~= selfUserId and (isAlive == nil or isAlive(s.seatIndex, s.userId)) then
			table.insert(list, { kind = "seat", seatIndex = s.seatIndex, userId = s.userId, displayName = s.displayName or ("Seat " .. s.seatIndex) })
		end
	end
	table.insert(list, { kind = "overview", displayName = "Overview" })
	table.insert(list, { kind = "host", displayName = "Professor's view" })
	return list
end

local function rebuild()
	local Cam = mod("CameraController")
	local info = Cam and Cam.GetTableInfo().info
	local seats = type(info) == "table" and info.seats or nil
	if type(info) == "table" and type(info.round) == "number" then currentRound = info.round end
	targets = SpectateController.BuildTargets(seats, player and player.UserId, seatAlive)
	-- round tables have no host any more: drop the "Professor's view" target there (bars keep it)
	local t = Cam and Cam.GetTableModel()
	local hasHost = t ~= nil and (t:GetAttribute("Layout") == "Bar" or t:FindFirstChild("Host") ~= nil)
	if not hasHost then
		for i = #targets, 1, -1 do
			if targets[i].kind == "host" then table.remove(targets, i) end
		end
	end
end

local function sameTarget(a, b): boolean
	if not a or not b then return false end
	if a.kind ~= b.kind then return false end
	return a.kind ~= "seat" or a.userId == b.userId
end

local function indexOf(t): number?
	for i, x in targets do
		if sameTarget(x, t) then return i end
	end
	return nil
end

local function view(t)
	if not t then return end
	current = t
	if t.kind ~= "overview" then lastNonOverview = t end
	local Cam = mod("CameraController")
	if Cam then
		local cf
		if t.kind == "seat" then
			cf = Cam.GetSeatCamCFrame(t.seatIndex)
		elseif t.kind == "overview" then
			cf = Cam.GetCamPointCFrame("Overview")
		else
			-- host view only where a host stands (bar / table with a Host model); else the overview
			local tm = Cam.GetTableModel()
			if tm and (tm:GetAttribute("Layout") == "Bar" or tm:FindFirstChild("Host")) then
				cf = Cam.GetCamPointCFrame("Host")
			end
			cf = cf or Cam.GetCamPointCFrame("Overview")
		end
		if cf then Cam.SetHome(cf, t.displayName) end
	end
	targetChanged:Fire(t)
end

local function step(dir: number)
	if not active then return end
	rebuild()
	if #targets == 0 then return end
	local i = indexOf(current) or 0
	i = ((i - 1 + dir) % #targets) + 1
	view(targets[i])
end

function SpectateController.Next() step(1) end
function SpectateController.Prev() step(-1) end

function SpectateController.ShowOverview()
	if not active then return end
	view({ kind = "overview", displayName = "Overview" })
end

function SpectateController.ShowHost()
	if not active then return end
	view({ kind = "host", displayName = "Professor's view" })
end

function SpectateController.ToggleOverview()
	if not active then return end
	if current and current.kind == "overview" then
		rebuild()
		if lastNonOverview and indexOf(lastNonOverview) then
			view(lastNonOverview)
		else
			view(targets[1])
		end
	else
		SpectateController.ShowOverview()
	end
end

function SpectateController.GetTarget()
	return current
end

function SpectateController.GetTargets()
	return targets
end

function SpectateController.IsActive(): boolean
	return active
end

function SpectateController.Begin()
	if active then return end
	local tid = player and player:GetAttribute("TableId")
	if type(tid) ~= "string" or tid == "" then return end
	-- Become Rosie: a knocked-out human Rosie stays behind her counter (no spectate)
	if player and player:GetAttribute("IsHostRosie") == true then return end
	active = true
	if context then context.Enabled = true end
	rebuild()
	activeChanged:Fire(true)
	view(targets[1])
end

function SpectateController.End()
	if not active then return end
	active = false
	if context then context.Enabled = false end
	current = nil
	local Cam = mod("CameraController")
	if Cam then Cam.SetHome(nil) end
	activeChanged:Fire(false)
end

------------------------------------------------------------------------
-- Reactions / cheer
------------------------------------------------------------------------
function SpectateController.SendReaction(name: string): boolean
	if not table.find(REACTIONS, name) then return false end
	if os.clock() - lastReactionAt < REACTION_COOLDOWN then return false end
	lastReactionAt = os.clock()
	if Remotes and Remotes.SpectateReaction then
		Remotes.SpectateReaction:FireServer(name)
	end
	return true
end

function SpectateController.Cheer(): boolean
	if not active or not current or current.kind ~= "seat" then return false end
	if cheeredRound == currentRound then return false end
	cheeredRound = currentRound
	if Remotes and Remotes.Cheer then Remotes.Cheer:FireServer(current.userId) end
	return true
end

local function floatEmoji(fromUserId: number, reaction: string)
	local emoji = SpectateController.ReactionEmoji[reaction]
	if not emoji then return end
	local Cam = mod("CameraController")
	if not Cam then return end
	local seatIndex = Cam.GetSeatForUser(fromUserId)
	local cf = seatIndex and Cam.GetSeatCamCFrame(seatIndex) or Cam.GetCamPointCFrame("Overview")
	if not cf then return end
	local pos = cf.Position + Vector3.new((math.random() - 0.5) * 1.5, 1.5, (math.random() - 0.5) * 1.5)
	local holder = Instance.new("Part")
	holder.Name = "BrewReaction"
	holder.Anchored = true
	holder.CanCollide = false
	holder.CanQuery = false
	holder.CanTouch = false
	holder.Transparency = 1
	holder.Size = Vector3.new(0.2, 0.2, 0.2)
	holder.CFrame = CFrame.new(pos)
	local bb = Instance.new("BillboardGui")
	bb.Size = UDim2.fromScale(2.2, 2.2)
	bb.AlwaysOnTop = true
	bb.LightInfluence = 0
	bb.Adornee = holder
	local label = Instance.new("TextLabel")
	label.BackgroundTransparency = 1
	label.Size = UDim2.fromScale(1, 1)
	label.Text = emoji
	label.TextScaled = true
	label.Parent = bb
	bb.Parent = holder
	holder.Parent = workspace
	local info = TweenInfo.new(1.6, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	TweenService:Create(holder, info, { CFrame = CFrame.new(pos + Vector3.new(0, 3, 0)) }):Play()
	TweenService:Create(label, TweenInfo.new(1.6, Enum.EasingStyle.Quad, Enum.EasingDirection.In), { TextTransparency = 1 }):Play()
	Debris:AddItem(holder, 1.8)
end

------------------------------------------------------------------------
-- Wiring
------------------------------------------------------------------------
local function buildContext()
	local ctx = Instance.new("InputContext")
	ctx.Name = "BrewSpectateContext"
	ctx.Priority = 1600
	ctx.Sink = true
	ctx.Enabled = false
	local function action(name: string, keys: { Enum.KeyCode }, fn: () -> ())
		local a = Instance.new("InputAction")
		a.Name = name
		a.Type = Enum.InputActionType.Bool
		for i, k in keys do
			local b = Instance.new("InputBinding")
			b.Name = "B" .. i
			b.KeyCode = k
			b.Parent = a
		end
		a.Pressed:Connect(function()
			if active then fn() end
		end)
		a.Parent = ctx
	end
	local K = Enum.KeyCode
	action("Prev", { K.Q, K.Left, K.DPadLeft, K.ButtonL1 }, SpectateController.Prev)
	action("Next", { K.E, K.Right, K.DPadRight, K.ButtonR1 }, SpectateController.Next)
	action("Overview", { K.O, K.ButtonY }, SpectateController.ToggleOverview)
	action("Cheer", { K.C, K.ButtonX }, function() SpectateController.Cheer() end)
	local numKeys = { K.One, K.Two, K.Three, K.Four, K.Five, K.Six }
	for i, name in REACTIONS do
		local keys = { numKeys[i] }
		if name == "Clap" then table.insert(keys, K.DPadUp) end
		if name == "Laugh" then table.insert(keys, K.DPadDown) end
		if keys[1] then
			action("React_" .. name, keys, function() SpectateController.SendReaction(name) end)
		end
	end
	ctx.Parent = script
	context = ctx
end

function SpectateController.Init()
	player = Players.LocalPlayer
	Remotes = require(Shared:WaitForChild("Remotes"))
	buildContext()
end

function SpectateController.Start()
	if not player then return end
	local koToken = 0
	player:GetAttributeChangedSignal("KnockedOut"):Connect(function()
		koToken += 1
		if player:GetAttribute("KnockedOut") == true then
			local my = koToken
			task.delay(FALLBACK_BEGIN_DELAY, function()
				if my == koToken and player:GetAttribute("KnockedOut") == true then
					SpectateController.Begin()
				end
			end)
		else
			SpectateController.End() -- revived
		end
	end)
	player:GetAttributeChangedSignal("TableId"):Connect(function()
		local tid = player:GetAttribute("TableId")
		if type(tid) ~= "string" or tid == "" then SpectateController.End() end
	end)

	-- touch swipe
	local swipeStart: Vector3? = nil
	UserInputService.TouchStarted:Connect(function(input, gp)
		if active and not gp then swipeStart = input.Position end
	end)
	UserInputService.TouchEnded:Connect(function(input, gp)
		if not active or gp or not swipeStart then return end
		local d = input.Position - swipeStart
		swipeStart = nil
		if math.abs(d.X) > SWIPE_PIXELS and math.abs(d.X) > math.abs(d.Y) * 1.5 then
			if d.X < 0 then SpectateController.Next() else SpectateController.Prev() end
		end
	end)

	if Remotes then
		if Remotes.SpectateReactionBroadcast then
			Remotes.SpectateReactionBroadcast.OnClientEvent:Connect(function(tableId, fromUserId, reaction)
				local myTable = player:GetAttribute("TableId")
				if type(myTable) == "string" and myTable ~= "" and tableId ~= myTable then return end
				if type(fromUserId) == "number" and type(reaction) == "string" then
					floatEmoji(fromUserId, reaction)
				end
			end)
		end
		if Remotes.TableState then
			Remotes.TableState.OnClientEvent:Connect(function(_tableId, state, _endsAt, info)
				if type(info) == "table" and type(info.round) == "number" then currentRound = info.round end
				if not active then return end
				if state == "GameOver" then
					SpectateController.ShowOverview()
					return
				end
				rebuild()
				if current and current.kind == "seat" and not indexOf(current) then
					view(targets[1]) -- watched player got knocked out
				end
			end)
		end
	end
end

return SpectateController
