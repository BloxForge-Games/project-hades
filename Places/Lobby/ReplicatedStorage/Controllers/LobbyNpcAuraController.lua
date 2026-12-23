--!strict
--[[
	Module: LobbyNpcAuraController.lua
	Description:
	Marks the lobby's important NPCs with a quiet ring of light (2026-12-19),
	on this client only: around each one, on an invisible circle
	RING_RADIUS studs out at their feet, two kinds of particle rise.

	  SPARKLES  Small four-point twinkles that drift up slowly, growing in
	            and shrinking out.
	  SPARKS    Slim rising sparks with a round head and a tail that flows
	            behind it, turned along their own motion.
	  GLOW      (2026-12-20) A ring painted on the floor under the
	            particles: a bright rim line with a soft glow, and a
	            gradient that fades inward toward the centre. Steady (it
	            breathed until 2026-12-20, which read as the ring moving).

	BAKED (2026-12-20): the rings are NOT built at run time. They live in
	the place, under workspace.IgnoreInstances.AuraRings (RINGS_FOLDER),
	built once in Studio's edit mode by BakeRings (require a clone of this
	module and call it; it replaces the folder's rings). Re-bake after
	moving a key NPC or a pad, or changing a ring's look. At run time this
	client only drives the sparks: each ring's emitters sit at Rate 0 and
	are emitted by hand from random points on the rim. A ring farther than
	ACTIVE_STUDS from the camera (2026-12-20) emits nothing: the lobby
	camera never shows ground past ~120 studs, and a spark lives at most
	2.4 s, so a ring is busy again well before it comes on screen.

	Everything in a ring takes one tint: the NPC's role colour
	(MinimapData.KEY_NPC_COLORS) or PAD_COLOR (blue) for the queue pads. The particles fade from a paler
	tint to the full one. The particles stay sparse, so the ring reads as
	an outline rather than a cloud. The NPCs are found by a word in their
	model name (MinimapData.KEY_NPC_COLORS) under IgnoreInstances.NPCs.

	The dungeon queue pads (models named PAD_PREFIX..., anywhere under
	IgnoreInstances) get the same ring, sized to enclose the whole pad
	plus PAD_MARGIN, with its rate scaled up by the ring's length so it
	reads as densely as an NPC's.
]]

--[ Roblox Services ]--

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local MinimapData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MinimapData)

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local NPCS_FOLDER_NAME = "NPCs"
local FIND_TIMEOUT_SECONDS = 30
-- The NPCs with rings and their colours: MinimapData.KEY_NPC_COLORS
-- (2026-12-20: shared with the location markers and the minimap).

local RING_RADIUS = 8.5
local PAD_PREFIX = "Heroes_Rock_Platform"
-- A pad's ring circles it just outside its gold trim, which shows out to
-- about 8.5 studs (the pad's box reaches 9.75, a skirt under the plaza;
-- 2026-12-20: sized from the box, neighbouring rings crossed), and
-- PAD_GLOW_LIFT off the plaza so the grass by the left pad does not cover
-- it. Laid level with the pad's top instead, the ring floated and looked
-- shifted.
local PAD_RING_RADIUS = 8.9
local PAD_GLOW_LIFT = 0.3
-- How far below the NPC's pivot to look for the ground.
local GROUND_SEARCH = 12
-- The floor under a ring is uneven (cobbles, 2026-12-20: the glow sank
-- into it). It is sampled at RIM_SAMPLES points round the rim and
-- INNER_SAMPLES halfway in, and the glow sits GLOW_CLEARANCE above the
-- highest; a sample more than MAX_RISE above the centre's floor is
-- furniture (a counter, a step), not floor, and is ignored.
-- 2026-12-20: 0.08 over 32 samples z-fought (cobbles between samples
-- poked through, and 0.05 of air shimmers at camera distance); now a
-- dense grid and a clear gap.
local RIM_SAMPLES = 24
local INNER_SAMPLES = 8
local GRID_SAMPLE_STEP = 0.75
local MAX_RISE = 0.9
local GLOW_CLEARANCE = 0.2
-- The particles rise from the rim only (2026-12-20: a disc emitter
-- scattered some inside), each from a random point on it (2026-12-20:
-- fixed points round the rim read as a pattern), PARTICLE_LIFT above
-- the glow.
local PARTICLE_LIFT = 0.25

-- The light wall (2026-12-20): a smooth band of light rising off the
-- rim and fading out at RAY_HEIGHT, as high as the flares reach, so it
-- reads as one sheet wrapped round the circle (a streak texture read as
-- broken up). RAY_SEGMENTS flat beams, edge to edge, make up the circle.
local RAY_SEGMENTS = 48
local RAY_HEIGHT = 2.5
local RAY_BASE_TRANSPARENCY = 0.35
local RAY_BRIGHTNESS = 1.5
-- Part additive: fully additive light barely shows on the sunlit plaza.
local RAY_LIGHT_EMISSION = 0.5

local PAD_COLOR = Color3.fromRGB(70, 165, 255)
-- How much of the tint a particle starts with (the rest is white).
local PALE_TINT = 0.85
-- Below 1 so additive blending does not wash the tint out to white.
local PARTICLE_LIGHT_EMISSION = 0.6

-- White ring texture (tinted per ring): the rim line sits GLOW_RIM of the
-- way from the centre to the image's edge, so the floor part is sized for
-- the line to land on the particle ring.
local GLOW_TEXTURE = "rbxassetid://90228493044086"
local GLOW_RIM = 0.94
local GLOW_THICKNESS = 0.05
local GLOW_TRANSPARENCY = 0.1
-- Decal colours above 1 draw brighter than the texture (and catch the
-- bloom), so the rim reads as light.
local GLOW_BOOST = 1.5
-- Where the baked rings live, and the attributes each ring carries.
local RINGS_FOLDER_NAME = "AuraRings"
local RADIUS_ATTRIBUTE = "AuraRadius"

-- The image behind decal 116290686365645.
local SPARKLE_TEXTURE = "rbxassetid://93438777054599"
local SPARKLE_RATE = 4
local SPARKLE_LIFETIME = NumberRange.new(1.4, 2.4)
local SPARKLE_SPEED = NumberRange.new(0.4, 1.2)
local SPARKLE_SIZE = 0.45

local SPARK_TEXTURE = "rbxassetid://81466653170252"
-- Up from 1.6, then 3, then 6 (2026-12-20: more flares).
-- Short flares (2026-12-20: 10 a second rising 5 studs was too much):
-- they reach about RAY_HEIGHT.
-- More, longer-lived and a little higher (2026-12-21: hard to see past
-- the ring's glow): 7 a second (was 4), living 1.1-1.6 s (was 0.7-1.1)
-- at 2-2.8 studs a second (was 1.6-2.4), so they climb ~3 studs, a bit
-- bigger and more solid. Set on the baked emitters at run time
-- (applySparkLook), so no re-bake is needed.
local SPARK_RATE = 7
local SPARK_LIFETIME = NumberRange.new(1.1, 1.6)
local SPARK_SPEED = NumberRange.new(2, 2.8)
local SPARK_SIZE = 0.6
local SPARK_SQUASH = -0.9

local WHITE = Color3.new(1, 1, 1)

-- Rings whose rim is farther than this from the camera are not emitted
-- (2026-12-20; see the header).
local ACTIVE_STUDS = 150

--[ Types ]--

-- A ring's particles: emitted by hand from a random rim point (spawn is
-- moved before each), `rate` a second each.
type Spray = {
	ring: Model,
	spawn: Attachment,
	-- The ring's centre (it is baked and anchored, 2026-12-20).
	center: Vector3,
	radius: number,
	sparkles: ParticleEmitter,
	sparks: ParticleEmitter,
	sparkleRate: number,
	sparkRate: number,
	sparkleDue: number,
	sparkDue: number,
}

--[ Controller ]--

local LobbyNpcAuraController = {
	Name = "LobbyNpcAuraController",
}

--[ State ]--

local sprays: { Spray } = {}

--[ Helpers ]--

-- The ring colour for an NPC with a ring, else nil.
local function roleColor(name: string): Color3?
	return MinimapData.keyNpcColor(name)
end

-- `list` plus the per-player invisible baseplates folder, if any
-- (2026-12-21: IgnoreListService's mouse plates, ~130 studs wide at each
-- player's feet, are not floor). Looked up per ray, as it is made after
-- join.
local function withBaseplates(list: { Instance }): { Instance }
	local plates = workspace:FindFirstChild("PlayerBaseplates")
	if plates then
		table.insert(list, plates)
	end
	return list
end

-- The ground under the NPC, or its pivot height less a typical hip height.
local function groundUnder(npc: Model): Vector3
	local pivot = npc:GetPivot().Position
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = withBaseplates({ npc })
	local hit = workspace:Raycast(pivot, Vector3.new(0, -GROUND_SEARCH, 0), params)
	if hit then
		return hit.Position
	end
	return pivot - Vector3.new(0, 3, 0)
end

local function tintSequence(tint: Color3): ColorSequence
	return ColorSequence.new(WHITE:Lerp(tint, PALE_TINT), tint)
end

local function newSparkles(tint: Color3): ParticleEmitter
	local emitter = Instance.new("ParticleEmitter")
	emitter.Name = "AuraSparkles"
	emitter.Texture = SPARKLE_TEXTURE
	emitter.Color = tintSequence(tint)
	emitter.LightEmission = PARTICLE_LIGHT_EMISSION
	emitter.LightInfluence = 0
	emitter.Rate = SPARKLE_RATE
	emitter.Lifetime = SPARKLE_LIFETIME
	emitter.Speed = SPARKLE_SPEED
	emitter.SpreadAngle = Vector2.new(12, 12)
	emitter.Drag = 0.6
	emitter.Acceleration = Vector3.new(0, 0.6, 0)
	emitter.Rotation = NumberRange.new(0, 360)
	emitter.RotSpeed = NumberRange.new(-40, 40)
	emitter.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0),
		NumberSequenceKeypoint.new(0.3, SPARKLE_SIZE),
		NumberSequenceKeypoint.new(0.6, SPARKLE_SIZE * 0.7),
		NumberSequenceKeypoint.new(1, 0),
	})
	emitter.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1),
		NumberSequenceKeypoint.new(0.2, 0.1),
		NumberSequenceKeypoint.new(0.75, 0.3),
		NumberSequenceKeypoint.new(1, 1),
	})
	return emitter
end

-- A spark's motion, size and fade (also laid over the baked emitters).
local function applySparkLook(emitter: ParticleEmitter)
	emitter.Lifetime = SPARK_LIFETIME
	emitter.Speed = SPARK_SPEED
	emitter.SpreadAngle = Vector2.new(6, 6)
	emitter.Drag = 0.4
	-- The tail is the texture's lower 7/8, so the particle is tall.
	emitter.Squash = NumberSequence.new(SPARK_SQUASH)
	emitter.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0),
		NumberSequenceKeypoint.new(0.12, SPARK_SIZE),
		NumberSequenceKeypoint.new(0.75, SPARK_SIZE * 0.9),
		NumberSequenceKeypoint.new(1, 0),
	})
	emitter.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1),
		NumberSequenceKeypoint.new(0.12, 0),
		NumberSequenceKeypoint.new(0.75, 0.2),
		NumberSequenceKeypoint.new(1, 1),
	})
end

local function newSparks(tint: Color3): ParticleEmitter
	local emitter = Instance.new("ParticleEmitter")
	emitter.Name = "AuraSparks"
	emitter.Texture = SPARK_TEXTURE
	emitter.Color = tintSequence(tint)
	emitter.LightEmission = PARTICLE_LIGHT_EMISSION
	emitter.LightInfluence = 0
	emitter.Orientation = Enum.ParticleOrientation.VelocityParallel
	emitter.Rate = SPARK_RATE
	applySparkLook(emitter)
	return emitter
end

local function invisiblePart(name: string, size: Vector3, cframe: CFrame): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Transparency = 1
	part.Size = size
	part.CFrame = cframe
	return part
end

-- The height to lay a ring's glow at: just above the highest floor under
-- its rim and halfway in (see MAX_RISE), ignoring `exclude`.
local function floorTop(ground: Vector3, radius: number, exclude: { Instance }): number
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local ignored = withBaseplates(table.clone(exclude))
	params.FilterDescendantsInstances = ignored
	local top = ground.Y
	local function sample(offset: Vector3)
		local from = ground + offset + Vector3.new(0, MAX_RISE + 2, 0)
		-- Invisible parts are not floor (2026-12-20: the per-player
		-- baseplate above the cobbles lifted a glow 0.6 studs).
		for _ = 1, 4 do
			local hit = workspace:Raycast(from, Vector3.new(0, -(MAX_RISE + 4), 0), params)
			if not hit then
				return
			end
			if hit.Instance.Transparency >= 0.99 then
				table.insert(ignored, hit.Instance)
				params.FilterDescendantsInstances = ignored
				continue
			end
			if hit.Position.Y <= ground.Y + MAX_RISE then
				top = math.max(top, hit.Position.Y)
			end
			return
		end
	end
	for index = 1, RIM_SAMPLES do
		local angle = index / RIM_SAMPLES * math.pi * 2
		sample(Vector3.new(math.cos(angle), 0, math.sin(angle)) * radius)
	end
	for index = 1, INNER_SAMPLES do
		local angle = (index + 0.5) / INNER_SAMPLES * math.pi * 2
		sample(Vector3.new(math.cos(angle), 0, math.sin(angle)) * radius * 0.5)
	end
	-- Everything the glow covers, on a grid.
	local reach = radius / GLOW_RIM
	for x = -reach, reach, GRID_SAMPLE_STEP do
		for z = -reach, reach, GRID_SAMPLE_STEP do
			if x * x + z * z <= reach * reach then
				sample(Vector3.new(x, 0, z))
			end
		end
	end
	return top
end

-- A ring centred at `ground`, `radius` studs out, all in `tint`: the glow
-- laid over the floor, the light wall and the particles rising off
-- its rim. `exclude` is what the floor sampling looks through (the NPC,
-- the pad). Re-seat it with PivotTo.
local function buildRing(
	ground: Vector3,
	radius: number,
	tint: Color3,
	exclude: { Instance },
	lift: number?,
	parent: Instance
): Model
	local model = Instance.new("Model")
	model.Name = "NpcAuraRing"
	local glowY = floorTop(ground, radius, exclude) + GLOW_CLEARANCE + (lift or 0)

	local anchor =
		invisiblePart("Emitters", Vector3.new(0.2, 0.2, 0.2), CFrame.new(ground.X, glowY + PARTICLE_LIFT, ground.Z))
	local spawn = Instance.new("Attachment")
	spawn.Name = "Rim"
	local sparkles = newSparkles(tint)
	local sparks = newSparks(tint)
	for _, emitter in { sparkles, sparks } do
		emitter.Rate = 0
		emitter.EmissionDirection = Enum.NormalId.Top
		emitter.Parent = spawn
	end
	spawn.Parent = anchor
	-- The same rate as round a RING_RADIUS rim, scaled with the rim's
	-- length.
	model:SetAttribute(RADIUS_ATTRIBUTE, radius)

	-- The light wall: one upright beam per segment, foot on the rim.
	local rays = invisiblePart("Rays", Vector3.new(0.2, 0.2, 0.2), CFrame.new(ground.X, glowY, ground.Z))
	local chord = 2 * radius * math.sin(math.pi / RAY_SEGMENTS)
	for index = 1, RAY_SEGMENTS do
		local angle = (index - 0.5) / RAY_SEGMENTS * math.pi * 2
		local outward = Vector3.new(math.cos(angle), 0, math.sin(angle))
		local foot = outward * radius * math.cos(math.pi / RAY_SEGMENTS)
		-- A flat beam is as wide as Width along its attachments' Y axis
		-- (2026-12-20: with Y up, along the beam itself, every panel had no
		-- width and the wall never showed). Y runs along the rim, X out.
		local along = Vector3.new(-outward.Z, 0, outward.X)
		local bottom = Instance.new("Attachment")
		bottom.CFrame = CFrame.fromMatrix(foot, outward, along)
		bottom.Parent = rays
		local top = Instance.new("Attachment")
		top.CFrame = CFrame.fromMatrix(foot + Vector3.new(0, RAY_HEIGHT, 0), outward, along)
		top.Parent = rays
		local beam = Instance.new("Beam")
		beam.Attachment0 = bottom
		beam.Attachment1 = top
		beam.FaceCamera = false
		beam.Segments = 1
		-- A hair wide so the seams overlap.
		-- Edge to edge: overlapping seams would show as brighter stripes.
		beam.Width0 = chord
		beam.Width1 = chord
		beam.Color = ColorSequence.new(tint)
		beam.LightEmission = RAY_LIGHT_EMISSION
		beam.LightInfluence = 0
		beam.Brightness = RAY_BRIGHTNESS
		beam.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, RAY_BASE_TRANSPARENCY),
			NumberSequenceKeypoint.new(1, 1),
		})
		beam.Parent = rays
	end
	rays.Parent = model

	anchor.Parent = model
	model.PrimaryPart = anchor

	local span = radius * 2 / GLOW_RIM
	local glowPart = invisiblePart(
		"Glow",
		Vector3.new(span, GLOW_THICKNESS, span),
		CFrame.new(ground.X, glowY - GLOW_THICKNESS / 2, ground.Z)
	)
	local decal = Instance.new("Decal")
	decal.Texture = GLOW_TEXTURE
	decal.Face = Enum.NormalId.Top
	decal.Color3 = Color3.new(tint.R * GLOW_BOOST, tint.G * GLOW_BOOST, tint.B * GLOW_BOOST)
	decal.Transparency = GLOW_TRANSPARENCY
	decal.Parent = glowPart
	glowPart.Parent = model

	model.Parent = parent
	return model
end

-- Starts driving a baked ring's sparks (its emitters stay at Rate 0;
-- stepSprays emits them by hand).
local function register(ring: Instance)
	if not ring:IsA("Model") then
		return
	end
	local anchor = ring:WaitForChild("Emitters", FIND_TIMEOUT_SECONDS)
	local spawn = anchor and anchor:WaitForChild("Rim", FIND_TIMEOUT_SECONDS)
	local sparkles = spawn and spawn:WaitForChild("AuraSparkles", FIND_TIMEOUT_SECONDS)
	local sparks = spawn and spawn:WaitForChild("AuraSparks", FIND_TIMEOUT_SECONDS)
	local radius = ring:GetAttribute(RADIUS_ATTRIBUTE)
	if
		not (spawn and spawn:IsA("Attachment"))
		or not (sparkles and sparkles:IsA("ParticleEmitter"))
		or not (sparks and sparks:IsA("ParticleEmitter"))
		or type(radius) ~= "number"
	then
		return
	end
	applySparkLook(sparks)
	-- The same rate as round a RING_RADIUS rim, scaled with the rim's
	-- length.
	local scale = radius / RING_RADIUS
	table.insert(sprays, {
		ring = ring,
		spawn = spawn,
		center = if anchor and anchor:IsA("BasePart") then anchor.Position else spawn.WorldPosition,
		radius = radius,
		sparkles = sparkles,
		sparks = sparks,
		sparkleRate = SPARKLE_RATE * scale,
		sparkRate = SPARK_RATE * scale,
		sparkleDue = 0,
		sparkDue = 0,
	})
end

-- Emits one particle from `emitter` at a random point on the rim.
local function emitOnRim(spray: Spray, emitter: ParticleEmitter)
	local angle = math.random() * math.pi * 2
	spray.spawn.Position = Vector3.new(math.cos(angle), 0, math.sin(angle)) * spray.radius
	emitter:Emit(1)
end

-- Each ring's due particles; the wait to the next is random (exponential),
-- so they come unevenly.
local function stepSprays(deltaTime: number)
	local camera = workspace.CurrentCamera
	local eye = if camera then camera.CFrame.Position else nil
	for _, spray in sprays do
		-- Off screen: skipped, its timers held (2026-12-20).
		if eye and (spray.center - eye).Magnitude - spray.radius > ACTIVE_STUDS then
			continue
		end
		spray.sparkleDue -= deltaTime
		while spray.sparkleDue <= 0 do
			emitOnRim(spray, spray.sparkles)
			spray.sparkleDue += -math.log(1 - math.random()) / spray.sparkleRate
		end
		spray.sparkDue -= deltaTime
		while spray.sparkDue <= 0 do
			emitOnRim(spray, spray.sparks)
			spray.sparkDue += -math.log(1 - math.random()) / spray.sparkRate
		end
	end
end

--[ Baking (Studio edit mode) ]--

-- Builds every ring into workspace.IgnoreInstances.AuraRings (made if
-- missing), replacing the rings already there: one per key NPC
-- (MinimapData.KEY_NPC_COLORS) and one per queue pad. Run in edit mode
-- from a clone of this module; returns how many it built.
function LobbyNpcAuraController.BakeRings(_self: typeof(LobbyNpcAuraController)): number
	local ignoreInstances = workspace:FindFirstChild(IGNORE_INSTANCES_NAME)
	local npcs = ignoreInstances and ignoreInstances:FindFirstChild(NPCS_FOLDER_NAME)
	if not (ignoreInstances and npcs) then
		return 0
	end
	local folder = ignoreInstances:FindFirstChild(RINGS_FOLDER_NAME)
	if not folder then
		folder = Instance.new("Folder")
		folder.Name = RINGS_FOLDER_NAME
		folder.Parent = ignoreInstances
	end
	folder:ClearAllChildren()
	local count = 0
	-- The queue pads: a ring just outside each pad's gold trim.
	for _, descendant in ignoreInstances:GetDescendants() do
		if descendant:IsA("Model") and string.sub(descendant.Name, 1, #PAD_PREFIX) == PAD_PREFIX then
			local box, size = descendant:GetBoundingBox()
			-- The plaza just outside the trim (the pad's own box can
			-- reach below it).
			local params = RaycastParams.new()
			params.FilterType = Enum.RaycastFilterType.Exclude
			params.FilterDescendantsInstances = withBaseplates({ descendant })
			local rim = box.Position + Vector3.new(PAD_RING_RADIUS + 0.5, size.Y / 2 + 4, 0)
			local hit = workspace:Raycast(rim, Vector3.new(0, -(size.Y + 12), 0), params)
			local floorY = if hit then hit.Position.Y else box.Position.Y - size.Y / 2
			local ground = Vector3.new(box.Position.X, floorY, box.Position.Z)
			local ring = buildRing(ground, PAD_RING_RADIUS, PAD_COLOR, { descendant }, PAD_GLOW_LIFT, folder)
			ring.Name = "AuraRing_Pad"
			count += 1
		end
	end

	for _, npc in npcs:GetChildren() do
		local color = roleColor(npc.Name)
		if npc:IsA("Model") and color then
			local ring = buildRing(groundUnder(npc), RING_RADIUS, color, { npc }, nil, folder)
			ring.Name = "AuraRing_" .. npc.Name
			count += 1
		end
	end
	return count
end

--[ Lifecycle ]--

function LobbyNpcAuraController.Start(_self: typeof(LobbyNpcAuraController))
	task.spawn(function()
		local ignoreInstances = workspace:WaitForChild(IGNORE_INSTANCES_NAME, FIND_TIMEOUT_SECONDS)
		local folder = ignoreInstances and ignoreInstances:WaitForChild(RINGS_FOLDER_NAME, FIND_TIMEOUT_SECONDS)
		if not folder then
			return
		end
		for _, ring in folder:GetChildren() do
			task.spawn(register, ring)
		end
		folder.ChildAdded:Connect(register)
		folder.ChildRemoved:Connect(function(ring: Instance)
			for index = #sprays, 1, -1 do
				if sprays[index].ring == ring then
					table.remove(sprays, index)
				end
			end
		end)
		RunService.Heartbeat:Connect(stepSprays)
	end)
end

return LobbyNpcAuraController
