--!strict
--[[
	Module: LobbyFishLooks.lua
	Description:
	The lobby's real fish models (2026-12-21), shared by the fountain, the
	dock and the lake leaps. Not a controller (no Name, so Blitz skips it).

	The models live in ReplicatedStorage.LobbyFishModels (a place edit):
	Koi and Bass, the group's own (2026-12-21: made with Tripo, rigged in
	Blender with a spine of bones Head > Body > Tail1 > Tail2 and a bone
	in each side fin, FinL and FinR; the earlier meshes were other
	creators' and could not bend). Each is 1 stud long and scaled per
	fish.

	The swim is a wave down the spine: Body, Tail1 and Tail2 turn side to
	side, each later and further than the last (WAVE, WAVE_SHARES,
	WAVE_LAG), so a curve runs from the middle to the tail fin; the head
	swings a little the other way (HEAD_COUNTER); the side fins paddle
	(FIN_PADDLE). The stroke's strength eases (STROKE_EASE), so it never
	jumps.

	Make(parent, species?, scale?) clones one (a random species if none),
	anchored, not collidable, queryable or touchable, casting no shadow,
	and parked out of sight. Frame(body, root, phase, strength) poses its
	bones and gives the part's CFrame for a fish frame `root` (-Z
	forward, +Y up).
]]

--[ Roblox Services ]--

local ContentProvider = game:GetService("ContentProvider")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Constants ]--

local FOLDER_NAME = "LobbyFishModels"
local FIND_TIMEOUT = 20

-- Each species: its model name, the turn that makes its mesh face -Z
-- with +Y up (`fix`; the koi's head is at +Z, the bass's at -Z), and its
-- length range (studs).
export type Species = {
	name: string,
	fix: CFrame,
	lengthMin: number,
	lengthMax: number,
}

local SPECIES: { Species } = {
	{
		name = "Koi",
		fix = CFrame.Angles(0, math.pi, 0),
		lengthMin = 1.8,
		lengthMax = 2.4,
	},
	{
		name = "Bass",
		fix = CFrame.identity,
		lengthMin = 1.8,
		lengthMax = 2.4,
	},
}

-- The swim: the tail fin's swing (radians) at full stroke; each spine
-- bone's share of it and how far behind the stroke it runs (radians);
-- the head's counter-swing; the fins' paddle (radians) and its rate
-- against the stroke. The stroke's strength eases toward what is asked
-- by STROKE_EASE a call.
local WAVE = 0.5
local WAVE_SHARES = { Body = 0.3, Tail1 = 0.65, Tail2 = 1 }
local WAVE_LAG = { Body = 0.5, Tail1 = 1.2, Tail2 = 1.9 }
local HEAD_COUNTER = 0.08
local FIN_PADDLE = 0.4
local FIN_RATE = 0.5
local STROKE_EASE = 0.06

-- Splashes (2026-12-21, softened the same day): a few fine droplets
-- thrown up and falling back (DROPS), one faint foam puff (PUFFS), and
-- two rings spreading out (an outer one, then a smaller inner one a beat
-- later).
--
-- RIPPLES (2026-12-21 polish: crisp white outlines read as fake). Each
-- ring is RIPPLE_TEXTURE on a flat part: a soft wave train, a bright
-- crest with a dark trough behind it and two fainter crests following,
-- lit from one side and a little uneven round the ring, so the water
-- stays clear inside. Every ring plays a little differently: turned at
-- random (the light side moves), a touch oval (RING_OVAL), and its size
-- and time varied by RING_VARY. It spreads fast then slows, and fades
-- as it spreads.
local SOFT_TEXTURE = "rbxasset://textures/particles/smoke_main.dds"
local WATER_WHITE = Color3.fromRGB(236, 246, 252)
local DROPS = 7
local PUFFS = 1
-- Rings: each one's start and end width (studs), seconds, delay, and
-- starting see-through.
type RingStyle = { from: number, to: number, seconds: number, delay: number, alpha: number }
local RINGS: { RingStyle } = {
	{ from = 0.4, to = 4, seconds = 1.6, delay = 0, alpha = 0.25 },
	{ from = 0.2, to = 2.3, seconds = 1.3, delay = 0.25, alpha = 0.55 },
}
local RIPPLE_TEXTURE = "rbxassetid://125946658324190"
local RING_OVAL = 0.08
local RING_VARY = 0.2
-- SMOOTH RINGS (2026-12-21: they snapped in and out). A ring fades in
-- over this share of its life instead of appearing at full strength, and
-- it sits this far over the water. Every live ring is stepped each frame
-- (stepRings), riding its pool's surfaceOffset, so bobbing water never
-- swallows it (it was placed once at the spawn-time height and the water
-- rose over it). A ring still playing is never reused.
local RING_FADE_IN = 0.15
local RING_LIFT = 0.04

local PARK = CFrame.new(0, -300, 0)

--[ Types ]--

export type Bend = {
	bone: Bone,
	-- The turn's axis in the bone's own space.
	axis: Vector3,
	share: number,
	lag: number,
}

export type Body = {
	part: BasePart,
	species: Species,
	length: number,
	height: number,
	-- The mesh's turn into fish space.
	fix: CFrame,
	-- The spine's bends, and the fins (nil if the model has none).
	spine: { Bend },
	finLeft: Bend?,
	finRight: Bend?,
	-- The stroke's eased strength.
	stroke: number,
}

export type Ring = {
	part: BasePart,
	decal: Decal,
	-- This play's turn, oval stretch and size and time factors.
	yaw: number,
	oval: number,
	sizeBy: number,
	timeBy: number,
	-- The play under way (active), its style, size, rest spot (at the
	-- water's rest height) and start (os.clock()).
	active: boolean,
	style: RingStyle?,
	scale: number,
	at: Vector3,
	startedAt: number,
}

export type Splash = {
	anchor: BasePart,
	drops: ParticleEmitter,
	puff: ParticleEmitter,
	rings: { Ring },
}

-- `surfaceOffset`: how far the water stands over its rest height now
-- (SetSurfaceOffset; 0 for still water). Its rings ride it.
export type SplashPool = { list: { Splash }, nextIndex: number, surfaceOffset: number }

--[ Module ]--

local LobbyFishLooks = {}

local rng = Random.new()
local folder: Instance? = nil
local looked = false

local function models(): Instance?
	if folder or looked then
		return folder
	end
	looked = true
	folder = ReplicatedStorage:WaitForChild(FOLDER_NAME, FIND_TIMEOUT)
	return folder
end

local function modelOf(name: string): Model?
	local holder = models()
	local model = holder and holder:FindFirstChild(name)
	if model and model:IsA("Model") then
		return model
	end
	return nil
end

-- The bone called `name` under `part`, and the turn axis `axis` (in the
-- part's space) in that bone's own space, at rest.
local function bendOf(part: BasePart, name: string, axis: Vector3, share: number, lag: number): Bend?
	local bone = part:FindFirstChild(name, true)
	if not (bone and bone:IsA("Bone")) then
		return nil
	end
	local world = part.CFrame:VectorToWorldSpace(axis)
	return {
		bone = bone,
		axis = bone.WorldCFrame:VectorToObjectSpace(world).Unit,
		share = share,
		lag = lag,
	}
end

-- The species called `name`, if there is one.
function LobbyFishLooks.Species(name: string): Species?
	for _, species in SPECIES do
		if species.name == name then
			return species
		end
	end
	return nil
end

-- A new fish (parked out of sight), or nil if the models are missing.
-- Yields up to FIND_TIMEOUT the first time, for the models folder.
function LobbyFishLooks.Make(parent: Instance, wanted: Species?, scale: number?): Body?
	local species = wanted or SPECIES[rng:NextInteger(1, #SPECIES)]
	local source = modelOf(species.name)
	if not source then
		return nil
	end
	local model = source:Clone()
	local found = model.PrimaryPart or model:FindFirstChildWhichIsA("BasePart")
	if not found then
		model:Destroy()
		return nil
	end
	local part: BasePart = found
	-- Scale: the model is 1 stud long; this fish is `length`.
	local length = rng:NextNumber(species.lengthMin, species.lengthMax) * (scale or 1)
	local longest = math.max(part.Size.X, part.Size.Y, part.Size.Z)
	model:ScaleTo(model:GetScale() * length / longest)
	part.Name = species.name
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Massless = true
	part.Parent = parent
	model:Destroy()
	-- The bends, read at rest: the spine turns about the part's up, the
	-- fins about its length.
	local up = Vector3.yAxis
	local along = Vector3.zAxis
	local spine: { Bend } = {}
	for _, name in { "Body", "Tail1", "Tail2" } do
		local bend = bendOf(part, name, up, WAVE_SHARES[name], WAVE_LAG[name])
		if bend then
			table.insert(spine, bend)
		end
	end
	local body: Body = {
		part = part,
		species = species,
		length = length,
		height = part.Size.Y,
		fix = species.fix,
		spine = spine,
		finLeft = bendOf(part, "FinL", along, 1, 0),
		finRight = bendOf(part, "FinR", along, -1, 0),
		stroke = 1,
	}
	part.CFrame = PARK
	return body
end

-- The part's CFrame for the fish frame `root`, mid-stroke at `phase`
-- (radians); `strength` 0..1 scales the stroke (0 holds it straight).
function LobbyFishLooks.Frame(body: Body, root: CFrame, phase: number, strength: number): CFrame
	body.stroke += (strength - body.stroke) * STROKE_EASE
	local stroke = body.stroke
	for _, bend in body.spine do
		local angle = math.sin(phase - bend.lag) * WAVE * bend.share * stroke
		bend.bone.Transform = CFrame.fromAxisAngle(bend.axis, angle)
	end
	local paddle = math.sin(phase * FIN_RATE + 1) * FIN_PADDLE * (0.4 + 0.6 * stroke)
	for _, fin in { body.finLeft, body.finRight } do
		if fin then
			fin.bone.Transform = CFrame.fromAxisAngle(fin.axis, paddle * fin.share)
		end
	end
	local counter = -math.sin(phase) * WAVE * HEAD_COUNTER * stroke
	return root * CFrame.Angles(0, counter, 0) * body.fix
end

local function quietPart(name: string, parent: Instance): BasePart
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1
	part.CFrame = PARK
	part.Parent = parent
	return part
end

-- A flat, see-through part with the ripple texture on its top.
local function makeRing(parent: Instance): Ring
	local part = quietPart("SplashRing", parent)
	part.Size = Vector3.new(1, 0.02, 1)
	local decal = Instance.new("Decal")
	decal.Texture = RIPPLE_TEXTURE
	decal.Face = Enum.NormalId.Top
	decal.Transparency = 1
	decal.Parent = part
	return {
		part = part,
		decal = decal,
		yaw = 0,
		oval = 1,
		sizeBy = 1,
		timeBy = 1,
		active = false,
		style = nil,
		scale = 1,
		at = Vector3.zero,
		startedAt = 0,
	}
end

-- Starts one ring spreading from `at` (on the water at rest) in a style,
-- `scale` times its size. Stepped from here on by stepRings.
local function playRing(ring: Ring, style: RingStyle, at: Vector3, scale: number)
	ring.active = true
	ring.style = style
	ring.scale = scale
	ring.at = at
	ring.startedAt = os.clock()
	ring.yaw = rng:NextNumber(0, 2 * math.pi)
	ring.oval = 1 + rng:NextNumber(-RING_OVAL, RING_OVAL)
	ring.sizeBy = 1 + rng:NextNumber(-RING_VARY, RING_VARY)
	ring.timeBy = 1 + rng:NextNumber(-RING_VARY, RING_VARY)
	ring.decal.Transparency = 1
end

-- One frame of a ring: its spread (eased out), its fade (in over
-- RING_FADE_IN, then out as it spreads), its thinning, and its height on
-- the water now. Parked once done.
local function stepRing(ring: Ring, now: number, offset: number)
	local style = ring.style
	if not ring.active or not style then
		return
	end
	local t = now - ring.startedAt - style.delay
	if t < 0 then
		return
	end
	local share = t / (style.seconds * ring.timeBy)
	if share >= 1 then
		ring.active = false
		ring.decal.Transparency = 1
		ring.part.CFrame = PARK
		return
	end
	-- Fast at first, slowing (a cubic ease out); fading as it spreads,
	-- most of it in the second half.
	local spread = 1 - (1 - share) ^ 3
	local appear = math.min(share / RING_FADE_IN, 1)
	appear = appear * appear * (3 - 2 * appear)
	local fade = 1 - share * share
	local width = (style.from + (style.to - style.from) * spread) * ring.scale * ring.sizeBy
	ring.part.Size = Vector3.new(width * ring.oval, 0.02, width / ring.oval)
	ring.part.CFrame = CFrame.new(ring.at.X, ring.at.Y + offset + RING_LIFT, ring.at.Z) * CFrame.Angles(0, ring.yaw, 0)
	ring.decal.Transparency = 1 - (1 - style.alpha) * appear * fade
end

-- Every pool made, and the one per-frame step that drives their rings.
local pools: { SplashPool } = {}
local stepping: RBXScriptConnection? = nil
local function stepRings()
	local now = os.clock()
	for _, pool in pools do
		for _, splash in pool.list do
			for _, ring in splash.rings do
				stepRing(ring, now, pool.surfaceOffset)
			end
		end
	end
end

-- The splash to use next: the next one round whose rings are all done,
-- else the one that started longest ago (never a ring mid-play when a
-- free one exists).
local function nextSplash(pool: SplashPool): Splash
	local count = #pool.list
	local oldest, oldestAt = pool.list[pool.nextIndex], math.huge
	for step = 0, count - 1 do
		local index = (pool.nextIndex + step - 1) % count + 1
		local splash = pool.list[index]
		local busy = false
		local startedAt = math.huge
		for _, ring in splash.rings do
			busy = busy or ring.active
			startedAt = math.min(startedAt, ring.startedAt)
		end
		if not busy then
			pool.nextIndex = index % count + 1
			return splash
		end
		if startedAt < oldestAt then
			oldest, oldestAt = splash, startedAt
		end
	end
	return oldest
end

-- `count` splashes to reuse in turn.
function LobbyFishLooks.MakeSplashes(parent: Instance, count: number): SplashPool
	local list: { Splash } = {}
	for _ = 1, count do
		local anchor = quietPart("SplashAnchor", parent)
		anchor.Size = Vector3.one * 0.2
		-- Droplets: small soft dots thrown up and falling back.
		local drops = Instance.new("ParticleEmitter")
		drops.Enabled = false
		drops.Texture = SOFT_TEXTURE
		drops.Color = ColorSequence.new(WATER_WHITE)
		drops.Size = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.11, 0.04),
			NumberSequenceKeypoint.new(0.6, 0.08, 0.03),
			NumberSequenceKeypoint.new(1, 0.02),
		})
		drops.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.25),
			NumberSequenceKeypoint.new(0.75, 0.45),
			NumberSequenceKeypoint.new(1, 1),
		})
		drops.Lifetime = NumberRange.new(0.4, 0.75)
		drops.Speed = NumberRange.new(2.2, 5)
		drops.SpreadAngle = Vector2.new(40, 40)
		drops.Acceleration = Vector3.new(0, -24, 0)
		drops.Drag = 0.4
		drops.LightEmission = 0.1
		drops.LightInfluence = 0.6
		drops.EmissionDirection = Enum.NormalId.Top
		drops.Parent = anchor
		-- Foam: a few soft puffs spreading low over the water.
		local puff = Instance.new("ParticleEmitter")
		puff.Enabled = false
		puff.Texture = SOFT_TEXTURE
		puff.Color = ColorSequence.new(WATER_WHITE)
		puff.Size = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.3),
			NumberSequenceKeypoint.new(1, 1),
		})
		puff.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.7),
			NumberSequenceKeypoint.new(1, 1),
		})
		puff.Lifetime = NumberRange.new(0.35, 0.55)
		puff.Speed = NumberRange.new(0.2, 0.6)
		puff.SpreadAngle = Vector2.new(80, 80)
		puff.Drag = 3
		puff.LightInfluence = 0.6
		puff.Rotation = NumberRange.new(0, 360)
		puff.EmissionDirection = Enum.NormalId.Top
		puff.Parent = anchor
		-- The rings.
		local rings: { Ring } = {}
		for _ in RINGS do
			table.insert(rings, makeRing(parent))
		end
		table.insert(list, { anchor = anchor, drops = drops, puff = puff, rings = rings })
	end
	local pool: SplashPool = { list = list, nextIndex = 1, surfaceOffset = 0 }
	table.insert(pools, pool)
	if not stepping then
		stepping = RunService.RenderStepped:Connect(stepRings)
		local first = list[1]
		if first then
			task.spawn(function()
				ContentProvider:PreloadAsync({ first.rings[1].decal })
			end)
		end
	end
	return pool
end

-- How far the water stands over its rest height now (bobbing water): the
-- pool's rings and splashes ride it. Give their spots at the REST height.
function LobbyFishLooks.SetSurfaceOffset(pool: SplashPool, offset: number)
	pool.surfaceOffset = offset
end

-- A splash on the water at `at` (its Y is the surface at rest).
function LobbyFishLooks.SplashAt(pool: SplashPool, at: Vector3)
	local splash = nextSplash(pool)
	splash.anchor.CFrame = CFrame.new(at + Vector3.new(0, pool.surfaceOffset, 0))
	splash.drops:Emit(DROPS)
	splash.puff:Emit(PUFFS)
	for index, style in RINGS do
		playRing(splash.rings[index], style, at, 1)
	end
end

-- Only rings (no droplets), `scale` times the splash's size: a drip or
-- a fish nosing the surface.
function LobbyFishLooks.RippleAt(pool: SplashPool, at: Vector3, scale: number)
	local splash = nextSplash(pool)
	for index, style in RINGS do
		playRing(splash.rings[index], style, at, scale)
	end
end

-- The soft wave-train texture the rings use (see RIPPLE_TEXTURE).
LobbyFishLooks.RIPPLE_TEXTURE = RIPPLE_TEXTURE

-- Settling after a leap (2026-12-21: fish snapped from the splash
-- straight back into swimming). Back in the water a fish carries on
-- down, slowing (SETTLE_DIVE s), hangs a moment, barely finning
-- (SETTLE_HOVER s), then rises back to its depth and swims on
-- (SETTLE_RISE s). Settle(t), t the seconds since it went in, gives how
-- far under its depth it is (a share of SETTLE_DEPTH studs), how much of
-- its nose-down entry pitch is left (0..1), a little nose-up while it
-- rises (radians), its stroke (0..1 of a full swim) and its speed (a
-- share of its swim); nil once it is done.
local SETTLE_DIVE = 0.4
local SETTLE_HOVER = 0.55
local SETTLE_RISE = 1.1
local SETTLE_RISE_PITCH = 0.12
local SETTLE_HOVER_STROKE = 0.25
local SETTLE_HOVER_SPEED = 0.3
LobbyFishLooks.SETTLE_DEPTH = 0.7
LobbyFishLooks.SETTLE_SECONDS = SETTLE_DIVE + SETTLE_HOVER + SETTLE_RISE
-- When the rise starts (seconds in).
LobbyFishLooks.SETTLE_RISE_AT = SETTLE_DIVE + SETTLE_HOVER

local function smooth(t: number): number
	t = math.clamp(t, 0, 1)
	return t * t * (3 - 2 * t)
end

function LobbyFishLooks.Settle(t: number): (number?, number, number, number, number)
	if t < 0 or t >= LobbyFishLooks.SETTLE_SECONDS then
		return nil, 0, 0, 1, 1
	end
	local depth, rising = 0, 0
	if t < SETTLE_DIVE then
		local u = 1 - t / SETTLE_DIVE
		depth = 1 - u * u
	elseif t < SETTLE_DIVE + SETTLE_HOVER then
		-- A slow drift while it hangs there.
		depth = 1 + 0.06 * math.sin(math.pi * (t - SETTLE_DIVE) / SETTLE_HOVER)
	else
		rising = (t - SETTLE_DIVE - SETTLE_HOVER) / SETTLE_RISE
		depth = 1 - smooth(rising)
	end
	local noseDown = math.exp(-t * 6)
	local noseUp = math.sin(math.pi * math.clamp(rising, 0, 1)) * SETTLE_RISE_PITCH
	local wake = smooth(rising)
	local stroke = SETTLE_HOVER_STROKE + (1 - SETTLE_HOVER_STROKE) * wake
	-- The leap's speed bleeds off in the dive, then it picks up again.
	local speed = SETTLE_HOVER_SPEED + (1 - SETTLE_HOVER_SPEED) * wake + noseDown * (1 - SETTLE_HOVER_SPEED)
	return depth, noseDown, noseUp, stroke, speed
end

-- Out of sight.
function LobbyFishLooks.Park(body: Body): CFrame
	return PARK * body.fix
end

return LobbyFishLooks
