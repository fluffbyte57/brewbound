-- LobbyKit (Agent L). Client helpers shared by LobbyUIController, ShopController and AchievementsController.
-- Child module (not auto-loaded). Covers: one UI scale for every lobby screen (UIScale "AutoScale" on the
-- ScreenGui), fitting "sheets" (Frames with DesignW/DesignH attributes) into small viewports, open/close
-- animation and a themed toast.
-- Debug: set LocalPlayer attribute DebugViewport = Vector2.new(844, 390) to preview a phone-sized
-- viewport (each registered gui's Root frame is clipped to that size). Clear it to go back.
-- DebugTouch = true makes the scale act as if the player were on touch.
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local Theme = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Theme"))

local player = Players.LocalPlayer
local Kit = {}
Kit.Theme = Theme
Kit.ROBUX = utf8.char(0xE002)

function Kit.PreferredInput(): EnumItem?
	local ok, v = pcall(function()
		return (UserInputService :: any).PreferredInput
	end)
	return ok and v or nil
end

function Kit.IsTouch(): boolean
	if player:GetAttribute("DebugTouch") == true then
		return true
	end
	local p = Kit.PreferredInput()
	if p then
		return p == Enum.PreferredInput.Touch
	end
	return UserInputService.TouchEnabled and not UserInputService.KeyboardEnabled
end

function Kit.IsGamepad(): boolean
	return Kit.PreferredInput() == Enum.PreferredInput.Gamepad
end

function Kit.ReducedMotion(): boolean
	return player:GetAttribute("ReducedMotion") == true
end

local function debugViewport(): Vector2?
	local v = player:GetAttribute("DebugViewport")
	return typeof(v) == "Vector2" and v or nil
end

-- Usable screen size in pixels (inside the safe area when a gui is given).
function Kit.Viewport(gui: ScreenGui?): Vector2
	local dbg = debugViewport()
	if dbg then
		return dbg
	end
	if gui and gui.AbsoluteSize.X > 1 and gui.AbsoluteSize.Y > 1 then
		return gui.AbsoluteSize
	end
	local cam = Workspace.CurrentCamera
	return cam and cam.ViewportSize or Vector2.new(1280, 720)
end

-- Design units are laid out for ~1366x768. Phones get a floor so touch targets stay usable.
function Kit.Scale(gui: ScreenGui?): number
	local vp = Kit.Viewport(gui)
	local s = math.min(vp.X / 1366, vp.Y / 768)
	return math.clamp(s, Kit.IsTouch() and 0.7 or 0.6, 1.3)
end

local registered: { ScreenGui } = {}

function Kit.Apply(gui: ScreenGui)
	if not gui or not gui.Parent then
		return
	end
	local s = Kit.Scale(gui)
	local sc = gui:FindFirstChild("AutoScale") :: UIScale?
	if not sc then
		local n = Instance.new("UIScale")
		n.Name = "AutoScale"
		n.Parent = gui
		sc = n
	end
	;(sc :: UIScale).Scale = s
	local vp = Kit.Viewport(gui)
	local root = gui:FindFirstChild("Root") :: Frame?
	if root then
		local dbg = debugViewport()
		if dbg then
			root.Size = UDim2.fromOffset(dbg.X / s, dbg.Y / s)
			root.ClipsDescendants = true
		else
			root.Size = UDim2.fromScale(1, 1)
			root.ClipsDescendants = false
		end
	end
	local availX, availY = vp.X / s, vp.Y / s
	for _, d in gui:GetDescendants() do
		local w, h = d:GetAttribute("DesignW"), d:GetAttribute("DesignH")
		if type(w) == "number" and type(h) == "number" and d:IsA("GuiObject") then
			d.Size = UDim2.fromOffset(math.min(w, availX - 24), math.min(h, availY - 24))
		end
	end
end

local function applyAll()
	for _, g in registered do
		Kit.Apply(g)
	end
end

local hooked = false
local function hook()
	if hooked then
		return
	end
	hooked = true
	local camConn: RBXScriptConnection?
	local function hookCam()
		if camConn then
			camConn:Disconnect()
		end
		local cam = Workspace.CurrentCamera
		if cam then
			camConn = cam:GetPropertyChangedSignal("ViewportSize"):Connect(applyAll)
		end
		applyAll()
	end
	Workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(hookCam)
	hookCam()
	pcall(function()
		UserInputService:GetPropertyChangedSignal("PreferredInput"):Connect(applyAll)
	end)
	player:GetAttributeChangedSignal("DebugViewport"):Connect(applyAll)
	player:GetAttributeChangedSignal("DebugTouch"):Connect(applyAll)
end

function Kit.Register(gui: ScreenGui)
	if not table.find(registered, gui) then
		table.insert(registered, gui)
		gui:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
			Kit.Apply(gui)
		end)
	end
	hook()
	Kit.Apply(gui)
end

-- Pop a sheet in (UIScale child "OpenScale").
function Kit.Show(sheet: GuiObject)
	sheet.Visible = true
	local os = sheet:FindFirstChild("OpenScale") :: UIScale?
	if os then
		if Kit.ReducedMotion() then
			os.Scale = 1
		else
			os.Scale = 0.92
			TweenService:Create(os, TweenInfo.new(0.2, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1 }):Play()
		end
	end
end

function Kit.Tween(inst: Instance, t: number, props: { [string]: any }, style: Enum.EasingStyle?)
	if Kit.ReducedMotion() then
		t = 0
	end
	local tw = TweenService:Create(inst, TweenInfo.new(t, style or Enum.EasingStyle.Quad, Enum.EasingDirection.Out), props)
	tw:Play()
	return tw
end

-- Toast in a TextLabel named "Toast" (built by the lobby builder). kind: "Error" | "Reward" | "Info".
local toastTokens: { [Instance]: number } = {}
function Kit.Toast(label: TextLabel?, text: string, kind: string?)
	if not label then
		return
	end
	local tok = (toastTokens[label] or 0) + 1
	toastTokens[label] = tok
	label.Text = text
	label.TextColor3 = kind == "Error" and Theme.Color.PinkSoft or Theme.Color.White
	local stroke = label:FindFirstChildOfClass("UIStroke")
	if stroke then
		stroke.Color = kind == "Reward" and Theme.Color.Good or Theme.Color.Pink
	end
	label.Visible = true
	task.delay(2.6, function()
		if toastTokens[label] == tok then
			label.Visible = false
		end
	end)
end

-- Format a whole number with thousands separators: 12345 -> "12,345".
function Kit.Comma(n: number?): string
	local s = tostring(math.floor(tonumber(n) or 0))
	local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
	return (out:gsub("^,", ""):gsub("^%-,", "-"))
end

return Kit
