--!strict
--[[
	Chidori, client side. Its own animation and effects since 2026-11-28
	(Wind Bomb's module 1:1 before): the caster charges lightning in the
	left hand (2026-11-29; the right arm before), lunges, and the strike
	bursts where the hitbox lands.

	Assets (place file):
	  GameAssets.Animations.ChidoriAnimation  the cast. It has no markers,
	                                          so the beats below are timed
	                                          (read off its poses: the lunge
	                                          starts about 1.45 s in).
	  GameAssets.VFX.Chidori.Chidori          the charge: a part whose
	                                          emitters stream, welded to the
	                                          left hand until the strike.
	  GameAssets.VFX.Chidori.Impact           the strike: a one-shot burst
	                                          (emitVFXPart, EmitCount).
	A missing asset falls back to Wind Bomb's (animation, cast effect), so a
	place without the new ones still casts.

	Sounds (2026-11-29, by asset id; Wind Bomb's before): CAST_SOUND_ID from
	the cast, faded out at the strike, and IMPACT_SOUND_ID at the strike.

	The beats are in seconds from the cast, at ANIMATION_SPEED. ArcaneData's
	`duration` for Chidori is the cast's length and must cover them.
]]
local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local DodgeController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.DodgeController)
local Arcane = require(ReplicatedStorage.Submodules.Core.Source.Network.Arcane)

local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local restoreWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.restoreWalkSpeed)
local claimWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.claimWalkSpeed)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local loadOneShotAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.loadOneShotAnimation)

local CASTING_HUMANOID_WALK_SPEED = 2

-- The authored animation is 2.32 s with a long charge; played this much
-- faster so the spell stays a quick strike.
local ANIMATION_SPEED = 1.45
-- The WHOLE cast plays this much faster again (2026-11-29): the animation
-- is sped by it and every beat below is divided by it where it is used,
-- so the numbers below stay the cast's timings at 1x.
local CAST_SPEED = 1.25
-- The OPENING (2026-11-28): what was the cast's first OPENING_SECONDS (the
-- start of the charge) plays OPENING_SPEED_SCALE times faster again, so it
-- takes OPENING_SECONDS / OPENING_SPEED_SCALE and every beat after it
-- comes OPENING_SAVED earlier.
local OPENING_SECONDS = 0.75
local OPENING_SPEED_SCALE = 1.75
local OPENING_REAL_SECONDS = OPENING_SECONDS / OPENING_SPEED_SCALE
local OPENING_SAVED = OPENING_SECONDS - OPENING_REAL_SECONDS
-- The lunge: the dash starts here and covers DASH_STUDS in DASH_SECONDS.
local DASH_AT = 0.95 - OPENING_SAVED
local DASH_STUDS = 14.4 -- 12 until 2026-11-29 (20% further)
local DASH_SECONDS = 0.3
-- The hitbox is asked for here, and the strike's burst shows just after
-- (both 0.2 s later since 2026-11-29: the burst came before the lunge
-- had landed; then 0.1 s back the same day).
local HIT_AT = 1.25 - OPENING_SAVED
local IMPACT_AT = 1.3 - OPENING_SAVED
-- The walk speed comes back this long after the strike.
local RECOVER_SECONDS = 0.15 -- 0.2 until 2026-11-29
-- The arm the charge is on, and where on it (R6: the arm is 2 studs tall
-- and this is from its middle, so -1.1 is the hand).
local CHARGE_ARM = "Left Arm"
local HAND_OFFSET = CFrame.new(0, -1.1, 0)
-- The cast's sounds.
local CAST_SOUND_ID = "rbxassetid://95937423917526"
local IMPACT_SOUND_ID = "rbxassetid://2674547670"
local SOUND_VOLUME = 0.35 -- 0.6 until 2026-11-29
-- The cast sound fades out over this long at the strike.
local CAST_SOUND_FADE = 0.15
-- An emitter of the Impact prefab with no EmitCount of its own.
local IMPACT_DEFAULT_EMIT = 2

-- The Roblox type definitions no longer allow indexing the root part off
-- the character; the cast keeps a missing one erroring where the old index did.
local function getRootPart(character: Model): BasePart
	return character:FindFirstChild("HumanoidRootPart") :: BasePart
end

-- A sound by asset id on `parent`, cleared after `lifetime`.
local function playSound(soundId: string, parent: Instance, lifetime: number): Sound
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Volume = SOUND_VOLUME
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 20
	sound.RollOffMaxDistance = 140
	sound.Parent = parent
	sound:Play()
	GameClock.Debris(sound, lifetime)
	return sound
end

-- Loaded ahead, so the first cast's sounds are not late.
task.spawn(function()
	-- As Sound instances: a bare id is fetched as an image and fails.
	local sounds: { Instance } = {}
	for _, soundId in { CAST_SOUND_ID, IMPACT_SOUND_ID } do
		local sound = Instance.new("Sound")
		sound.SoundId = soundId
		table.insert(sounds, sound)
	end
	pcall(function()
		ContentProvider:PreloadAsync(sounds)
	end)
end)

-- The charge on the left hand: the new streaming part welded on, or Wind
-- Bomb's cast effect when it is missing. Returns what to switch off and
-- clear at the strike.
local function attachCharge(character: Model): Instance?
	local arm = character:FindFirstChild(CHARGE_ARM)
	if not arm or not arm:IsA("BasePart") then
		return nil
	end
	local folder = ReplicatedStorage.GameAssets.VFX:FindFirstChild("Chidori")
	local template = folder and folder:FindFirstChild("Chidori")
	if template and template:IsA("BasePart") then
		local charge = template:Clone()
		charge.Anchored = false
		charge.CanCollide = false
		charge.CanQuery = false
		charge.CanTouch = false
		charge.Massless = true
		charge.CFrame = arm.CFrame * HAND_OFFSET
		local weld = Instance.new("WeldConstraint")
		weld.Part0 = arm
		weld.Part1 = charge
		weld.Parent = charge
		charge.Parent = arm
		return charge
	end
	local windBomb = ReplicatedStorage.GameAssets.VFX:FindFirstChild(ArcaneNames["Wind Bomb"])
	local castFX = windBomb and windBomb:FindFirstChild("CastFX")
	if not castFX then
		return nil
	end
	local fallback = castFX:Clone()
	fallback.Parent = arm
	return fallback
end

return function(player: Player, preload: boolean?)
	local character = player.Character :: Model

	-- Claimed, so only THIS cast's restore below can undo it (see claimWalkSpeed).
	local walkSpeedClaim = claimWalkSpeed(character, CASTING_HUMANOID_WALK_SPEED)

	local animations = ReplicatedStorage.GameAssets.Animations
	local animation = animations:FindFirstChild("ChidoriAnimation") or animations:FindFirstChild("WindBombAnimation")
	if animation and animation:IsA("Animation") then
		local track = loadOneShotAnimation(
			character:WaitForChild("Humanoid"):FindFirstChildOfClass("Animator") :: Animator,
			animation
		)
		-- Authored at Action; a cast plays over a weapon's own animations.
		track.Priority = Enum.AnimationPriority.Action4
		track:Play(0.1, 1, ANIMATION_SPEED * OPENING_SPEED_SCALE * CAST_SPEED)
		GameClock.Delay(OPENING_REAL_SECONDS / CAST_SPEED, function()
			if track.IsPlaying then
				track:AdjustSpeed(ANIMATION_SPEED * CAST_SPEED)
			end
		end)
	end

	local charge = attachCharge(character)
	local castSound: Sound? = nil

	if not preload then
		castSound = playSound(CAST_SOUND_ID, getRootPart(character), 10)

		GameClock.Delay(DASH_AT / CAST_SPEED, function()
			if player == Players.LocalPlayer then
				DodgeController:SetDodgeCFrame(DASH_STUDS, DASH_SECONDS / CAST_SPEED, true)
			end
		end)
	end

	-- Where the strike LANDS: the hitbox CFrame, taken on every viewer at
	-- the request beat (the caster's client sends it; the others compute
	-- the same point from the replicated root) so the burst and the dust
	-- fall where the damage did.
	local impactCFrame: CFrame? = nil

	GameClock.Delay(HIT_AT / CAST_SPEED, function()
		local root = getRootPart(character)
		local hitboxCFrame = root.CFrame + root.CFrame.LookVector * ArcaneData[ArcaneNames.Chidori].range
		impactCFrame = hitboxCFrame
		if player == Players.LocalPlayer and not preload then
			Arcane.HitboxRequested.Fire({ ArcaneName = ArcaneNames.Chidori, CFrame = hitboxCFrame })
		end
	end)

	GameClock.Delay(IMPACT_AT / CAST_SPEED, function()
		local at = impactCFrame or getRootPart(character).CFrame
		emitVFXPart("Chidori/Impact", at, nil, { DefaultEmitCount = IMPACT_DEFAULT_EMIT })
		emitVFXPart("GroundDust", at, nil, { GroundSnapDistance = 10, GroundLift = 5 })

		if not preload then
			playSound(IMPACT_SOUND_ID, getRootPart(character), 8)
		end
		if castSound and castSound.Parent then
			GameClock.Tween(castSound, TweenInfo.new(CAST_SOUND_FADE), { Volume = 0 }):Play()
			GameClock.Debris(castSound, CAST_SOUND_FADE + 0.05)
		end

		if charge then
			for _, descendant in charge:GetDescendants() do
				if descendant:IsA("ParticleEmitter") then
					descendant.Enabled = false
				end
			end
			GameClock.Debris(charge, 1)
		end

		GameClock.Wait(RECOVER_SECONDS / CAST_SPEED)

		-- Only if this cast still OWNS the slow: weaving a swing (or
		-- another spell) in takes the slow over, and that owner restores
		-- it on its own timer. See Shared/Functions/Movement/
		-- restoreWalkSpeed.
		restoreWalkSpeed(character, CASTING_HUMANOID_WALK_SPEED, walkSpeedClaim)
	end)
end
