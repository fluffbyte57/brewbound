-- Shared.FlaskCatalog (owner: Lead). Visual + text definitions for flask kinds.
-- Gameplay numbers live in Config.Specials; this module is presentation only.
local FlaskCatalog = {}

FlaskCatalog.MODEL_NAMES = { "Flask_Round", "Flask_Tall", "Flask_Squat" } -- children of Shared.FlaskModels; slot i uses MODEL_NAMES[i] by default

FlaskCatalog.Kinds = {
	Normal = {
		displayName = "Brew",
		description = "A bubbling brew. Odds and Toxicity shown.",
		liquidColor = nil, -- use FlaskCatalog.ColorForToxicity
		glowColor = nil,
		vfxKey = "Bubbles",
		revealSound = "Chime",
		special = false,
	},
	Antidote = {
		displayName = "Antidote",
		description = "Gauge -20 and +5 points.",
		liquidColor = Color3.fromRGB(120, 235, 255),
		glowColor = Color3.fromRGB(160, 250, 255),
		vfxKey = "Sparkle",
		revealSound = "ChimeHigh",
		special = true,
	},
	Mystery = {
		displayName = "Mystery Brew",
		description = "Odds hidden until drunk. Pays x1.5.",
		liquidColor = Color3.fromRGB(40, 30, 60),
		glowColor = Color3.fromRGB(200, 120, 255),
		vfxKey = "Smoke",
		revealSound = "Whisper",
		special = true,
	},
	Double = {
		displayName = "Double Draught",
		description = "x2 points on success, x2 gauge on fail.",
		liquidColor = Color3.fromRGB(255, 190, 40),
		glowColor = Color3.fromRGB(255, 220, 90),
		vfxKey = "Embers",
		revealSound = "Gong",
		special = true,
	},
	Mirror = {
		displayName = "Mirror Tonic",
		description = "Swap your gauge with the player on your left.",
		liquidColor = Color3.fromRGB(220, 225, 235),
		glowColor = Color3.fromRGB(255, 255, 255),
		vfxKey = "Shimmer",
		revealSound = "Glass",
		special = true,
	},
}

FlaskCatalog.UI = {
	CHANCE_COLOR = Color3.fromRGB(90, 220, 110), -- green dial
	TOXICITY_COLOR = Color3.fromRGB(170, 90, 255), -- purple number
	GAUGE_COLOR = Color3.fromRGB(120, 255, 200),
	GLIMMER_COLOR = Color3.fromRGB(255, 215, 110),
}

-- Normal flask liquid colour ramps green -> amber -> violet with toxicity.
local LOW = Color3.fromRGB(110, 230, 120)
local MID = Color3.fromRGB(255, 180, 60)
local HIGH = Color3.fromRGB(170, 70, 255)
function FlaskCatalog.ColorForToxicity(t: number): Color3
	local a = math.clamp((t - 6) / (38 - 6), 0, 1)
	if a < 0.5 then
		return LOW:Lerp(MID, a * 2)
	end
	return MID:Lerp(HIGH, (a - 0.5) * 2)
end

function FlaskCatalog.Get(kind: string)
	return FlaskCatalog.Kinds[kind] or FlaskCatalog.Kinds.Normal
end

return FlaskCatalog
