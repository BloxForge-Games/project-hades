--!strict
--[[
	Module: LobbyDogController.lua
	Description:
	Xan the Sorcerer's Pomeranians (2026-12-21), on this client only: one
	of each model in DOGS (ReplicatedStorage.LobbyDogModels: the group's
	own, made with Tripo and rigged in Blender; the orange one and a
	black-and-tan one). Each is one skinned MeshPart facing -X with bones
	Root > Body > Neck > Head > Jaw, EarL and EarR; Body > Tail1 > Tail2;
	and two a leg, FLUpper > FLLower and so on. The head is weighted as
	one rigid piece, so a nod turns the whole face and never squashes it;
	the nod is the Head bone's. The ruff between head and body is the
	Neck's (2026-12-22, mesh asset 95693651991386, whose snout no longer
	stretches the eyes: the ruff had no weights and
	a turn stretched one thin band), and a side-to-side turn is split
	between the two (NECK_TURN_SHARE), as is a nod (NECK_NOD_SHARE), so it
	spreads across the ruff.

	Its legs step (a trot of diagonal pairs, a gallop of front and back
	pairs), its tail wags (lazily when calm, fast when excited), its ears
	perk up when it notices someone, fold back on a run and flick now and
	then, its jaw opens with each bark and pants when it is excited, and
	its head looks about, tilts, sniffs and tosses with each bark; the
	body bobs and rocks with the gait. Every value follows its target on
	a spring (the springs, below), so nothing starts or stops with a jerk.
	The dogs keep a little apart.

	Behaviour, within its radius of its home (DOGS: the black-and-tan
	one round Xan, the orange one round the plaza fountain):
	  * walk: to a random point it can see in a straight line, turning
	    smoothly; a trotting bob and a little waddle.
	  * sniff: nose down, quick little sniffs, creeping along.
	  * idle: breathing, looking about, now and then a curious tilt.
	  * sit: rear down, front legs straight, looking about.
	  * shake: a quick whole-body shake (after a sniff, sometimes).
	  * zoom: zoomies, a few fast laps round a small circle.
	  * bark: a few barks now and then (a hop and a toss of the head).
	    BARK_SOUND is one bark (2026-12-23, the user's sound); a bout
	    plays it 2 to 4 times in an uneven rhythm, quick pairs and short
	    pauses, each bark a little higher or lower (BARK_SPEED_*) and
	    louder or softer. The bark plays IN the dog (2026-12-23, the
	    user's call), so it comes from where the dog is on screen. Roblox
	    hears 3D sound at the camera, 66 studs off, so its own roll-off
	    would measure from there: the engine's is pushed out of reach
	    (ENGINE_NEAR) and each bark's level is set from the dog's distance
	    to the PLAYER instead, Linear: full within BARK_NEAR, silent past
	    BARK_FAR.
	  * When the local player comes within NOTICE_DISTANCE it runs to
	    them (a bounding gallop), barks, sometimes drops into a play bow,
	    then watches them excitedly (wiggling, panting) while they stay;
	    then NOTICE_COOLDOWN before it runs again.

	It never walks into things: three whiskers (ahead and either side) at
	chest height feel LOOK_AHEAD past its nose every WHISKER_GAP s, and
	it only steps where the ground is within STEP_HEIGHT of where it
	stands (no climbing walls, steps or NPCs). Rays respect CanCollide,
	so grass and flowers do not stop it. If it barely moves for
	STUCK_SECONDS while trying to, it gives up and picks something else.
	On terrain its paws are lifted TERRAIN_LIFT (terrain is drawn above
	where rays meet it), and its body pitches with the slope under its
	feet. An idle dog watches a player passing close. It blinks now and
	then, the lids coming down and up (BLINK_FRAMES). Nothing moves while the camera is farther than
	SLEEP_DISTANCE.
]]

--[ Roblox Services ]--

local ContentProvider = game:GetService("ContentProvider")
local SoundService = game:GetService("SoundService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Constants ]--

local MODELS_NAME = "LobbyDogModels"
local FOLDER_NAME = "LobbyDog"

-- The dogs (2026-12-21): model; home (on the ground) and how far from it
-- it roams; start and heading; bark pitch. The black-and-tan one keeps
-- to Xan the Sorcerer; the orange one roams the plaza round the fountain
-- (it cannot step up the basin's rim, STEP_HEIGHT).
type DogSpec = {
	model: string,
	home: Vector3,
	radius: number,
	start: Vector3,
	heading: number,
	barkPitch: number,
	-- Its texture's tint (SurfaceAppearance.Color); nil = as painted.
	tint: Color3?,
}
local DOGS: { DogSpec } = {
	{
		model = "PomeranianBlackTan",
		home = Vector3.new(606.4, 26, -182),
		radius = 20,
		start = Vector3.new(602.03, 26, -180.74),
		heading = 0,
		barkPitch = 0.95,
	},
	{
		model = "Pomeranian",
		home = Vector3.new(524, 26, -115),
		radius = 26,
		start = Vector3.new(538, 26, -96),
		heading = 2.4,
		barkPitch = 1.04,
		-- 2026-12-28: the 16:30 sun put its pale coat over the bloom
		-- threshold. A grey tint darkens without shifting the colours.
		tint = Color3.new(0.8, 0.8, 0.8),
	},
}
-- Two dogs closer than this (studs) are nudged apart.
local DOG_SPACE = 2.4

-- Body: half its length and width (studs), for lifting it clear of the
-- ground when it pitches or rolls (its pivot's height over its feet is
-- half its height, read from the model). The mesh faces -X; FIX turns
-- it to face -Z. 2026-12-22: the longer snout (mesh 108922353552875,
-- 2.65 long, was 2.5) made it 1.325.
local HALF_LENGTH = 1.325
local HALF_WIDTH = 0.79
local FIX = CFrame.Angles(0, -math.pi / 2, 0)

-- Bones' turn axes in the mesh's space (it faces -X, up +Y, side +Z): a
-- leg swings forward about -Z, a knee folds back about +Z, the neck and
-- head nod down about +Z, look about +Y and tilt about X; the tail wags
-- about +Y.
local SWING_AXIS = Vector3.new(0, 0, -1)
local FOLD_AXIS = Vector3.new(0, 0, 1)
local NOD_AXIS = Vector3.new(0, 0, 1)
local TURN_AXIS = Vector3.new(0, 1, 0)
local TILT_AXIS = Vector3.new(1, 0, 0)
-- An ear tips back (toward the tail) about -Z and flops out about X (the
-- left ear, on +Z; the right one the other way).
local EAR_BACK_AXIS = Vector3.new(0, 0, -1)
local EAR_OUT_AXIS = Vector3.new(1, 0, 0)

-- Ears (radians): perked (forward), back on a run, a flick's size, how
-- long it lasts and how often (s between, each ear).
local EAR_PERK = -0.15
local EAR_RUN_BACK = 0.55
local EAR_FLICK = 0.28
local EAR_FLICK_SECONDS = 0.45
local EAR_FLICK_GAP_MIN = 3
local EAR_FLICK_GAP_MAX = 8
-- Jaw (radians): open on a bark; panting (Hz, size, rest open).
local JAW_BARK = 0.38
-- The jaw opens round the back of the mouth, not the Jaw bone's own
-- origin (mid-muzzle, where the rig put it): JAW_HINGE in the mesh's
-- space (2026-12-21; round the bone, the back of the jaw rose into the
-- face and flattened it). 2026-12-22: the longer snout moved the
-- mesh's centre 0.075 toward the nose, so the same spot is now -0.545.
local JAW_HINGE = Vector3.new(-0.545, 0.06, 0)
local PANT_HZ = 2.6
local PANT = 0.07
local PANT_OPEN = 0.1
-- Sitting: the body tips nose-up round its front feet (radians), the hind
-- legs fold (thigh forward, hock back), the front legs lean to stay
-- upright.
local SIT_PITCH = 0.34
local SIT_THIGH = 0.9
local SIT_HOCK = 1.3
local SIT_PIVOT = 0.95
-- Play bow: nose down round the hind feet, front legs reaching forward.
local BOW_PITCH = -0.26
local BOW_REACH = 0.7
local BOW_SECONDS = 1.3
local BOW_CHANCE = 0.6
-- Shake: seconds, rate (Hz) and roll (radians) of the shake.
local SHAKE_SECONDS = 1.1
local SHAKE_HZ = 6
local SHAKE_ROLL = 0.22
local SHAKE_CHANCE = 0.45
-- Zoomies: lap radius (studs), seconds, speed against a run.
local ZOOM_RADIUS = 3.2
local ZOOM_SECONDS = 4.5
local ZOOM_SPEED = 0.8

-- Legs: the swing (radians) and knee fold walking and galloping.
-- 2026-12-22: about 30% less (was 0.42 / 0.55 / 0.7 / 0.85): a full
-- gallop stretched the belly and thighs into flat triangles. The strides
-- shrink to match, so the paws still plant.
local WALK_LEG_SWING = 0.32
local WALK_KNEE = 0.45
local RUN_LEG_SWING = 0.5
local RUN_KNEE = 0.65
-- Tail: wag rate (Hz) and size (radians) calm and excited; how the tip
-- trails the base (radians behind, and its share).
local WAG_CALM_HZ = 0.8
local WAG_CALM = 0.22
local WAG_HAPPY_HZ = 3.2
local WAG_HAPPY = 0.5
local TAIL_TIP_LAG = 0.7
local TAIL_TIP_SHARE = 1.3

-- Speeds (studs/s): walk, sniff creep, run.
local WALK_SPEED = 2.1
local SNIFF_SPEED = 0.45
local RUN_SPEED = 6.2
-- Turning (radians/s) walking and running.
local TURN_WALK = 2.2
local TURN_RUN = 4

-- Gait: stride length (studs per step cycle) walking and galloping; the
-- trot's bob and waddle, the gallop's bound and rock (studs, radians).
local WALK_STRIDE = 0.72
local RUN_STRIDE = 1.21
local WALK_BOB = 0.045
local WALK_WADDLE = 0.035
local WALK_ROCK = 0.02
local RUN_BOUND = 0.17
local RUN_ROCK = 0.09
-- Springs (2026-12-21, for smoothness): each value follows its target
-- on a critically damped spring of this stiffness (rad/s; higher is
-- quicker), so it speeds up and slows down into every change instead of
-- starting at full rate: speed and turning, the ground under it (a step
-- is a rise, not a pop), the slope, the body's pitch and roll, the head,
-- looking about, the ears, sitting.
local SPEED_SPRING = 3.2
local TURN_SPRING = 4.5
local GROUND_SPRING = 12
local SLOPE_SPRING = 6
local POSTURE_SPRING = 6
local HEAD_SPRING = 6.5
local LOOK_SPRING = 3.2
local EAR_SPRING = 7
local SIT_SPRING = 3.2

-- Calm spells: chances (walk, sniff, sit, zoomies; the rest idle) and
-- lengths (s).
local WALK_CHANCE = 0.4
local SNIFF_CHANCE = 0.2
local SIT_CHANCE = 0.15
local ZOOM_CHANCE = 0.05
local SIT_MIN = 4
local SIT_MAX = 9
local SNIFF_MIN = 3
local SNIFF_MAX = 6
local IDLE_MIN = 2
local IDLE_MAX = 5
local WALK_TIMEOUT = 9
-- While idle, the chance a second of a bark bout starting.
local IDLE_BARK_CHANCE = 0.04
-- Sniffing: the neck and head nod down (radians), and the little sniffs
-- (Hz, radians). 0.45 in all since 2026-12-22 (was 0.6): it stretched.
local SNIFF_NECK = 0.25
local SNIFF_HEAD = 0.2
local SNIFF_HZ = 4.5
local SNIFF_NOD = 0.06
-- Idle: breathing (Hz; the chest's lift in studs and nose-up in
-- radians), looking about with the neck (radians, every s), and a curious
-- head tilt.
local BREATH_HZ = 0.32
local BREATH = 0.016
local BREATH_PITCH = 0.012
-- 0.45 since 2026-12-22 (was 0.6): the turn stretched the ruff.
local LOOK_MAX = 0.45
-- How much of a side-to-side turn the Neck takes; the Head takes the rest
-- on top of it, so the ruff turns about half as far as the face.
local NECK_TURN_SHARE = 0.55
-- The same for a nod (2026-12-22): the Neck takes this share of it, so the
-- ruff dips with the head instead of the band between them stretching.
local NECK_NOD_SHARE = 0.4
local LOOK_GAP_MIN = 2
local LOOK_GAP_MAX = 5
local TILT = 0.3

-- Barks: how many in a bout, seconds each and between, and the toss.
local BARKS_MIN = 2
local BARKS_MAX = 4
local BARK_SECONDS = 0.4
-- The gap after each bark (seconds): usually short, sometimes a quick
-- double ("ruff-ruff"), sometimes a breath before the next.
local BARK_GAP_MIN = 0.12
local BARK_GAP_MAX = 0.32
local BARK_DOUBLE_CHANCE = 0.3
local BARK_DOUBLE_GAP = 0.04
local BARK_PAUSE_CHANCE = 0.25
local BARK_PAUSE_MIN = 0.5
local BARK_PAUSE_MAX = 0.85
-- A bark opens in BARK_ATTACK s and eases shut over the rest. The
-- head lifts only a little (BARK_HEAD; 2026-12-21: at 0.45 the muzzle
-- pointed at the sky and the face sank into the ruff) and thrusts
-- forward with the chest (BARK_THRUST); the ears perk.
local BARK_ATTACK = 0.1
local BARK_PITCH = 0.04
local BARK_HEAD = 0.14
local BARK_HOP = 0.045
local BARK_THRUST = 0.06
-- The bark (2026-12-23, the user's sound): its level and how much each
-- bark's pitch and level wander (a little, never a squeak), and the
-- distances (studs, from the player) it is full within and silent past.
local BARK_SOUND = "rbxassetid://99723552215501"
local BARK_VOLUME = 0.075
local BARK_SPEED_MIN = 0.94
local BARK_SPEED_MAX = 1.06
local BARK_VOLUME_MIN = 0.8
local BARK_NEAR = 10
local BARK_FAR = 45
-- The engine's own roll-off (from the camera), past anything in earshot.
local ENGINE_NEAR = 150
local ENGINE_FAR = 250
local SOUND_GROUP_NAME = "Ambience"

-- The player: noticed within NOTICE_DISTANCE (if within the dog's radius
-- + NOTICE_LEASH of its home), run to until STOP_DISTANCE, watched for
-- ATTEND_MIN..MAX s while within ATTEND_DISTANCE, then left alone for
-- NOTICE_COOLDOWN s.
local NOTICE_DISTANCE = 14
local NOTICE_LEASH = 8
local STOP_DISTANCE = 3.2
local ATTEND_MIN = 4
local ATTEND_MAX = 8
local ATTEND_DISTANCE = 9
local NOTICE_COOLDOWN = 20
local WIGGLE_HZ = 3.5
local WIGGLE = 0.035

-- Feeling ahead: whisker reach past the nose, side angle, how often; the
-- chest's height; the most the ground may rise or drop in a step.
local LOOK_AHEAD = 1.6
local WHISKER_ANGLE = 0.7
local WHISKER_GAP = 0.12
local CHEST_HEIGHT = 0.7
local STEP_HEIGHT = 0.7
local TARGET_TRIES = 14

local SLEEP_DISTANCE = 140

-- Blinking (2026-12-21): each model holds two more SurfaceAppearances,
-- the same texture with the eyes half shut (BLINK_HALF_LOOK) and shut
-- (BLINK_LOOK). A blink shows them in turn, BLINK_FRAMES (look, seconds):
-- half, shut, half, then open, so the lid comes down and goes up rather
-- than popping. Every BLINK_GAP s (random), sometimes a double blink.
local BLINK_LOOK = "BlinkLook"
local BLINK_HALF_LOOK = "BlinkHalf"
local BLINK_FRAMES: { { half: boolean, seconds: number } } = {
	{ half = true, seconds = 0.05 },
	{ half = false, seconds = 0.09 },
	{ half = true, seconds = 0.07 },
}
local BLINK_GAP = NumberRange.new(3, 7)
local BLINK_DOUBLE_ODDS = 0.15

-- Terrain is drawn a little above where rays meet it, so a dog standing
-- on terrain is lifted TERRAIN_LIFT to keep its paws on the drawn ground
-- (2026-12-21: they sank to the ankles).
local TERRAIN_LIFT = 0.35
-- The body follows the slope: the ground under the front and hind feet
-- (FEET_SPAN apart) is read every SLOPE_GAP s; the most it pitches.
local FEET_SPAN = 1.5
local SLOPE_GAP = 0.1
local SLOPE_MAX = 0.3
-- Stuck: if it has gone less than STUCK_DISTANCE in STUCK_SECONDS while
-- trying to move, it gives up on where it was going.
local STUCK_SECONDS = 1.5
local STUCK_DISTANCE = 0.4
-- An idle or sitting dog watches a player passing within WATCH_DISTANCE.
local WATCH_DISTANCE = 12

--[ Types ]--

type State = "idle" | "sniff" | "walk" | "run" | "bark" | "attend" | "sit" | "shake" | "zoom" | "bow"

--[ Controller ]--

local LobbyDogController = {
	Name = "LobbyDogController",
}

local rng = Random.new()
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.RespectCanCollide = true

--[ Helpers ]--

local function along(heading: number): Vector3
	return Vector3.new(-math.sin(heading), 0, -math.cos(heading))
end

local function wrap(angle: number): number
	return (angle + math.pi) % (2 * math.pi) - math.pi
end

-- Eases `current` toward `target` at `rate` per second.
local function ease(current: number, target: number, rate: number, dt: number): number
	return current + (target - current) * (1 - math.exp(-rate * dt))
end

-- 0..1 to 0..1, starting and ending at rest.
local function smooth(t: number): number
	t = math.clamp(t, 0, 1)
	return t * t * (3 - 2 * t)
end

-- A critically damped spring (position and velocity), moved toward
-- `target` at stiffness `rate` (rad/s) over `dt`, solved exactly (stable
-- at any frame time). Returns the new position.
type Spring = { x: number, v: number }
local function follow(spring: Spring, target: number, rate: number, dt: number): number
	local offset = spring.x - target
	local decay = math.exp(-rate * dt)
	local lean = spring.v + rate * offset
	spring.x = target + (offset + lean * dt) * decay
	spring.v = (spring.v - lean * rate * dt) * decay
	return spring.x
end

local function flat(v: Vector3): Vector3
	return Vector3.new(v.X, 0, v.Z)
end

local function refreshFilter(holder: Instance)
	local list: { Instance } = { holder }
	for _, player in Players:GetPlayers() do
		if player.Character then
			table.insert(list, player.Character)
		end
	end
	rayParams.FilterDescendantsInstances = list
end

-- The ground's height at (x, z) near `fromY`, or nil if none or too far
-- up or down from it (a wall, a step, a drop).
-- Heights are where the paws go: terrain's are TERRAIN_LIFT up.
local function groundAt(x: number, z: number, fromY: number): number?
	local hit = workspace:Raycast(Vector3.new(x, fromY + 3, z), Vector3.new(0, -6, 0), rayParams)
	if not hit then
		return nil
	end
	local y = hit.Position.Y + (if hit.Instance == workspace.Terrain then TERRAIN_LIFT else 0)
	if math.abs(y - fromY) > STEP_HEIGHT then
		return nil
	end
	return y
end

-- True if nothing is in the way from `from` (on the ground) along
-- `direction` for `reach`, and the ground there is walkable.
local function open(from: Vector3, direction: Vector3, reach: number): boolean
	local chest = from + Vector3.new(0, CHEST_HEIGHT, 0)
	if workspace:Raycast(chest, direction * reach, rayParams) then
		return false
	end
	local ending = from + direction * reach
	return groundAt(ending.X, ending.Z, from.Y) ~= nil
end

-- Where each dog stands (by its index in DOGS), to keep them apart.
local dogPositions: { [number]: Vector3 } = {}

-- One dog: clones its model and runs it every frame.
local function startDog(index: number, spec: DogSpec, source: Model, holder: Instance)
	local model = source:Clone()
	if spec.tint then
		for _, descendant in model:GetDescendants() do
			if descendant:IsA("SurfaceAppearance") then
				descendant.Color = spec.tint
			end
		end
	end
	local found = model.PrimaryPart or model:FindFirstChildWhichIsA("BasePart")
	if not found then
		model:Destroy()
		return
	end
	local body: BasePart = found
	body.Name = spec.model
	body.Anchored = true
	body.CanCollide = false
	body.CanQuery = false
	body.CanTouch = false
	body.CastShadow = true
	body.Parent = holder
	-- The two looks a blink swaps between (see BLINK_LOOK).
	local openLook = body:FindFirstChildOfClass("SurfaceAppearance")
	local blinkLook = model:FindFirstChild(BLINK_LOOK)
	local halfLook = model:FindFirstChild(BLINK_HALF_LOOK) or blinkLook
	if blinkLook then
		blinkLook.Parent = nil
	end
	if halfLook then
		halfLook.Parent = nil
	end
	model:Destroy()
	local lift = body.Size.Y / 2
	local startGround = groundAt(spec.start.X, spec.start.Z, spec.start.Y)
	local start = if startGround then Vector3.new(spec.start.X, startGround, spec.start.Z) else spec.start
	-- At its start until it first moves (it sleeps while the camera is
	-- far, and the model's own place is wherever it was saved).
	body.CFrame = CFrame.new(start) * CFrame.Angles(0, spec.heading, 0) * CFrame.new(0, lift, 0) * FIX

	-- The bones, and each turn axis in its own space (read at rest).
	local function axisIn(bone: Bone, axis: Vector3): Vector3
		return bone.WorldCFrame:VectorToObjectSpace(body.CFrame:VectorToWorldSpace(axis)).Unit
	end
	local bones: { [string]: Bone } = {}
	for _, descendant in body:GetDescendants() do
		if descendant:IsA("Bone") then
			bones[descendant.Name] = descendant
		end
	end
	type Joint = { bone: Bone, axes: { Vector3 } }
	local joints: { [string]: Joint } = {}
	local function joint(name: string, ...: Vector3)
		local bone = bones[name]
		if bone then
			local axes = {}
			for _, axis in { ... } do
				table.insert(axes, axisIn(bone, axis))
			end
			joints[name] = { bone = bone, axes = axes }
		end
	end
	for _, leg in { "FL", "FR", "BL", "BR" } do
		joint(leg .. "Upper", SWING_AXIS)
		joint(leg .. "Lower", FOLD_AXIS)
	end
	joint("Neck", TURN_AXIS, NOD_AXIS)
	joint("Head", NOD_AXIS, TILT_AXIS, TURN_AXIS)
	joint("Jaw", NOD_AXIS)
	-- The jaw's hinge in its bone's space (see JAW_HINGE).
	local jawBone = bones.Jaw
	local jawHinge = if jawBone
		then jawBone.WorldCFrame:PointToObjectSpace(body.CFrame:PointToWorldSpace(JAW_HINGE))
		else Vector3.zero
	joint("EarL", EAR_BACK_AXIS, EAR_OUT_AXIS)
	joint("EarR", EAR_BACK_AXIS, -EAR_OUT_AXIS)
	joint("Tail1", TURN_AXIS)
	joint("Tail2", TURN_AXIS)
	-- Poses a joint: one angle per axis, in order.
	local function pose(name: string, ...: number)
		local entry = joints[name]
		if not entry then
			return
		end
		local frame = CFrame.identity
		for axisIndex, angle in { ... } do
			local axis = entry.axes[axisIndex]
			if axis and angle ~= 0 then
				frame *= CFrame.fromAxisAngle(axis, angle)
			end
		end
		entry.bone.Transform = frame
	end

	-- The bark each one is cloned from (played in the dog's body).
	local bark = Instance.new("Sound")
	bark.Name = "Bark"
	bark.SoundId = BARK_SOUND
	bark.Volume = BARK_VOLUME
	bark.RollOffMode = Enum.RollOffMode.Linear
	bark.RollOffMinDistance = ENGINE_NEAR
	bark.RollOffMaxDistance = ENGINE_FAR
	local group = SoundService:FindFirstChild(SOUND_GROUP_NAME)
	if group and group:IsA("SoundGroup") then
		bark.SoundGroup = group
	end
	bark.Parent = body
	task.spawn(function()
		ContentProvider:PreloadAsync({ bark })
	end)

	-- The dog's state.
	local position = start
	local heading = spec.heading
	local speedS: Spring = { x = 0, v = 0 }
	local turnS: Spring = { x = 0, v = 0 }
	local groundS: Spring = { x = start.Y, v = 0 }
	local avoid = 0
	local nextWhisker = 0
	local state: State = "idle"
	local stateUntil = os.clock() + 2 + index
	local stateStart = os.clock()
	local target = spec.start
	local stepPhase = 0
	local gallop = 0
	-- Barks: how many left in the bout, when the current one started,
	-- and the state to go back to.
	local barksLeft = 0
	local barkAt = 0
	-- The gap after the current bark.
	local barkGap = 0
	local afterBark: State = "idle"
	-- Looking about and tilting (eased targets), and when to change them.
	local lookTarget = 0
	local tiltTarget = 0
	local nextLook = 0
	-- The player: when it may next be noticed.
	local noticeAfter = 0
	-- Zoomies: the lap's centre and direction.
	local zoomCentre = spec.start
	local zoomTurn = 1
	-- Ear flicks: when each ear next flicks, and when the last started.
	local flickNext = { os.clock() + rng:NextNumber(1, 4), os.clock() + rng:NextNumber(1, 4) }
	local flickAt = { -10, -10 }
	-- Panting after a run (until).
	local pantUntil = 0
	-- The slope under it (eased pitch, and when next read), and the
	-- stuck check (where it was, and when).
	local slopeTarget, nextSlope = 0, 0
	local stuckFrom, stuckAt = start, os.clock()
	-- The posture's springs: the slope, the body's pitch and roll; the
	-- neck's turn, the head's nod and tilt; the ears; sitting and bowing
	-- (0..1).
	local slopeS: Spring = { x = 0, v = 0 }
	local pitchS: Spring = { x = 0, v = 0 }
	local rollS: Spring = { x = 0, v = 0 }
	local neckS: Spring = { x = 0, v = 0 }
	local nodS: Spring = { x = 0, v = 0 }
	local tiltS: Spring = { x = 0, v = 0 }
	local earS: Spring = { x = 0, v = 0 }
	local sitS: Spring = { x = 0, v = 0 }
	local bowS: Spring = { x = 0, v = 0 }
	-- The rhythms: breathing and panting (phases), how much it pants,
	-- sniffs and wiggles (0..1), the tail's wag.
	local breathPhase = rng:NextNumber(0, 2 * math.pi)
	local pantPhase = 0
	local pantWeight, sniffWeight, wiggleWeight = 0, 0, 0
	local wagSize, wagRate, wagPhase = WAG_CALM, WAG_CALM_HZ, 0

	local function pickTarget(): Vector3?
		for _ = 1, TARGET_TRIES do
			local angle = rng:NextNumber(0, 2 * math.pi)
			local reach = spec.radius * math.sqrt(rng:NextNumber(0.03, 1))
			local x = spec.home.X + math.cos(angle) * reach
			local z = spec.home.Z + math.sin(angle) * reach
			local y = groundAt(x, z, position.Y)
			if y then
				local point = Vector3.new(x, y, z)
				local offset = flat(point - position)
				if offset.Magnitude > 2.5 and open(position, offset.Unit, offset.Magnitude) then
					return point
				end
			end
		end
		return nil
	end

	local function setState(new: State, now: number, seconds: number)
		state = new
		stateStart = now
		stateUntil = now + seconds
	end

	local function playerRoot(): BasePart?
		local character = Players.LocalPlayer.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if root and root:IsA("BasePart") then
			return root
		end
		return nil
	end

	-- One bark, on its own copy so a bark still ringing is not cut off,
	-- and the gap before the next.
	local function playBark()
		-- Linear from the player (see the header); out of earshot, silent.
		local root = playerRoot()
		local distance = if root then (root.Position - body.Position).Magnitude else math.huge
		local level = math.clamp((BARK_FAR - distance) / (BARK_FAR - BARK_NEAR), 0, 1)
		if level > 0 then
			local one = bark:Clone()
			one.PlaybackSpeed = rng:NextNumber(BARK_SPEED_MIN, BARK_SPEED_MAX) * spec.barkPitch
			one.Volume = BARK_VOLUME * rng:NextNumber(BARK_VOLUME_MIN, 1) * level
			one.Parent = body
			one.Ended:Once(function()
				one:Destroy()
			end)
			one:Play()
		end
		local roll = rng:NextNumber()
		barkGap = if roll < BARK_DOUBLE_CHANCE
			then BARK_DOUBLE_GAP
			elseif roll < BARK_DOUBLE_CHANCE + BARK_PAUSE_CHANCE then rng:NextNumber(
				BARK_PAUSE_MIN,
				BARK_PAUSE_MAX
			)
			else rng:NextNumber(BARK_GAP_MIN, BARK_GAP_MAX)
	end

	local function startBarks(count: number, after: State, now: number)
		setState("bark", now, 10)
		barksLeft = count
		barkAt = now
		afterBark = after
		playBark()
	end

	local function calmSpell(now: number)
		local pick = rng:NextNumber()
		if pick < WALK_CHANCE then
			local point = pickTarget()
			if point then
				setState("walk", now, WALK_TIMEOUT)
				target = point
				return
			end
		elseif pick < WALK_CHANCE + SNIFF_CHANCE then
			setState("sniff", now, rng:NextNumber(SNIFF_MIN, SNIFF_MAX))
			target = pickTarget() or position
			return
		elseif pick < WALK_CHANCE + SNIFF_CHANCE + SIT_CHANCE then
			setState("sit", now, rng:NextNumber(SIT_MIN, SIT_MAX))
			return
		elseif pick < WALK_CHANCE + SNIFF_CHANCE + SIT_CHANCE + ZOOM_CHANCE then
			-- Zoomies round a point beside it, if there is room.
			local side = along(heading + math.pi / 2) * ZOOM_RADIUS
			if open(position, side.Unit, ZOOM_RADIUS * 2) then
				zoomCentre = position + side
				zoomTurn = if rng:NextNumber() < 0.5 then 1 else -1
				setState("zoom", now, ZOOM_SECONDS)
				pantUntil = now + ZOOM_SECONDS + 6
				return
			end
		end
		setState("idle", now, rng:NextNumber(IDLE_MIN, IDLE_MAX))
	end

	-- Blinking: the frame shown (0 open) and when it ends.
	local blinkAt = os.clock() + math.random() * BLINK_GAP.Max
	local blinkFrame = 0
	local frameEnds = 0
	local shown: Instance? = openLook
	local function show(look: Instance?)
		if look ~= shown then
			if shown then
				shown.Parent = nil
			end
			if look then
				look.Parent = body
			end
			shown = look
		end
	end
	local function stepBlink(now: number)
		if not (openLook and blinkLook and halfLook) then
			return
		end
		if blinkFrame == 0 then
			if now < blinkAt then
				return
			end
			blinkFrame = 1
			frameEnds = now + BLINK_FRAMES[1].seconds
		elseif now >= frameEnds then
			blinkFrame += 1
			if blinkFrame > #BLINK_FRAMES then
				blinkFrame = 0
				show(openLook)
				blinkAt = now
					+ if math.random() < BLINK_DOUBLE_ODDS
						then 0.15
						else BLINK_GAP.Min + math.random() * (BLINK_GAP.Max - BLINK_GAP.Min)
				return
			end
			frameEnds = now + BLINK_FRAMES[blinkFrame].seconds
		else
			return
		end
		show(if BLINK_FRAMES[blinkFrame].half then halfLook else blinkLook)
	end

	RunService.RenderStepped:Connect(function(deltaTime: number)
		local camera = workspace.CurrentCamera
		if not camera or (camera.CFrame.Position - position).Magnitude > SLEEP_DISTANCE then
			return
		end
		local now = os.clock()
		local dt = math.min(deltaTime, 0.1)
		local inState = now - stateStart
		stepBlink(now)

		-- The player.
		local root = playerRoot()
		local toPlayer = if root then flat(root.Position - position) else nil
		local playerNear = toPlayer ~= nil
			and root ~= nil
			and flat(root.Position - spec.home).Magnitude <= spec.radius + NOTICE_LEASH
		if
			playerNear
			and toPlayer
			and toPlayer.Magnitude <= NOTICE_DISTANCE
			and now >= noticeAfter
			and (state == "idle" or state == "sniff" or state == "walk" or state == "sit")
		then
			setState("run", now, 6)
			noticeAfter = now + NOTICE_COOLDOWN
			pantUntil = now + 14
		end

		-- What it wants: a speed and a heading; the posture it settles into
		-- (springs); and the rhythms laid over it as they are (the gait,
		-- breathing, panting, a wiggle, a shake, a bark), each already a
		-- smooth curve faded in and out by its weight.
		local wantSpeed = 0
		local wantHeading = heading
		local turnMax = TURN_WALK
		local wantPitch, wantRoll = 0, 0
		local wantNeckTurn, wantHeadNod, wantHeadTilt = 0, 0, 0
		local wantEarBack = 0
		local wantSit, wantBow = 0, 0
		local rPitch, rRoll, rLook, rBob, rShift = 0, 0, 0, 0, 0
		local rNeckTurn, rHeadNod, rHeadTilt, rEarBack, rJaw = 0, 0, 0, 0, 0
		local wantSniff, wantWiggle = 0, 0
		local happy = false
		local alert = false
		local barking = false

		if state == "run" then
			if not (playerNear and toPlayer) or now > stateUntil then
				calmSpell(now)
			elseif toPlayer.Magnitude <= STOP_DISTANCE then
				startBarks(rng:NextInteger(BARKS_MIN, BARKS_MAX), "attend", now)
			else
				target = position + toPlayer
				wantSpeed = RUN_SPEED * math.clamp((toPlayer.Magnitude - STOP_DISTANCE) / 3 + 0.35, 0.35, 1)
				happy = true
				wantHeading = math.atan2(-toPlayer.X, -toPlayer.Z)
				turnMax = TURN_RUN
				-- Nose up toward them as it comes.
				wantHeadNod = -0.12
			end
		elseif state == "walk" or state == "sniff" then
			local toTarget = flat(target - position)
			if toTarget.Magnitude < 1 or now > stateUntil then
				if state == "walk" then
					calmSpell(now)
				elseif now > stateUntil then
					-- After a sniff, sometimes a good shake.
					if rng:NextNumber() < SHAKE_CHANCE then
						setState("shake", now, SHAKE_SECONDS)
					else
						calmSpell(now)
					end
				else
					-- Sniffing on: the next spot.
					target = pickTarget() or position
				end
			else
				wantHeading = math.atan2(-toTarget.X, -toTarget.Z)
				wantSpeed = if state == "walk" then WALK_SPEED else SNIFF_SPEED
				-- Slow to a stop near the end.
				wantSpeed *= math.clamp(toTarget.Magnitude / 2, 0.3, 1)
			end
			if state == "sniff" then
				wantHeadNod = SNIFF_NECK + SNIFF_HEAD
				wantSniff = 1
				wantNeckTurn = math.sin(now * 0.5) * 0.25
				wantEarBack = 0.15
				-- Little pauses between creeps.
				wantSpeed *= math.clamp(math.sin(now * 1.1) * 1.5 + 0.5, 0, 1)
			end
		elseif state == "idle" or state == "sit" then
			if now > stateUntil then
				calmSpell(now)
			elseif rng:NextNumber() < IDLE_BARK_CHANCE * dt then
				startBarks(rng:NextInteger(1, BARKS_MAX), state, now)
			end
			if now >= nextLook then
				nextLook = now + rng:NextNumber(LOOK_GAP_MIN, LOOK_GAP_MAX)
				lookTarget = rng:NextNumber(-LOOK_MAX, LOOK_MAX)
				tiltTarget = if rng:NextNumber() < 0.3 then rng:NextNumber(-TILT, TILT) else 0
				-- A player passing close: it watches them instead.
				if toPlayer and toPlayer.Magnitude <= WATCH_DISTANCE and toPlayer.Magnitude > 0.1 then
					local toward = wrap(math.atan2(-toPlayer.X, -toPlayer.Z) - heading)
					if math.abs(toward) < 1.6 then
						lookTarget = math.clamp(toward, -LOOK_MAX * 1.3, LOOK_MAX * 1.3)
					end
				end
			end
			wantNeckTurn = lookTarget
			wantHeadTilt = tiltTarget
			-- A curious tilt pricks the ears.
			alert = tiltTarget ~= 0
			if state == "sit" then
				wantSit = 1
				wantHeadNod = -0.08
			end
		elseif state == "shake" then
			if now > stateUntil then
				calmSpell(now)
			else
				-- A shake: swelling then dying away (its own envelope, so it
				-- starts and ends at rest); ears flap.
				local k = math.sin(math.pi * inState / SHAKE_SECONDS) ^ 2
				local wave = math.sin(inState * SHAKE_HZ * 2 * math.pi)
				rRoll = wave * SHAKE_ROLL * k
				rNeckTurn = -wave * 0.35 * k
				rHeadTilt = wave * 0.3 * k
				rEarBack = math.abs(wave) * 0.4 * k
				rBob = 0.04 * k
			end
		elseif state == "zoom" then
			if now > stateUntil then
				calmSpell(now)
			else
				-- Round the circle, the way it turns.
				local fromCentre = flat(position - zoomCentre)
				if fromCentre.Magnitude < 0.1 then
					fromCentre = Vector3.new(1, 0, 0)
				end
				local tangent = Vector3.new(-fromCentre.Z, 0, fromCentre.X).Unit * zoomTurn
				local correct = -fromCentre.Unit * (fromCentre.Magnitude - ZOOM_RADIUS) * 0.6
				local go = tangent + correct
				wantHeading = math.atan2(-go.X, -go.Z)
				wantSpeed = RUN_SPEED * ZOOM_SPEED
				turnMax = TURN_RUN
				happy = true
				-- Leaning into the turn.
				wantRoll = -0.1 * zoomTurn
			end
		elseif state == "bow" then
			if now > stateUntil then
				setState("attend", now, rng:NextNumber(ATTEND_MIN, ATTEND_MAX))
			else
				wantBow = 1
				wantHeadNod = -0.2
				happy = true
				alert = true
				if toPlayer then
					wantHeading = math.atan2(-toPlayer.X, -toPlayer.Z)
				end
			end
		elseif state == "attend" then
			if not (playerNear and toPlayer) or toPlayer.Magnitude > ATTEND_DISTANCE or now > stateUntil then
				calmSpell(now)
			else
				-- Face them; edge closer if they step back a little.
				wantHeading = math.atan2(-toPlayer.X, -toPlayer.Z)
				if toPlayer.Magnitude > STOP_DISTANCE + 1.5 then
					wantSpeed = WALK_SPEED * 0.8
				end
				wantWiggle = 1
				-- Looking up at them, head cocked, ears up.
				wantHeadNod = -0.22
				wantHeadTilt = math.sin(now * 0.5) * TILT * 0.6
				happy = true
				alert = true
			end
		end

		-- Barking holds it still; each bark tosses the head, opens the
		-- jaw and lifts the chest.
		if state == "bark" then
			barking = true
			local t = now - barkAt
			if t >= BARK_SECONDS + barkGap then
				barksLeft -= 1
				if barksLeft <= 0 then
					if afterBark == "attend" and rng:NextNumber() < BOW_CHANCE then
						setState("bow", now, BOW_SECONDS)
					elseif afterBark == "sit" then
						setState("sit", now, rng:NextNumber(SIT_MIN, SIT_MAX) * 0.5)
					else
						setState(afterBark, now, rng:NextNumber(ATTEND_MIN, ATTEND_MAX))
					end
				else
					barkAt = now
					playBark()
				end
			else
				-- Opens quickly, closes slowly, both ends at rest.
				local k = if t < BARK_ATTACK
					then smooth(t / BARK_ATTACK)
					elseif t < BARK_SECONDS then 1 - smooth((t - BARK_ATTACK) / (BARK_SECONDS - BARK_ATTACK))
					else 0
				rPitch = BARK_PITCH * k
				rBob = BARK_HOP * k
				rShift = -BARK_THRUST * k
				rHeadNod = -BARK_HEAD * k
				rJaw = JAW_BARK * k
				wantSit = if afterBark == "sit" then 1 else 0
				happy = afterBark == "attend"
				alert = true
			end
			if toPlayer and afterBark == "attend" then
				wantHeading = math.atan2(-toPlayer.X, -toPlayer.Z)
			end
		end

		-- Feel ahead; steer round what is there.
		if wantSpeed > 0.05 and now >= nextWhisker then
			nextWhisker = now + WHISKER_GAP
			local reach = HALF_LENGTH + LOOK_AHEAD
			local ahead = open(position, along(heading), reach)
			local left = open(position, along(heading + WHISKER_ANGLE), reach)
			local right = open(position, along(heading - WHISKER_ANGLE), reach)
			if left and not right then
				avoid = 1
			elseif right and not left then
				avoid = -1
			elseif ahead then
				avoid = 0
			else
				if avoid == 0 then
					avoid = if rng:NextNumber() < 0.5 then 1 else -1
				end
				-- Boxed in on a walk: somewhere else; on zoomies: stop.
				if not left and state == "walk" then
					target = pickTarget() or position
				elseif state == "zoom" then
					calmSpell(now)
				end
			end
		elseif wantSpeed <= 0.05 then
			avoid = 0
		end
		if avoid ~= 0 then
			wantHeading = heading + avoid * 1.3
			wantSpeed *= 0.6
		end

		-- Turn and move (both on springs: it leans into a start and eases
		-- out of a stop, never jerks).
		local diff = wrap(wantHeading - heading)
		local wantTurn = math.clamp(diff * 3, -turnMax, turnMax)
		local turnSpeed = follow(turnS, wantTurn, TURN_SPRING, dt)
		heading = wrap(heading + turnSpeed * dt)
		-- Slower while turning hard.
		wantSpeed *= math.clamp(1 - math.abs(diff) / math.pi, 0.25, 1)
		local speed = math.max(0, follow(speedS, wantSpeed, SPEED_SPRING, dt))
		-- The other dogs: a nudge apart if too close.
		local push = Vector3.zero
		for other, at in dogPositions do
			if other ~= index then
				local away = flat(position - at)
				if away.Magnitude < DOG_SPACE and away.Magnitude > 0.01 then
					push += away.Unit * (DOG_SPACE - away.Magnitude)
				end
			end
		end
		if speed > 0.02 or push.Magnitude > 0 then
			local direction = along(heading)
			local nextPosition = position + direction * (speed * dt) + push * math.min(1, 2 * dt)
			local step = flat(nextPosition - position)
			local ground = groundAt(nextPosition.X, nextPosition.Z, position.Y)
			local blocked = step.Magnitude > 0.001
				and workspace:Raycast(
					position + Vector3.new(0, CHEST_HEIGHT, 0),
					step.Unit * (HALF_LENGTH + 0.25),
					rayParams
				)
			local leash = if state == "run"
					or state == "attend"
					or state == "bow"
				then spec.radius + NOTICE_LEASH
				else spec.radius + 2
			if ground and not blocked and flat(nextPosition - spec.home).Magnitude <= leash then
				position = Vector3.new(nextPosition.X, ground, nextPosition.Z)
			else
				speedS.x *= 0.5
				speedS.v = 0
				if avoid == 0 then
					avoid = if rng:NextNumber() < 0.5 then 1 else -1
				end
			end
		end
		dogPositions[index] = position
		-- The body rides the ground on a spring: a step up or down is a
		-- smooth rise, not a pop.
		local groundY = follow(groundS, position.Y, GROUND_SPRING, dt)

		-- Stuck: trying to go somewhere but barely moving; give it up.
		if wantSpeed > 0.3 and (state == "walk" or state == "sniff" or state == "zoom") then
			if now - stuckAt > STUCK_SECONDS then
				if flat(position - stuckFrom).Magnitude < STUCK_DISTANCE then
					avoid = 0
					calmSpell(now)
				end
				stuckFrom, stuckAt = position, now
			end
		else
			stuckFrom, stuckAt = position, now
		end

		-- The slope: nose up going uphill, down going down.
		if now >= nextSlope then
			nextSlope = now + SLOPE_GAP
			local ahead = along(heading) * (FEET_SPAN / 2)
			local front = groundAt(position.X + ahead.X, position.Z + ahead.Z, position.Y)
			local back = groundAt(position.X - ahead.X, position.Z - ahead.Z, position.Y)
			slopeTarget = if front and back
				then math.clamp(math.atan2(front - back, FEET_SPAN), -SLOPE_MAX, SLOPE_MAX)
				else 0
		end
		local slope = follow(slopeS, slopeTarget, SLOPE_SPRING, dt)
		wantPitch += slope

		-- Gait: a trot that turns into a bounding gallop with speed; the
		-- feet step in place a little while turning. Every curve here is
		-- smooth through its low point (no bounce off the ground).
		gallop = ease(gallop, math.clamp((speed - 3.5) / 2.5, 0, 1), 3, dt)
		local stride = WALK_STRIDE + (RUN_STRIDE - WALK_STRIDE) * gallop
		local moving = speed + math.abs(turnSpeed) * 0.4
		stepPhase += moving * dt / stride * 2 * math.pi
		local motion = smooth(math.clamp(moving / 1.4, 0, 1))
		local trotBob = (1 - math.cos(2 * stepPhase)) * 0.5 * WALK_BOB
		local bound = ((1 + math.sin(stepPhase)) * 0.5) ^ 2 * RUN_BOUND
		rBob += motion * (trotBob * (1 - gallop) + bound * gallop)
		rRoll += motion * math.sin(stepPhase) * WALK_WADDLE * (1 - gallop)
		rPitch += motion * (math.sin(2 * stepPhase + 0.6) * WALK_ROCK * (1 - gallop) + math.cos(stepPhase) * RUN_ROCK * gallop)

		-- Breathing, always: the chest rises (a lift and a little nose-up),
		-- deepest at rest; panting takes over when excited or after a run.
		local wantPant = if (happy or now < pantUntil) and not barking then 1 else 0
		pantWeight = ease(pantWeight, wantPant, 2.5, dt)
		breathPhase += dt * BREATH_HZ * 2 * math.pi
		local breath = (1 - math.cos(breathPhase)) * 0.5 * (1 - 0.7 * motion) * (1 - pantWeight)
		rBob += breath * BREATH
		rPitch += breath * BREATH_PITCH
		pantPhase += dt * PANT_HZ * 2 * math.pi
		local pant = math.sin(pantPhase)
		rJaw += pantWeight * (PANT_OPEN + pant * PANT)
		rBob += pantWeight * pant * 0.005

		-- Sniffing's little nods and the attending wiggle, faded in and out.
		sniffWeight = ease(sniffWeight, wantSniff, 3, dt)
		rHeadNod += sniffWeight * math.sin(now * SNIFF_HZ * 2 * math.pi) * SNIFF_NOD
		wiggleWeight = ease(wiggleWeight, wantWiggle, 2.5, dt)
		local wiggle = math.sin(now * WIGGLE_HZ * 2 * math.pi) * wiggleWeight
		rRoll += wiggle * WIGGLE
		rLook += wiggle * WIGGLE * 1.2
		rBob += math.abs(wiggle) * 0.015

		-- Ears: back on a run (more at a gallop), perked when alert or
		-- happy, and a flick now and then (a smooth there-and-back).
		wantEarBack += gallop * EAR_RUN_BACK * motion
		if alert or happy then
			wantEarBack += EAR_PERK
		end
		local flicks = { 0, 0 }
		for ear = 1, 2 do
			if now >= flickNext[ear] then
				flickNext[ear] = now + rng:NextNumber(EAR_FLICK_GAP_MIN, EAR_FLICK_GAP_MAX)
				flickAt[ear] = now
			end
			local t = now - flickAt[ear]
			if t < EAR_FLICK_SECONDS then
				flicks[ear] = math.sin(math.pi * t / EAR_FLICK_SECONDS) ^ 2 * EAR_FLICK
			end
		end

		-- The posture, on springs.
		local pitch = follow(pitchS, wantPitch - slope, POSTURE_SPRING, dt) + slope + rPitch
		local roll = follow(rollS, wantRoll, POSTURE_SPRING, dt) + rRoll
		local neckTurn = follow(neckS, wantNeckTurn, LOOK_SPRING, dt) + rNeckTurn
		local headNod = follow(nodS, wantHeadNod, HEAD_SPRING, dt) + rHeadNod
		local headTilt = follow(tiltS, wantHeadTilt, LOOK_SPRING, dt) + rHeadTilt
		local earBack = follow(earS, wantEarBack, EAR_SPRING, dt) + rEarBack
		local sit = math.clamp(follow(sitS, wantSit, SIT_SPRING, dt), 0, 1)
		local bow = math.clamp(follow(bowS, wantBow, SIT_SPRING * 1.4, dt), 0, 1)
		local jaw = math.max(0, rJaw)

		-- Legs: a trot moves diagonal pairs together (FL with BR); a
		-- gallop moves the front pair, then the back pair. Each knee folds
		-- as its leg swings forward (lifting the paw). Sitting folds the
		-- hind legs under; a bow reaches the front legs forward.
		local legSwing = (WALK_LEG_SWING * (1 - gallop) + RUN_LEG_SWING * gallop) * motion
		local knee = (WALK_KNEE * (1 - gallop) + RUN_KNEE * gallop) * motion
		-- Trot: FL and BR at 0, FR and BL at pi. Gallop: FL 0, FR 0.25,
		-- BL 0.9 pi, BR 0.9 pi + 0.25.
		local offsets: { [string]: number } = {
			FL = 0,
			FR = math.pi * (1 - gallop) + 0.25 * gallop,
			BL = math.pi * (1 - gallop) + 0.9 * math.pi * gallop,
			BR = (0.9 * math.pi + 0.25) * gallop,
		}
		for leg, offset in offsets do
			local p = stepPhase + offset
			local swing = math.sin(p) * legSwing
			local fold = ((1 + math.cos(p)) * 0.5) ^ 2 * knee
			if leg == "BL" or leg == "BR" then
				swing += sit * SIT_THIGH - bow * BOW_PITCH * 0.6
				fold += sit * SIT_HOCK
			else
				swing += -sit * SIT_PITCH + bow * BOW_REACH
				fold += bow * 0.4
			end
			pose(leg .. "Upper", swing)
			pose(leg .. "Lower", fold)
		end

		-- Tail: wags, faster and wider when happy; the tip trails.
		wagSize = ease(wagSize, if happy then WAG_HAPPY else WAG_CALM, 2, dt)
		wagRate = ease(wagRate, if happy then WAG_HAPPY_HZ else WAG_CALM_HZ, 2, dt)
		wagPhase += wagRate * dt * 2 * math.pi
		pose("Tail1", math.sin(wagPhase) * wagSize)
		pose("Tail2", math.sin(wagPhase - TAIL_TIP_LAG) * wagSize * TAIL_TIP_SHARE)

		-- Head, ears, jaw. (Sitting tips the body nose-up; the head
		-- tips back down to stay level.)
		local nod = headNod + sit * SIT_PITCH * 0.7 + bow * BOW_PITCH * 0.6
		pose("Neck", neckTurn * NECK_TURN_SHARE, nod * NECK_NOD_SHARE)
		pose("Head", nod * (1 - NECK_NOD_SHARE), headTilt, neckTurn * (1 - NECK_TURN_SHARE))
		pose("EarL", earBack + flicks[1] * 0.4, flicks[1])
		pose("EarR", earBack + flicks[2] * 0.4, flicks[2])
		local jawJoint = joints.Jaw
		if jawJoint then
			jawJoint.bone.Transform = CFrame.new(jawHinge)
				* CFrame.fromAxisAngle(jawJoint.axes[1], jaw)
				* CFrame.new(-jawHinge)
		end

		-- The body: turned about its feet's middle and lifted so no foot
		-- sinks; sitting tips it nose-up round the front feet, a bow
		-- nose-down round the hind feet.
		-- (The slope's share of the pitch lies along the ground: no lift.)
		local clear = math.abs(math.sin(pitch - slope)) * HALF_LENGTH * 0.8
			+ math.abs(math.sin(roll)) * HALF_WIDTH * 0.8
		local tip = CFrame.new(0, 0, -SIT_PIVOT)
			* CFrame.Angles(sit * SIT_PITCH, 0, 0)
			* CFrame.new(0, 0, SIT_PIVOT)
			* CFrame.new(0, 0, SIT_PIVOT)
			* CFrame.Angles(bow * BOW_PITCH, 0, 0)
			* CFrame.new(0, 0, -SIT_PIVOT)
		body.CFrame = CFrame.new(position.X, groundY, position.Z)
			* CFrame.Angles(0, heading + rLook, 0)
			* CFrame.new(0, rBob + clear, rShift)
			* tip
			* CFrame.Angles(pitch, 0, roll)
			* CFrame.new(0, lift, 0)
			* FIX
	end)
end

--[ Lifecycle ]--

function LobbyDogController.Start(_self: typeof(LobbyDogController))
	local models = ReplicatedStorage:WaitForChild(MODELS_NAME, 30)
	if not models then
		return
	end
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace

	refreshFilter(holder)
	local function watchPlayer(player: Player)
		player.CharacterAdded:Connect(function()
			task.defer(refreshFilter, holder)
		end)
	end
	for _, player in Players:GetPlayers() do
		watchPlayer(player)
	end
	Players.PlayerAdded:Connect(watchPlayer)
	Players.PlayerRemoving:Connect(function()
		task.defer(refreshFilter, holder)
	end)

	for index, spec in DOGS do
		local source = models:FindFirstChild(spec.model)
		if source and source:IsA("Model") then
			startDog(index, spec, source, holder)
		end
	end
end

return LobbyDogController
