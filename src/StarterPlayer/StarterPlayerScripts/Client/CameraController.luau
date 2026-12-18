-- Client.CameraController (owner: Agent C, client match; was Agent D)
-- True first person while seated: Scriptable camera at the table's CamPoints.Seat<k> (Solo bars live in
-- Workspace.SoloBars, regular tables in Workspace.Tables), free-look clamped to
-- +-Config.Camera.YAW_LIMIT yaw / +-PITCH_LIMIT pitch (right-mouse drag, right stick, touch drag) plus a
-- subtle look-toward-cursor drift on mouse. The local character is hidden; HandsController draws the
-- viewmodel arms and adds its drink tilt through GetCameraOffset. No automatic cuts to other drinkers:
-- the view stays in your seat for the whole match (cinematic API below kept for KO / spectate use).
--
-- PUBLIC API (call after Init):
--   CameraController.ClampLook(yaw, pitch, yawLimit?, pitchLimit?) -> yaw, pitch   (pure, degrees)
--   CameraController.ComposeLook(baseCF, yaw, pitch) -> CFrame                     (pure)
--   CameraController.GetTableModel() -> Model?      table the local player is at
--   CameraController.GetTableInfo() -> {tableId, state, endsAt, info}   last TableState
--   CameraController.GetSeatForUser(userId) -> number?
--   CameraController.GetSeatCamCFrame(seatIndex) / GetFaceShotCFrame(seatIndex) -> CFrame?
--   CameraController.SetHome(cf: CFrame?, label: string?)  override home (SpectateController); nil clears
--   CameraController.PlayTo(cf, duration, style?, dir?) -> Tween   cinematic move (cancels previous)
--   CameraController.PlayReveal(), CutToDrinker(seatIndex), ReturnHome(duration?)
--   CameraController.SlowPush(seatIndex, duration)   slow push-in on a seat's face (KO replay)
--   CameraController.FovPunch(deltaFov, duration?), SetFov(fov, duration?)
--   CameraController.HoldFor(seconds)   ignore remote-driven cuts for a while (0 releases)
--   CameraController.IsActive() -> boolean          our Scriptable camera is driving
--   CameraController.IsFirstPerson() -> boolean     driving from our own seat (not spectating / cinematic)
--   CameraController.ModeChanged : RBXScriptSignal (mode: "Off"|"Home"|"Cinematic")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local CameraController = {}

local CAM = Config.Camera
local STICK_DEG_PER_SEC = 140
local MOUSE_DEG_PER_PIXEL = 0.25
local TOUCH_DEG_PER_PIXEL = 0.2
local FACE_DISTANCE = 4.2
local RENDER_NAME = "BrewboundCamera"

local modeChanged = Instance.new("BindableEvent")
CameraController.ModeChanged = modeChanged.Event

-- state
local player: Player? = nil
local camera: Camera? = nil
local Remotes = nil
local mode = "Off" -- Off | Home | Cinematic
local seatHome: CFrame? = nil
local homeOverride: CFrame? = nil
local yaw, pitch = 0, 0
local proxy = Instance.new("CFrameValue")
local fovValue = Instance.new("NumberValue")
fovValue.Value = CAM.FOV
local currentTween: Tween? = nil
local fovTween: Tween? = nil
local seq = 0
local mouseLooking = false
local touchDelta = Vector2.zero
local lookAction: InputAction? = nil
local jumpDisabledHumanoid: Humanoid? = nil
local tableInfo = { tableId = "", state = "Waiting", endsAt = 0, info = nil }
local holdUntil = 0 -- while os.clock() < holdUntil, remote-driven camera moves are skipped (KO replay)

------------------------------------------------------------------------
-- Pure math (unit-testable in edit mode)
------------------------------------------------------------------------
function CameraController.ClampLook(y: number, p: number, yawLimit: number?, pitchLimit: number?): (number, number)
	local yl = yawLimit or CAM.YAW_LIMIT
	local pl = pitchLimit or CAM.PITCH_LIMIT
	return math.clamp(y, -yl, yl), math.clamp(p, -pl, pl)
end

function CameraController.ComposeLook(base: CFrame, y: number, p: number): CFrame
	-- yaw about world-up (keeps the horizon level), pitch about the camera's local right axis
	local pos = base.Position
	local rot = base - pos
	return CFrame.new(pos) * CFrame.Angles(0, math.rad(y), 0) * rot * CFrame.Angles(math.rad(p), 0, 0)
end

------------------------------------------------------------------------
-- Table helpers
------------------------------------------------------------------------
local modelCache: { [string]: Model } = {}
function CameraController.GetTableModel(): Model?
	local id = tableInfo.tableId
	if (id == nil or id == "") and player then
		id = player:GetAttribute("TableId")
	end
	if type(id) ~= "string" or id == "" then return nil end
	local cached = modelCache[id]
	if cached and cached.Parent then return cached end
	for _, folderName in { "Tables", "SoloBars" } do
		local f = workspace:FindFirstChild(folderName)
		local m = f and f:FindFirstChild(id)
		if m and m:IsA("Model") then
			modelCache[id] = m
			return m
		end
	end
	-- fallback: any top-level folder holding a model tagged with this TableId
	for _, f in workspace:GetChildren() do
		if f:IsA("Folder") then
			for _, m in f:GetChildren() do
				if m:IsA("Model") and m:GetAttribute("TableId") == id then
					modelCache[id] = m
					return m
				end
			end
		end
	end
	return nil
end

-- "Bar" for the Solo bar (one-on-one with Rosie), otherwise "Round".
function CameraController.GetLayout(): string
	local m = CameraController.GetTableModel()
	local l = m and m:GetAttribute("Layout")
	return type(l) == "string" and l or "Round"
end

function CameraController.GetTableInfo()
	return tableInfo
end

function CameraController.GetSeatForUser(userId: number): number?
	local info = tableInfo.info
	if info and type(info.seats) == "table" then
		for _, s in info.seats do
			if s.userId == userId then return s.seatIndex end
		end
	end
	if userId < 0 then return -userId end -- bots: Seat k => userId -k
	local p = Players:GetPlayerByUserId(userId)
	local idx = p and p:GetAttribute("SeatIndex")
	if type(idx) == "number" and idx > 0 then return idx end
	return nil
end

local function camPoint(name: string): Attachment?
	local t = CameraController.GetTableModel()
	local cps = t and t:FindFirstChild("CamPoints")
	local a = cps and cps:FindFirstChild(name)
	if a and a:IsA("Attachment") then return a end
	return nil
end

function CameraController.GetCamPointCFrame(name: string): CFrame?
	local a = camPoint(name)
	return a and a.WorldCFrame
end

function CameraController.GetSeatCamCFrame(seatIndex: number): CFrame?
	local cf = CameraController.GetCamPointCFrame("Seat" .. tostring(seatIndex))
	-- Rosie's side of a bar (a "Become Rosie" player in Seat2): CamPoints.Seat2 looks level at the
	-- challenger; tilt it down like the challenger's own Seat1 view so the flasks on the counter sit in
	-- the lower part of the frame. Position (Rosie's eye at HostMark height) is kept.
	if cf and seatIndex == 2 and CameraController.GetLayout() == "Bar" then
		local s1 = CameraController.GetCamPointCFrame("Seat1")
		local want = s1 and math.asin(math.clamp(s1.LookVector.Y, -1, 1)) or math.rad(-9)
		want = math.clamp(want, math.rad(-20), math.rad(-4))
		local look = cf.LookVector
		local flat = Vector3.new(look.X, 0, look.Z)
		if flat.Magnitude > 1e-3 and math.asin(math.clamp(look.Y, -1, 1)) > want then
			flat = flat.Unit
			local dir = flat * math.cos(want) + Vector3.yAxis * math.sin(want)
			cf = CFrame.lookAt(cf.Position, cf.Position + dir)
		end
	end
	return cf
end

local function tableCenter(): Vector3
	local t = CameraController.GetTableModel()
	local c = t and t:FindFirstChild("Center")
	if c and c:IsA("BasePart") then return c.Position end
	return t and t:GetPivot().Position or Vector3.zero
end

-- Camera in front of the drinker, looking back at their face.
function CameraController.GetFaceShotCFrame(seatIndex: number, distance: number?): CFrame?
	local seatCf = CameraController.GetSeatCamCFrame(seatIndex)
	if not seatCf then return nil end
	local head = seatCf.Position
	-- prefer the real head if a character sits there
	local t = CameraController.GetTableModel()
	local seat = t and t:FindFirstChild("Seat" .. tostring(seatIndex))
	if seat and seat:IsA("Seat") and seat.Occupant then
		local h = seat.Occupant.Parent and seat.Occupant.Parent:FindFirstChild("Head")
		if h and h:IsA("BasePart") then head = h.Position end
	elseif t then
		-- bots: seated apprentice NPC bodies (NpcHost) live in <Table>.BotBodies.Bot<k>
		local bodies = t:FindFirstChild("BotBodies")
		local body = bodies and bodies:FindFirstChild("Bot" .. tostring(seatIndex))
		local h = body and body:FindFirstChild("Head")
		if h and h:IsA("BasePart") then head = h.Position end
	end
	local toCenter = tableCenter() - head
	toCenter = Vector3.new(toCenter.X, 0, toCenter.Z)
	if toCenter.Magnitude < 0.01 then toCenter = seatCf.LookVector end
	local camPos = head + toCenter.Unit * (distance or FACE_DISTANCE) + Vector3.new(0, 0.5, 0)
	return CFrame.lookAt(camPos, head)
end

------------------------------------------------------------------------
-- Mode / home
------------------------------------------------------------------------
local function setMode(m: string)
	if mode == m then return end
	mode = m
	modeChanged:Fire(m)
end

local function currentHome(): CFrame?
	return homeOverride or seatHome
end

local function setJumpLock(locked: boolean)
	-- Space is bound to Drink: stop the default jump from unseating the player while at the table.
	if locked then
		local char = player and player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if hum and hum ~= jumpDisabledHumanoid then
			if jumpDisabledHumanoid then
				pcall(function() jumpDisabledHumanoid:SetStateEnabled(Enum.HumanoidStateType.Jumping, true) end)
			end
			hum:SetStateEnabled(Enum.HumanoidStateType.Jumping, false)
			jumpDisabledHumanoid = hum
		end
	elseif jumpDisabledHumanoid then
		pcall(function() jumpDisabledHumanoid:SetStateEnabled(Enum.HumanoidStateType.Jumping, true) end)
		jumpDisabledHumanoid = nil
	end
end

local function cancelTweens()
	seq += 1
	if currentTween then
		currentTween:Cancel()
		currentTween = nil
	end
end

local function activate()
	if not camera then return end
	if mode == "Off" then
		camera.CameraType = Enum.CameraType.Scriptable
		proxy.Value = camera.CFrame
		fovValue.Value = CAM.FOV
		setMode("Home")
	end
end

local function deactivate()
	cancelTweens()
	setMode("Off")
	mouseLooking = false
	UserInputService.MouseBehavior = Enum.MouseBehavior.Default
	if camera then
		camera.CameraType = Enum.CameraType.Custom
		camera.FieldOfView = CAM.FOV
		local char = player and player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if hum then camera.CameraSubject = hum end
	end
end

local function refreshActive()
	if currentHome() then
		activate()
	else
		deactivate()
	end
end

function CameraController.SetHome(cf: CFrame?, _label: string?)
	homeOverride = cf
	yaw, pitch = 0, 0
	refreshActive()
	if mode ~= "Off" and currentHome() then
		CameraController.ReturnHome(0.5)
	end
end

-- Reserve the camera for `seconds` (remote-driven cuts are ignored meanwhile). 0 releases.
function CameraController.HoldFor(seconds: number)
	holdUntil = if seconds > 0 then os.clock() + seconds else 0
end

local function isHeld(): boolean
	return os.clock() < holdUntil
end

function CameraController.IsActive(): boolean
	return mode ~= "Off"
end

function CameraController.IsFirstPerson(): boolean
	return mode == "Home" and homeOverride == nil and seatHome ~= nil
end

function CameraController.GetMode(): string
	return mode
end

------------------------------------------------------------------------
-- Cinematics
------------------------------------------------------------------------
function CameraController.PlayTo(cf: CFrame, duration: number, style: Enum.EasingStyle?, dir: Enum.EasingDirection?): Tween?
	if mode == "Off" then
		if not currentHome() then return nil end
		activate()
	end
	cancelTweens()
	if mode == "Home" then
		local home = currentHome()
		proxy.Value = home and CameraController.ComposeLook(home, yaw, pitch) or proxy.Value
	end
	setMode("Cinematic")
	local tween = TweenService:Create(proxy, TweenInfo.new(math.max(duration, 0.01),
		style or Enum.EasingStyle.Sine, dir or Enum.EasingDirection.InOut), { Value = cf })
	currentTween = tween
	tween:Play()
	return tween
end

function CameraController.ReturnHome(duration: number?)
	local home = currentHome()
	if not home then
		deactivate()
		return
	end
	local target = CameraController.ComposeLook(home, yaw, pitch)
	local tween = CameraController.PlayTo(target, duration or 0.6)
	if not tween then return end
	local mySeq = seq
	tween.Completed:Connect(function(state)
		if state == Enum.PlaybackState.Completed and seq == mySeq then
			currentTween = nil
			setMode("Home")
		end
	end)
end

function CameraController.PlayReveal()
	local home = currentHome()
	local reveal = CameraController.GetCamPointCFrame("RevealCam")
	if not home or not reveal then return end
	-- dolly 55% of the way from the seat toward RevealCam, framing the table centre
	local pos = home.Position:Lerp(reveal.Position, 0.55)
	local target = CFrame.lookAt(pos, tableCenter() + Vector3.new(0, 3, 0))
	CameraController.PlayTo(target, CAM.REVEAL_TWEEN, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut)
end

local lastCutSeat, lastCutAt = nil, 0
function CameraController.CutToDrinker(seatIndex: number)
	if lastCutSeat == seatIndex and os.clock() - lastCutAt < 1 and mode == "Cinematic" then return end
	lastCutSeat, lastCutAt = seatIndex, os.clock()
	local far = CameraController.GetFaceShotCFrame(seatIndex, FACE_DISTANCE)
	local near = CameraController.GetFaceShotCFrame(seatIndex, FACE_DISTANCE - 1.4)
	if not far or not near then return end
	local tween = CameraController.PlayTo(far, CAM.DRINKER_CUT_TWEEN, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	if not tween then return end
	local mySeq = seq
	tween.Completed:Connect(function(state)
		if state ~= Enum.PlaybackState.Completed or seq ~= mySeq then return end
		local push = TweenService:Create(proxy, TweenInfo.new(
			math.max(Config.Round.DRINK_TIME_PER_PLAYER - CAM.DRINKER_CUT_TWEEN, 0.3),
			Enum.EasingStyle.Linear), { Value = near })
		currentTween = push
		push:Play()
	end)
end

function CameraController.SlowPush(seatIndex: number, duration: number)
	local far = CameraController.GetFaceShotCFrame(seatIndex, FACE_DISTANCE + 1)
	local near = CameraController.GetFaceShotCFrame(seatIndex, FACE_DISTANCE - 2)
	if not far or not near then return end
	cancelTweens()
	if mode == "Off" then activate() end
	if mode == "Off" then return end
	setMode("Cinematic")
	proxy.Value = far
	local tween = TweenService:Create(proxy, TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Value = near })
	currentTween = tween
	tween:Play()
end

function CameraController.FovPunch(delta: number, duration: number?)
	if fovTween then fovTween:Cancel() end
	local d = duration or 0.45
	fovValue.Value = CAM.FOV + delta
	fovTween = TweenService:Create(fovValue, TweenInfo.new(d, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Value = CAM.FOV })
	fovTween:Play()
end

function CameraController.SetFov(fov: number, duration: number?)
	if fovTween then fovTween:Cancel() end
	fovTween = TweenService:Create(fovValue, TweenInfo.new(duration or 0.4, Enum.EasingStyle.Sine), { Value = fov })
	fovTween:Play()
end

------------------------------------------------------------------------
-- Per-frame
------------------------------------------------------------------------
local function readLook(dt: number)
	local dy, dp = 0, 0
	if mouseLooking then
		local md = UserInputService:GetMouseDelta()
		dy -= md.X * MOUSE_DEG_PER_PIXEL
		dp -= md.Y * MOUSE_DEG_PER_PIXEL
	end
	if lookAction then
		local ok, state = pcall(function() return lookAction:GetState() end)
		if ok and typeof(state) == "Vector2" and state.Magnitude > 0.15 then
			dy -= state.X * STICK_DEG_PER_SEC * dt
			dp += state.Y * STICK_DEG_PER_SEC * dt
		end
	end
	if touchDelta.Magnitude > 0 then
		dy -= touchDelta.X * TOUCH_DEG_PER_PIXEL
		dp -= touchDelta.Y * TOUCH_DEG_PER_PIXEL
		touchDelta = Vector2.zero
	end
	yaw, pitch = CameraController.ClampLook(yaw + dy, pitch + dp)
end

-- Subtle look-toward-cursor drift (mouse only, not while dragging): a few degrees toward where the
-- pointer is, so the seat view feels alive without locking the cursor needed to click flasks.
local DRIFT_YAW, DRIFT_PITCH = 4, 2.5
local driftYaw, driftPitch = 0, 0
local function updateDrift(dt: number)
	local ty, tp = 0, 0
	if camera and not mouseLooking and UserInputService.PreferredInput == Enum.PreferredInput.KeyboardAndMouse
		and player and player:GetAttribute("ReducedMotion") ~= true then
		local vp = camera.ViewportSize
		local m = UserInputService:GetMouseLocation()
		if vp.X > 0 and vp.Y > 0 then
			local nx = math.clamp(m.X / vp.X * 2 - 1, -1, 1)
			local ny = math.clamp(m.Y / vp.Y * 2 - 1, -1, 1)
			ty, tp = -nx * DRIFT_YAW, -ny * DRIFT_PITCH
		end
	end
	local k = math.min(dt * 3, 1)
	driftYaw += (ty - driftYaw) * k
	driftPitch += (tp - driftPitch) * k
end

local offsetMods: { [string]: any } = {}
local function offsetFrom(name: string): CFrame
	local m = offsetMods[name]
	if m == nil then
		local inst = script.Parent:FindFirstChild(name)
		local ok, r = false, nil
		if inst then ok, r = pcall(require, inst) end
		m = (ok and type(r) == "table") and r or false
		offsetMods[name] = m
	end
	if m and m.GetCameraOffset then
		local ok, cf = pcall(m.GetCameraOffset)
		if ok and typeof(cf) == "CFrame" then return cf end
	end
	return CFrame.identity
end

local function effectsOffset(): CFrame
	return offsetFrom("EffectsController") * offsetFrom("HandsController")
end

-- Hide whichever body the camera sits inside (seat cam = own head; spectating a seat = that
-- player's or apprentice bot's head), otherwise hair/hats fill the screen. Client-local only.
local hiddenModel: Model? = nil
local function setModelHidden(m: Model?, hidden: boolean)
	if not m then return end
	for _, d in m:GetDescendants() do
		if d:IsA("BasePart") or d:IsA("Decal") then
			(d :: any).LocalTransparencyModifier = hidden and 1 or 0
		end
	end
end

local function clearHidden()
	if hiddenModel then
		setModelHidden(hiddenModel, false)
		hiddenModel = nil
	end
end

local function nearestBodyToCamera(): Model?
	if not camera then return nil end
	local camPos = camera.CFrame.Position
	local best, bestD = nil, 3
	local function consider(m: Instance?)
		local head = m and m:FindFirstChild("Head")
		if head and head:IsA("BasePart") then
			local d = (camPos - head.Position).Magnitude
			if d < bestD then best, bestD = m :: Model, d end
		end
	end
	consider(player and player.Character)
	local t = CameraController.GetTableModel()
	local bodies = t and t:FindFirstChild("BotBodies")
	if bodies then
		for _, b in bodies:GetChildren() do consider(b) end
	end
	for _, other in Players:GetPlayers() do
		if other ~= player then consider(other.Character) end
	end
	return best
end

local seatRetry = 0
local refreshSeat -- forward (retries itself)

local function updateSelfHidden()
	-- first person in our own seat: always hide our own body (hands are a separate viewmodel)
	local m = if homeOverride == nil and seatHome ~= nil and player then player.Character else nearestBodyToCamera()
	if m ~= hiddenModel then
		clearHidden()
		hiddenModel = m
		setModelHidden(m, true)
	elseif m then
		-- re-apply while near (default camera scripts may reset the modifier)
		local head = m:FindFirstChild("Head") :: BasePart?
		if head and head.LocalTransparencyModifier < 1 then setModelHidden(m, true) end
	end
end

local function step(dt: number)
	if mode == "Off" or not camera then
		clearHidden()
		return
	end
	if camera.CameraType ~= Enum.CameraType.Scriptable then
		camera.CameraType = Enum.CameraType.Scriptable
	end
	local base: CFrame
	if mode == "Home" then
		readLook(dt)
		updateDrift(dt)
		local home = currentHome()
		if not home then return end
		local y, p = CameraController.ClampLook(yaw + driftYaw, pitch + driftPitch)
		base = CameraController.ComposeLook(home, y, p)
		proxy.Value = base
	else
		base = proxy.Value
	end
	camera.CFrame = base * effectsOffset()
	camera.FieldOfView = fovValue.Value
	updateSelfHidden()
end

------------------------------------------------------------------------
-- Seat tracking + remotes
------------------------------------------------------------------------
function refreshSeat()
	if not player then return end
	local idx = player:GetAttribute("SeatIndex")
	local tid = player:GetAttribute("TableId")
	if type(tid) == "string" and tid ~= "" then
		tableInfo.tableId = tid
	end
	if type(idx) == "number" and idx > 0 and type(tid) == "string" and tid ~= "" then
		local cf = CameraController.GetSeatCamCFrame(idx)
		if not cf then
			-- A freshly cloned extra table may not have replicated / streamed in yet: retry.
			seatRetry += 1
			local my = seatRetry
			task.spawn(pcall, function()
				local char = player and player.Character
				local root = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
				if root and player then player:RequestStreamAroundAsync(root.Position, 2) end
			end)
			task.delay(0.3, function()
				if my == seatRetry and seatRetry < 60 then refreshSeat() end
			end)
		else
			seatRetry = 0
		end
		local wasNil = seatHome == nil
		seatHome = cf
		setJumpLock(true)
		if wasNil then yaw, pitch = 0, 0 end
		refreshActive()
		if wasNil and cf and mode ~= "Off" then
			CameraController.ReturnHome(0.8)
		end
	else
		seatHome = nil
		homeOverride = nil
		tableInfo.tableId = ""
		setJumpLock(false)
		refreshActive()
	end
end

local function onTableState(tableId, state, endsAt, info)
	if type(tableId) ~= "string" then return end
	local myTable = player and player:GetAttribute("TableId")
	if type(myTable) == "string" and myTable ~= "" and myTable ~= tableId then return end
	tableInfo.tableId = tableId
	tableInfo.state = state
	tableInfo.endsAt = endsAt
	tableInfo.info = info
	if mode == "Off" or isHeld() then return end
	-- First person stays in the seat all match: only recover from any leftover cinematic.
	if mode == "Cinematic" and (state == "Picking" or state == "Intro" or state == "Waiting" or state == "Reveal") then
		CameraController.ReturnHome(0.5)
	end
end

local function onDrinkResult(tableId, userId, flaskId, success, _pointsDelta, _gauge, _cap, knockedOut, _effect)
	if tableId ~= tableInfo.tableId or mode == "Off" or isHeld() then return end
	if not player or userId ~= player.UserId or knockedOut or flaskId == 0 then return end
	-- tiny FOV beat on our own result, timed with the drink animation's reveal
	local Hands = offsetMods.HandsController
	local delay = (Hands and Hands.GetRevealDelay) and Hands.GetRevealDelay(userId, flaskId) or 0
	task.delay(delay, function()
		if player and player:GetAttribute("ReducedMotion") == true then return end
		CameraController.FovPunch(success and -4 or 5, 0.5)
	end)
end

function CameraController.Init()
	player = Players.LocalPlayer
	camera = workspace.CurrentCamera
	Remotes = require(Shared:WaitForChild("Remotes"))

	-- Look input: right stick via the Input Action System (own runtime context, client-only).
	local ctx = Instance.new("InputContext")
	ctx.Name = "BrewCameraContext"
	ctx.Priority = 1500
	ctx.Sink = false
	local action = Instance.new("InputAction")
	action.Name = "Look"
	action.Type = Enum.InputActionType.Direction2D
	local pad = Instance.new("InputBinding")
	pad.Name = "Gamepad"
	pad.KeyCode = Enum.KeyCode.Thumbstick2
	pad.Parent = action
	action.Parent = ctx
	ctx.Enabled = false
	ctx.Parent = script
	lookAction = action
	modeChanged.Event:Connect(function(m)
		ctx.Enabled = (m ~= "Off")
	end)
end

function CameraController.Start()
	if not player then return end
	workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(function()
		camera = workspace.CurrentCamera
	end)
	RunService:BindToRenderStep(RENDER_NAME, Enum.RenderPriority.Camera.Value + 1, step)

	-- Mouse: hold right button to look (cursor stays free for flask hover otherwise).
	UserInputService.InputBegan:Connect(function(input, gp)
		if gp or mode ~= "Home" then return end
		if input.UserInputType == Enum.UserInputType.MouseButton2 then
			mouseLooking = true
			UserInputService.MouseBehavior = Enum.MouseBehavior.LockCurrentPosition
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton2 and mouseLooking then
			mouseLooking = false
			UserInputService.MouseBehavior = Enum.MouseBehavior.Default
		end
	end)
	UserInputService.InputChanged:Connect(function(input, gp)
		if gp or mode ~= "Home" then return end
		if input.UserInputType == Enum.UserInputType.Touch then
			touchDelta += Vector2.new(input.Delta.X, input.Delta.Y)
		end
	end)

	player:GetAttributeChangedSignal("SeatIndex"):Connect(refreshSeat)
	player:GetAttributeChangedSignal("TableId"):Connect(refreshSeat)
	-- Become Rosie: the character is swapped for Rosie's body while TableId/SeatIndex are set; re-seat.
	player:GetAttributeChangedSignal("IsHostRosie"):Connect(function()
		task.defer(refreshSeat)
	end)
	-- Watchdog: seated (TableId + SeatIndex) but no seat camera yet (table streamed in late, a
	-- character swap raced the attributes) -> try again. Cheap: one attribute read per second.
	task.spawn(function()
		while true do
			task.wait(1)
			local idx = player and player:GetAttribute("SeatIndex")
			local tid = player and player:GetAttribute("TableId")
			if type(idx) == "number" and idx > 0 and type(tid) == "string" and tid ~= "" then
				if tableInfo.tableId ~= tid or seatHome == nil or mode == "Off" then
					refreshSeat()
				end
			end
		end
	end)
	player.CharacterAdded:Connect(function()
		jumpDisabledHumanoid = nil
		task.defer(refreshSeat)
	end)
	task.defer(refreshSeat)

	if Remotes and Remotes.TableState then
		Remotes.TableState.OnClientEvent:Connect(onTableState)
	end
	if Remotes and Remotes.DrinkResult then
		Remotes.DrinkResult.OnClientEvent:Connect(onDrinkResult)
	end
end

return CameraController
