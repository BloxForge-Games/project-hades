--!strict
--[[
	Module: LobbyDummyWobbleController.lua
	Description:
	Rocks the town's training dummies when they are hit (2026-12-19), on
	every client.

	Each TestDummy (TrainingDummyData.TEST_DUMMY_NAME) pivots about the
	centre of its base. A hit (the server's TrainingDummyService ticks
	HIT_COUNT_ATTRIBUTE after setting HIT_PUSH_ATTRIBUTE, a flat vector
	away from the hitter) kicks it into a tilt away from the hitter, and a
	bouncy, lightly damped spring brings it back past upright a few times
	before it settles: an elastic, wobbly-man feel. A hit from off its front
	also twists it a little about its own vertical, the way a glancing blow
	would. Crits push harder (a longer push vector), and hits in quick
	succession stack.

	The dummy is anchored and only moved here, on this client; the server
	never moves it, so nothing fights the wobble.

	The dummies are found by the Zombie tag the server gives every dummy
	(TrainingDummyService._setUp) and their name (2026-12-20; it used to
	watch every instance added anywhere in the workspace), and dropped
	again when the tag goes (streamed out or destroyed).
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Dependencies ]--

local TrainingDummyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TrainingDummyData)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)

--[ Constants ]--

local FIND_DELAY_SECONDS = 2
-- The tilt spring: its natural frequency (Hz) and damping ratio (well
-- under 1, so it overshoots and bounces back a few times).
local TILT_FREQUENCY = 1.7
local TILT_DAMPING = 0.16
-- Peak tilt from one normal hit, in degrees, and the most it ever leans.
local TILT_PER_HIT = 13
local MAX_TILT = 32
-- The twist spring, and the most a fully side-on hit twists it (degrees).
local TWIST_FREQUENCY = 2.4
local TWIST_DAMPING = 0.2
local TWIST_PER_HIT = 9
-- Below these (radians, radians per second) a dummy is at rest.
local REST_ANGLE = 0.0005
local REST_SPEED = 0.003

--[ Types ]--

type Wobbler = {
	model: Model,
	pivot: CFrame, -- the base centre, axis-aligned with the dummy
	parts: { { part: BasePart, offset: CFrame } },
	tilt: Vector3, -- rotation vector in world space (flat: x and z only)
	tiltSpeed: Vector3,
	twist: number,
	twistSpeed: number,
	awake: boolean,
	hitConnection: RBXScriptConnection?,
}

--[ Controller ]--

local LobbyDummyWobbleController = {
	Name = "LobbyDummyWobbleController",
}

--[ Helpers ]--

local tiltOmega = 2 * math.pi * TILT_FREQUENCY
local twistOmega = 2 * math.pi * TWIST_FREQUENCY

local function newWobbler(model: Model): Wobbler?
	local boxCFrame, boxSize = model:GetBoundingBox()
	local base = boxCFrame * CFrame.new(0, -boxSize.Y / 2, 0)
	-- Keep only the dummy's own facing about the vertical.
	local look = base.LookVector
	local flatLook = Vector3.new(look.X, 0, look.Z)
	if flatLook.Magnitude < 0.01 then
		flatLook = Vector3.new(0, 0, -1)
	end
	local pivot = CFrame.lookAt(base.Position, base.Position + flatLook.Unit)
	local parts = {}
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("BasePart") and descendant.Name ~= "RaycastHitbox" then
			table.insert(parts, { part = descendant, offset = pivot:ToObjectSpace(descendant.CFrame) })
		end
	end
	if #parts == 0 then
		return nil
	end
	return {
		model = model,
		pivot = pivot,
		parts = parts,
		tilt = Vector3.zero,
		tiltSpeed = Vector3.zero,
		twist = 0,
		twistSpeed = 0,
		awake = false,
		hitConnection = nil,
	}
end

-- A hit pushing the dummy along `push` (flat, away from the hitter).
local function kick(wobbler: Wobbler, push: Vector3)
	local strength = push.Magnitude
	if strength < 0.01 then
		return
	end
	local direction = push.Unit
	-- Turning about up x direction tips the top toward `direction`.
	local up: Vector3 = Vector3.yAxis
	local axis = up:Cross(direction)
	-- A spring released at speed v peaks near v / omega.
	wobbler.tiltSpeed += axis * (math.rad(TILT_PER_HIT) * tiltOmega * strength)
	-- Side-on hits twist it: the sine of the angle between its facing and
	-- the push, signed by which side.
	local sideways = wobbler.pivot.LookVector:Cross(direction).Y
	wobbler.twistSpeed += sideways * math.rad(TWIST_PER_HIT) * twistOmega * strength
	wobbler.awake = true
end

local function step(wobbler: Wobbler, deltaTime: number)
	-- Small fixed steps keep the bouncy spring stable on long frames.
	local remaining = math.min(deltaTime, 0.1)
	while remaining > 0 do
		local dt = math.min(remaining, 1 / 120)
		remaining -= dt
		local tiltAccel = -wobbler.tilt * (tiltOmega * tiltOmega) - wobbler.tiltSpeed * (2 * TILT_DAMPING * tiltOmega)
		wobbler.tiltSpeed += tiltAccel * dt
		wobbler.tilt += wobbler.tiltSpeed * dt
		local twistAccel = -wobbler.twist * (twistOmega * twistOmega)
			- wobbler.twistSpeed * (2 * TWIST_DAMPING * twistOmega)
		wobbler.twistSpeed += twistAccel * dt
		wobbler.twist += wobbler.twistSpeed * dt
	end
	-- Never lean past MAX_TILT (stacked hits).
	local maxTilt = math.rad(MAX_TILT)
	if wobbler.tilt.Magnitude > maxTilt then
		wobbler.tilt = wobbler.tilt.Unit * maxTilt
		wobbler.tiltSpeed *= 0.5
	end
	if
		wobbler.tilt.Magnitude < REST_ANGLE
		and wobbler.tiltSpeed.Magnitude < REST_SPEED
		and math.abs(wobbler.twist) < REST_ANGLE
		and math.abs(wobbler.twistSpeed) < REST_SPEED
	then
		wobbler.tilt = Vector3.zero
		wobbler.tiltSpeed = Vector3.zero
		wobbler.twist = 0
		wobbler.twistSpeed = 0
		wobbler.awake = false
	end
	local angle = wobbler.tilt.Magnitude
	local lean = if angle > 0 then CFrame.fromAxisAngle(wobbler.tilt.Unit, angle) else CFrame.identity
	local pose = CFrame.new(wobbler.pivot.Position) * lean * wobbler.pivot.Rotation * CFrame.Angles(0, wobbler.twist, 0)
	for _, entry in wobbler.parts do
		entry.part.CFrame = pose * entry.offset
	end
end

--[ Lifecycle ]--

function LobbyDummyWobbleController.Start(_self: typeof(LobbyDummyWobbleController))
	task.spawn(function()
		local wobblers: { [Model]: Wobbler } = {}

		local function track(instance: Instance)
			if
				not instance:IsA("Model")
				or instance.Name ~= TrainingDummyData.TEST_DUMMY_NAME
				or wobblers[instance]
			then
				return
			end
			-- Streaming may deliver the parts after the model.
			local model = instance :: Model
			task.delay(FIND_DELAY_SECONDS, function()
				if wobblers[model] or not model:IsDescendantOf(workspace) or not model:HasTag(TagList.Zombie) then
					return
				end
				local wobbler = newWobbler(model)
				if not wobbler then
					return
				end
				wobblers[model] = wobbler
				wobbler.hitConnection = model
					:GetAttributeChangedSignal(TrainingDummyData.HIT_COUNT_ATTRIBUTE)
					:Connect(function()
						local push = model:GetAttribute(TrainingDummyData.HIT_PUSH_ATTRIBUTE)
						if typeof(push) == "Vector3" then
							kick(wobbler, push)
						end
					end)
			end)
		end

		-- Untagged (streamed out or destroyed): forgotten (2026-12-20).
		local function untrack(instance: Instance)
			local wobbler = if instance:IsA("Model") then wobblers[instance] else nil
			if wobbler then
				wobblers[instance :: Model] = nil
				if wobbler.hitConnection then
					wobbler.hitConnection:Disconnect()
				end
			end
		end

		CollectionService:GetInstanceAddedSignal(TagList.Zombie):Connect(track)
		CollectionService:GetInstanceRemovedSignal(TagList.Zombie):Connect(untrack)
		for _, instance in CollectionService:GetTagged(TagList.Zombie) do
			track(instance)
		end

		RunService.RenderStepped:Connect(function(deltaTime: number)
			for _, wobbler in wobblers do
				if wobbler.awake and wobbler.model.Parent then
					step(wobbler, deltaTime)
				end
			end
		end)
	end)
end

return LobbyDummyWobbleController
