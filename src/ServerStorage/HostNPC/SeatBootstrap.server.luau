-- Host SeatBootstrap (owner: Lead). Sits Professor Rosie in her table's HostSeat
-- and pins him there. Animations (Shared.Animations.Host_*) are played by Server.NpcHost (Agent A).
local model = script.Parent
local humanoid = model:WaitForChild("Humanoid")
local root = model:WaitForChild("HumanoidRootPart")
local tableModel = model.Parent
local seat = tableModel and tableModel:FindFirstChild("HostSeat")

for _, state in { Enum.HumanoidStateType.Jumping, Enum.HumanoidStateType.FallingDown,
	Enum.HumanoidStateType.Ragdoll, Enum.HumanoidStateType.Climbing, Enum.HumanoidStateType.Swimming } do
	humanoid:SetStateEnabled(state, false)
end
humanoid.WalkSpeed = 0
humanoid.AutoRotate = false

-- R6 seated pose, applied from each joint's RestC0 attribute (idempotent; works for clones).
-- Thighs 90 deg forward, arms relaxed slightly forward onto the lap. NpcHost gestures read
-- RestC0/PoseC0 so they compose with this pose.
local SIT_POSE = {
	["Right Hip"] = CFrame.Angles(0, 0, math.rad(90)),
	["Left Hip"] = CFrame.Angles(0, 0, math.rad(-90)),
	["Right Shoulder"] = CFrame.Angles(0, 0, math.rad(35)) * CFrame.Angles(math.rad(-8), 0, 0),
	["Left Shoulder"] = CFrame.Angles(0, 0, math.rad(-35)) * CFrame.Angles(math.rad(-8), 0, 0),
}
local torso = model:FindFirstChild("Torso")
if torso and model:GetAttribute("RigKind") == "R6" then
	for jointName, rot in SIT_POSE do
		local j = torso:FindFirstChild(jointName)
		if j and j:IsA("Motor6D") then
			local rest = j:GetAttribute("RestC0")
			if typeof(rest) ~= "CFrame" then
				rest = j.C0
				j:SetAttribute("RestC0", rest)
			end
			j.C0 = rest * rot
			j:SetAttribute("PoseC0", j.C0)
		end
	end
	local neck = torso:FindFirstChild("Neck")
	if neck and typeof(neck:GetAttribute("RestC0")) ~= "CFrame" then
		neck:SetAttribute("RestC0", neck.C0)
	end
end

-- R6 SeatWeld puts the root 1.5 studs above the seat top; pre-place there so nothing jumps.
local function seatedCFrame()
	return seat.CFrame * CFrame.new(0, seat.Size.Y / 2 + 1.5, 0)
end

if seat and seat:IsA("Seat") then
	seat.Disabled = false
	root.CFrame = seatedCFrame()
	seat:Sit(humanoid)
	task.wait(0.5)
	if seat.Occupant ~= humanoid then
		root.CFrame = seatedCFrame()
		seat:Sit(humanoid)
	end
	model:SetAttribute("Seated", seat.Occupant == humanoid)
else
	root.Anchored = true
	model:SetAttribute("Seated", false)
end
