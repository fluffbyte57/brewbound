-- Shared.Remotes (owner: Lead). Single source of every network remote.
-- Server: creates instances in ReplicatedStorage.Shared.RemoteInstances on first require.
-- Client: waits for them. Usage: local Remotes = require(Shared.Remotes); Remotes.TableState:FireClient(...)
-- Payloads are documented in Shared.CONTRACT. Adding a remote = Lead-only change.
local RunService = game:GetService("RunService")

local FOLDER_NAME = "RemoteInstances"
local CLIENT_TIMEOUT = 30

local DEFINITIONS = {
	-- Server -> Client (RemoteEvent)
	{ name = "TableState", class = "RemoteEvent" },
	{ name = "FlasksRevealed", class = "RemoteEvent" },
	{ name = "DrinkResult", class = "RemoteEvent" },
	{ name = "ProfileSync", class = "RemoteEvent" },
	{ name = "MatchEnded", class = "RemoteEvent" },
	{ name = "HostQuip", class = "RemoteEvent" },
	{ name = "Notify", class = "RemoteEvent" },
	{ name = "SpectateReactionBroadcast", class = "UnreliableRemoteEvent" },
	-- Client -> Server (RemoteEvent)
	{ name = "ChooseFlask", class = "RemoteEvent" },
	{ name = "UseSkip", class = "RemoteEvent" },
	{ name = "UseSteadyHand", class = "RemoteEvent" },
	{ name = "Cheer", class = "RemoteEvent" },
	{ name = "RematchVote", class = "RemoteEvent" },
	{ name = "LeaveTable", class = "RemoteEvent" },
	{ name = "SpectateReaction", class = "UnreliableRemoteEvent" },
	-- Client -> Server (RemoteFunction, returns result table)
	{ name = "RequestRevive", class = "RemoteFunction" },
	{ name = "BuyUpgrade", class = "RemoteFunction" },
	{ name = "CreatePrivateTable", class = "RemoteFunction" },
	{ name = "JoinByCode", class = "RemoteFunction" },
	{ name = "JoinQueue", class = "RemoteFunction" },
	{ name = "ClaimDaily", class = "RemoteFunction" },
	{ name = "GetProfile", class = "RemoteFunction" },
	-- GetBadgeStatus() -> Result{data = {[badgeKey]=boolean}} (Agent L, Server.BadgeStatusService; Lead-approved)
	{ name = "GetBadgeStatus", class = "RemoteFunction" },
	-- Monetization v2 (Agent M, Server.MonetizationService; see CONTRACT section 8 "Monetization v2")
	-- RequestRewardedAd() -> Result{data = {result: string, left: number}}  lobby only, server shows the ad
	{ name = "RequestRewardedAd", class = "RemoteFunction" },
	-- ShopAction(action, arg?) -> Result{data = ProfileView?}  BuyHandSkin | EquipHandSkin | BuyStarterPack |
	--   SubscribeLabPass | ClaimLabPass
	{ name = "ShopAction", class = "RemoteFunction" },
	-- Rosie's Bar queue + levels (Agent S, Server.RosieQueueService / LevelService; CONTRACT section 8)
	-- RosieQueue(action: "Join"|"Leave"|"Get") -> Result{data = QueueState}
	{ name = "RosieQueue", class = "RemoteFunction" },
	-- RosieQueueState(state: QueueState)  server -> every player on each change (debounced)
	{ name = "RosieQueueState", class = "RemoteEvent" },
	-- RosieQueueCall(barTableId: string, seatsAt: number (server time))  server -> the player whose turn it is
	{ name = "RosieQueueCall", class = "RemoteEvent" },
	-- LevelUp(newLevel: number, glimmerReward: number)  server -> that player
	{ name = "LevelUp", class = "RemoteEvent" },
	-- Become Rosie (Agent S, Server.BecomeRosieService; CONTRACT section 8 "Become Rosie")
	-- BecomeRosie(action "Get"|"Prompt"|"Activate"|"Stop", confirm?) -> Result{data = {isRosie, state, barId?,
	--   pending, waitSeconds?}}   ("Stop" needs confirm == true)
	{ name = "BecomeRosie", class = "RemoteFunction" },
	-- RosieAnnounce({userId, displayName})  server -> every player (this server + other servers via MessagingService)
	{ name = "RosieAnnounce", class = "RemoteEvent" },
	-- RosieStatus({state "Idle"|"Waiting"|"Active", barId?, reason?, waitSeconds?})  server -> that player
	{ name = "RosieStatus", class = "RemoteEvent" },
}

local Remotes = {}
Remotes.Definitions = DEFINITIONS

local folder: Instance
if RunService:IsServer() then
	local shared = script.Parent
	folder = shared:FindFirstChild(FOLDER_NAME)
	if not folder then
		folder = Instance.new("Folder")
		folder.Name = FOLDER_NAME
		folder.Parent = shared
	end
	for _, def in DEFINITIONS do
		local inst = folder:FindFirstChild(def.name)
		if inst and inst.ClassName ~= def.class then
			inst:Destroy()
			inst = nil
		end
		if not inst then
			inst = Instance.new(def.class)
			inst.Name = def.name
			inst.Parent = folder
		end
		Remotes[def.name] = inst
	end
else
	folder = script.Parent:WaitForChild(FOLDER_NAME, CLIENT_TIMEOUT)
	if not folder then
		warn("[Remotes] RemoteInstances folder not found; is Server.Main running?")
	else
		for _, def in DEFINITIONS do
			local inst = folder:WaitForChild(def.name, CLIENT_TIMEOUT)
			if not inst then
				warn("[Remotes] missing remote " .. def.name)
			end
			Remotes[def.name] = inst
		end
	end
end

Remotes.Folder = folder

return Remotes
