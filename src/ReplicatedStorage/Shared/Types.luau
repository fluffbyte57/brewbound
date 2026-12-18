--!strict
-- Shared.Types (owner: Lead). Luau types shared by server and client.
-- Usage: local Types = require(Shared.Types); local f: Types.FlaskInfo = ...

export type RoundState = "Waiting" | "Intro" | "Reveal" | "Picking" | "DrinkReveal" | "Settle" | "GameOver"
export type FlaskKind = "Normal" | "Antidote" | "Mystery" | "Double" | "Mirror"
export type TableMode = "Casual" | "Ranked" | "Solo" | "Private" | "Bots"
export type FailEffect = "Blur" | "PickTimerMinus1" | "FlipLabels"
export type BotPersonality = "Cautious" | "Greedy" | "Balanced"
export type UpgradeTrack = "cap" | "resist" | "insight" | "steady"

-- One flask as sent in FlasksRevealed. Mystery: chance/toxicity are nil for clients without peek.
export type FlaskInfo = {
	id: number, -- 1..3, slot index (matches FlaskSpawns.Flask<id>)
	kind: FlaskKind,
	chance: number?, -- integer percent 25..92 (+8 when Steady Hand applied to this player only)
	toxicity: number?, -- integer T
	modelName: string, -- child of Shared.FlaskModels
}

export type DrinkResultPayload = {
	tableId: string,
	userId: number, -- bots use negative ids (-1..-6)
	flaskId: number, -- 0 = skipped
	success: boolean,
	pointsDelta: number,
	gauge: number,
	cap: number,
	knockedOut: boolean,
	effect: FailEffect?,
}

export type Seat = {
	seatIndex: number, -- 1..6
	userId: number, -- negative for bots
	isBot: boolean,
	personality: BotPersonality?,
	displayName: string,
	isHost: boolean?, -- Rosie's seat (NPC Rosie or a human Become-Rosie player)
}

export type MatchStanding = {
	userId: number,
	displayName: string,
	points: number,
	place: number,
	knockedOut: boolean,
	glimmerEarned: number,
	xpEarned: number?, -- humans only (LevelService)
	level: number?, -- player level after this match
	leveledUp: boolean?,
	isHost: boolean?, -- Rosie (NPC or human): no rewards
}

export type UpgradeLevels = { cap: number, resist: number, insight: number, steady: number }

export type Profile = {
	v: number,
	glimmer: number,
	upgrades: UpgradeLevels,
	revives: number,
	cosmetics: { [string]: boolean },
	equipped: { [string]: string },
	daily: { day: number, lastClaim: number },
	ranked: { elo: number },
	stats: { [string]: number },
	processedReceipts: { string }, -- last 50 PurchaseIds
	xp: number, -- total XP (Config.LevelFromXP)
	queueTokens: { boost: number, front: number }, -- paid Rosie-queue skips not used yet
	rosiePending: number, -- unused Become Rosie purchases
	lock: { jobId: string, ts: number }?,
}

-- Sanitised subset sent by ProfileSync / GetProfile (no lock, no receipts).
export type ProfileView = {
	glimmer: number,
	upgrades: UpgradeLevels,
	revives: number,
	cosmetics: { [string]: boolean },
	equipped: { [string]: string },
	daily: { day: number, lastClaim: number, canClaim: boolean },
	ranked: { elo: number },
	stats: { [string]: number },
	passes: { [string]: boolean },
	level: { level: number, xp: number, into: number, need: number }?,
	queueTokens: { boost: number, front: number }?,
	rosie: { pending: number }?,
}

export type QueueEntry = { userId: number, displayName: string, level: number, boosted: boolean, front: boolean }
export type QueuePlaying = { barId: string, userId: number, displayName: string, level: number, round: number, maxRounds: number }
export type QueueState = {
	entries: { QueueEntry }, -- in order; position = index
	playing: { QueuePlaying },
	bars: number,
	estimatedTurnSeconds: number, -- for the RECIPIENT: avg match x (their position, or #entries+1 if not queued) / bars
	secondsPerSpot: number,
	yourPosition: number, -- recipient's position (0 = not queued)
}

export type Result = { ok: boolean, err: string?, data: any? }

return {}
