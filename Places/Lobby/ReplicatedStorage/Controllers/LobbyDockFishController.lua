--!strict
--[[
	Module: LobbyDockFishController.lua
	Description:
	Fish round Rhubarb's dock (2026-12-21), on this client only: FISH_COUNT
	of the real koi and bass models (LobbyFishLooks) swimming
	in the water within DOCK_RADIUS of the dock, and now and then one
	leaping out and splashing back in.

	The lake's top is a near-opaque foam sheet (WaterSurface.Foam, y
	~21.57, bobbing ~0.8), so the fish ride its top, backs showing (SINK):

	  * Swim (2026-12-21, reworked so they round rocks and lily pads):
	    each fish heads for a target point that is open water for its
	    whole body (CLEARANCE round it), wandering a little on noise. Every
	    CHECK_GAP s it feels ahead with three whiskers (straight, and
	    WHISKER_ANGLE either side, LOOK_AHEAD past its nose); when one is
	    blocked it curves toward the open side, slowing, and if all are
	    blocked it turns about. Turns ease in and out (TURN_EASE), and it
	    swims in strokes and glides: a burst of speed, then coasting.
	    Its body swings with the stroke (LobbyFishLooks.Frame).
	  * Leap: every LEAP_GAP_MIN..MAX s one fish jumps an arc along its
	    heading, if the landing is water, with a splash going out and in.

	Water is a downward ray's first hit being the foam (or terrain water);
	the dock, rocks and lily pads are not water, so the fish keep off
	them. Nothing moves while the camera is farther than SLEEP_DISTANCE
	from the dock; all fish move in one BulkMoveTo a frame.
]]

--[ Roblox Services ]--

local RunService = game:GetService("RunService")

--[ Dependencies ]--

local LobbyFishLooks = require(script.Parent.LobbyFishLooks)

--[ Constants ]--

local FOLDER_NAME = "LobbyDockFish"

-- The dock (Rhubarb stands at its end) and how far round it fish swim.
local DOCK = Vector3.new(550, 21.57, -240)
local DOCK_RADIUS = 26
-- The water's resting top there, and how far the body's middle sits
-- under the top (2026-12-21: the foam bobs ~0.8 studs, and the fish at a
-- fixed height sank under the white foam; they now ride its top, the
-- middle SINK of its height under it, see surfaceNow).
local SURFACE_Y = 21.57
local SINK = 0.05
-- How often the ray filter is rebuilt (players' plates come and go).
local FILTER_REFRESH = 5
local FOAM_NAME = "Foam"
local MAP_WALLS_NAME = "maphitbox"

local FISH_COUNT = 10

-- Swimming: cruise and burst speeds (studs/s), how long a glide coasts
-- (s) before the next burst, and how fast speed eases (per s).
local CRUISE_SPEED = 1.3
local BURST_SPEED = 3.2
local GLIDE_MIN = 1.2
local GLIDE_MAX = 3.5
local SPEED_EASE = 1.6
-- Turning: the most it turns (radians/s), and how fast its turn rate
-- eases toward the wanted one (per s).
local TURN_RATE = 1.6
local TURN_EASE = 3
-- Wander: how far the heading drifts off the target (radians), how fast.
local WANDER = 0.5
local WANDER_RATE = 0.25
-- The stroke's rate (Hz) at speed 1 and at the least.
local STROKE_HZ_PER_SPEED = 0.8
local STROKE_HZ_MIN = 0.7
-- A new target: when this close to it, or after this long; it is open
-- water within TARGET_MIN..TARGET_MAX studs of the fish.
local ARRIVE_DISTANCE = 2.5
local TARGET_SECONDS_MAX = 14
local TARGET_MIN = 6
local TARGET_MAX = 18
-- Feeling ahead: how far past the nose, the side whiskers' angle, how
-- often, and the open water a point needs round it (studs).
local LOOK_AHEAD = 2.5
local WHISKER_ANGLE = 0.6
local CHECK_GAP = 0.15
local CLEARANCE = 0.9
local TRIES = 14

-- Leaps: seconds between, height and length (studs), gravity, stroke.
local LEAP_GAP_MIN = 2
local LEAP_GAP_MAX = 5
local LEAP_HEIGHT_MIN = 1.4
local LEAP_HEIGHT_MAX = 2.8
local LEAP_LENGTH_MIN = 3
local LEAP_LENGTH_MAX = 5
local GRAVITY = 30
local LEAP_STROKE_HZ = 3
local LEAP_STROKE = 0.6

local SPLASH_POOL = 3

local SLEEP_DISTANCE = 170

--[ Types ]--

type DockFish = {
	body: LobbyFishLooks.Body,
	position: Vector3,
	heading: number,
	target: Vector3,
	targetUntil: number,
	nextCheck: number,
	speed: number,
	-- The next burst (os.clock()), the turn rate now, and which way it is
	-- avoiding (-1, 0 or 1, from the last whisker check).
	burstAt: number,
	turnSpeed: number,
	avoid: number,
	seed: number,
	phase: number,
	-- A leap under way: start (os.clock()), seconds, height, length, from
	-- where; 0 seconds when swimming.
	leapStart: number,
	leapSeconds: number,
	leapHeight: number,
	leapLength: number,
	leapFrom: Vector3,
	-- Settling after a leap (LobbyFishLooks.Settle): when it went back in
	-- (0 when not settling) and its nose-down pitch then.
	settleStart: number,
	entryPitch: number,
}

--[ Controller ]--

local LobbyDockFishController = {
	Name = "LobbyDockFishController",
}

local rng = Random.new()
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude

--[ Helpers ]--

local function refreshFilter(holder: Instance)
	local list: { Instance } = { holder }
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local walls = ignore and ignore:FindFirstChild(MAP_WALLS_NAME, true)
	if walls then
		table.insert(list, walls)
	end
	-- 2026-12-21: each player's invisible 130-stud plate (CanQuery, about
	-- y 26.1, following them) blocked every water check near the player,
	-- so the fish there could only turn on the spot.
	local plates = workspace:FindFirstChild("PlayerBaseplates")
	if plates then
		table.insert(list, plates)
	end
	rayParams.FilterDescendantsInstances = list
end

-- The lake's foam sheet (it bobs up and down), once found.
local foam: BasePart? = nil

-- The water's top now: the foam's top as it bobs, else SURFACE_Y.
local function surfaceNow(): number
	local sheet = foam
	if sheet and sheet.Parent then
		return sheet.Position.Y + sheet.Size.Y / 2
	end
	return SURFACE_Y
end

local function findFoam(): BasePart?
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local water = ignore and ignore:FindFirstChild("WaterSurface", true)
	local sheet = water and water:FindFirstChild(FOAM_NAME, true)
	if sheet and sheet:IsA("BasePart") then
		return sheet
	end
	return nil
end

-- True if the first thing straight down at (x, z) is the lake's water.
local function isWater(x: number, z: number): boolean
	local hit = workspace:Raycast(Vector3.new(x, SURFACE_Y + 30, z), Vector3.new(0, -40, 0), rayParams)
	if not hit then
		return false
	end
	return hit.Instance.Name == FOAM_NAME or hit.Material == Enum.Material.Water
end

-- True if (x, z) and the points CLEARANCE round it are all water, and it
-- is inside the dock's circle.
local function isClear(x: number, z: number): boolean
	local dx, dz = x - DOCK.X, z - DOCK.Z
	if dx * dx + dz * dz > DOCK_RADIUS * DOCK_RADIUS then
		return false
	end
	if not isWater(x, z) then
		return false
	end
	for _, offset in { Vector2.new(1, 0), Vector2.new(-1, 0), Vector2.new(0, 1), Vector2.new(0, -1) } do
		if not isWater(x + offset.X * CLEARANCE, z + offset.Y * CLEARANCE) then
			return false
		end
	end
	return true
end

-- A random open-water point: near `from` (TARGET_MIN..MAX away) if given,
-- else anywhere round the dock; nil after TRIES misses.
local function randomWater(from: Vector3?): Vector3?
	for _ = 1, TRIES do
		local angle = rng:NextNumber(0, 2 * math.pi)
		local x, z
		if from then
			local reach = rng:NextNumber(TARGET_MIN, TARGET_MAX)
			x = from.X + math.cos(angle) * reach
			z = from.Z + math.sin(angle) * reach
		else
			local reach = DOCK_RADIUS * math.sqrt(rng:NextNumber(0.05, 1))
			x = DOCK.X + math.cos(angle) * reach
			z = DOCK.Z + math.sin(angle) * reach
		end
		if isClear(x, z) then
			return Vector3.new(x, SURFACE_Y, z)
		end
	end
	return nil
end

-- The flat direction a heading points (heading 0 = -Z).
local function along(heading: number): Vector3
	return Vector3.new(-math.sin(heading), 0, -math.cos(heading))
end

--[ Lifecycle ]--

function LobbyDockFishController.Start(_self: typeof(LobbyDockFishController))
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace
	refreshFilter(holder)

	-- Wait for the map round the dock (it may stream in).
	local deadline = os.clock() + 30
	while not isWater(DOCK.X - 12, DOCK.Z - 10) and os.clock() < deadline do
		task.wait(1)
		refreshFilter(holder)
	end

	local fishes: { DockFish } = {}
	for _ = 1, FISH_COUNT do
		local at = randomWater()
		local body = at and LobbyFishLooks.Make(holder)
		if at and body then
			local now = os.clock()
			table.insert(fishes, {
				body = body,
				position = at,
				heading = rng:NextNumber(0, 2 * math.pi),
				target = randomWater(at) or at,
				targetUntil = now + rng:NextNumber(4, TARGET_SECONDS_MAX),
				nextCheck = now + rng:NextNumber(0, CHECK_GAP),
				speed = CRUISE_SPEED,
				burstAt = now + rng:NextNumber(0, GLIDE_MAX),
				turnSpeed = 0,
				avoid = 0,
				seed = rng:NextNumber(0, 1000),
				phase = rng:NextNumber(0, 2 * math.pi),
				leapStart = 0,
				leapSeconds = 0,
				leapHeight = 0,
				leapLength = 0,
				leapFrom = at,
				settleStart = 0,
				entryPitch = 0,
			})
		end
	end
	if #fishes == 0 then
		return
	end

	local splashes = LobbyFishLooks.MakeSplashes(holder, SPLASH_POOL)
	local function splashAt(at: Vector3)
		LobbyFishLooks.SplashAt(splashes, Vector3.new(at.X, surfaceNow(), at.Z))
	end

	local nextLeap = os.clock() + rng:NextNumber(LEAP_GAP_MIN, LEAP_GAP_MAX)
	local nextFilter = 0
	local parts: { BasePart } = {}
	local frames: { CFrame } = {}
	RunService.RenderStepped:Connect(function(deltaTime: number)
		local camera = workspace.CurrentCamera
		if not camera or (DOCK - camera.CFrame.Position).Magnitude > SLEEP_DISTANCE then
			return
		end
		local now = os.clock()
		local dt = math.min(deltaTime, 0.1)
		if now >= nextFilter then
			nextFilter = now + FILTER_REFRESH
			refreshFilter(holder)
			if not foam then
				foam = findFoam()
			end
		end
		local surface = surfaceNow()

		if now >= nextLeap then
			nextLeap = now + rng:NextNumber(LEAP_GAP_MIN, LEAP_GAP_MAX)
			local fish = fishes[rng:NextInteger(1, #fishes)]
			if fish.leapSeconds == 0 then
				local length = rng:NextNumber(LEAP_LENGTH_MIN, LEAP_LENGTH_MAX)
				local landing = fish.position + along(fish.heading) * length
				if isWater(landing.X, landing.Z) then
					local height = rng:NextNumber(LEAP_HEIGHT_MIN, LEAP_HEIGHT_MAX)
					fish.leapStart = now
					fish.leapHeight = height
					fish.leapLength = length
					fish.leapSeconds = 2 * math.sqrt(2 * height / GRAVITY)
					fish.leapFrom = fish.position
					splashAt(fish.position)
				end
			end
		end

		table.clear(parts)
		table.clear(frames)
		for _, fish in fishes do
			local y = surface - SINK * fish.body.height
			local pitch = 0
			local stroke = 1
			-- Settling after a leap: deeper, slower, finning gently.
			local depth, noseDown, noseUp, settleStroke, settleSpeed = nil, 0, 0, 1, 1
			if fish.leapSeconds == 0 and fish.settleStart > 0 then
				depth, noseDown, noseUp, settleStroke, settleSpeed = LobbyFishLooks.Settle(now - fish.settleStart)
				if depth then
					y -= depth * LobbyFishLooks.SETTLE_DEPTH
					pitch = fish.entryPitch * noseDown + noseUp
				else
					fish.settleStart = 0
				end
			end
			if fish.leapSeconds > 0 then
				local t = now - fish.leapStart
				local forward = along(fish.heading)
				if t >= fish.leapSeconds then
					fish.leapSeconds = 0
					fish.position = fish.leapFrom + forward * fish.leapLength
					splashAt(fish.position)
					-- In nose-down, as it came down; it settles from here,
					-- carrying some of the leap's speed.
					fish.settleStart = now
					fish.entryPitch =
						math.atan2(-math.sqrt(2 * GRAVITY * fish.leapHeight), fish.leapLength / fish.leapSeconds)
					fish.speed = math.max(fish.speed, fish.leapLength / fish.leapSeconds * 0.5)
				else
					local share = t / fish.leapSeconds
					fish.position = fish.leapFrom + forward * (fish.leapLength * share)
					local rise = math.sqrt(2 * GRAVITY * fish.leapHeight)
					y += rise * t - 0.5 * GRAVITY * t * t
					-- The nose follows the arc: up, then down.
					pitch = math.atan2(rise - GRAVITY * t, fish.leapLength / fish.leapSeconds)
					stroke = LEAP_STROKE
				end
				fish.phase += dt * LEAP_STROKE_HZ * 2 * math.pi
			else
				-- A new target when there or when it has taken too long.
				local toTarget = Vector3.new(fish.target.X - fish.position.X, 0, fish.target.Z - fish.position.Z)
				if toTarget.Magnitude < ARRIVE_DISTANCE or now > fish.targetUntil then
					fish.target = randomWater(fish.position) or randomWater(nil) or fish.position
					fish.targetUntil = now + rng:NextNumber(6, TARGET_SECONDS_MAX)
					toTarget = Vector3.new(fish.target.X - fish.position.X, 0, fish.target.Z - fish.position.Z)
				end
				-- Feel ahead: which way is open.
				if now >= fish.nextCheck then
					fish.nextCheck = now + CHECK_GAP
					local reach = fish.body.length * 0.5 + LOOK_AHEAD
					local function open(turn: number): boolean
						local point = fish.position + along(fish.heading + turn) * reach
						return isClear(point.X, point.Z)
					end
					local ahead = open(0)
					local left = open(WHISKER_ANGLE)
					local right = open(-WHISKER_ANGLE)
					if left and not right then
						fish.avoid = 1
					elseif right and not left then
						fish.avoid = -1
					elseif ahead then
						fish.avoid = 0
					else
						-- Ahead shut, both sides alike: keep the way it was
						-- turning, else pick the side nearer the target.
						if fish.avoid == 0 then
							local cross = along(fish.heading):Cross(toTarget)
							fish.avoid = if cross.Y > 0 then 1 else -1
						end
						if not left then
							-- Boxed in: a new target behind it.
							fish.target = randomWater(fish.position) or fish.position
						end
					end
				end
				-- The heading it wants: the target, wandering a little, or
				-- curving away from what is ahead.
				local want = fish.heading
				if fish.avoid ~= 0 then
					want = fish.heading + fish.avoid * 1.2
				elseif toTarget.Magnitude > 0.01 then
					want = math.atan2(-toTarget.X, -toTarget.Z)
						+ math.noise(fish.seed, now * WANDER_RATE, 1.7) * 2 * WANDER
				end
				local diff = (want - fish.heading + math.pi) % (2 * math.pi) - math.pi
				local wantedTurn = math.clamp(diff * 2, -TURN_RATE, TURN_RATE)
				fish.turnSpeed += (wantedTurn - fish.turnSpeed) * math.min(1, dt * TURN_EASE)
				fish.heading += fish.turnSpeed * dt
				-- Stroke and glide: a burst, then coasting down to cruise;
				-- slower while avoiding.
				if now >= fish.burstAt then
					fish.burstAt = now + rng:NextNumber(GLIDE_MIN, GLIDE_MAX)
					fish.speed = math.max(fish.speed, BURST_SPEED * rng:NextNumber(0.7, 1))
				end
				local cruise = if fish.avoid ~= 0 then CRUISE_SPEED * 0.6 else CRUISE_SPEED
				fish.speed += (cruise - fish.speed) * math.min(1, dt * SPEED_EASE * 0.5)
				local speed = fish.speed * settleSpeed
				local nextPosition = fish.position + along(fish.heading) * (speed * dt)
				-- Never onto the dock, a rock or a pad, even between checks.
				if isWater(nextPosition.X, nextPosition.Z) then
					fish.position = nextPosition
				else
					fish.avoid = if fish.avoid ~= 0 then fish.avoid else 1
				end
				-- Strokes come with speed: strong in a burst, slight in a glide.
				stroke = math.clamp((speed - CRUISE_SPEED * 0.5) / (BURST_SPEED - CRUISE_SPEED * 0.5), 0.35, 1)
					* settleStroke
				fish.phase += dt * math.max(STROKE_HZ_MIN, speed * STROKE_HZ_PER_SPEED) * 2 * math.pi
			end
			local at = Vector3.new(fish.position.X, y, fish.position.Z)
			local root = CFrame.new(at) * CFrame.Angles(0, fish.heading, 0) * CFrame.Angles(pitch, 0, 0)
			table.insert(parts, fish.body.part)
			table.insert(frames, LobbyFishLooks.Frame(fish.body, root, fish.phase, stroke))
		end
		workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
	end)
end

return LobbyDockFishController
