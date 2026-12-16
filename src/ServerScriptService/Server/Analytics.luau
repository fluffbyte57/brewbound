-- Analytics (owner: Agent B, Data/Economy).
-- Thin, crash-proof wrapper over AnalyticsService. Every call is pcall'd and skips
-- bots / non-Player values, so gameplay code can call it freely.
--
-- Public API (dot calls):
--   Analytics.Economy(player, flow: "Source"|"Sink", amount, endingBalance, transactionType?, itemSku?, fields?)
--       amount is always positive. transactionType: a name from Analytics.TX (enum .Name) or a custom string.
--   Analytics.Funnel(player, funnelName, funnelSessionId, step, stepName?, fields?)   recurring funnels
--   Analytics.MatchFunnel(player, matchSessionId, stepKey)   stepKey in Analytics.MATCH_STEPS
--   Analytics.ShopFunnel(player, shopSessionId, stepKey)     stepKey in Analytics.SHOP_STEPS
--   Analytics.Onboarding(player, step, stepName?)            one-time FTUE funnel
--   Analytics.Custom(player, eventName, value?, fields?)
--   Analytics.Fields(a?, b?, c?) -> customFields table (CustomField01..03, stringified)
local AnalyticsService = game:GetService("AnalyticsService")

local Analytics = {}

Analytics.CURRENCY = "Glimmer"

Analytics.TX = {
	IAP = "IAP",
	TimedReward = "TimedReward",
	Onboarding = "Onboarding",
	Shop = "Shop",
	Gameplay = "Gameplay",
	ContextualPurchase = "ContextualPurchase",
}

-- Recurring funnels (max 10 funnels per place, 1 reserved for onboarding).
Analytics.MATCH_STEPS = { JoinedTable = 1, MatchStarted = 2, Round5 = 3, MatchFinished = 4, Rematch = 5 }
Analytics.SHOP_STEPS = { Opened = 1, ViewedItem = 2, Prompted = 3, Purchased = 4 }
Analytics.ONBOARDING_STEPS = { Joined = 1, SatAtTable = 2, FirstDrink = 3, FirstMatchFinished = 4, FirstUpgrade = 5 }

local function txName(name: string?): string
	if type(name) ~= "string" or name == "" then return "Gameplay" end
	local ok, enumItem = pcall(function()
		return (Enum.AnalyticsEconomyTransactionType :: any)[name]
	end)
	if ok and enumItem then return enumItem.Name end
	return name -- custom transaction type string is allowed
end

local function validPlayer(player): boolean
	return typeof(player) == "Instance" and player:IsA("Player") and player.UserId > 0 and player.Parent ~= nil
end

local function safe(label: string, fn: () -> ())
	local ok, err = pcall(fn)
	if not ok then
		warn(("[Analytics] %s failed: %s"):format(label, tostring(err)))
	end
end

function Analytics.Fields(a: any?, b: any?, c: any?)
	local f = {}
	local ok = pcall(function()
		if a ~= nil then f[Enum.AnalyticsCustomFieldKeys.CustomField01.Name] = tostring(a) end
		if b ~= nil then f[Enum.AnalyticsCustomFieldKeys.CustomField02.Name] = tostring(b) end
		if c ~= nil then f[Enum.AnalyticsCustomFieldKeys.CustomField03.Name] = tostring(c) end
	end)
	return ok and f or nil
end

function Analytics.Economy(player, flow: string, amount: number, endingBalance: number, transactionType: string?, itemSku: string?, fields: any?)
	if not validPlayer(player) then return end
	if type(amount) ~= "number" or amount <= 0 then return end
	safe("Economy", function()
		local flowEnum = (flow == "Sink") and Enum.AnalyticsEconomyFlowType.Sink or Enum.AnalyticsEconomyFlowType.Source
		AnalyticsService:LogEconomyEvent(player, flowEnum, Analytics.CURRENCY, math.abs(amount),
			endingBalance or 0, txName(transactionType), itemSku, fields)
	end)
end

function Analytics.Funnel(player, funnelName: string, sessionId: string, step: number, stepName: string?, fields: any?)
	if not validPlayer(player) then return end
	safe("Funnel", function()
		AnalyticsService:LogFunnelStepEvent(player, funnelName, tostring(sessionId), step, stepName, fields)
	end)
end

function Analytics.MatchFunnel(player, matchSessionId: string, stepKey: string)
	local step = Analytics.MATCH_STEPS[stepKey]
	if not step then return end
	Analytics.Funnel(player, "Match", matchSessionId, step, stepKey)
end

function Analytics.ShopFunnel(player, shopSessionId: string, stepKey: string)
	local step = Analytics.SHOP_STEPS[stepKey]
	if not step then return end
	Analytics.Funnel(player, "Shop", shopSessionId, step, stepKey)
end

function Analytics.Onboarding(player, step: number | string, stepName: string?)
	if type(step) == "string" then
		stepName = stepName or step
		step = Analytics.ONBOARDING_STEPS[step]
	end
	if type(step) ~= "number" or not validPlayer(player) then return end
	safe("Onboarding", function()
		AnalyticsService:LogOnboardingFunnelStepEvent(player, step, stepName)
	end)
end

function Analytics.Custom(player, eventName: string, value: number?, fields: any?)
	if not validPlayer(player) then return end
	safe("Custom", function()
		AnalyticsService:LogCustomEvent(player, eventName, value or 1, fields)
	end)
end

function Analytics.Init() end
function Analytics.Start() end

return Analytics
