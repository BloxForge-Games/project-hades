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
-- The outer jet (2026-12-21): rings of sprays round the column's top,
-- each tilted `tilt` degrees out from straight up, fast enough to clear
-- the upper rim and land `land` studs out in the lower basin after
-- `seconds` in the air (worked out for OUTER_JET_GRAVITY). Two rings
-- since 2026-12-21 (the user's call: wider, denser, reaching the lower
-- basin's outer half), then thinned and pulled in a little.
type JetRing = { streams: number, tilt: number, land: number }
local OUTER_JET_RINGS: { JetRing } = {
	{ streams = 10, tilt = 44, land = 8.6 },
	{ streams = 12, tilt = 46, land = 9.6 },
}
-- Thinned 2026-12-21 (36 streams at 20 a second read as rain).
local OUTER_JET_RATE = 9
local OUTER_JET_GRAVITY = 26
-- Natural variation (2026-12-21): each outer stream turns up to
-- JET_ANGLE_JITTER of a step round the ring, tilts up to JET_TILT_JITTER
-- degrees either way, lands up to JET_LAND_JITTER studs nearer or
-- farther (its speed and time aloft worked out to match), and is
-- JET_SIZE_MIN..MAX as thick.
local JET_ANGLE_JITTER = 0.35
local JET_TILT_JITTER = 2
local JET_LAND_JITTER = 0.35
local JET_SIZE_MIN = 0.7
local JET_SIZE_MAX = 1.4
-- Every stream's flow swells and eases: its base rate is scaled by
-- FLOW_MIN..FLOW_MAX at build, then by 1 +- FLOW_PULSE on two slow waves
-- (FLOW_HZ_MIN..MAX), set every FLOW_SECONDS. CURTAIN_TRICKLE_ODDS of the
-- curtain's streams are thin trickles.
local FLOW_MIN = 0.55
local FLOW_MAX = 1.45
local FLOW_PULSE = 0.5
local FLOW_HZ_MIN = 0.25
local FLOW_HZ_MAX = 0.9
local FLOW_SECONDS = 0.1
local CURTAIN_TRICKLE_ODDS = 0.25
-- Drips from under the upper bowl: DRIPS points DRIP_RADIUS_MIN..MAX out,
-- each about DRIP_RATE_MIN..MAX drops a second, falling at DRIP_GRAVITY. The
-- bowl's underside and what is below are found by rays at start.
-- Each drip point lets go of one drop at a time at random (2026-12-21:
-- a steady rate read as robotic): the gap to its next drop is random
-- around 1 / its rate, DRIP_DOUBLE_ODDS of drops are followed quickly by
-- another, and each drop forms a little off the point (DRIP_WANDER).
local DRIPS = 14
local DRIP_RADIUS_MIN = 4.3
local DRIP_RADIUS_MAX = 4.95
local DRIP_RATE_MIN = 0.06
local DRIP_RATE_MAX = 0.3
local DRIP_DOUBLE_ODDS = 0.1
local DRIP_WANDER = 0.12
local DRIP_GRAVITY = 40
-- Where the jets land (studs out), for the ripples.
local OUTER_JET_LAND_MIN = 8.25
local OUTER_JET_LAND_MAX = 9.9

local SOFT_TEXTURE = "rbxasset://textures/particles/smoke_main.dds"
local WATER_WHITE = Color3.fromRGB(232, 244, 252)

-- The koi rest while the camera is farther than this from the fountain.
local SLEEP_DISTANCE = 240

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
	-- Settling after a leap (LobbyFishLooks.Settle): when it went back in
	-- (0 when not settling) and its nose-down pitch then.
	settleStart: number,
	entryPitch: number,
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

-- The place's own rings round the foot of each column
-- (Map...splashparticle1 and 2: flat particles growing slowly out)
-- had a jagged foam texture that read as fake (2026-12-21). They take
-- the soft ripple texture instead, fainter, and a few more of them so
-- the water round each column keeps moving: COLUMN_RING_RATE a second,
-- each living COLUMN_RING_LIFE s.
local COLUMN_RINGS = { "splashparticle1", "splashparticle2" }
local COLUMN_RING_RATE = 0.45
local COLUMN_RING_LIFE = NumberRange.new(4, 6.5)

local function restyleColumnRings()
	local deadline = os.clock() + FIND_TIMEOUT
	local done = 0
	repeat
		local map = workspace:FindFirstChild("IgnoreInstances")
		done = 0
		for _, name in COLUMN_RINGS do
			local part = map and map:FindFirstChild(name, true)
			local rings = part and part:FindFirstChildWhichIsA("ParticleEmitter", true)
			if rings then
				done += 1
				if rings.Texture ~= LobbyFishLooks.RIPPLE_TEXTURE then
					rings.Texture = LobbyFishLooks.RIPPLE_TEXTURE
					rings.Color = ColorSequence.new(Color3.new(1, 1, 1))
					rings.LightEmission = 0
					rings.LightInfluence = 1
					rings.Rate = COLUMN_RING_RATE
					rings.Lifetime = COLUMN_RING_LIFE
					rings.Rotation = NumberRange.new(0, 360)
					rings.RotSpeed = NumberRange.new(-4, 4)
					rings.Transparency = NumberSequence.new({
						NumberSequenceKeypoint.new(0, 1),
						NumberSequenceKeypoint.new(0.12, 0.45),
						NumberSequenceKeypoint.new(0.5, 0.7),
						NumberSequenceKeypoint.new(1, 1),
					})
				end
			end
		end
		if done < #COLUMN_RINGS then
			task.wait(1)
		end
	until done == #COLUMN_RINGS or os.clock() > deadline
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

-- A stream whose flow swells and eases (FLOW_*).
type Flow = { emit: ParticleEmitter, base: number, hzA: number, hzB: number, phaseA: number, phaseB: number }

local function flowOf(emit: ParticleEmitter, base: number): Flow
	return {
		emit = emit,
		base = base,
		hzA = rng:NextNumber(FLOW_HZ_MIN, FLOW_HZ_MAX),
		hzB = rng:NextNumber(FLOW_HZ_MIN, FLOW_HZ_MAX) * 2.3,
		phaseA = rng:NextNumber(0, 2 * math.pi),
		phaseB = rng:NextNumber(0, 2 * math.pi),
	}
end

-- A drip point: its emitter, where it hangs, its rate and next drop.
type Drip = { emit: ParticleEmitter, spot: Attachment, home: Vector3, rate: number, nextAt: number }

-- Seconds to a drip's next drop: random around 1 / `rate`, now and then
-- a quick second drop.
local function dripGap(rate: number): number
	if rng:NextNumber() < DRIP_DOUBLE_ODDS then
		return rng:NextNumber(0.12, 0.35)
	end
	return math.clamp(-math.log(1 - rng:NextNumber() * 0.97) / rate, 0.6, 20)
end

-- A size curve `scale` as thick, each drop a little different.
local function streamSize(start: number, finish: number, scale: number): NumberSequence
	return NumberSequence.new({
		NumberSequenceKeypoint.new(0, start * scale, start * scale * 0.45),
		NumberSequenceKeypoint.new(0.5, (start + finish) * 0.6 * scale, finish * scale * 0.5),
		NumberSequenceKeypoint.new(1, finish * scale, finish * scale * 0.45),
	})
end

-- A streak's stretch (ParticleEmitter.Squash, negative = longer) from
-- `start` to `finish`, each drop up to `spread` longer or shorter, so no
-- two streaks are the same length (2026-12-21).
local function streak(start: number, finish: number, spread: number): NumberSequence
	return NumberSequence.new({
		NumberSequenceKeypoint.new(0, start, spread),
		NumberSequenceKeypoint.new(1, finish, spread),
	})
end

-- Speed and time aloft for a drop leaving `fromY` tilted `tilt` degrees
-- from straight up to land `land` studs out at `toY` (OUTER_JET_GRAVITY).
local function jetFlight(tilt: number, land: number, fromY: number, toY: number): (number, number)
	local up, out = math.cos(math.rad(tilt)), math.sin(math.rad(tilt))
	local seconds = math.sqrt(2 * ((fromY - toY) + up * land / out) / OUTER_JET_GRAVITY)
	return land / (out * seconds), seconds
end

-- The jet, the curtain and its foam, and drips under the bowl; returns
-- its emitters, the streams whose flow pulses and the drip points.
local function buildSpray(holder: Instance): ({ ParticleEmitter }, { Flow }, { Drip })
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
	local flows: { Flow } = {}
	local drips: { Drip } = {}
	-- Each attachment is parented BEFORE its World position is set: set
	-- while unparented, it is taken as relative to the host once parented,
	-- which put every stream twice the host's offset away (2026-12-21).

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
	jet.Squash = streak(-0.5, -1.1, 0.5)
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
	for ringIndex, ring in OUTER_JET_RINGS do
		for index = 1, ring.streams do
			-- Each ring turned half a step from the last, so the streams interleave.
			local step = index - 0.5 + (ringIndex - 1) * 0.5 + rng:NextNumber(-JET_ANGLE_JITTER, JET_ANGLE_JITTER)
			local angle = step / ring.streams * 2 * math.pi
			local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
			local origin = Vector3.new(CENTRE.X, COLUMN_TOP_Y, CENTRE.Z)
			local tilt = ring.tilt + rng:NextNumber(-JET_TILT_JITTER, JET_TILT_JITTER)
			local land = ring.land + rng:NextNumber(-JET_LAND_JITTER, JET_LAND_JITTER)
			local speed, seconds = jetFlight(tilt, land, COLUMN_TOP_Y, SURFACE_Y)
			local thick = rng:NextNumber(JET_SIZE_MIN, JET_SIZE_MAX)
			local nozzle = Instance.new("Attachment")
			nozzle.Parent = host
			nozzle.WorldCFrame = CFrame.lookAt(origin, origin + out) * CFrame.Angles(-math.rad(tilt), 0, 0)
			local arc = emitter(nozzle)
			arc.EmissionDirection = Enum.NormalId.Top
			arc.Rate = OUTER_JET_RATE
			arc.Lifetime = NumberRange.new(seconds * 0.98, seconds * 1.01)
			arc.Speed = NumberRange.new(speed * 0.985, speed * 1.015)
			arc.SpreadAngle = Vector2.new(4, 4)
			arc.Acceleration = Vector3.new(0, -OUTER_JET_GRAVITY, 0)
			arc.Orientation = Enum.ParticleOrientation.VelocityParallel
			arc.Squash = streak(-0.6, -1.2, 0.55)
			arc.LightEmission = 0.15
			arc.Size = streamSize(0.1, 0.17, thick)
			arc.Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 0.4, 0.1),
				NumberSequenceKeypoint.new(0.9, 0.5, 0.1),
				NumberSequenceKeypoint.new(1, 1),
			})
			table.insert(list, arc)
			table.insert(flows, flowOf(arc, OUTER_JET_RATE * rng:NextNumber(FLOW_MIN, FLOW_MAX)))

			local splashFoot = Instance.new("Attachment")
			splashFoot.Parent = host
			splashFoot.WorldPosition = Vector3.new(CENTRE.X, SURFACE_Y + 0.05, CENTRE.Z) + out * land
			local landing = emitter(splashFoot)
			landing.EmissionDirection = Enum.NormalId.Top
			landing.Rate = 3 * thick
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
	end

	-- The curtain: a stream at each point round the rim, spilling
	-- outward and falling to the lower basin; foam where it lands.
	local drop = RIM_Y - SURFACE_Y
	for index = 1, CURTAIN_STREAMS do
		local angle = (index - 0.5) / CURTAIN_STREAMS * 2 * math.pi
		local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
		local lip = Vector3.new(CENTRE.X, RIM_Y, CENTRE.Z) + out * RIM_RADIUS
		local spill = Instance.new("Attachment")
		spill.Parent = host
		spill.WorldCFrame = CFrame.lookAt(lip, lip + out)
		local trickle = rng:NextNumber() < CURTAIN_TRICKLE_ODDS
		local thick = if trickle then rng:NextNumber(0.5, 0.7) else rng:NextNumber(0.8, 1.3)
		local stream = emitter(spill)
		stream.EmissionDirection = Enum.NormalId.Front
		stream.Rate = 9
		stream.Lifetime = NumberRange.new(math.sqrt(2 * drop / 30) * 0.95)
		stream.Speed = if trickle then NumberRange.new(0.2, 0.45) else NumberRange.new(0.5, 1)
		stream.SpreadAngle = Vector2.new(9, 4)
		stream.Acceleration = Vector3.new(0, -30, 0)
		stream.Orientation = Enum.ParticleOrientation.VelocityParallel
		stream.Squash = streak(-0.4, -1.6, 0.6)
		stream.Size = streamSize(0.15, 0.21, thick)
		stream.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.4),
			NumberSequenceKeypoint.new(0.85, 0.5),
			NumberSequenceKeypoint.new(1, 1),
		})
		table.insert(list, stream)
		table.insert(flows, flowOf(stream, (if trickle then 3 else 9) * rng:NextNumber(FLOW_MIN, FLOW_MAX)))

		local foot = Instance.new("Attachment")
		foot.Parent = host
		foot.WorldPosition = Vector3.new(CENTRE.X, SURFACE_Y + 0.05, CENTRE.Z) + out * (RIM_RADIUS + 0.45)
		local foam = emitter(foot)
		foam.EmissionDirection = Enum.NormalId.Top
		foam.Rate = if trickle then 0.8 else 2.5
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

	-- Drips: drops forming under the upper bowl and falling to whatever
	-- is below (rays find both; a point with no bowl above is skipped).
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { holder }
	for _ = 1, DRIPS do
		local angle = rng:NextNumber(0, 2 * math.pi)
		local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
		local at = Vector3.new(CENTRE.X, SURFACE_Y + 0.5, CENTRE.Z)
			+ out * rng:NextNumber(DRIP_RADIUS_MIN, DRIP_RADIUS_MAX)
		local above = workspace:Raycast(at, Vector3.new(0, RIM_Y - SURFACE_Y, 0), params)
		if above then
			local from = above.Position - Vector3.new(0, 0.05, 0)
			local below = workspace:Raycast(from, Vector3.new(0, -(from.Y - SURFACE_Y + 2), 0), params)
			local fall = from.Y - (if below then below.Position.Y else SURFACE_Y)
			local spot = Instance.new("Attachment")
			spot.Parent = host
			spot.WorldPosition = from
			local drip = emitter(spot)
			drip.EmissionDirection = Enum.NormalId.Bottom
			drip.Rate = 0
			drip.Lifetime = NumberRange.new(math.sqrt(2 * math.max(fall, 0.5) / DRIP_GRAVITY))
			drip.Speed = NumberRange.new(0, 0.2)
			drip.Acceleration = Vector3.new(0, -DRIP_GRAVITY, 0)
			drip.Orientation = Enum.ParticleOrientation.VelocityParallel
			drip.Squash = streak(0.3, -1.3, 0.6)
			drip.Size = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 0.05, 0.025),
				NumberSequenceKeypoint.new(0.2, 0.08, 0.035),
				NumberSequenceKeypoint.new(1, 0.09, 0.04),
			})
			drip.Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 0.35),
				NumberSequenceKeypoint.new(0.9, 0.45),
				NumberSequenceKeypoint.new(1, 1),
			})
			local rate = rng:NextNumber(DRIP_RATE_MIN, DRIP_RATE_MAX)
			table.insert(drips, {
				emit = drip,
				spot = spot,
				home = from,
				rate = rate,
				nextAt = os.clock() + rng:NextNumber(0, 1 / rate),
			})
		end
	end
	return list, flows, drips
end

--[ Lifecycle ]--

function LobbyFountainFishController.Start(_self: typeof(LobbyFountainFishController))
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace
	task.spawn(restyleColumnRings)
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
				settleStart = 0,
				entryPitch = 0,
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
	local spray, flows, drips = buildSpray(holder)
	local awake = true
	local nextFlow = 0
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

		-- Drips let go one at a time, at random.
		for _, drip in drips do
			if now >= drip.nextAt then
				drip.nextAt = now + dripGap(drip.rate)
				drip.spot.WorldPosition = drip.home
					+ Vector3.new(
						rng:NextNumber(-DRIP_WANDER, DRIP_WANDER),
						0,
						rng:NextNumber(-DRIP_WANDER, DRIP_WANDER)
					)
				drip.emit:Emit(1)
			end
		end

		-- The streams' flow swells and eases.
		if now >= nextFlow then
			nextFlow = now + FLOW_SECONDS
			for _, flow in flows do
				local wave = math.sin(now * flow.hzA * 2 * math.pi + flow.phaseA) * 0.6
					+ math.sin(now * flow.hzB * 2 * math.pi + flow.phaseB) * 0.4
				flow.emit.Rate = math.max(0, flow.base * (1 + FLOW_PULSE * wave))
			end
		end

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
			-- Settling after one: deeper, slower, finning gently.
			local depth, noseDown, noseUp, settleStroke, settleSpeed = nil, 0, 0, 1, 1
			if not leaping and fish.settleStart > 0 then
				depth, noseDown, noseUp, settleStroke, settleSpeed = LobbyFishLooks.Settle(now - fish.settleStart)
				if not depth then
					fish.settleStart = 0
				end
			end
			-- Faster in a leap, so it covers a little ground.
			local speed = if leaping then fish.speed * 2.2 else fish.speed * settleSpeed
			local wander = math.noise(fish.seed, now * WANDER_RATE, 0.5) * 2 * RADIUS_WANDER
			local radius = math.clamp(fish.radius + wander, INNER_RADIUS, OUTER_RADIUS)
			fish.angle += fish.turn * speed / radius * dt
			fish.phase += dt * (if leaping then LEAP_STROKE_HZ else STROKE_HZ * (0.5 + 0.5 * settleStroke)) * 2 * math.pi

			local x = CENTRE.X + math.cos(fish.angle) * radius
			local z = CENTRE.Z + math.sin(fish.angle) * radius
			-- Along the circle, the way it swims.
			local forward = Vector3.new(-math.sin(fish.angle), 0, math.cos(fish.angle)) * fish.turn
			local y = SURFACE_Y + bob - SINK * fish.body.height
			local pitch = 0
			if depth then
				y -= depth * LobbyFishLooks.SETTLE_DEPTH
				pitch = fish.entryPitch * noseDown + noseUp
			end
			if leaping then
				local t = now - fish.leapStart
				if t >= fish.leapSeconds then
					fish.leapSeconds = 0
					splashAt(Vector3.new(x, 0, z))
					-- In nose-down, as it came down; then it settles.
					fish.settleStart = now
					fish.entryPitch = math.atan2(-math.sqrt(2 * GRAVITY * fish.leapHeight), speed)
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
				LobbyFishLooks.Frame(
					fish.body,
					root,
					fish.phase,
					if fish.leapSeconds > 0 then LEAP_STROKE else settleStroke
				)
			)
		end
		workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
	end)
end

return LobbyFountainFishController
