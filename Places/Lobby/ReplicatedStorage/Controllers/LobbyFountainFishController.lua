--!strict
--[[
	Module: LobbyFountainFishController.lua
	Description:
	Fish in the plaza fountain (2026-12-21), on this client only: the real
	koi and bass models (LobbyFishLooks; FOUNTAIN_SPECIES
	says which). The fountain's water is opaque, so they swim AT the
	surface of its
	lower basin (a ring between INNER_RADIUS and OUTER_RADIUS round the
	stone column), their backs just showing, round and round:

	  * Swim: each fish circles at its own radius and speed (some each
	    way), the radius wandering on smooth noise, its body swinging
	    with the stroke round a point near its head (LobbyFishLooks.Frame),
	    so its tail sweeps.
	  * Leap: every LEAP_GAP_MIN..MAX seconds one koi jumps a short arc
	    along its path and drops back in, with a small splash (a pooled
	    LobbyFishLooks splash) as it leaves and as it lands.

	The fountain itself (2026-12-21) is livened up too:

	  * Bob: its water mesh (WATER_NAME, both basins) rises and falls a
	    little on two slow waves (BOB_*), and the fish ride it.
	  * Jet: a spray from the top of the column falls back into the
	    upper basin, with a fine mist and a few glints. An OUTER jet
	    (2026-12-21) arcs past the upper rim into the lower basin
	    (OUTER_JET_*), foaming and rippling where it lands.
	  * Curtain: water spills over the upper basin's rim all round
	    (CURTAIN_STREAMS streams of streaks) into the lower basin, where
	    it foams (a soft puff at each stream's foot).
	  * Ripples: small rings now and then where the water lands
	    (LobbyFishLooks.RippleAt), from their own pool (RIPPLE_POOL).
	    They ride the bob (LobbyFishLooks.SetSurfaceOffset) and fade in
	    and out (2026-12-21: placed once at the spawn-time height, the
	    bobbing water rose over them and they snapped in and out).

	The fish are anchored, not collidable, queryable or touchable, cast no
	shadow, and move in one BulkMoveTo a frame. Nothing moves (and the
	spray stops) while the camera is farther than SLEEP_DISTANCE from the
	fountain.
]]

--[ Roblox Services ]--

local RunService = game:GetService("RunService")

--[ Dependencies ]--

local LobbyFishLooks = require(script.Parent.LobbyFishLooks)

--[ Constants ]--

local FOLDER_NAME = "LobbyFountainFish"

-- The fountain: its centre, its lower basin's water height, and the ring
-- of water round the column (studs; measured 2026-12-21: water from 5 to
-- 10.5 out, at y 28.12).
local CENTRE = Vector3.new(524, 0, -115)
local SURFACE_Y = 28.12
local INNER_RADIUS = 6
local OUTER_RADIUS = 9.6
-- How far the body's middle sits under the surface (its back shows).
-- (A share of each fish's height, 2026-12-21: rigged fish of any size.)
-- (0: the body's middle at the surface, 2026-12-21, so they show.)
local SINK = 0

-- The fish (one each, in this order) and their size against their usual
-- length; their swim speed (studs a second) and how far their radius
-- wanders.
local FOUNTAIN_SPECIES = { "Koi", "Koi", "Koi", "Bass" }
local FOUNTAIN_SCALE = 0.8
local SPEED_MIN = 1.4
local SPEED_MAX = 2.4
local RADIUS_WANDER = 1
local WANDER_RATE = 0.15
-- Stroke rate (Hz); faster, and a little weaker, in a leap.
local STROKE_HZ = 1.6
local LEAP_STROKE_HZ = 3
local LEAP_STROKE = 0.6

-- Leaps: seconds between, height and length (studs), gravity.
local LEAP_GAP_MIN = 4
local LEAP_GAP_MAX = 9
local LEAP_HEIGHT_MIN = 1.2
local LEAP_HEIGHT_MAX = 2.2
local GRAVITY = 30

-- Splashes reused in turn (LobbyFishLooks.SplashAt and RippleAt).
local SPLASH_POOL = 6

-- The fountain's shape (measured 2026-12-21): the column's top, the
-- upper basin's water (out to UPPER_RADIUS) and its rim's lip.
local WATER_NAME = "SM_Fountain_001B__MI_Water"
local FIND_TIMEOUT = 20
local COLUMN_TOP_Y = 39.9
local UPPER_SURFACE_Y = 35.96
local UPPER_RADIUS = 4.6
local RIM_RADIUS = 5.05
local RIM_Y = 36.6
-- Bob: two waves (studs, radians a second) added together.
local BOB_A = 0.07
local BOB_A_RATE = 1.1
local BOB_B = 0.035
local BOB_B_RATE = 2.3
-- The curtain: streams round the rim, each a streak emitter.
local CURTAIN_STREAMS = 18
-- Ripples: seconds between, their size against a splash's, and how
-- many are kept to reuse (their own pool, apart from the leaps').
local RIPPLE_GAP_MIN = 0.2
local RIPPLE_GAP_MAX = 0.55
local RIPPLE_SCALE = 0.45
local RIPPLE_POOL = 14
-- Where a ripple lands: the upper basin (the inner jet), the curtain's
-- foot, or the outer jet's landing ring in the lower basin (its odds).
local RIPPLE_UPPER_ODDS = 0.3
local RIPPLE_OUTER_ODDS = 0.35
-- The outer jet (2026-12-21): OUTER_JET_STREAMS sprays round the column's
-- top, each tilted OUTER_JET_TILT degrees out from straight up, fast
-- enough to clear the upper rim and land OUTER_JET_LAND_MIN..MAX studs out
-- in the lower basin (OUTER_JET_SECONDS in the air).
local OUTER_JET_STREAMS = 10
local OUTER_JET_TILT = 42
local OUTER_JET_SPEED_MIN = 9.5
local OUTER_JET_SPEED_MAX = 10.5
local OUTER_JET_GRAVITY = 26
local OUTER_JET_SECONDS_MIN = 1.24
local OUTER_JET_SECONDS_MAX = 1.32
local OUTER_JET_LAND_MIN = 7
local OUTER_JET_LAND_MAX = 8.8

local SOFT_TEXTURE = "rbxasset://textures/particles/smoke_main.dds"
local WATER_WHITE = Color3.fromRGB(232, 244, 252)

-- The koi rest while the camera is farther than this from the fountain.
local SLEEP_DISTANCE = 150

--[ Types ]--

type Koi = {
	body: LobbyFishLooks.Body,
	-- Where on the ring (radians), which way (1 or -1), speed (studs/s),
	-- its own radius and noise seed.
	angle: number,
	turn: number,
	speed: number,
	radius: number,
	seed: number,
	phase: number,
	-- A leap: its start (os.clock()), length (s) and height, or 0 when
	-- swimming.
	leapStart: number,
	leapSeconds: number,
	leapHeight: number,
}

--[ Controller ]--

local LobbyFountainFishController = {
	Name = "LobbyFountainFishController",
}

local rng = Random.new()

--[ Helpers ]--

-- The water's rise over its rest height at `now` (studs).
local function bobAt(now: number): number
	return math.sin(now * BOB_A_RATE) * BOB_A + math.sin(now * BOB_B_RATE + 1.7) * BOB_B
end

-- The fountain's water mesh, or nil after FIND_TIMEOUT seconds.
local function findWater(): BasePart?
	local deadline = os.clock() + FIND_TIMEOUT
	repeat
		local map = workspace:FindFirstChild("IgnoreInstances")
		local found = map and map:FindFirstChild(WATER_NAME, true)
		if found and found:IsA("BasePart") then
			return found
		end
		task.wait(1)
	until os.clock() > deadline
	return nil
end

local function emitter(parent: Instance): ParticleEmitter
	local emit = Instance.new("ParticleEmitter")
	emit.Texture = SOFT_TEXTURE
	emit.Color = ColorSequence.new(WATER_WHITE)
	emit.LightEmission = 0.05
	emit.LightInfluence = 0.7
	emit.Parent = parent
	return emit
end

-- The jet, the curtain and its foam; returns its emitters.
local function buildSpray(holder: Instance): { ParticleEmitter }
	local host = Instance.new("Part")
	host.Name = "FountainSpray"
	host.Anchored = true
	host.CanCollide = false
	host.CanQuery = false
	host.CanTouch = false
	host.CastShadow = false
	host.Transparency = 1
	host.Size = Vector3.one * 0.2
	host.CFrame = CFrame.new(CENTRE.X, COLUMN_TOP_Y, CENTRE.Z)
	host.Parent = holder
	local list: { ParticleEmitter } = {}

	-- The jet: up a little from the column's top, falling round it.
	local top = Instance.new("Attachment")
	top.Parent = host
	local jet = emitter(top)
	jet.EmissionDirection = Enum.NormalId.Top
	jet.Rate = 70
	jet.Lifetime = NumberRange.new(0.9, 1.15)
	jet.Speed = NumberRange.new(5.5, 7)
	jet.SpreadAngle = Vector2.new(24, 24)
	jet.Acceleration = Vector3.new(0, -26, 0)
	jet.Orientation = Enum.ParticleOrientation.VelocityParallel
	jet.Squash = NumberSequence.new(-0.8)
	jet.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.1),
		NumberSequenceKeypoint.new(1, 0.14),
	})
	jet.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.35),
		NumberSequenceKeypoint.new(0.8, 0.5),
		NumberSequenceKeypoint.new(1, 1),
	})
	table.insert(list, jet)
	local mist = emitter(top)
	mist.EmissionDirection = Enum.NormalId.Top
	mist.Rate = 6
	mist.Lifetime = NumberRange.new(1.2, 1.8)
	mist.Speed = NumberRange.new(0.6, 1.4)
	mist.SpreadAngle = Vector2.new(60, 60)
	mist.Acceleration = Vector3.new(0, -1, 0)
	mist.Rotation = NumberRange.new(0, 360)
	mist.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.6),
		NumberSequenceKeypoint.new(1, 2),
	})
	mist.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.85),
		NumberSequenceKeypoint.new(1, 1),
	})
	table.insert(list, mist)
	-- Glints: a few bright specks catching the light in the spray.
	local glint = emitter(top)
	glint.EmissionDirection = Enum.NormalId.Top
	glint.Rate = 14
	glint.Lifetime = NumberRange.new(0.6, 0.9)
	glint.Speed = NumberRange.new(5, 7)
	glint.SpreadAngle = Vector2.new(30, 30)
	glint.Acceleration = Vector3.new(0, -26, 0)
	glint.LightEmission = 1
	glint.LightInfluence = 0
	glint.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.07),
		NumberSequenceKeypoint.new(0.5, 0.1),
		NumberSequenceKeypoint.new(1, 0),
	})
	glint.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.3),
		NumberSequenceKeypoint.new(1, 1),
	})
	table.insert(list, glint)

	-- The outer jet: sprays tilted out round the top, arcing past the
	-- upper rim into the lower basin, with foam where each lands.
	for index = 1, OUTER_JET_STREAMS do
		local angle = (index - 0.5) / OUTER_JET_STREAMS * 2 * math.pi
		local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
		local origin = Vector3.new(CENTRE.X, COLUMN_TOP_Y, CENTRE.Z)
		local nozzle = Instance.new("Attachment")
		nozzle.WorldCFrame = CFrame.lookAt(origin, origin + out) * CFrame.Angles(-math.rad(OUTER_JET_TILT), 0, 0)
		nozzle.Parent = host
		local arc = emitter(nozzle)
		arc.EmissionDirection = Enum.NormalId.Top
		arc.Rate = 16
		arc.Lifetime = NumberRange.new(OUTER_JET_SECONDS_MIN, OUTER_JET_SECONDS_MAX)
		arc.Speed = NumberRange.new(OUTER_JET_SPEED_MIN, OUTER_JET_SPEED_MAX)
		arc.SpreadAngle = Vector2.new(6, 6)
		arc.Acceleration = Vector3.new(0, -OUTER_JET_GRAVITY, 0)
		arc.Orientation = Enum.ParticleOrientation.VelocityParallel
		arc.Squash = NumberSequence.new(-0.9)
		arc.LightEmission = 0.15
		arc.Size = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.09),
			NumberSequenceKeypoint.new(1, 0.15),
		})
		arc.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.4),
			NumberSequenceKeypoint.new(0.9, 0.5),
			NumberSequenceKeypoint.new(1, 1),
		})
		table.insert(list, arc)

		local land = (OUTER_JET_LAND_MIN + OUTER_JET_LAND_MAX) / 2
		local splashFoot = Instance.new("Attachment")
		splashFoot.WorldPosition = Vector3.new(CENTRE.X, SURFACE_Y + 0.05, CENTRE.Z) + out * land
		splashFoot.Parent = host
		local landing = emitter(splashFoot)
		landing.EmissionDirection = Enum.NormalId.Top
		landing.Rate = 3
		landing.Lifetime = NumberRange.new(0.5, 0.8)
		landing.Speed = NumberRange.new(0.3, 0.8)
		landing.SpreadAngle = Vector2.new(55, 55)
		landing.Drag = 2
		landing.Rotation = NumberRange.new(0, 360)
		landing.Size = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.35),
			NumberSequenceKeypoint.new(1, 1),
		})
		landing.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.75),
			NumberSequenceKeypoint.new(1, 1),
		})
		table.insert(list, landing)
	end

	-- The curtain: a stream at each point round the rim, spilling
	-- outward and falling to the lower basin; foam where it lands.
	local drop = RIM_Y - SURFACE_Y
	for index = 1, CURTAIN_STREAMS do
		local angle = (index - 0.5) / CURTAIN_STREAMS * 2 * math.pi
		local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
		local lip = Vector3.new(CENTRE.X, RIM_Y, CENTRE.Z) + out * RIM_RADIUS
		local spill = Instance.new("Attachment")
		spill.WorldCFrame = CFrame.lookAt(lip, lip + out)
		spill.Parent = host
		local stream = emitter(spill)
		stream.EmissionDirection = Enum.NormalId.Front
		stream.Rate = 9
		stream.Lifetime = NumberRange.new(math.sqrt(2 * drop / 30) * 0.95)
		stream.Speed = NumberRange.new(0.5, 0.9)
		stream.SpreadAngle = Vector2.new(9, 4)
		stream.Acceleration = Vector3.new(0, -30, 0)
		stream.Orientation = Enum.ParticleOrientation.VelocityParallel
		stream.Squash = NumberSequence.new({
			NumberSequenceKeypoint.new(0, -0.4),
			NumberSequenceKeypoint.new(1, -1.6),
		})
		stream.Size = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.16),
			NumberSequenceKeypoint.new(1, 0.22),
		})
		stream.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.4),
			NumberSequenceKeypoint.new(0.85, 0.5),
			NumberSequenceKeypoint.new(1, 1),
		})
		table.insert(list, stream)

		local foot = Instance.new("Attachment")
		foot.WorldPosition = Vector3.new(CENTRE.X, SURFACE_Y + 0.05, CENTRE.Z) + out * (RIM_RADIUS + 0.45)
		foot.Parent = host
		local foam = emitter(foot)
		foam.EmissionDirection = Enum.NormalId.Top
		foam.Rate = 2.5
		foam.Lifetime = NumberRange.new(0.6, 0.9)
		foam.Speed = NumberRange.new(0.3, 0.7)
		foam.SpreadAngle = Vector2.new(50, 50)
		foam.Drag = 2
		foam.Rotation = NumberRange.new(0, 360)
		foam.Size = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.4),
			NumberSequenceKeypoint.new(1, 1.1),
		})
		foam.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.7),
			NumberSequenceKeypoint.new(1, 1),
		})
		table.insert(list, foam)
	end
	return list
end

--[ Lifecycle ]--

function LobbyFountainFishController.Start(_self: typeof(LobbyFountainFishController))
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace
	local koi: { Koi } = {}
	for _, name in FOUNTAIN_SPECIES do
		local species = LobbyFishLooks.Species(name)
		-- Yields (once) until the models folder is there.
		local body = species and LobbyFishLooks.Make(holder, species, FOUNTAIN_SCALE)
		if body then
			table.insert(koi, {
				body = body,
				angle = rng:NextNumber(0, 2 * math.pi),
				turn = if rng:NextNumber() < 0.5 then 1 else -1,
				speed = rng:NextNumber(SPEED_MIN, SPEED_MAX),
				radius = rng:NextNumber(INNER_RADIUS + 0.6, OUTER_RADIUS - 0.6),
				seed = rng:NextNumber(0, 1000),
				phase = rng:NextNumber(0, 2 * math.pi),
				leapStart = 0,
				leapSeconds = 0,
				leapHeight = 0,
			})
		end
	end
	if #koi == 0 then
		return
	end
	local splashes = LobbyFishLooks.MakeSplashes(holder, SPLASH_POOL)
	local ripples = LobbyFishLooks.MakeSplashes(holder, RIPPLE_POOL)
	local bob = 0
	-- At the water's REST height: the pools add the bob (SetSurfaceOffset).
	local function splashAt(at: Vector3)
		LobbyFishLooks.SplashAt(splashes, Vector3.new(at.X, SURFACE_Y, at.Z))
	end

	-- The fountain: its water (bobbed from its rest) and spray.
	local water = findWater()
	local waterRest = water and water.CFrame
	local spray = buildSpray(holder)
	local awake = true
	local nextRipple = 0

	local nextLeap = os.clock() + rng:NextNumber(LEAP_GAP_MIN, LEAP_GAP_MAX)
	local parts: { BasePart } = {}
	local frames: { CFrame } = {}
	RunService.RenderStepped:Connect(function(deltaTime: number)
		local camera = workspace.CurrentCamera
		if not camera then
			return
		end
		local eye = camera.CFrame.Position
		local near = (Vector3.new(CENTRE.X, SURFACE_Y, CENTRE.Z) - eye).Magnitude <= SLEEP_DISTANCE
		if near ~= awake then
			awake = near
			for _, emit in spray do
				emit.Enabled = near
			end
		end
		if not near then
			return
		end
		local now = os.clock()
		local dt = math.min(deltaTime, 0.1)

		bob = bobAt(now)
		if water and waterRest then
			water.CFrame = waterRest + Vector3.new(0, bob, 0)
		end
		LobbyFishLooks.SetSurfaceOffset(splashes, bob)
		LobbyFishLooks.SetSurfaceOffset(ripples, bob)
		-- Small rings where the jets and the curtain land.
		if now >= nextRipple then
			nextRipple = now + rng:NextNumber(RIPPLE_GAP_MIN, RIPPLE_GAP_MAX)
			local angle = rng:NextNumber(0, 2 * math.pi)
			local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
			local roll = rng:NextNumber()
			local upper = roll < RIPPLE_UPPER_ODDS
			local radius = if upper
				then rng:NextNumber(1.6, UPPER_RADIUS - 1)
				elseif roll < RIPPLE_UPPER_ODDS + RIPPLE_OUTER_ODDS then rng:NextNumber(
					OUTER_JET_LAND_MIN,
					OUTER_JET_LAND_MAX
				)
				else RIM_RADIUS + rng:NextNumber(0.3, 0.8)
			local y = if upper then UPPER_SURFACE_Y else SURFACE_Y
			LobbyFishLooks.RippleAt(ripples, Vector3.new(CENTRE.X, y, CENTRE.Z) + out * radius, RIPPLE_SCALE)
		end

		if now >= nextLeap then
			nextLeap = now + rng:NextNumber(LEAP_GAP_MIN, LEAP_GAP_MAX)
			local pick = koi[rng:NextInteger(1, #koi)]
			if pick.leapSeconds == 0 then
				local height = rng:NextNumber(LEAP_HEIGHT_MIN, LEAP_HEIGHT_MAX)
				pick.leapStart = now
				pick.leapHeight = height
				pick.leapSeconds = 2 * math.sqrt(2 * height / GRAVITY)
				local x = CENTRE.X + math.cos(pick.angle) * pick.radius
				local z = CENTRE.Z + math.sin(pick.angle) * pick.radius
				splashAt(Vector3.new(x, 0, z))
			end
		end

		table.clear(parts)
		table.clear(frames)
		for _, fish in koi do
			local leaping = fish.leapSeconds > 0
			-- Faster in a leap, so it covers a little ground.
			local speed = if leaping then fish.speed * 2.2 else fish.speed
			local wander = math.noise(fish.seed, now * WANDER_RATE, 0.5) * 2 * RADIUS_WANDER
			local radius = math.clamp(fish.radius + wander, INNER_RADIUS, OUTER_RADIUS)
			fish.angle += fish.turn * speed / radius * dt
			fish.phase += dt * (if leaping then LEAP_STROKE_HZ else STROKE_HZ) * 2 * math.pi

			local x = CENTRE.X + math.cos(fish.angle) * radius
			local z = CENTRE.Z + math.sin(fish.angle) * radius
			-- Along the circle, the way it swims.
			local forward = Vector3.new(-math.sin(fish.angle), 0, math.cos(fish.angle)) * fish.turn
			local y = SURFACE_Y + bob - SINK * fish.body.height
			local pitch = 0
			if leaping then
				local t = now - fish.leapStart
				if t >= fish.leapSeconds then
					fish.leapSeconds = 0
					splashAt(Vector3.new(x, 0, z))
				else
					local rise = math.sqrt(2 * GRAVITY * fish.leapHeight)
					y += rise * t - 0.5 * GRAVITY * t * t
					-- Nose follows the arc: up, then down.
					pitch = math.atan2(rise - GRAVITY * t, speed)
				end
			end
			local at = Vector3.new(x, y, z)
			local root = CFrame.lookAt(at, at + forward) * CFrame.Angles(pitch, 0, 0)
			table.insert(parts, fish.body.part)
			table.insert(
				frames,
				LobbyFishLooks.Frame(fish.body, root, fish.phase, if fish.leapSeconds > 0 then LEAP_STROKE else 1)
			)
		end
		workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
	end)
end

return LobbyFountainFishController
