--!strict
--[[
	Module: LobbyChickenController.lua
	Description:
	Chickens round the town (2026-12-20), on this client only. Each is a
	clone of the place's workspace.Chicken0 model (anchored MeshParts, its
	pivot facing -Z); the original is destroyed on this client once it
	has been cloned, and again if streaming ever sends it back.

	Each SPOT is a home point, a wander radius and a count range; every
	session it gets a fresh count in that range (MAX_CHICKENS in all).
	Every part's offset from the pivot is recorded once, and each frame a
	chicken's pivot and its parts' local motion are worked out:

	  * Wander: short walks to a random point in its home radius, idle
	    spells and pecking bouts, turning smoothly to its heading.
	  * Idle: the head snaps to a new angle (turned, cocked) and holds
	    it, as a chicken does.
	  * Peck: the body tips forward round the hips and the head stoops
	    to the ground, then bursts of two or three quick pecks.
	  * Walk: the body bobs and waddles, legs step forward and back in
	    turn, the feet lifted a little.
	  * Flee: when the local player comes within FLEE_RADIUS it runs
	    away (a little off straight) at FLEE_SPEED, hopping and flapping
	    its wings, for a second or two after the player last came close;
	    it never strays more than FLEE_EXTRA past its home radius.

	Ground height comes from a ray every GROUND_CHECK_SECONDS per
	chicken (chickens and characters excluded), smoothed. The parts are
	anchored, not collidable, queryable or touchable, and move in one
	BulkMoveTo a frame. A chicken farther than SLEEP_DISTANCE from the
	camera is not updated.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

--[ Constants ]--

local FOLDER_NAME = "LobbyChickens"
local TEMPLATE_NAME = "Chicken0"
-- How long to wait for the template (and the map) to stream in.
local TEMPLATE_WAIT_SECONDS = 60
local MAP_WAIT_SECONDS = 30

export type Spot = {
	-- The home point (x, z) and roughly its ground height (y).
	center: Vector3,
	-- How far from home they wander (studs).
	radius: number,
	-- A fresh count in least..most every session.
	least: number,
	most: number,
}

-- The homes (2026-12-20). Ground height is found by a ray, so
-- `center.Y` only has to be near it.
local SPOTS: { Spot } = {
	-- Moved the same day, away from the stalls and NPCs where players
	-- crowd, to the quieter edges of town (found as open, flat ground
	-- at least 18 studs from any NPC or spawn point), plus a pair by the
	-- fountain.
	-- Beside the fountain (later the same day: 2-3, was 1-2).
	{ center = Vector3.new(510, 26, -124), radius = 6, least = 2, most = 3 },
	-- By Hans's tables, on the open side away from the stalls.
	{ center = Vector3.new(614, 26, -158), radius = 5, least = 2, most = 3 },
	-- South of the tables.
	{ center = Vector3.new(610, 26, -192), radius = 7, least = 1, most = 2 },
	-- The lane north of the tables.
	{ center = Vector3.new(624, 26, -130), radius = 6, least = 1, most = 2 },
	-- The north-east lawn.
	{ center = Vector3.new(684, 26, -40), radius = 9, least = 2, most = 3 },
	-- The east edge.
	{ center = Vector3.new(706, 26, -80), radius = 7, least = 1, most = 2 },
	-- The west lawn past Alina.
	{ center = Vector3.new(406, 29.8, -77), radius = 7, least = 1, most = 2 },
	-- The south bank below Dage.
	{ center = Vector3.new(470, 26, -162), radius = 8, least = 2, most = 3 },
	-- The far south-east corner.
	{ center = Vector3.new(703, 26, -262), radius = 7, least = 1, most = 2 },
	-- Tomix and Jaania's bench, the town's north-west corner (2026-12-21).
	{ center = Vector3.new(386, 30.1, -120), radius = 5, least = 1, most = 2 },
	-- More round the fountain, the middle of town (2026-12-21).
	{ center = Vector3.new(540, 26, -95), radius = 6, least = 2, most = 3 },
	{ center = Vector3.new(546, 26, -140), radius = 6, least = 1, most = 2 },
	{ center = Vector3.new(502, 26, -98), radius = 5, least = 1, most = 2 },
	-- The statue's plaza on the east side, by the realm portal, and the
	-- open ground beside it (2026-12-21).
	{ center = Vector3.new(645, 31, -84), radius = 6, least = 2, most = 3 },
	{ center = Vector3.new(691, 26, -62), radius = 6, least = 1, most = 2 },
}
-- The most chickens in town.
local MAX_CHICKENS = 32
-- The pivot's height over the ground when the template's ground cannot
-- be found (the template's pivot is ~0.98 over its ground).
local DEFAULT_PIVOT_LIFT = 0.98

-- Moving (studs a second, radians a second).
local WALK_SPEED = 2.2
local FLEE_SPEED = 8.5
local TURN_RATE = 5
local FLEE_TURN_RATE = 10
-- Speed eases to its target at this rate (1/s).
local ACCELERATION = 8

-- Behaviour: the chance the next spell is a walk or a pecking bout (the
-- rest are idle), and how long each lasts (seconds).
local WALK_CHANCE = 0.4
local PECK_CHANCE = 0.35
local WALK_TIMEOUT = 6
local PECK_MIN = 2
local PECK_MAX = 5
local IDLE_MIN = 1.5
local IDLE_MAX = 4

-- Fleeing: the player's distance that starts it (studs, and the most
-- height difference), its length after the player last came close
-- (seconds), the most it turns off straight away (radians), and how far
-- past its home radius it may go (studs).
local FLEE_RADIUS = 7
local FLEE_HEIGHT = 6
local FLEE_MIN = 1
local FLEE_MAX = 2
local FLEE_JITTER = 0.6
local FLEE_EXTRA = 4
-- After a flee, it calms down for this long (seconds).
local CALM_MIN = 1
local CALM_MAX = 2

-- Head jerks: how long a pose is held (seconds), its most turn, cock and
-- nod (radians), and how fast the head snaps to it (1/s).
local JERK_HOLD_MIN = 0.25
local JERK_HOLD_MAX = 1.2
local JERK_YAW = 0.75
local JERK_ROLL = 0.35
local JERK_PITCH = 0.2
local HEAD_SNAP = 24

-- Pecking: the body's forward tip and the head's stoop at full lean
-- (radians), the length of one peck (seconds), its extra dip (radians)
-- and drop (studs), pecks a burst, and the pause between bursts.
local PECK_BODY_PITCH = 0.35
local PECK_HEAD_PITCH = 0.55
local PECK_TIME = 0.2
local PECK_DIP = 0.45
local PECK_DROP = 0.22
local PECK_BURST_MIN = 2
local PECK_BURST_MAX = 3
local PECK_PAUSE_MIN = 0.4
local PECK_PAUSE_MAX = 1.1
-- How fast the lean eases in and out (1/s).
local LEAN_RATE = 7

-- Walking: studs a step cycle covers (walking, fleeing), the body's bob
-- (studs) and waddle roll (radians), and the step's reach and lift
-- (studs, at the foot; a thigh moves half as far).
local STRIDE_WALK = 0.55
local STRIDE_FLEE = 1.5
local BOB = 0.05
local WADDLE = 0.09
local STEP_REACH = 0.14
local STEP_LIFT = 0.08

-- Fleeing: the hop (studs), the body's forward lean (radians), the wing
-- flap rate (beats a second) and its widest angle (radians), and how
-- fast flapping eases in and out (1/s).
local HOP = 0.28
local FLEE_LEAN = 0.18
local FLAP_HZ = 9
local FLAP_ANGLE = 1.2
local FLAP_EASE = 6

-- Ground: rays a chicken (seconds apart), how high over the current
-- ground they start and how far they reach (studs), the most a step may
-- climb or drop (studs), and the height's smoothing rate (1/s).
local GROUND_CHECK_SECONDS = 0.2
local GROUND_RAY_UP = 3
local GROUND_RAY_LENGTH = 10
local GROUND_MAX_STEP = 1.2
local GROUND_SMOOTH = 10

-- Chickens farther than this from the camera are not updated.
local SLEEP_DISTANCE = 150

--[ Types ]--

type Kind = "body" | "head" | "wingLeft" | "wingRight" | "legLeft" | "legRight"

type RigPart = {
	part: BasePart,
	-- From the pivot.
	offset: CFrame,
	kind: Kind,
	-- Wings: the hinge (its top-inner edge) in pivot space, and that
	-- inverted. Unused for the rest.
	hinge: CFrame,
	hingeInverse: CFrame,
	-- Legs: 1 for a foot, 0.5 for a thigh.
	reach: number,
}

type State = "idle" | "walk" | "peck" | "flee"

type Chicken = {
	rig: { RigPart },
	neck: CFrame,
	neckInverse: CFrame,
	hip: CFrame,
	hipInverse: CFrame,
	home: Vector3,
	radius: number,
	x: number,
	z: number,
	ground: number,
	groundTarget: number,
	nextGroundAt: number,
	yaw: number,
	speed: number,
	stepPhase: number,
	state: State,
	stateUntil: number,
	target: Vector3,
	fleeJitter: number,
	flap: number,
	-- The head's pose now and its target (pitch, yaw, roll), and when it
	-- next jerks.
	headPitch: number,
	headYaw: number,
	headRoll: number,
	headPitchTarget: number,
	headYawTarget: number,
	headRollTarget: number,
	nextJerkAt: number,
	-- Pecking: the lean (0..1), the burst's start and peck count, and
	-- when the next burst starts.
	lean: number,
	burstStart: number,
	burstPecks: number,
	nextBurstAt: number,
	phase: number,
}

--[ Controller ]--

local LobbyChickenController = {
	Name = "LobbyChickenController",
}

local rng = Random.new()
local folder: Folder? = nil
local chickens: { Chicken } = {}
local pivotLift = DEFAULT_PIVOT_LIFT
local playerRoot: BasePart? = nil
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
local BASEPLATES_NAME = "PlayerBaseplates"

--[ Helpers ]--

-- The map's invisible boundary walls (Map...maphitbox), skipped by rays
-- (2026-12-20: one stands over the lake shore and blocked them). Looked
-- up once, and again at most every MAP_WALLS_RETRY seconds if missing.
local MAP_WALLS_NAME = "maphitbox"
local MAP_WALLS_RETRY = 10
local mapWalls: Instance? = nil
local mapWallsSearched = -math.huge
local function findMapWalls(): Instance?
	if mapWalls and mapWalls.Parent then
		return mapWalls
	end
	if os.clock() - mapWallsSearched < MAP_WALLS_RETRY then
		return nil
	end
	mapWallsSearched = os.clock()
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local map = if ignore then ignore:FindFirstChild("Map") else nil
	mapWalls = if map then map:FindFirstChild(MAP_WALLS_NAME, true) else nil
	return mapWalls
end

-- Rays skip the chickens and every character.
local function refreshFilter(extra: Instance?)
	local list: { Instance } = {}
	if folder then
		table.insert(list, folder)
	end
	if extra then
		table.insert(list, extra)
	end
	for _, player in Players:GetPlayers() do
		if player.Character then
			table.insert(list, player.Character)
		end
	end
	local walls = findMapWalls()
	if walls then
		table.insert(list, walls)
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

-- The ground's height under (x, z), searched `length` studs down from
-- `fromY`.
local function groundAt(x: number, z: number, fromY: number, length: number): number?
	local result = workspace:Raycast(Vector3.new(x, fromY, z), Vector3.new(0, -length, 0), rayParams)
	return if result then result.Position.Y else nil
end

-- Places a chicken never goes, (x, z) and radius (2026-12-21: the plaza
-- fountain, 13.75 across its rim from the middle, so they do not climb
-- into it).
local KEEP_OUT: { { x: number, z: number, radius: number } } = {
	{ x = 524, z = -115, radius = 15 },
}

-- (x, z) pushed out to the edge of any KEEP_OUT circle it is in.
local function keepOut(x: number, z: number): (number, number)
	for _, zone in KEEP_OUT do
		local dx, dz = x - zone.x, z - zone.z
		local distance = math.sqrt(dx * dx + dz * dz)
		if distance < zone.radius then
			if distance < 0.01 then
				dx, dz, distance = 1, 0, 1
			end
			x = zone.x + dx / distance * zone.radius
			z = zone.z + dz / distance * zone.radius
		end
	end
	return x, z
end

local function wrapAngle(angle: number): number
	return math.atan2(math.sin(angle), math.cos(angle))
end

-- A part's names up to the model, lower case, so a part inside a
-- "Neck/Head" group is sorted with the head.
local function pathOf(part: BasePart, model: Instance): string
	local names = {}
	local node: Instance? = part
	while node and node ~= model do
		table.insert(names, string.lower(node.Name))
		node = node.Parent
	end
	return table.concat(names, "/")
end

local function has(text: string, word: string): boolean
	return string.find(text, word, 1, true) ~= nil
end

local function classify(path: string, offset: CFrame): (Kind, number)
	local left = if has(path, "left") then true elseif has(path, "right") then false else offset.X < 0
	if has(path, "wing") then
		return if left then "wingLeft" else "wingRight", 0
	elseif has(path, "thigh") or has(path, "foot") or has(path, "leg") then
		return if left then "legLeft" else "legRight", if has(path, "foot") then 1 else 0.5
	end
	for _, word in { "neck", "head", "crown", "comb", "beak", "chin", "wattle", "eye" } do
		if has(path, word) then
			return "head", 0
		end
	end
	return "body", 0
end

-- Clones the template and records its parts. Its neck hinge sits under
-- the head, its hip hinge between the thighs.
local function buildRig(template: Model, parent: Instance): (Model, { RigPart }, Vector3, Vector3)
	local model = template:Clone()
	local pivot = model:GetPivot()
	local rig: { RigPart } = {}
	local headSum, headCount = Vector3.zero, 0
	local neckPosition: Vector3? = nil
	local hipSum, hipCount = Vector3.zero, 0
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.Anchored = true
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
			local offset = pivot:ToObjectSpace(descendant.CFrame)
			local path = pathOf(descendant, model)
			local kind: Kind, reach: number = classify(path, offset)
			local hinge = CFrame.identity
			if kind == "wingLeft" or kind == "wingRight" then
				-- The top-inner edge (toward the body's middle).
				local inward = if offset.X < 0 then 1 else -1
				hinge =
					CFrame.new(offset.X + inward * descendant.Size.X / 2, offset.Y + descendant.Size.Y / 2, offset.Z)
			elseif kind == "head" then
				headSum += offset.Position
				headCount += 1
				local own = string.lower(descendant.Name)
				if has(own, "neck") or has(own, "head") then
					neckPosition = offset.Position
				end
			elseif kind == "legLeft" or kind == "legRight" then
				if reach < 1 then
					hipSum += offset.Position
					hipCount += 1
				end
			end
			table.insert(rig, {
				part = descendant,
				offset = offset,
				kind = kind :: Kind,
				hinge = hinge,
				hingeInverse = hinge:Inverse(),
				reach = reach,
			})
		end
	end
	local head = neckPosition or (if headCount > 0 then headSum / headCount else Vector3.new(0, 0.67, -0.4))
	local neck = Vector3.new(0, head.Y - 0.3, head.Z + 0.12)
	local hip = if hipCount > 0 then hipSum / hipCount else Vector3.new(0, -0.5, 0.1)
	model.Parent = parent
	return model, rig, neck, Vector3.new(0, hip.Y, hip.Z)
end

-- A random point on the ground inside `spot`.
local function startPoint(spot: Spot): Vector3
	for _ = 1, 6 do
		local angle = rng:NextNumber(0, 2 * math.pi)
		local distance = spot.radius * 0.8 * math.sqrt(rng:NextNumber())
		local x, z = keepOut(spot.center.X + math.cos(angle) * distance, spot.center.Z + math.sin(angle) * distance)
		local y = groundAt(x, z, spot.center.Y + 4, 20)
		if y and math.abs(y - spot.center.Y) < 5 then
			return Vector3.new(x, y, z)
		end
	end
	local y = groundAt(spot.center.X, spot.center.Z, spot.center.Y + 4, 20) or spot.center.Y
	return Vector3.new(spot.center.X, y, spot.center.Z)
end

local function newChicken(template: Model, spot: Spot, parent: Instance): Chicken
	local _, rig, neck, hip = buildRig(template, parent)
	local start = startPoint(spot)
	local now = os.clock()
	local neckCFrame = CFrame.new(neck)
	local hipCFrame = CFrame.new(hip)
	return {
		rig = rig,
		neck = neckCFrame,
		neckInverse = neckCFrame:Inverse(),
		hip = hipCFrame,
		hipInverse = hipCFrame:Inverse(),
		home = Vector3.new(spot.center.X, start.Y, spot.center.Z),
		radius = spot.radius,
		x = start.X,
		z = start.Z,
		ground = start.Y,
		groundTarget = start.Y,
		nextGroundAt = now + rng:NextNumber(0, GROUND_CHECK_SECONDS),
		yaw = rng:NextNumber(0, 2 * math.pi),
		speed = 0,
		stepPhase = 0,
		state = "idle",
		stateUntil = now + rng:NextNumber(0.2, IDLE_MAX),
		target = start,
		fleeJitter = 0,
		flap = 0,
		headPitch = 0,
		headYaw = 0,
		headRoll = 0,
		headPitchTarget = 0,
		headYawTarget = 0,
		headRollTarget = 0,
		nextJerkAt = now,
		lean = 0,
		burstStart = 0,
		burstPecks = 0,
		nextBurstAt = 0,
		phase = rng:NextNumber(0, 100),
	}
end

-- Picks the next calm spell: a walk, a pecking bout or an idle.
local function nextSpell(chicken: Chicken, now: number)
	local roll = rng:NextNumber()
	if roll < WALK_CHANCE then
		local angle = rng:NextNumber(0, 2 * math.pi)
		local distance = chicken.radius * math.sqrt(rng:NextNumber())
		local x, z = keepOut(chicken.home.X + math.cos(angle) * distance, chicken.home.Z + math.sin(angle) * distance)
		chicken.target = Vector3.new(x, 0, z)
		chicken.state = "walk"
		chicken.stateUntil = now + WALK_TIMEOUT
	elseif roll < WALK_CHANCE + PECK_CHANCE then
		chicken.state = "peck"
		chicken.stateUntil = now + rng:NextNumber(PECK_MIN, PECK_MAX)
		chicken.burstPecks = 0
		chicken.nextBurstAt = now + rng:NextNumber(0.2, 0.5)
	else
		chicken.state = "idle"
		chicken.stateUntil = now + rng:NextNumber(IDLE_MIN, IDLE_MAX)
	end
end

-- Moves `chicken` along for this frame: its state, heading, speed,
-- ground and head.
local function think(chicken: Chicken, now: number, deltaTime: number, threat: Vector3?)
	-- Fleeing starts (or goes on) while the player is close.
	if threat then
		local away = Vector3.new(chicken.x - threat.X, 0, chicken.z - threat.Z)
		if away.Magnitude < FLEE_RADIUS and math.abs(threat.Y - chicken.ground) < FLEE_HEIGHT then
			if chicken.state ~= "flee" then
				chicken.state = "flee"
				chicken.fleeJitter = rng:NextNumber(-FLEE_JITTER, FLEE_JITTER)
				chicken.stateUntil = now + rng:NextNumber(FLEE_MIN, FLEE_MAX)
			else
				chicken.stateUntil = math.max(chicken.stateUntil, now + FLEE_MIN)
			end
		end
	end
	if now >= chicken.stateUntil then
		if chicken.state == "flee" then
			chicken.state = "idle"
			chicken.stateUntil = now + rng:NextNumber(CALM_MIN, CALM_MAX)
		else
			nextSpell(chicken, now)
		end
	end

	local wantedSpeed = 0
	local wantedYaw = chicken.yaw
	local turnRate = TURN_RATE
	local position = Vector3.new(chicken.x, 0, chicken.z)
	local fromHome = position - Vector3.new(chicken.home.X, 0, chicken.home.Z)
	if chicken.state == "walk" then
		local toTarget = chicken.target - position
		if toTarget.Magnitude < 0.4 then
			chicken.state = "idle"
			chicken.stateUntil = now + rng:NextNumber(IDLE_MIN, IDLE_MAX)
		else
			wantedSpeed = WALK_SPEED
			wantedYaw = math.atan2(-toTarget.X, -toTarget.Z)
		end
	elseif chicken.state == "flee" then
		local direction = Vector3.new(-math.sin(chicken.yaw), 0, -math.cos(chicken.yaw))
		if threat then
			local away = Vector3.new(chicken.x - threat.X, 0, chicken.z - threat.Z)
			if away.Magnitude > 0.05 then
				direction = CFrame.Angles(0, chicken.fleeJitter, 0):VectorToWorldSpace(away.Unit)
			end
		end
		-- Steer back home as it nears the edge of its leash.
		local beyond = fromHome.Magnitude - chicken.radius
		if beyond > 0 and fromHome.Magnitude > 0.05 then
			local weight = math.clamp(beyond / FLEE_EXTRA, 0, 1)
			local blended = direction * (1 - weight) - fromHome.Unit * weight * 1.5
			if blended.Magnitude > 0.05 then
				direction = blended.Unit
			end
		end
		wantedSpeed = FLEE_SPEED
		wantedYaw = math.atan2(-direction.X, -direction.Z)
		turnRate = FLEE_TURN_RATE
	end

	-- Turn smoothly, then move along the facing (slower mid-turn).
	local turn = wrapAngle(wantedYaw - chicken.yaw)
	chicken.yaw += math.clamp(turn, -turnRate * deltaTime, turnRate * deltaTime)
	wantedSpeed *= math.max(0.2, math.cos(turn))
	chicken.speed += (wantedSpeed - chicken.speed) * math.min(1, deltaTime * ACCELERATION)
	if chicken.speed > 0.01 then
		chicken.x -= math.sin(chicken.yaw) * chicken.speed * deltaTime
		chicken.z -= math.cos(chicken.yaw) * chicken.speed * deltaTime
		-- Never past the leash.
		local offset = Vector3.new(chicken.x - chicken.home.X, 0, chicken.z - chicken.home.Z)
		local leash = chicken.radius + FLEE_EXTRA
		if offset.Magnitude > leash then
			offset = offset.Unit * leash
			chicken.x = chicken.home.X + offset.X
			chicken.z = chicken.home.Z + offset.Z
		end
		chicken.x, chicken.z = keepOut(chicken.x, chicken.z)
		local stride = if chicken.state == "flee" then STRIDE_FLEE else STRIDE_WALK
		chicken.stepPhase += chicken.speed * deltaTime / stride * 2 * math.pi
	end

	-- Ground, now and then.
	if now >= chicken.nextGroundAt then
		chicken.nextGroundAt = now + GROUND_CHECK_SECONDS
		local y = groundAt(chicken.x, chicken.z, chicken.ground + GROUND_RAY_UP, GROUND_RAY_LENGTH)
		if y and math.abs(y - chicken.ground) <= GROUND_MAX_STEP then
			chicken.groundTarget = y
		end
	end
	chicken.ground += (chicken.groundTarget - chicken.ground) * math.min(1, deltaTime * GROUND_SMOOTH)

	-- The head: jerks when calm, still when pecking or fleeing.
	if chicken.state == "idle" or chicken.state == "walk" then
		if now >= chicken.nextJerkAt then
			chicken.nextJerkAt = now + rng:NextNumber(JERK_HOLD_MIN, JERK_HOLD_MAX)
			chicken.headYawTarget = rng:NextNumber(-JERK_YAW, JERK_YAW)
			chicken.headRollTarget = rng:NextNumber(-JERK_ROLL, JERK_ROLL)
			chicken.headPitchTarget = rng:NextNumber(-JERK_PITCH, JERK_PITCH)
		end
	else
		chicken.headYawTarget = 0
		chicken.headRollTarget = 0
		chicken.headPitchTarget = 0
	end
	local snap = math.min(1, deltaTime * HEAD_SNAP)
	chicken.headYaw += (chicken.headYawTarget - chicken.headYaw) * snap
	chicken.headRoll += (chicken.headRollTarget - chicken.headRoll) * snap
	chicken.headPitch += (chicken.headPitchTarget - chicken.headPitch) * snap

	local leanTarget = if chicken.state == "peck" then 1 else 0
	chicken.lean += (leanTarget - chicken.lean) * math.min(1, deltaTime * LEAN_RATE)
	local flapTarget = if chicken.state == "flee" then 1 else 0
	chicken.flap += (flapTarget - chicken.flap) * math.min(1, deltaTime * FLAP_EASE)
end

-- The dip of the current peck (0..1), starting bursts as they fall due.
local function peckDip(chicken: Chicken, now: number): number
	if chicken.state ~= "peck" then
		chicken.burstPecks = 0
		return 0
	end
	if chicken.burstPecks == 0 then
		if now >= chicken.nextBurstAt and chicken.lean > 0.6 then
			chicken.burstPecks = rng:NextInteger(PECK_BURST_MIN, PECK_BURST_MAX)
			chicken.burstStart = now
		end
		return 0
	end
	local elapsed = now - chicken.burstStart
	if elapsed >= chicken.burstPecks * PECK_TIME then
		chicken.burstPecks = 0
		chicken.nextBurstAt = now + rng:NextNumber(PECK_PAUSE_MIN, PECK_PAUSE_MAX)
		return 0
	end
	local u = (elapsed % PECK_TIME) / PECK_TIME
	return math.sin(math.pi * u)
end

-- Where `chicken`'s parts go this frame (appended to `parts` / `frames`).
local function pose(chicken: Chicken, now: number, parts: { BasePart }, frames: { CFrame })
	local move = math.clamp(chicken.speed / WALK_SPEED, 0, 1)
	local phase = chicken.stepPhase
	local bob = math.abs(math.sin(phase)) * BOB * move
	local hop = math.abs(math.sin(phase)) * HOP * chicken.flap
	local roll = math.sin(phase) * WADDLE * move * (1 - chicken.flap)
	local pitch = chicken.lean * PECK_BODY_PITCH + chicken.flap * FLEE_LEAN
	local dip = peckDip(chicken, now)

	local root = CFrame.new(chicken.x, chicken.ground + pivotLift + bob + hop, chicken.z)
		* CFrame.Angles(0, chicken.yaw, 0)
	-- The upper body tips forward (negative X turn) round the hips.
	local upper = root * chicken.hip * CFrame.Angles(-pitch, 0, roll) * chicken.hipInverse
	local drop = dip * PECK_DROP
	local head = upper
		* CFrame.new(0, -drop, -drop * 0.5)
		* chicken.neck
		* CFrame.Angles(
			-(chicken.headPitch + chicken.lean * PECK_HEAD_PITCH + dip * PECK_DIP),
			chicken.headYaw,
			chicken.headRoll
		)
		* chicken.neckInverse
	local flap = (0.5 + 0.5 * math.sin(now * FLAP_HZ * 2 * math.pi + chicken.phase)) * FLAP_ANGLE * chicken.flap
	local stepLeft = math.sin(phase)
	local liftLeft = math.max(0, math.cos(phase))
	local liftRight = math.max(0, -math.cos(phase))

	for _, rigPart in chicken.rig do
		local kind = rigPart.kind
		local frame: CFrame
		if kind == "body" then
			frame = upper * rigPart.offset
		elseif kind == "head" then
			frame = head * rigPart.offset
		elseif kind == "wingLeft" then
			-- The bottom swings out (to -X) round the top-inner edge.
			frame = upper * rigPart.hinge * CFrame.Angles(0, 0, -flap) * rigPart.hingeInverse * rigPart.offset
		elseif kind == "wingRight" then
			frame = upper * rigPart.hinge * CFrame.Angles(0, 0, flap) * rigPart.hingeInverse * rigPart.offset
		else
			-- Legs step (forward is -Z) and lift, without the body's tip.
			local left = kind == "legLeft"
			local step = (if left then stepLeft else -stepLeft) * STEP_REACH * move * rigPart.reach
			local lift = (if left then liftLeft else liftRight) * STEP_LIFT * move * rigPart.reach
			frame = root * CFrame.new(0, lift, -step) * rigPart.offset
		end
		table.insert(parts, rigPart.part)
		table.insert(frames, frame)
	end
end

local function watchRoot(character: Model)
	playerRoot = nil
	task.spawn(function()
		local root = character:WaitForChild("HumanoidRootPart", 10)
		if root and root:IsA("BasePart") and character.Parent then
			playerRoot = root
		end
	end)
end

--[ Lifecycle ]--

function LobbyChickenController.Start(_self: typeof(LobbyChickenController))
	local localPlayer = Players.LocalPlayer
	if localPlayer.Character then
		watchRoot(localPlayer.Character)
	end
	localPlayer.CharacterAdded:Connect(watchRoot)

	task.spawn(function()
		local found = workspace:WaitForChild(TEMPLATE_NAME, TEMPLATE_WAIT_SECONDS)
		if not (found and found:IsA("Model")) then
			return
		end
		local template: Model = found
		-- Let the map (and the whole template) stream in before finding
		-- ground.
		template:WaitForChild("Primary", 10)
		local ignore = workspace:WaitForChild("IgnoreInstances", MAP_WAIT_SECONDS)
		if ignore then
			ignore:WaitForChild("Map", MAP_WAIT_SECONDS)
		end
		task.wait(2)
		if not template.Parent then
			return
		end

		local holder = Instance.new("Folder")
		holder.Name = FOLDER_NAME
		holder.Parent = workspace
		folder = holder

		-- The pivot's height over the template's feet (2026-12-21: was over
		-- the ground under the template, but the template stands ~0.7
		-- studs above its floor, so every chicken floated by that much).
		refreshFilter(template)
		local pivot = template:GetPivot()
		local lowest = math.huge
		for _, part in template:GetDescendants() do
			if part:IsA("BasePart") then
				-- The part's lowest point (its box's lowest corner).
				local size = part.Size / 2
				local cf = part.CFrame
				local extent = math.abs(cf.RightVector.Y) * size.X
					+ math.abs(cf.UpVector.Y) * size.Y
					+ math.abs(cf.LookVector.Y) * size.Z
				lowest = math.min(lowest, cf.Position.Y - extent)
			end
		end
		if lowest < math.huge and pivot.Y - lowest > 0.3 and pivot.Y - lowest < 3 then
			pivotLift = pivot.Y - lowest
		end

		template.Archivable = true
		for _, spot in SPOTS do
			for _ = 1, rng:NextInteger(spot.least, spot.most) do
				if #chickens >= MAX_CHICKENS then
					break
				end
				table.insert(chickens, newChicken(template, spot, holder))
			end
		end
		-- The original goes on this client, and again if it streams back.
		template:Destroy()
		workspace.ChildAdded:Connect(function(child)
			if child.Name == TEMPLATE_NAME and child:IsA("Model") then
				child:Destroy()
			elseif child.Name == BASEPLATES_NAME then
				-- The player baseplates folder appears once a player joins
				-- (2026-12-21).
				refreshFilter()
			end
		end)
		refreshFilter()
		for _, player in Players:GetPlayers() do
			player.CharacterAdded:Connect(function()
				refreshFilter()
			end)
		end
		Players.PlayerAdded:Connect(function(player)
			player.CharacterAdded:Connect(function()
				refreshFilter()
			end)
		end)

		local parts: { BasePart } = {}
		local frames: { CFrame } = {}
		-- Place every chicken at its start once, so one that starts asleep
		-- (far from the camera) waits at its home, not at the template's
		-- spot the clones were made at.
		local startedAt = os.clock()
		for _, chicken in chickens do
			pose(chicken, startedAt, parts, frames)
		end
		if #parts > 0 then
			workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
		end
		RunService.RenderStepped:Connect(function(deltaTime: number)
			local camera = workspace.CurrentCamera
			if not camera then
				return
			end
			local eye = camera.CFrame.Position
			local now = os.clock()
			local dt = math.min(deltaTime, 0.1)
			local root = playerRoot
			local threat = if root and root.Parent then root.Position else nil
			table.clear(parts)
			table.clear(frames)
			for _, chicken in chickens do
				local here = Vector3.new(chicken.x, chicken.ground, chicken.z)
				if (here - eye).Magnitude <= SLEEP_DISTANCE then
					think(chicken, now, dt, threat)
					pose(chicken, now, parts, frames)
				end
			end
			if #parts > 0 then
				workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
			end
		end)
	end)
end

return LobbyChickenController
