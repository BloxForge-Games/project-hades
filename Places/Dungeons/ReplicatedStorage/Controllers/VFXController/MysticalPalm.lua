--!strict
-- Mystical Palm, client side, drawn as WOOD STYLE: SANCTUARY OF LIFE since
-- 2026-11-30 (a seal with ribbons to each ally for a day before that; a
-- plain green ring before). All of it is built here from parts, as a
-- PROTOTYPE an artist's MeshParts can replace piece by piece (the roots
-- are chains of tapered wooden cylinders: see `segment`), but for the
-- LOTUS, which is GameAssets.VFX.LotusRigged: the lotus mesh cut into a
-- Centre, eight petals and ten leaves, each carrying its base hinge
-- (attributes Hinge / HingeAxis / RestOffset, all in the model's space).
--
-- The spell's key is still "Mystical Palm" (ArcaneNames, saved profiles),
-- and the healing is the server's (VFXService/ServerCasts/MysticalPalm):
-- every `tickSeconds`, for `channelSeconds`, everyone inside `healRadius`
-- of where it was cast. Nothing here heals; this only follows that rhythm.
--
--   1 ACTIVATION  (0 to CONFIG.activationSeconds) green chakra on both
--     hands, the cast pose held; then an impact burst on the ground and a
--     black summoning seal spreads out from the middle.
--   2 ROOTS  CONFIG.rootCount wooden roots break the ground round the rim,
--     one after another, each growing from its base along the rim and back
--     into the ground, with dirt and chakra motes where it breaks out.
--   3 LOTUS  (a tree behind the caster until later on 2026-11-30) a
--     closed lotus bud rises smoothly out of the ground in the MIDDLE of
--     the sanctuary, spinning; the spin slows, the leaves unfold, then the
--     petals, and from there it only turns slowly, its leaves and petals
--     fluttering a little as in a light wind (no pulse on the heals).
--   4 HEALING  on every heal tick a ring runs out across the sanctuary and
--     green runs along each root. Motes drift up meanwhile.
--   5 DISSIPATION  (CONFIG.dissipateSeconds, when the channel ends or the
--     caster dies or is downed) the roots sink back tip first, the lotus
--     closes and sinks into the ground in a puff of petals, the seal
--     fades, and everything is removed.
--
-- The caster is rooted for `castSeconds` only (their own client moves
-- their body), then walks free while the sanctuary stays where it was cast.
-- There is no kneeling animation yet: the stock cast pose is held instead.
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local loadOneShotAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.loadOneShotAnimation)
local claimWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.claimWalkSpeed)
local restoreWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.restoreWalkSpeed)

local SPELL = ArcaneNames["Mystical Palm"]

-- Everything about the look that is not the spell's own data (the radius,
-- the length and the tick come from ArcaneData).
local CONFIG = {
	chakra = Color3.fromRGB(110, 255, 150),
	chakraDeep = Color3.fromRGB(40, 200, 110),
	seal = Color3.fromRGB(18, 22, 18),
	wood = Color3.fromRGB(122, 84, 50),
	woodDark = Color3.fromRGB(92, 62, 38),
	leaf = Color3.fromRGB(86, 190, 104),
	leafDeep = Color3.fromRGB(58, 150, 82),
	dirt = Color3.fromRGB(96, 74, 54),

	-- Phase 1.
	activationSeconds = 0.4,
	-- Phase 2: when the first root breaks out, how long one takes to grow,
	-- and the gap between one root and the next.
	rootCount = 7,
	rootSegments = 6,
	rootStartSeconds = 0.4,
	-- Slower, and at one steady speed along the root, since 2026-11-30
	-- (0.45 s a root, 0.03 s apart, each piece easing out on its own:
	-- it came out in jerks). Thinner too (1.3 and 0.45 before).
	rootGrowSeconds = 1.4,
	rootStaggerSeconds = 0.1,
	rootThickness = 0.8,
	rootTipThickness = 0.25,
	rootHeight = 1.7,
	-- How much of the gap to the next root one covers.
	rootSpanShare = 0.82,
	-- Phase 3, every time counted from lotusStartSeconds: the closed bud
	-- rises out of the ground for lotusRiseSeconds, spinning at
	-- lotusSpinRate (radians a second); the spin eases down to
	-- lotusTurnRate between lotusSlowFrom and lotusSlowTo; the leaves
	-- unfold from lotusLeavesAt, the petals from lotusPetalsAt (each ring
	-- takes lotusOpenSeconds, the petals lotusPetalStaggerSeconds apart).
	-- The mesh is 3 studs across at scale 1.
	petal = Color3.fromRGB(255, 150, 205),
	lotusStartSeconds = 0.6,
	lotusRiseSeconds = 1,
	-- It fades in over this long as it rises, and out over the
	-- dissipation as it sinks (2026-11-30; it popped in and out before).
	lotusFadeSeconds = 0.7,
	lotusSpinRate = 7,
	lotusTurnRate = 0.3,
	lotusSlowFrom = 0.5,
	lotusSlowTo = 1.6,
	lotusLeavesAt = 1.4,
	lotusPetalsAt = 1.75, -- 2.1 at first: too long a wait after the leaves
	lotusOpenSeconds = 0.8,
	lotusPetalStaggerSeconds = 0.04,
	lotusScale = 2.6,
	-- THE FLUTTER (2026-11-30): once open, each leaf and petal lifts and
	-- settles a few degrees, slowly, as in a light wind. Two slow waves of
	-- different lengths, each piece a step out of time with its neighbour,
	-- so no two move together and the motion never repeats exactly. Only
	-- ever UP from the open pose (a petal pushed past it shows its cut
	-- base). Degrees, and radians a second.
	-- 3.5, 2.2 and 1.1 at first: barely seen from the game's camera.
	lotusLeafFlutterDegrees = 9,
	-- 6 until later that day: the petals stand upright near the middle, so
	-- the same angle moves them far less on screen than it moves a leaf.
	lotusPetalFlutterDegrees = 14,
	lotusFlutterRate = 1.9,
	-- Phase 5.
	dissipateSeconds = 0.7,

	sealTurnRate = 0.3,
	rippleSeconds = 0.45,
}

local SPARK_TEXTURE = "rbxasset://textures/particles/sparkles_main.dds"
local WISP_TEXTURE = "rbxasset://textures/particles/smoke_main.dds"
local HAND_SIZE = 0.9
local RING_TRANSPARENCY = 0.82
local RING_PULSE_TRANSPARENCY = 0.55
local RING_PULSE_SECONDS = 0.3
local SEAL_LIFT = 0.14
local SEAL_TRANSPARENCY = 0.12
local SEAL_STROKE_SHARE = 0.84
local FLOOR_DROP = 2.9
-- How far under the floor a root or the trunk starts.
local BURIED = 0.45
local FADE = TweenInfo.new(0.3, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
-- The cast animation freezes this close to its end, holding the pose.
local HOLD_BEFORE_END = 0.05

local function effectsFolder(): Instance
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	return (ignore and ignore:FindFirstChild("ArcaneSpells")) or ignore or workspace
end

local function part(name: string, shape: Enum.PartType, color: Color3, transparency: number): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.CastShadow = false
	p.Shape = shape
	p.Material = Enum.Material.Neon
	p.Color = color
	p.Transparency = transparency
	return p
end

-- A burst emitter on `holder`: nothing until its Emit is called.
local function burst(
	holder: BasePart,
	texture: string,
	color: Color3,
	size: number,
	speed: number,
	lifetime: number,
	lift: number
): ParticleEmitter
	local emitter = Instance.new("ParticleEmitter")
	emitter.Texture = texture
	emitter.Color = ColorSequence.new(color)
	emitter.Size = NumberSequence.new(size, 0)
	emitter.Transparency = NumberSequence.new(0.1, 1)
	emitter.Lifetime = NumberRange.new(lifetime * 0.6, lifetime)
	emitter.Speed = NumberRange.new(speed * 0.5, speed)
	emitter.SpreadAngle = Vector2.new(180, 180)
	emitter.Rotation = NumberRange.new(0, 360)
	emitter.RotSpeed = NumberRange.new(-180, 180)
	emitter.Acceleration = Vector3.new(0, lift, 0)
	emitter.Rate = 0
	emitter.Parent = holder
	return emitter
end

-- ONE PIECE OF WOOD: a cylinder from `from` to `to`, `thickness` across.
-- It GROWS FROM ITS BASE (`from`): unseen and a sliver long there, then out
-- to its length (size and position tweened together, so the base end stays
-- put), and shrinks back the same way. An artist's MeshPart with its pivot
-- at its base can take its place.
type Segment = { part: Part, thin: CFrame, full: CFrame, thinSize: Vector3, fullSize: Vector3, color: Color3 }

local function segment(parent: Instance, from: Vector3, to: Vector3, thickness: number, color: Color3): Segment
	local offset = to - from
	local length = offset.Magnitude
	local direction = offset.Unit
	-- The cylinder's long axis is X: turned to point from `from` at `to`.
	local axis = if math.abs(direction.Y) > 0.98
		then CFrame.new(from) * CFrame.Angles(0, 0, math.rad(if direction.Y > 0 then 90 else -90))
		else CFrame.lookAt(from, to) * CFrame.Angles(0, math.rad(90), 0)
	local wood = part("Wood", Enum.PartType.Cylinder, color, 1)
	wood.Material = Enum.Material.Wood
	-- A little over its length, so two pieces overlap at a bend.
	local fullSize = Vector3.new(length * 1.15, thickness, thickness)
	local thinSize = Vector3.new(0.06, thickness * 0.35, thickness * 0.35)
	local thin = axis * CFrame.new(0.03, 0, 0)
	wood.Size = thinSize
	wood.CFrame = thin
	wood.Parent = parent
	return {
		part = wood,
		thin = thin,
		full = axis * CFrame.new(length / 2, 0, 0),
		thinSize = thinSize,
		fullSize = fullSize,
		color = color,
	}
end

local function growSegment(piece: Segment, seconds: number)
	piece.part.Transparency = 0
	-- Linear: one piece after another, the tip moves at one steady speed.
	local steady = TweenInfo.new(seconds, Enum.EasingStyle.Linear)
	TweenService:Create(piece.part, steady, { Size = piece.fullSize, CFrame = piece.full }):Play()
end

local function shrinkSegment(piece: Segment, seconds: number)
	TweenService:Create(
		piece.part,
		TweenInfo.new(seconds, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
		{ Size = piece.thinSize, CFrame = piece.thin, Transparency = 1 }
	):Play()
end

-- A hand: R15's RightHand / LeftHand, R6's Right Arm / Left Arm.
local function handOf(character: Model, side: string): BasePart?
	local hand = character:FindFirstChild(side .. "Hand") or character:FindFirstChild(side .. " Arm")
	return if hand and hand:IsA("BasePart") then hand else nil
end

-- The cast animation, frozen near its end until `release` is called.
local function holdCastPose(character: Model, animationName: string?): () -> ()
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local animator = humanoid and humanoid:FindFirstChildOfClass("Animator")
	local asset = animationName and ReplicatedStorage.GameAssets.Animations:FindFirstChild(animationName)
	if not animator or not asset or not asset:IsA("Animation") then
		return function() end
	end
	local track = loadOneShotAnimation(animator, asset)
	track:Play(0.1)
	local released = false
	task.spawn(function()
		local waited = 0
		while track.Length <= 0 and waited < 1 do
			waited += GameClock.Wait(0.05)
		end
		GameClock.Wait(math.max(track.Length - HOLD_BEFORE_END, 0))
		if not released and track.IsPlaying then
			track:AdjustSpeed(0)
		end
	end)
	return function()
		released = true
		if track.IsPlaying then
			track:Stop(0.25)
		end
	end
end

return function(player: Player, preload: boolean?, cframe: CFrame?)
	if preload then
		return
	end
	local character = player.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not character or not root or not root:IsA("BasePart") then
		return
	end
	local data = ArcaneData[SPELL]
	local seconds = data.channelSeconds or 5
	local radius = data.healRadius or 14
	local tick = data.tickSeconds or 0.5
	local castSeconds = math.min(data.castSeconds or 0.7, seconds)

	-- Rooted through the cast (only the caster's own client moves its
	-- body). Claimed at 0, so only this cast's restore lifts it.
	local walkSpeedClaim: number? = nil
	if player == Players.LocalPlayer then
		walkSpeedClaim = claimWalkSpeed(character, 0)
	end
	local releasePose = holdCastPose(character, data.castAnimation)

	local sound = ReplicatedStorage.GameAssets.Sounds:FindFirstChild(data.castSound)
	if sound and sound:IsA("Sound") then
		local copy = sound:Clone()
		copy.Parent = root
		copy:Play()
		GameClock.Debris(copy, 4)
	end

	local folder = Instance.new("Folder")
	folder.Name = "SanctuaryOfLife"
	-- Set by `finish`: nothing new grows or pulses after it.
	local ended = false
	-- Runs `work` after `delay` unless the sanctuary has ended by then.
	local function later(delay: number, work: () -> ())
		GameClock.Delay(delay, function()
			if not ended and folder.Parent then
				work()
			end
		end)
	end

	-- On the cast's own position, the one the server heals around.
	local castAt = if cframe then cframe.Position else root.Position
	local floorAt = castAt - Vector3.new(0, FLOOR_DROP, 0)

	--[ 1 ACTIVATION: the hands ]--
	local hands: { { glow: Part, hand: BasePart } } = {}
	for _, side in { "Right", "Left" } do
		local hand = handOf(character, side)
		if not hand then
			continue
		end
		local glow = part("Chakra" .. side, Enum.PartType.Ball, CONFIG.chakra, 1)
		glow.Size = Vector3.one * HAND_SIZE
		glow.CFrame = hand.CFrame
		glow.Parent = folder
		local light = Instance.new("PointLight")
		light.Color = CONFIG.chakra
		light.Brightness = 2
		light.Range = 8
		light.Parent = glow
		local wisps = Instance.new("ParticleEmitter")
		wisps.Texture = WISP_TEXTURE
		wisps.Color = ColorSequence.new(CONFIG.chakra, CONFIG.chakraDeep)
		wisps.LightEmission = 1
		wisps.Size = NumberSequence.new(0.6, 0)
		wisps.Transparency = NumberSequence.new(0.3, 1)
		wisps.Lifetime = NumberRange.new(0.4, 0.8)
		wisps.Speed = NumberRange.new(1, 2)
		wisps.SpreadAngle = Vector2.new(40, 40)
		wisps.Acceleration = Vector3.new(0, 3, 0)
		wisps.Rate = 25
		wisps.Parent = glow
		TweenService:Create(glow, FADE, { Transparency = 0.15 }):Play()
		table.insert(hands, { glow = glow, hand = hand })
	end

	--[ The floor: the heal circle at the real radius, and its motes ]--
	local flat = CFrame.Angles(0, 0, math.rad(90))
	local ring = part("Ring", Enum.PartType.Cylinder, CONFIG.chakra, 1)
	ring.Size = Vector3.new(0.12, radius * 2, radius * 2)
	ring.CFrame = CFrame.new(floorAt) * flat
	ring.Parent = folder
	local disc = part("Floor", Enum.PartType.Cylinder, CONFIG.chakraDeep, 1)
	disc.Size = Vector3.new(0.08, radius * 2 - 0.4, radius * 2 - 0.4)
	disc.CFrame = CFrame.new(floorAt) * flat * CFrame.new(-0.03, 0, 0)
	disc.Parent = folder
	-- Leaves and motes drifting up across it (phase 4), kept sparse.
	local motes = Instance.new("ParticleEmitter")
	motes.Texture = SPARK_TEXTURE
	motes.Color = ColorSequence.new(CONFIG.chakra, CONFIG.leaf)
	motes.LightEmission = 0.7
	motes.Size = NumberSequence.new(0.45, 0)
	motes.Transparency = NumberSequence.new(0.15, 1)
	motes.Lifetime = NumberRange.new(1.2, 2)
	motes.Speed = NumberRange.new(1.5, 3)
	motes.Rotation = NumberRange.new(0, 360)
	motes.RotSpeed = NumberRange.new(-90, 90)
	motes.EmissionDirection = Enum.NormalId.Right
	motes.SpreadAngle = Vector2.new(12, 12)
	motes.Shape = Enum.ParticleEmitterShape.Disc
	motes.ShapeStyle = Enum.ParticleEmitterShapeStyle.Volume
	motes.Rate = 0
	motes.Parent = disc

	--[ 1 ACTIVATION: the impact, and the seal ]--
	local sealAt = CFrame.new(floorAt + Vector3.new(0, SEAL_LIFT, 0))
	local strokes: { { part: Part, offset: CFrame } } = {}
	local function sealStroke(length: number, width: number, offset: Vector3, angle: number, delay: number)
		local stroke = part("Seal", Enum.PartType.Block, CONFIG.seal, 1)
		stroke.Material = Enum.Material.SmoothPlastic
		stroke.Size = Vector3.new(length, 0.06, width)
		local placed = CFrame.new(offset) * CFrame.Angles(0, angle, 0)
		stroke.CFrame = sealAt * placed
		stroke.Parent = folder
		table.insert(strokes, { part = stroke, offset = placed })
		later(CONFIG.activationSeconds + delay, function()
			TweenService:Create(stroke, FADE, { Transparency = SEAL_TRANSPARENCY }):Play()
		end)
	end
	local function sealRing(reach: number, count: number, width: number, delay: number)
		for index = 1, count do
			local angle = index / count * math.pi * 2
			local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
			local length = 2 * reach * math.sin(math.pi / count) * SEAL_STROKE_SHARE
			sealStroke(length, width, out * reach, -angle + math.pi / 2, delay)
		end
	end
	sealRing(radius * 0.26, 10, 0.34, 0)
	sealRing(radius * 0.5, 16, 0.34, 0.08)
	sealRing(radius * 0.74, 24, 0.4, 0.16)
	for spoke = 1, 8 do
		local angle = spoke / 8 * math.pi * 2
		local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
		-- Script between the rings: short strokes of uneven length.
		for line = 1, 3 do
			local length = radius * (0.05 + 0.03 * ((spoke + line) % 3))
			sealStroke(length, 0.3, out * radius * (0.3 + 0.05 * line), -angle + math.pi / 2, 0.04 + 0.03 * line)
		end
		sealStroke(radius * 0.18, 0.32, out * radius * 0.62, -angle, 0.12)
	end

	local impact = part("Impact", Enum.PartType.Block, CONFIG.chakra, 1)
	impact.Size = Vector3.one * 0.4
	impact.CFrame = CFrame.new(floorAt + Vector3.new(0, 0.5, 0))
	impact.Parent = folder
	local impactBurst = burst(impact, SPARK_TEXTURE, CONFIG.chakra, 0.9, 16, 0.6, 4)
	impactBurst.LightEmission = 1
	-- A ring out from the middle to `reach` studs, fading as it goes.
	local function ripple(reach: number, transparency: number)
		local wave = part("Ripple", Enum.PartType.Cylinder, CONFIG.chakra, transparency)
		wave.Size = Vector3.new(0.05, 1, 1)
		wave.CFrame = sealAt * flat
		wave.Parent = folder
		TweenService:Create(
			wave,
			TweenInfo.new(CONFIG.rippleSeconds, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
			{ Size = Vector3.new(0.05, reach * 2, reach * 2), Transparency = 1 }
		):Play()
		GameClock.Debris(wave, CONFIG.rippleSeconds + 0.05)
	end
	later(CONFIG.activationSeconds, function()
		impactBurst:Emit(26)
		ripple(radius * 0.6, 0.3)
		TweenService:Create(ring, FADE, { Transparency = RING_TRANSPARENCY }):Play()
		TweenService:Create(disc, FADE, { Transparency = 0.9 }):Play()
	end)

	--[ 2 ROOTS ]--
	type Root = { pieces: { Segment } }
	local roots: { Root } = {}
	local gap = math.pi * 2 / CONFIG.rootCount
	local segmentSeconds = CONFIG.rootGrowSeconds / CONFIG.rootSegments
	for index = 1, CONFIG.rootCount do
		-- Where it breaks out, a little off the even spacing, and which way
		-- round the rim it runs.
		local startAngle = index * gap + ((index * 37) % 10) / 10 * gap * 0.25
		local way = if index % 2 == 0 then 1 else -1
		local height = CONFIG.rootHeight * (0.8 + 0.2 * (index % 3))
		local points: { Vector3 } = {}
		for step = 0, CONFIG.rootSegments do
			local along = step / CONFIG.rootSegments
			local angle = startAngle + way * gap * CONFIG.rootSpanShare * along
			-- Out past the rim at its middle, up out of the ground and back in.
			local reach = radius * (0.88 + 0.14 * math.sin(math.pi * along))
			local up = -BURIED + (height + BURIED) * math.sin(math.pi * along) ^ 0.8
			table.insert(points, floorAt + Vector3.new(math.cos(angle) * reach, up, math.sin(angle) * reach))
		end
		local pieces: { Segment } = {}
		for step = 1, CONFIG.rootSegments do
			local along = (step - 1) / (CONFIG.rootSegments - 1)
			local thickness = CONFIG.rootThickness + (CONFIG.rootTipThickness - CONFIG.rootThickness) * along
			local color = if step % 2 == 0 then CONFIG.woodDark else CONFIG.wood
			table.insert(pieces, segment(folder, points[step], points[step + 1], thickness, color))
		end
		table.insert(roots, { pieces = pieces })

		-- Dirt and motes where it breaks the ground.
		local breach = part("Breach", Enum.PartType.Block, CONFIG.dirt, 1)
		breach.Size = Vector3.one * 0.4
		breach.CFrame = CFrame.new(Vector3.new(points[1].X, floorAt.Y + 0.3, points[1].Z))
		breach.Parent = folder
		local dirt = burst(breach, WISP_TEXTURE, CONFIG.dirt, 1.1, 7, 0.55, -18)
		dirt.SpreadAngle = Vector2.new(50, 50)
		dirt.EmissionDirection = Enum.NormalId.Top
		local sparks = burst(breach, SPARK_TEXTURE, CONFIG.chakra, 0.4, 5, 0.9, 5)
		sparks.LightEmission = 1

		local startsAt = CONFIG.rootStartSeconds + (index - 1) * CONFIG.rootStaggerSeconds
		later(startsAt, function()
			dirt:Emit(8)
			sparks:Emit(5)
		end)
		for step, piece in pieces do
			later(startsAt + (step - 1) * segmentSeconds, function()
				growSegment(piece, segmentSeconds)
			end)
		end
	end

	--[ 3 LOTUS ]--
	-- A piece of the rig: its part, where it rests in the model, and for a
	-- petal or a leaf its hinge, the axis it folds about, and its place in
	-- its ring (0 for the first).
	type LotusPiece = {
		part: BasePart,
		rest: CFrame,
		size: Vector3,
		hinge: Vector3?,
		axis: Vector3?,
		leaf: boolean,
		order: number,
	}
	local lotus: { LotusPiece } = {}
	local petalClosed, leafClosed = 38, 55
	-- The mesh's lowest point under the model's origin, at scale 1.
	local lotusDrop = 0.6
	do
		local assets = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
		local template = assets and assets:FindFirstChild("LotusRigged")
		if template and template:IsA("Model") then
			petalClosed = (template:GetAttribute("PetalClosedDegrees") :: number?) or petalClosed
			leafClosed = (template:GetAttribute("LeafClosedDegrees") :: number?) or leafClosed
			local petals, leafCount = 0, 0
			for _, child in template:GetChildren() do
				local rest = child:GetAttribute("RestOffset")
				if not child:IsA("BasePart") or typeof(rest) ~= "CFrame" then
					continue
				end
				local copy = child:Clone()
				copy.Anchored = true
				copy.CanCollide = false
				copy.CanQuery = false
				copy.CanTouch = false
				copy.CastShadow = false
				copy.Transparency = 1
				local hinge = copy:GetAttribute("Hinge")
				local axis = copy:GetAttribute("HingeAxis")
				local leaf = copy:GetAttribute("Ring") == "Outer"
				local order = 0
				if typeof(hinge) == "Vector3" then
					if leaf then
						order = leafCount
						leafCount += 1
					else
						order = petals
						petals += 1
					end
				end
				copy.Parent = folder
				table.insert(lotus, {
					part = copy,
					rest = rest,
					size = copy.Size,
					hinge = if typeof(hinge) == "Vector3" then hinge else nil,
					axis = if typeof(axis) == "Vector3" then axis else nil,
					leaf = leaf,
					order = order,
				})
			end
		end
	end
	local bloom = part("Bloom", Enum.PartType.Block, CONFIG.petal, 1)
	bloom.Size = Vector3.one * 0.4
	bloom.CFrame = CFrame.new(floorAt + Vector3.new(0, CONFIG.lotusScale, 0))
	bloom.Parent = folder
	local petalBurst = burst(bloom, SPARK_TEXTURE, CONFIG.petal, 0.8, 13, 1.2, -8)
	local lotusLight = Instance.new("PointLight")
	lotusLight.Color = CONFIG.chakra
	lotusLight.Brightness = 0
	lotusLight.Range = 16
	lotusLight.Parent = bloom

	-- When it ends (GameClock.Now).
	local endedAt: number? = nil
	local lotusBloomed = false
	local openEnds = CONFIG.lotusStartSeconds
		+ CONFIG.lotusPetalsAt
		+ CONFIG.lotusOpenSeconds
		+ 8 * CONFIG.lotusPetalStaggerSeconds
	later(openEnds, function()
		lotusBloomed = true
		petalBurst:Emit(22)
		motes.Rate = 12
		lotusLight.Brightness = 1
	end)
	-- How far it has turned (radians): added to every frame, at a rate that
	-- eases from the spin down to the slow turn.
	local lotusTurned = 0

	-- The lotus `elapsed` seconds into the cast, `now` on the game clock,
	-- `dt` seconds after its last frame.
	local function poseLotus(elapsed: number, now: number, dt: number)
		if #lotus == 0 or elapsed < CONFIG.lotusStartSeconds then
			return
		end
		local since = elapsed - CONFIG.lotusStartSeconds
		-- Closing: 0 while it lives, to 1 over the dissipation.
		local closing = if endedAt then math.clamp((now - endedAt) / CONFIG.dissipateSeconds, 0, 1) else 0
		local scale = CONFIG.lotusScale
		-- Up out of the ground, and back into it as it closes.
		local risen = TweenService:GetValue(
			math.clamp(since / CONFIG.lotusRiseSeconds, 0, 1),
			Enum.EasingStyle.Sine,
			Enum.EasingDirection.InOut
		) * (1 - closing * closing)
		local buried = (1 - risen) * 1.35 * scale
		local slowed = TweenService:GetValue(
			math.clamp((since - CONFIG.lotusSlowFrom) / (CONFIG.lotusSlowTo - CONFIG.lotusSlowFrom), 0, 1),
			Enum.EasingStyle.Sine,
			Enum.EasingDirection.InOut
		)
		lotusTurned += (CONFIG.lotusSpinRate + (CONFIG.lotusTurnRate - CONFIG.lotusSpinRate) * slowed) * dt
		local base = CFrame.new(floorAt + Vector3.new(0, lotusDrop * scale + 0.05 - buried, 0))
			* CFrame.Angles(0, lotusTurned, 0)
		local petalsOpen = 0
		local shown = TweenService:GetValue(
			math.clamp(since / CONFIG.lotusFadeSeconds, 0, 1),
			Enum.EasingStyle.Sine,
			Enum.EasingDirection.Out
		) * (1 - closing)
		for _, piece in lotus do
			piece.part.Transparency = 1 - shown
			local hinge, axis = piece.hinge, piece.axis
			if not hinge or not axis then
				continue
			end
			-- The leaves lead; the petals follow, one after another.
			local starts = if piece.leaf
				then CONFIG.lotusLeavesAt
				else CONFIG.lotusPetalsAt + piece.order * CONFIG.lotusPetalStaggerSeconds
			local open = TweenService:GetValue(
				math.clamp((since - starts) / CONFIG.lotusOpenSeconds, 0, 1),
				Enum.EasingStyle.Sine,
				Enum.EasingDirection.InOut
			) * (1 - closing)
			if not piece.leaf then
				petalsOpen = math.max(petalsOpen, open)
			end
			local degrees = (if piece.leaf then leafClosed else petalClosed) * (1 - open)
			-- The flutter, fading in as the piece opens.
			local beat = since * CONFIG.lotusFlutterRate
			local wave = 0.6 * math.sin(beat + piece.order * 1.7) + 0.4 * math.sin(beat * 0.53 + piece.order * 2.9)
			local sway = if piece.leaf then CONFIG.lotusLeafFlutterDegrees else CONFIG.lotusPetalFlutterDegrees
			degrees += sway * (0.5 + 0.5 * wave) * math.clamp(open, 0, 1)
			local folded = CFrame.new(hinge * scale)
				* CFrame.fromAxisAngle(axis, -math.rad(degrees))
				* CFrame.new(-hinge * scale)
			piece.part.Size = piece.size * scale
			piece.part.CFrame = base * folded * (piece.rest.Rotation + piece.rest.Position * scale)
		end
		-- The seed pod: smaller while the petals are shut over it (its
		-- stamens would poke through them), its underside kept in place.
		for _, piece in lotus do
			if piece.hinge then
				continue
			end
			local share = 0.55 + 0.45 * math.clamp(petalsOpen, 0, 1)
			local at = piece.rest.Position
			piece.part.Size = piece.size * scale * share
			piece.part.CFrame = base
				* (
					piece.rest.Rotation
					+ Vector3.new(at.X * share, at.Y - (1 - share) * piece.size.Y / 2, at.Z * share) * scale
				)
		end
	end

	folder.Parent = effectsFolder()

	--[ Every frame: the hands' glow, the seal's turn, the lotus ]--
	local startedAt = GameClock.Now()
	local follow = RunService.RenderStepped:Connect(function(realDt: number)
		for _, entry in hands do
			if entry.hand.Parent and entry.glow.Parent then
				entry.glow.CFrame = entry.hand.CFrame * CFrame.new(0, -entry.hand.Size.Y / 2, 0)
			end
		end
		local elapsed = GameClock.Now() - startedAt
		local spun = sealAt * CFrame.Angles(0, elapsed * CONFIG.sealTurnRate, 0)
		for _, stroke in strokes do
			stroke.part.CFrame = spun * stroke.offset
		end
		poseLotus(elapsed, GameClock.Now(), GameClock.Dt(realDt))
	end)

	--[ The cast ends: the caster walks free; the sanctuary stays ]--
	local castOver = false
	local function endCast()
		if castOver then
			return
		end
		castOver = true
		releasePose()
		if walkSpeedClaim then
			restoreWalkSpeed(character, 0, walkSpeedClaim)
		end
		for _, entry in hands do
			for _, child in entry.glow:GetChildren() do
				if child:IsA("ParticleEmitter") or child:IsA("PointLight") then
					(child :: any).Enabled = false
				end
			end
			TweenService:Create(entry.glow, FADE, { Transparency = 1 }):Play()
		end
	end
	GameClock.Delay(castSeconds, endCast)

	--[ 4 HEALING: every heal tick ]--
	local pulse = TweenInfo.new(0.16, Enum.EasingStyle.Quad, Enum.EasingDirection.Out, 0, true)
	local ticks = math.floor(seconds / tick + 0.5)
	for index = 1, ticks do
		later(tick * index, function()
			ring.Transparency = RING_PULSE_TRANSPARENCY
			TweenService:Create(ring, TweenInfo.new(RING_PULSE_SECONDS), { Transparency = RING_TRANSPARENCY }):Play()
			ripple(radius, 0.55)
			-- Green runs along each root, base to tip.
			for _, grown in roots do
				for step, piece in grown.pieces do
					later((step - 1) * 0.04, function()
						if piece.part.Transparency < 1 then
							piece.part.Color = piece.color
							TweenService:Create(piece.part, pulse, { Color = CONFIG.chakra }):Play()
						end
					end)
				end
			end
		end)
	end

	--[ 5 DISSIPATION: the channel's time is up, or the caster died / was downed ]--
	local function finish()
		if ended then
			return
		end
		ended = true
		endCast()
		motes.Enabled = false
		local away = CONFIG.dissipateSeconds
		-- The roots sink back, tip first, one root after another.
		local rootSeconds = away * 0.6
		for index, grown in roots do
			local count = #grown.pieces
			for step, piece in grown.pieces do
				local delay = (index - 1) * (away * 0.3 / #roots) + (count - step) * (rootSeconds / count) * 0.6
				GameClock.Delay(delay, function()
					if piece.part.Parent then
						shrinkSegment(piece, rootSeconds / count * 1.6)
					end
				end)
			end
		end
		-- The lotus closes and sinks (poseLotus, from endedAt) in a puff of
		-- petals.
		endedAt = GameClock.Now()
		if lotusBloomed then
			petalBurst:Emit(26)
		end
		lotusLight.Enabled = false
		-- The seal and the floor fade.
		local fade = TweenInfo.new(away, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
		for _, stroke in strokes do
			TweenService:Create(stroke.part, fade, { Transparency = 1 }):Play()
		end
		TweenService:Create(ring, fade, { Transparency = 1 }):Play()
		TweenService:Create(disc, fade, { Transparency = 1 }):Play()
		-- Everything goes once the last leaves have fallen.
		GameClock.Delay(away + 1.4, function()
			folder:Destroy()
		end)
	end
	GameClock.Delay(seconds, finish)
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if humanoid then
		humanoid.Died:Once(finish)
	end
	character:GetAttributeChangedSignal(Attributes.Downed):Once(function()
		if character:GetAttribute(Attributes.Downed) == true then
			finish()
		end
	end)
	-- Removed, by `finish` or from outside (the effects folder cleared on a
	-- floor change): the frame loop must not outlive the parts, and the
	-- caster must not be left rooted.
	folder.Destroying:Once(function()
		ended = true
		follow:Disconnect()
		endCast()
	end)
end
