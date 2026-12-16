-- NpcHost (owner: Agent A). Professor Rosie (R6 host): pose animations, quips, flask props.
--
-- PUBLIC API (tbl = TableService table object; needs tbl.model, tbl.id, tbl.GetAudience())
--   NpcHost.Setup(tbl)              find Host, create Animator, loop Host_Idle
--   NpcHost.Quip(tbl, category)     fires HostQuip(tableId, lineKey, text) to the table audience
--                                   lineKey = "<Category>_<n>"; 3rd arg = the line text (extra,
--                                   backwards compatible). Also sets Host attributes QuipKey/QuipText.
--   NpcHost.Gasp(tbl)               plays Host_Gasp once (knockouts)
--   NpcHost.SpawnFlasks(tbl, flasks) slides flask models from HostSlideStart to FlaskSpawns.Flask<i>
--   NpcHost.ClearFlasks(tbl)
--   NpcHost.GetLine(lineKey) -> text?   NpcHost.LINES (category -> {text})
--   NpcHost.SpawnBotBody(tbl, p)    seated apprentice NPC for bot participant p (Lead, Phase 2):
--                                   clone of ServerStorage.ApprenticeNPC (fallback: default R15 from a
--                                   HumanoidDescription), robe/hat colour per seat, Humanoid.DisplayName =
--                                   p.displayName. Parented to tbl.model.BotBodies as "Bot<seat>".
--   NpcHost.RemoveBotBody(tbl, seatIndex) / NpcHost.ClearBotBodies(tbl)
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local ServerStorage = game:GetService("ServerStorage")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local FlaskCatalog = require(Shared:WaitForChild("FlaskCatalog"))

local NpcHost = {}

NpcHost.LINES = {
	Welcome = {
		"Welcome, welcome! Mind the bubbling. And the fizzing. Mostly the fizzing.",
		"Ah, fresh apprentices! Please sign the waiver. Oh dear, we don't have waivers.",
		"Sit, sit! Tonight's brews are only mostly experimental.",
		"Hi hi! I'm Professor Rosie. Please don't knock over the beakers!",
	},
	Reveal = {
		"Three brews, freshly stirred! The odds are honest. Unlike my cousin Bartholomew.",
		"Behold! Liquids of questionable wisdom!",
		"Careful, that one hums when nobody is looking.",
		"I labelled these myself. With numbers! Numbers never lie. Usually.",
	},
	Picking = {
		"Choose wisely! Or bravely. Bravely is more fun to write about.",
		"Tick tock, tick tock! The brews are getting warm.",
	},
	Hurry = {
		"Quickly now! Brews wait for no apprentice!",
	},
	Success = {
		"Splendid gulp! Not a single eyebrow smoked!",
		"Down the hatch and still upright! Remarkable constitution!",
		"Excellent! I'm writing that one down. In glitter pen.",
	},
	Fail = {
		"Ooh. That one went down the wrong flue.",
		"Hiccup detected! A solid seven on the Rosie scale!",
		"Your ears are steaming. That's normal. Ish.",
		"A minor fizzle! Nothing a lie-down and a biscuit can't fix.",
	},
	Fascinating = {
		"FASCINATING! Did everyone see that?!",
		"FASCINATING! A full puffball! Absolutely textbook!",
		"FASCINATING! Someone fetch the mop. And my notebook!",
		"FASCINATING! I've never seen anyone turn that shade of lilac!",
	},
	Antidote = {
		"An Antidote! Sweet relief. Tastes faintly of mint and regret.",
	},
	Mirror = {
		"A Mirror Tonic! Hope you like your neighbour's tummy troubles!",
		"Swapsies! The Mirror Tonic never forgets a face.",
	},
	Double = {
		"Double Draught! Twice the glory, twice the gurgle!",
	},
	Mystery = {
		"A Mystery Brew! Even I don't know what's in it. I simply stirred until it glowed.",
	},
	Skip = {
		"Skipping? Wise. Boring, but wise.",
		"A strategic pass! I approve. I also approve of naps.",
	},
	Revive = {
		"Back from the bubbles! Isn't science wonderful?",
	},
	LateRound = {
		"From here on the brews get stronger. I may have sneezed into the cauldron.",
	},
	LastStanding = {
		"Last apprentice standing! A cast-iron stomach if ever I saw one!",
	},
	GameOver = {
		"And that's the last drop! Let's tally the points!",
		"Class dismissed! Please return any lingering glow to the front desk.",
	},
	Rematch = {
		"Another round? My cauldron is still warm!",
	},
}

local hosts = {} -- [tbl] = {model, animator, tracks}
local rng = Random.new()

local function getRemotes()
	local ok, r = pcall(require, Shared:WaitForChild("Remotes"))
	return ok and r or nil
end

function NpcHost.GetLine(lineKey: string): string?
	local cat, n = string.match(lineKey or "", "^(%a+)_(%d+)$")
	local list = cat and NpcHost.LINES[cat]
	return list and list[tonumber(n)] or nil
end

function NpcHost.PickLine(category: string): (string?, string?)
	local list = NpcHost.LINES[category]
	if not list or #list == 0 then return nil, nil end
	local i = rng:NextInteger(1, #list)
	return category .. "_" .. i, list[i]
end

local function loadTracks(entry)
	local anims = Shared:FindFirstChild("Animations")
	if not anims or not entry.animator then return end
	for _, name in { "Host_Idle", "Host_Gasp", "Host_FlaskSlide" } do
		local a = anims:FindFirstChild(name)
		if a and a:IsA("Animation") then
			local ok, track = pcall(entry.animator.LoadAnimation, entry.animator, a)
			if ok and track then
				entry.tracks[name] = track
			end
		end
	end
	local idle = entry.tracks.Host_Idle
	if idle then
		idle.Looped = true
		idle.Priority = Enum.AnimationPriority.Idle
		idle:Play(0.3)
	end
	if entry.tracks.Host_Gasp then
		entry.tracks.Host_Gasp.Looped = false
		entry.tracks.Host_Gasp.Priority = Enum.AnimationPriority.Action
	end
	if entry.tracks.Host_FlaskSlide then
		entry.tracks.Host_FlaskSlide.Looped = false
		entry.tracks.Host_FlaskSlide.Priority = Enum.AnimationPriority.Action
	end
end

function NpcHost.Setup(tbl)
	if hosts[tbl] then return hosts[tbl] end
	local entry = { model = nil, animator = nil, tracks = {} }
	hosts[tbl] = entry
	local model = tbl.model and tbl.model:FindFirstChild("Host")
	if not model then return entry end
	entry.model = model
	local hum = model:FindFirstChildOfClass("Humanoid")
	entry.r6 = hum ~= nil and hum.RigType == Enum.HumanoidRigType.R6
	if entry.r6 then
		local torso = model:FindFirstChild("Torso")
		entry.rs = torso and torso:FindFirstChild("Right Shoulder")
		entry.ls = torso and torso:FindFirstChild("Left Shoulder")
		entry.neck = torso and torso:FindFirstChild("Neck")
		-- PoseC0 = seated arm pose (set by SeatBootstrap / baked in the model), RestC0 = unposed
		-- R6 default. Gestures are built from RestC0 and return to PoseC0.
		local function c0(j, attr)
			local v = j and j:GetAttribute(attr)
			return typeof(v) == "CFrame" and v or (j and j.C0)
		end
		entry.rs0 = c0(entry.rs, "PoseC0")
		entry.ls0 = c0(entry.ls, "PoseC0")
		entry.rsRest = c0(entry.rs, "RestC0")
		entry.lsRest = c0(entry.ls, "RestC0")
		entry.neck0 = c0(entry.neck, "RestC0")
	end
	local controller = (not entry.r6) and (hum or model:FindFirstChildOfClass("AnimationController")) or nil
	if controller then
		local animator = controller:FindFirstChildOfClass("Animator")
		if not animator then
			animator = Instance.new("Animator")
			animator.Parent = controller
		end
		entry.animator = animator
		task.spawn(loadTracks, entry)
	end
	local preview = tbl.model:FindFirstChild("PreviewFlasks")
	if preview then preview:Destroy() end
	if entry.r6 then
		task.spawn(NpcHost._idleLoop, tbl, entry)
	end
	return entry
end

-- R6 procedural gestures (R15 animation assets cannot drive an R6 rig).
local function tweenC0(joint, info, goal)
	if joint and goal then
		TweenService:Create(joint, info, { C0 = goal }):Play()
	end
end

local function r6Gesture(entry, name)
	if not (entry.rs and entry.ls) then return end
	local info = TweenInfo.new(0.25, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
	local back = TweenInfo.new(0.4, Enum.EasingStyle.Quad, Enum.EasingDirection.InOut)
	entry.gestureId = (entry.gestureId or 0) + 1
	local myId = entry.gestureId
	entry.busyUntil = os.clock() + 2
	if name == "Host_Gasp" then
		tweenC0(entry.rs, info, entry.rsRest * CFrame.Angles(0, 0, math.rad(150)) * CFrame.Angles(math.rad(-15), 0, 0))
		tweenC0(entry.ls, info, entry.lsRest * CFrame.Angles(0, 0, math.rad(-150)) * CFrame.Angles(math.rad(-15), 0, 0))
		tweenC0(entry.neck, info, entry.neck0 and entry.neck0 * CFrame.Angles(math.rad(-12), 0, 0))
		task.delay(1.2, function()
			if entry.gestureId ~= myId then return end
			tweenC0(entry.rs, back, entry.rs0)
			tweenC0(entry.ls, back, entry.ls0)
			tweenC0(entry.neck, back, entry.neck0)
		end)
	elseif name == "Host_FlaskSlide" or name == "Host_Wave" then
		local small = name == "Host_Wave"
		local up = small and 130 or 160
		local down = small and 105 or 125
		local n = small and 1 or 2
		for i = 0, n do
			task.delay(i * 0.5, function()
				if entry.gestureId ~= myId then return end
				tweenC0(entry.rs, info, entry.rsRest * CFrame.Angles(0, 0, math.rad(up)) * CFrame.Angles(math.rad(-20), 0, 0))
				task.wait(0.25)
				if entry.gestureId ~= myId then return end
				tweenC0(entry.rs, info, entry.rsRest * CFrame.Angles(0, 0, math.rad(down)) * CFrame.Angles(math.rad(-20), 0, 0))
			end)
		end
		task.delay(n * 0.5 + 0.6, function()
			if entry.gestureId ~= myId then return end
			tweenC0(entry.rs, back, entry.rs0)
		end)
	end
end

-- Gentle server-side idle: head tilt / nod every few seconds, occasional small wave.
function NpcHost._idleLoop(tbl, entry)
	local model = entry.model
	local neck = entry.neck
	if not (model and neck and entry.neck0) then return end
	local ease = TweenInfo.new(1.1, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut)
	while hosts[tbl] == entry and model.Parent do
		task.wait(rng:NextNumber(2.5, 5))
		if hosts[tbl] ~= entry or not model.Parent then break end
		if os.clock() >= (entry.busyUntil or 0) then
			local roll = math.rad(rng:NextNumber(-9, 9))
			local nod = math.rad(rng:NextNumber(-6, 4))
			local yaw = math.rad(rng:NextNumber(-12, 12))
			tweenC0(neck, ease, entry.neck0 * CFrame.Angles(nod, roll, yaw))
			if rng:NextNumber() < 0.12 then
				task.delay(0.4, function()
					if hosts[tbl] == entry and os.clock() >= (entry.busyUntil or 0) then
						r6Gesture(entry, "Host_Wave")
					end
				end)
			elseif rng:NextNumber() < 0.5 then
				-- settle back to neutral after a beat
				task.delay(1.6, function()
					if hosts[tbl] == entry and os.clock() >= (entry.busyUntil or 0) then
						tweenC0(neck, ease, entry.neck0)
					end
				end)
			end
		end
	end
end

local function play(tbl, name)
	local entry = hosts[tbl]
	if entry and entry.r6 then
		r6Gesture(entry, name)
		return
	end
	local track = entry and entry.tracks[name]
	if track then
		pcall(function() track:Play(0.15) end)
	end
end

function NpcHost.Gasp(tbl)
	play(tbl, "Host_Gasp")
end

function NpcHost.Quip(tbl, category: string)
	local key, text = NpcHost.PickLine(category)
	if not key then return end
	local entry = hosts[tbl]
	if entry and entry.model then
		entry.model:SetAttribute("QuipKey", key)
		entry.model:SetAttribute("QuipText", text)
	end
	local audience = (not tbl.silent and tbl.GetAudience) and tbl.GetAudience() or {}
	if #audience > 0 then
		local remotes = getRemotes()
		local ev = remotes and remotes.HostQuip
		if ev then
			for _, plr in audience do
				ev:FireClient(plr, tbl.id, key, text)
			end
		end
	end
	return key, text
end

------------------------------------------------------------------------
-- Flask props
------------------------------------------------------------------------
local function liquidColor(f)
	local def = FlaskCatalog.Get(f.kind)
	if def.liquidColor then
		return def.liquidColor, def.glowColor or def.liquidColor
	end
	local c = FlaskCatalog.ColorForToxicity(f.toxicity or 6)
	return c, c
end

function NpcHost.ClearFlasks(tbl)
	local folder = tbl.model and tbl.model:FindFirstChild("LiveFlasks")
	if folder then folder:ClearAllChildren() end
end

function NpcHost.SpawnFlasks(tbl, flasks)
	if not tbl.model then return end
	NpcHost.ClearFlasks(tbl)
	local spawns = tbl.model:FindFirstChild("FlaskSpawns")
	local models = Shared:FindFirstChild("FlaskModels")
	if not spawns or not models then return end
	local folder = tbl.model:FindFirstChild("LiveFlasks")
	if not folder then
		folder = Instance.new("Folder")
		folder.Name = "LiveFlasks"
		folder.Parent = tbl.model
	end
	play(tbl, "Host_FlaskSlide")
	local startAtt = spawns:FindFirstChild("HostSlideStart")
	for i, f in flasks do
		local template = models:FindFirstChild(f.modelName or "") or models:FindFirstChild(FlaskCatalog.MODEL_NAMES[1])
		local target = spawns:FindFirstChild("Flask" .. i)
		if template and target then
			local m = template:Clone()
			m.Name = "Flask" .. i
			m:SetAttribute("FlaskId", i)
			m:SetAttribute("Kind", f.kind)
			for _, d in m:GetDescendants() do
				if d:IsA("BasePart") then
					d.Anchored = true
					d.CanCollide = false
				end
			end
			local liquid = m:FindFirstChild("Liquid", true)
			local col, glow = liquidColor(f)
			if liquid and liquid:IsA("BasePart") then
				liquid.Color = col
				local light = liquid:FindFirstChild("Glow") or liquid:FindFirstChildWhichIsA("Light")
				if light then light.Color = glow end
			end
			local goal = target.WorldCFrame
			local from = startAtt and startAtt.WorldCFrame or goal
			m:PivotTo(from)
			m.Parent = folder
			local delayT = (i - 1) * Config.Round.CARD_STAGGER
			task.delay(delayT, function()
				if not m.Parent then return end
				local cv = Instance.new("CFrameValue")
				cv.Value = from
				local conn = cv.Changed:Connect(function(v)
					if m.Parent then m:PivotTo(v) end
				end)
				local tw = TweenService:Create(cv, TweenInfo.new(0.5, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Value = goal })
				tw.Completed:Once(function()
					conn:Disconnect()
					cv:Destroy()
					if m.Parent then m:PivotTo(goal) end
				end)
				tw:Play()
			end)
		end
	end
end

------------------------------------------------------------------------
-- Bot bodies (apprentice NPCs seated at bot seats)
------------------------------------------------------------------------
local BOT_COLOURS = {
	Color3.fromRGB(196, 72, 64), -- seat 1 crimson
	Color3.fromRGB(72, 132, 206), -- seat 2 azure
	Color3.fromRGB(96, 170, 84), -- seat 3 moss
	Color3.fromRGB(214, 168, 64), -- seat 4 amber
	Color3.fromRGB(150, 92, 200), -- seat 5 violet
	Color3.fromRGB(64, 170, 168), -- seat 6 teal
}

local fallbackTemplate: Model? = nil
local function getBotTemplate(): Model?
	local t = ServerStorage:FindFirstChild("ApprenticeNPC")
	if t and t:IsA("Model") then return t end
	if fallbackTemplate then return fallbackTemplate end
	local ok, m = pcall(function()
		local desc = Instance.new("HumanoidDescription")
		return Players:CreateHumanoidModelFromDescription(desc, Enum.HumanoidRigType.R15)
	end)
	if ok and m then
		m.Name = "ApprenticeNPC"
		fallbackTemplate = m
		return m
	end
	return nil
end

local function rotateMotor(model: Model, name: string, angle: CFrame)
	local m = model:FindFirstChild(name, true)
	if m and m:IsA("Motor6D") then
		m.C0 = m.C0 * angle
	elseif m and m:IsA("AnimationConstraint") and m.Attachment0 then
		-- Generated rigs use AnimationConstraints. Transform does not replicate, so rotate the
		-- (replicated) Attachment0 frame instead: same effect as a Motor6D C0 change.
		m.Attachment0.CFrame = m.Attachment0.CFrame * angle
	end
end

local function addHat(model: Model, colour: Color3)
	local head = model:FindFirstChild("Head")
	if not head or not head:IsA("BasePart") then return end
	local hat = Instance.new("Model")
	hat.Name = "ApprenticeHat"
	local top = head.Size.Y / 2
	local layers = {
		{ d = head.Size.X * 1.75, h = 0.12, y = top - 0.05 }, -- brim
		{ d = head.Size.X * 0.95, h = 0.45, y = top + 0.22 },
		{ d = head.Size.X * 0.68, h = 0.4, y = top + 0.62 },
		{ d = head.Size.X * 0.4, h = 0.4, y = top + 0.98 },
		{ d = head.Size.X * 0.18, h = 0.3, y = top + 1.3 },
	}
	for i, l in layers do
		local p = Instance.new("Part")
		p.Name = "Hat" .. i
		p.Shape = Enum.PartType.Cylinder
		p.Size = Vector3.new(l.h, l.d, l.d)
		p.Color = i == 2 and colour:Lerp(Color3.new(1, 1, 1), 0.35) or colour
		p.Material = Enum.Material.Fabric
		p.CanCollide = false
		p.CanTouch = false
		p.CanQuery = false
		p.Massless = true
		local w = Instance.new("Weld")
		w.Part0 = head
		w.Part1 = p
		w.C0 = CFrame.new(0, l.y, 0) * CFrame.Angles(0, 0, math.rad(90))
		w.Parent = p
		p.Parent = hat
	end
	hat.Parent = model
end

local function botFolder(tbl): Folder?
	if not tbl.model then return nil end
	local f = tbl.model:FindFirstChild("BotBodies")
	if not f then
		f = Instance.new("Folder")
		f.Name = "BotBodies"
		f.Parent = tbl.model
	end
	return f :: Folder
end

function NpcHost.RemoveBotBody(tbl, seatIndex: number)
	local f = tbl.model and tbl.model:FindFirstChild("BotBodies")
	local b = f and f:FindFirstChild("Bot" .. seatIndex)
	if b then b:Destroy() end
end

function NpcHost.ClearBotBodies(tbl)
	local f = tbl.model and tbl.model:FindFirstChild("BotBodies")
	if f then f:ClearAllChildren() end
end

function NpcHost.SpawnBotBody(tbl, p)
	if not p or not p.isBot or not tbl.model then return nil end
	local seat = tbl.model:FindFirstChild("Seat" .. p.seatIndex)
	local folder = botFolder(tbl)
	local template = getBotTemplate()
	if not seat or not seat:IsA("BasePart") or not folder or not template then return nil end
	NpcHost.RemoveBotBody(tbl, p.seatIndex)
	local body = template:Clone()
	body.Name = "Bot" .. p.seatIndex
	body:SetAttribute("SeatIndex", p.seatIndex)
	body:SetAttribute("UserId", p.userId)
	for _, d in body:GetDescendants() do
		if d:IsA("Script") or d:IsA("LocalScript") then
			d:Destroy()
		elseif d:IsA("BasePart") then
			d.Anchored = false
			d.CanCollide = false
			d.CanTouch = false
			d.Massless = true
		end
	end
	local hum = body:FindFirstChildOfClass("Humanoid")
	local root = body:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not hum or not root then
		body:Destroy()
		return nil
	end
	root.Anchored = true
	root.Transparency = 1
	hum.DisplayName = p.displayName or ("Apprentice " .. p.seatIndex)
	hum.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.Viewer
	hum.NameDisplayDistance = 80
	hum.HealthDisplayType = Enum.HumanoidHealthDisplayType.AlwaysOff
	hum.WalkSpeed = 0
	hum.JumpPower = 0
	hum.AutoRotate = false
	hum.RequiresNeck = false
	for _, st in { Enum.HumanoidStateType.Jumping, Enum.HumanoidStateType.FallingDown,
		Enum.HumanoidStateType.Ragdoll, Enum.HumanoidStateType.Seated, Enum.HumanoidStateType.Dead } do
		pcall(hum.SetStateEnabled, hum, st, false)
	end
	local colour = BOT_COLOURS[((p.seatIndex - 1) % #BOT_COLOURS) + 1]
	-- Robe tint: recolour untextured clothing bits (fallback rig) + a coloured apprentice hat (all rigs).
	local bc = body:FindFirstChildOfClass("BodyColors")
	if bc then
		bc.TorsoColor3 = colour
		bc.LeftLegColor3 = colour:Lerp(Color3.new(0, 0, 0), 0.3)
		bc.RightLegColor3 = colour:Lerp(Color3.new(0, 0, 0), 0.3)
	end
	-- Generated rig: tint the robe textures (SurfaceAppearance.Color multiplies the albedo).
	local tint = Color3.new(1, 1, 1):Lerp(colour, 0.55)
	for _, partName in { "UpperTorso", "LowerTorso", "LeftUpperArm", "RightUpperArm", "LeftLowerArm",
		"RightLowerArm", "LeftUpperLeg", "RightUpperLeg" } do
		local part = body:FindFirstChild(partName)
		local sa = part and part:FindFirstChildOfClass("SurfaceAppearance")
		if sa then
			pcall(function() (sa :: any).Color = tint end)
		end
	end
	addHat(body, colour)
	-- Sitting pose (signs verified in play test): thighs forward, shins down, arms down/forward.
	rotateMotor(body, "LeftHip", CFrame.Angles(math.rad(-90), 0, 0))
	rotateMotor(body, "RightHip", CFrame.Angles(math.rad(-90), 0, 0))
	rotateMotor(body, "LeftKnee", CFrame.Angles(math.rad(90), 0, 0))
	rotateMotor(body, "RightKnee", CFrame.Angles(math.rad(90), 0, 0))
	rotateMotor(body, "LeftShoulder", CFrame.Angles(0, 0, math.rad(70)) * CFrame.Angles(math.rad(25), 0, 0))
	rotateMotor(body, "RightShoulder", CFrame.Angles(0, 0, math.rad(-70)) * CFrame.Angles(math.rad(25), 0, 0))
	-- Face the table: seat LookVector points at the centre.
	local seatTop = seat.CFrame * CFrame.new(0, seat.Size.Y / 2, 0)
	local facing = CFrame.lookAt(seatTop.Position, seatTop.Position + seat.CFrame.LookVector)
	local hipDrop = hum.HipHeight > 0 and hum.HipHeight or 2
	root.CFrame = facing * CFrame.new(0, root.Size.Y / 2 + 0.5, 0.35)
	body.Parent = folder
	-- Settle height once motors have solved: put the thighs on the seat top.
	task.spawn(function()
		RunService.Heartbeat:Wait()
		RunService.Heartbeat:Wait()
		if not body.Parent then return end
		local thigh = body:FindFirstChild("LeftUpperLeg") :: BasePart?
		if thigh then
			local thick = math.min(thigh.Size.X, thigh.Size.Z)
			local dy = (seatTop.Position.Y + thick / 2) - thigh.Position.Y
			root.CFrame = root.CFrame + Vector3.new(0, dy, 0)
		else
			root.CFrame = facing * CFrame.new(0, hipDrop, 0.35)
		end
	end)
	-- Knocked-out bots slump backwards.
	local waist = body:FindFirstChild("Waist", true)
	local isMotor = waist ~= nil and waist:IsA("Motor6D")
	local isCons = waist ~= nil and waist:IsA("AnimationConstraint")
	local waistAtt = isCons and (waist :: any).Attachment0 or nil
	local baseC0 = isMotor and (waist :: Motor6D).C0 or (waistAtt and waistAtt.CFrame) or nil
	local conn
	conn = seat:GetAttributeChangedSignal("KnockedOut"):Connect(function()
		if not body.Parent then
			conn:Disconnect()
			return
		end
		if waist and baseC0 then
			local cf = seat:GetAttribute("KnockedOut") == true
				and baseC0 * CFrame.Angles(math.rad(-35), 0, math.rad(8)) or baseC0
			if isMotor then (waist :: any).C0 = cf elseif waistAtt then waistAtt.CFrame = cf end
		end
	end)
	body.Destroying:Connect(function()
		conn:Disconnect()
	end)
	return body
end

function NpcHost.Teardown(tbl)
	NpcHost.ClearFlasks(tbl)
	NpcHost.ClearBotBodies(tbl)
	hosts[tbl] = nil
end

function NpcHost.Init() end
function NpcHost.Start() end

return NpcHost
