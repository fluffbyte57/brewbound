-- Client.SelectionController (owner: Agent C, client match; was Agent D)
-- Flask picking. TableContext (Shared.InputContexts) is enabled only while: seated, not knocked out,
-- table state == "Picking", and this player has not committed (pick or skip) this round.
--   SelectPrev / SelectNext : cycle highlight across flasks 1..3
--   Drink                   : confirm -> Remotes.ChooseFlask(selected)
--   Skip                    : Remotes.UseSkip()          (if SkipsLeft attribute ~= 0)
--   UseSteadyHand           : Remotes.UseSteadyHand(selected) (if SteadyLeft ~= 0, before confirming)
-- Mouse hover via Camera:ViewportPointToRay on the flask models; click/tap selects, clicking the
-- already-selected flask confirms.
--
-- PUBLIC API (for TableUIController / touch buttons, Agent E):
--   SelectionController.SelectFlask(i) -> boolean    highlight flask i (1..3)
--   SelectionController.SelectNext() / SelectPrev()
--   SelectionController.Confirm(i?) -> boolean       ChooseFlask(i or selected)
--   SelectionController.Skip() -> boolean
--   SelectionController.UseSteadyHand(i?) -> boolean
--   SelectionController.GetSelected() -> number?     GetHovered() -> number?
--   SelectionController.GetFlasks() -> {FlaskInfo}  last FlasksRevealed payload
--   SelectionController.IsActive() -> boolean        picking input currently allowed
--   SelectionController.IsCommitted() -> boolean     picked/skipped this round
--   SelectionController.GetCommitted() -> number?    flask id chosen (0 = skipped)
--   SelectionController.Changed : RBXScriptSignal(selected: number?, reason: string)
--        reason: "select" | "hover" | "confirm" | "skip" | "steady" | "reset"
--   SelectionController.ActiveChanged : RBXScriptSignal(active: boolean)
local GuiService = game:GetService("GuiService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local SelectionController = {}

local Theme = require(Shared:WaitForChild("Theme"))
local FLASK_COUNT = Config.Flask.COUNT
local SELECT_COLOR = Theme.Color.Pink
local HOVER_COLOR = Theme.Color.PinkSoft
local LOCKED_COLOR = Theme.Color.White
local STEADY_COLOR = Theme.Color.PinkSoft

local changed = Instance.new("BindableEvent")
SelectionController.Changed = changed.Event
local activeChanged = Instance.new("BindableEvent")
SelectionController.ActiveChanged = activeChanged.Event

local player: Player? = nil
local Remotes = nil
local context: InputContext? = nil
local state = "Waiting"
local flasks = {}
local selected: number? = nil
local hovered: number? = nil
local committed: number? = nil
local steadyOn: number? = nil
local active = false
local selectHL: Highlight? = nil
local hoverHL: Highlight? = nil

local function mod(name: string)
	local inst = script.Parent:FindFirstChild(name)
	if not inst then return nil end
	local ok, m = pcall(require, inst)
	return ok and m or nil
end

------------------------------------------------------------------------
-- Pure helper (testable): cycle 1..n with wrap
------------------------------------------------------------------------
function SelectionController.Cycle(current: number?, dir: number, n: number?): number
	local count = n or FLASK_COUNT
	if current == nil then
		return if dir >= 0 then 1 else count
	end
	return ((current - 1 + dir) % count) + 1
end

------------------------------------------------------------------------
-- Flask models on the table
------------------------------------------------------------------------
local function tableModel(): Instance?
	local Cam = mod("CameraController")
	if Cam and Cam.GetTableModel then return Cam.GetTableModel() end
	local tables = workspace:FindFirstChild("Tables")
	local id = player and player:GetAttribute("TableId")
	return tables and type(id) == "string" and tables:FindFirstChild(id) or nil
end

-- Map flask slot -> Model. Prefers models with a FlaskId/Slot attribute; otherwise the
-- "Flask_*" model nearest to FlaskSpawns.Flask<i> (within 3 studs). Ignores PreviewFlasks decor.
local modelCache, modelCacheAt = nil, 0
function SelectionController.GetFlaskModels(): { [number]: Model }
	if modelCache and os.clock() - modelCacheAt < 0.5 then
		local valid = true
		for _, m in modelCache do
			if not m.Parent then valid = false break end
		end
		if valid then return modelCache end
	end
	local out = {}
	modelCache, modelCacheAt = out, os.clock()
	local t = tableModel()
	if not t then return out end
	local spawns = t:FindFirstChild("FlaskSpawns")
	local preview = t:FindFirstChild("PreviewFlasks")
	local candidates = {}
	for _, d in t:GetDescendants() do
		if d:IsA("Model") and (preview == nil or not d:IsDescendantOf(preview)) then
			local id = d:GetAttribute("FlaskId") or d:GetAttribute("Slot")
			if type(id) == "number" and id >= 1 and id <= FLASK_COUNT then
				out[id] = d
			elseif string.sub(d.Name, 1, 6) == "Flask_" or string.match(d.Name, "^Flask%d$") then
				table.insert(candidates, d)
			end
		end
	end
	if spawns then
		for i = 1, FLASK_COUNT do
			if not out[i] then
				local a = spawns:FindFirstChild("Flask" .. i)
				if a and a:IsA("Attachment") then
					local best, bestD = nil, 3
					for _, m in candidates do
						local dist = (m:GetPivot().Position - a.WorldPosition).Magnitude
						if dist < bestD then best, bestD = m, dist end
					end
					if best then out[i] = best end
				end
			end
		end
	end
	return out
end

local function flaskAtViewport(pos: Vector2): number?
	return SelectionController.FlaskAtViewport(pos)
end

-- Public: flask slot under a viewport point (raycast on the flask models, forgiving fallback).
function SelectionController.FlaskAtViewport(pos: Vector2): number?
	local cam = workspace.CurrentCamera
	if not cam then return nil end
	local models = SelectionController.GetFlaskModels()
	local list, byModel = {}, {}
	for i, m in models do
		table.insert(list, m)
		byModel[m] = i
	end
	if #list == 0 then return nil end
	local ray = cam:ViewportPointToRay(pos.X, pos.Y)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = list
	local hit = workspace:Raycast(ray.Origin, ray.Direction * 200, params)
	if hit then
		local inst: Instance? = hit.Instance
		while inst and not byModel[inst] do inst = inst.Parent end
		if inst then return byModel[inst] end
	end
	-- forgiving fallback: nearest flask pivot to the ray within 1.2 studs
	local best, bestD = nil, 1.2
	for i, m in models do
		local p = m:GetPivot().Position + Vector3.new(0, 0.8, 0)
		local v = p - ray.Origin
		local along = v:Dot(ray.Direction)
		if along > 0 then
			local d = (v - ray.Direction * along).Magnitude
			if d < bestD then best, bestD = i, d end
		end
	end
	return best
end

------------------------------------------------------------------------
-- Highlights
------------------------------------------------------------------------
local function refreshHighlights()
	if not selectHL or not hoverHL then return end
	local models = SelectionController.GetFlaskModels()
	local showSel = committed and committed > 0 and committed or selected
	local selModel = showSel and models[showSel]
	if selModel and state == "Picking" or (selModel and committed) then
		selectHL.Adornee = selModel
		selectHL.Enabled = true
		local col = if committed then LOCKED_COLOR elseif steadyOn == showSel then STEADY_COLOR else SELECT_COLOR
		selectHL.OutlineColor = col
		selectHL.FillColor = col
	else
		selectHL.Enabled = false
		selectHL.Adornee = nil
	end
	local hovModel = active and hovered and hovered ~= selected and models[hovered]
	if hovModel then
		hoverHL.Adornee = hovModel
		hoverHL.Enabled = true
	else
		hoverHL.Enabled = false
		hoverHL.Adornee = nil
	end
end

------------------------------------------------------------------------
-- Active gating
------------------------------------------------------------------------
local function computeActive(): boolean
	if not player then return false end
	local seat = player:GetAttribute("SeatIndex")
	if type(seat) ~= "number" or seat <= 0 then return false end
	if player:GetAttribute("KnockedOut") == true then return false end
	if state ~= "Picking" then return false end
	if committed ~= nil then return false end
	if player:GetAttribute("HasPicked") == true then return false end
	return true
end

local function refreshActive()
	local a = computeActive()
	if context then context.Enabled = a end
	if a ~= active then
		active = a
		activeChanged:Fire(a)
	end
	if not a then hovered = nil end
	refreshHighlights()
end

function SelectionController.IsActive(): boolean
	return active
end

function SelectionController.IsCommitted(): boolean
	return committed ~= nil
end

function SelectionController.GetCommitted(): number?
	return committed
end

function SelectionController.GetSelected(): number?
	return selected
end

function SelectionController.GetHovered(): number?
	return hovered
end

function SelectionController.GetFlasks()
	return flasks
end

------------------------------------------------------------------------
-- Actions
------------------------------------------------------------------------
local function playSound(key: string)
	local Effects = mod("EffectsController")
	if Effects and Effects.PlaySound then Effects.PlaySound(key) end
end

local function validId(i: any): boolean
	return type(i) == "number" and i == math.floor(i) and i >= 1 and i <= FLASK_COUNT
end

function SelectionController.SelectFlask(i: number): boolean
	if not active or not validId(i) then return false end
	if selected ~= i then
		selected = i
		playSound("Select")
		refreshHighlights()
		changed:Fire(selected, "select")
	end
	return true
end

-- Flask slots are numbered from the challenger's left. Seen from Rosie's side of a bar (Seat2, e.g. the
-- human "Become Rosie" player) that order is mirrored, so A/D must walk the ids backwards.
local function mirrored(): boolean
	if not player or player:GetAttribute("SeatIndex") ~= 2 then return false end
	if player:GetAttribute("IsHostRosie") == true then return true end
	local Cam = mod("CameraController")
	return Cam ~= nil and Cam.GetLayout ~= nil and Cam.GetLayout() == "Bar"
end

-- A/D (and bumpers) step through the flasks in their ON-SCREEN left-to-right order, because the end-of-Reveal
-- shuffle moves flasks around (ids stay with their models). Falls back to id order if models are missing.
local function spatialStep(dir: number): number?
	local cam = workspace.CurrentCamera
	local models = SelectionController.GetFlaskModels()
	local order = {}
	for id, m in models do
		if cam and m and m.Parent then
			local p = cam:WorldToViewportPoint(m:GetPivot().Position)
			table.insert(order, { id = id, x = p.X })
		end
	end
	if #order < 2 then return nil end
	table.sort(order, function(a, b) return a.x < b.x end)
	local at = 0
	for k, e in order do
		if e.id == selected then at = k end
	end
	if at == 0 then return order[dir > 0 and 1 or #order].id end
	return order[((at - 1 + dir) % #order) + 1].id
end

function SelectionController.SelectNext()
	if not active then return end
	SelectionController.SelectFlask(spatialStep(1) or SelectionController.Cycle(selected, mirrored() and -1 or 1))
end

function SelectionController.SelectPrev()
	if not active then return end
	SelectionController.SelectFlask(spatialStep(-1) or SelectionController.Cycle(selected, mirrored() and 1 or -1))
end

function SelectionController.Confirm(i: number?): boolean
	if not active then return false end
	local id = i or selected
	if not validId(id) then return false end
	selected = id
	committed = id
	if Remotes and Remotes.ChooseFlask then Remotes.ChooseFlask:FireServer(id) end
	playSound("Confirm")
	changed:Fire(id, "confirm")
	refreshActive()
	return true
end

function SelectionController.Skip(): boolean
	if not active or not player then return false end
	local left = player:GetAttribute("SkipsLeft")
	if type(left) == "number" and left <= 0 then return false end
	committed = 0
	if Remotes and Remotes.UseSkip then Remotes.UseSkip:FireServer() end
	changed:Fire(nil, "skip")
	refreshActive()
	return true
end

function SelectionController.UseSteadyHand(i: number?): boolean
	if not active or not player or steadyOn ~= nil then return false end
	local id = i or selected
	if not validId(id) then return false end
	local left = player:GetAttribute("SteadyLeft")
	if type(left) == "number" and left <= 0 then return false end
	steadyOn = id
	selected = id
	if Remotes and Remotes.UseSteadyHand then Remotes.UseSteadyHand:FireServer(id) end
	refreshHighlights()
	changed:Fire(id, "steady")
	return true
end

local function resetRound()
	selected, hovered, committed, steadyOn = nil, nil, nil, nil
	changed:Fire(nil, "reset")
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------
local function onTableState(tableId, newState)
	local myTable = player and player:GetAttribute("TableId")
	if type(myTable) == "string" and myTable ~= "" and tableId ~= myTable then return end
	if newState == "Reveal" or newState == "Intro" or newState == "Waiting" or newState == "GameOver" then
		resetRound()
	elseif newState == "Picking" and state ~= "Picking" then
		-- new pick window: keep a pre-hover selection but clear commitment
		committed, steadyOn = nil, nil
	end
	state = newState
	modelCache = nil
	refreshActive()
end

local function onFlasks(tableId, list)
	local myTable = player and player:GetAttribute("TableId")
	if type(myTable) == "string" and myTable ~= "" and tableId ~= myTable then return end
	flasks = type(list) == "table" and list or {}
	modelCache = nil
	refreshHighlights()
end

function SelectionController.Init()
	player = Players.LocalPlayer
	Remotes = require(Shared:WaitForChild("Remotes"))
	local contexts = Shared:WaitForChild("InputContexts", 10)
	context = contexts and contexts:FindFirstChild("TableContext") :: InputContext?
	if context then
		context.Enabled = false
		-- client-local: sink our keys (Space/A/D...) so default controls don't also fire them
		pcall(function() context.Sink = true end)
	else
		warn("[SelectionController] TableContext not found")
	end

	local function makeHL(name: string, color: Color3, fill: number): Highlight
		local h = Instance.new("Highlight")
		h.Name = name
		h.OutlineColor = color
		h.FillColor = color
		h.FillTransparency = fill
		h.OutlineTransparency = 0
		h.DepthMode = Enum.HighlightDepthMode.Occluded
		h.Enabled = false
		h.Parent = script
		return h
	end
	selectHL = makeHL("BrewSelectHighlight", SELECT_COLOR, 0.8)
	hoverHL = makeHL("BrewHoverHighlight", HOVER_COLOR, 0.92)
end

function SelectionController.Start()
	if not player then return end
	if context then
		local function on(actionName: string, fn: () -> ())
			local a = context:FindFirstChild(actionName)
			if a and a:IsA("InputAction") then
				a.Pressed:Connect(function()
					if active then fn() end
				end)
			else
				warn("[SelectionController] missing InputAction " .. actionName)
			end
		end
		on("SelectPrev", SelectionController.SelectPrev)
		on("SelectNext", SelectionController.SelectNext)
		on("Drink", function() SelectionController.Confirm() end)
		on("Skip", function() SelectionController.Skip() end)
		on("UseSteadyHand", function() SelectionController.UseSteadyHand() end)
	end

	-- pointer hover (mouse) each frame while active
	RunService.RenderStepped:Connect(function()
		if not active then return end
		if UserInputService.PreferredInput ~= Enum.PreferredInput.KeyboardAndMouse then return end
		local h = flaskAtViewport(UserInputService:GetMouseLocation())
		if h ~= hovered then
			hovered = h
			refreshHighlights()
			changed:Fire(selected, "hover")
		end
	end)

	-- click / tap on a flask: select, or confirm if already selected
	UserInputService.InputBegan:Connect(function(input, gp)
		if gp or not active then return end
		local t = input.UserInputType
		if t ~= Enum.UserInputType.MouseButton1 and t ~= Enum.UserInputType.Touch then return end
		local pos = if t == Enum.UserInputType.Touch
			then Vector2.new(input.Position.X, input.Position.Y) + GuiService:GetGuiInset()
			else UserInputService:GetMouseLocation()
		local i = flaskAtViewport(pos)
		if not i then return end
		if selected == i then
			SelectionController.Confirm(i)
		else
			SelectionController.SelectFlask(i)
		end
	end)

	if Remotes then
		if Remotes.TableState then Remotes.TableState.OnClientEvent:Connect(onTableState) end
		if Remotes.FlasksRevealed then Remotes.FlasksRevealed.OnClientEvent:Connect(onFlasks) end
	end
	for _, attr in { "SeatIndex", "KnockedOut", "HasPicked", "TableId" } do
		player:GetAttributeChangedSignal(attr):Connect(refreshActive)
	end
	refreshActive()
end

return SelectionController
