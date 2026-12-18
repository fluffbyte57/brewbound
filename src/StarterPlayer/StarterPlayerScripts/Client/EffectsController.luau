-- Client.EffectsController (owner: Agent C, client match; was Agent D)
-- First person: our own drink outcome (sounds, hiccup, knockout) waits for HandsController's drink
-- animation reveal; knockouts no longer cut the camera to a face (FOV push + caption only).
-- * Gauge-scaled screen blur, colour shift and camera sway (local player's Gauge/GaugeCap attributes).
-- * Reduced motion: Player attribute "ReducedMotion" (boolean, may be set client-side by SettingsGui)
--   or EffectsController.SetReducedMotion(bool). Cuts sway/hiccup/tilt to ~15%.
-- * Fail effects from DrinkResult (applied next round): "Blur" (blur round), "FlipLabels" (flag for UI),
--   "PickTimerMinus1" (hiccup at the next Picking). Every fail also hiccups the camera.
-- * Knockout: fade + tilt + puffball/frog particle burst, slow-mo "FASCINATING!" replay (2 s camera
--   push + caption), then hands off to SpectateController.Begin().
-- * Sounds via Audio API: AudioPlayer -> Wire -> AudioDeviceOutput.
--
-- PUBLIC API:
--   EffectsController.GetCameraOffset() -> CFrame        (CameraController multiplies it in)
--   EffectsController.Hiccup(strength?)
--   EffectsController.PlaySound(key)   keys: "Success" | "Fail" | "Poof" | "Fascinating" | "Select" | "Confirm"
--   EffectsController.SetReducedMotion(on), IsReducedMotion()
--   EffectsController.AreLabelsFlipped() -> boolean; FlipLabelsChanged : RBXScriptSignal(flipped)
--      (also mirrored to LocalPlayer attribute "FlipLabels", client-local)
--   EffectsController.PlayKnockout(userId, seatIndex?, isLocal?)   (auto-run on DrinkResult knockedOut)
--   EffectsController.ShowCaption(text, seconds)
--   EffectsController.KnockoutFinished : RBXScriptSignal(userId)
local Players = game:GetService("Players")
local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")
local TweenService = game:GetService("TweenService")
local Debris = game:GetService("Debris")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Theme = require(Shared:WaitForChild("Theme"))

local EffectsController = {}

-- Sound ids + volumes live in Config.Audio.Effects ("" = silent, never an error).

local REDUCED_SCALE = 0.15
local MAX_GAUGE_BLUR = 7
local FAIL_BLUR = 14
local REPLAY_TIME = 2
local REACTIONS_FROG = "KoAnim_Frog"

local flipChanged = Instance.new("BindableEvent")
EffectsController.FlipLabelsChanged = flipChanged.Event
local koFinished = Instance.new("BindableEvent")
EffectsController.KnockoutFinished = koFinished.Event

local player: Player? = nil
local Remotes = nil
local blur: BlurEffect? = nil
local cc: ColorCorrectionEffect? = nil
local gui: ScreenGui? = nil
local fadeFrame: Frame? = nil
local caption: TextLabel? = nil
local captionScale: UIScale? = nil
local audioFolder: Folder? = nil
local audioPlayers: { [string]: AudioPlayer } = {}

local reducedMotionOverride: boolean? = nil
local smoothedRatio = 0
local hiccupImpulse = 0
local hiccupClock = 0
local koRoll = Instance.new("NumberValue") -- degrees
local failBlurUntil = 0
local labelsFlipped = false
local pending = { Blur = false, FlipLabels = false, PickTimerMinus1 = false }
local flipActiveRound = false
local hasFrogAnim = false
local swayOffset = CFrame.identity

local function mod(name: string)
	local inst = script.Parent:FindFirstChild(name)
	if not inst then return nil end
	local ok, m = pcall(require, inst)
	return ok and m or nil
end

------------------------------------------------------------------------
-- Settings
------------------------------------------------------------------------
function EffectsController.SetReducedMotion(on: boolean)
	reducedMotionOverride = on
	if player then player:SetAttribute("ReducedMotion", on) end
end

function EffectsController.IsReducedMotion(): boolean
	if reducedMotionOverride ~= nil then return reducedMotionOverride end
	return player ~= nil and player:GetAttribute("ReducedMotion") == true
end

local function motionScale(): number
	return EffectsController.IsReducedMotion() and REDUCED_SCALE or 1
end

------------------------------------------------------------------------
-- Pure helpers (testable)
------------------------------------------------------------------------
-- 0..1 intensity from gauge; effects start at 25% of the cap.
function EffectsController.IntensityFor(gauge: number, cap: number): number
	if cap <= 0 then return 0 end
	local r = math.clamp(gauge / cap, 0, 1)
	return math.clamp((r - 0.25) / 0.75, 0, 1)
end

-- Sway angles (degrees) for time t and intensity i, before reduced-motion scaling.
function EffectsController.SwayAngles(t: number, i: number): (number, number, number)
	local amp = (i ^ 1.5) * 2.2
	return math.sin(t * 0.9) * amp * 0.6, math.sin(t * 0.63 + 1.3) * amp, math.sin(t * 0.71 + 0.4) * amp * 0.8
end

------------------------------------------------------------------------
-- Camera offset
------------------------------------------------------------------------
function EffectsController.GetCameraOffset(): CFrame
	return swayOffset
end

function EffectsController.Hiccup(strength: number?)
	hiccupImpulse = math.max(hiccupImpulse, strength or 1)
	hiccupClock = 0
end

------------------------------------------------------------------------
-- Audio (AudioPlayer -> Wire -> AudioDeviceOutput)
------------------------------------------------------------------------
local function buildAudio()
	audioFolder = Instance.new("Folder")
	audioFolder.Name = "BrewboundAudio"
	local output = Instance.new("AudioDeviceOutput")
	output.Name = "Output"
	output.Parent = audioFolder
	for key, entry in (Config.Audio and Config.Audio.Effects or {}) do
		local id = Config.AudioId("Effects", key)
		if id then
			local ap = Instance.new("AudioPlayer")
			ap.Name = key
			ap.Asset = id
			ap.Volume = (type(entry) == "table" and entry.volume) or 1
			ap.Parent = audioFolder
			local wire = Instance.new("Wire")
			wire.Name = key .. "Wire"
			wire.SourceInstance = ap
			wire.TargetInstance = output
			wire.Parent = ap
			audioPlayers[key] = ap
		end
	end
	audioFolder.Parent = SoundService
end

function EffectsController.PlaySound(key: string)
	local ap = audioPlayers[key]
	if not ap then return end
	pcall(function()
		ap:Stop()
		ap.TimePosition = 0
		ap:Play()
	end)
end

------------------------------------------------------------------------
-- UI (runtime ScreenGui owned by this controller)
------------------------------------------------------------------------
local function buildGui()
	if not player then return end
	local pg = player:WaitForChild("PlayerGui", 10)
	if not pg then return end
	local sg = Instance.new("ScreenGui")
	sg.Name = "BrewEffectsGui"
	sg.ResetOnSpawn = false
	sg.IgnoreGuiInset = true
	sg.DisplayOrder = 40
	sg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

	local fade = Instance.new("Frame")
	fade.Name = "Fade"
	fade.Size = UDim2.fromScale(1, 1)
	fade.BackgroundColor3 = Theme.Color.Ink
	fade.BackgroundTransparency = 1
	fade.BorderSizePixel = 0
	fade.Active = false
	fade.Parent = sg

	local cap = Instance.new("TextLabel")
	cap.Name = "Caption"
	cap.AnchorPoint = Vector2.new(0.5, 0.5)
	cap.Position = UDim2.fromScale(0.5, 0.78)
	cap.Size = UDim2.fromScale(0.8, 0.14)
	cap.BackgroundTransparency = 1
	cap.Text = ""
	cap.TextScaled = true
	cap.FontFace = Theme.Font.Title
	cap.TextColor3 = Theme.Color.Pink
	cap.Visible = false
	cap.ZIndex = 2
	cap.Position = UDim2.fromScale(0.5, 0.3)
	cap.Size = UDim2.fromScale(0.6, 0.1)
	local stroke = Instance.new("UIStroke")
	stroke.Thickness = 3
	stroke.Color = Theme.Color.Ink
	stroke.Parent = cap
	local scale = Instance.new("UIScale")
	scale.Parent = cap
	cap.Parent = sg

	sg.Parent = pg
	gui, fadeFrame, caption, captionScale = sg, fade, cap, scale
end

function EffectsController.ShowCaption(text: string, seconds: number)
	if not caption or not captionScale then return end
	caption.Text = text
	caption.Visible = true
	caption.TextTransparency = 0
	captionScale.Scale = 0.4
	TweenService:Create(captionScale, TweenInfo.new(0.35, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1 }):Play()
	local myText = text
	task.delay(seconds, function()
		if caption and caption.Text == myText then
			local tw = TweenService:Create(caption, TweenInfo.new(0.25), { TextTransparency = 1 })
			tw:Play()
			tw.Completed:Wait()
			if caption.Text == myText then caption.Visible = false end
		end
	end)
end

local function fadeTo(transparency: number, t: number)
	if not fadeFrame then return end
	TweenService:Create(fadeFrame, TweenInfo.new(t, Enum.EasingStyle.Sine), { BackgroundTransparency = transparency }):Play()
end

------------------------------------------------------------------------
-- Fail effects / flip flag
------------------------------------------------------------------------
local function setFlipped(on: boolean)
	if labelsFlipped == on then return end
	labelsFlipped = on
	if player then player:SetAttribute("FlipLabels", on) end
	flipChanged:Fire(on)
end

function EffectsController.AreLabelsFlipped(): boolean
	return labelsFlipped
end

local function onTableState(tableId, state)
	local myTable = player and player:GetAttribute("TableId")
	if type(myTable) == "string" and myTable ~= "" and tableId ~= myTable then return end
	if state == "Reveal" then
		if pending.FlipLabels then
			pending.FlipLabels = false
			flipActiveRound = true
			setFlipped(true)
		end
	elseif state == "Picking" then
		if pending.Blur then
			pending.Blur = false
			failBlurUntil = os.clock() + Config.FailEffects.BLUR_DURATION
		end
		if pending.PickTimerMinus1 then
			pending.PickTimerMinus1 = false
			EffectsController.Hiccup(1.2)
		end
	elseif state == "DrinkReveal" or state == "GameOver" or state == "Waiting" then
		if flipActiveRound then
			flipActiveRound = false
			setFlipped(false)
		end
		if state ~= "DrinkReveal" then
			pending.Blur, pending.FlipLabels, pending.PickTimerMinus1 = false, false, false
			failBlurUntil = 0
		end
	end
end

------------------------------------------------------------------------
-- Knockout
------------------------------------------------------------------------
local function headPosition(userId: number, seatIndex: number?): Vector3?
	if userId > 0 then
		local p = Players:GetPlayerByUserId(userId)
		local head = p and p.Character and p.Character:FindFirstChild("Head")
		if head and head:IsA("BasePart") then return head.Position end
	end
	local Cam = mod("CameraController")
	if Cam and seatIndex then
		local cf = Cam.GetSeatCamCFrame(seatIndex)
		if cf then return cf.Position end
	end
	return nil
end

local function burst(pos: Vector3, frog: boolean)
	local holder = Instance.new("Part")
	holder.Name = "BrewKoBurst"
	holder.Anchored = true
	holder.CanCollide = false
	holder.CanQuery = false
	holder.CanTouch = false
	holder.Transparency = 1
	holder.Size = Vector3.one
	holder.CFrame = CFrame.new(pos)
	local puff = Instance.new("ParticleEmitter")
	puff.Texture = "rbxasset://textures/particles/smoke_main.dds"
	puff.Color = frog and ColorSequence.new(Color3.fromRGB(120, 220, 90), Color3.fromRGB(40, 140, 50))
		or ColorSequence.new(Color3.fromRGB(255, 190, 240), Color3.fromRGB(190, 140, 255))
	puff.Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.8), NumberSequenceKeypoint.new(1, 3.2) })
	puff.Transparency = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.1), NumberSequenceKeypoint.new(1, 1) })
	puff.Lifetime = NumberRange.new(0.8, 1.4)
	puff.Speed = NumberRange.new(4, 9)
	puff.SpreadAngle = Vector2.new(180, 180)
	puff.Drag = 3
	puff.Rate = 0
	puff.Parent = holder
	local sparks = Instance.new("ParticleEmitter")
	sparks.Texture = "rbxasset://textures/particles/sparkles_main.dds"
	sparks.Color = ColorSequence.new(frog and Color3.fromRGB(200, 255, 120) or Color3.fromRGB(255, 240, 150))
	sparks.Size = NumberSequence.new(0.5, 0)
	sparks.Lifetime = NumberRange.new(0.6, 1)
	sparks.Speed = NumberRange.new(6, 12)
	sparks.SpreadAngle = Vector2.new(180, 180)
	sparks.Rate = 0
	sparks.Parent = holder
	holder.Parent = workspace
	puff:Emit(36)
	sparks:Emit(24)
	Debris:AddItem(holder, 3)
end

local koToken = 0
function EffectsController.PlayKnockout(userId: number, seatIndex: number?, isLocal: boolean?)
	koToken += 1
	local my = koToken
	local Cam = mod("CameraController")
	seatIndex = seatIndex or (Cam and Cam.GetSeatForUser(userId)) or nil
	local local_ = isLocal == true or (player ~= nil and userId == player.UserId)
	local pos = headPosition(userId, seatIndex)
	if pos then burst(pos, local_ and hasFrogAnim) end
	EffectsController.PlaySound("Poof")
	local ms = motionScale()

	if Cam then Cam.HoldFor(REPLAY_TIME + 1.2) end
	if local_ then
		fadeTo(0.35, 0.6)
		TweenService:Create(koRoll, TweenInfo.new(0.8, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Value = 18 * ms }):Play()
	end

	task.delay(0.9, function()
		if my ~= koToken then return end
		-- slow-mo replay: slow push-in on the knocked-out face + caption
		if local_ then
			fadeTo(0.75, 0.3)
			TweenService:Create(koRoll, TweenInfo.new(0.4), { Value = 6 * ms }):Play()
		end
		-- first person: no cut to the knocked-out face, just a slow FOV push on the current view
		if Cam then
			Cam.SetFov(Config.Camera.FOV - 10, 0.8)
		end
		EffectsController.PlaySound("Fascinating")
		if not local_ then
			-- our own knockout gets KnockoutUIController's "Knocked out!" title instead
			EffectsController.ShowCaption("FASCINATING!", REPLAY_TIME)
		end
		task.delay(REPLAY_TIME, function()
			if my ~= koToken then return end
			fadeTo(1, 0.4)
			TweenService:Create(koRoll, TweenInfo.new(0.4), { Value = 0 }):Play()
			if Cam then
				Cam.SetFov(Config.Camera.FOV, 0.4)
				Cam.HoldFor(0)
			end
			local multi = false
			if Cam and Cam.GetTableInfo then
				local info = Cam.GetTableInfo().info
				multi = type(info) == "table" and type(info.seats) == "table" and #info.seats > 2
			end
			if local_ and multi then
				local Spectate = mod("SpectateController")
				if Spectate and Spectate.Begin then
					Spectate.Begin()
				elseif Cam then
					Cam.ReturnHome(0.6)
				end
			elseif Cam then
				Cam.ReturnHome(0.6)
			end
			koFinished:Fire(userId)
		end)
	end)
end

------------------------------------------------------------------------
-- Remote handlers
------------------------------------------------------------------------
local function revealDelay(userId, flaskId): number
	local H = mod("HandsController")
	if H and H.GetRevealDelay then
		local ok, d = pcall(H.GetRevealDelay, userId, flaskId)
		if ok and type(d) == "number" then return d end
	end
	return 0
end

local function onDrinkResult(tableId, userId, flaskId, success, _pointsDelta, _gauge, _cap, knockedOut, effect)
	if not player then return end
	local myTable = player:GetAttribute("TableId")
	if type(myTable) == "string" and myTable ~= "" and tableId ~= myTable then return end
	if userId == player.UserId and type(effect) == "string" and pending[effect] ~= nil and not success then
		pending[effect] = true
	end
	-- our own result lands when the drink animation reveals it
	local delay = userId == player.UserId and revealDelay(userId, flaskId) or 0
	task.delay(delay, function()
		if knockedOut then
			EffectsController.PlayKnockout(userId, nil, userId == player.UserId)
			return
		end
		if userId ~= player.UserId then return end
		if flaskId == 0 then return end -- skip
		if success then
			EffectsController.PlaySound("Success")
		else
			EffectsController.PlaySound("Fail")
			EffectsController.Hiccup(1)
		end
	end)
end

local function onProfile(view)
	if type(view) ~= "table" then return end
	local eq = type(view.equipped) == "table" and view.equipped or {}
	hasFrogAnim = false
	for _, id in eq do
		if id == REACTIONS_FROG then hasFrogAnim = true end
	end
end

------------------------------------------------------------------------
-- Per-frame
------------------------------------------------------------------------
local function step(dt: number)
	if not player then return end
	local gauge = player:GetAttribute("Gauge")
	local cap = player:GetAttribute("GaugeCap")
	local seated = (player:GetAttribute("SeatIndex") or 0) ~= 0
	local target = 0
	local H = mod("HandsController")
	local holding = H and H.IsHoldingResult and H.IsHoldingResult()
	if holding then
		target = smoothedRatio -- don't give the result away before the drink animation reveals it
	elseif seated and type(gauge) == "number" and type(cap) == "number" and player:GetAttribute("KnockedOut") ~= true then
		target = EffectsController.IntensityFor(gauge, cap)
	end
	smoothedRatio += (target - smoothedRatio) * math.min(dt * 2, 1)
	local i = smoothedRatio
	local ms = motionScale()

	-- blur + colour
	local now = os.clock()
	local failBlur = 0
	if now < failBlurUntil then
		local left = failBlurUntil - now
		failBlur = FAIL_BLUR * math.clamp(left / 1.0, 0, 1) -- fades over the last second
	end
	if blur then
		blur.Size = math.max(i * i * MAX_GAUGE_BLUR, failBlur)
		blur.Enabled = blur.Size > 0.05
	end
	if cc then
		cc.Saturation = i * 0.45
		cc.Contrast = i * 0.12
		cc.TintColor = Color3.new(1, 1, 1):Lerp(Color3.fromRGB(214, 255, 200), i)
		cc.Enabled = i > 0.01
	end

	-- sway + hiccup + KO tilt
	local t = os.clock()
	local p, y, r = EffectsController.SwayAngles(t, i)
	if hiccupImpulse > 0 then
		hiccupClock += dt
		local kick = hiccupImpulse * math.exp(-hiccupClock * 6) * math.sin(hiccupClock * 30) * 2.5
		p += kick
		if hiccupClock > 0.8 then hiccupImpulse = 0 end
	end
	swayOffset = CFrame.Angles(math.rad(p * ms), math.rad(y * ms), math.rad(r * ms + koRoll.Value))
end

function EffectsController.Init()
	player = Players.LocalPlayer
	Remotes = require(Shared:WaitForChild("Remotes"))

	local b = Instance.new("BlurEffect")
	b.Name = "BrewGaugeBlur"
	b.Size = 0
	b.Enabled = false
	b.Parent = Lighting
	blur = b
	local c = Instance.new("ColorCorrectionEffect")
	c.Name = "BrewGaugeColor"
	c.Enabled = false
	c.Parent = Lighting
	cc = c

	buildAudio()
end

function EffectsController.Start()
	if not player then return end
	task.spawn(buildGui)
	RunService.RenderStepped:Connect(step)
	if Remotes then
		if Remotes.DrinkResult then Remotes.DrinkResult.OnClientEvent:Connect(onDrinkResult) end
		if Remotes.TableState then Remotes.TableState.OnClientEvent:Connect(onTableState) end
		if Remotes.ProfileSync then Remotes.ProfileSync.OnClientEvent:Connect(onProfile) end
	end
	player:GetAttributeChangedSignal("TableId"):Connect(function()
		if player:GetAttribute("TableId") == "" then
			setFlipped(false)
			failBlurUntil = 0
		end
	end)
end

return EffectsController
