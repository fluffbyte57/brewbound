-- CurrencyService (owner: Agent B, Data/Economy). The ONLY code that writes Glimmer
-- (profile.glimmer and the Player "Glimmer" attribute).
--
-- PUBLIC API (dot calls):
--   CurrencyService.GetBalance(player) -> number
--   CurrencyService.Add(player, amount, reason?, transactionType?, itemSku?) -> boolean
--   CurrencyService.Spend(player, amount, reason?, transactionType?, itemSku?) -> boolean  (false if short)
--   Inside a DataService.Update / DataService.GrantReceipt fn (operate on the profile copy):
--     CurrencyService.GrantInProfile(profile, amount) -> newBalance
--     CurrencyService.ApplyToProfile(profile, amount, reason?) -> newBalance   (alias for MonetizationService)
--     CurrencyService.SpendInProfile(profile, amount) -> boolean
--     then call CurrencyService.LogEconomy(player, "Source"|"Sink", amount, txType, sku) after it commits.
--   Match rewards:
--     CurrencyService.ComputeMatchReward({points, place?, mode, glimmerX2?, partyFriend?}) -> integer (pure)
--     CurrencyService.AwardMatch(player, {points, place?, mode, partyFriend?, matchPlayers?}) -> integer granted
--       = floor((JOIN 10 + floor(points/5) + PLACE_BONUS[place]) * (Solo 0.5) * (GlimmerX2 pass 2)
--               * (1 + 0.2 if friend in party)).  Ranked ignores passes (Config.Ranked.ALLOW_PASSES).
--       Pass ownership read via MonetizationService.HasPass(player, "GlimmerX2"); false if missing.
--     CurrencyService.HasFriendInParty(player, matchPlayers) -> boolean  (same non-empty Player.PartyId)
--   CurrencyService.HasPass(player, passKey) -> boolean   safe wrapper around MonetizationService.HasPass
--   CurrencyService.RefreshAttribute(player)   re-mirror profile.glimmer to the Glimmer attribute
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local DataService = require(script.Parent.DataService)
local Analytics = require(script.Parent.Analytics)

local G = Config.Glimmer

local CurrencyService = {}

local function isPlayer(p): boolean
	return typeof(p) == "Instance" and p:IsA("Player")
end

local function cleanAmount(amount): number?
	if type(amount) ~= "number" or amount ~= amount or amount == math.huge then return nil end
	amount = math.floor(amount)
	if amount <= 0 then return nil end
	return amount
end

function CurrencyService.HasPass(player, passKey: string): boolean
	local inst = script.Parent:FindFirstChild("MonetizationService")
	if not inst then return false end
	local ok, mod = pcall(require, inst)
	if not ok or type(mod) ~= "table" or type(mod.HasPass) ~= "function" then return false end
	local ok2, res = pcall(mod.HasPass, player, passKey)
	return ok2 and res == true
end

local function setAttribute(player, profile)
	if isPlayer(player) and profile then
		player:SetAttribute("Glimmer", profile.glimmer)
	end
end

function CurrencyService.GetBalance(player): number
	local p = DataService.GetProfile(player)
	return p and p.glimmer or 0
end

function CurrencyService.GrantInProfile(profile, amount: number): number
	local a = cleanAmount(amount)
	if a then profile.glimmer = (profile.glimmer or 0) + a end
	return profile.glimmer
end

-- Pure credit to a profile table inside a DataService.Update / GrantReceipt fn. No save, no
-- signals. Returns the new balance. Log analytics AFTER commit with CurrencyService.LogEconomy.
function CurrencyService.ApplyToProfile(profile, amount: number, _reason: string?): number
	return CurrencyService.GrantInProfile(profile, amount)
end

function CurrencyService.RefreshAttribute(player)
	setAttribute(player, DataService.GetProfile(player))
end

function CurrencyService.SpendInProfile(profile, amount: number): boolean
	local a = cleanAmount(amount)
	if not a or (profile.glimmer or 0) < a then return false end
	profile.glimmer -= a
	return true
end

function CurrencyService.LogEconomy(player, flow: string, amount: number, txType: string?, sku: string?)
	Analytics.Economy(player, flow, amount, CurrencyService.GetBalance(player), txType, sku)
end

function CurrencyService.Add(player, amount: number, reason: string?, txType: string?, sku: string?): boolean
	local a = cleanAmount(amount)
	if not a then return false end
	local ok = DataService.Update(player, function(p)
		CurrencyService.GrantInProfile(p, a)
	end)
	if ok then
		setAttribute(player, DataService.GetProfile(player))
		CurrencyService.LogEconomy(player, "Source", a, txType or Analytics.TX.Gameplay, sku or reason)
	end
	return ok
end

function CurrencyService.Spend(player, amount: number, reason: string?, txType: string?, sku: string?): boolean
	local a = cleanAmount(amount)
	if not a then return false end
	local ok = DataService.Update(player, function(p)
		if not CurrencyService.SpendInProfile(p, a) then return false end
	end)
	if ok then
		setAttribute(player, DataService.GetProfile(player))
		CurrencyService.LogEconomy(player, "Sink", a, txType or Analytics.TX.Shop, sku or reason)
	end
	return ok
end

function CurrencyService.ComputeMatchReward(info): number
	local points = math.max(0, math.floor(tonumber(info.points) or 0))
	local base = G.JOIN_MATCH + math.floor(points / G.POINTS_PER_GLIMMER)
	if type(info.place) == "number" and G.PLACE_BONUS[info.place] then
		base += G.PLACE_BONUS[info.place]
	end
	local mult = 1
	if info.mode == "Solo" or info.mode == "Bots" then mult *= G.SOLO_MULT end
	if info.glimmerX2 then mult *= G.GLIMMER_X2_PASS_MULT end
	if info.partyFriend then mult *= (1 + G.PARTY_FRIEND_BONUS) end
	return math.floor(base * mult + 1e-6)
end

function CurrencyService.HasFriendInParty(player, matchPlayers): boolean
	if not isPlayer(player) or type(matchPlayers) ~= "table" then return false end
	local ok, partyId = pcall(function() return player.PartyId end)
	if not ok or type(partyId) ~= "string" or partyId == "" then return false end
	for _, other in matchPlayers do
		if other ~= player and isPlayer(other) then
			local ok2, otherParty = pcall(function() return other.PartyId end)
			if ok2 and otherParty == partyId then return true end
		end
	end
	return false
end

function CurrencyService.AwardMatch(player, info): number
	if not isPlayer(player) or type(info) ~= "table" then return 0 end
	local passesAllowed = info.mode ~= "Ranked" or Config.Ranked.ALLOW_PASSES
	local partyFriend = info.partyFriend
	if partyFriend == nil and info.matchPlayers then
		partyFriend = CurrencyService.HasFriendInParty(player, info.matchPlayers)
	end
	local amount = CurrencyService.ComputeMatchReward({
		points = info.points,
		place = info.place,
		mode = info.mode,
		glimmerX2 = passesAllowed and CurrencyService.HasPass(player, "GlimmerX2"),
		partyFriend = partyFriend == true,
	})
	if amount > 0 and CurrencyService.Add(player, amount, "MatchReward", Analytics.TX.Gameplay, "Match_" .. tostring(info.mode)) then
		return amount
	end
	return 0
end

function CurrencyService.Init()
	DataService.OnProfileLoaded:Connect(setAttribute)
	DataService.ProfileChanged:Connect(setAttribute)
end

function CurrencyService.Start() end

return CurrencyService
