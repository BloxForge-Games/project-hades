--!strict
-- Eight Trigrams Rotation, client side (2026-11-29; this module was Sand
-- Armor's until then). Since 2026-12-07 it is the artist's VFX, from
-- GameAssets.VFX.Rotation (the code-built dome, ribbons, trigram mark and
-- chakra shells went, and so did the spin):
--   THE CAST: Startup bursts out to `releaseRadius` as the server's pulse
--   throws the mobs back (the caster invulnerable for
--   `invulnerableAfterSeconds`).
--   THE ZONE (`zoneSeconds`): YinYangGround, scaled out to `zoneRadius`,
--   fades in slowly where the caster stood and turns slowly. Every living
--   player standing in it wears a light-blue Highlight and BottomPart's
--   PlayerGround under their feet, welded to them: the sign of the damage
--   reduction and the projectile reflect, found by this client the way the
--   server finds who to protect.
-- The invulnerability, the hits, the push, the stun and the zone's damage
-- reduction are the server's (VFXService/ServerCasts/EightTrigramsRotation).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local vfxFade = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.vfxFade)
local resolveAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Weapon.resolveAnimation)
local loadOneShotAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.loadOneShotAnimation)

local SPELL = ArcaneNames["Eight Trigrams Rotation"]
local ASSET_FOLDER = "Rotation"
-- The floor under the caster's root.
local FLOOR_DROP = 2.9
-- The zone part sits this far above the floor.
local ZONE_LIFT = 0.1
-- Particles larger than the editor's 10 studs are drawn; the scaled
-- Startup and ground go past it.
local MAX_PARTICLE_SIZE = 60
local ZONE_FADE_IN_SECONDS = 1.2
local ZONE_FADE_OUT_SECONDS = 0.5
-- The zone's slow turn (degrees a second), given to the yin-yang.
local ZONE_TURN_RATE = 20
-- The rings and ripples draw this far back, under the yin-yang (which
-- stays at 0, so players standing on it draw over it: 10 as authored
-- put it over them, 2026-12-08).
local ZONE_UNDER_Z = -1
-- The yin-yang as a glowing glyph, not a flat black-and-white disc
-- (2026-12-08): additive, so its black half drops out and its white
-- half glows this blue.
local ZONE_GLYPH_COLOR = Color3.fromRGB(150, 225, 255)
local ZONE_GLYPH_LIGHT = 1
local ZONE_GLYPH_TRANSPARENCY = 0.15
-- THE BURST's extra layers (2026-12-08): the Rasenshuriken's ground
-- charge (smoke, rings, wind on the floor) and its release (the wind
-- swirl), scaled to the pulse and tinted the zone's blue, plus a ring of
-- ground dust.
local BURST_GROUND_VFX = "Rasenshuriken/GroundCharge"
local BURST_WIND_VFX = "Rasenshuriken/Release"
local BURST_DUST_VFX = "GroundDust"
local BURST_TINT = Color3.fromRGB(170, 230, 255)
-- Each layer's reach as a share of the pulse's, and the wind's height
-- off the floor.
local BURST_GROUND_SHARE = 1
local BURST_WIND_SHARE = 0.8
local BURST_DUST_SHARE = 0.9
local BURST_WIND_LIFT = 2
-- The mark on a protected player.
local GUARD_FILL = Color3.fromRGB(120, 210, 255)
local GUARD_OUTLINE = Color3.fromRGB(190, 236, 255)
local GUARD_FILL_TRANSPARENCY = 0.6
local GUARD_OUTLINE_TRANSPARENCY = 0.25
local GUARD_FADE_SECONDS = 0.25
-- PlayerGround's centre under the root (its bottom on the floor).
local GUARD_GROUND_DROP = FLOOR_DROP - 0.35
-- The cast animation (ArcaneData castAnimation: Water Dragon's hand seal
-- since 2026-12-08), played over this long as Water Dragon plays it.
local CAST_PLAY_SECONDS = 1.1
local CAST_FADE_IN = 0.15

local function effectsFolder(): Instance
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	return (ignore and ignore:FindFirstChild("ArcaneSpells")) or ignore or workspace
end

local function asset(name: string): Instance?
	local vfx = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	local folder = vfx and vfx:FindFirstChild(ASSET_FOLDER)
	return folder and folder:FindFirstChild(name)
end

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
-- (its attachments' offsets and its particles' size and speed too).
local function copyPart(template: BasePart, scale: number): BasePart
	local copy = template:Clone()
	copy.Anchored = true
	copy.CanCollide = false
	copy.CanQuery = false
	copy.CanTouch = false
	copy.CastShadow = false
	copy.Size *= scale
	for _, descendant in copy:GetDescendants() do
		if descendant:IsA("Attachment") then
			descendant.Position *= scale
		elseif descendant:IsA("ParticleEmitter") then
			descendant.Size = scaleSequence(descendant.Size, scale)
			descendant.Speed = NumberRange.new(descendant.Speed.Min * scale, descendant.Speed.Max * scale)
		end
	end
	return copy
end

-- An authored part's width (X), or 1.
local function widthOf(path: string): number
	local vfx = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	local node: Instance? = vfx
	for _, name in string.split(path, "/") do
		node = node and node:FindFirstChild(name)
	end
	return if node and node:IsA("BasePart") then math.max(node.Size.X, 1) else 1
end

-- THE BURST's extra layers at the floor, out to `reach`.
local function burst(floor: Vector3, reach: number)
	emitVFXPart(BURST_GROUND_VFX, CFrame.new(floor), nil, {
		Scale = reach * 2 * BURST_GROUND_SHARE / widthOf(BURST_GROUND_VFX),
		MaxParticleSize = MAX_PARTICLE_SIZE,
		GroundSnapDistance = 8,
		GroundLift = 0,
		Tint = BURST_TINT,
	})
	emitVFXPart(BURST_WIND_VFX, CFrame.new(floor + Vector3.new(0, BURST_WIND_LIFT, 0)), nil, {
		Scale = reach * 2 * BURST_WIND_SHARE / widthOf(BURST_WIND_VFX),
		MaxParticleSize = MAX_PARTICLE_SIZE,
		Tint = BURST_TINT,
	})
	emitVFXPart(BURST_DUST_VFX, CFrame.new(floor), nil, {
		Scale = reach * 2 * BURST_DUST_SHARE / widthOf(BURST_DUST_VFX),
		MaxParticleSize = MAX_PARTICLE_SIZE,
		GroundSnapDistance = 8,
		GroundLift = 0,
		Tint = BURST_TINT,
	})
end

-- The zone left where the caster stood, for `seconds`, out to `radius`.
local function zone(floor: Vector3, radius: number, seconds: number)
	local template = asset("YinYangGround")
	if not template or not template:IsA("BasePart") then
		return
	end
	local folder = Instance.new("Folder")
	folder.Name = "RotationZone"
	local ground = copyPart(template, radius * 2 / math.max(template.Size.X, 1))
	ground.CFrame = CFrame.new(floor + Vector3.new(0, ZONE_LIFT, 0))
	ground.Parent = folder
	-- The yin-yang (the emitter with a fixed angle and no spin) is ONE
	-- particle that lives the whole zone and turns at the zone's rate: as
	-- authored (one a second, each living a second) the next one came a
	-- frame early or late and it flickered (2026-12-07). The rest keep
	-- emitting under it.
	local marks: { ParticleEmitter } = {}
	for _, descendant in ground:GetDescendants() do
		if not descendant:IsA("ParticleEmitter") then
			continue
		end
		local still = descendant.RotSpeed.Min == 0 and descendant.RotSpeed.Max == 0
		if still and descendant.Rotation.Min == descendant.Rotation.Max then
			descendant.Enabled = false
			descendant.Lifetime = NumberRange.new(seconds + 1)
			descendant.RotSpeed = NumberRange.new(ZONE_TURN_RATE)
			descendant.ZOffset = 0
			descendant.Color = ColorSequence.new(ZONE_GLYPH_COLOR)
			descendant.LightEmission = ZONE_GLYPH_LIGHT
			descendant.Transparency = NumberSequence.new(ZONE_GLYPH_TRANSPARENCY)
			table.insert(marks, descendant)
		else
			descendant.ZOffset = math.min(descendant.ZOffset, ZONE_UNDER_Z)
		end
	end
	local targets = vfxFade.capture(ground)
	vfxFade.apply(targets, 0)
	folder.Parent = effectsFolder()
	for _, mark in marks do
		mark:Emit(1)
	end
	task.spawn(vfxFade.run, targets, 0, 1, ZONE_FADE_IN_SECONDS)

	-- The players standing in it.
	type Guard = { highlight: Highlight, under: BasePart }
	local guards: { [Player]: Guard } = {}
	local underTemplate = asset("BottomPart")
	local underPart = underTemplate and underTemplate:FindFirstChildWhichIsA("BasePart", true)
	local fade = TweenInfo.new(GUARD_FADE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	local closing = false
	local function dropGuard(other: Player)
		local guard = guards[other]
		if not guard then
			return
		end
		guards[other] = nil
		TweenService:Create(guard.highlight, fade, { FillTransparency = 1, OutlineTransparency = 1 }):Play()
		GameClock.Debris(guard.highlight, GUARD_FADE_SECONDS + 0.05)
		for _, descendant in guard.under:GetDescendants() do
			if descendant:IsA("ParticleEmitter") then
				descendant.Enabled = false
			end
		end
		GameClock.Debris(guard.under, 1.5)
	end
	local function addGuard(otherCharacter: Model, otherRoot: BasePart): Guard
		local highlight = Instance.new("Highlight")
		highlight.Name = "RotationGuard"
		highlight.FillColor = GUARD_FILL
		highlight.OutlineColor = GUARD_OUTLINE
		highlight.FillTransparency = 1
		highlight.OutlineTransparency = 1
		highlight.DepthMode = Enum.HighlightDepthMode.Occluded
		highlight.Adornee = otherCharacter
		highlight.Parent = otherCharacter
		TweenService:Create(highlight, fade, {
			FillTransparency = GUARD_FILL_TRANSPARENCY,
			OutlineTransparency = GUARD_OUTLINE_TRANSPARENCY,
		}):Play()
		local under: BasePart
		if underPart and underPart:IsA("BasePart") then
			under = copyPart(underPart, 1)
		else
			under = Instance.new("Part")
			under.Transparency = 1
			under.Size = Vector3.one
		end
		-- Welded under their feet, so it goes where they go.
		under.Name = "RotationGuardGround"
		under.Anchored = false
		under.Massless = true
		under.CanCollide = false
		under.CanQuery = false
		under.CanTouch = false
		under.CFrame = otherRoot.CFrame * CFrame.new(0, -GUARD_GROUND_DROP, 0)
		local weld = Instance.new("WeldConstraint")
		weld.Part0 = under
		weld.Part1 = otherRoot
		weld.Parent = under
		under.Parent = folder
		return { highlight = highlight, under = under }
	end
	local function updateGuards()
		for _, other in Players:GetPlayers() do
			local otherCharacter = other.Character
			local humanoid = otherCharacter and otherCharacter:FindFirstChildOfClass("Humanoid")
			local otherRoot = otherCharacter and otherCharacter:FindFirstChild("HumanoidRootPart")
			local inside = false
			if not closing and humanoid and humanoid.Health > 0 and otherRoot and otherRoot:IsA("BasePart") then
				local offset = otherRoot.Position - floor
				inside = Vector3.new(offset.X, 0, offset.Z).Magnitude <= radius
			end
			local guard: Guard? = guards[other]
			if guard and (not guard.under.Parent or not guard.highlight.Parent) then
				-- Respawned (or the parts were cleared): build them again.
				dropGuard(other)
				guard = nil
			end
			if not inside or not otherCharacter or not otherRoot or not otherRoot:IsA("BasePart") then
				dropGuard(other)
			elseif not guard then
				guards[other] = addGuard(otherCharacter, otherRoot)
			end
		end
		-- Someone who left the game.
		for other in guards do
			if not other.Parent then
				dropGuard(other)
			end
		end
	end

	local heartbeat: RBXScriptConnection
	heartbeat = RunService.Heartbeat:Connect(function()
		if not folder.Parent then
			heartbeat:Disconnect()
			closing = true
			for other in guards do
				dropGuard(other)
			end
			return
		end
		updateGuards()
	end)
	GameClock.Delay(math.max(seconds - ZONE_FADE_OUT_SECONDS, 0), function()
		if not folder.Parent then
			return
		end
		closing = true
		updateGuards()
		vfxFade.disableEmitters(targets)
		task.spawn(vfxFade.run, targets, 1, 0, ZONE_FADE_OUT_SECONDS)
	end)
	GameClock.Debris(folder, seconds + 1)
end

return function(player: Player, preload: boolean?)
	local character = player.Character
	if preload or not character then
		return
	end
	local data = ArcaneData[SPELL]
	local root = character:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then
		return
	end
	local sound = ReplicatedStorage.GameAssets.Sounds:FindFirstChild(data.castSound)
	if sound and sound:IsA("Sound") then
		local copy = sound:Clone()
		copy.Parent = root
		copy:Play()
		GameClock.Debris(copy, 4)
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local animator = humanoid and humanoid:FindFirstChildOfClass("Animator")
	local animation = resolveAnimation(data.castAnimation)
	if animator and animation then
		local track = loadOneShotAnimation(animator, animation)
		track.Priority = Enum.AnimationPriority.Action4
		local length = if track.Length > 0 then track.Length else CAST_PLAY_SECONDS
		track:Play(CAST_FADE_IN, 1, length / CAST_PLAY_SECONDS)
	end
	local floor = root.Position - Vector3.new(0, FLOOR_DROP, 0)
	local reach = data.releaseRadius or (data.hitboxSize and data.hitboxSize.X) or 10

	-- The pulse: Startup out to the release radius.
	local startup = asset("Startup")
	if startup and startup:IsA("BasePart") then
		emitVFXPart(ASSET_FOLDER .. "/Startup", CFrame.new(floor), nil, {
			Scale = reach * 2 / math.max(startup.Size.X, 1),
			MaxParticleSize = MAX_PARTICLE_SIZE,
			GroundSnapDistance = 8,
			GroundLift = 0,
		})
	end
	burst(floor, reach)

	zone(floor, data.zoneRadius or reach, data.zoneSeconds or 8)
end
