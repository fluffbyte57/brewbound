-- KnockoutUIController (Agent E). KnockoutGui (KO banner, revive offer, spectate bar, emoji reactions,
-- Cheer) and ResultsGui (placements, points, Glimmer, 10 s rematch vote, back to lobby).
-- Revive: after EffectsController.KnockoutFinished (fallback timer) calls ShopController.OfferRevive();
-- if ShopController lacks it, shows our own dismissable ReviveOffer (RequestRevive remote).
-- Spectate: SpectateController.Next/Prev/SendReaction/Cheer (remote fallbacks).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local TableUI = require(script.Parent:WaitForChild("TableUIController"))
local U = require(script.Parent.TableUIController:WaitForChild("UIUtil"))

local player = Players.LocalPlayer
local Remotes: any = nil
local S = TableUI.State

local KnockoutUIController = {}

local ko: ScreenGui, rg: ScreenGui
local R: { [string]: any } = {}
local ready = false
local koShown = false
local offeredThisKO = false
local revivedThisMatch = false
local cheeredRound = -1
local lastReaction = 0
local localTarget = 0 -- fallback spectate cycling index
local voteToken = 0

local function ctrl(name)
	return U.Controller(name)
end

local function setBtn(b: GuiButton, on: boolean)
	b.Active = on
	b.AutoButtonColor = on
	b.BackgroundTransparency = on and 0 or 0.45
end

--------------------------------------------------------------------------- spectate
local function livingSeats()
	local list = {}
	for _, seat in S.seats do
		if seat.userId ~= player.UserId then
			local koAttr
			if seat.userId < 0 then
				local t = workspace:FindFirstChild("Tables")
				local m = t and t:FindFirstChild(S.tableId)
				local sp = m and m:FindFirstChild("Seat" .. seat.seatIndex)
				koAttr = sp and sp:GetAttribute("KnockedOut")
			else
				local p = Players:GetPlayerByUserId(seat.userId)
				koAttr = p and p:GetAttribute("KnockedOut")
			end
			if koAttr ~= true then
				table.insert(list, seat)
			end
		end
	end
	return list
end

local function currentTargetUserId(): number?
	local called, uid = U.CallFirst(ctrl("SpectateController"), { "GetTarget", "GetTargetUserId" })
	if called and type(uid) == "number" then
		return uid
	end
	local living = livingSeats()
	if #living == 0 then
		return nil
	end
	local s = living[(localTarget % #living) + 1]
	return s and s.userId
end

local function refreshSpectate()
	if not ready then
		return
	end
	local show = koShown and S.state ~= "GameOver" and S.tableId ~= ""
	R.spec.Visible = show
	if not show then
		return
	end
	local uid = currentTargetUserId()
	R.target.Text = uid and ("Watching " .. U.DisplayNameFor(uid, S.seats)) or "Watching the table"
	local canCheer = cheeredRound ~= S.round and S.state == "Picking"
	setBtn(R.cheer, canCheer)
end

local function cycle(dir: number)
	local called = U.CallFirst(ctrl("SpectateController"), { dir > 0 and "Next" or "Prev" })
	if not called then
		localTarget += dir
	end
	U.Sfx("Click")
	task.delay(0.1, refreshSpectate)
end

local function cheer()
	if cheeredRound == S.round or S.state ~= "Picking" then
		U.Toast("Cheers work once per round, during picking.", "Info")
		return
	end
	cheeredRound = S.round
	local called = U.CallFirst(ctrl("SpectateController"), { "Cheer" })
	if not called and Remotes and Remotes.Cheer then
		local uid = currentTargetUserId()
		if uid then
			Remotes.Cheer:FireServer(uid)
		end
	end
	U.Toast(string.format("You cheered! +%ds on their timer.", Config.Spectate.CHEER_TIMER_BONUS), "Reward")
	refreshSpectate()
end

local function sendReaction(name: string)
	if os.clock() - lastReaction < 0.5 then
		return
	end
	lastReaction = os.clock()
	local called = U.CallFirst(ctrl("SpectateController"), { "SendReaction" }, name)
	if not called and Remotes and Remotes.SpectateReaction then
		Remotes.SpectateReaction:FireServer(name)
	end
end

local function floatReaction(fromUserId: number, reaction: string)
	if not ready then
		return
	end
	local emoji = U.EMOJI[reaction]
	if not emoji then
		return
	end
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.Text = emoji
	l.TextScaled = true
	l.Font = Enum.Font.BuilderSansBold
	l.Size = UDim2.fromOffset(54, 54)
	l.AnchorPoint = Vector2.new(0.5, 0.5)
	l.Position = UDim2.new(0.2 + math.random() * 0.6, 0, 0.85, 0)
	l.ZIndex = 31
	local tag = Instance.new("TextLabel")
	tag.BackgroundTransparency = 1
	tag.Size = UDim2.new(2.4, 0, 0.36, 0)
	tag.AnchorPoint = Vector2.new(0.5, 0)
	tag.Position = UDim2.fromScale(0.5, 1)
	tag.TextScaled = true
	tag.Font = Enum.Font.BuilderSansBold
	tag.TextColor3 = Color3.new(1, 1, 1)
	tag.TextStrokeTransparency = 0.4
	tag.Text = U.DisplayNameFor(fromUserId, S.seats)
	tag.ZIndex = 31
	tag.Parent = l
	l.Parent = R.floatLayer
	local t = U.ReducedMotion() and 1.5 or 2.4
	if U.ReducedMotion() then
		task.delay(t, function()
			l:Destroy()
		end)
		return
	end
	U.Tween(l, t, { Position = l.Position - UDim2.fromScale(0, 0.45), TextTransparency = 1 }, Enum.EasingStyle.Sine)
	U.Tween(tag, t, { TextTransparency = 1, TextStrokeTransparency = 1 }, Enum.EasingStyle.Sine)
	task.delay(t, function()
		l:Destroy()
	end)
end

--------------------------------------------------------------------------- knockout / revive
local function hideRevive()
	R.revive.Visible = false
	-- The offer actually shown usually lives in ShopGui (ShopController.OfferRevive): close that too.
	local shop = ctrl("ShopController")
	if type(shop) == "table" and type(shop.HideReviveOffer) == "function" then
		pcall(shop.HideReviveOffer, false)
	end
end

-- The host speech bubble sits where the KO banner lands; hide it while the banner is up.
local function setHostBubbleHidden(hidden: boolean)
	local pg = player:FindFirstChildOfClass("PlayerGui")
	local tg = pg and pg:FindFirstChild("TableGui")
	local bubble = tg and tg:FindFirstChild("HostBubble")
	if bubble then
		if hidden then
			bubble:SetAttribute("HiddenByKO", true)
			bubble.Visible = false
		else
			bubble:SetAttribute("HiddenByKO", nil)
		end
	end
	-- Status toasts (e.g. "Shaky hands") also land under the banner and don't matter once you're out.
	local hud = pg and pg:FindFirstChild("HUD")
	local toasts = hud and hud:FindFirstChild("Toasts")
	if toasts and toasts:IsA("GuiObject") then
		if hidden then
			for _, c in toasts:GetChildren() do
				if c.Name == "Toast" then c:Destroy() end
			end
		end
		toasts.Visible = not hidden
	end
end

local koShownAt = 0
local OFFER_MIN_DELAY = 3.5 -- seconds after the KO banner before the revive offer may appear

local function reviveAllowed(): boolean
	if S.mode == "Ranked" then
		return false
	end
	return not revivedThisMatch
end

local function offerRevive()
	if not koShown or offeredThisKO or not reviveAllowed() or S.state == "GameOver" then
		return
	end
	local wait = OFFER_MIN_DELAY - (os.clock() - koShownAt)
	if wait > 0.05 then
		task.delay(wait, offerRevive)
		return
	end
	offeredThisKO = true
	local called = U.CallFirst(ctrl("ShopController"), { "OfferRevive" })
	if called then
		return
	end
	local revs = S.profile and S.profile.revives
	R.reviveBody.Text = string.format("Return to the table at %d%% Fizz. One revive per match.%s",
		math.floor(Config.Revive.RETURN_GAUGE_FRACTION * 100),
		type(revs) == "number" and string.format("\nRevive tokens: %d", revs) or "")
	R.reviveButton.Text = "Revive"
	R.reviveButton:SetAttribute("NeedsPurchase", false)
	R.revive.Visible = true
	if not U.ReducedMotion() then
		local sc = R.revive:FindFirstChildOfClass("UIScale") or Instance.new("UIScale", R.revive)
		sc.Scale = 0.6
		U.Tween(sc, 0.3, { Scale = 1 }, Enum.EasingStyle.Back)
	end
end

local function tryRevive()
	if R.reviveButton:GetAttribute("NeedsPurchase") == true then
		U.PromptProduct(Config, "Revive")
		R.reviveButton.Text = "Revive"
		R.reviveButton:SetAttribute("NeedsPurchase", false)
		return
	end
	setBtn(R.reviveButton, false)
	local res = U.Invoke(Remotes and Remotes.RequestRevive)
	setBtn(R.reviveButton, true)
	if res.ok then
		revivedThisMatch = true
		hideRevive()
		U.Toast("Back on your feet!", "Reward")
	else
		local err = tostring(res.err or "Revive failed")
		R.reviveBody.Text = err
		local lower = err:lower()
		if lower:find("token") or lower:find("no revive") or lower:find("buy") or lower:find("purchase") then
			R.reviveButton.Text = string.format("Buy (R$%d)", Config.Products.Revive.price)
			R.reviveButton:SetAttribute("NeedsPurchase", true)
		end
	end
end

local function showKO()
	if koShown or not ready then
		return
	end
	koShown = true
	koShownAt = os.clock()
	offeredThisKO = false
	setHostBubbleHidden(true)
	R.koBanner.Visible = true
	local title = R.koBanner:FindFirstChild("Title") :: TextLabel
	if not U.ReducedMotion() then
		title.Rotation = -8
		R.koBanner.Size = UDim2.fromOffset(420, 84)
		U.Tween(R.koBanner, 0.45, { Size = UDim2.fromOffset(700, 140) }, Enum.EasingStyle.Back)
		U.Tween(title, 0.6, { Rotation = 0 }, Enum.EasingStyle.Elastic)
	end
	U.Sfx("Fail", 0.8)
	task.delay(4, function()
		R.koBanner.Visible = false
		setHostBubbleHidden(false)
	end)
	-- Revive offer only after the knockout animation (EffectsController.KnockoutFinished), no countdown.
	local fx = ctrl("EffectsController")
	local hasSignal = type(fx) == "table" and fx.KnockoutFinished ~= nil
	task.delay(hasSignal and 8 or 3, offerRevive)
	refreshSpectate()
end

local function clearKO()
	koShown = false
	offeredThisKO = false
	if ready then
		R.koBanner.Visible = false
		setHostBubbleHidden(false)
		hideRevive()
		refreshSpectate()
	end
end

--------------------------------------------------------------------------- results
local function hideResults()
	voteToken += 1
	if ready then
		rg.Enabled = false
	end
end

local function vote(yes: boolean)
	if Remotes and Remotes.RematchVote then
		Remotes.RematchVote:FireServer(yes)
	end
	setBtn(R.yes, false)
	setBtn(R.no, false)
	R.voteLabel.Text = yes and "Voted: rematch!" or "Voted: pass"
end

local function showResults(tableId: string, standings: any)
	if not ready or type(standings) ~= "table" then
		return
	end
	clearKO()
	for _, c in R.list:GetChildren() do
		if c:IsA("Frame") then
			c:Destroy()
		end
	end
	table.sort(standings, function(a, b)
		return (a.place or 99) < (b.place or 99)
	end)
	local mine = 0
	for i, st in standings do
		local row = R.rowTemplate:Clone()
		row.Name = "Row" .. i
		row.LayoutOrder = i
		row.Visible = true
		;(row:FindFirstChild("Place") :: TextLabel).Text = U.Ordinal(st.place or i)
		local nameLabel = row:FindFirstChild("Name") :: TextLabel
		nameLabel.Text = tostring(st.displayName or U.DisplayNameFor(st.userId or 0, S.seats)) .. (st.knockedOut and "  💤" or "")
		;(row:FindFirstChild("Points") :: TextLabel).Text = string.format("%d pts", math.floor(tonumber(st.points) or 0))
		;(row:FindFirstChild("Glimmer") :: TextLabel).Text = "✦ " .. tostring(math.floor(tonumber(st.glimmerEarned) or 0))
		if st.userId == player.UserId then
			mine = tonumber(st.glimmerEarned) or 0
			nameLabel.TextColor3 = U.Colors.glimmer
			local stroke = row:FindFirstChildOfClass("UIStroke")
			if stroke then
				stroke.Color = U.Colors.chance
				stroke.Thickness = 4
			end
		end
		row.Parent = R.list
	end
	R.glimmerEarned.Text = string.format("+%d Glimmer earned", math.floor(mine))
	setBtn(R.yes, true)
	setBtn(R.no, true)
	rg.Enabled = true
	U.Sfx("Chime", 0.8)
	voteToken += 1
	local token = voteToken
	task.spawn(function()
		local t = Config.Round.REMATCH_VOTE_TIME
		while t > 0 and token == voteToken do
			if R.yes.Active then
				R.voteLabel.Text = string.format("Rematch? %d", t)
			end
			task.wait(1)
			t -= 1
		end
		if token == voteToken then
			setBtn(R.yes, false)
			setBtn(R.no, false)
			R.voteLabel.Text = "Votes are in..."
			task.wait(3)
			if token == voteToken then
				hideResults()
			end
		end
	end)
end

--------------------------------------------------------------------------- lifecycle
function KnockoutUIController.Init()
	Remotes = require(Shared:WaitForChild("Remotes"))
end

local function bindGui(): boolean
	ko = U.Gui("KnockoutGui") :: ScreenGui
	rg = U.Gui("ResultsGui") :: ScreenGui
	if not ko or not rg then
		warn("[KnockoutUIController] KnockoutGui/ResultsGui missing")
		return false
	end
	U.AutoScale(ko)
	U.AutoScale(rg)
	R.koBanner = ko:WaitForChild("KOBanner")
	R.revive = ko:WaitForChild("ReviveOffer")
	R.reviveBody = R.revive:WaitForChild("Body")
	R.reviveButton = R.revive:WaitForChild("ReviveButton")
	R.spec = ko:WaitForChild("SpectateBar")
	R.target = R.spec:WaitForChild("Target")
	R.cheer = R.spec:WaitForChild("CheerButton")
	R.floatLayer = ko:WaitForChild("FloatLayer")
	local panel = rg:WaitForChild("Panel")
	R.list = panel:WaitForChild("List")
	R.rowTemplate = panel:WaitForChild("RowTemplate")
	R.glimmerEarned = panel:WaitForChild("GlimmerEarned")
	local rm = panel:WaitForChild("Rematch")
	R.voteLabel = rm:WaitForChild("VoteLabel")
	R.yes = rm:WaitForChild("YesButton")
	R.no = rm:WaitForChild("NoButton")
	R.lobby = rm:WaitForChild("LobbyButton")
	ko.Enabled = true
	rg.Enabled = false
	return true
end

function KnockoutUIController.Start()
	if Remotes then
		if Remotes.DrinkResult then
			Remotes.DrinkResult.OnClientEvent:Connect(function(_tableId, userId, _flaskId, _success, _pd, _gauge, _cap, knocked)
				if userId == player.UserId and knocked == true then
					showKO()
				end
			end)
		end
		if Remotes.MatchEnded then
			Remotes.MatchEnded.OnClientEvent:Connect(showResults)
		end
		if Remotes.SpectateReactionBroadcast then
			Remotes.SpectateReactionBroadcast.OnClientEvent:Connect(function(_tableId, fromUserId, reaction)
				if type(fromUserId) == "number" and type(reaction) == "string" then
					floatReaction(fromUserId, reaction)
				end
			end)
		end
	end

	TableUI.OnStateChanged(function(st)
		if st == "Waiting" or st == "Left" then
			revivedThisMatch = false
			clearKO()
			if st == "Left" then
				hideResults()
			end
		elseif st == "Intro" then
			if S.round <= 1 then
				revivedThisMatch = false
				clearKO()
				hideResults()
			end
		elseif st == "GameOver" or st == "Settle" and S.round >= (S.maxRounds or 10) then
			hideRevive()
		end
		refreshSpectate()
	end)

	task.spawn(function()
		if not bindGui() then
			return
		end
		ready = true

		local fx = ctrl("EffectsController")
		local sig = type(fx) == "table" and fx.KnockoutFinished
		if typeof(sig) == "RBXScriptSignal" or (type(sig) == "table" and type(sig.Connect) == "function") then
			pcall(function()
				sig:Connect(function(uid)
					-- only after OUR knockout replay (bots' KOs also fire this signal)
					if uid == nil or uid == Players.LocalPlayer.UserId then
						offerRevive()
					end
				end)
			end)
		end

		R.reviveButton.Activated:Connect(tryRevive)
		;(R.revive:WaitForChild("DismissButton") :: TextButton).Activated:Connect(hideRevive)
		;(R.revive:WaitForChild("Close") :: TextButton).Activated:Connect(hideRevive)
		;(R.spec:WaitForChild("PrevButton") :: TextButton).Activated:Connect(function()
			cycle(-1)
		end)
		;(R.spec:WaitForChild("NextButton") :: TextButton).Activated:Connect(function()
			cycle(1)
		end)
		R.cheer.Activated:Connect(cheer)
		for _, b in R.spec:WaitForChild("Reactions"):GetChildren() do
			if b:IsA("TextButton") then
				b.Activated:Connect(function()
					sendReaction(b:GetAttribute("Reaction") or b.Name)
				end)
			end
		end
		R.yes.Activated:Connect(function()
			if R.yes.Active then
				vote(true)
			end
		end)
		R.no.Activated:Connect(function()
			if R.no.Active then
				vote(false)
			end
		end)
		R.lobby.Activated:Connect(function()
			if R.yes.Active then
				vote(false)
			end
			if Remotes and Remotes.LeaveTable then
				Remotes.LeaveTable:FireServer()
			end
			hideResults()
		end)

		player:GetAttributeChangedSignal("KnockedOut"):Connect(function()
			if player:GetAttribute("KnockedOut") == true then
				showKO()
			elseif koShown then
				if S.state ~= "Waiting" and S.state ~= "GameOver" then
					revivedThisMatch = true
				end
				clearKO()
			end
		end)
		if player:GetAttribute("KnockedOut") == true then
			showKO()
		end
		refreshSpectate()
		task.spawn(function()
			while true do
				task.wait(0.5)
				if koShown then
					refreshSpectate()
				end
			end
		end)
	end)
end

return KnockoutUIController
