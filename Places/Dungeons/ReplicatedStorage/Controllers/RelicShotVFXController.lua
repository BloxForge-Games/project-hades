--!strict
--[[
	Module: Controllers/RelicShotVFXController.lua
	Description:
	The ranged relics' own shots (2026-11-04; the server half is
	RelicGimmickService/Lib/relicShots). Each is fired WITH the gun shot
	that set its relic off, from the same muzzle and aim, on the same ARC
	the server flies (From, launch velocity To - From, and
	RelicTriggerData.Shot.Gravity) -- no homing -- until the server says
	where it landed:

	  PaintballShot   Magenta Paintball Gun: the Ice Arrow's pieces in pink
	                  (2026-11-05).
	  IceArrowShot    Frozen Blue Ice Crossbow: the Ice Arrow prefab
	                  (GameAssets.VFX.IceArrow: Release at the muzzle, the
	                  Arrow in flight, Impact where it lands).
	  VolleyballShot  Volleyball: the relic's own ball model, with the
	                  GameAssets.VFX.Volleyball Release at the muzzle and
	                  Impact where it lands.
	  SpiderArrowShot Mechatronic Spider (2026-12-07): the Travelers Bow's
	                  arrow at SPIDER_ARROW_SCALE, in the caster's Poison
	                  colour, on the bow's own arc; the bow's Impact,
	                  small and tinted, where it lands.
	  BrewShot        Witches Brew: the relic's own bottle, THROWN (Throw,
	                  not Launch): a high lob From -> To over Duration,
	                  tumbling end over end (the burst and puddle where it
	                  lands are the server's own effects).
	  RelicShotEnd    where a shot landed: it stops there and plays its end.

	A launch and its end share an id (the payload's Radius) per caster. A
	shot whose end never arrives stops after its Duration.

	FACING. The Ice Arrow and Volleyball prefabs look down their part's -Z,
	like a bullet
	(CFrame.new(from, to)), so CFrame.lookAt along the flight needs no
	correction.

	Game time throughout, so slow motion slows it. A Blitz module with no
	dependencies.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local getRelicModelTemplate = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Relic.getRelicModelTemplate)
local RelicTriggerData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicTriggerData)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local WeaponData = require(ReplicatedStorage.Submodules.Core.Shared.Data.WeaponData)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local relicProcColors = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.relicProcColors)
local resolveAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Weapon.resolveAnimation)

local ICE_ARROW_FOLDER = "IceArrow"
local ICE_RELEASE_VFX = ICE_ARROW_FOLDER .. "/Release"
local ICE_IMPACT_VFX = ICE_ARROW_FOLDER .. "/Impact"
local VOLLEYBALL_RELEASE_VFX = "Volleyball/Release"
local VOLLEYBALL_IMPACT_VFX = "Volleyball/Impact"
-- Magenta Paintball Gun's colour: the Ice Arrow's pieces, painted.
local PAINTBALL_COLOR = Color3.fromRGB(255, 60, 200)
-- Mechatronic Spider's arrows: the bow's, this much of its size (0.5
-- until 2026-12-08: it should look exactly like the bow's own).
local SPIDER_ARROW_WEAPON = "Travelers Bow"
local SPIDER_ARROW_SCALE = 1
local SPIDER_IMPACT_VFX = SPIDER_ARROW_WEAPON .. "/Impact"
-- Its sounds (2026-12-08): the bow's release on each arrow and the bow's
-- landing (RangedWeaponData gunShotSound, impactSounds.World), quiet,
-- since six go at once, each at its own pitch so they do not stack
-- into one loud sample.
local SPIDER_RELEASE_SOUND_ID = "rbxassetid://131139741604825"
local SPIDER_IMPACT_SOUND_ID = "rbxassetid://126298119160368"
local SPIDER_RELEASE_VOLUME = 0.25
local SPIDER_IMPACT_VOLUME = 0.15
local SPIDER_PITCH_MIN = 0.9
local SPIDER_PITCH_MAX = 1.2
local POTION_SIZE = 1.1
local BALL_FADE_SECONDS = 0.25
-- How long a landed shot stays for its trails and loose particles.
local CLEANUP_SECONDS = 1
-- The shooter's second draw for a relic shot that leaves after the
-- weapon's own (the double shot, 2026-11-05): which of the weapon's attack
-- animations, how fast, and its blend in.
local DOUBLE_SHOT_ANIMATION_INDEX = 1
local DOUBLE_SHOT_SPEED = 1.4
local DOUBLE_SHOT_FADE_SECONDS = 0.08
-- Sounds (2026-11-28): the Ice Arrow landing, and Witches Brew's bottle in
-- the air (faded in and out over BREW_SOUND_FADE_SECONDS).
local ICE_ARROW_IMPACT_SOUND_ID = "rbxassetid://80067573243829"
local ICE_ARROW_IMPACT_VOLUME = 0.5
-- The recording opens with about this much silence, which made the
-- impact sound late: it starts this far in.
local ICE_ARROW_IMPACT_SKIP_SECONDS = 0.2
-- Magenta Paintball Gun: the paintball leaving, and landing.
local PAINTBALL_SHOT_SOUND_ID = "rbxassetid://114994994288241"
local PAINTBALL_IMPACT_SOUND_ID = "rbxassetid://9113573976"
local PAINTBALL_VOLUME = 0.5
local BREW_TOSS_SOUND_ID = "rbxassetid://131413100923405"
local BREW_TOSS_VOLUME = 0.5
local BREW_SOUND_FADE_SECONDS = 0.15
-- Witches Brew's trail (2026-11-28): a smooth green ribbon behind the
-- bottle, this wide, each point of it living this long.
local BREW_TRAIL_WIDTH = 0.9
local BREW_TRAIL_SECONDS = 0.45

-- One loaded track per animation, per Animator.
local doubleShotTracks: { [Animator]: { [string]: AnimationTrack } } = setmetatable({}, { __mode = "k" }) :: any

-- The LOCAL player's double shot: one of their held ranged weapon's attack
-- animations (shootAnimations, or its single shootAnimation) played again
-- as the relic shot leaves. Played on the owner's client, it replicates to
-- everyone like any character animation.
local function playDoubleShot()
	local character = Players.LocalPlayer.Character
	local weaponName = character and character:GetAttribute(Attributes.EquippedWeapon)
	local data: any = if type(weaponName) == "string" then WeaponData[weaponName] else nil
	if not data then
		return
	end
	local list = data.shootAnimations
	local nameOrId = if type(list) == "table" and #list > 0
		then list[math.min(DOUBLE_SHOT_ANIMATION_INDEX, #list)]
		else data.shootAnimation
	local animation = resolveAnimation(nameOrId)
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	local animator = humanoid and humanoid:FindFirstChildOfClass("Animator")
	if not animation or not animator then
		return
	end
	local tracks: { [string]: AnimationTrack } = doubleShotTracks[animator] or {}
	doubleShotTracks[animator] = tracks
	local track: AnimationTrack = tracks[animation.AnimationId] or animator:LoadAnimation(animation)
	if not tracks[animation.AnimationId] then
		track.Priority = Enum.AnimationPriority.Action2
		tracks[animation.AnimationId] = track
	end
	track:Play(DOUBLE_SHOT_FADE_SECONDS)
	GameClock.SetAnimationSpeed(track, DOUBLE_SHOT_SPEED)
end

type Payload = {
	Kind: string,
	Caster: Player?,
	From: Vector3,
	To: Vector3,
	Radius: number,
	Duration: number,
	StartTime: number,
}

type Shot = {
	kind: string,
	caster: Player?,
	visual: Instance,
	-- Moves the visual to a CFrame.
	place: (cframe: CFrame) -> (),
	origin: Vector3,
	velocity: Vector3,
	gravity: Vector3,
	-- The flight's flat heading, for the end check.
	heading: Vector3,
	direction: Vector3,
	startedAt: number,
	maxSeconds: number,
	landedAt: Vector3?,
	done: boolean,
}

local RelicShotVFXController = {
	Name = "RelicShotVFXController",
}

local shots: { [string]: Shot } = {}

local function keyOf(caster: Player?, id: number): string
	return (if caster then tostring(caster.UserId) else "?") .. ":" .. tostring(math.round(id))
end

local function effectParent(): Instance
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	return (ignore and ignore:FindFirstChild("ArcaneSpells")) or ignore or workspace
end

local function quiet(part: BasePart)
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
end

local function positionalSound(soundId: string, volume: number, parent: Instance): Sound
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Volume = volume
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 20
	sound.RollOffMaxDistance = 140
	sound.Parent = parent
	return sound
end

-- The Ice Arrow's in-flight part, ready to fly.
local function makeArrow(): BasePart?
	local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
	local vfx = gameAssets and gameAssets:FindFirstChild("VFX")
	local folder = vfx and vfx:FindFirstChild(ICE_ARROW_FOLDER)
	local template = folder and folder:FindFirstChild("Arrow")
	if not (template and template:IsA("BasePart")) then
		warn("[RelicShotVFXController] Missing GameAssets.VFX.IceArrow.Arrow")
		return nil
	end
	local arrow = template:Clone()
	quiet(arrow)
	for _, descendant in arrow:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
			descendant.Massless = true
		end
	end
	return arrow
end

local function scaleSequence(sequence: NumberSequence, scale: number): NumberSequence
	local keypoints = {}
	for _, keypoint in sequence.Keypoints do
		table.insert(
			keypoints,
			NumberSequenceKeypoint.new(keypoint.Time, keypoint.Value * scale, keypoint.Envelope * scale)
		)
	end
	return NumberSequence.new(keypoints)
end

-- The Travelers Bow's arrow (GameAssets.Bullets), scaled down and in the
-- caster's Poison colour (green, or Death Venom's purple).
local function makeSpiderArrow(caster: Player?): BasePart?
	local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
	local bullets = gameAssets and gameAssets:FindFirstChild("Bullets")
	local folder = bullets and bullets:FindFirstChild(SPIDER_ARROW_WEAPON)
	local template = folder and folder:FindFirstChild("Bullet")
	if not (template and template:IsA("BasePart")) then
		return nil
	end
	local relicController = Blitz.OptionalController("RelicController")
	local relics = caster and relicController and relicController:GetRelicsFromUserId(caster.UserId)
	local tint = relicProcColors.poison(relics)
	local sequence = ColorSequence.new(tint)
	local arrow = template:Clone()
	quiet(arrow)
	arrow.Size *= SPIDER_ARROW_SCALE
	for _, descendant in arrow:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.Size *= SPIDER_ARROW_SCALE
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
			descendant.Massless = true
			if descendant.Transparency < 1 then
				descendant.Color = tint
			end
		elseif descendant:IsA("SpecialMesh") then
			descendant.Scale *= SPIDER_ARROW_SCALE
			descendant.Offset *= SPIDER_ARROW_SCALE
		elseif descendant:IsA("Attachment") then
			descendant.Position *= SPIDER_ARROW_SCALE
		elseif descendant:IsA("ParticleEmitter") then
			descendant.Size = scaleSequence(descendant.Size, SPIDER_ARROW_SCALE)
			descendant.Color = sequence
		elseif descendant:IsA("Trail") then
			descendant.WidthScale = scaleSequence(descendant.WidthScale, SPIDER_ARROW_SCALE)
			descendant.Color = sequence
		elseif descendant:IsA("Beam") then
			descendant.Width0 *= SPIDER_ARROW_SCALE
			descendant.Width1 *= SPIDER_ARROW_SCALE
			descendant.Color = sequence
		end
	end
	if arrow.Transparency < 1 then
		arrow.Color = tint
	end
	return arrow
end

-- A relic's own model, its pickup sparkle removed (the Volleyball, the
-- Witches Brew bottle).
local function makeRelicModel(relicName: string): Model?
	local template = getRelicModelTemplate(relicName)
	if not (template and template:IsA("Model")) then
		warn("[RelicShotVFXController] No model for " .. relicName .. " under GameAssets.Relics")
		return nil
	end
	local ball = template:Clone()
	local primary = ball.PrimaryPart
	local sparkle = primary and primary:FindFirstChild("RelicParticleAttachment")
	if sparkle then
		sparkle:Destroy()
	end
	for _, descendant in ball:GetDescendants() do
		if descendant:IsA("BasePart") then
			quiet(descendant)
		end
	end
	return ball
end

-- Poison's green, or Death Venom's purple for its caster (relicProcColors).
local function makePotion(caster: Player?): BasePart
	local relicController = Blitz.OptionalController("RelicController")
	local relics = caster and relicController and relicController:GetRelicsFromUserId(caster.UserId)
	local potion = Instance.new("Part")
	potion.Name = "BrewShot"
	potion.Shape = Enum.PartType.Ball
	potion.Size = Vector3.one * POTION_SIZE
	potion.Color = relicProcColors.poison(relics)
	potion.Material = Enum.Material.Neon
	potion.Transparency = 0.25
	potion.CastShadow = false
	quiet(potion)
	return potion
end

local function ballEmitters(ball: Model): { ParticleEmitter }
	local list = {}
	local primary = ball.PrimaryPart
	local active = primary and primary:FindFirstChild("ActiveAttachment")
	if active then
		for _, child in active:GetChildren() do
			if child:IsA("ParticleEmitter") then
				table.insert(list, child)
			end
		end
	end
	return list
end

-- The shot's end where it landed (or ran out), then its cleanup.
local function finish(shot: Shot, position: Vector3)
	shot.done = true
	local visual = shot.visual
	local facing = CFrame.lookAt(position, position + shot.direction)
	shot.place(facing)
	if (shot.kind == "IceArrowShot" or shot.kind == "PaintballShot") and visual:IsA("BasePart") then
		if shot.kind == "IceArrowShot" then
			local impact = positionalSound(ICE_ARROW_IMPACT_SOUND_ID, ICE_ARROW_IMPACT_VOLUME, visual)
			impact.TimePosition = ICE_ARROW_IMPACT_SKIP_SECONDS
			impact:Play()
		else
			positionalSound(PAINTBALL_IMPACT_SOUND_ID, PAINTBALL_VOLUME, visual):Play()
		end
		emitVFXPart(
			ICE_IMPACT_VFX,
			facing,
			nil,
			if shot.kind == "PaintballShot" then { Color = PAINTBALL_COLOR } else nil
		)
		for _, descendant in visual:GetDescendants() do
			if descendant:IsA("ParticleEmitter") then
				descendant.Enabled = false
				if descendant.LockedToPart then
					descendant:Clear()
				end
			elseif descendant:IsA("Trail") then
				descendant.Enabled = false
			end
		end
	elseif shot.kind == "SpiderArrowShot" and visual:IsA("BasePart") then
		local landing = positionalSound(SPIDER_IMPACT_SOUND_ID, SPIDER_IMPACT_VOLUME, visual)
		landing.PlaybackSpeed = SPIDER_PITCH_MIN + math.random() * (SPIDER_PITCH_MAX - SPIDER_PITCH_MIN)
		landing:Play()
		local relicController = Blitz.OptionalController("RelicController")
		local caster = shot.caster
		local relics = caster and relicController and relicController:GetRelicsFromUserId(caster.UserId)
		emitVFXPart(
			SPIDER_IMPACT_VFX,
			facing,
			nil,
			{ Tint = relicProcColors.poison(relics), Scale = SPIDER_ARROW_SCALE }
		)
		for _, descendant in visual:GetDescendants() do
			if descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") or descendant:IsA("Beam") then
				(descendant :: any).Enabled = false
			elseif descendant:IsA("BasePart") then
				descendant.Transparency = 1
			end
		end
		visual.Transparency = 1
	elseif shot.kind == "VolleyballShot" and visual:IsA("Model") then
		emitVFXPart(VOLLEYBALL_IMPACT_VFX, facing)
		for _, emitter in ballEmitters(visual) do
			emitter:Emit(5)
		end
		local sounds = ReplicatedStorage:FindFirstChild("GameAssets")
		local sound = sounds and sounds:FindFirstChild("Sounds") and sounds.Sounds:FindFirstChild("Volleyball")
		if sound and sound:IsA("Sound") and visual.PrimaryPart then
			local clone = sound:Clone()
			clone.Parent = visual.PrimaryPart
			clone.TimePosition = 0.2
			clone:Play()
		end
		for _, descendant in visual:GetDescendants() do
			if descendant:IsA("BasePart") then
				GameClock.Tween(descendant, TweenInfo.new(BALL_FADE_SECONDS, Enum.EasingStyle.Cubic), {
					Transparency = 1,
				}):Play()
			end
		end
	elseif visual:IsA("BasePart") then
		visual.Transparency = 1
	end
	GameClock.Debris(visual, CLEANUP_SECONDS)
end

-- Where an arc is `t` seconds in, and which way it is heading.
local function arcAt(origin: Vector3, velocity: Vector3, gravity: Vector3, t: number): (Vector3, Vector3)
	return origin + velocity * t + gravity * (0.5 * t * t), velocity + gravity * t
end

-- The gravity a shot flies under: an Ice Arrow from a caster holding a
-- ballisticAim weapon follows that weapon's arc (its drop; relicShots
-- follow, 2026-11-05); everything else the relic shots' own. A followed
-- shot flown slower than the weapon (relicShots followSpeedScale) falls
-- by the square of that share, so it keeps the weapon's arc.
local function gravityFor(payload: Payload, velocity: Vector3): number
	if payload.Kind == "SpiderArrowShot" then
		local bow: any = WeaponData[SPIDER_ARROW_WEAPON]
		local drop = bow and tonumber(bow.drop)
		if drop then
			return drop
		end
	end
	if (payload.Kind == "IceArrowShot" or payload.Kind == "PaintballShot") and payload.Caster then
		local character = payload.Caster.Character
		local weaponName = character and character:GetAttribute(Attributes.EquippedWeapon)
		local weapon = if type(weaponName) == "string" then WeaponData[weaponName] else nil
		if weapon and weapon.ballisticAim == true and tonumber(weapon.drop) then
			local weaponSpeed = tonumber(weapon.velocity)
			local scale = if weaponSpeed and weaponSpeed > 0 then velocity.Magnitude / weaponSpeed else 1
			return (tonumber(weapon.drop) :: number) * scale * scale
		end
	end
	return RelicTriggerData.Shot.Gravity
end

local function flat(vector: Vector3): Vector3
	return Vector3.new(vector.X, 0, vector.Z)
end

-- The Paintball's second draw (Neutral's PaintballDraw): the shooter's own
-- client plays it `delay` seconds after the shot that set it off, so its
-- release meets the Paintball leaving (2026-11-08).
function RelicShotVFXController.DoubleShot(_self: typeof(RelicShotVFXController), caster: Player?, delay: number)
	if caster ~= Players.LocalPlayer then
		return
	end
	if delay > 0 then
		GameClock.Delay(delay, playDoubleShot)
	else
		playDoubleShot()
	end
end

function RelicShotVFXController.Launch(_self: typeof(RelicShotVFXController), payload: Payload)
	local velocity = payload.To - payload.From
	if velocity.Magnitude < 1e-3 or payload.Duration <= 0 then
		return
	end
	local direction = velocity
	local origin = payload.From
	local facing = CFrame.lookAt(origin, origin + direction)

	local visual: Instance? = nil
	local place: ((CFrame) -> ())? = nil
	if payload.Kind == "IceArrowShot" or payload.Kind == "PaintballShot" then
		local painted = payload.Kind == "PaintballShot"
		-- (The Paintball's draw plays ahead of it: DoubleShot, 2026-11-08.)
		local arrow = makeArrow()
		if arrow then
			emitVFXPart(ICE_RELEASE_VFX, facing, nil, if painted then { Color = PAINTBALL_COLOR } else nil)
			if painted then
				local paint = ColorSequence.new(PAINTBALL_COLOR)
				for _, descendant in arrow:GetDescendants() do
					if descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") or descendant:IsA("Beam") then
						(descendant :: any).Color = paint
					elseif descendant:IsA("BasePart") then
						descendant.Color = PAINTBALL_COLOR
					end
				end
			end
			arrow.CFrame = facing
			arrow.Parent = effectParent()
			if painted then
				positionalSound(PAINTBALL_SHOT_SOUND_ID, PAINTBALL_VOLUME, arrow):Play()
			end
			for _, descendant in arrow:GetDescendants() do
				if descendant:IsA("ParticleEmitter") then
					local count = descendant:GetAttribute("EmitCount")
					if typeof(count) == "number" and count > 0 then
						descendant:Emit(count)
					end
				elseif descendant:IsA("Trail") then
					descendant.Enabled = true
				end
			end
			visual = arrow
			place = function(cframe: CFrame)
				arrow.CFrame = cframe
			end
		end
	elseif payload.Kind == "SpiderArrowShot" then
		local arrow = makeSpiderArrow(payload.Caster)
		if arrow then
			arrow.CFrame = facing
			arrow.Parent = effectParent()
			local release = positionalSound(SPIDER_RELEASE_SOUND_ID, SPIDER_RELEASE_VOLUME, arrow)
			release.PlaybackSpeed = SPIDER_PITCH_MIN + math.random() * (SPIDER_PITCH_MAX - SPIDER_PITCH_MIN)
			release:Play()
			for _, descendant in arrow:GetDescendants() do
				if descendant:IsA("Trail") then
					descendant.Enabled = true
				end
			end
			visual = arrow
			place = function(cframe: CFrame)
				arrow.CFrame = cframe
			end
		end
	elseif payload.Kind == "VolleyballShot" then
		local ball = makeRelicModel(RelicNames.Volleyball)
		if ball then
			emitVFXPart(VOLLEYBALL_RELEASE_VFX, facing)
			ball:PivotTo(facing)
			ball.Parent = effectParent()
			for _, emitter in ballEmitters(ball) do
				emitter.Enabled = false
				emitter:Emit(5)
			end
			visual = ball
			place = function(cframe: CFrame)
				ball:PivotTo(cframe)
			end
		end
	end
	if not visual or not place then
		return
	end

	local shot: Shot = {
		kind = payload.Kind,
		caster = payload.Caster,
		visual = visual,
		place = place,
		origin = origin,
		velocity = velocity,
		gravity = Vector3.new(0, -gravityFor(payload, velocity), 0),
		heading = if flat(velocity).Magnitude > 1e-3 then flat(velocity).Unit else Vector3.zero,
		direction = velocity.Unit,
		startedAt = GameClock.Now(),
		maxSeconds = payload.Duration,
		landedAt = nil,
		done = false,
	}
	local key = keyOf(payload.Caster, payload.Radius)
	shots[key] = shot

	task.spawn(function()
		while not shot.done and visual.Parent do
			RunService.RenderStepped:Wait()
			local elapsed = math.min(GameClock.Now() - shot.startedAt, shot.maxSeconds)
			local position, heading = arcAt(shot.origin, shot.velocity, shot.gravity, elapsed)
			if heading.Magnitude > 1e-3 then
				shot.direction = heading.Unit
			end
			local landedAt = shot.landedAt
			if landedAt then
				-- Stop once it has come as far (along the ground) as the spot
				-- the server says it hit; a shot fired straight up or down
				-- stops on the next frame.
				local reached = (position - shot.origin):Dot(shot.heading)
				local target = (landedAt - shot.origin):Dot(shot.heading)
				if shot.heading == Vector3.zero or reached >= target then
					finish(shot, landedAt)
					break
				end
			end
			shot.place(CFrame.lookAt(position, position + shot.direction))
			if elapsed >= shot.maxSeconds then
				finish(shot, position)
				break
			end
		end
		if shots[key] == shot then
			shots[key] = nil
		end
	end)
end

-- Witches Brew's throw: the relic's bottle lobbed From -> To over Duration
-- on a high arc (the relic's data: arcHeight + arcPerStud a stud, up to
-- arcMaxHeight), tumbling forward end over end at spinTurnsPerSecond. It
-- is gone when it lands; the server's burst and puddle take over there.
function RelicShotVFXController.Throw(_self: typeof(RelicShotVFXController), payload: Payload)
	local from, to = payload.From, payload.To
	local seconds = payload.Duration
	if seconds <= 0 then
		return
	end
	local brew: any = RelicData[RelicNames["Witches Brew"]].data or {}
	local distance = (to - from).Magnitude
	local arc = math.min((brew.arcHeight or 5) + (brew.arcPerStud or 0.2) * distance, brew.arcMaxHeight or 11)
	local spin = (brew.spinTurnsPerSecond or 1.6) * 2 * math.pi
	local heading = flat(to - from)
	heading = if heading.Magnitude > 1e-3 then heading.Unit else Vector3.new(0, 0, -1)

	local visual: Instance
	local place: (CFrame) -> ()
	local bottle = makeRelicModel(RelicNames["Witches Brew"])
	if bottle then
		visual = bottle
		place = function(cframe: CFrame)
			bottle:PivotTo(cframe)
		end
	else
		local potion = makePotion(payload.Caster)
		visual = potion
		place = function(cframe: CFrame)
			potion.CFrame = cframe
		end
	end
	place(CFrame.lookAt(from, from + heading))
	visual.Parent = effectParent()

	-- The trail and the toss sound ride a carrier that follows the bottle
	-- WITHOUT its tumble, so the ribbon stays smooth.
	local carrier = Instance.new("Part")
	carrier.Name = "BrewTrail"
	carrier.Size = Vector3.one * 0.2
	carrier.Transparency = 1
	quiet(carrier)
	carrier.CFrame = CFrame.new(from)
	local top = Instance.new("Attachment")
	top.Position = Vector3.new(0, BREW_TRAIL_WIDTH / 2, 0)
	top.Parent = carrier
	local bottom = Instance.new("Attachment")
	bottom.Position = Vector3.new(0, -BREW_TRAIL_WIDTH / 2, 0)
	bottom.Parent = carrier
	local trail = Instance.new("Trail")
	trail.Attachment0 = top
	trail.Attachment1 = bottom
	trail.FaceCamera = true
	trail.Lifetime = BREW_TRAIL_SECONDS
	trail.MinLength = 0.05
	trail.LightEmission = 0.6
	trail.LightInfluence = 0
	trail.Color = ColorSequence.new(relicProcColors.POISON)
	trail.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.25),
		NumberSequenceKeypoint.new(1, 1),
	})
	trail.WidthScale = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1),
		NumberSequenceKeypoint.new(1, 0),
	})
	trail.Parent = carrier
	carrier.Parent = effectParent()
	local toss = positionalSound(BREW_TOSS_SOUND_ID, 0, carrier)
	toss:Play()
	GameClock.Tween(toss, TweenInfo.new(BREW_SOUND_FADE_SECONDS), { Volume = BREW_TOSS_VOLUME }):Play()

	local began = payload.StartTime
	task.spawn(function()
		while visual.Parent do
			local elapsed = math.max(GameClock.Now() - began, 0)
			local alpha = math.min(elapsed / seconds, 1)
			if alpha >= 1 then
				break
			end
			local point = from:Lerp(to, alpha) + Vector3.new(0, 4 * arc * alpha * (1 - alpha), 0)
			-- Upright in the hand, then tipping forward over and over.
			place(CFrame.lookAt(point, point + heading) * CFrame.Angles(-spin * elapsed, 0, 0))
			carrier.CFrame = CFrame.new(point)
			RunService.RenderStepped:Wait()
		end
		visual:Destroy()
		-- The ribbon runs out and the sound fades where the bottle broke.
		trail.Enabled = false
		GameClock.Tween(toss, TweenInfo.new(BREW_SOUND_FADE_SECONDS), { Volume = 0 }):Play()
		GameClock.Debris(carrier, math.max(BREW_TRAIL_SECONDS, BREW_SOUND_FADE_SECONDS) + 0.1)
	end)
end

-- Where a shot landed: it flies on to that spot and stops there.
function RelicShotVFXController.Land(_self: typeof(RelicShotVFXController), payload: Payload)
	local shot = shots[keyOf(payload.Caster, payload.Radius)]
	if shot and not shot.done then
		shot.landedAt = payload.From
	end
end

return RelicShotVFXController
