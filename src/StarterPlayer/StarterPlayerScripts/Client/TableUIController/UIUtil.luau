-- UIUtil (owner: Agent C). Shared helpers for Brewbound UI controllers. Not auto-loaded (child module).
-- Theme-based builders (U.New, U.Corner, U.Stroke, U.Pill), U.MatchScale (gentler phone scaling),
-- toasts (U.Toast), SFX (U.Sfx), remote invoke with timeout (U.Invoke), controller lookup.
-- Settings live as LocalPlayer attributes (written by LobbyUIController):
--   ReducedMotion: boolean (also pushed to EffectsController.SetReducedMotion),
--   MusicVolume: number 0..1, SfxVolume: number 0..1
local Players = game:GetService("Players")
local TweenService = game:GetService("TweenService")
local SoundService = game:GetService("SoundService")
local Workspace = game:GetService("Workspace")
local MarketplaceService = game:GetService("MarketplaceService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Config = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Config"))
local Theme = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Theme"))

local player = Players.LocalPlayer
local U = {}
U.Theme = Theme

U.Colors = {
	parchment = Color3.fromRGB(236, 220, 184), wood = Color3.fromRGB(58, 38, 26), woodLight = Color3.fromRGB(92, 60, 38),
	brass = Color3.fromRGB(201, 160, 74), ink = Color3.fromRGB(48, 32, 22), cream = Color3.fromRGB(250, 240, 215),
	tox = Color3.fromRGB(170, 90, 255), chance = Color3.fromRGB(90, 220, 110), glimmer = Color3.fromRGB(255, 215, 110),
	red = Color3.fromRGB(200, 70, 60), dim = Color3.fromRGB(70, 85, 70), green = Color3.fromRGB(60, 130, 70),
}

U.EMOJI = { Laugh = "😂", Gasp = "😮", Clap = "👏", Skull = "💀", Heart = "❤️", Fire = "🔥" }

function U.ReducedMotion(): boolean
	return player:GetAttribute("ReducedMotion") == true
end

function U.Tween(inst: Instance, t: number, props: { [string]: any }, style: Enum.EasingStyle?, dir: Enum.EasingDirection?)
	if U.ReducedMotion() then
		t = 0
	end
	local tw = TweenService:Create(inst, TweenInfo.new(t, style or Enum.EasingStyle.Quad, dir or Enum.EasingDirection.Out), props)
	tw:Play()
	return tw
end

function U.PlayerGui(): PlayerGui
	return player:WaitForChild("PlayerGui") :: PlayerGui
end

function U.Gui(name: string): ScreenGui?
	return U.PlayerGui():WaitForChild(name, 20) :: ScreenGui?
end

-- Mobile-first scaling: every ScreenGui has a UIScale "AutoScale" driven by the viewport.
local scaled = {}
local function scaleFor(): number
	local cam = Workspace.CurrentCamera
	if not cam then
		return 1
	end
	local vp = cam.ViewportSize
	return math.clamp(math.min(vp.X / 1100, vp.Y / 680), 0.5, 1.5)
end
function U.AutoScale(gui: ScreenGui)
	local s = gui:FindFirstChild("AutoScale") :: UIScale?
	if not s then
		local n = Instance.new("UIScale")
		n.Name = "AutoScale"
		n.Parent = gui
		s = n
	end
	table.insert(scaled, s)
	;(s :: UIScale).Scale = scaleFor()
end
-- Match UI: shrinks less on phones (min 0.74) so 64 px buttons stay >= ~47 pt.
local matchScaled = {}
local function matchScaleFor(): number
	local cam = Workspace.CurrentCamera
	if not cam then
		return 1
	end
	local vp = cam.ViewportSize
	return math.clamp(math.min(vp.X / 1280, vp.Y / 720), 0.74, 1.35)
end
function U.MatchScale(gui: Instance)
	local s = gui:FindFirstChild("AutoScale") :: UIScale?
	if not s then
		local n = Instance.new("UIScale")
		n.Name = "AutoScale"
		n.Parent = gui
		s = n
	end
	table.insert(matchScaled, s)
	;(s :: UIScale).Scale = matchScaleFor()
end
local function rescaleAll()
	local v = scaleFor()
	for _, s in scaled do
		if s.Parent then
			s.Scale = v
		end
	end
	local m = matchScaleFor()
	for _, s in matchScaled do
		if s.Parent then
			s.Scale = m
		end
	end
end

-- Instance builder: U.New("Frame", {Size = ..., Parent = ...}, {children})
function U.New(className: string, props: { [string]: any }?, children: { Instance }?): any
	local inst = Instance.new(className)
	local parent = nil
	for k, v in props or {} do
		if k == "Parent" then
			parent = v
		else
			(inst :: any)[k] = v
		end
	end
	for _, c in children or {} do
		c.Parent = inst
	end
	if inst:IsA("GuiObject") and (props == nil or props.BorderSizePixel == nil) then
		(inst :: any).BorderSizePixel = 0
	end
	if parent then
		inst.Parent = parent
	end
	return inst
end

function U.Corner(radius: UDim?): UICorner
	return U.New("UICorner", { CornerRadius = radius or Theme.Corner })
end

function U.Stroke(color: Color3?, thickness: number?, transparency: number?): UIStroke
	return U.New("UIStroke", {
		Color = color or Theme.Color.PinkSoft,
		Thickness = thickness or 1,
		Transparency = transparency or 0.7,
		ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
	})
end

-- Plain label in the Theme style.
function U.Label(props: { [string]: any }): TextLabel
	local base = {
		BackgroundTransparency = 1,
		FontFace = Theme.Font.Bold,
		TextColor3 = Theme.Color.White,
		TextSize = 18,
		Text = "",
	}
	for k, v in props do
		base[k] = v
	end
	return U.New("TextLabel", base)
end

-- Dark translucent rounded panel.
function U.Panel(props: { [string]: any }): Frame
	local base = {
		BackgroundColor3 = Theme.Color.Ink,
		BackgroundTransparency = Theme.Transparency.Panel,
	}
	for k, v in props do
		base[k] = v
	end
	local f = U.New("Frame", base)
	U.Corner().Parent = f
	return f
end
local camConn
local function hookCamera()
	if camConn then
		camConn:Disconnect()
	end
	local cam = Workspace.CurrentCamera
	if cam then
		camConn = cam:GetPropertyChangedSignal("ViewportSize"):Connect(rescaleAll)
	end
	rescaleAll()
end
Workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(hookCamera)
hookCamera()

-- Audio API SFX: AudioPlayer -> Wire -> AudioDeviceOutput. Volume from SfxVolume attribute.
-- Ids live in Config.Audio.UI ("" = silent).
local SFX_ASSETS = {}
local SFX_BASE_VOL = {}
for key, entry in (Config.Audio and Config.Audio.UI or {}) do
	local id = Config.AudioId("UI", key)
	if id then
		SFX_ASSETS[key] = id
		SFX_BASE_VOL[key] = (type(entry) == "table" and entry.volume) or 1
	end
end
local sfxFolder: Folder? = nil
local players: { [string]: AudioPlayer } = {}
local function ensureSfx()
	if sfxFolder then
		return
	end
	local f = Instance.new("Folder")
	f.Name = "BrewboundUISfx"
	local out = Instance.new("AudioDeviceOutput")
	out.Parent = f
	for key, asset in SFX_ASSETS do
		local ap = Instance.new("AudioPlayer")
		ap.Name = key
		ap.Asset = asset
		ap.Parent = f
		local w = Instance.new("Wire")
		w.SourceInstance = ap
		w.TargetInstance = out
		w.Parent = ap
		players[key] = ap
	end
	f.Parent = SoundService
	sfxFolder = f
end
function U.Sfx(key: string, pitch: number?)
	local ok = pcall(function()
		ensureSfx()
		local ap = players[key]
		if not ap then
			return
		end
		local vol = player:GetAttribute("SfxVolume")
		ap.Volume = (typeof(vol) == "number" and vol or 0.8) * (SFX_BASE_VOL[key] or 1)
		ap.PlaybackSpeed = pitch or 1
		ap.TimePosition = 0
		ap:Play()
	end)
	return ok
end

-- Toasts: small dark pills stacked in HUD.Toasts (top centre, under the match strip).
function U.Toast(text: string, kind: string?)
	local hud = U.PlayerGui():FindFirstChild("HUD")
	if not hud then
		return
	end
	local holder = hud:FindFirstChild("Toasts")
	if not holder then
		return
	end
	local color = Theme.Color.White
	if kind == "Error" then
		color = Theme.Color.Bad
	elseif kind == "Reward" then
		color = Theme.Color.PinkSoft
	end
	local t = U.Panel({
		Name = "Toast",
		Size = UDim2.fromOffset(0, 40),
		AutomaticSize = Enum.AutomaticSize.X,
		BackgroundTransparency = 0.25,
	})
	U.New("UIPadding", { PaddingLeft = UDim.new(0, 18), PaddingRight = UDim.new(0, 18), Parent = t })
	U.Label({
		Name = "Text",
		Size = UDim2.new(0, 0, 1, 0),
		AutomaticSize = Enum.AutomaticSize.X,
		Text = text,
		TextSize = 18,
		FontFace = Theme.Font.Body,
		TextColor3 = color,
		Parent = t,
	})
	t.LayoutOrder = math.floor(os.clock() * 100)
	t.Parent = holder
	local kids = 0
	for _, c in holder:GetChildren() do
		if c.Name == "Toast" then
			kids += 1
		end
	end
	if kids > 2 then
		for _, c in holder:GetChildren() do
			if c.Name == "Toast" and c ~= t then
				c:Destroy()
				break
			end
		end
	end
	task.delay(2.8, function()
		if t.Parent then
			t:Destroy()
		end
	end)
end

-- RemoteFunction invoke with timeout; never throws. Returns Types.Result.
function U.Invoke(remote: RemoteFunction?, ...): { ok: boolean, err: string?, data: any? }
	if not remote then
		return { ok = false, err = "Remote missing" }
	end
	local args = table.pack(...)
	local done, result = false, nil
	task.spawn(function()
		local ok, r = pcall(function()
			return remote:InvokeServer(table.unpack(args, 1, args.n))
		end)
		if done then
			return
		end
		done = true
		if not ok then
			result = { ok = false, err = tostring(r) }
		elseif type(r) ~= "table" then
			result = { ok = r == true, err = r ~= true and "Bad response" or nil }
		else
			result = r
		end
	end)
	local t0 = os.clock()
	while not done and os.clock() - t0 < 10 do
		task.wait(0.05)
	end
	if not done then
		done = true
		result = { ok = false, err = "The cauldron is busy, try again." }
	end
	return result
end

-- Safely get a sibling client controller (same cached table ClientMain uses).
function U.Controller(name: string): any
	local folder = script.Parent.Parent
	local inst = folder:FindFirstChild(name)
	if not inst or not inst:IsA("ModuleScript") then
		return nil
	end
	local ok, mod = pcall(require, inst)
	return ok and type(mod) == "table" and mod or nil
end

-- Call the first existing function among names on a controller. Returns (called, result).
function U.CallFirst(mod: any, names: { string }, ...): (boolean, any)
	if type(mod) ~= "table" then
		return false, nil
	end
	for _, n in names do
		local fn = mod[n]
		if type(fn) == "function" then
			local ok, r = pcall(fn, ...)
			if not ok then
				warn("[UI] " .. n .. " failed: " .. tostring(r))
			end
			return true, r
		end
	end
	return false, nil
end

-- Client-side product prompt (only for real IDs). Server ProcessReceipt grants.
function U.PromptProduct(config: any, key: string): boolean
	local shop = U.Controller("ShopController")
	if U.CallFirst(shop, { "PromptProduct" }, key) then
		return true
	end
	local p = config.Products[key]
	if not p or config.IsPlaceholderId(p.id) then
		U.Toast("That brew isn't on sale yet.", "Info")
		return false
	end
	pcall(MarketplaceService.PromptProductPurchase, MarketplaceService, player, p.id)
	return true
end

function U.DisplayNameFor(userId: number, seats: { any }?): string
	if seats then
		for _, s in seats do
			if s.userId == userId then
				return s.displayName
			end
		end
	end
	local p = Players:GetPlayerByUserId(userId)
	return p and p.DisplayName or ("Apprentice " .. tostring(math.abs(userId)))
end

function U.Ordinal(n: number): string
	local suf = "th"
	if n % 100 < 11 or n % 100 > 13 then
		suf = ({ "st", "nd", "rd" })[n % 10] or "th"
	end
	return tostring(n) .. suf
end

return U
