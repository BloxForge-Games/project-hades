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
--   4 HEALING  on every heal tick green runs along each root (a ring ran
--     out across the sanctuary too until 2026-12-08). Motes drift up meanwhile.
--   5 DISSIPATION  (CONFIG.dissipateSeconds, when the channel ends or the
--     caster dies or is downed) the roots sink back tip first, the lotus
--     closes and sinks into the ground in a puff of petals, the seal
--     fades, and everything is removed.
--
-- The caster is rooted for `castSeconds` only (their own client moves
-- their body), then walks free while the sanctuary stays where it was cast.
-- There is no kneeling animation yet: the stock cast pose is held instead.
local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local loadOneShotAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.loadOneShotAnimation)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local vfxFade = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.vfxFade)
local resolveAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Weapon.resolveAnimation)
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
	-- NO ROOTS since 2026-12-09 (the user's call: the glyph carries it); 7,
	-- then 11 for an hour, before. Phase 2 and the heal ticks' green on the
	-- roots then do nothing.
	rootCount = 0,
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
	-- FASTER since 2026-12-09 (the user's call: 25%, 25% again, 15%
	-- again, then 15% back): every time below (the start aside) is 0.626
	-- of what it was (1, 0.7, 0.5, 1.6, 1.4, 1.75, 0.8 and 0.04 before;
	-- 0.8, 0.64, then 0.544, of those earlier that day).
	lotusStartSeconds = 0.6,
	lotusRiseSeconds = 0.62,
	-- It fades in over this long as it rises, and out over the
	-- dissipation as it sinks (2026-11-30; it popped in and out before).
	lotusFadeSeconds = 0.44,
	lotusSpinRate = 7,
	lotusTurnRate = 0.3,
	lotusSlowFrom = 0.31,
	lotusSlowTo = 1,
	lotusLeavesAt = 0.87,
	lotusPetalsAt = 1.09, -- 2.1 at first: too long a wait after the leaves
	lotusOpenSeconds = 0.51,
	lotusPetalStaggerSeconds = 0.025,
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
}

local SPARK_TEXTURE = "rbxasset://textures/particles/sparkles_main.dds"
local WISP_TEXTURE = "rbxasset://textures/particles/smoke_main.dds"
local HAND_SIZE = 0.9
local SEAL_LIFT = 0.14
local FLOOR_DROP = 2.9
-- How far under the floor a root or the trunk starts.
local BURIED = 0.45
local FADE = TweenInfo.new(0.3, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
-- The cast animation freezes this close to its end, holding the pose.
local HOLD_BEFORE_END = 0.05
-- The artist's pieces (2026-12-07): GameAssets.VFX.HealingJutsu, the Aura
-- sigil and the Pulse emitted as the lotus opens.
local ASSET_FOLDER = "HealingJutsu"
-- Its sounds (2026-12-08): the cast ("Magic Spell Cast" before); a nature
-- ambience from the cast to the end; and the heal hum looping on the
-- sigil while it shows (a heal sound on each player each heal tick
-- before, the same day). Both loops fade in and out.
local CAST_SOUND_ID = "rbxassetid://97955031766345"
local AMBIENCE_SOUND_ID = "rbxassetid://131187945"
local HEAL_LOOP_SOUND_ID = "rbxassetid://133203221978151"
local CAST_SOUND_VOLUME = 0.6
-- One more on the cast, with the others (2026-12-09, the user's call;
-- 93989620006639 for an hour before it).
local EXTRA_CAST_SOUND_ID = "rbxassetid://82874412367264"
local EXTRA_CAST_SOUND_VOLUME = 0.5
local AMBIENCE_VOLUME = 0.25 -- 0.5 until 2026-12-08: too loud
local HEAL_LOOP_VOLUME = 0.2 -- 0.4 until later on 2026-12-08: too loud
local AMBIENCE_FADE_IN_SECONDS = 1
-- BRIGHTER (2026-12-09, the user's call): the sigil's and the Pulse's
-- circleFlipbook2 (the emitters named in GLOW_EMITTERS; every glow
-- emitter for an hour, then the Alchemy Circle too until the user tuned
-- that one in the asset itself) gets this much light emission, this
-- Brightness, and its opacity (1 - transparency) times
-- GLOW_OPACITY_SCALE, capped at 1. Authored at LightEmission 0 and about
-- half see-through, it read dim.
local GLOW_EMITTERS = { circleFlipbook2 = true }
local GLOW_LIGHT_EMISSION = 0.6
local GLOW_BRIGHTNESS = 8
local GLOW_OPACITY_SCALE = 1.8
-- The Pulse less so since 2026-12-13 (the user's call: too bright; it
-- had the sigil's 0.6, 8 and 1.8 before).
local PULSE_GLOW_LIGHT_EMISSION = 0.4
local PULSE_GLOW_BRIGHTNESS = 4
local PULSE_GLOW_OPACITY_SCALE = 1.3

local function brightenGlow(root: Instance, lightEmission: number, brightness: number, opacityScale: number)
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("ParticleEmitter") and GLOW_EMITTERS[descendant.Name] then
			descendant.LightEmission = math.max(descendant.LightEmission, lightEmission)
			descendant.Brightness = math.max(descendant.Brightness, brightness)
			local keypoints = {}
			for _, keypoint in descendant.Transparency.Keypoints do
				local opacity = math.min((1 - keypoint.Value) * opacityScale, 1)
				table.insert(keypoints, NumberSequenceKeypoint.new(keypoint.Time, 1 - opacity, keypoint.Envelope))
			end
			descendant.Transparency = NumberSequence.new(keypoints)
		end
	end
end

-- How much sooner than the lotus's full opening its Pulse goes off.
local PULSE_LEAD_SECONDS = 0.25
-- When the lotus is fully open, from the cast (its last petal done).
local LOTUS_OPEN_ENDS = CONFIG.lotusStartSeconds
	+ CONFIG.lotusPetalsAt
	+ CONFIG.lotusOpenSeconds
	+ 8 * CONFIG.lotusPetalStaggerSeconds
-- THE SIGIL FADES IN FROM THE CAST (2026-12-09, the user's call) over
-- this long, half the bloom (the whole bloom, about 2.4 s, for an hour:
-- too slow). (It waited for the bloom, then 0.25 s before it, earlier
-- that day; 0.4 s in over 0.6 s before that.) Its hum comes up with it.
local SIGIL_SLOW_FADE_SECONDS = LOTUS_OPEN_ENDS / 2
-- The sigil's slow turn (degrees a second).
-- THE WHOLE PART TURNS (2026-12-09): its flat circles are LockedToPart, so
-- they all turn with it as one, and stacked copies (a higher Rate) stay
-- on top of each other. Each particle was spun by RotSpeed before, which
-- the engine turns either way at random, so the circles drifted apart
-- into several sigils.
local SIGIL_TURN_RATE = 12
-- The sigil sits this far over the floor and draws this far toward the
-- camera (2026-12-08: it sank under the floor and the roots' dirt), still
-- under anyone standing on it.
local SIGIL_LIFT = 0.35
local SIGIL_Z_OFFSET = 0.5
-- The flowers and leaves: how high above the floor they start (11 until
-- 2026-12-08), their share of the authored emission rate, how they fall
-- (studs/s^2 down, drag, spread either way in degrees, spin in degrees a
-- second) and how long each lasts.
local FALL_HEIGHT = 5
local FALL_RATE_SHARE = 0.25
local FALL_ACCELERATION = 3
local FALL_DRAG = 0.8
local FALL_SPREAD = 75
local FALL_SPIN = 140
local FALL_LIFETIME = 3.5
-- Particles past the editor's 10 studs are drawn; the scaled sigil goes
-- past it.
local MAX_PARTICLE_SIZE = 60
-- RUNES FOR THE TEXT (2026-12-11, the user's call): the Alchemy Circle's
-- image with the Japanese lettering between its two outer rings replaced
-- by made-up runic marks in groups, dots between (an upload of the
-- artist's image, edited; the rings and the rest as drawn). The band
-- was left empty for an hour that day (rbxassetid://74084682926743).
local CIRCLE_EMITTER = "Alchemy Circle"
local CIRCLE_TEXTURE_NO_TEXT = "rbxassetid://95293689834308"
-- Its outer ring, as a share of the particle's Size (the image is drawn
-- two Sizes across, the ring 0.94 of the way out).
local CIRCLE_RING_SHARE = 0.94
-- THE GREEN FILL (2026-12-11, the user's call): a soft green glow inside
-- the sigil's outer ring, so the floor shows only dimly through it. Its
-- image is white, see-through in the middle and thicker toward the ring,
-- fading out at it; tinted FILL_COLOR on a decal. It comes in with the
-- sigil from the cast, goes with it, and thickens a little on every heal.
-- (A flat Neon disc at half opacity for an hour that day: it read as a
-- plain plate.)
local FILL_TEXTURE = "rbxassetid://137018371984059"
local FILL_COLOR = Color3.fromRGB(80, 220, 120)
-- Fainter since 2026-12-13 (the user's call: too bright; 0.62 and 0.5
-- on the heal pulse before).
local FILL_TRANSPARENCY = 0.74
local FILL_PULSE_TRANSPARENCY = 0.64
local FILL_LIFT = 0.04

local function scaleSequence(sequence: NumberSequence, scale: number): NumberSequence
	local keypoints = {}
	for _, keypoint in sequence.Keypoints do
		table.insert(
			keypoints,
			NumberSequenceKeypoint.new(
				keypoint.Time,
				math.min(keypoint.Value * scale, MAX_PARTICLE_SIZE),
				math.min(keypoint.Envelope * scale, MAX_PARTICLE_SIZE)
			)
		)
	end
	return NumberSequence.new(keypoints)
end

-- A copy of an authored part, anchored and inert, `scale` times the size
-- (its attachments' offsets and its particles' size too).
local function inertCopy(template: BasePart, scale: number): BasePart
	local copy = template:Clone()
	copy.Anchored = true
	copy.CanCollide = false
	copy.CanQuery = false
	copy.CanTouch = false
	copy.CastShadow = false
	copy.Transparency = 1
	copy.Size *= scale
	for _, descendant in copy:GetDescendants() do
		if descendant:IsA("Attachment") then
			descendant.Position *= scale
		elseif descendant:IsA("ParticleEmitter") then
			descendant.Size = scaleSequence(descendant.Size, scale)
		end
	end
	return copy
end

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
	-- A name under GameAssets.Animations or an asset id (Water Dragon's
	-- hand seal since 2026-12-08).
	local asset = resolveAnimation(animationName)
	if not animator or not asset then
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

-- THE JUTSU SOUND (2026-12-08, the user's call): the hand-seal cast sound
-- Fire Blast, Lighting Shatter and Shadow Clone Barrage play, on the
-- caster, at their settings (3D, heard nearby).
local JUTSU_SOUND_ID = "rbxassetid://147722098"
local JUTSU_SOUND_VOLUME = 0.8
local function playJutsuSound(root: BasePart)
	local sound = Instance.new("Sound")
	sound.Name = "JutsuSound"
	sound.SoundId = JUTSU_SOUND_ID
	sound.Volume = JUTSU_SOUND_VOLUME
	sound.RollOffMode = Enum.RollOffMode.InverseTapered
	sound.RollOffMinDistance = 15
	sound.RollOffMaxDistance = 90
	sound.Parent = root
	sound:Play()
	GameClock.Debris(sound, 5)
end

-- A sound at `parent`, played once and cleared.
local function playSound(soundId: string, volume: number, parent: Instance)
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Volume = volume
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 20
	sound.RollOffMaxDistance = 140
	sound.Parent = parent
	sound:Play()
	GameClock.Debris(sound, 5)
end

-- A looping sound at `parent`, silent until faded in.
local function loopSound(soundId: string, parent: Instance): Sound
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Volume = 0
	sound.Looped = true
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 20
	sound.RollOffMaxDistance = 140
	sound.Parent = parent
	sound:Play()
	return sound
end

-- `sound` to `volume` over `seconds`, smoothly.
local function fadeSound(sound: Sound, volume: number, seconds: number)
	TweenService:Create(
		sound,
		TweenInfo.new(math.max(seconds, 0.05), Enum.EasingStyle.Sine, Enum.EasingDirection.InOut),
		{ Volume = volume }
	):Play()
end

-- Loaded ahead, so the first cast's sounds are not late (as Sound
-- instances: a bare id is fetched as an image and fails).
task.spawn(function()
	local sounds: { Instance } = {}
	for _, soundId in { CAST_SOUND_ID, EXTRA_CAST_SOUND_ID, AMBIENCE_SOUND_ID, HEAL_LOOP_SOUND_ID, JUTSU_SOUND_ID } do
		local sound = Instance.new("Sound")
		sound.SoundId = soundId
		table.insert(sounds, sound)
	end
	pcall(function()
		ContentProvider:PreloadAsync(sounds)
	end)
end)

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

	playSound(CAST_SOUND_ID, CAST_SOUND_VOLUME, root)
	playSound(EXTRA_CAST_SOUND_ID, EXTRA_CAST_SOUND_VOLUME, root)
	playJutsuSound(root)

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
	-- (The green ring, floor disc and heal ripples went 2026-12-08: they
	-- were placeholders under the sigil. The disc, unseen, carries the
	-- motes.)
	local flat = CFrame.Angles(0, 0, math.rad(90))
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

	--[ 1 ACTIVATION: the impact, and the sigil ]--
	-- THE SIGIL (2026-12-07, the artist's): GameAssets.VFX.HealingJutsu.Aura
	-- in place of the black seal, scaled out to the heal radius, fading in
	-- on the impact and turning slowly. Its FallingFlowers / FallingLeaves /
	-- FallingLeaves2 rose off the floor as authored: they are moved to a
	-- disc FALL_HEIGHT above it here and drift down, tumbling, every which
	-- way. (The black seal of strokes before.)
	local sealAt = CFrame.new(floorAt + Vector3.new(0, SEAL_LIFT, 0))
	local sigil: BasePart? = nil
	local sky: BasePart? = nil
	local sigilTargets: { any } = {}
	local sigilBase: CFrame? = nil
	-- The sigil's outer ring (studs), for the green fill.
	local fillRadius = radius
	local jutsuAssets = ReplicatedStorage.GameAssets.VFX:FindFirstChild(ASSET_FOLDER)
	local auraTemplate = jutsuAssets and jutsuAssets:FindFirstChild("Aura")
	if auraTemplate and auraTemplate:IsA("BasePart") then
		local scale = radius * 2 / math.max(auraTemplate.Size.X, 1)
		local copy = inertCopy(auraTemplate, scale)
		copy.CFrame = sealAt + Vector3.new(0, SIGIL_LIFT, 0)
		local fallers = inertCopy(auraTemplate, scale)
		fallers.Name = "FallingFrom"
		fallers.CFrame = sealAt + Vector3.new(0, FALL_HEIGHT, 0)
		for _, child in fallers:GetChildren() do
			if not (child:IsA("ParticleEmitter") and string.sub(child.Name, 1, 7) == "Falling") then
				child:Destroy()
			end
		end
		for _, child in copy:GetChildren() do
			if child:IsA("ParticleEmitter") and string.sub(child.Name, 1, 7) == "Falling" then
				child:Destroy()
			end
		end
		for _, descendant in copy:GetDescendants() do
			if descendant:IsA("ParticleEmitter") and descendant.Name == CIRCLE_EMITTER then
				descendant.Texture = CIRCLE_TEXTURE_NO_TEXT
				fillRadius = descendant.Size.Keypoints[1].Value * CIRCLE_RING_SHARE
			end
		end
		for _, emitter in fallers:GetChildren() do
			if emitter:IsA("ParticleEmitter") then
				emitter.EmissionDirection = Enum.NormalId.Bottom
				emitter.Speed = NumberRange.new(0.5, 2)
				emitter.Acceleration = Vector3.new(0, -FALL_ACCELERATION, 0)
				emitter.Drag = FALL_DRAG
				emitter.SpreadAngle = Vector2.new(FALL_SPREAD, FALL_SPREAD)
				emitter.Rotation = NumberRange.new(0, 360)
				emitter.RotSpeed = NumberRange.new(-FALL_SPIN, FALL_SPIN)
				emitter.Lifetime = NumberRange.new(FALL_LIFETIME * 0.8, FALL_LIFETIME * 1.2)
				emitter.LockedToPart = false
				emitter.Rate *= FALL_RATE_SHARE
			end
		end
		for _, descendant in copy:GetDescendants() do
			if
				descendant:IsA("ParticleEmitter")
				and descendant.Orientation == Enum.ParticleOrientation.VelocityPerpendicular
			then
				descendant.ZOffset = math.max(descendant.ZOffset, SIGIL_Z_OFFSET)
			end
		end
		sigilBase = copy.CFrame
		brightenGlow(copy, GLOW_LIGHT_EMISSION, GLOW_BRIGHTNESS, GLOW_OPACITY_SCALE)
		sigilTargets = vfxFade.capture(copy)
		vfxFade.capture(fallers, sigilTargets)
		vfxFade.apply(sigilTargets, 0)
		copy.Parent = folder
		fallers.Parent = folder
		sigil = copy
		sky = fallers
		-- Only once the lotus has fully bloomed (2026-12-09, the user's
		-- call; at the activation, 0.4 s in, before).
		task.spawn(vfxFade.run, sigilTargets, 0, 1, SIGIL_SLOW_FADE_SECONDS)
	end
	-- The green fill inside the sigil's ring (FILL_TEXTURE), in with the
	-- sigil from the cast (after it, for an hour on 2026-12-11).
	local fillHolder = part("Fill", Enum.PartType.Block, FILL_COLOR, 1)
	fillHolder.Size = Vector3.new(fillRadius * 2, 0.05, fillRadius * 2)
	fillHolder.CFrame = CFrame.new(floorAt + Vector3.new(0, FILL_LIFT, 0))
	fillHolder.Parent = folder
	local fill = Instance.new("Decal")
	fill.Face = Enum.NormalId.Top
	fill.Texture = FILL_TEXTURE
	fill.Color3 = FILL_COLOR
	fill.Transparency = 1
	fill.Parent = fillHolder
	-- Heal-tick pulses wait for the fade-in (a tween on the same
	-- property would cut it short) and stop for the fade-out.
	local fillSteady = false
	local fillGone = false
	local fillIn = TweenService:Create(
		fill,
		TweenInfo.new(SIGIL_SLOW_FADE_SECONDS, Enum.EasingStyle.Sine, Enum.EasingDirection.Out),
		{ Transparency = FILL_TRANSPARENCY }
	)
	fillIn.Completed:Once(function(state)
		fillSteady = state == Enum.PlaybackState.Completed and not fillGone
	end)
	fillIn:Play()
	-- The ambience from the cast, and the heal hum as the sigil shows; both
	-- on the sigil (the cast's floor without one), gone with the folder.
	local soundHome: Instance = sigil or folder
	if not sigil then
		local holder = Instance.new("Attachment")
		holder.WorldPosition = sealAt.Position
		holder.Parent = workspace.Terrain
		folder.Destroying:Once(function()
			holder:Destroy()
		end)
		soundHome = holder
	end
	local ambience = loopSound(AMBIENCE_SOUND_ID, soundHome)
	fadeSound(ambience, AMBIENCE_VOLUME, AMBIENCE_FADE_IN_SECONDS)
	local healLoop = loopSound(HEAL_LOOP_SOUND_ID, soundHome)
	-- The hum comes with the sigil.
	fadeSound(healLoop, HEAL_LOOP_VOLUME, SIGIL_SLOW_FADE_SECONDS)

	local impact = part("Impact", Enum.PartType.Block, CONFIG.chakra, 1)
	impact.Size = Vector3.one * 0.4
	impact.CFrame = CFrame.new(floorAt + Vector3.new(0, 0.5, 0))
	impact.Parent = folder
	local impactBurst = burst(impact, SPARK_TEXTURE, CONFIG.chakra, 0.9, 16, 0.6, 4)
	impactBurst.LightEmission = 1
	later(CONFIG.activationSeconds, function()
		impactBurst:Emit(26)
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
	local openEnds = LOTUS_OPEN_ENDS
	-- The artist's Pulse, out of the lotus PULSE_LEAD_SECONDS before it
	-- has fully opened (2026-12-08, the user's call: 0.25 s sooner).
	later(math.max(openEnds - PULSE_LEAD_SECONDS, 0), function()
		emitVFXPart(ASSET_FOLDER .. "/Pulse", bloom.CFrame, nil, {
			DefaultEmitCount = 1,
			Prepare = function(clone: BasePart)
				brightenGlow(clone, PULSE_GLOW_LIGHT_EMISSION, PULSE_GLOW_BRIGHTNESS, PULSE_GLOW_OPACITY_SCALE)
			end,
		})
	end)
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
		local angle = elapsed * SIGIL_TURN_RATE % 360
		if sigil and sigilBase then
			sigil.CFrame = sigilBase * CFrame.Angles(0, math.rad(angle), 0)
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
			if fillSteady then
				TweenService:Create(fill, pulse, { Transparency = FILL_PULSE_TRANSPARENCY }):Play()
			end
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
		-- The sounds fade with it.
		fadeSound(ambience, 0, away)
		fadeSound(healLoop, 0, away)
		-- The sigil fades, and its green fill with it.
		fillSteady = false
		fillGone = true
		TweenService:Create(fill, TweenInfo.new(away), { Transparency = 1 }):Play()
		if sigil and sky then
			vfxFade.disableEmitters(sigilTargets)
			task.spawn(vfxFade.run, sigilTargets, 1, 0, away)
		end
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
