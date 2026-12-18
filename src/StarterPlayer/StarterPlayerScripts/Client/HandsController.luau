-- Client.HandsController (owner: Agent C, client match)
-- First-person viewmodel: a local copy of the player's own arms (cloned from the character, Shirt +
-- BodyColors kept; avatars without a classic Shirt get dark sleeves with a pink cuff) parented to the
-- camera, resting low at the bottom of the screen with a subtle breathing sway.
-- When the local player drinks (DrinkResult for our userId, flaskId > 0): the right hand reaches to the
-- chosen flask, a local clone of that flask (liquid colour kept) appears in the hand, it is raised to the
-- mouth with a tilt while the camera tilts back, held, lowered, and the result is revealed at
-- RevealDelay(). The real table flask is hidden locally for the duration. Selecting a flask plays a
-- tiny reach toward it. Reduced motion (LocalPlayer attribute ReducedMotion) plays a short version.
--
-- PUBLIC API:
--   HandsController.GetCameraOffset() -> CFrame          (CameraController multiplies it in)
--   HandsController.GetRevealDelay(userId, flaskId) -> number   seconds from DrinkResult to the
--        moment the outcome should be shown (0 when no animation plays for that result)
--   HandsController.IsHoldingResult() -> boolean          our drink is playing and not yet revealed
--   HandsController.WaitForReveal()                        yields until the current drink is revealed
--   HandsController.PlayDrink(flaskId) / Reach(flaskId)    (auto-driven; exposed for testing)
--   HandsController.SetVisible(on)                         force-hide (nil/true = automatic)
--   HandsController.Revealed : RBXScriptSignal(flaskId)
-- Hand skins (Monetization v2): the server sets LocalPlayer attribute EquippedHandSkin (Config.HandSkins key,
-- "" = the avatar's own shirt/colours). A skin replaces the shirt with its sleeve colour/material and cuff
-- colour/material; the viewmodel rebuilds when the attribute changes. Only the wearer sees it (local).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Theme = require(Shared:WaitForChild("Theme"))
local Config = require(Shared:WaitForChild("Config"))

local HandsController = {}

local S = 0.4 -- viewmodel units -> studs (keeps the arms inside the near space, never clipping the counter)
local FULL = { reach = 0.36, grab = 0.46, raise = 0.92, drink = 1.18, lower = 1.48, done = 1.72, reveal = 1.32 }
local SHORT = { reach = 0.0, grab = 0.0, raise = 0.22, drink = 0.36, lower = 0.56, done = 0.7, reveal = 0.5 }
local HELD_SCALE = 0.7 -- flask size in viewmodel units (1 = real size)
local SLEEVE = Theme.Color.Rose:Lerp(Theme.Color.Ink, 0.5) -- dark rose sleeves, pink cuffs

local revealed = Instance.new("BindableEvent")
HandsController.Revealed = revealed.Event

local player: Player? = nil
local Remotes = nil
local vm: Model? = nil
local arms: { [string]: { pieces: { { part: BasePart, rel: CFrame } } } } = {}
local builtFor: Model? = nil
local forced: boolean? = nil
local visible = false
local anim: any = nil -- current drink
local reach: any = nil -- small select reach
local camOffset = CFrame.identity
local smoothR = nil :: CFrame?

local function mod(name: string)
	local inst = script.Parent:FindFirstChild(name)
	if not inst then return nil end
	local ok, m = pcall(require, inst)
	return ok and type(m) == "table" and m or nil
end

local function reduced(): boolean
	return player ~= nil and player:GetAttribute("ReducedMotion") == true
end

------------------------------------------------------------------------
-- Math helpers (camera space, viewmodel units)
------------------------------------------------------------------------
local function ease(a: number): number -- smoothstep-ish cubic in/out
	a = math.clamp(a, 0, 1)
	return a < 0.5 and 4 * a * a * a or 1 - (-2 * a + 2) ^ 3 / 2
end

local function easeOut(a: number): number
	a = math.clamp(a, 0, 1)
	return 1 - (1 - a) ^ 3
end

local function phase(t: number, a: number, b: number): number
	if b <= a then return t >= b and 1 or 0 end
	return math.clamp((t - a) / (b - a), 0, 1)
end

local function lerpCF(a: CFrame, b: CFrame, k: number): CFrame
	return a:Lerp(b, k)
end

-- Hand frame: origin at the hand, +Y up the arm toward the shoulder, front (-Z) facing camera-up.
local function armFrame(hand: Vector3, shoulder: Vector3, twist: number?): CFrame
	local up = shoulder - hand
	if up.Magnitude < 1e-3 then up = Vector3.new(0, -1, 1) end
	up = up.Unit
	local back = Vector3.new(0, -1, 0)
	back -= up * back:Dot(up)
	if back.Magnitude < 1e-3 then back = Vector3.new(0, 0, 1) end
	back = back.Unit
	local right = up:Cross(back)
	local cf = CFrame.fromMatrix(hand, right, up, back)
	if twist and twist ~= 0 then cf *= CFrame.Angles(0, twist, 0) end
	return cf
end

local function scaled(cf: CFrame): CFrame
	return cf - cf.Position + cf.Position * S
end

-- arm pieces are drawn a little smaller than life so they sit low in the frame
local ARM = 0.7
local function scaledArm(cf: CFrame): CFrame
	return cf - cf.Position + cf.Position * S * ARM
end

------------------------------------------------------------------------
-- Viewmodel construction
------------------------------------------------------------------------
local function prepPart(p: BasePart)
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.CastShadow = false
	p.Massless = true
	p.LocalTransparencyModifier = 0
end

local function clonePart(src: BasePart?): BasePart?
	if not src then return nil end
	local was = src.Archivable
	src.Archivable = true
	local ok, c = pcall(function() return src:Clone() end)
	src.Archivable = was
	if not ok or not c then return nil end
	for _, ch in c:GetChildren() do
		if not ch:IsA("SurfaceAppearance") and not ch:IsA("SpecialMesh") and not ch:IsA("Decal") then
			ch:Destroy()
		end
	end
	prepPart(c)
	return c
end

local function material(name: any, default: Enum.Material): Enum.Material
	if type(name) ~= "string" then return default end
	local ok, m = pcall(function() return (Enum.Material :: any)[name] end)
	return ok and m or default
end

-- Equipped skin (Config.HandSkins entry with colours) or nil for the avatar's own look.
local function currentSkin(): any
	local key = player and player:GetAttribute("EquippedHandSkin")
	if type(key) ~= "string" or key == "" or key == "Default" then return nil end
	local skin = Config.GetHandSkin and Config.GetHandSkin(key)
	if skin and typeof(skin.sleeve) == "Color3" then return skin end
	return nil
end

local activeSkin: any = nil -- skin the current viewmodel was built with

local function cuff(parent: Instance, width: number): BasePart
	local p = Instance.new("Part")
	p.Name = "Cuff"
	p.Shape = Enum.PartType.Cylinder
	p.Material = activeSkin and material(activeSkin.cuffMaterial, Enum.Material.SmoothPlastic) or Enum.Material.SmoothPlastic
	p.Color = activeSkin and typeof(activeSkin.cuff) == "Color3" and activeSkin.cuff or Theme.Color.PinkSoft
	if p.Material == Enum.Material.Foil or p.Material == Enum.Material.Metal then
		p.Reflectance = 0.15
	end
	p.Size = Vector3.new(0.16, width, width) * S * ARM
	prepPart(p)
	p.Parent = parent
	return p
end

local function destroyVm()
	if vm then vm:Destroy() end
	vm = nil
	arms = {}
	builtFor = nil
end

local function buildArm(char: Model?, side: string, hasShirt: boolean): { pieces: { { part: BasePart, rel: CFrame } } }
	local pieces = {}
	local function add(p: BasePart?, rel: CFrame, sleeve: boolean)
		if not p then return end
		p.Size *= S * ARM
		if sleeve and not hasShirt then
			p.Color = activeSkin and activeSkin.sleeve or SLEEVE
			p.Material = activeSkin and material(activeSkin.sleeveMaterial, Enum.Material.Fabric) or Enum.Material.Fabric
			local sa = p:FindFirstChildOfClass("SurfaceAppearance")
			if sa then sa:Destroy() end
			if p:IsA("MeshPart") then pcall(function() (p :: MeshPart).TextureID = "" end) end
		end
		p.Parent = vm
		table.insert(pieces, { part = p, rel = scaledArm(rel) })
	end
	local r15Hand = char and char:FindFirstChild(side .. "Hand") :: BasePart?
	local r6Arm = char and char:FindFirstChild(side .. " Arm") :: BasePart?
	if r15Hand and r15Hand:IsA("BasePart") then
		local hand = clonePart(r15Hand)
		local lower = clonePart(char:FindFirstChild(side .. "LowerArm") :: BasePart?)
		local upper = clonePart(char:FindFirstChild(side .. "UpperArm") :: BasePart?)
		local hy = r15Hand.Size.Y
		local ly = lower and lower.Size.Y or 1.17
		local uy = upper and upper.Size.Y or 1.29
		add(hand, CFrame.identity, false)
		local yL = hy / 2 + ly / 2 - 0.06
		add(lower, CFrame.new(0, yL, 0), true)
		add(upper, CFrame.new(0, yL + ly / 2 + uy / 2 - 0.08, 0), true)
		if not hasShirt then
			local c = cuff(vm :: Model, 1.07)
			table.insert(pieces, { part = c, rel = scaledArm(CFrame.new(0, hy / 2 + 0.06, 0) * CFrame.Angles(0, 0, math.rad(90))) })
		end
	elseif r6Arm and r6Arm:IsA("BasePart") then
		local a = clonePart(r6Arm)
		add(a, CFrame.new(0, 0.55, 0), not hasShirt)
		if a and not hasShirt then
			-- bare R6 arm: dark sleeve block + skin fist
			local fist = Instance.new("Part")
			fist.Name = "Fist"
			fist.Color = r6Arm.Color
			fist.Material = Enum.Material.SmoothPlastic
			fist.Size = Vector3.new(1.02, 0.5, 1.02) * S * ARM
			prepPart(fist)
			fist.Parent = vm
			table.insert(pieces, { part = fist, rel = scaledArm(CFrame.identity) })
			local c = cuff(vm :: Model, 1.08)
			table.insert(pieces, { part = c, rel = scaledArm(CFrame.new(0, 0.3, 0) * CFrame.Angles(0, 0, math.rad(90))) })
		end
	else
		-- no character arms (not loaded yet): simple sleeve + hand
		local skin = Color3.fromRGB(234, 184, 146)
		local bc = char and char:FindFirstChildOfClass("BodyColors")
		if bc then skin = side == "Right" and bc.RightArmColor3 or bc.LeftArmColor3 end
		local hand = Instance.new("Part")
		hand.Name = side .. "Hand"
		hand.Color = skin
		hand.Size = Vector3.new(0.95, 0.4, 0.95)
		prepPart(hand)
		local arm = Instance.new("Part")
		arm.Name = side .. "Sleeve"
		arm.Size = Vector3.new(1, 2.4, 1)
		prepPart(arm)
		add(hand, CFrame.identity, false)
		add(arm, CFrame.new(0, 1.4, 0), true)
		local c = cuff(vm :: Model, 1.07)
		table.insert(pieces, { part = c, rel = scaledArm(CFrame.new(0, 0.25, 0) * CFrame.Angles(0, 0, math.rad(90))) })
	end
	return { pieces = pieces }
end

local function buildVm()
	destroyVm()
	local cam = workspace.CurrentCamera
	if not cam or not player then return end
	local char = player.Character
	local m = Instance.new("Model")
	m.Name = "BrewHands"
	vm = m
	activeSkin = currentSkin()
	local shirt = char and char:FindFirstChildOfClass("Shirt")
	local hasShirt = shirt ~= nil and activeSkin == nil -- an equipped skin replaces the shirt
	if hasShirt and shirt then
		local ok, s = pcall(function()
			local was = shirt.Archivable
			shirt.Archivable = true
			local c = shirt:Clone()
			shirt.Archivable = was
			return c
		end)
		if ok and s then s.Parent = m end
		local bc = char and char:FindFirstChildOfClass("BodyColors")
		if bc then
			local ok2, b = pcall(function()
				bc.Archivable = true
				return bc:Clone()
			end)
			if ok2 and b then b.Parent = m end
		end
	end
	arms.Right = buildArm(char, "Right", hasShirt)
	arms.Left = buildArm(char, "Left", hasShirt)
	if hasShirt then
		local hum = Instance.new("Humanoid")
		hum.RequiresNeck = false
		hum.BreakJointsOnDeath = false
		hum.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
		hum.HealthDisplayType = Enum.HumanoidHealthDisplayType.AlwaysOff
		local charHum = char and char:FindFirstChildOfClass("Humanoid")
		if charHum then hum.RigType = charHum.RigType end
		pcall(function() hum.EvaluateStateMachine = false end)
		hum.Parent = m
	end
	m.Parent = cam
	builtFor = char
end

------------------------------------------------------------------------
-- Visibility
------------------------------------------------------------------------
local function wantVisible(): boolean
	if forced == false or not player then return false end
	local seat = player:GetAttribute("SeatIndex")
	if type(seat) ~= "number" or seat <= 0 then return false end
	if player:GetAttribute("KnockedOut") == true and not anim then return false end
	local Cam = mod("CameraController")
	if Cam and Cam.IsFirstPerson then
		return Cam.IsFirstPerson() == true
	end
	return Cam ~= nil and Cam.IsActive and Cam.IsActive() == true
end

function HandsController.SetVisible(on: boolean?)
	forced = on
end

local function setPartsVisible(on: boolean)
	if not vm then return end
	for _, d in vm:GetDescendants() do
		if d:IsA("BasePart") then d.LocalTransparencyModifier = on and 0 or 1 end
	end
end

------------------------------------------------------------------------
-- Flasks
------------------------------------------------------------------------
local function tableFlask(flaskId: number): Model?
	local Sel = mod("SelectionController")
	local models = Sel and Sel.GetFlaskModels and Sel.GetFlaskModels()
	return models and models[flaskId] or nil
end

-- Shared.FlaskModels template for a counter flask (NpcHost sets attribute ModelName on every flask).
local function templateFor(src: Model?): Model?
	local models = Shared:FindFirstChild("FlaskModels")
	if not models then return nil end
	local name = src and src:GetAttribute("ModelName")
	local t = type(name) == "string" and models:FindFirstChild(name) or nil
	if not t and src then
		-- older tables: guess from the parts (Shoulder = tall, GlassTop = squat)
		if src:FindFirstChild("Shoulder", true) then
			t = models:FindFirstChild("Flask_Tall")
		elseif src:FindFirstChild("GlassTop", true) then
			t = models:FindFirstChild("Flask_Squat")
		end
	end
	return (t or models:FindFirstChild("Flask_Round")) :: Model?
end

-- Local-only visibility of a counter flask. At solo bars the server already hides the picked flask
-- (Transparency 1, attribute Hidden) the moment DrinkResult fires; we show it again locally until the
-- hand grabs it, then hide it, and finally put it back to whatever the server state is.
local function setFlaskShown(m: Model?, shown: boolean, template: Model?)
	if not m then return end
	local serverHidden = m:GetAttribute("Hidden") == true
	for _, d in m:GetDescendants() do
		if d:IsA("BasePart") then
			if shown and serverHidden and template then
				local tp = template:FindFirstChild(d.Name, true)
				if tp and tp:IsA("BasePart") and d.Transparency ~= tp.Transparency then d.Transparency = tp.Transparency end
			end
			d.LocalTransparencyModifier = shown and 0 or 1
		elseif d:IsA("Light") then
			d.Enabled = shown
		elseif d:IsA("ParticleEmitter") or d:IsA("BillboardGui") then
			(d :: any).Enabled = shown
		end
	end
end

local function restoreFlask(m: Model?)
	if not m or not m.Parent then return end
	local serverHidden = m:GetAttribute("Hidden") == true
	for _, d in m:GetDescendants() do
		if d:IsA("BasePart") then
			if serverHidden then d.Transparency = 1 end
			d.LocalTransparencyModifier = 0
		elseif d:IsA("Light") or d:IsA("ParticleEmitter") or d:IsA("BillboardGui") then
			(d :: any).Enabled = not serverHidden
		end
	end
end

local function setFlaskHidden(m: Model?, hidden: boolean, template: Model?)
	if hidden then
		setFlaskShown(m, false, template)
	else
		restoreFlask(m)
	end
end

-- Local clone of a flask for the hand: built from the Shared.FlaskModels template (tinted with the
-- counter flask's LiquidColor / GlowColor), scaled to viewmodel size, frame at its bounding-box centre.
local function makeHeld(src: Model?): any
	local template = templateFor(src)
	if not template then return nil end
	local was = template.Archivable
	template.Archivable = true
	local ok, m = pcall(function() return template:Clone() end)
	template.Archivable = was
	if not ok or not m then return nil end
	m.Name = "HeldFlask"
	local liquidColor = src and src:GetAttribute("LiquidColor")
	local glowColor = src and src:GetAttribute("GlowColor")
	if typeof(liquidColor) ~= "Color3" and src then
		local l = src:FindFirstChild("Liquid", true)
		if l and l:IsA("BasePart") then liquidColor = l.Color end
	end
	for _, d in m:GetDescendants() do
		if d:IsA("BasePart") then
			prepPart(d)
			if d.Name == "Liquid" and typeof(liquidColor) == "Color3" then d.Color = liquidColor end
		elseif d:IsA("BillboardGui") or d:IsA("Script") or d:IsA("LocalScript") then
			d:Destroy()
		elseif d:IsA("Light") then
			local c = typeof(glowColor) == "Color3" and glowColor or liquidColor
			if typeof(c) == "Color3" then (d :: Light).Color = c end
			(d :: Light).Enabled = true
		end
	end
	local base = 1
	local ok2 = pcall(function()
		base = m:GetScale()
		m:ScaleTo(base * S) -- viewmodel scale k = 1
	end)
	if not ok2 then
		m:Destroy()
		return nil
	end
	local center, size = m:GetBoundingBox()
	local pivot = m:GetPivot()
	-- frame at the bounding-box centre, +Y = the flask's up axis (models are authored upright)
	local frame = CFrame.fromMatrix(center.Position, pivot.RightVector, pivot.UpVector)
	local rel = frame:ToObjectSpace(pivot)
	return {
		model = m,
		base = base,
		k = 1,
		relRot = rel - rel.Position,
		relPos = rel.Position, -- studs at k = 1
		height = size.Y / S, -- viewmodel units at k = 1
		width = math.max(size.X, size.Z) / S,
	}
end

local function setHeldScale(held: any, k: number)
	if math.abs(held.k - k) < 0.004 then return end
	held.k = k
	pcall(function() held.model:ScaleTo(held.base * S * k) end)
end

local function placeHeld(held: any, cam: Camera, f: CFrame)
	held.model:PivotTo(cam.CFrame * scaled(f) * (held.relRot + held.relPos * held.k))
end

------------------------------------------------------------------------
-- Poses (camera space, viewmodel units)
------------------------------------------------------------------------
local SHOULDER_R = Vector3.new(2.0, -3.1, 0.3)
local SHOULDER_L = Vector3.new(-2.9, -2.9, -0.4)
local REST_R = Vector3.new(1.55, -1.9, -2.85)
local REST_L = Vector3.new(-1.45, -1.9, -2.75)
local REST_TWIST = 0 -- degrees about the arm axis (0 = backs of the hands up)
local GRIP_TWIST = 0 -- palm turned toward the flask

-- tuning hook: numeric attributes on this ModuleScript override the pose constants at runtime
local function tune(name: string, default: any): any
	local v = script:GetAttribute(name)
	if v ~= nil and typeof(v) == typeof(default) then return v end
	return default
end

local function restHand(side: string, t: number): Vector3
	local ms = reduced() and 0.2 or 1
	local breathe = math.sin(t * 1.5) * 0.025 * ms
	local sway = math.sin(t * 0.7 + (side == "Right" and 0 or 1.7)) * 0.02 * ms
	local r = tune("RestR", REST_R)
	local base = side == "Right" and r or Vector3.new(-r.X, r.Y, r.Z)
	return base + Vector3.new(sway, breathe, 0)
end

-- Camera-space direction to a world point, placed at depth d.
local function screenPointAtDepth(cam: Camera, world: Vector3, d: number): Vector3?
	local v = cam.CFrame:PointToObjectSpace(world)
	if v.Z > -0.1 then return nil end
	return v * (d / -v.Z)
end

-- Hand placement for a flask frame: grip on the flask's right side, a bit below the middle.
local function gripFromFlask(f: CFrame, held: any): Vector3
	local w = held and held.width * held.k or 0.8
	local h = held and held.height * held.k or 1.4
	return (f * CFrame.new(w * 0.5, -h * 0.12, 0)).Position
end

------------------------------------------------------------------------
-- Drink animation
------------------------------------------------------------------------
function HandsController.GetRevealDelay(userId: number?, flaskId: number?): number
	if not player or userId ~= player.UserId then return 0 end
	if type(flaskId) ~= "number" or flaskId <= 0 then return 0 end
	if not wantVisible() then return 0 end
	return (reduced() and SHORT or FULL).reveal
end

function HandsController.IsHoldingResult(): boolean
	return anim ~= nil and not anim.revealed
end

function HandsController.WaitForReveal()
	local t0 = os.clock()
	while anim and not anim.revealed and os.clock() - t0 < 4 do
		task.wait()
	end
end

local function finishAnim()
	if not anim then return end
	if anim.held then anim.held.model:Destroy() end
	if anim.source and anim.source.Parent then setFlaskHidden(anim.source, false) end
	if not anim.revealed then
		anim.revealed = true
		revealed:Fire(anim.flaskId)
	end
	anim = nil
	camOffset = CFrame.identity
end

function HandsController.PlayDrink(flaskId: number)
	if anim then finishAnim() end
	if not vm or builtFor ~= (player and player.Character) then buildVm() end
	local cam = workspace.CurrentCamera
	if not cam then return end
	local src = tableFlask(flaskId)
	local held = makeHeld(src)
	local T = reduced() and SHORT or FULL
	-- where the hand meets the table flask on screen; the held clone starts at the size the table
	-- flask appears on screen and grows to HELD_SCALE as it comes up to the mouth
	local grabDepth = 3.0
	local grabPos: Vector3? = nil
	local k0 = HELD_SCALE
	if src then
		local c = src:GetBoundingBox()
		grabPos = screenPointAtDepth(cam, c.Position, grabDepth)
		local dist = (c.Position - cam.CFrame.Position).Magnitude
		if dist > 0.5 then k0 = math.clamp(grabDepth / dist, HELD_SCALE * 0.5, HELD_SCALE * 1.3) end
	end
	grabPos = grabPos or Vector3.new(0.15, -0.75, -grabDepth)
	if held then setHeldScale(held, k0) end
	if held then
		held.model.Parent = vm or cam
		for _, d in held.model:GetDescendants() do
			if d:IsA("BasePart") then
				d.LocalTransparencyModifier = 1
			elseif d:IsA("Light") then
				d.Enabled = false
			end
		end
	end
	anim = {
		t0 = os.clock(),
		T = T,
		flaskId = flaskId,
		source = src,
		held = held,
		grabPos = grabPos,
		k0 = k0,
		startCF = CFrame.new(grabPos) * (cam.CFrame - cam.CFrame.Position):Inverse(),
		shown = false,
		revealed = false,
		upright = (cam.CFrame - cam.CFrame.Position):Inverse(), -- world-upright in camera space
		template = templateFor(src),
	}
	if src then
		if T.grab <= 0 then
			setFlaskHidden(src, true)
		else
			setFlaskShown(src, true, anim.template)
		end
	end
end

function HandsController.Reach(flaskId: number)
	if anim or reduced() then return end
	local cam = workspace.CurrentCamera
	local src = tableFlask(flaskId)
	if not cam or not src then return end
	local c = src:GetBoundingBox()
	local p = screenPointAtDepth(cam, c.Position + Vector3.new(0, 0.4, 0), 3.2)
	if p then reach = { t0 = os.clock(), target = p } end
end

-- Flask frame (camera space, viewmodel units) at time t. Phases:
--   0 .. grab     the flask lifts off the counter and floats into the open right hand (a little magic,
--                 like Rosie's own drink), growing from its on-screen size to hand size
--   grab .. raise brought up to the mouth, tilting back
--   raise .. drink tipped further while drinking
--   drink .. lower lowered out of view
local RECEIVE_POS = Vector3.new(0.32, -0.98, -2.3)
local MOUTH_TIP = Vector3.new(0.0, -0.85, -0.9) -- where the flask's neck meets the mouth
local MOUTH_TILT, TIPPED_TILT = 100, 120 -- degrees from upright, neck toward the camera

local function receiveFrame(): CFrame
	return CFrame.new(tune("ReceivePos", RECEIVE_POS)) * CFrame.Angles(math.rad(-6), 0, math.rad(-8))
end

-- Flask centre frame with its neck tip at `tip`, tilted `deg` back toward the camera.
local function drinkFrame(tip: Vector3, deg: number, h: number, roll: number): CFrame
	local rot = CFrame.Angles(math.rad(deg), 0, math.rad(roll))
	return CFrame.new(tip - rot.UpVector * (h * 0.5)) * rot
end

local function flaskFrame(a: any, t: number): CFrame
	local T = a.T
	local h = a.held and a.held.height * HELD_SCALE or 1.2
	local RECEIVE = receiveFrame()
	local tip = tune("MouthTip", MOUTH_TIP)
	local mouth = drinkFrame(tip + Vector3.new(0, -0.08, -0.08), tune("MouthTilt", MOUTH_TILT), h, -6)
	local tipped = drinkFrame(tip, tune("TippedTilt", TIPPED_TILT), h, -9)
	local down = CFrame.new(0.85, -2.4, -1.7) * CFrame.Angles(math.rad(12), 0, math.rad(-14))
	if t < T.grab then
		local k = ease(phase(t, 0, T.grab))
		local cf = lerpCF(a.startCF, RECEIVE, k)
		return cf + Vector3.new(0, math.sin(k * math.pi) * 0.35, 0)
	elseif t < T.raise then
		local k = ease(phase(t, T.grab, T.raise))
		local cf = lerpCF(T.grab > 0 and RECEIVE or CFrame.new(0.7, -2.1, -1.8), mouth, k)
		return cf + Vector3.new(0, math.sin(k * math.pi) * 0.1, 0)
	elseif t < T.drink then
		local k = ease(phase(t, T.raise, T.drink))
		return lerpCF(mouth, tipped, k)
	else
		local k = ease(phase(t, T.drink, T.lower))
		return lerpCF(tipped, down, k)
	end
end

local function heldScaleAt(a: any, t: number): number
	local T = a.T
	if t < T.grab then
		return a.k0 + (HELD_SCALE - a.k0) * ease(phase(t, 0, T.grab))
	end
	return HELD_SCALE
end

local function showHeld(a: any)
	if a.shown then return end
	a.shown = true
	if a.source then setFlaskHidden(a.source, true) end
	if a.held then
		for _, d in a.held.model:GetDescendants() do
			if d:IsA("BasePart") then
				d.LocalTransparencyModifier = 0
			elseif d:IsA("Light") then
				d.Enabled = true
			end
		end
	end
end

local function stepAnim(cam: Camera, now: number): (Vector3?, Vector3?, number?)
	local a = anim
	if not a then return nil, nil, nil end
	local T = a.T
	local t = now - a.t0
	local dbg = player and player:GetAttribute("HandsDebugT")
	if type(dbg) == "number" then t = dbg end -- testing: freeze the drink at a given time
	local rightHand: Vector3
	local leftDip = 0
	local grip = 0 -- 0 = palm down (resting), 1 = palm turned to hold the flask

	-- camera tilts back while drinking
	local tilt = 0
	if not reduced() then
		if t < T.raise then
			tilt = ease(phase(t, T.grab + (T.raise - T.grab) * 0.4, T.raise)) * 7
		elseif t < T.drink then
			tilt = 7 + ease(phase(t, T.raise, T.drink)) * 4
		else
			tilt = 11 * (1 - ease(phase(t, T.drink, T.lower)))
		end
	end
	camOffset = CFrame.Angles(math.rad(tilt), 0, math.rad(-tilt * 0.12))

	if t < T.lower then
		showHeld(a)
		local f = flaskFrame(a, t)
		if a.held then
			setHeldScale(a.held, heldScaleAt(a, t))
			placeHeld(a.held, cam, f)
		end
		if t < T.grab then
			-- the hand rises to meet the floating flask, closing on it at the end
			local k = ease(phase(t, 0, T.grab))
			local receiveHand = gripFromFlask(receiveFrame(), a.held and { width = a.held.width, height = a.held.height, k = HELD_SCALE })
			rightHand = restHand("Right", now):Lerp(receiveHand, k)
			grip = k
			leftDip = k * 0.06
		else
			rightHand = gripFromFlask(f, a.held)
			grip = 1
			leftDip = 0.06 + ease(phase(t, T.grab, T.raise)) * 0.06
		end
	else
		-- flask gone below the screen; the hand comes back up to rest
		if a.held and a.held.model.Parent then
			a.held.model:Destroy()
		end
		local k = easeOut(phase(t, T.lower, T.done))
		local from = Vector3.new(1.2, -2.6, -2.2)
		rightHand = from:Lerp(restHand("Right", now), k)
		leftDip = 0.12 * (1 - k)
		grip = 1 - k
	end

	if not a.revealed and t >= T.reveal then
		a.revealed = true
		revealed:Fire(a.flaskId)
	end
	if t >= T.done then
		finishAnim()
	end
	return rightHand, restHand("Left", now) - Vector3.new(0, leftDip, 0), grip
end

function HandsController.GetCameraOffset(): CFrame
	return camOffset
end

------------------------------------------------------------------------
-- Per-frame
------------------------------------------------------------------------
local function placeArm(side: string, frame: CFrame, cam: Camera)
	local arm = arms[side]
	if not arm then return end
	local base = cam.CFrame * scaled(frame)
	for _, pc in arm.pieces do
		pc.part.CFrame = base * pc.rel
	end
end

local function step()
	local cam = workspace.CurrentCamera
	if not cam or not player then return end
	local want = wantVisible()
	if want and (not vm or builtFor ~= player.Character or vm.Parent ~= cam) then
		buildVm()
	end
	if not vm then return end
	if want ~= visible then
		visible = want
		setPartsVisible(want)
		if not want then
			if anim then finishAnim() end
			smoothR = nil
		end
	end
	if not want then
		camOffset = CFrame.identity
		return
	end
	local now = os.clock()
	local rh, lh, grip = stepAnim(cam, now)
	if not rh then
		grip = 0
		camOffset = CFrame.identity
		rh = restHand("Right", now)
		lh = restHand("Left", now)
		if reach then
			local t = now - reach.t0
			local k = t < 0.14 and easeOut(t / 0.14) or 1 - ease((t - 0.14) / 0.3)
			if t > 0.44 then
				reach = nil
			else
				rh = rh:Lerp(reach.target, 0.32 * k)
			end
		end
	end
	local rest = math.rad(tune("RestTwist", REST_TWIST))
	local gt = math.rad(tune("GripTwist", GRIP_TWIST))
	local sh = tune("ShoulderR", SHOULDER_R)
	local rf = armFrame(rh, sh, rest * (1 - (grip or 0)) + gt * (grip or 0))
	local lf = armFrame(lh :: Vector3, Vector3.new(-sh.X, sh.Y, sh.Z), -rest)
	-- light smoothing on the right hand so pose switches never pop
	if smoothR then
		smoothR = smoothR:Lerp(rf, 0.6)
	else
		smoothR = rf
	end
	placeArm("Right", smoothR :: CFrame, cam)
	placeArm("Left", lf, cam)
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------
local function onDrinkResult(tableId, userId, flaskId)
	if not player or userId ~= player.UserId then return end
	local myTable = player:GetAttribute("TableId")
	if type(myTable) == "string" and myTable ~= "" and tableId ~= myTable then return end
	if HandsController.GetRevealDelay(userId, flaskId) <= 0 then return end
	HandsController.PlayDrink(flaskId)
end

function HandsController.Init()
	player = Players.LocalPlayer
	Remotes = require(Shared:WaitForChild("Remotes"))
end

function HandsController.Start()
	if not player then return end
	RunService:BindToRenderStep("BrewHands", Enum.RenderPriority.Camera.Value + 2, function()
		local ok, err = pcall(step)
		if not ok then
			warn("[HandsController] " .. tostring(err))
			RunService:UnbindFromRenderStep("BrewHands")
		end
	end)
	if Remotes and Remotes.DrinkResult then
		Remotes.DrinkResult.OnClientEvent:Connect(onDrinkResult)
	end
	local Sel = mod("SelectionController")
	if Sel and Sel.Changed then
		Sel.Changed:Connect(function(selected, reason)
			if reason == "select" and type(selected) == "number" then
				HandsController.Reach(selected)
			end
		end)
	end
	player.CharacterAdded:Connect(function()
		task.defer(destroyVm)
	end)
	-- hand skin changed (shop equip / Lab Pass lapse): rebuild the viewmodel next frame, never mid-drink
	player:GetAttributeChangedSignal("EquippedHandSkin"):Connect(function()
		task.spawn(function()
			while anim do task.wait(0.1) end
			if currentSkin() ~= activeSkin then destroyVm() end
		end)
	end)
	-- testing hook (client-local attribute): set HandsDebugDrink = flaskId to play the drink animation
	player:GetAttributeChangedSignal("HandsDebugDrink"):Connect(function()
		local id = player and player:GetAttribute("HandsDebugDrink")
		if type(id) == "number" and id > 0 then
			HandsController.PlayDrink(id)
		end
	end)
end

return HandsController
