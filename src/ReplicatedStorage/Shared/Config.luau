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
	MODES = { "Casual", "Ranked", "Solo", "Private" },
	PRIVATE_CODE_LENGTH = 5,
	PRIVATE_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789",
	LOBBY_TABLES = 6,
	TABLES_PER_MATCH_SERVER = 4,
}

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
-- Monetization. All deterministic. IDs are placeholders until created on Creator Hub.
------------------------------------------------------------------------
Config.Passes = {
	BigBellyVial = { id = 0, price = 199, capBonus = 20, casualOnly = true }, -- PLACEHOLDER: replace with Creator Hub ID
	GlimmerX2 = { id = 0, price = 249, glimmerMult = 2 }, -- PLACEHOLDER: replace with Creator Hub ID
	VipLab = { id = 0, price = 299 }, -- PLACEHOLDER: replace with Creator Hub ID
	HostVoicePack = { id = 0, price = 99 }, -- PLACEHOLDER: replace with Creator Hub ID
}

Config.Products = {
	Revive = { id = 0, price = 25, revives = 1 }, -- PLACEHOLDER: replace with Creator Hub ID
	Revive5 = { id = 0, price = 99, revives = 5 }, -- PLACEHOLDER: replace with Creator Hub ID
	Glimmer500 = { id = 0, price = 49, glimmer = 500 }, -- PLACEHOLDER: replace with Creator Hub ID
	Glimmer1500 = { id = 0, price = 129, glimmer = 1500 }, -- PLACEHOLDER: replace with Creator Hub ID
	Glimmer5000 = { id = 0, price = 349, glimmer = 5000 }, -- PLACEHOLDER: replace with Creator Hub ID
	FlaskSkin_Emerald = { id = 0, price = 35, cosmetic = "FlaskSkin_Emerald" }, -- PLACEHOLDER: replace with Creator Hub ID
	KoAnim_Frog = { id = 0, price = 75, cosmetic = "KoAnim_Frog" }, -- PLACEHOLDER: replace with Creator Hub ID
	Throne_Gilded = { id = 0, price = 150, cosmetic = "Throne_Gilded" }, -- PLACEHOLDER: replace with Creator Hub ID
	NewtColour_Azure = { id = 0, price = 50, cosmetic = "NewtColour_Azure" }, -- PLACEHOLDER: replace with Creator Hub ID
}

Config.Badges = {
	FirstKO = 0, -- PLACEHOLDER: replace with Creator Hub ID
	IronBelly = 0, -- PLACEHOLDER: replace with Creator Hub ID
	Daredevil = 0, -- PLACEHOLDER: replace with Creator Hub ID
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

function Config.IsRankedUnlocked(levels: any): boolean
	return Config.LevelFromUpgrades(levels) >= Config.Ranked.MIN_LEVEL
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
