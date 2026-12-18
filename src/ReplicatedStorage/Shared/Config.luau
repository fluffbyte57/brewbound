-- Shared.Config (owner: Lead). Every tunable number in Brewbound.
-- Phase 1 agents: READ ONLY. Request changes through the Lead.
local RunService = game:GetService("RunService")

local Config = {}

Config.VERSION = "0.2.0-phase2"

------------------------------------------------------------------------
-- Modes
------------------------------------------------------------------------
Config.SINGLE_PLACE = true -- tables run inside the lobby place (teleports untestable in Studio)
Config.FORCE_MOCK_DATASTORE = false -- set true to always use the in-memory mock store
-- Auto-set by Config.DetectDataStoreAccess() (called by Server.Main before any Init):
-- true when a DataStore probe fails (e.g. Studio API access off / unpublished place).
Config.USE_MOCK_DATASTORE = false
Config.DEBUG = RunService:IsStudio()

------------------------------------------------------------------------
-- Table / round
------------------------------------------------------------------------
Config.Table = {
	MAX_PLAYERS = 6, -- seats Seat1..Seat6
	MIN_PLAYERS = 1, -- solo vs bots allowed
	MATCH_START_DELAY = 15, -- seconds after the 2nd player sits (or immediately when full)
	BOT_PERSONALITIES = { "Cautious", "Greedy", "Balanced" },
	BOT_NAMES = { "Apprentice Pip", "Apprentice Bramble", "Apprentice Wick", "Apprentice Sorrel", "Apprentice Tansy", "Apprentice Nib" },
}

-- Solo = one-on-one vs Rosie at a private bar (ServerStorage.SoloBarTemplate cloned into
-- Workspace.SoloBars as "Solo<n>" at x = BAR_X0 - BAR_SPACING*(n-1)). Added by Agent S.
-- Round-table bots use the seated human's Roblox friends (avatar + display name). Server.FriendBots.
Config.FriendBots = {
	ENABLED = true,
	CACHE_SIZE = 6, -- friend avatars prebuilt per player on join
	FETCH_PAGES = 2, -- friends list pages read (up to ~100 friends)
}

Config.Solo = {
	OPPONENT_NAME = "Rosie",
	OPPONENT_PERSONALITY = "Balanced", -- BotBrain personality (same rules, same odds, no cheating)
	OPPONENT_SEAT = 2, -- bot seat; userId = -OPPONENT_SEAT (contract: seat k bot => -k)
	OPPONENT_USER_ID = -2,
	DRINK_TIME = 3.2, -- DrinkReveal seconds per drinker at a bar (fits Rosie's drink + reaction)
	HOST_DRINK_REACT_AT = 1.75, -- seconds into Rosie's drink when her reaction / quip starts
	BAR_X0 = -600,
	BAR_SPACING = 200,
	MAX_BARS = 12,
	TEMPLATE_WAIT = 8, -- seconds JoinQueue("Solo") waits for ServerStorage.SoloBarTemplate
	MIRROR_ENABLED = true, -- 1v1 Mirror Tonic = swap gauges with your opponent
	FLASK_SCALE = 0.65, -- counter flasks at a bar are shrunk so Rosie stays in view (NpcHost.SpawnFlasks)
}

Config.States = { "Waiting", "Intro", "Reveal", "Picking", "DrinkReveal", "Settle", "GameOver" }

Config.Round = {
	ROUNDS_PER_MATCH = 10,
	INTRO_TIME = 3,
	REVEAL_TIME = 4, -- odds reveal
	CARD_STAGGER = 0.6, -- seconds between flask cards popping
	PICK_TIME = 8,
	DRINK_TIME_PER_PLAYER = 2, -- per drinker, clockwise from FirstSeat
	SETTLE_TIME = 3,
	GAMEOVER_TIME = 8,
	REMATCH_VOTE_TIME = 10,
	FIRST_SEAT_ROTATES = true, -- first drinker moves one seat clockwise each round
	SKIPS_PER_MATCH = 2,
	SKIP_POINTS = 0,
	SKIP_GAUGE_DELTA = -3,
	KO_POINTS_KEEP = 0.75, -- knocked-out players keep x0.75 of points
	LAST_STANDING_BONUS = 25, -- sole survivor bonus, match ends
	TIMEOUT_PICK = "LowestToxicity", -- auto-pick on timeout
}

------------------------------------------------------------------------
-- Flask generation (server only, FlaskRng)
-- T = randint(TOX_MIN, TOX_MAX)
-- C = clamp(CHANCE_BASE - CHANCE_PER_TOX*T + randint(-CHANCE_JITTER, CHANCE_JITTER), CHANCE_MIN, CHANCE_MAX)
------------------------------------------------------------------------
Config.Flask = {
	COUNT = 3,
	TOX_MIN = 6,
	TOX_MAX = 35,
	CHANCE_BASE = 95,
	CHANCE_PER_TOX = 1.8,
	CHANCE_JITTER = 10,
	CHANCE_MIN = 25,
	CHANCE_MAX = 92,
	SAFE_TOX_MAX = 15, -- at least one flask per round has T <= 15
	LATE_ROUND_START = 6, -- from round 6 onward...
	LATE_ROUND_TOX_BONUS = 3, -- ...every flask gets +3 T
	ROLL_RULE = "roll < chance", -- roll = rng:NextInteger(0, 99); success if roll < chance
	HIDE_ODDS_WHILE_PICKING = true, -- odds show during Reveal, then turn into "?" while picking (memory test)
	-- End of Reveal: flasks spin and swap places in random directions (NpcHost.ShuffleFlasks); labels hide
	-- while the table model attribute Shuffling is true. Flask ids stay with their models.
	SHUFFLE = { ENABLED = true, TIME = 2.4, SWAPS = 4 },
}

function Config.ComputeChance(toxicity: number, jitter: number): number
	local c = Config.Flask.CHANCE_BASE - Config.Flask.CHANCE_PER_TOX * toxicity + jitter
	return math.clamp(math.floor(c + 0.5), Config.Flask.CHANCE_MIN, Config.Flask.CHANCE_MAX)
end

------------------------------------------------------------------------
-- Special flasks
------------------------------------------------------------------------
Config.Specials = {
	CHANCE_PER_SLOT = 0.15,
	MAX_PER_ROUND = 1,
	ENABLED_DEFAULT = true,
	Antidote = { GAUGE_DELTA = -20, POINTS = 5 },
	Mystery = { PAYOUT_MULT = 1.5, HIDE_ODDS = true, PURCHASABLE = false }, -- free gameplay only, never sold
	Double = { POINTS_MULT = 2, GAUGE_FAIL_MULT = 2 },
	Mirror = { SWAP_WITH = "Left" }, -- left = next occupied, non-KO seat in increasing SeatIndex (wraps)
}

------------------------------------------------------------------------
-- Gauge (Fizz Gauge)
------------------------------------------------------------------------
Config.Gauge = {
	BASE_CAP = 100,
	BASE_RESISTANCE = 1.5,
	SUCCESS_MULT = 0.5, -- success: gauge += 0.5*T
	-- fail: gauge += Resistance*T
	DECAY_PER_ROUND = 6, -- -6 at end of each round
	MIN = 0,
	KO_AT_OR_ABOVE_CAP = true,
}

Config.FailEffects = {
	KINDS = { "Blur", "PickTimerMinus1", "FlipLabels" }, -- one random light bad effect on fail
	PICK_TIMER_PENALTY = 1,
	BLUR_DURATION = 6,
}

Config.SteadyHand = {
	CHANCE_BONUS = 8, -- +8% chance on one chosen flask; boosted % shown before commit
}

Config.Revive = {
	MAX_PER_MATCH = 1,
	RETURN_GAUGE_FRACTION = 0.6, -- return at 60% gauge
	CASUAL_ONLY = true,
	PROMPT_AFTER_KO_ANIM = true, -- dismissable, no countdown
}

------------------------------------------------------------------------
-- Glimmer (currency)
------------------------------------------------------------------------
Config.Glimmer = {
	JOIN_MATCH = 10,
	POINTS_PER_GLIMMER = 5, -- +1 per 5 points
	PLACE_BONUS = { 30, 15, 8 }, -- 1st / 2nd / 3rd
	SOLO_MULT = 0.5,
	PARTY_FRIEND_BONUS = 0.2, -- launch hook: +20% with friend in party
	GLIMMER_X2_PASS_MULT = 2,
}

------------------------------------------------------------------------
-- Upgrades (Casual tables only). Index 0..10 = level.
------------------------------------------------------------------------
Config.Upgrades = {
	MAX_LEVEL = 10,
	TRACK_IDS = { "cap", "resist", "insight", "steady" },
	-- Cost to BUY level n (n = 1..10); same for every track.
	COST = { [1] = 50, [2] = 90, [3] = 150, [4] = 230, [5] = 340, [6] = 480, [7] = 650, [8] = 860, [9] = 1100, [10] = 1400 },
	cap = { [0] = 100, 110, 120, 130, 140, 150, 158, 166, 174, 182, 190 },
	resist = { [0] = 1.50, 1.47, 1.44, 1.41, 1.38, 1.35, 1.32, 1.29, 1.26, 1.23, 1.20 },
	steady = { [0] = 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 3 }, -- Steady Hand uses per match
	-- Insight perks are cumulative; value = perks unlocked at that level.
	insight = {
		[0] = {},
		{},
		{ peekMysteries = 1 },
		{ peekMysteries = 1 },
		{ peekMysteries = 1, seeNextSpecialSlot = true },
		{ peekMysteries = 1, seeNextSpecialSlot = true },
		{ peekMysteries = 2, seeNextSpecialSlot = true },
		{ peekMysteries = 2, seeNextSpecialSlot = true },
		{ peekMysteries = 2, seeNextSpecialSlot = true, seeOpponentGauge = 1 },
		{ peekMysteries = 2, seeNextSpecialSlot = true, seeOpponentGauge = 1 },
		{ peekMysteries = 2, seeNextSpecialSlot = true, seeOpponentGauge = 1, pickTimerBonus = 1 },
	},
}

------------------------------------------------------------------------
-- Daily login (7-day loop). Missing a day steps back MISS_STEP_BACK day(s); no full reset.
------------------------------------------------------------------------
Config.Daily = {
	DAY_SECONDS = 86400,
	MISS_STEP_BACK = 1,
	REWARDS = {
		{ kind = "Glimmer", amount = 25 },
		{ kind = "Glimmer", amount = 40 },
		{ kind = "ReviveToken", amount = 1 },
		{ kind = "Glimmer", amount = 60 },
		{ kind = "Cosmetic", id = "FlaskSkin_Daily5" },
		{ kind = "Glimmer", amount = 80 },
		{ kind = "Glimmer", amount = 150, extra = { kind = "Cosmetic", id = "HostHat_Daily7" } },
	},
}

------------------------------------------------------------------------
-- Ranked: fixed stats for everyone; no revives, no upgrades, passes ignored.
------------------------------------------------------------------------
Config.Ranked = {
	GAUGE_CAP = 120,
	RESISTANCE = 1.40,
	STEADY_USES = 0,
	ALLOW_REVIVES = false,
	ALLOW_UPGRADES = false,
	ALLOW_PASSES = false,
	MIN_LEVEL = 5,
	ELO_START = 1000,
	ELO_K = 24,
}

------------------------------------------------------------------------
-- Queues / lobby
------------------------------------------------------------------------
Config.Queue = {
	-- "Solo" = Rosie's Bar queue (RosieQueueService); "Bots" = you + 3 apprentice bots at a lobby round table.
	MODES = { "Casual", "Ranked", "Solo", "Private", "Bots" },
	PRIVATE_CODE_LENGTH = 5,
	PRIVATE_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789",
	LOBBY_TABLES = 3, -- Workspace.Tables.Table1..3 = the lobby's Quick Play / Ranked round tables
	-- Max round tables in total. When the 3 lobby tables are taken, Bots / Private / Quick Play / Ranked spill
	-- to extra off-lobby tables (LobbyQueue clones Room + table at x = Table1 + EXTRA_X0 + EXTRA_SPACING*(k-1)).
	TABLES_PER_MATCH_SERVER = 8,
	EXTRA_X0 = 320, -- first extra table (and its Room clone, ~164 wide) is well east of the lobby (x <= 80)
	EXTRA_SPACING = 240, -- >= Room width + margin: clones never overlap each other
}

-- Lobby round tables have no host NPC (TableService.CreateTable no longer clones HostNPC; NpcHost / quips
-- handle a table without a Host).
Config.RoundTables = {
	HOST_NPC = false,
}

-- "Become Rosie" (Products.BecomeRosie, 499 R$): a player replaces NPC Rosie at one lobby bar
-- (Server.BecomeRosieService; CONTRACT section 8 "Become Rosie").
Config.HumanRosie = {
	ENABLED = true,
	PREFERRED_BAR = "RosieBar1",
	ANNOUNCE_TOPIC = "BB_RosieAnnounce", -- MessagingService topic (all servers)
	ANNOUNCE_MIN_INTERVAL = 5, -- seconds between this server's publishes
	ANNOUNCE_MAX_AGE = 300, -- drop announcements older than this (seconds)
	BANNER_SECONDS = 5,
	AFK_TIMEOUT_STREAK = 3, -- consecutive timed-out picks -> back to NPC Rosie (no refund)
	IDLE_RESET_SECONDS = 900, -- no challenger for this long (empty queue) -> reset + token refund
	ARM_WAIT_MAX = 420, -- max wait for the bar's current match before the activation is cancelled
	REMORPH_MAX = 3, -- character respawns re-morphed per session before Reset("died")
	NAME_FORMAT = "Rosie (%s)",
	NAME_MAX = 40,
}

-- Rosie's Bar in the lobby (Workspace.RosieBars.Bar1..BarN, TableId "RosieBar<n>"): one server-wide,
-- first-come-first-served queue (Server.RosieQueueService). Paid skips: Products.QueueBoost / QueueFront.
Config.RosieQueue = {
	BARS = 2, -- bars Agent W builds (the server uses every valid Workspace.RosieBars child)
	MAX_QUEUE = 50,
	CALL_SECONDS = 5, -- heads-up (RosieQueueCall) before the player is seated
	BROADCAST_DEBOUNCE = 0.2,
	DEFAULT_MATCH_SECONDS = 150, -- turn estimate until real Rosie matches have been timed
	BOOST_SPOTS = 3,
}

------------------------------------------------------------------------
-- Player level (XP). Ranked unlocks at Config.Ranked.MIN_LEVEL of THIS level.
------------------------------------------------------------------------
Config.Levels = {
	MAX = 100,
	XP_MATCH = 20, -- every finished match
	XP_PER_POINT = 0.25, -- final points x 0.25 (floored)
	XP_WIN = 30, -- 1st place in a match with 2+ participants
	XP_NO_KO = 10, -- finished without being knocked out
	XP_FOR = function(level: number): number -- XP needed to go from `level` to `level + 1`
		return 100 + (level - 1) * 40
	end,
	LEVEL_UP_GLIMMER = 25, -- reward on reaching level n = 25 * n Glimmer
}

-- Total XP -> (level, xpIntoLevel, xpForNext). Level starts at 1. At MAX, into = need.
function Config.LevelFromXP(xp: number?): (number, number, number)
	local L = Config.Levels
	local rest = math.max(0, math.floor(tonumber(xp) or 0))
	local level = 1
	while level < L.MAX do
		local need = L.XP_FOR(level)
		if rest < need then
			return level, rest, need
		end
		rest -= need
		level += 1
	end
	local need = L.XP_FOR(L.MAX)
	return L.MAX, need, need
end

-- Player level from a number, a Player (attribute "Level"), a profile ({xp}) or a ProfileView
-- ({level = {level, xp, into, need}}). Unknown -> 1.
function Config.PlayerLevel(x: any): number
	if type(x) == "number" then return math.floor(x) end
	if typeof(x) == "Instance" then
		local v = x:GetAttribute("Level")
		return type(v) == "number" and v or 1
	end
	if type(x) == "table" then
		if type(x.level) == "table" and type(x.level.level) == "number" then return x.level.level end
		if type(x.level) == "number" then return x.level end
		if type(x.xp) == "number" then return (Config.LevelFromXP(x.xp)) end
	end
	return 1
end

Config.VipLab = {
	ROUND_OPTIONS = { 6, 10, 15 },
	SPECIALS_TOGGLE = true,
}

Config.Spectate = {
	CHEERS_PER_ROUND = 1,
	CHEER_TIMER_BONUS = 1,
	REACTIONS = { "Laugh", "Gasp", "Clap", "Skull", "Heart", "Fire" },
}

------------------------------------------------------------------------
-- Client feel
------------------------------------------------------------------------
Config.Camera = {
	YAW_LIMIT = 70,
	PITCH_LIMIT = 35,
	FOV = 70,
	REVEAL_TWEEN = 1.2,
	DRINKER_CUT_TWEEN = 0.35,
}

------------------------------------------------------------------------
-- Audio. Every sound id in one place. "" (or nil) = play nothing, silently.
-- Played through the Audio API (AudioPlayer -> Wire -> AudioDeviceOutput).
-- Creator Store ids are UNVERIFIED for this universe's audio privacy: check before launch.
------------------------------------------------------------------------
Config.Audio = {
	-- Gameplay stings (EffectsController.PlaySound)
	Effects = {
		Success = { id = "rbxassetid://96659579913194", volume = 0.8 }, -- "PathComplete" chime (verify)
		Fail = { id = "", volume = 0.8 }, -- TODO: short comedic "bloop"
		Poof = { id = "rbxassetid://101988252664265", volume = 1 }, -- "Poof Cartoon" (verify)
		Fascinating = { id = "", volume = 1 }, -- TODO: host sting / drum hit
		Select = { id = "", volume = 0.4 }, -- TODO: soft glass tick
		Confirm = { id = "", volume = 0.7 }, -- TODO: cork pop
	},
	-- UI clicks / toasts (UIUtil.Sfx). Built-in Studio/engine sounds.
	UI = {
		Chime = { id = "rbxasset://sounds/electronicpingshort.wav", volume = 1 },
		Click = { id = "rbxasset://sounds/clickfast.wav", volume = 1 },
		Whoosh = { id = "rbxasset://sounds/swoosh.wav", volume = 1 },
		Fail = { id = "rbxasset://sounds/uuhhh.mp3", volume = 1 },
	},
}

-- Returns a playable asset string or nil (nil = stay silent).
function Config.AudioId(group: string, key: string): string?
	local g = Config.Audio[group]
	local e = g and g[key]
	local id = type(e) == "table" and e.id or e
	if type(id) ~= "string" or id == "" or id == "rbxassetid://0" then return nil end
	return id
end

------------------------------------------------------------------------
-- Data
------------------------------------------------------------------------
Config.Data = {
	STORE_NAME = "Profiles_v1",
	KEY_PREFIX = "User_", -- key = "User_" .. UserId; pass {UserId} as userIds
	SCHEMA_VERSION = 1,
	AUTOSAVE_INTERVAL = 60,
	LOCK_TIMEOUT = 300, -- a session lock older than this is considered stale
	RECEIPT_HISTORY = 50,
	LEADERBOARD_STORES = {
		MostPoints = "LB_MostPoints_v1",
		LongestStreak = "LB_LongestStreak_v1",
		BiggestGulp = "LB_BiggestGulp_v1",
		Ranked = "LB_Ranked_v1",
	},
}

Config.RemoteGuard = {
	MAX_CALLS_PER_SECOND = 5,
}

------------------------------------------------------------------------
-- Monetization. All deterministic. Pass and product IDs created on Creator Hub (2026-12-16).
------------------------------------------------------------------------
Config.Passes = {
	BigBellyVial = { id = 2123815442, price = 199, capBonus = 20, casualOnly = true },
	GlimmerX2 = { id = 2127302348, price = 249, glimmerMult = 2 },
	VipLab = { id = 2124183181, price = 299 },
	HostVoicePack = { id = 2123563547, price = 99 },
}

Config.Products = {
	Revive = { id = 3746885353, price = 25, revives = 1 },
	Revive5 = { id = 3746885508, price = 99, revives = 5 },
	Glimmer500 = { id = 3746885619, price = 49, glimmer = 500 },
	Glimmer1500 = { id = 3746885709, price = 129, glimmer = 1500 },
	Glimmer5000 = { id = 3746885814, price = 349, glimmer = 5000 },
	FlaskSkin_Emerald = { id = 3746885894, price = 35, cosmetic = "FlaskSkin_Emerald" },
	KoAnim_Frog = { id = 3746886000, price = 75, cosmetic = "KoAnim_Frog" },
	Throne_Gilded = { id = 3746886098, price = 150, cosmetic = "Throne_Gilded" },
	NewtColour_Azure = { id = 3746886170, price = 50, cosmetic = "NewtColour_Azure" },
	-- Monetization v2 (Agent M). id 0 = PLACEHOLDER until created in Creator Hub (buy buttons show "Soon").
	-- Starter Pack: one per player (server checks profile.starterPack before prompting; a paid receipt is
	-- always granted even if already owned).
	StarterPack = { id = 3747547406, price = 99, revives = 3, glimmer = 1500, cosmetic = "HandSkin_VelvetNight", starterPack = true },
	HandSkin_VelvetNight = { id = 3747547477, price = 35, cosmetic = "HandSkin_VelvetNight" },
	HandSkin_CandyStripe = { id = 3747547549, price = 49, cosmetic = "HandSkin_CandyStripe" },
	HandSkin_Starlight = { id = 3747547617, price = 75, cosmetic = "HandSkin_Starlight" },
	HandSkin_Gilded = { id = 3747547665, price = 150, cosmetic = "HandSkin_Gilded" },
	-- Rosie's Bar queue skips (Agent S). Granted ONLY in MonetizationService.ProcessReceipt as a stored
	-- token (profile.queueTokens); RosieQueueService spends it right away if you are queued, else on your
	-- next join. Front-buyers are ordered by purchase time and never passed by a later Boost.
	QueueBoost = { id = 3747558037, price = 25, spots = 3, queueToken = "boost" },
	QueueFront = { id = 3747558085, price = 75, queueToken = "front" },
	-- Become Rosie (Agent S): stored as profile.rosiePending (+1, same transaction as the receipt id);
	-- Server.BecomeRosieService spends it when the morph happens.
	BecomeRosie = { id = 3747649366, price = 499, becomeRosie = true },
}

-- Rewarded video ads (AdService). Reward = the existing Revive developer product; the grant happens in
-- MonetizationService.ProcessReceipt (ProductPurchaseChannel.AdReward counts toward the daily limit).
-- REVIVE_PLACEMENT_ID: optional Creator Hub placement id (0 = default placement).
Config.Ads = {
	-- true = the ad revive shows in Shop > Items as a disabled "Coming next update" card, no AdService calls,
	-- and the server refuses ad requests. Set false once the game is ads-eligible and serving is on.
	COMING_SOON = true,
	REWARDED_REVIVE_PER_DAY = 5, -- per player per UTC day
	REVIVE_PLACEMENT_ID = 0,
	REWARD_PRODUCT = "Revive", -- Config.Products key
	SHOW_TIMEOUT = 75, -- seconds the server waits for ShowRewardedVideoAdAsync before giving up
}

-- Experience subscriptions. id is a string like "EXP-1234567890" ("" = placeholder: "Coming soon").
Config.Subscriptions = {
	LabPass = { id = "EXP-6526044956914745913", name = "Lab Pass", DAILY_GLIMMER = 200, handSkin = "LabPass" },
}

function Config.IsPlaceholderSubscription(id: string?): boolean
	return type(id) ~= "string" or id == ""
end

-- First-person hand & sleeve skins (cosmetic, only the wearer sees them). Order = shop order.
-- key: profile.equipped.handSkin value; cosmetic: profile.cosmetics id (nil for Default / subscription).
-- glimmer: Glimmer price (nil = not for Glimmer); product: Config.Products key (nil = not for Robux);
-- subscription: Config.Subscriptions key that unlocks it while active.
Config.HandSkins = {
	{ key = "Default", name = "Your Avatar", desc = "Your own shirt and colours." },
	{ key = "VelvetNight", cosmetic = "HandSkin_VelvetNight", name = "Velvet Night", desc = "Black velvet sleeves, hot-pink cuffs.",
		sleeve = Color3.fromRGB(16, 10, 18), sleeveMaterial = "Fabric", cuff = Color3.fromRGB(255, 61, 139), cuffMaterial = "SmoothPlastic",
		glimmer = 2500, product = "HandSkin_VelvetNight" },
	{ key = "CandyStripe", cosmetic = "HandSkin_CandyStripe", name = "Candy Stripe", desc = "Soft-pink sleeves, crisp white cuffs.",
		sleeve = Color3.fromRGB(255, 170, 205), sleeveMaterial = "Fabric", cuff = Color3.fromRGB(255, 250, 252), cuffMaterial = "SmoothPlastic",
		glimmer = 5000, product = "HandSkin_CandyStripe" },
	{ key = "Starlight", cosmetic = "HandSkin_Starlight", name = "Starlight", desc = "Deep navy sleeves, moonlit cuffs.",
		sleeve = Color3.fromRGB(16, 22, 58), sleeveMaterial = "Fabric", cuff = Color3.fromRGB(150, 175, 255), cuffMaterial = "Neon",
		product = "HandSkin_Starlight" },
	{ key = "Gilded", cosmetic = "HandSkin_Gilded", name = "Gilded", desc = "Plum sleeves with real gold cuffs.",
		sleeve = Color3.fromRGB(70, 18, 62), sleeveMaterial = "Fabric", cuff = Color3.fromRGB(232, 184, 72), cuffMaterial = "Foil",
		product = "HandSkin_Gilded" },
	{ key = "LabPass", name = "Lab Coat", desc = "Violet sleeves, neon-pink cuffs. Lab Pass only.",
		sleeve = Color3.fromRGB(88, 40, 160), sleeveMaterial = "Fabric", cuff = Color3.fromRGB(255, 70, 170), cuffMaterial = "Neon",
		subscription = "LabPass" },
}

function Config.GetHandSkin(key: string?): any
	for _, s in Config.HandSkins do
		if s.key == key then return s end
	end
	return nil
end

Config.Badges = {
	FirstKO = 1173315905676360,
	IronBelly = 1298870494484750,
	Daredevil = 2014347832575318,
	DAREDEVIL_DOUBLES = 5,
}

Config.PlaceIds = {
	Lobby = 0, -- PLACEHOLDER: replace with Creator Hub ID
	Match = 0, -- PLACEHOLDER: replace with Creator Hub ID
}

------------------------------------------------------------------------
-- Helpers
------------------------------------------------------------------------
function Config.IsPlaceholderId(id: number?): boolean
	return id == nil or id == 0
end

-- Player "level" = sum of upgrade levels across every track (Config.Upgrades.TRACK_IDS).
-- Shared by server (LobbyQueue / TableService Ranked gate) and client (LobbyUIController).
-- Accepts an UpgradeLevels table ({cap, resist, insight, steady}) or a profile / ProfileView
-- that carries `.upgrades`.
function Config.LevelFromUpgrades(levels: any): number
	if type(levels) ~= "table" then return 0 end
	if type(levels.upgrades) == "table" then levels = levels.upgrades end
	local total = 0
	for _, track in Config.Upgrades.TRACK_IDS do
		local v = levels[track]
		if type(v) == "number" then total += math.floor(v) end
	end
	return total
end

-- Ranked gate = PLAYER (XP) level >= Config.Ranked.MIN_LEVEL. Accepts what Config.PlayerLevel accepts
-- (number, Player, profile {xp}, ProfileView {level = {...}}). LevelFromUpgrades is no longer used here.
function Config.IsRankedUnlocked(x: any): boolean
	return Config.PlayerLevel(x) >= Config.Ranked.MIN_LEVEL
end

local detected = false
-- Server only. Probes DataStore access once; sets Config.USE_MOCK_DATASTORE.
function Config.DetectDataStoreAccess(): boolean
	if detected then return Config.USE_MOCK_DATASTORE end
	detected = true
	if Config.FORCE_MOCK_DATASTORE then
		Config.USE_MOCK_DATASTORE = true
		return true
	end
	if not RunService:IsServer() then return Config.USE_MOCK_DATASTORE end
	local ok = pcall(function()
		local store = game:GetService("DataStoreService"):GetDataStore(Config.Data.STORE_NAME)
		-- Probe a WRITE: Studio with read-only / no API access must fall back to the mock store.
		store:UpdateAsync("__probe", function(old)
			return (typeof(old) == "number" and old or 0) + 1
		end)
	end)
	Config.USE_MOCK_DATASTORE = not ok
	if not ok then
		print("[Config] DataStore access unavailable -> USE_MOCK_DATASTORE = true")
	end
	return Config.USE_MOCK_DATASTORE
end

return Config
