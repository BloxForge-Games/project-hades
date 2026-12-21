--!strict
--[[
	Module: LobbyButterflyController.lua
	Description:
	Butterflies round the town's flowers (2026-12-20), on this client only.
	They replace the old "Pink Butterflies" mesh (four butterflies baked
	into one mesh, spun round one point by a RotateV).

	Each SPOT is a patch of flowers with a home point, a wander radius and
	a most-butterflies count; every session it gets a fresh count from 1
	to that most, so the town never shows the same flock twice. Each
	butterfly is a clone of one of the models in
	ReplicatedStorage.LobbyButterflyModels (2026-12-21: the group's own,
	made with Tripo and split in Blender into a Body and two whole wings,
	WingL and WingR, in five colours; mostly pink, see VARIANTS), each
	wing hinged on the body's line, and flies like one:

	  * Legs: from where it is to a random point over its patch, along a
	    quadratic Bezier bent to one side, so it swings left and right
	    rather than flying straight.
	  * Flutter: a quick wobble up and down on top of the curve (two
	    sines), the jerky bob a real butterfly has.
	  * Wings: a fast flap in flight (FLAP_HZ), a few beats held in a
	    glide now and then; on a perch, folded up and opened slowly.
	  * Perching: now and then a leg ends on the ground (or a flower)
	    under its patch, and it rests there a few seconds before it takes
	    off again.

	The parts are anchored, not collidable, queryable or touchable, cast
	no shadow, and move in one BulkMoveTo a frame. A patch far from the
	camera (SLEEP_DISTANCE) is not updated.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Constants ]--

local FOLDER_NAME = "LobbyButterflies"
local OLD_MODEL_NAME = "Pink Butterflies"

export type Spot = {
	-- The patch's centre (x, z) and roughly its ground height (y).
	center: Vector3,
	-- How far from the centre they wander (studs).
	radius: number,
	-- The most butterflies here (a fresh 1..most every session).
	most: number,
}

-- The flower patches (2026-12-20). Ground height is found by a ray at
-- start, so `center.Y` only has to be near it.
-- Each spot's count is scaled by this (2026-12-20: 20% fewer, too many).
local COUNT_SHARE = 0.8

local SPOTS: { Spot } = {
	-- The fountain's planters, where the old flock was.
	{ center = Vector3.new(543, 30, -101), radius = 9, most = 3 },
	-- Robina's garden.
	{ center = Vector3.new(497, 30, -127), radius = 8, most = 4 },
	-- The shrine's flower pots, by Alina.
	{ center = Vector3.new(441, 32, -71), radius = 7, most = 3 },
	-- The west flower beds.
	{ center = Vector3.new(392, 32, -112), radius = 10, most = 4 },
	-- The pots by the plaza's north-east houses.
	{ center = Vector3.new(605, 28, -90), radius = 6, most = 2 },
	-- The barrel planters by the blacksmith.
	{ center = Vector3.new(578, 29, -156), radius = 6, most = 2 },
	-- The pond's lilies, by the pier.
	{ center = Vector3.new(556, 23, -258), radius = 12, most = 3 },
	-- Tomix and Jaania's bench and its flower box (2026-12-21).
	{ center = Vector3.new(381, 30, -128), radius = 8, most = 4 },
}

-- The models: the folder, and the colours picked from (a name twice is
-- twice as likely).
local MODELS_NAME = "LobbyButterflyModels"
local VARIANTS = { "Pink", "Pink", "Pink", "Blue", "Yellow", "Lilac", "Orange" }
-- Wingspan (studs) at scale 1; each butterfly is scaled by a pick in
-- this range.
local SPAN = 1.8
local SCALE_MIN = 0.8
local SCALE_MAX = 1.15
-- The models face -X (up +Y, left wing on +Z); FIX turns one to face -Z
-- with its left wing on -X, as a butterfly's frame here.
local FIX = CFrame.Angles(0, -math.pi / 2, 0)

-- Flight.
local SPEED_MIN = 3.2
local SPEED_MAX = 5.2
local HEIGHT_MIN = 1.5
local HEIGHT_MAX = 4.5
-- How far a leg's curve bends to the side (studs), and up or down.
local BEND_SIDE = 3
local BEND_UP = 1.2
-- The flutter: two sines on the height (amplitude studs, rate rad/s).
local BOB_SIZE = 0.28
local BOB_RATE = 7
local JITTER_SIZE = 0.09
local JITTER_RATE = 17
-- Wings: flap rate in flight (beats a second), open and closed angles
-- (degrees from flat), a glide's chance per leg and its length.
local FLAP_HZ = 8
local FLAP_LOW = 10
local FLAP_HIGH = 75
local GLIDE_CHANCE = 0.35
local GLIDE_SECONDS = 0.45
-- Perching: the chance a leg ends on the ground, the rest's length, its
-- slow wing rate, and how high it sits.
local PERCH_CHANCE = 0.22
local REST_MIN = 2
local REST_MAX = 5
local REST_FLAP_HZ = 0.6
local PERCH_LIFT = 0.12
-- Bank into turns (radians at full turn), and the most it banks.
local BANK = 0.35
-- Patches farther than this from the camera are not updated.
local SLEEP_DISTANCE = 220

--[ Types ]--

type Butterfly = {
	root: CFrame,
	scale: number,
	-- Parts: body, left wing, right wing; each wing's place in the
	-- body's space at rest, and its hinge (a point on the body's line,
	-- in the body's space).
	parts: { BasePart },
	leftRest: CFrame,
	rightRest: CFrame,
	leftHinge: Vector3,
	rightHinge: Vector3,
	home: Vector3,
	radius: number,
	ground: number,
	speed: number,
	-- The leg: from, control, to; how far along (0..1); its length (s).
	from: Vector3,
	control: Vector3,
	to: Vector3,
	progress: number,
	duration: number,
	perchLeg: boolean,
	-- Resting until this (os.clock()), or 0 in flight.
	restUntil: number,
	glideUntil: number,
	phase: number,
	yaw: number,
}

--[ Controller ]--

local LobbyButterflyController = {
	Name = "LobbyButterflyController",
}

local rng = Random.new()
local folder: Folder? = nil
local butterflies: { Butterfly } = {}
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
local BASEPLATES_NAME = "PlayerBaseplates"
local perchCharacter: Model? = nil

--[ Helpers ]--

-- Rays skip the butterflies and the local character (2026-12-21: built
-- here, was set inline).
local function refreshFilter()
	local list: { Instance } = {}
	if folder then
		table.insert(list, folder)
	end
	if perchCharacter then
		table.insert(list, perchCharacter)
	end
	-- The per-player invisible baseplates (IgnoreListService's mouse
	-- plates, ~130 studs wide at the player's feet) are not ground
	-- (2026-12-21). Made after join, so looked up on every refresh.
	local plates = workspace:FindFirstChild(BASEPLATES_NAME)
	if plates then
		table.insert(list, plates)
	end
	rayParams.FilterDescendantsInstances = list
end

-- The ground's height under (x, z), searched from `fromY` down.
local function groundAt(x: number, z: number, fromY: number): number?
	local result = workspace:Raycast(Vector3.new(x, fromY + 40, z), Vector3.new(0, -120, 0), rayParams)
	return if result then result.Position.Y else nil
end

local function bezier(a: Vector3, b: Vector3, c: Vector3, t: number): Vector3
	local u = 1 - t
	return a * (u * u) + b * (2 * u * t) + c * (t * t)
end

local function bezierTangent(a: Vector3, b: Vector3, c: Vector3, t: number): Vector3
	return (b - a) * (2 * (1 - t)) + (c - b) * (2 * t)
end

-- Starts `fly`'s next leg from where it is.
local function nextLeg(fly: Butterfly, from: Vector3)
	local angle = rng:NextNumber(0, 2 * math.pi)
	local distance = fly.radius * math.sqrt(rng:NextNumber())
	local x = fly.home.X + math.cos(angle) * distance
	local z = fly.home.Z + math.sin(angle) * distance
	local perch = rng:NextNumber() < PERCH_CHANCE
	local ground = groundAt(x, z, fly.ground) or fly.ground
	-- A tree's canopy or a roof is not its patch's ground (2026-12-21).
	if ground > fly.ground + 3 then
		ground = fly.ground
	end
	local to = if perch
		then Vector3.new(x, ground + PERCH_LIFT * fly.scale, z)
		else Vector3.new(x, ground + rng:NextNumber(HEIGHT_MIN, HEIGHT_MAX), z)
	local flat = Vector3.new(to.X - from.X, 0, to.Z - from.Z)
	local side = if flat.Magnitude > 0.01 then Vector3.new(-flat.Z, 0, flat.X).Unit else Vector3.new(1, 0, 0)
	local control = (from + to) / 2
		+ side * rng:NextNumber(-BEND_SIDE, BEND_SIDE)
		+ Vector3.new(0, rng:NextNumber(-BEND_UP * 0.4, BEND_UP), 0)
	fly.from = from
	fly.control = control
	fly.to = to
	fly.progress = 0
	fly.duration = math.max(0.6, (to - from).Magnitude / fly.speed)
	fly.perchLeg = perch
	if rng:NextNumber() < GLIDE_CHANCE then
		fly.glideUntil = os.clock() + GLIDE_SECONDS * rng:NextNumber(0.6, 1.4)
	end
end

local function build(spot: Spot, ground: number, parent: Instance, models: Instance): Butterfly?
	local scale = rng:NextNumber(SCALE_MIN, SCALE_MAX)
	local source = models:FindFirstChild(VARIANTS[rng:NextInteger(1, #VARIANTS)])
	if not (source and source:IsA("Model")) then
		return nil
	end
	local model = source:Clone()
	local body = model:FindFirstChild("Body")
	local left = model:FindFirstChild("WingL")
	local right = model:FindFirstChild("WingR")
	if not (body and body:IsA("BasePart") and left and left:IsA("BasePart") and right and right:IsA("BasePart")) then
		model:Destroy()
		return nil
	end
	-- To size: the span is the wings' outer edges apart.
	local leftAt = body.CFrame:ToObjectSpace(left.CFrame)
	local span = math.abs(leftAt.Z) * 2 + left.Size.Z
	model:ScaleTo(model:GetScale() * SPAN * scale / span)
	leftAt = body.CFrame:ToObjectSpace(left.CFrame)
	local rightAt = body.CFrame:ToObjectSpace(right.CFrame)
	local parts: { BasePart } = { body, left, right }
	for _, part in parts do
		part.Anchored = true
		part.CanCollide = false
		part.CanQuery = false
		part.CanTouch = false
		part.CastShadow = false
		part.Parent = parent
	end
	model:Destroy()
	local start = Vector3.new(
		spot.center.X + rng:NextNumber(-spot.radius, spot.radius) * 0.5,
		ground + rng:NextNumber(HEIGHT_MIN, HEIGHT_MAX),
		spot.center.Z + rng:NextNumber(-spot.radius, spot.radius) * 0.5
	)
	local fly: Butterfly = {
		root = CFrame.new(start),
		scale = scale,
		parts = parts,
		leftRest = leftAt,
		rightRest = rightAt,
		-- The wing's inner edge, along the body's line.
		leftHinge = Vector3.new(leftAt.X, 0, leftAt.Z - left.Size.Z / 2),
		rightHinge = Vector3.new(rightAt.X, 0, rightAt.Z + right.Size.Z / 2),
		home = Vector3.new(spot.center.X, ground, spot.center.Z),
		radius = spot.radius,
		ground = ground,
		speed = rng:NextNumber(SPEED_MIN, SPEED_MAX),
		from = start,
		control = start,
		to = start,
		progress = 1,
		duration = 1,
		perchLeg = false,
		restUntil = 0,
		glideUntil = 0,
		phase = rng:NextNumber(0, 100),
		yaw = rng:NextNumber(0, 2 * math.pi),
	}
	nextLeg(fly, start)
	return fly
end

-- Where `fly`'s parts go this frame (appended to `parts` / `frames`).
local function pose(fly: Butterfly, now: number, deltaTime: number, parts: { BasePart }, frames: { CFrame })
	local position: Vector3
	local wing: number
	local bank = 0
	if fly.restUntil > 0 then
		position = fly.to
		-- Folded up, opening slowly now and then.
		local open = 0.5 + 0.5 * math.sin(now * REST_FLAP_HZ * 2 * math.pi + fly.phase)
		wing = math.rad(85 - 45 * open * open)
		if now >= fly.restUntil then
			fly.restUntil = 0
			nextLeg(fly, position)
		end
	else
		fly.progress = math.min(1, fly.progress + deltaTime / fly.duration)
		local t = fly.progress
		local eased = if fly.perchLeg then 1 - (1 - t) * (1 - t) else t
		position = bezier(fly.from, fly.control, fly.to, eased)
		-- The flutter fades out as it comes in to perch.
		local bob = if fly.perchLeg then (1 - t) else 1
		position += Vector3.new(
			0,
			(
				math.sin(now * BOB_RATE + fly.phase) * BOB_SIZE
				+ math.sin(now * JITTER_RATE + fly.phase * 2) * JITTER_SIZE
			)
				* bob
				* fly.scale,
			0
		)
		local tangent = bezierTangent(fly.from, fly.control, fly.to, eased)
		if Vector3.new(tangent.X, 0, tangent.Z).Magnitude > 0.05 then
			local wanted = math.atan2(-tangent.X, -tangent.Z)
			local turn = math.atan2(math.sin(wanted - fly.yaw), math.cos(wanted - fly.yaw))
			fly.yaw += turn * math.min(1, deltaTime * 6)
			bank = math.clamp(turn, -1, 1) * BANK
		end
		if now < fly.glideUntil then
			wing = math.rad(FLAP_LOW + 5)
		else
			local beat = 0.5 + 0.5 * math.sin(now * FLAP_HZ * 2 * math.pi + fly.phase)
			wing = math.rad(FLAP_LOW + (FLAP_HIGH - FLAP_LOW) * beat)
		end
		if t >= 1 then
			if fly.perchLeg then
				fly.restUntil = now + rng:NextNumber(REST_MIN, REST_MAX)
			else
				nextLeg(fly, position)
			end
		end
	end
	fly.root = CFrame.new(position) * CFrame.Angles(0, fly.yaw, 0) * CFrame.Angles(0, 0, bank)
	-- The body along the heading; each wing turned about its hinge (the
	-- body's line, the model's X) by `wing` from flat, up on its side.
	local body = fly.root * FIX
	table.insert(parts, fly.parts[1])
	table.insert(frames, body)
	table.insert(parts, fly.parts[2])
	table.insert(
		frames,
		body * CFrame.new(fly.leftHinge) * CFrame.Angles(-wing, 0, 0) * CFrame.new(-fly.leftHinge) * fly.leftRest
	)
	table.insert(parts, fly.parts[3])
	table.insert(
		frames,
		body * CFrame.new(fly.rightHinge) * CFrame.Angles(wing, 0, 0) * CFrame.new(-fly.rightHinge) * fly.rightRest
	)
end

--[ Lifecycle ]--

function LobbyButterflyController.Start(_self: typeof(LobbyButterflyController))
	-- The old flock (one spinning mesh) goes, on this client.
	local old = workspace:FindFirstChild(OLD_MODEL_NAME)
	if old then
		old:Destroy()
	end

	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace
	folder = holder
	refreshFilter()
	-- The player baseplates folder appears once a player joins (2026-12-21).
	workspace.ChildAdded:Connect(function(child)
		if child.Name == BASEPLATES_NAME then
			refreshFilter()
		end
	end)

	task.spawn(function()
		-- Let the map stream in under the patches before finding ground.
		local ignore = workspace:WaitForChild("IgnoreInstances", 30)
		if ignore then
			ignore:WaitForChild("Map", 30)
		end
		task.wait(2)
		local models = ReplicatedStorage:WaitForChild(MODELS_NAME, 30)
		if not models then
			return
		end
		for _, spot in SPOTS do
			local ground = groundAt(spot.center.X, spot.center.Z, spot.center.Y) or spot.center.Y
			-- Rounded at random, so 0.8 x the count on average.
			local count = math.floor(rng:NextInteger(1, spot.most) * COUNT_SHARE + rng:NextNumber())
			for _ = 1, count do
				local fly = build(spot, ground, holder, models)
				if fly then
					table.insert(butterflies, fly)
				end
			end
		end
		local parts: { BasePart } = {}
		local frames: { CFrame } = {}
		RunService.RenderStepped:Connect(function(deltaTime: number)
			local camera = workspace.CurrentCamera
			if not camera then
				return
			end
			local eye = camera.CFrame.Position
			local now = os.clock()
			table.clear(parts)
			table.clear(frames)
			for _, fly in butterflies do
				if (fly.home - eye).Magnitude <= SLEEP_DISTANCE then
					pose(fly, now, math.min(deltaTime, 0.1), parts, frames)
				end
			end
			if #parts > 0 then
				workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
			end
		end)
	end)
	-- Characters are not ground to perch on.
	Players.LocalPlayer.CharacterAdded:Connect(function(character)
		perchCharacter = character
		refreshFilter()
	end)
end

return LobbyButterflyController
