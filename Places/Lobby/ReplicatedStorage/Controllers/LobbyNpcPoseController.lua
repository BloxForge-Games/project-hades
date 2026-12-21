--[[
	Module: LobbyNpcPoseController.lua
	Description:
	Sits the hub's seated town folk (2026-12-20), on every client: the
	diners at the tables and Aria on her bench. Each model under
	IgnoreInstances.NPCs whose Pose attribute is "Sit" is posed; every
	other NPC keeps the plain idle (2026-12-20: no kneeling, leaning or
	gestures).

	THE SIT. Relaxed, like someone perched on a bench: thighs forward and
	angled down toward the floor (R6 legs have no knee, so the whole leg
	angles), arms hanging with the hands resting on the seat beside them,
	head dipped a little. The rig is placed in Studio with its root just
	above its seat, so nothing here moves the root.

	HOW. The pose is written on the R6 joints' C1, which nothing else in
	the hub writes: the idle animation (Transform), the head-look and the
	body turn (LobbyNpcLifeController, on C0) and the cower
	(LobbyNpcFlinchController, on Transform) all still play on top of it.
	A pose angle reads like a Transform: C1 = rest C1 * pose:Inverse().
	The posed C1s are worked out once per NPC (2026-12-20); each frame
	only re-checks them and writes a joint whose C1 no longer matches
	(a rebuilt or reset joint), instead of rewriting all six.
]]

--[ Roblox Services ]--

local RunService = game:GetService("RunService")

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local NPC_FOLDER_NAME = "NPCs"
local FIND_TIMEOUT_SECONDS = 30
local RIG_WAIT_SECONDS = 10

local POSE_ATTRIBUTE = "Pose"

-- Joint rotations (x, y, z radians, as a Transform) per pose. Shoulders
-- and hips: +z swings the right limb forward, -z the left.
type Angles = { number }
local POSES: { [string]: { [string]: Angles } } = {
	Sit = {
		["Right Hip"] = { 0, 0, 1.15 },
		["Left Hip"] = { 0, 0, -1.15 },
		["Right Shoulder"] = { 0, 0, 0.3 },
		["Left Shoulder"] = { 0, 0, -0.3 },
		Neck = { -0.12, 0, 0 },
	},
}

local JOINTS = { "RootJoint", "Neck", "Right Shoulder", "Left Shoulder", "Right Hip", "Left Hip" }

--[ Types ]--

type Posed = {
	model: Model,
	joints: { [string]: Motor6D },
	-- The posed C1 per joint (only the joints the pose turns).
	posedC1: { [string]: CFrame },
}

--[ Controller ]--

local LobbyNpcPoseController = {
	Name = "LobbyNpcPoseController",
}

local posed: { [Model]: Posed } = {}

--[ Helpers ]--

local function track(model: Instance)
	if not model:IsA("Model") or posed[model] then
		return
	end
	local poseName = model:GetAttribute(POSE_ATTRIBUTE)
	local pose = if type(poseName) == "string" then POSES[poseName] else nil
	if not pose then
		return
	end
	task.spawn(function()
		local root = model:WaitForChild("HumanoidRootPart", RIG_WAIT_SECONDS)
		local torso = model:WaitForChild("Torso", RIG_WAIT_SECONDS)
		if not root or not torso then
			return
		end
		local joints: { [string]: Motor6D } = {}
		local posedC1: { [string]: CFrame } = {}
		for _, name in JOINTS do
			local holder = if name == "RootJoint" then root else torso
			local joint = holder:FindFirstChild(name)
			local angles = pose[name]
			if joint and joint:IsA("Motor6D") and angles then
				joints[name] = joint
				posedC1[name] = joint.C1 * CFrame.Angles(angles[1], angles[2], angles[3]):Inverse()
			end
		end
		posed[model] = {
			model = model,
			joints = joints,
			posedC1 = posedC1,
		}
	end)
end

local function step()
	for model, entry in posed do
		if not model.Parent then
			posed[model] = nil
			continue
		end
		-- Written only when it differs (2026-12-20): the pose is constant,
		-- so this is normally a read and a compare per joint.
		for name, joint in entry.joints do
			local target = entry.posedC1[name]
			if not joint.C1:FuzzyEq(target, 1e-5) then
				joint.C1 = target
			end
		end
	end
end

--[ Lifecycle ]--

function LobbyNpcPoseController.Start(_self: typeof(LobbyNpcPoseController))
	RunService.Heartbeat:Connect(step)
	task.spawn(function()
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, FIND_TIMEOUT_SECONDS)
		local folder = ignore and ignore:WaitForChild(NPC_FOLDER_NAME, FIND_TIMEOUT_SECONDS)
		if not folder then
			return
		end
		for _, child in folder:GetChildren() do
			track(child)
		end
		folder.ChildAdded:Connect(track)
	end)
end

return LobbyNpcPoseController
