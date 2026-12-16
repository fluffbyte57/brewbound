-- Client.ClientMain (owner: Lead). Boots every client controller: Init all, then Start all.
-- Phase 1 agents: do NOT edit. New ModuleScripts in StarterPlayerScripts.Client are auto-loaded
-- after the ordered list (alphabetically). Start() must not yield; spawn long loops with task.spawn.
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
require(Shared:WaitForChild("Config"))
require(Shared:WaitForChild("Remotes")) -- client side: waits for server-created remotes

local ORDER = {
	"EffectsController",
	"CameraController",
	"SelectionController",
	"TableUIController",
	"SpectateController",
	"ShopController",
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
		warn(("[ClientMain] require %s failed: %s"):format(inst.Name, tostring(result)))
	end
end

for _, name in ORDER do
	local inst = folder:FindFirstChild(name)
	if inst and inst:IsA("ModuleScript") then
		load(inst)
	else
		warn("[ClientMain] missing module " .. name)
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
				warn(("[ClientMain] %s.%s error: %s"):format(entry.name, phase, tostring(err)))
			end
		end
	end
end

print(("[Brewbound] client booted %d modules"):format(#modules))
