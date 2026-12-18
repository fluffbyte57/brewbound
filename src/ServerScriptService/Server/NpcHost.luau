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
--
-- SOLO BAR (Agent S) -- tbl.layout == "Bar" (Workspace.SoloBars.Solo<n>, see TableService)
--   NpcHost.SpawnBarHost(barModel) -> Model?  clone of ServerStorage.HostNPC named "Host", SeatBootstrap
--       removed, STANDING pose, HumanoidRootPart anchored at the bar's HostMark (facing the player).
--       Rosie is also the solo opponent (bot participant in Seat2, userId -2, name Config.Solo.OPPONENT_NAME).
--   NpcHost.HostDrink(tbl, flaskId, outcome)  outcome "success" | "fail" | "ko" | "skip". Rosie's visible
--       drink, started the moment the server fires DrinkResult for userId -2: right arm reaches out, the
--       picked counter flask floats into her hand (a 0.65-scale copy welded to "Right Arm", parented to
--       Host as "HeldFlask"), she raises it to her mouth (Right Shoulder C0 + head tilt), holds 0.5 s,
--       lowers it, the flask vanishes, then she reacts (bounce / wobble+gasp / slump onto the counter).
--       Reaction starts at Config.Solo.HOST_DRINK_REACT_AT (1.75 s); all done by ~2.7 s < Config.Solo.DRINK_TIME.
--   NpcHost.HostKnockout(tbl)   Rosie slumps over the counter (also used when a Mirror Tonic KOs her).
--   NpcHost.ResetPose(tbl)      back to the standing pose (called by Setup at every match start).
--   NpcHost.MarkPicked(tbl, flaskId, userId)  called the moment DrinkResult fires for a HUMAN drinker at a
--       bar: the counter flask LiveFlasks.Flask<id> gets attribute PickedBy = userId and Hidden = true and
--       is made invisible (parts Transparency 1, lights off). It is NOT destroyed (ClearFlasks removes
--       it at the end of Settle), so clients can still read it.
--   Counter flask attributes (every table, set at SpawnFlasks): FlaskId, Kind, ModelName (child of
--       Shared.FlaskModels), LiquidColor (Color3), GlowColor (Color3); at bars also PickedBy / Hidden.
--       CLIENT (Agent C): to show the flask in the player's own hands, on DrinkResult for the local
--       userId clone Shared.FlaskModels[ModelName] and tint its "Liquid" part / "Glow" light with
--       LiquidColor / GlowColor (works whether or not the counter copy is already hidden).
--   Quips at a bar: Quip(tbl, cat) uses LINES["Solo"..cat] when it exists (SoloWelcome, SoloPicking...),
--       plus Rosie's own lines RosieSuccess / RosieFail / RosieKO / RosieSkip and SoloPlayerWins /
--       SoloRosieWins at GameOver.
-- BECOME ROSIE (Agent S):
--   NpcHost.PrepareBarBody(model, bar) -> CFrame   standing pose, WalkSpeed/Jump 0, AutoRotate off, no collisions,
--       HumanoidRootPart anchored at the bar's HostMark (shared by SpawnBarHost and the human Rosie body).
--   NpcHost.SetHostBody(tbl, body?)   body = a human Rosie's character: the bar's NPC "Host" is destroyed and every
--       host animation (HostDrink / HostKnockout / idle / ResetPose) drives `body` (tbl.hostBody). nil = back to a
--       fresh NPC Rosie (SpawnBarHost). HostDrink(tbl, flaskId, outcome, pickedBy?) sets PickedBy = pickedBy.
--   Quip never goes to the human Rosie herself; tables without a host model (lobby round tables) get no quips.
--   SpawnFlasks without a host model: flasks rise out of the table top (goal * (0, -1.5, 0)).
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

	-- Solo bar: one-on-one rival lines (Quip maps <Category> -> Solo<Category> at a bar).
	SoloWelcome = {
		"Just you and me tonight, darling! Pull up a stool. Mind the fizz.",
		"A one-on-one? Splendid! I do love a rival with a sturdy stomach.",
		"Welcome to my little bar! Same brews, same odds. Bravest sipper wins!",
	},
	SoloReveal = {
		"Three fresh brews! Poured them myself. With only mild sparking.",
		"Ooh, these smell like thunderstorms. Lovely.",
		"Same flasks for both of us. I'd never cheat. I'm a scientist!",
	},
	SoloPicking = {
		"Your pick, darling~ I'm choosing too. No peeking!",
		"Tick tock! My cauldron and I are waiting.",
		"Choose bravely! I certainly will. Probably.",
	},
	SoloSuccess = {
		"Not a single hiccup! You're tougher than you look, darling.",
		"Bottoms up and still standing! I'm impressed. A little jealous.",
		"Splendid gulp! I'll have to try harder.",
	},
	SoloFail = {
		"Ooh, steam from the ears! That's a seven on the Rosie scale.",
		"A fizzle! Don't worry, it wears off. Mostly.",
		"Hiccup! Your turn to look lilac, darling.",
	},
	SoloFascinating = {
		"FASCINATING! Down for the count! This one's mine, darling~",
		"FASCINATING! A full puffball! I'm writing that down in glitter pen.",
	},
	SoloSkip = {
		"Skipping? Clever. Sneaky, but clever.",
	},
	SoloMirror = {
		"A Mirror Tonic! Our tummies just swapped places. How rude. How scientific!",
	},
	SoloLateRound = {
		"The brews get stronger from here. I may have sneezed into the cauldron. Twice.",
	},
	SoloRematch = {
		"Again? Wonderful! Fresh brews coming right up!",
	},
	SoloPlayerWins = {
		"You beat me fair and fizzy! Rematch? I insist.",
		"Well brewed, darling! My notebook salutes you.",
	},
	SoloRosieWins = {
		"Victory is mine! Very scientific. Another round?",
		"The professor prevails! Don't pout, darling. Try again~",
	},
	RosieSuccess = {
		"Mmm! Strawberries and lightning! Your turn, darling~",
		"Delicious! Not a single spark out of place.",
		"Ha! Smooth as a bubbling beaker!",
	},
	RosieFail = {
		"Hic! Oh dear. That one had opinions.",
		"Ooh, is my hat fizzing? My hat is fizzing.",
		"Bleh! Too much newt. Note to self.",
	},
	RosieKO = {
		"Oh my... the room is so... sparkly... You win this one, darling...",
		"FASCINATING... I'll just... rest my eyes on the counter...",
	},
	SoloRosieWinsKO = {
		"I'm down... but my points aren't! Victory... is... mine...",
	},
	RosieSkip = {
		"I'll pass on that one. A professor knows her limits!",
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

-- The model that plays Rosie at this table: a human Rosie's body (Become Rosie) or the NPC "Host".
local function hostModelOf(tbl): Model?
	if tbl.hostBody and tbl.hostBody.Parent then return tbl.hostBody end
	return tbl.model and tbl.model:FindFirstChild("Host") or nil
end

function NpcHost.Setup(tbl)
	local existing = hosts[tbl]
	local want = hostModelOf(tbl)
	if existing and existing.model == want and (want == nil or want.Parent ~= nil) then
		NpcHost.ResetPose(tbl)
		return existing
	end
	if existing then
		-- stop the old body's pending gestures / drink coroutines
		existing.drinkId = (existing.drinkId or 0) + 1
		existing.gestureId = (existing.gestureId or 0) + 1
	end
	local entry = { model = nil, animator = nil, tracks = {} }
	hosts[tbl] = entry
	local preview = tbl.model and tbl.model:FindFirstChild("PreviewFlasks")
	if preview then preview:Destroy() end
	local model = want
	if not model then return entry end
	entry.model = model
	entry.bar = tbl.layout == "Bar"
	entry.root = model:FindFirstChild("HumanoidRootPart")
	entry.torso = model:FindFirstChild("Torso")
	entry.home = entry.root and entry.root.CFrame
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
		-- Bar (standing) slump bends at the hips: RootJoint + both hips.
		entry.rootJoint = entry.root and entry.root:FindFirstChild("RootJoint")
		entry.rj0 = entry.rootJoint and entry.rootJoint.C0
		entry.rhip = torso and torso:FindFirstChild("Right Hip")
		entry.lhip = torso and torso:FindFirstChild("Left Hip")
		entry.rh0 = entry.rhip and entry.rhip.C0
		entry.lh0 = entry.lhip and entry.lhip.C0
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
	if entry.ko then return end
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
		if os.clock() >= (entry.busyUntil or 0) and not entry.ko then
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
	if tbl.layout == "Bar" and NpcHost.LINES["Solo" .. tostring(category)] then
		category = "Solo" .. category
	end
	local entry = hosts[tbl]
	if not (entry and entry.model and entry.model.Parent) then
		return -- no host at this table (lobby round tables): no quips
	end
	local key, text = NpcHost.PickLine(category)
	if not key then return end
	entry.model:SetAttribute("QuipKey", key)
	entry.model:SetAttribute("QuipText", text)
	-- A human Rosie never receives "her own" lines.
	local hostPlayer = nil
	if type(tbl.seats) == "table" then
		for _, p in tbl.seats do
			if p and p.isHostPlayer and p.player then hostPlayer = p.player end
		end
	end
	local audience = (not tbl.silent and tbl.GetAudience) and tbl.GetAudience() or {}
	if #audience > 0 then
		local remotes = getRemotes()
		local ev = remotes and remotes.HostQuip
		if ev then
			for _, plr in audience do
				if plr ~= hostPlayer then
					ev:FireClient(plr, tbl.id, key, text)
				end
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
	tbl.model:SetAttribute("Shuffling", false) -- never let a failed shuffle leave labels hidden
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
	local hostEntryNow = hosts[tbl]
	local hasHost = hostEntryNow ~= nil and hostEntryNow.model ~= nil and hostEntryNow.model.Parent ~= nil
	-- No host (lobby round tables): flasks rise out of the table instead of sliding from the host's side.
	local startAtt = (hasHost or tbl.layout == "Bar") and spawns:FindFirstChild("HostSlideStart") or nil
	for i, f in flasks do
		local template = models:FindFirstChild(f.modelName or "") or models:FindFirstChild(FlaskCatalog.MODEL_NAMES[1])
		local target = spawns:FindFirstChild("Flask" .. i)
		if template and target then
			local m = template:Clone()
			if tbl.layout == "Bar" then
				-- first-person bar: real-size flasks hide Rosie, so shrink them on the counter
				local k = (Config.Solo and Config.Solo.FLASK_SCALE) or 0.65
				pcall(function() m:ScaleTo(m:GetScale() * k) end)
			end
			m.Name = "Flask" .. i
			m:SetAttribute("FlaskId", i)
			m:SetAttribute("Kind", f.kind)
			m:SetAttribute("ModelName", template.Name)
			for _, d in m:GetDescendants() do
				if d:IsA("BasePart") then
					d.Anchored = true
					d.CanCollide = false
				end
			end
			local liquid = m:FindFirstChild("Liquid", true)
			local col, glow = liquidColor(f)
			m:SetAttribute("LiquidColor", col)
			m:SetAttribute("GlowColor", glow)
			if liquid and liquid:IsA("BasePart") then
				liquid.Color = col
				local light = liquid:FindFirstChild("Glow") or liquid:FindFirstChildWhichIsA("Light")
				if light then light.Color = glow end
			end
			local goal = target.WorldCFrame
			local from = goal
			if startAtt then
				from = startAtt.WorldCFrame
			elseif not hasHost then
				from = goal * CFrame.new(0, -1.5, 0)
			end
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

-- Shell-game shuffle at the end of Reveal: `swaps` random pair swaps, each flask arcing sideways in a random
-- direction and spinning around its own vertical axis. Models keep their FlaskId (labels, picking, hands and
-- Rosie all follow the model), so only their positions change. Sets tbl.model attribute Shuffling while moving.
function NpcHost.ShuffleFlasks(tbl, duration: number, swaps: number?)
	local folder = tbl.model and tbl.model:FindFirstChild("LiveFlasks")
	if not folder then return end
	local models = {}
	for _, m in folder:GetChildren() do
		if m:IsA("Model") and m:GetAttribute("FlaskId") then table.insert(models, m) end
	end
	if #models < 2 then return end
	-- Vary the swap count (odd and even) so every arrangement is reachable; if the planned swaps would put
	-- every flask back on its own spot, the last swap is forced to change something.
	local base = math.max(1, swaps or 4)
	local n = rng:NextInteger(math.max(1, base - 1), base + 1)
	local per = math.max(duration / n, 0.15)
	local flasksAtStart = tbl.flasks
	local home = {}
	for k, m in models do home[m] = m:GetPivot().Position end
	local at = {}
	for k, m in models do at[m] = home[m] end
	tbl.model:SetAttribute("Shuffling", true)
	for step = 1, n do
		if tbl.flasks ~= flasksAtStart or tbl.state ~= "Reveal" then break end
		local i = rng:NextInteger(1, #models)
		local j = rng:NextInteger(1, #models - 1)
		if j >= i then j += 1 end
		if step == n then
			-- would this last swap leave everything where it started? pick a pair that avoids that
			local function identityAfter(x, y)
				for _, m in models do
					local pos = at[m]
					if m == models[x] then pos = at[models[y]] elseif m == models[y] then pos = at[models[x]] end
					if (pos - home[m]).Magnitude > 0.05 then return false end
				end
				return true
			end
			if identityAfter(i, j) then
				for x = 1, #models do
					for y = x + 1, #models do
						if not identityAfter(x, y) then i, j = x, y break end
					end
					if not identityAfter(i, j) then break end
				end
			end
		end
		at[models[i]], at[models[j]] = at[models[j]], at[models[i]]
		local a, b = models[i], models[j]
		if not (a.Parent and b.Parent) then break end
		local ca, cb = a:GetPivot(), b:GetPivot()
		local pa, pb = ca.Position, cb.Position
		local flat = Vector3.new(pb.X - pa.X, 0, pb.Z - pa.Z)
		local side = flat.Magnitude > 1e-3 and flat.Unit:Cross(Vector3.yAxis) or Vector3.xAxis
		local arc = (rng:NextNumber() < 0.5 and -1 or 1) * math.clamp(flat.Magnitude * 0.55, 0.4, 2)
		local spinA = (rng:NextNumber() < 0.5 and -1 or 1) * math.pi * 2
		local spinB = (rng:NextNumber() < 0.5 and -1 or 1) * math.pi * 2
		local rotA, rotB = ca - pa, cb - pb
		local t0 = os.clock()
		while true do
			local t = math.min((os.clock() - t0) / per, 1)
			local e = t * t * (3 - 2 * t) -- smoothstep
			local lift = Vector3.yAxis * math.sin(math.pi * e) * 0.25
			local posA = pa:Lerp(pb, e) + side * math.sin(math.pi * e) * arc + lift
			local posB = pb:Lerp(pa, e) - side * math.sin(math.pi * e) * arc + lift
			if a.Parent then a:PivotTo(CFrame.new(posA) * CFrame.Angles(0, spinA * e, 0) * rotA) end
			if b.Parent then b:PivotTo(CFrame.new(posB) * CFrame.Angles(0, spinB * e, 0) * rotB) end
			if t >= 1 then break end
			RunService.Heartbeat:Wait()
		end
		-- land exactly on the other's spot with the original upright orientation
		if a.Parent then a:PivotTo(CFrame.new(pb) * rotA) end
		if b.Parent then b:PivotTo(CFrame.new(pa) * rotB) end
	end
	if tbl.model then tbl.model:SetAttribute("Shuffling", false) end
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
	local friendModel = p.friendModel
	p.friendModel = nil -- one use; a re-spawn falls back to an apprentice body
	local template = friendModel or getBotTemplate()
	if not seat or not seat:IsA("BasePart") or not folder or not template then
		if friendModel then friendModel:Destroy() end
		return nil
	end
	NpcHost.RemoveBotBody(tbl, p.seatIndex)
	local isFriend = friendModel ~= nil
	local body = isFriend and friendModel or template:Clone()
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
	-- Friend avatars keep their own look (no tint, no hat).
	local bc = (not isFriend) and body:FindFirstChildOfClass("BodyColors") or nil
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
		if sa and not isFriend then
			pcall(function() (sa :: any).Color = tint end)
		end
	end
	if not isFriend then addHat(body, colour) end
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

------------------------------------------------------------------------
-- Solo bar: standing Rosie, her drink, reactions (Agent S)
------------------------------------------------------------------------
local HOLD_SCALE = 0.65
local SLUMP_BEND = 70 -- degrees Rosie folds over the counter when knocked out
local STAND_POSE = {
	["Right Shoulder"] = CFrame.Angles(0, 0, math.rad(6)),
	["Left Shoulder"] = CFrame.Angles(0, 0, math.rad(-6)),
	["Right Hip"] = CFrame.new(),
	["Left Hip"] = CFrame.new(),
}

local function restC0(j: Motor6D): CFrame
	local v = j:GetAttribute("RestC0")
	if typeof(v) ~= "CFrame" then
		v = j.C0
		j:SetAttribute("RestC0", v)
	end
	return v
end

-- Standing bar pose for a HostNPC clone (NPC Rosie or a human Rosie's body): returns the HostMark CFrame used.
function NpcHost.PrepareBarBody(host: Model, bar: Model): CFrame
	for _, d in host:GetDescendants() do
		if d:IsA("BaseScript") then d:Destroy() end -- SeatBootstrap (and any stray script)
	end
	local torso = host:FindFirstChild("Torso")
	if torso then
		for name, rot in STAND_POSE do
			local j = torso:FindFirstChild(name)
			if j and j:IsA("Motor6D") then
				j.C0 = restC0(j) * rot
				j:SetAttribute("PoseC0", j.C0)
			end
		end
		local neck = torso:FindFirstChild("Neck")
		if neck and neck:IsA("Motor6D") then
			neck.C0 = restC0(neck)
		end
	end
	local hum = host:FindFirstChildOfClass("Humanoid")
	if hum then
		hum.WalkSpeed = 0
		hum.JumpPower = 0
		hum.JumpHeight = 0
		hum.AutoRotate = false
		hum.RequiresNeck = false
		hum.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
		hum.HealthDisplayType = Enum.HumanoidHealthDisplayType.AlwaysOff
		for _, st in { Enum.HumanoidStateType.Seated, Enum.HumanoidStateType.Jumping,
			Enum.HumanoidStateType.FallingDown, Enum.HumanoidStateType.Ragdoll, Enum.HumanoidStateType.Climbing,
			Enum.HumanoidStateType.Swimming, Enum.HumanoidStateType.Dead } do
			pcall(hum.SetStateEnabled, hum, st, false)
		end
	end
	for _, d in host:GetDescendants() do
		if d:IsA("BasePart") then
			d.CanCollide = false
			d.CanTouch = false
		end
	end
	local root = host:FindFirstChild("HumanoidRootPart") :: BasePart?
	if root then root.Anchored = true end
	local mark = bar:FindFirstChild("HostMark")
	local cf: CFrame
	if mark and mark:IsA("BasePart") then
		cf = mark.CFrame
	else
		-- Fallback (template without HostMark): behind Seat2 / HostSeat, facing Seat1.
		local s2 = bar:FindFirstChild("Seat2") or bar:FindFirstChild("HostSeat")
		local s1 = bar:FindFirstChild("Seat1")
		local at = (s2 and s2:IsA("BasePart")) and s2.Position + Vector3.new(0, 2.5, 0) or bar:GetPivot().Position
		local look = (s1 and s1:IsA("BasePart")) and Vector3.new(s1.Position.X, at.Y, s1.Position.Z) or at + Vector3.new(0, 0, 1)
		cf = CFrame.lookAt(at, look)
	end
	host:PivotTo(cf)
	host:SetAttribute("Standing", true)
	return cf
end

-- Clone ServerStorage.HostNPC into a bar model as "Host", standing at HostMark.
function NpcHost.SpawnBarHost(bar: Model): Model?
	local template = ServerStorage:FindFirstChild("HostNPC")
	if not bar or not template then return nil end
	local old = bar:FindFirstChild("Host")
	if old then old:Destroy() end
	local host = template:Clone()
	host.Name = "Host"
	NpcHost.PrepareBarBody(host, bar)
	host.Parent = bar
	return host
end

local function tween(inst: Instance, t: number, props, style: Enum.EasingStyle?, dir: Enum.EasingDirection?)
	local tw = TweenService:Create(inst, TweenInfo.new(t, style or Enum.EasingStyle.Sine, dir or Enum.EasingDirection.InOut), props)
	tw:Play()
	return tw
end

local function hostEntry(tbl)
	local entry = hosts[tbl]
	if not entry or not entry.model or not entry.model.Parent or not entry.r6 then return nil end
	if not (entry.torso and entry.rs and entry.ls and entry.neck and entry.rsRest and entry.neck0) then return nil end
	return entry
end

local function dropHeld(entry)
	local held = entry.model and entry.model:FindFirstChild("HeldFlask")
	if held then held:Destroy() end
end

local function hideFlask(m: Instance)
	if m:GetAttribute("Hidden") then return end
	m:SetAttribute("Hidden", true)
	for _, d in m:GetDescendants() do
		if d:IsA("BasePart") then
			d.Transparency = 1
		elseif d:IsA("Decal") then
			d.Transparency = 1
		elseif d:IsA("Light") or d:IsA("ParticleEmitter") or d:IsA("Beam") or d:IsA("Trail") then
			(d :: any).Enabled = false
		end
	end
end

-- Human drinker at a bar: take their flask off the counter (client shows it in their hands).
function NpcHost.MarkPicked(tbl, flaskId: number, userId: number)
	local folder = tbl.model and tbl.model:FindFirstChild("LiveFlasks")
	local m = folder and folder:FindFirstChild("Flask" .. tostring(flaskId))
	if not m then return end
	m:SetAttribute("PickedBy", userId)
	hideFlask(m)
end

function NpcHost.ResetPose(tbl)
	local entry = hosts[tbl]
	if not entry or not entry.model then return end
	entry.gestureId = (entry.gestureId or 0) + 1
	entry.drinkId = (entry.drinkId or 0) + 1
	entry.ko = false
	entry.busyUntil = 0
	dropHeld(entry)
	if entry.root and entry.home and entry.root.Anchored then entry.root.CFrame = entry.home end
	if entry.rs and entry.rs0 then entry.rs.C0 = entry.rs0 end
	if entry.ls and entry.ls0 then entry.ls.C0 = entry.ls0 end
	if entry.neck and entry.neck0 then entry.neck.C0 = entry.neck0 end
	if entry.rootJoint and entry.rj0 then entry.rootJoint.C0 = entry.rj0 end
	if entry.rhip and entry.rh0 then entry.rhip.C0 = entry.rh0 end
	if entry.lhip and entry.lh0 then entry.lhip.C0 = entry.lh0 end
end

local function buildHandFlask(src: Instance?, flaskId: number): Model?
	local models = Shared:FindFirstChild("FlaskModels")
	if not models then return nil end
	local name = src and src:GetAttribute("ModelName") or FlaskCatalog.MODEL_NAMES[flaskId]
	local template = models:FindFirstChild(tostring(name)) or models:FindFirstChild(FlaskCatalog.MODEL_NAMES[1])
	if not template then return nil end
	local m = template:Clone() :: Model
	m.Name = "HeldFlask"
	local col = src and src:GetAttribute("LiquidColor")
	local glow = src and src:GetAttribute("GlowColor")
	local liquid = m:FindFirstChild("Liquid", true)
	if liquid and liquid:IsA("BasePart") and typeof(col) == "Color3" then
		liquid.Color = col
		local light = liquid:FindFirstChild("Glow") or liquid:FindFirstChildWhichIsA("Light")
		if light and typeof(glow) == "Color3" then (light :: any).Color = glow end
	end
	for _, d in m:GetDescendants() do
		if d:IsA("BasePart") then
			d.Anchored = true
			d.CanCollide = false
			d.CanTouch = false
			d.CanQuery = false
			d.Massless = true
		end
	end
	if not m.PrimaryPart then
		m.PrimaryPart = m:FindFirstChildWhichIsA("BasePart")
	end
	return m
end

-- Arm / head world CFrames for a given joint C0 (deterministic: no need to wait for physics).
local function shoulderPose(entry, yawDeg: number, pitchDeg: number): CFrame
	return entry.rsRest * CFrame.Angles(0, math.rad(yawDeg), 0) * CFrame.Angles(0, 0, math.rad(pitchDeg))
end
local function armWorld(entry, c0: CFrame): CFrame
	return entry.torso.CFrame * c0 * entry.rs.C1:Inverse()
end
local function headWorld(entry, neckC0: CFrame): CFrame
	return entry.torso.CFrame * neckC0 * entry.neck.C1:Inverse()
end
-- Flask pivot in arm space: upright in the hand.
local function uprightGrip(entry, armCF: CFrame): CFrame
	local up = entry.torso.CFrame.UpVector
	local look = entry.torso.CFrame.LookVector
	local hand = (armCF * CFrame.new(0, -1.0, -0.15)).Position
	local base = hand - up * 0.45
	return armCF:Inverse() * CFrame.lookAt(base, base + look, up)
end
-- Flask pivot in arm space: neck pointing into Rosie's mouth.
local function drinkGrip(entry, armCF: CFrame, headCF: CFrame): CFrame
	local hand = (armCF * CFrame.new(0, -1.05, -0.1)).Position
	local mouth = (headCF * CFrame.new(0, -0.2, -0.55)).Position
	local up = (mouth - hand).Unit
	local right = armCF.LookVector:Cross(up)
	if right.Magnitude < 1e-3 then right = armCF.RightVector end
	right = right.Unit
	local back = right:Cross(up).Unit
	return armCF:Inverse() * CFrame.fromMatrix(hand - up * 0.15, right, up, back)
end

local function slump(entry)
	entry.ko = true
	entry.busyUntil = math.huge
	entry.gestureId = (entry.gestureId or 0) + 1
	dropHeld(entry)
	local info = TweenInfo.new(0.9, Enum.EasingStyle.Bounce, Enum.EasingDirection.Out)
	if entry.root and entry.home and entry.root.Anchored then entry.root.CFrame = entry.home end
	local rj = entry.rootJoint
	if rj and entry.rj0 and entry.rhip and entry.lhip and entry.rh0 and entry.lh0 then
		-- Fold forward at the hips (legs stay planted) and flop over the counter.
		local bend = CFrame.new(0, -1, 0) * CFrame.Angles(math.rad(-SLUMP_BEND), 0, math.rad(5)) * CFrame.new(0, 1, 0)
		tweenC0(rj, info, bend * rj.C1)
		tweenC0(entry.rhip, info, bend:Inverse() * entry.rh0)
		tweenC0(entry.lhip, info, bend:Inverse() * entry.lh0)
	end
	-- Arms flung forward across the bar top, head lolling to one side.
	tweenC0(entry.rs, info, entry.rsRest * CFrame.Angles(0, math.rad(-12), 0) * CFrame.Angles(0, 0, math.rad(150)))
	tweenC0(entry.ls, info, entry.lsRest * CFrame.Angles(0, math.rad(12), 0) * CFrame.Angles(0, 0, math.rad(-150)))
	tweenC0(entry.neck, info, entry.neck0 * CFrame.Angles(math.rad(12), math.rad(28), 0))
end

local function react(entry, outcome: string, alive)
	if outcome == "ko" then
		slump(entry)
		return
	end
	local root, home = entry.root, entry.home
	local canMove = root ~= nil and home ~= nil and root.Anchored
	if outcome == "success" then
		-- Happy bounce, both arms up.
		entry.busyUntil = os.clock() + 1.3
		tween(entry.rs, 0.2, { C0 = entry.rsRest * CFrame.Angles(0, 0, math.rad(155)) }, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
		tween(entry.ls, 0.2, { C0 = entry.lsRest * CFrame.Angles(0, 0, math.rad(-155)) }, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
		tween(entry.neck, 0.2, { C0 = entry.neck0 * CFrame.Angles(math.rad(-8), 0, 0) })
		for _ = 1, 2 do
			if canMove then tween(root, 0.14, { CFrame = home + Vector3.new(0, 0.55, 0) }, Enum.EasingStyle.Quad, Enum.EasingDirection.Out) end
			task.wait(0.14)
			if not alive() then return end
			if canMove then tween(root, 0.14, { CFrame = home }, Enum.EasingStyle.Quad, Enum.EasingDirection.In) end
			task.wait(0.16)
			if not alive() then return end
		end
	else
		-- Fail: hands up in surprise + a woozy wobble from the feet.
		entry.busyUntil = os.clock() + 1.5
		tween(entry.rs, 0.22, { C0 = entry.rsRest * CFrame.Angles(0, 0, math.rad(140)) * CFrame.Angles(math.rad(-15), 0, 0) }, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
		tween(entry.ls, 0.22, { C0 = entry.lsRest * CFrame.Angles(0, 0, math.rad(-140)) * CFrame.Angles(math.rad(-15), 0, 0) }, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
		tween(entry.neck, 0.22, { C0 = entry.neck0 * CFrame.Angles(math.rad(-12), 0, 0) })
		for _, a in { 9, -8, 6, -4, 0 } do
			if canMove then
				tween(root, 0.16, { CFrame = home * CFrame.new(0, -3, 0) * CFrame.Angles(0, 0, math.rad(a)) * CFrame.new(0, 3, 0) })
			end
			task.wait(0.16)
			if not alive() then return end
		end
	end
	tween(entry.rs, 0.35, { C0 = entry.rs0 })
	tween(entry.ls, 0.35, { C0 = entry.ls0 })
	tween(entry.neck, 0.35, { C0 = entry.neck0 })
	if canMove then tween(root, 0.2, { CFrame = home }) end
end

-- Rosie drinks flask `flaskId` (see header). outcome: "success" | "fail" | "ko" | "skip".
function NpcHost.HostDrink(tbl, flaskId: number?, outcome: string, pickedBy: number?)
	local entry = hostEntry(tbl)
	if not entry or entry.ko then return end
	entry.drinkId = (entry.drinkId or 0) + 1
	entry.gestureId = (entry.gestureId or 0) + 1 -- cancel pending gestures
	local myId = entry.drinkId
	-- k = slow-motion factor for Studio inspection only (DevHooks "DrinkSlowMo"); 1 in live games.
	local k = math.max(1, tonumber(NpcHost.DrinkSlowMo) or 1)
	local reactAt = ((Config.Solo and Config.Solo.HOST_DRINK_REACT_AT) or 1.75) * k
	entry.busyUntil = os.clock() + reactAt + 1.5
	local model = entry.model
	local function alive()
		return entry.drinkId == myId and model.Parent ~= nil
	end
	dropHeld(entry)
	if outcome == "skip" or not flaskId or flaskId == 0 then
		entry.busyUntil = 0
		r6Gesture(entry, "Host_Wave")
		return
	end
	local folder = tbl.model and tbl.model:FindFirstChild("LiveFlasks")
	local src = folder and folder:FindFirstChild("Flask" .. flaskId)
	if src then src:SetAttribute("PickedBy", pickedBy or (Config.Solo and Config.Solo.OPPONENT_USER_ID) or -2) end
	local t0 = os.clock()
	task.spawn(function()
		-- 1. Reach toward the picked flask, glance down at it.
		local fromCF = (src and src:IsA("Model")) and src:GetPivot() or (entry.torso.CFrame * CFrame.new(0, -1, -2))
		local d = entry.torso.CFrame:PointToObjectSpace(fromCF.Position)
		local yaw = math.clamp(math.deg(math.atan2(-(d.X - 1), -d.Z)), -35, 50)
		local reachC0 = shoulderPose(entry, yaw, 95)
		tween(entry.rs, 0.3 * k, { C0 = reachC0 }, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
		tween(entry.neck, 0.3 * k, { C0 = entry.neck0 * CFrame.Angles(math.rad(10), 0, 0) })
		task.wait(0.1 * k)
		if not alive() then return end

		-- 2. The counter flask lifts and floats into her hand (shrinking to hand size).
		local held = buildHandFlask(src, flaskId)
		if src then hideFlask(src) end
		local weld: Weld? = nil
		local liquid: BasePart? = nil
		if held and held.PrimaryPart then
			local base = held.PrimaryPart :: BasePart
			local armReach = armWorld(entry, reachC0)
			local gripUp = uprightGrip(entry, armReach)
			local toCF = armReach * gripUp
			held:PivotTo(fromCF)
			held.Parent = model
			local alpha = Instance.new("NumberValue")
			local conn = alpha.Changed:Connect(function(a)
				if held.Parent then
					held:ScaleTo(1 + (HOLD_SCALE - 1) * a)
					held:PivotTo(fromCF:Lerp(toCF, a) + Vector3.new(0, math.sin(a * math.pi) * 0.6, 0))
				end
			end)
			local tw = tween(alpha, 0.35 * k, { Value = 1 }, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
			tw.Completed:Wait()
			conn:Disconnect()
			alpha:Destroy()
			if not alive() or not held.Parent then
				if held.Parent then held:Destroy() end
				return
			end
			held:ScaleTo(HOLD_SCALE)
			held:PivotTo(toCF)
			for _, p in held:GetDescendants() do
				if p:IsA("BasePart") and p ~= base then
					local wc = Instance.new("WeldConstraint")
					wc.Part0 = base
					wc.Part1 = p
					wc.Parent = p
				end
			end
			local arm = model:FindFirstChild("Right Arm") :: BasePart?
			if arm then
				weld = Instance.new("Weld")
				weld.Part0 = arm
				weld.Part1 = base
				weld.C0 = gripUp
				weld.C1 = base.PivotOffset
				weld.Parent = base
				for _, p in held:GetDescendants() do
					if p:IsA("BasePart") then p.Anchored = false end
				end
			end
			local l = held:FindFirstChild("Liquid", true)
			liquid = (l and l:IsA("BasePart")) and l or nil
		else
			task.wait(0.35 * k)
			if not alive() then return end
		end

		-- 3. Raise to the mouth (uncorked), head tilts back.
		local drinkC0 = shoulderPose(entry, 22, 128)
		local neckBack = entry.neck0 * CFrame.Angles(math.rad(-18), 0, 0)
		if held then
			local cork = held:FindFirstChild("Cork", true)
			if cork then cork:Destroy() end
		end
		tween(entry.rs, 0.45 * k, { C0 = drinkC0 })
		tween(entry.neck, 0.45 * k, { C0 = neckBack })
		if weld then
			local gripDrink = drinkGrip(entry, armWorld(entry, drinkC0), headWorld(entry, neckBack))
			tween(weld, 0.45 * k, { C0 = gripDrink })
		end
		task.wait(0.45 * k)
		if not alive() then return end

		-- 4. Hold ~0.5 s while the brew drains.
		if liquid then
			tween(liquid, 0.5 * k, { Transparency = 0.9 })
			local light = liquid:FindFirstChildWhichIsA("Light")
			if light then tween(light, 0.5 * k, { Brightness = 0 }) end
		end
		task.wait(0.5 * k)
		if not alive() then return end

		-- 5. Lower; the empty flask vanishes.
		tween(entry.rs, 0.35 * k, { C0 = entry.rs0 })
		tween(entry.neck, 0.35 * k, { C0 = entry.neck0 })
		task.wait(0.15 * k)
		dropHeld(entry)
		local rest = reactAt - (os.clock() - t0)
		if rest > 0 then task.wait(rest) end
		if not alive() then return end

		-- 6. Reaction.
		react(entry, outcome, alive)
	end)
end

-- Rosie is knocked out outside her own drink (e.g. by the player's Mirror Tonic).
function NpcHost.HostKnockout(tbl)
	local entry = hostEntry(tbl)
	if not entry or entry.ko then return end
	entry.drinkId = (entry.drinkId or 0) + 1
	slump(entry)
end

-- Become Rosie: `body` (a human Rosie's character, standing at HostMark via PrepareBarBody) replaces the bar's
-- NPC Rosie; nil puts a fresh NPC Rosie back. Returns the new host entry.
function NpcHost.SetHostBody(tbl, body: Model?)
	local old = hosts[tbl]
	if old then
		old.drinkId = (old.drinkId or 0) + 1
		old.gestureId = (old.gestureId or 0) + 1
		if old.model then dropHeld(old) end
	end
	hosts[tbl] = nil
	if body then
		tbl.hostBody = body
		local npc = tbl.model and tbl.model:FindFirstChild("Host")
		if npc then npc:Destroy() end
	else
		tbl.hostBody = nil
		if tbl.model then NpcHost.SpawnBarHost(tbl.model) end
	end
	return NpcHost.Setup(tbl)
end

function NpcHost.Teardown(tbl)
	NpcHost.ClearFlasks(tbl)
	NpcHost.ClearBotBodies(tbl)
	hosts[tbl] = nil
end

function NpcHost.Init() end
function NpcHost.Start() end

return NpcHost
