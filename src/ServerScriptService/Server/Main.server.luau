-- Server.Main (owner: Lead). Boots every server module: Init all, then Start all.
-- Phase 1 agents: do NOT edit. New modules dropped in ServerScriptService.Server are auto-loaded
-- after the ordered list (alphabetically). Start() must not yield; spawn long loops with task.spawn.
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
require(Shared:WaitForChild("Remotes")) -- server side: creates every remote instance

Config.DetectDataStoreAccess() -- sets Config.USE_MOCK_DATASTORE before any module Init

local ORDER = {
	"Analytics",
	"DataService",
	"CurrencyService",
	"UpgradeService",
	"DailyRewardService",
	"MonetizationService",
	"RemoteGuard",
	"FlaskRng",
	"GaugeService",
	"BotBrain",
	"NpcHost",
	"RoundStateMachine",
	"TableService",
	"LobbyQueue",
}

local folder = script.Parent
local modules = {}
local seen = {}

local function load(inst)
	if seen[inst] then return end
	seen[inst] = true
	local ok, result = pcall(require, inst)
	if ok then
		table.insert(modules, { name = inst.Name, mod = result })
	else
		warn(("[Server.Main] require %s failed: %s"):format(inst.Name, tostring(result)))
	end
end

for _, name in ORDER do
	local inst = folder:FindFirstChild(name)
	if inst and inst:IsA("ModuleScript") then
		load(inst)
	else
		warn("[Server.Main] missing module " .. name)
	end
end

local extras = {}
for _, child in folder:GetChildren() do
	if child:IsA("ModuleScript") and not seen[child] then
		table.insert(extras, child)
	end
end
table.sort(extras, function(a, b) return a.Name < b.Name end)
for _, inst in extras do load(inst) end

for _, phase in { "Init", "Start" } do
	for _, entry in modules do
		local fn = type(entry.mod) == "table" and entry.mod[phase]
		if type(fn) == "function" then
			local ok, err = pcall(fn)
			if not ok then
				warn(("[Server.Main] %s.%s error: %s"):format(entry.name, phase, tostring(err)))
			end
		end
	end
end

print(("[Brewbound] server booted %d modules (SINGLE_PLACE=%s, mockDataStore=%s)"):format(
	#modules, tostring(Config.SINGLE_PLACE), tostring(Config.USE_MOCK_DATASTORE)))
