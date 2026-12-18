-- Shared.Theme (owner: Lead). One visual language for every UI: pinks on near-black.
-- Rule of thumb: dark translucent panels, one hot-pink accent, white text, no borders
-- heavier than 1-2 px, no more than ~4 elements on screen at once during a round.
local Theme = {}

Theme.Color = {
	Ink = Color3.fromRGB(12, 6, 14), -- near-black panel / background
	Plum = Color3.fromRGB(38, 12, 34), -- raised panel
	Pink = Color3.fromRGB(255, 61, 139), -- primary accent (buttons, your bar)
	PinkSoft = Color3.fromRGB(255, 158, 199), -- secondary accent, highlights
	Rose = Color3.fromRGB(190, 30, 100), -- pressed / opponent bar
	White = Color3.fromRGB(255, 244, 250),
	Muted = Color3.fromRGB(176, 140, 162), -- secondary text
	Good = Color3.fromRGB(120, 255, 190), -- success flash
	Bad = Color3.fromRGB(255, 70, 70), -- fail flash
}

Theme.Transparency = {
	Panel = 0.2,
	Scrim = 0.45,
}

Theme.Font = {
	Title = Font.new("rbxasset://fonts/families/FredokaOne.json"),
	Body = Font.new("rbxasset://fonts/families/GothamSSm.json", Enum.FontWeight.Medium),
	Bold = Font.new("rbxasset://fonts/families/GothamSSm.json", Enum.FontWeight.Bold),
}

Theme.Corner = UDim.new(0, 14)
Theme.CornerSmall = UDim.new(0, 8)

-- Display name of the solo opponent everywhere in UI.
Theme.HOST_NAME = "Rosie"

return Theme
