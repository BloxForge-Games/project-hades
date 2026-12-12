--!strict
--[[
	Rasenshuriken, client side. Authored animation and effects since
	2026-11-28 (neon parts built in code before): the caster gathers wind,
	holds the shuriken overhead and throws it; it rides the server's marker
	(VFXService/ServerCasts/Rasenshuriken), holds as a vortex while the
	marker's Phase is "Vortex", and explodes on "Burst". Every client draws
	it on the same marker, so all see it where the server is.

	Assets (place file), all under GameAssets.VFX.Rasenshuriken:
	  GroundCharge               under the caster for the whole charge.
	  RasenShurikenInitialCharge the charge, on the right hand from the
	                             cast, on its AUTHORED timeline (every
	                             emitter's EmitDelay / EmitDuration /
	                             EmitCount) at authored speed: Startup
	                             gathers, then RasenShuriken forms and is
	                             held until the throw.
	  Release                    one-shot burst in front of the caster on
	                             the throw.
	  RasenShuriken Projectile   the shuriken: it appears in the hand as the
	                             charge ends and flies from there to the
	                             marker (streaming emitters and trails).
	The caster is rooted for the charge (2026-11-29).
	  Explosion                  the blast: a ball that opens as the
	                             shuriken arrives (which fades), stays at
	                             the pull's reach while the vortex pulls,
	                             and implodes on the burst.
	The charge sound (2026-11-29, CHARGE_SOUND_ID, looped) starts with the cast
	on the caster, moves onto the flying shuriken, then onto the blast, and
	fades as it implodes.
	GameAssets.Animations.RasenshurikenAnimation has no markers, so the
	beats are timed (read off its poses: the arm is overhead from about
	0.85 s and throws at about 2.1 s). The throw itself is the server's:
	ArcaneData's `throwDelay`. The animation and the charge are both sped
	up to end on it, so that one number retimes the whole wind-up.
	A GroundDust, a little wider than the blast, plays under the blast as
	it opens and again as it implodes.
]]
local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local claimWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.claimWalkSpeed)
local restoreWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.restoreWalkSpeed)
local loadOneShotAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.loadOneShotAnimation)

local SPELL = ArcaneNames.Rasenshuriken
local VFX_FOLDER = "Rasenshuriken"
-- Where the authored animation (2.8 s) throws; it is played at
-- THROW_POSE_AT / throwDelay, so the throw lands on throwDelay.
local THROW_POSE_AT = 2.1
-- ...but never faster than this (2026-12-04). A shorter wind-up used to
-- be all speed: at throwDelay 1.5 the animation ran at 1.4x and read as
-- fast-forwarded. Past this speed the START of the animation is skipped
-- instead (the arm coming up, blended into over SKIP_BLEND_SECONDS), and
-- the throw still lands on throwDelay. 1.05 is what throwDelay 2.0 gave.
local MAX_ANIMATION_SPEED = 1.05
local SKIP_BLEND_SECONDS = 0.15
-- The charge's own shuriken in the hand is removed this long BEFORE the
-- throw (2026-11-29; it went on the throw itself. 0.1 until 2026-11-30:
-- it rides the arm, so it showed tilted in the throw's swing, beside the
-- projectile).
local HELD_GONE_BEFORE_THROW = 0.35
-- ...and it forms this much EARLIER than its authored timeline, so it is
-- in the hand as long as before.
local HELD_LEAD_SECONDS = 0.25
-- The charge is played from the cast on its AUTHORED timeline and at its
-- authored speed, as the VFX plugin previews it. Its gathering part ends
-- at CHARGE_AUTHORED_SECONDS, where the model's shuriken part appears and
-- is held for whatever is left of the wind-up.
local CHARGE_AUTHORED_SECONDS = 1.2
-- Played this much faster than authored, so its last beat (1.14 s) lands
-- 1 s after the cast (2026-11-29).
local CHARGE_SPEED = 1.14
-- The charge model under the spell's folder (the old "RasenShuriken"
-- name is no longer looked for, 2026-11-29).
local CHARGE_MODELS = { "RasenShurikenInitialCharge" }
-- Where the hand effects sit on the right arm (R6: past the hand).
local HAND_OFFSET = CFrame.new(0, -1.6, 0)
-- The Release burst plays this far in front of the caster.
local RELEASE_AHEAD_STUDS = 3
-- How long to wait for the server's marker to stream in, after the throw.
local MARKER_WAIT = 2
-- How fast the visual closes on the marker (per second, exponential).
local FOLLOW_RATE = 22
-- The shuriken's emitters stop as it arrives, and it is cleared this long
-- after (its last particles fade on their own).
local PROJECTILE_FADE_SECONDS = 1
-- The flying shuriken trails the server's marker by a couple of studs (the
-- follow is a chase), so when the vortex opens it GLIDES the rest of the
-- way onto the centre at this rate instead of stopping short (2026-11-30).
local ARRIVE_GLIDE_RATE = 30
-- The shuriken FORMS in the hand this long before the throw (2026-11-29;
-- it popped in whole on the throw): it follows the hand while its
-- particles fade in and grow from PROJECTILE_FORM_START_SIZE of their size.
local PROJECTILE_FORM_SECONDS = 1.1 -- 0.45, 0.8, then 1: longer and eased
local PROJECTILE_FORM_START_SIZE = 0.1
-- While it forms it DRIFTS toward the hand at this rate (per second,
-- exponential) instead of being pinned to it (2026-11-30: the arm's whip in
-- the throw jerked it about).
local HAND_FOLLOW_RATE = 14
-- On the throw it leaves from where it IS, and its pull toward the flight
-- line builds from LAUNCH_START_SHARE of FOLLOW_RATE to all of it over
-- LAUNCH_EASE_SECONDS (it jumped onto the line at full rate before).
local LAUNCH_EASE_SECONDS = 0.12
local LAUNCH_START_SHARE = 0.15
-- The blast: as the shuriken ARRIVES (the marker's Vortex phase) the ball
-- opens at this share of the pull's reach and swells to all of it over
-- BLAST_SECONDS; it stays there, its emitters streaming, while the vortex
-- pulls, and on the Burst implodes to nothing over BLAST_SHRINK_SECONDS
-- (2026-11-29; the shuriken held through the vortex and the ball only came
-- at the burst before). BLAST_MAX_SECONDS clears one that is never ended.
local BLAST_MAX_SECONDS = 12
-- The blast (and its dust) is DRAWN at this share of the pull's reach
-- (2026-11-29: the full reach read too large). The pull itself is the
-- server's and is not changed.
-- 0.875 (10.5 of the 12 studs) since 2026-11-30; 0.8 (9.6) before.
local BLAST_VISUAL_SHARE = 0.875
local BLAST_START_SHARE = 0.35
local BLAST_TRANSPARENCY = 0.35
local BLAST_SECONDS = 0.4
local BLAST_SHRINK_SECONDS = 0.3
local BLAST_CLEANUP_SECONDS = 2.5
-- The dust under the blast: GroundDust is about GROUND_DUST_STUDS wide as
-- authored, and is drawn at this share of the blast's width.
local GROUND_DUST_STUDS = 20
local BLAST_DUST_SHARE = 1.15
local BLAST_DUST_SNAP = 14
-- The charge sound: looped from the cast to the blast.
local CHARGE_SOUND_ID = "rbxassetid://111618118109225"
local CHARGE_SOUND_VOLUME = 0.35 -- 0.6 until 2026-11-29
-- Every sound of the cast fades over this long as the blast implodes
-- (the implode's own length).
local CHARGE_SOUND_FADE = 0.3
-- One-shots (2026-11-29): the throw, and the blast as it opens.
local THROW_SOUND_ID = "rbxassetid://123439840664538"
local BLAST_SOUND_ID = "rbxassetid://111412627816301"
local ONE_SHOT_VOLUME = 0.35 -- 0.6 until 2026-11-29

-- Loaded ahead, so the first cast's sound is not late.
task.spawn(function()
	-- As Sound instances: a bare id is fetched as an image and fails.
	local sounds: { Instance } = {}
	for _, soundId in { CHARGE_SOUND_ID, THROW_SOUND_ID, BLAST_SOUND_ID } do
		local sound = Instance.new("Sound")
		sound.SoundId = soundId
		table.insert(sounds, sound)
	end
	pcall(function()
		ContentProvider:PreloadAsync(sounds)
	end)
end)

-- A one-shot sound by asset id at `position`.
local function playSoundAt(soundId: string, position: Vector3): Sound
	local holder = Instance.new("Attachment")
	holder.WorldPosition = position
	holder.Parent = workspace.Terrain
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Volume = ONE_SHOT_VOLUME
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 20
	sound.RollOffMaxDistance = 140
	sound.Parent = holder
	sound:Play()
	GameClock.Debris(holder, 8)
	return sound
end

local function effectsFolder(): Instance
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	return (ignore and ignore:FindFirstChild("ArcaneSpells")) or ignore or workspace
end

local function template(...: string): Instance?
	local found: Instance? = ReplicatedStorage.GameAssets.VFX:FindFirstChild(VFX_FOLDER)
	for _, name in { ... } do
		found = found and found:FindFirstChild(name)
	end
	return found
end

-- A part of the charge model, under whichever name the model has.
local function chargeTemplate(name: string): Instance?
	for _, modelName in CHARGE_MODELS do
		local found = template(modelName, name)
		if found then
			return found
		end
	end
	return nil
end

local function numberAttribute(instance: Instance, name: string, default: number): number
	local value = instance:GetAttribute(name)
	return if typeof(value) == "number" then value else default
end

-- Plays `root`'s emitters on their authored timeline, `speed` times
-- faster, by the VFX plugin's OWN rules (read from its source,
-- 2026-11-29): after EmitDelay an emitter bursts EmitCount (nothing
-- without the attribute) AND, with an EmitDuration, streams for it. So
-- one with neither does nothing, here as in the plugin's preview: what
-- the artist sees there is what plays.
-- `lead` starts every emitter that many seconds sooner (never before 0).
local function playTimeline(root: Instance, speed: number, lead: number?)
	for _, descendant in root:GetDescendants() do
		if not descendant:IsA("ParticleEmitter") then
			continue
		end
		local emitter = descendant
		emitter.Enabled = false
		local delay = math.max(math.max(numberAttribute(emitter, "EmitDelay", 0), 0) / speed - (lead or 0), 0)
		local duration = math.max(numberAttribute(emitter, "EmitDuration", 0), 0) / speed
		local count = math.floor(numberAttribute(emitter, "EmitCount", 0) + 0.5)
		if duration <= 0 and count <= 0 then
			continue
		end
		GameClock.Delay(delay, function()
			if not emitter.Parent then
				return
			end
			if count > 0 then
				emitter:Emit(count)
			end
			if duration > 0 then
				emitter.Enabled = true
				GameClock.Delay(duration, function()
					if emitter.Parent then
						emitter.Enabled = false
					end
				end)
			end
		end)
	end
end

local function setEmitters(root: Instance, enabled: boolean)
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			descendant.Enabled = enabled
		end
	end
end

local function inert(part: BasePart)
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.Massless = true
end

-- Welds a clone of hand effect `source` to `arm`, its emitters off.
local function holdOnHand(source: Instance?, arm: BasePart): BasePart?
	if not source or not source:IsA("BasePart") then
		return nil
	end
	local held = source:Clone()
	inert(held)
	held.Anchored = false
	setEmitters(held, false)
	held.CFrame = arm.CFrame * HAND_OFFSET
	local weld = Instance.new("WeldConstraint")
	weld.Part0 = arm
	weld.Part1 = held
	weld.Parent = held
	held.Parent = arm
	return held
end

-- The newest marker of `player`'s, waiting for it to stream in.
local function findMarker(player: Player): BasePart?
	local folder = effectsFolder()
	local deadline = os.clock() + MARKER_WAIT
	while os.clock() < deadline do
		for _, child in folder:GetChildren() do
			if
				child.Name == "Rasenshuriken"
				and child:IsA("BasePart")
				and child:GetAttribute("OwnerId") == player.UserId
				and not child:GetAttribute("ClaimedVisual")
			then
				return child
			end
		end
		task.wait()
	end
	return nil
end

local function mapSequence(sequence: NumberSequence, map: (number) -> number, envelopeScale: number): NumberSequence
	local keypoints = {}
	for _, keypoint in sequence.Keypoints do
		table.insert(
			keypoints,
			NumberSequenceKeypoint.new(keypoint.Time, map(keypoint.Value), keypoint.Envelope * envelopeScale)
		)
	end
	return NumberSequence.new(keypoints)
end

-- Fades `root`'s particles in over `seconds`: every emitter's Transparency
-- runs from invisible to its own and its Size from
-- PROJECTILE_FORM_START_SIZE to its own, then both are put back exactly.
-- An emitter's Size and Transparency apply to its LIVE particles too, so
-- the long-lived shuriken sprite fades with the rest.
local function fadeInParticles(root: Instance, seconds: number)
	local entries: { { emitter: ParticleEmitter, size: NumberSequence, transparency: NumberSequence } } = {}
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			table.insert(
				entries,
				{ emitter = descendant, size = descendant.Size, transparency = descendant.Transparency }
			)
		end
	end
	local startedAt = GameClock.Now()
	local function apply(alpha: number)
		local sizeScale = PROJECTILE_FORM_START_SIZE + (1 - PROJECTILE_FORM_START_SIZE) * alpha
		for _, entry in entries do
			if alpha >= 1 then
				entry.emitter.Size = entry.size
				entry.emitter.Transparency = entry.transparency
			else
				entry.emitter.Size = mapSequence(entry.size, function(value: number)
					return value * sizeScale
				end, sizeScale)
				entry.emitter.Transparency = mapSequence(entry.transparency, function(value: number)
					return 1 - (1 - value) * alpha
				end, alpha)
			end
		end
	end
	apply(0)
	local connection: RBXScriptConnection
	connection = RunService.RenderStepped:Connect(function()
		local alpha = math.clamp((GameClock.Now() - startedAt) / math.max(seconds, 0.01), 0, 1)
		if not root.Parent then
			connection:Disconnect()
			return
		end
		-- Eased (smoothstep): no hard start and no hard arrival.
		apply(if alpha >= 1 then 1 else alpha * alpha * (3 - 2 * alpha))
		if alpha >= 1 then
			connection:Disconnect()
		end
	end)
end

local function scaleParticles(root: Instance, scale: number, cap: number)
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			local keypoints = {}
			for _, keypoint in descendant.Size.Keypoints do
				table.insert(
					keypoints,
					NumberSequenceKeypoint.new(
						keypoint.Time,
						math.min(keypoint.Value * scale, cap),
						math.min(keypoint.Envelope * scale, cap)
					)
				)
			end
			descendant.Size = NumberSequence.new(keypoints)
		end
	end
end

-- The dust under a blast of `radius` at `at`. Resized here, not through
-- emitVFXPart's Scale, which caps a particle at 10 studs (GroundDust's
-- are authored past that); the burst itself fires a frame later.
local function blastDust(at: Vector3, radius: number)
	local dust = emitVFXPart("GroundDust", CFrame.new(at), nil, { GroundSnapDistance = BLAST_DUST_SNAP })
	if dust then
		scaleParticles(dust, radius * 2 * BLAST_DUST_SHARE / GROUND_DUST_STUDS, math.huge)
	end
end

-- The blast opens at `at`, out to `radius`: the ball swells and stays,
-- its emitters streaming, until endBlast. Nil without the prefab.
local function startBlast(at: Vector3, radius: number): BasePart?
	blastDust(at, radius)
	local source = template("Explosion")
	if not source or not source:IsA("BasePart") then
		return nil
	end
	local blast = source:Clone()
	inert(blast)
	blast.Anchored = true
	blast.CastShadow = false
	blast.Size = Vector3.one * radius * 2 * BLAST_START_SHARE
	blast.Transparency = BLAST_TRANSPARENCY
	blast.CFrame = CFrame.new(at)
	-- The particles are sized for the prefab's own width; only the ones
	-- emitted from the ball's volume follow its Size, so the rest (on its
	-- attachment) are resized to the blast here (2026-11-29).
	local particleScale = radius * 2 / math.max(source.Size.X, 0.1)
	scaleParticles(blast, particleScale, math.huge)
	for _, descendant in blast:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			descendant.Speed =
				NumberRange.new(descendant.Speed.Min * particleScale, descendant.Speed.Max * particleScale)
		end
	end
	setEmitters(blast, true)
	blast.Parent = effectsFolder()
	GameClock.Tween(blast, TweenInfo.new(BLAST_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Size = Vector3.one * radius * 2,
	}):Play()
	GameClock.Debris(blast, BLAST_MAX_SECONDS)
	return blast
end

-- The blast implodes: it shrinks to nothing, with a second dust as it goes.
local function endBlast(blast: BasePart?, at: Vector3, radius: number)
	blastDust(at, radius)
	if not blast or not blast.Parent then
		return
	end
	setEmitters(blast, false)
	GameClock.Tween(
		blast,
		TweenInfo.new(BLAST_SHRINK_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
		{ Size = Vector3.zero }
	):Play()
	GameClock.Debris(blast, BLAST_SHRINK_SECONDS + BLAST_CLEANUP_SECONDS)
end

return function(player: Player, preload: boolean?)
	local character = player.Character
	if preload or not character then
		return
	end
	local root = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not root or not root:IsA("BasePart") or not humanoid then
		return
	end
	local data = ArcaneData[SPELL]
	local pullRadius = (data.pullRadius or 12) * BLAST_VISUAL_SHARE
	local throwDelay = math.max(data.throwDelay or 0, 0.05)

	local animator = humanoid:FindFirstChildOfClass("Animator")
	local asset = ReplicatedStorage.GameAssets.Animations:FindFirstChild(data.castAnimation)
	if animator and asset and asset:IsA("Animation") then
		local track = loadOneShotAnimation(animator, asset)
		-- Authored at Action; a cast plays over a weapon's own animations.
		track.Priority = Enum.AnimationPriority.Action4
		local speed = math.min(THROW_POSE_AT / throwDelay, MAX_ANIMATION_SPEED)
		local skipped = math.max(THROW_POSE_AT - throwDelay * speed, 0)
		track:Play(if skipped > 0 then SKIP_BLEND_SECONDS else 0.05, 1, speed)
		if skipped > 0 then
			track.TimePosition = skipped
		end
	end

	-- Rooted through the charge (only the caster's own client moves its
	-- body). Claimed at 0, so only this cast's restore lifts it.
	local walkSpeedClaim: number? = nil
	if player == Players.LocalPlayer then
		walkSpeedClaim = claimWalkSpeed(character, 0)
	end

	local chargeSound: Sound? = nil
	do
		local sound = Instance.new("Sound")
		sound.Name = "RasenshurikenCharge"
		sound.SoundId = CHARGE_SOUND_ID
		sound.Volume = CHARGE_SOUND_VOLUME
		sound.Looped = true
		sound.RollOffMode = Enum.RollOffMode.Linear
		sound.RollOffMinDistance = 20
		sound.RollOffMaxDistance = 140
		sound.Parent = root
		sound:Play()
		chargeSound = sound
	end
	-- The cast's one-shots (throw, blast), faded with the charge sound as
	-- the blast ends (2026-11-29), so nothing rings on past it.
	local oneShots: { Sound } = {}
	local function endChargeSound()
		local sound = chargeSound
		chargeSound = nil
		if sound and sound.Parent then
			GameClock.Tween(sound, TweenInfo.new(CHARGE_SOUND_FADE), { Volume = 0 }):Play()
			GameClock.Debris(sound, CHARGE_SOUND_FADE + 0.05)
		end
		for _, oneShot in oneShots do
			if oneShot.Parent then
				GameClock.Tween(oneShot, TweenInfo.new(CHARGE_SOUND_FADE), { Volume = 0 }):Play()
			end
		end
		table.clear(oneShots)
	end

	-- The charge: the ground effect under the caster for all of it, and
	-- the gathering wind on the right hand, on its authored timeline.
	local groundCharge = emitVFXPart(VFX_FOLDER .. "/GroundCharge", root.CFrame, nil, { GroundSnapDistance = 10 })
	if groundCharge then
		-- emitVFXPart only STREAMS an emitter that has an EmitDuration; the
		-- plugin also bursts its EmitCount first, so that burst is added.
		for _, descendant in groundCharge:GetDescendants() do
			if descendant:IsA("ParticleEmitter") then
				local count = math.floor(numberAttribute(descendant, "EmitCount", 0) + 0.5)
				if count > 0 and numberAttribute(descendant, "EmitDuration", 0) > 0 then
					descendant:Emit(count)
				end
			end
		end
	end
	local arm = character:FindFirstChild("Right Arm")
	-- Both parts start ON THE CAST at authored speed (2026-11-29, the
	-- user's call after a stretched and a late-started version): Startup
	-- gathers, then the model's shuriken part forms in the hand at its own
	-- EmitDelay and is held until the throw. Only a wind-up shorter than
	-- the sequence speeds it up.
	local startup: BasePart? = nil
	local heldShuriken: BasePart? = nil
	if arm and arm:IsA("BasePart") then
		startup = holdOnHand(chargeTemplate("Startup"), arm)
		heldShuriken = holdOnHand(chargeTemplate("RasenShuriken"), arm)
	end
	local chargeSpeed = math.max(CHARGE_AUTHORED_SECONDS / throwDelay, CHARGE_SPEED)
	if startup then
		playTimeline(startup, chargeSpeed)
	end
	if heldShuriken then
		local held = heldShuriken
		playTimeline(held, chargeSpeed, HELD_LEAD_SECONDS)
		GameClock.Delay(math.max(throwDelay - HELD_GONE_BEFORE_THROW, 0), function()
			if held.Parent then
				held:Destroy()
			end
		end)
	end

	task.spawn(function()
		local formSeconds = math.min(PROJECTILE_FORM_SECONDS, throwDelay)
		GameClock.Wait(throwDelay - formSeconds)

		-- The shuriken forms in the hand: it fades in there, following
		-- the hand, its trails off until it flies.
		local projectile: BasePart? = nil
		local follow: RBXScriptConnection? = nil
		local source = template("RasenShuriken Projectile")
		if source and source:IsA("BasePart") and character.Parent and humanoid.Health > 0 then
			local clone = source:Clone()
			inert(clone)
			clone.Anchored = true
			clone.CFrame = if arm and arm:IsA("BasePart")
				then CFrame.new((arm.CFrame * HAND_OFFSET).Position)
				else CFrame.new(root.Position)
			for _, descendant in clone:GetDescendants() do
				if descendant:IsA("Trail") then
					descendant.Enabled = false
				end
			end
			clone.Parent = effectsFolder()
			projectile = clone
			-- A slow emitter (the shuriken itself, one a second) would
			-- leave the first second empty.
			for _, descendant in clone:GetDescendants() do
				if descendant:IsA("ParticleEmitter") and descendant.Rate > 0 and descendant.Rate <= 2 then
					descendant:Emit(1)
				end
			end
			fadeInParticles(clone, formSeconds)
			if arm and arm:IsA("BasePart") then
				local hand = arm
				follow = RunService.RenderStepped:Connect(function(dt: number)
					if clone.Parent and hand.Parent then
						local goal = (hand.CFrame * HAND_OFFSET).Position
						clone.CFrame = CFrame.new(clone.Position:Lerp(goal, 1 - math.exp(-HAND_FOLLOW_RATE * dt)))
					end
				end)
			end
		end

		GameClock.Wait(formSeconds)
		-- (The hand follow stays on until the server's marker is here,
		-- below: 2026-11-30.)
		-- The charge ends: the caster is free and the throw goes.
		if walkSpeedClaim then
			restoreWalkSpeed(character, 0, walkSpeedClaim)
		end
		if groundCharge then
			setEmitters(groundCharge, false)
		end
		if startup then
			GameClock.Debris(startup, 1.5)
		end
		if heldShuriken then
			-- Gone at once: the projectile is the shuriken from here.
			heldShuriken:Destroy()
		end
		if not character.Parent or humanoid.Health <= 0 then
			endChargeSound()
			if follow then
				follow:Disconnect()
			end
			if projectile then
				projectile:Destroy()
			end
			return
		end

		local handAt = root.Position
		if arm and arm:IsA("BasePart") then
			handAt = (arm.CFrame * HAND_OFFSET).Position
		end
		emitVFXPart(VFX_FOLDER .. "/Release", root.CFrame * CFrame.new(0, 0, -RELEASE_AHEAD_STUDS))
		table.insert(oneShots, playSoundAt(THROW_SOUND_ID, handAt))

		-- The shuriken leaves the hand: its trails come on, and the charge
		-- sound rides it from here.
		if projectile then
			for _, descendant in projectile:GetDescendants() do
				if descendant:IsA("Trail") then
					descendant.Enabled = true
				end
			end
			if chargeSound and chargeSound.Parent then
				chargeSound.Parent = projectile
			end
		end

		-- The caster's own client is ahead of the server by the trip there
		-- and back, so the marker is not here yet: the shuriken stays in the
		-- hand until it is (2026-11-30; it was let go at once and hung in
		-- the air for that long).
		local marker = findMarker(player)
		if follow then
			follow:Disconnect()
		end
		if not marker then
			endChargeSound()
			if projectile then
				projectile:Destroy()
			end
			return
		end
		-- Locally only: this client's copy has a visual now.
		marker:SetAttribute("ClaimedVisual", true)

		local position = if projectile then projectile.Position else handAt
		local launchedAt = os.clock()
		local phase = "Flying"
		local connection: RBXScriptConnection? = nil
		local finished = false
		local arrived = false
		local blast: BasePart? = nil
		local blastAt = handAt
		-- The shuriken after the vortex opened, gliding onto its centre.
		local gliding: BasePart? = nil

		-- The shuriken reaches its destination: it fades and the blast
		-- opens there at once. The charge sound moves onto the blast.
		local function arrive()
			if arrived then
				return
			end
			arrived = true
			local vortexAt = marker:GetAttribute("VortexAt")
			blastAt = if typeof(vortexAt) == "Vector3"
				then vortexAt
				elseif marker.Parent then marker.Position
				else position
			blast = startBlast(blastAt, pullRadius)
			table.insert(oneShots, playSoundAt(BLAST_SOUND_ID, blastAt))
			if chargeSound and chargeSound.Parent then
				if blast then
					chargeSound.Parent = blast
				else
					endChargeSound()
				end
			end
			local flying = projectile
			projectile = nil
			if flying then
				gliding = flying
				setEmitters(flying, false)
				for _, descendant in flying:GetDescendants() do
					if descendant:IsA("Trail") then
						descendant.Enabled = false
					end
				end
				GameClock.Debris(flying, PROJECTILE_FADE_SECONDS)
			end
		end

		local function finish()
			if finished then
				return
			end
			finished = true
			if connection then
				connection:Disconnect()
				connection = nil
			end
			-- A burst with no vortex seen first still opens the blast, and
			-- lets it swell before it implodes.
			local opened = arrived
			arrive()
			endChargeSound()
			if opened then
				endBlast(blast, blastAt, pullRadius)
			else
				GameClock.Delay(BLAST_SECONDS, function()
					endBlast(blast, blastAt, pullRadius)
				end)
			end
		end

		connection = RunService.RenderStepped:Connect(function(dt: number)
			if not marker.Parent then
				finish()
				return
			end
			if gliding and gliding.Parent then
				local at = gliding.Position:Lerp(blastAt, 1 - math.exp(-ARRIVE_GLIDE_RATE * dt))
				gliding.CFrame = CFrame.new(at)
			end
			local nextPhase = marker:GetAttribute("Phase")
			if nextPhase ~= phase then
				phase = if type(nextPhase) == "string" then nextPhase else phase
				if phase == "Vortex" then
					arrive()
				elseif phase == "Burst" then
					finish()
					return
				end
			end
			local eased = math.clamp((os.clock() - launchedAt) / LAUNCH_EASE_SECONDS, LAUNCH_START_SHARE, 1)
			position = position:Lerp(marker.Position, 1 - math.exp(-FOLLOW_RATE * eased * dt))
			if projectile then
				projectile.CFrame = CFrame.new(position)
			end
		end)
		-- A safety net if the marker never ends cleanly.
		GameClock.Delay(
			(data.throwDistance or 30) / math.max(data.throwSpeed or 50, 1) + (data.vortexSeconds or 1.5) + 3,
			finish
		)
	end)
end
