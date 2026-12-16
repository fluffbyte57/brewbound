-- DevHooks (owner: Lead). STUDIO-ONLY test hooks for play-testing (never active on live servers).
-- ServerStorage.BrewDevHook (BindableFunction, server-side only; clients cannot reach it):
--   Invoke("SetGauge", userId, value)      set a seated player's gauge (next drink can KO)
--   Invoke("TimeScale", tableId, scale)     scale phase timers of one table (1 = normal)
--   Invoke("State", tableId) -> {state, round, mode, seats}
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")

local DevHooks = {}

function DevHooks.Init() end

function DevHooks.Start()
	if not RunService:IsStudio() then return end
	local GaugeService = require(script.Parent:WaitForChild("GaugeService"))
	local TableService = require(script.Parent:WaitForChild("TableService"))
	local bf = ServerStorage:FindFirstChild("BrewDevHook") or Instance.new("BindableFunction")
	bf.Name = "BrewDevHook"
	bf.OnInvoke = function(cmd, a, b)
		if cmd == "SetGauge" then
			local plr = Players:GetPlayerByUserId(a)
			local p = plr and GaugeService.GetParticipant(plr)
			if not p then return false end
			p.gauge = b
			GaugeService.Sync(p)
			return true
		elseif cmd == "TimeScale" then
			local tbl = TableService.GetTable(a)
			if not tbl then return false end
			tbl.timeScale = b
			return true
		elseif cmd == "State" then
			local tbl = TableService.GetTable(a)
			if not tbl then return nil end
			return { state = tbl.state, round = tbl.round, mode = tbl.mode, running = tbl.running }
		end
		return nil
	end
	bf.Parent = ServerStorage
end

return DevHooks
