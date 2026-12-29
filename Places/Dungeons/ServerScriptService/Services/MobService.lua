--!strict
--[[
	Module: MobService.lua
	Description:
	Server-side mob attack execution + client replication. Called by
	MobBase's attack pipeline (once per swing); owns:

	  * Hitbox Model cloning + placement (from GameAssets.Hitboxes by
	    name, CFramed via the per-attack `hitboxCFrame(mob)` function)
	  * Overlap-based hit detection during `hitFrameDuration`
	  * Per-attack damage + ragdoll application
	  * Lunge tween replication (per-attack `lungeDistance` opt-in)
	  * Visual flash replication for clients

	The hitbox lifecycle is factored into ONE primitive — SpawnHitbox(mob,
	config) — which BOTH the declarative generic-melee adapter
	(ExecuteMobAttack) and imperative uniqueAttacks `run` callbacks call. So a
	bespoke boss move reuses the same telegraph + damage + interrupt handling
	as a basic mob swing instead of hand-rolling its own overlap loop.

	==========================================================
	Per-attack config shape (passed in from MobBase)
	==========================================================

	The `attack` table corresponds to one entry from
	MobData[name].genericAttacks. Fields used here:
	  animation        : Animation (loaded + played by MobBase, not used here)
	  hitboxName       : string — looks up GameAssets.Hitboxes.<name>
	  attackRange      : number (MobBase-side; not used here)
	  damage           : number
	  canRagdoll       : boolean
	  lungeDistance    : number — 0 means no lunge tween fires
	  windUpDuration   : number (MobBase-side; not used here)
	  hitFrameDuration : number — overlap-check window
	  recoveryDuration : number (MobBase-side; not used here)
	  hitboxCFrame     : function(mobModel) -> CFrame
	  onTelegraph      : function(mobModel, cframe)? — optional; fired at
	                     windup start for signature VFX / camera shake

	==========================================================
	Client replication signals
	==========================================================

	  OnReplicateMobAttack(model, startCFrame, goalCFrame, timestamp)
	    Fires only if attack.lungeDistance > 0. Client tweens the mob's
	    HRP from startCFrame → goalCFrame for the cosmetic "step into
	    swing" effect.

	  OnReplicateMobAttack(model, hitboxName, hitboxCFrame, windUpDuration, hitFrameDuration)
	    Fires at WIND-UP START (immediately, before any damage). Payload
	    tells the client which Hitbox Model to clone (from
	    ReplicatedStorage.GameAssets.Hitboxes), where to place it (world
	    CFrame, computed server-side), and the windup + hit-frame
	    durations so the client visual can ramp up over windup and fade
	    over hit-frame — peaking at the moment of impact. Multi-part
	    Hitbox Models flash each Part in parallel.
]]

local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local RelicService = require(ServerScriptService.Services.RelicService)
local TextIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.TextIndicatorService)
local DamageService = require(ServerScriptService.Services.DamageService)
local DamageIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.DamageIndicatorService)
local Combat = require(ServerScriptService.Submodules.Core.Source.Network.Combat)
local MobNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Mob)
local RelicNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Relic)
local MobData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobData)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)

-- Whoever stands in this spell's mark reflects projectiles
-- (_reflectProjectile).
local ROTATION_SPELL = ArcaneNames["Eight Trigrams Rotation"]
-- A reflected shot flies this far at most, and hits a mob whose body comes
-- within this of its line.
local REFLECT_RANGE = 60
local REFLECT_HIT_RADIUS = 2
local CorruptionData = require(ReplicatedStorage.Submodules.Core.Shared.Data.CorruptionData)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local safeShoveDistance = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.safeShoveDistance)
local mobHitbox = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.mobHitbox)

-- Shadow Clone Barrage's live clones (ShadowCloneService, 2026-11-07):
-- mob attacks hit them too, one hit per attack. Their roots, for the hit
-- checks below.
local function cloneRoots(): { BasePart }
	local clones = Blitz.OptionalService("ShadowCloneService")
	local roots = {}
	if clones then
		for _, clone in clones:GetClones() do
			if clone.alive and clone.root.Parent then
				table.insert(roots, clone.root)
			end
		end
	end
	return roots
end

-- A mob shot hits a Shadow Clone within its hitRadius plus this (studs)
-- of the shot's line, checked every CLONE_SHOT_STEP seconds of its flight
-- (MobService:FireMobRangedAttack; the clients' copies break on the same).
local CLONE_SHOT_REACH = 1.5
local CLONE_SHOT_STEP = 0.03

-- True when `position` stands on `part`'s FOOTPRINT: inside its box on
-- the part's two widest axes. The thinnest axis is the plate's thickness
-- and is ignored -- template hitboxes are paper-thin ground plates (the
-- Walker's is 0 studs tall) and a clone's root sits ~3 studs over the
-- floor, so a full 3D test missed almost every clone (2026-11-07).
local function insideBox(part: BasePart, position: Vector3): boolean
	local localPoint = part.CFrame:PointToObjectSpace(position)
	local half = part.Size / 2
	local coords = { math.abs(localPoint.X), math.abs(localPoint.Y), math.abs(localPoint.Z) }
	local halves = { half.X, half.Y, half.Z }
	local thinnest = math.min(half.X, half.Y, half.Z)
	local skipped = false
	for index = 1, 3 do
		if not skipped and halves[index] == thinnest then
			skipped = true
		elseif coords[index] > halves[index] then
			return false
		end
	end
	return true
end
local isEncounterEnemy = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.isEncounterEnemy)
local snapToGround = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.snapToGround)
local EnemyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.EnemyTypes)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)

-- THE FLOOR under a point that may have a PLAYER on it (2026-12-02): the
-- map only. The plain snap takes the first thing under the point that is
-- not a mob, and under a player's root that is their own legs: a circle
-- aimed at a player sat a stud or two up their body, and the Nine Tailed
-- Beast's Pounce Stomp landed him that far off the ground. Falls back to
-- the plain snap where the place has no Map folder.
local MAP_ONLY = { mapOnly = true }

local function floorUnder(position: Vector3): Vector3?
	return snapToGround(position, MAP_ONLY) or snapToGround(position)
end

-- Where a FOLLOWING telegraph locked (SpawnHitbox `follow`), on the mob,
-- for MobController; cleared this long after the hit.
local TELEGRAPH_LOCK_ATTRIBUTE = "TelegraphLockAt"
local TELEGRAPH_LOCK_CLEAR_SECONDS = 0.5
-- A one-shot sound in the world for everyone (2026-12-01: the miniboss's
-- jump, landing and cleaves), at `speed` times its pitch. EVERY ID PLAYED
-- THROUGH THIS MUST BE IN MobController's MOB_WORLD_SOUND_IDS, which loads
-- them ahead on each client: an unloaded sound starts late.
-- 0.8 until 2026-12-02: the mobs' attack sounds were much too loud.
local WORLD_SOUND_VOLUME = 0.3
-- The pitch range of a mob sound (also MobBase and MobRenderController,
-- for the death sounds: keep the three in step).
local MOB_SOUND_PITCH_MIN = 0.9
local MOB_SOUND_PITCH_MAX = 1.12
local WORLD_SOUND_SECONDS = 8
-- A swing sound (hitVFX.soundId) plays between these pitches.
-- (0.85 to 1.2 at first: slowed down, its attack came late.)
local HIT_SOUND_PITCH_MIN = 0.95
local HIT_SOUND_PITCH_MAX = 1.25
local HIT_SOUND_LEAD_SECONDS = 0.12
-- An ECHO on a world sound (playSoundAt `echo`: his jump).
-- Much fainter since 2026-12-02 (feedback 0.5, wet -3 dB and a 2.5 s
-- reverb at -6 dB at first: too strong).
local ECHO_DELAY_SECONDS = 0.22
local ECHO_FEEDBACK = 0.15
local ECHO_WET_LEVEL = -16
local ECHO_REVERB_DECAY_SECONDS = 1
local ECHO_REVERB_WET_LEVEL = -20

local function playSoundAt(
	soundId: number | string,
	position: Vector3,
	speed: number?,
	echo: boolean?,
	volume: number?
): Sound
	local holder = Instance.new("Attachment")
	holder.WorldPosition = position
	holder.Parent = workspace.Terrain
	local sound = Instance.new("Sound")
	sound.SoundId = if type(soundId) == "string" then soundId else "rbxassetid://" .. tostring(soundId)
	sound.Volume = volume or WORLD_SOUND_VOLUME
	-- EVERY MOB SOUND AT A PITCH OF ITS OWN (2026-12-02): when the caller
	-- names none, it is rolled here.
	sound.PlaybackSpeed = speed or (MOB_SOUND_PITCH_MIN + math.random() * (MOB_SOUND_PITCH_MAX - MOB_SOUND_PITCH_MIN))
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 20
	sound.RollOffMaxDistance = 140
	if echo then
		local repeats = Instance.new("EchoSoundEffect")
		repeats.Delay = ECHO_DELAY_SECONDS
		repeats.Feedback = ECHO_FEEDBACK
		repeats.WetLevel = ECHO_WET_LEVEL
		repeats.Parent = sound
		local reverb = Instance.new("ReverbSoundEffect")
		reverb.DecayTime = ECHO_REVERB_DECAY_SECONDS
		reverb.WetLevel = ECHO_REVERB_WET_LEVEL
		reverb.Parent = sound
	end
	sound.Parent = holder
	sound:Play()
	GameClock.Debris(holder, WORLD_SOUND_SECONDS)
	-- Handed back so a caller can cut it short (the Spirit Orb's charge).
	return sound
end

-- The telegraph effect MobController flies down a strip (Mob.blink Effect).
local WATER_DRAGON_EFFECT = "WaterDragon"
-- How long a travelling box's end blast (config.endBlast) hits for.
local END_BLAST_HIT_SECONDS = 0.25
-- THE DRAGON IS THE HITBOX (2026-12-01). A box that brings the dragon is
-- not hit all at once any more: the dragon runs it at the player spell's
-- `dragonSpeed` times its `mobDragonSpeedScale` (ArcaneData), and a player in the
-- box is hit when its head is on them (from TRAVEL_HIT_BEHIND_STUDS
-- behind the head to TRAVEL_HIT_AHEAD_STUDS in front of it).
local WATER_DRAGON_SPELL = ArcaneNames["Water Dragon"]
local TRAVEL_HIT_AHEAD_STUDS = 3
-- A body hit (SpawnHitbox bodyRadius) reaches this far above and below.
local BODY_HIT_HEIGHT_STUDS = 8
-- A floor burst (hitVFX.feet) is authored with the floor this far under it.
local FEET_VFX_LIFT_STUDS = 2.25
-- The largest a scaled swing burst's particles may get (hitVFX.scale).
local HIT_VFX_MAX_PARTICLE_STUDS = 40
-- hitVFX.blackenOne (2026-12-03, the Nine Tailed Beast's claw): the red a
-- blackened attachment's particles start at.
local BLACKEN_RED = Color3.fromRGB(255, 30, 30)

-- The hue a mob's attack effects take: its own (Attributes.AttackTint, the
-- red-leaved Executioner) before the attack's (`hue`).
local function attackHue(mobModel: Model, hue: number?): number?
	local tint = mobModel:GetAttribute(Attributes.AttackTint)
	if typeof(tint) == "Color3" then
		return (tint:ToHSV())
	end
	return hue
end

-- What emitVFXPart runs on a burst (its Prepare) for `hue` (2026-12-22,
-- the Runic Executioner's slashes turned blue): every colour of every
-- emitter, beam and trail moved to that hue, its own saturation and
-- brightness kept, so whites stay white and darks stay dark.
local function hueShift(hue: number): (clone: BasePart) -> ()
	return function(clone: BasePart)
		for _, descendant in clone:GetDescendants() do
			if descendant:IsA("ParticleEmitter") or descendant:IsA("Beam") or descendant:IsA("Trail") then
				local keypoints = {}
				for _, keypoint in (descendant :: any).Color.Keypoints do
					local _, saturation, value = keypoint.Value:ToHSV()
					table.insert(
						keypoints,
						ColorSequenceKeypoint.new(keypoint.Time, Color3.fromHSV(hue, saturation, value))
					)
				end
				(descendant :: any).Color = ColorSequence.new(keypoints)
			end
		end
	end
end

-- What emitVFXPart runs on a burst (its Prepare) to turn attachments
-- black: `count` of the attachments that hold emitters are picked at
-- random (one at first, two since the same day), and each of their
-- emitters goes from BLACKEN_RED to black by `blackAt` of
-- a particle's life and stays black. An emitter drawn additively (a
-- LightEmission above 0) is drawn plainly, or its black would not show.
local function blackenAttachments(blackAt: number, count: number): (clone: BasePart) -> ()
	return function(clone: BasePart)
		local holders: { Attachment } = {}
		for _, child in clone:GetChildren() do
			if child:IsA("Attachment") and child:FindFirstChildWhichIsA("ParticleEmitter") then
				table.insert(holders, child)
			end
		end
		if #holders == 0 then
			return
		end
		local black = Color3.new(0, 0, 0)
		local fade = ColorSequence.new({
			ColorSequenceKeypoint.new(0, BLACKEN_RED),
			ColorSequenceKeypoint.new(math.clamp(blackAt, 0.01, 0.99), black),
			ColorSequenceKeypoint.new(1, black),
		})
		for _ = 1, math.min(count, #holders) do
			-- Taken out of the list as it is picked, so no attachment twice.
			local chosen = table.remove(holders, math.random(#holders)) :: Attachment
			for _, emitter in chosen:GetChildren() do
				if emitter:IsA("ParticleEmitter") then
					emitter.Color = fade
					if emitter.LightEmission > 0 then
						emitter.LightEmission = 0
					end
				end
			end
		end
	end
end
-- How far down a swing's dust (hitVFX.dust) looks for the floor.
local HIT_DUST_GROUND_SNAP_STUDS = 10
local TRAVEL_HIT_BEHIND_STUDS = 6

local function waterDragonSpeed(): number
	local data = ArcaneData[WATER_DRAGON_SPELL]
	return math.max(((data and data.dragonSpeed) or 35) * ((data and data.mobDragonSpeedScale) or 1), 1)
end

local MobService = {
	Name = "MobService",
	Dependencies = { RelicService, TextIndicatorService, DamageService } :: { any },

	-- Players credited a perfect dodge for the roll they are IN. One
	-- credit per roll: a second mob swinging into the same i-frame window
	-- (or a swing plus a fireball) is the same dodge, not another one.
	-- Cleared when that roll's IsDodging drops, so the next roll can earn
	-- its own. See _creditPerfectDodge.
	_perfectDodgeCredited = {} :: { [Player]: boolean },
}

--[ Mob animation tracks ]--

-- THE BOSSES' OWN ANIMATIONS (2026-12-16, the artist's rigs for the Runic
-- Executioner and the Nine Tailed Beast). A mob's tracks are loaded once
-- and reused (an Animator holds at most 256). An Animation that names a
-- priority (its "Priority" attribute, set in MobData) plays at it: the
-- Executioner's were exported at Idle and would blend into his idle.
export type MobMoveBeat = {
	-- This moment in the animation (seconds, usually one of its markers)...
	at: number,
	-- ... lands this many seconds after the move starts.
	seconds: number,
}
export type MobMove = {
	animation: Animation,
	-- Where in the animation to start (0 if not given).
	from: number?,
	-- In order. The track's speed is set so each lands on time; it plays at
	-- 1 after the last.
	beats: { MobMoveBeat }?,
	-- Fades out when the animation reaches this moment (else it plays out).
	stopAt: number?,
	-- A follow-up of the same track (a combo's next swing): if it is still
	-- playing short of `from`... its first beat, it carries on from where it
	-- is instead of restarting at `from` (2026-12-22: the restart and the
	-- jump popped the Executioner's second sweep).
	continuing: boolean?,
	-- Never faded out at its clip's end (a death, held on its last frame
	-- by the caller; 2026-12-22: the end fade blended it into his bind
	-- pose first).
	holdEnd: boolean?,
	-- Loops until another move takes over (2026-12-22, the Executioner's
	-- Tidal Requiem channel: played once, it ran out mid-move).
	looped: boolean?,
}

local MOVE_FADE_SECONDS = 0.15
-- A move that ends (at its stopAt, or the end of its clip) blends into
-- whatever plays under it over this long (2026-12-22: a move cut at its
-- last frame snapped the body back into idle).
local MOVE_END_FADE_SECONDS = 0.3
local mobTracks: { [Model]: { [Animation]: AnimationTrack } } = setmetatable({}, { __mode = "k" }) :: any
-- Bumped on every PlayMobMove of a track, so a stale beat (the last
-- strike's) never re-paces or stops the next play of it.
local trackPlays: { [AnimationTrack]: number } = setmetatable({}, { __mode = "k" }) :: any

--[ Move effects (MobData moveEffects) ]--

-- GROUND EFFECTS ON A MOVE'S MARKERS (2026-12-22, the Runebark
-- Executioner: dust as his cleaver goes into and comes out of the floor,
-- rings of dust round him, craters). Each spec (MobData
-- EXECUTIONER_MOVE_EFFECTS):
--   kind    "sound" (`soundId`, `volume`), "dust" (GameAssets.VFX.GroundDust, emitted here), "shockwave"
--           (a ring of dust out to `radius`) or "crater" (the ring and
--           Lightning Shatter's ground fracture); the last two are drawn
--           by every client (GimmickEffect, MobController).
--   at      "grip": where his cleaver is (the MOVE_EFFECT_BONE), else his
--           root.
--   air     dust at the bone itself, not on the floor under it (the catch).
--   scale / radius
-- Wired once per track, as it is loaded: the markers fire wherever the
-- server plays it, at whatever pace its beats set.
local MOVE_EFFECT_BONE = "CleaverGrip"
local MOVE_DUST_VFX = "GroundDust"
local MOVE_DUST_GROUND_SNAP_STUDS = 14
-- The two client effects (RelicNetwork GimmickEffect kinds, drawn by
-- MobController).
local GROUND_CRATER_EFFECT = "GroundCrater"
local GROUND_SHOCKWAVE_EFFECT = "GroundShockwave"
local MOVE_EFFECT_DEFAULT_RADIUS = 10

local function moveEffectsFor(mobModel: Model, animation: Animation): { [string]: { any } }?
	local data = (MobData :: any)[mobModel.Name]
	local effects = data and data.moveEffects
	return effects and effects[animation]
end

-- A crater or a ring of dust on the floor at `position`, drawn by every
-- client (MobController): `kind` GROUND_CRATER_EFFECT or
-- GROUND_SHOCKWAVE_EFFECT.
local function groundImpact(kind: string, position: Vector3, radius: number)
	RelicNetwork.GimmickEffect.FireAll({
		Kind = kind,
		From = position,
		To = position,
		Radius = radius,
		Duration = 0,
		StartTime = GameClock.Now(),
	})
end

-- Every player's camera shakes (`preset`, a CameraShakePresets name).
local function shakeEveryone(preset: string)
	local cameraShakeService = Blitz.OptionalService("CameraShakeService")
	if not cameraShakeService then
		return
	end
	for _, player in Players:GetPlayers() do
		cameraShakeService:Shake(player, preset)
	end
end

-- One moveEffects spec, now (see above), or `delay` seconds on.
local function runMoveEffect(mobModel: Model, spec: any)
	if spec.delay and spec.delay > 0 then
		GameClock.Delay(spec.delay, function()
			if mobModel.Parent then
				local now = table.clone(spec)
				now.delay = nil
				runMoveEffect(mobModel, now)
			end
		end)
		return
	end
	if spec.kind == "shake" then
		shakeEveryone(spec.preset)
		return
	end
	local root = getRoot(mobModel)
	if not root then
		return
	end
	local at = root.Position
	if spec.at == "grip" then
		local bone = mobModel:FindFirstChild(MOVE_EFFECT_BONE, true)
		if bone and bone:IsA("Bone") then
			at = bone.TransformedWorldCFrame.Position
		end
	end
	-- `sound` (2026-12-22, his intro's toss and catch): `soundId` there,
	-- at its own pitch, `volume` if given.
	if spec.kind == "sound" then
		playSoundAt(spec.soundId, at, 1, nil, spec.volume)
		return
	end
	if spec.kind == "dust" then
		local options: any = { Scale = spec.scale or 1, MaxParticleSize = HIT_VFX_MAX_PARTICLE_STUDS }
		if not spec.air then
			options.GroundSnapDistance = MOVE_DUST_GROUND_SNAP_STUDS
		end
		emitVFXPart(MOVE_DUST_VFX, CFrame.new(at), nil, options)
		return
	end
	local floor = floorUnder(at) or at
	local kind = if spec.kind == "crater" then GROUND_CRATER_EFFECT else GROUND_SHOCKWAVE_EFFECT
	groundImpact(kind, floor, spec.radius or MOVE_EFFECT_DEFAULT_RADIUS)
end

function MobService.LoadMobTrack(_self: typeof(MobService), mobModel: Model, animation: Animation): AnimationTrack?
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	local animator = humanoid and humanoid:FindFirstChildOfClass("Animator")
	if not animator then
		return nil
	end
	local tracks = mobTracks[mobModel]
	if not tracks then
		tracks = {}
		mobTracks[mobModel] = tracks
	end
	local cached = tracks[animation]
	if cached then
		return cached
	end
	local track = animator:LoadAnimation(animation)
	local priority = animation:GetAttribute("Priority")
	if type(priority) == "string" then
		local ok, value = pcall(function()
			return (Enum.AnimationPriority :: any)[priority]
		end)
		if ok and value then
			track.Priority = value
		end
	end
	tracks[animation] = track
	local effects = moveEffectsFor(mobModel, animation)
	if effects then
		for marker, specs in effects do
			track:GetMarkerReachedSignal(marker):Connect(function()
				if not mobModel.Parent then
					return
				end
				for _, spec in specs do
					runMoveEffect(mobModel, spec)
				end
			end)
		end
	end
	return track
end

--[ Boss intros (MobData introAnimation) ]--

-- An intro's sound (MobData introSoundId) is louder than a move's, and
-- at full volume this far out.
local INTRO_SOUND_VOLUME = 0.6
local INTRO_SOUND_FULL_STUDS = 160
-- An intro sound cut short (MobData introSoundEndAt) fades out over this.
local INTRO_SOUND_END_FADE_SECONDS = 0.3
-- [mob] = its intro, held or playing.
local mobIntros: { [Model]: { track: AnimationTrack, cued: boolean } } = setmetatable({}, { __mode = "k" }) :: any

-- Holds `animation` on its first frame: the boss stands in its opening
-- pose (the Executioner's cleaver planted) until CueMobIntro.
function MobService.HoldMobIntro(self: typeof(MobService), mobModel: Model, animation: Animation)
	local track = self:LoadMobTrack(mobModel, animation)
	if not track then
		return
	end
	self:StopMobMoves(mobModel, track)
	trackPlays[track] = (trackPlays[track] or 0) + 1
	track:Play(0)
	track.TimePosition = 0
	track:AdjustSpeed(0)
	mobIntros[mobModel] = { track = track, cued = false }
end

-- Plays a held intro from its first frame. Once only; nil when there is
-- none to cue. Handed back so the caller can read its Length.
function MobService.CueMobIntro(_self: typeof(MobService), mobModel: Model): AnimationTrack?
	local intro = mobIntros[mobModel]
	if not intro or intro.cued then
		return nil
	end
	intro.cued = true
	local track = intro.track
	-- Its sound (MobData introSoundId), where he stands.
	local data = (MobData :: any)[mobModel.Name]
	local root = getRoot(mobModel)
	if data and data.introSoundId and root then
		local sound = playSoundAt(data.introSoundId, root.Position, 1, nil, data.introSoundVolume or INTRO_SOUND_VOLUME)
		-- Heard whole across the room (2026-12-23, the user's call: the
		-- laugh faded as the camera pulled back from him, past the usual
		-- 20-stud full-volume range).
		sound.RollOffMinDistance = INTRO_SOUND_FULL_STUDS
		sound.RollOffMaxDistance = INTRO_SOUND_FULL_STUDS * 2
		-- Cut short where MobData says (introSoundEndAt), faded out first.
		local endAt = data.introSoundEndAt
		if endAt then
			GameClock.Delay(math.max(endAt - INTRO_SOUND_END_FADE_SECONDS, 0), function()
				if sound.Parent then
					GameClock.Tween(sound, TweenInfo.new(INTRO_SOUND_END_FADE_SECONDS), { Volume = 0 }):Play()
				end
			end)
			GameClock.Delay(endAt, function()
				if sound.Parent then
					sound:Stop()
				end
			end)
		end
	end
	if not track.IsPlaying then
		track:Play(0)
		track.TimePosition = 0
	end
	track:AdjustSpeed(1)
	return track
end

-- Whether the mob's intro is still on (held or playing).
function MobService.IsMobIntroPlaying(_self: typeof(MobService), mobModel: Model): boolean
	local intro = mobIntros[mobModel]
	return intro ~= nil and intro.track.IsPlaying
end

-- Stops every move the mob is playing (a track at Action or above), all
-- but `keep`, so two moves never blend.
function MobService.StopMobMoves(_self: typeof(MobService), mobModel: Model, keep: AnimationTrack?)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	local animator = humanoid and humanoid:FindFirstChildOfClass("Animator")
	if not animator then
		return
	end
	for _, track in animator:GetPlayingAnimationTracks() do
		if track ~= keep and track.Priority.Value >= Enum.AnimationPriority.Action.Value then
			track:Stop(MOVE_FADE_SECONDS)
		end
	end
end

-- Waits (up to `maxSeconds`) while the mob plays a move: a track at Action
-- or above that is running and does not loop (MobData finishMoves). A held
-- intro (speed 0) does not count.
function MobService.WaitForMobMoves(_self: typeof(MobService), mobModel: Model, maxSeconds: number)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	local animator = humanoid and humanoid:FindFirstChildOfClass("Animator")
	if not animator then
		return
	end
	local function playingMove(): boolean
		for _, track in animator:GetPlayingAnimationTracks() do
			if track.Priority.Value >= Enum.AnimationPriority.Action.Value and not track.Looped and track.Speed > 0 then
				return true
			end
		end
		return false
	end
	local deadline = os.clock() + maxSeconds
	while mobModel.Parent and os.clock() < deadline and playingMove() do
		task.wait(0.05)
	end
end

-- Plays a move's animation, paced by its beats (MobMove). nil-safe: a
-- move with no animation plays nothing.
function MobService.PlayMobMove(self: typeof(MobService), mobModel: Model, move: MobMove?): AnimationTrack?
	if not move or not move.animation then
		return nil
	end
	local track = self:LoadMobTrack(mobModel, move.animation)
	if not track then
		return nil
	end
	self:StopMobMoves(mobModel, track)
	local play = (trackPlays[track] or 0) + 1
	trackPlays[track] = play
	if move.looped ~= nil then
		track.Looped = move.looped
	end
	-- A new rig's move on a mob back on its OLD R6 rig (MobData
	-- USE_NEW_RIG) plays the zombie's swing in its place: from the start, at
	-- its own speed, with none of the new animation's beats.
	if move.animation:GetAttribute("LegacyRig") then
		track:Play(MOVE_FADE_SECONDS)
		track:AdjustSpeed(1)
		return track
	end
	local start = move.from or 0
	local beats = move.beats or {}
	local firstBeat = beats[1]
	if
		move.continuing
		and track.IsPlaying
		and firstBeat
		and track.TimePosition >= start - 0.5
		and track.TimePosition < firstBeat.at
	then
		start = track.TimePosition
	else
		track:Play(MOVE_FADE_SECONDS)
		track.TimePosition = start
	end
	local function stopLater(position: number)
		-- Its stopAt, else (a clip that does not loop) its last
		-- MOVE_END_FADE_SECONDS, so it blends out instead of snapping.
		local stopAt = move.stopAt
		if not stopAt and not move.holdEnd and not track.Looped and track.Length > MOVE_END_FADE_SECONDS then
			stopAt = track.Length - MOVE_END_FADE_SECONDS
		end
		if not stopAt or stopAt <= position then
			return
		end
		GameClock.Delay(stopAt - position, function()
			if trackPlays[track] == play and track.IsPlaying then
				track:Stop(MOVE_END_FADE_SECONDS)
			end
		end)
	end
	local function pace(index: number, position: number, elapsed: number)
		local beat = beats[index]
		if not beat then
			track:AdjustSpeed(1)
			stopLater(position)
			return
		end
		local span = beat.seconds - elapsed
		if span <= 0.01 then
			track.TimePosition = beat.at
			pace(index + 1, beat.at, beat.seconds)
			return
		end
		track:AdjustSpeed(math.max(beat.at - position, 0) / span)
		GameClock.Delay(span, function()
			if trackPlays[track] == play and track.IsPlaying then
				pace(index + 1, beat.at, beat.seconds)
			end
		end)
	end
	pace(1, start, 0)
	return track
end

local HttpService = game:GetService("HttpService")

-- Folder under workspace.IgnoreInstances where transient hitbox Models
-- live during their hit-frame window. Picked to match other transient
-- VFX placement (existing ArcaneSpells folder).
local HITBOX_PARENT = workspace.IgnoreInstances.ArcaneSpells

-- Pending ranged-cast registry. Server records each fired cast here;
-- the client-side handler (targeted player's client) calls back via
-- OnMobProjectileHitRequested with the impact CFrame, which the server
-- then validates against this registry before applying damage.
--
-- Shape:
--   [castUuid: string] = {
--       mob            : Model,
--       target         : Player,    -- only this player can report impact
--       damage         : number,
--       canRagdoll     : boolean,
--       hitRadius      : number,
--       expireToken    : {},        -- table identity for stale-fire guard
--   }
--
-- Entries auto-expire via task.delay(projectileLifetime + grace) so
-- dropped/spoofed impact reports don't accumulate.
local PROJECTILE_REGISTRY_EXPIRE_GRACE = 0.5
-- A client's word on a shot (its hit, its perfect dodge) is believed only
-- near where the server has the shot (projectileNear).
local PROJECTILE_REPORT_SLACK_STUDS = 6
local PROJECTILE_REPORT_LEAD_SECONDS = 0.5
-- The server's own hit, when the target's client reports none: the shot
-- must sit within its radius less TIGHTEN (never under MIN) of the
-- target's root for this long.
local PROJECTILE_BACKSTOP_SECONDS = 0.25
local PROJECTILE_BACKSTOP_TIGHTEN_STUDS = 1.5
local PROJECTILE_BACKSTOP_MIN_STUDS = 1.5
local PROJECTILE_BACKSTOP_HEIGHT_STUDS = 8
-- ShamanFireball's MUZZLE_CLEARANCE_DISTANCE: keep the two in step.
local PROJECTILE_MUZZLE_CLEARANCE_STUDS = 5

-- The hit-frame overlap query runs once every this many Heartbeats rather
-- than every frame: a hit window of a few tenths of a second is still
-- sampled several times over, while the gates (death, Jailed,
-- AttackInterrupted) keep running every frame so an interrupt still lands
-- the same frame it fires.
local HIT_QUERY_INTERVAL_FRAMES = 2

-- Overlap params reused across calls. Excludes IgnoreInstances entirely
-- so the hit check only sees player characters + dungeon geometry (the
-- player's own Character is technically a descendant of workspace,
-- which is what we want).
local overlapParams = OverlapParams.new()
overlapParams.FilterType = Enum.RaycastFilterType.Exclude
overlapParams.FilterDescendantsInstances = { workspace.IgnoreInstances }

--[ Private helpers ]--

--[ Pending ranged-cast registry ]--

-- See PROJECTILE_REGISTRY_EXPIRE_GRACE comment above for shape.
MobService._pendingRangedCasts = {}

--[ Hitbox helpers ]--

-- Looks up the Hitbox Model template by name. Warns + returns nil if
-- missing — the user is responsible for authoring these under
-- ReplicatedStorage.GameAssets.Hitboxes.<name>. Each template must be
-- a Model with PrimaryPart set.
-- Credits ONE perfect dodge per roll, from every intercept path (melee
-- swing, ranged cast, projectile impact): the relic fan-out (which also
-- plays the burst), and the "Perfect Dodge!" floater on `anchor` (the hit
-- point, or the head). A second intercept inside the same roll is ignored.
function MobService._creditPerfectDodge(self: typeof(MobService), player: Player, anchor: BasePart?)
	if self._perfectDodgeCredited[player] then
		return
	end
	local character = player.Character
	if not character or character:GetAttribute(Attributes.IsDodging) ~= true then
		return
	end
	self._perfectDodgeCredited[player] = true

	-- Release the credit when THIS roll ends. Re-checked right after
	-- connecting: the attribute can drop on the same frame.
	local connection: RBXScriptConnection
	connection = character:GetAttributeChangedSignal(Attributes.IsDodging):Connect(function()
		if character:GetAttribute(Attributes.IsDodging) ~= true then
			connection:Disconnect()
			self._perfectDodgeCredited[player] = nil
		end
	end)
	if character:GetAttribute(Attributes.IsDodging) ~= true then
		connection:Disconnect()
		self._perfectDodgeCredited[player] = nil
	end

	-- All perfect-dodge-triggered relics (and the burst) fan out from here.
	RelicService:OnPlayerPerfectDodged(player)
	local indicatorAnchor = anchor or character:FindFirstChild("Head")
	if indicatorAnchor and indicatorAnchor:IsA("BasePart") then
		TextIndicatorService:ShowIndicator(player, indicatorAnchor, "Perfect Dodge!")
	end
end

-- Players whose character can still be hit right now. The hit-frame loop
-- stops querying once every one of them is in its hit registry.
function MobService._countHittablePlayers(_self: typeof(MobService)): number
	local count = 0
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if humanoid and humanoid.Health > 0 then
			count += 1
		end
	end
	return count
end

function MobService._resolveHitboxTemplate(_self: typeof(MobService), hitboxName: string): Model?
	local hitboxesFolder = ReplicatedStorage.GameAssets:FindFirstChild("Hitboxes")
	if not hitboxesFolder then
		warn("[MobService] Missing ReplicatedStorage.GameAssets.Hitboxes folder")
		return nil
	end
	local template = hitboxesFolder:FindFirstChild(hitboxName)
	if not template or not template:IsA("Model") then
		warn(("[MobService] Hitbox template '%s' not found or not a Model"):format(hitboxName))
		return nil
	end
	return template
end

-- A one-shot sound in the world for everyone, for the mob code outside this
-- module (MobSimService: the pounce's leap). The id must be in
-- MobController's MOB_WORLD_SOUND_IDS (playSoundAt).
function MobService.PlayWorldSound(
	_self: typeof(MobService),
	soundId: number,
	position: Vector3,
	speed: number?,
	volume: number?
)
	playSoundAt(soundId, position, speed, nil, volume)
end

-- A PUSH, NOT A RAGDOLL (2026-12-02, the Sentinel's Shield Bash): the
-- struck character is shoved straight away from the mob, on its feet, at
-- `speed` studs a second for PUSH_SECONDS. A BodyVelocity on its root, as
-- the ragdoll knockback uses (DamageService): the instance replicates, so
-- it moves a character whose physics its own client owns. Flat only, so a
-- jump or a fall is left alone. Not for a character that took nothing
-- (invulnerable), that is down, or that is braced (SuperArmor).
local PUSH_SECONDS = 0.2
-- The push's grip, as an acceleration (studs/s^2 times the body's mass).
-- Unlimited until 2026-12-08: driven into a wall or a ledge at any force
-- it took, a player was flung up over the walls. This reaches the push's
-- speed in a few frames and gives way to a wall.
local PUSH_MAX_ACCELERATION = 1500
-- EVERY MELEE HIT PUSHES A LITTLE (2026-12-02): an attack that names no
-- push of its own shoves the player this many studs, by the kind of mob.
-- Only the Sentinel's Shield Bash pushes harder, with its own 8 studs. Projectiles and the miniboss's dragons do not push.
local DEFAULT_PUSH_STUDS = {
	-- 4 for every mob (2, 4, 3 and 3 at first, then 3.5 with the Elite at 5).
	[EnemyTypes.Normal] = 4,
	[EnemyTypes.Elite] = 4,
	[EnemyTypes.Miniboss] = 4,
	[EnemyTypes.Boss] = 4,
}
-- A character just pushed is not pushed again for this long, so a pack
-- cannot bounce a player from mob to mob.
local PUSH_IMMUNITY_SECONDS = 0.5
-- A push cut shorter than this by a wall or an edge is dropped.
local MIN_PUSH_STUDS = 0.3
local lastPushedAt: { [Model]: number } = setmetatable({}, { __mode = "k" }) :: any

-- The push speed of a mob's plain hit (see DEFAULT_PUSH_STUDS).
local function defaultPushVelocity(mobModel: Model): number?
	local studs = DEFAULT_PUSH_STUDS[mobModel:GetAttribute(Attributes.EnemyType) :: any]
	return if studs then studs / PUSH_SECONDS else nil
end

local function pushCharacter(character: Model, mobModel: Model, speed: number)
	local characterRoot = getRoot(character)
	local mobRoot = getRoot(mobModel)
	if
		not characterRoot
		or not mobRoot
		or character:GetAttribute(Attributes.Invulnerable) == true
		or character:GetAttribute(Attributes.Death) == true
		or character:GetAttribute(Attributes.SuperArmor) == true
	then
		return
	end
	local now = GameClock.Now()
	local pushedAt = lastPushedAt[character]
	if pushedAt and now - pushedAt < PUSH_IMMUNITY_SECONDS then
		return
	end
	lastPushedAt[character] = now
	local away = (characterRoot.Position - mobRoot.Position) * Vector3.new(1, 0, 1)
	local direction = if away.Magnitude > 0.05 then away.Unit else mobRoot.CFrame.LookVector
	-- NEVER THROUGH A WALL OR OFF THE FLOOR (2026-12-22: a push sent
	-- players out the side of the map): cut short where either would be.
	local allowed = safeShoveDistance(characterRoot, direction, speed * PUSH_SECONDS)
	if allowed < MIN_PUSH_STUDS then
		return
	end
	speed = allowed / PUSH_SECONDS
	local push = Instance.new("BodyVelocity")
	push.Name = "MobPush"
	local grip = characterRoot.AssemblyMass * PUSH_MAX_ACCELERATION
	push.MaxForce = Vector3.new(grip, 0, grip)
	push.Velocity = direction * speed * GameClock.Scale()
	push.Parent = characterRoot
	GameClock.Debris(push, PUSH_SECONDS)
end

-- Runs overlap-check hit detection over the hitbox Model's parts for
-- the attack's hitFrameDuration. Each BasePart in the hitbox Model
-- contributes its own overlap zone (multi-zone attacks: cones, AoE
-- rings, fans, etc. — anything the designer authored as separate
-- Parts).
--
-- One damage application per (player, attack) — players who walk
-- through multiple zones within one swing aren't multi-hit.
function MobService._runHitDetection(
	self: typeof(MobService),
	mobModel: Model,
	attack: any,
	queryParts: () -> { BasePart },
	hitboxModel: Model?
)
	-- `attack.hitRegistry`: shared with another window of the same attack,
	-- so a player it hit is not hit again (the dragon, then its end blast).
	local hitRegistry: { [Player]: boolean } = attack.hitRegistry or {}
	local cloneRegistry: { [Model]: boolean } = {}
	local clones = Blitz.OptionalService("ShadowCloneService")
	local hitCount = 0
	local frameIndex = 0
	local startTime = GameClock.Now()
	-- Cache the mob's humanoid so the per-tick alive-check below
	-- doesn't pay a FindFirstChildOfClass lookup every Heartbeat.
	local mobHumanoid = mobModel:FindFirstChildOfClass("Humanoid")

	while GameClock.Now() - startTime < attack.hitFrameDuration do
		if not mobModel.Parent then
			return
		end
		if hitboxModel and not hitboxModel.Parent then
			return
		end
		-- Bail if the mob died mid-hitframe. Without this the loop
		-- keeps applying damage for the full hitFrameDuration even
		-- after a kill — MobBase's _relocateToDeadFolder reparents to
		-- DeadMobs but doesn't destroy the model, so the
		-- mobModel.Parent check above still passes.
		if mobHumanoid and mobHumanoid.Health <= 0 and not attack.detached then
			return
		end
		-- Jail interrupt: Portable Justice fired mid-hitframe. The
		-- mob's swing animation continues to play out (cheaper than
		-- yanking it mid-frame, and gives the player visual feedback
		-- that the jail landed RIGHT AS the mob was about to connect)
		-- but no further damage applies. Without this gate, a melee
		-- mob jailed during its hitFrameDuration still landed the hit
		-- because the loop only checked death + hitbox existence.
		if mobModel:GetAttribute(Attributes.Jailed) == true and not attack.detached then
			return
		end
		-- Interrupt: a phase change / death cancelled this attack mid-hitframe
		-- (MobBase:_interruptAttack stamps the flag). Stop applying damage.
		-- (Not a `detached` hit: a projectile already let go flies on.)
		if mobModel:GetAttribute("AttackInterrupted") == true and not attack.detached then
			return
		end

		-- Spatial query only every HIT_QUERY_INTERVAL_FRAMES frames (the
		-- first frame of the window always queries).
		if frameIndex % HIT_QUERY_INTERVAL_FRAMES ~= 0 then
			frameIndex += 1
			RunService.Heartbeat:Wait()
			continue
		end

		do
			for _, part in queryParts() do
				local model = part:FindFirstAncestorWhichIsA("Model")
				if not model then
					continue
				end
				-- A Shadow Clone BEFORE the Humanoid gate: its proxy is a bare
				-- part with no Humanoid, so it never got past that gate and no
				-- melee or area attack ever counted on a clone (2026-11-07).
				if clones and clones:IsClone(model) then
					if not cloneRegistry[model] then
						cloneRegistry[model] = true
						clones:HitClone(model)
					end
					continue
				end
				local humanoid = model:FindFirstChildOfClass("Humanoid")
				if not humanoid or humanoid.Health <= 0 then
					continue
				end
				local player = Players:GetPlayerFromCharacter(model)
				if not player or hitRegistry[player] then
					continue
				end
				hitRegistry[player] = true
				hitCount += 1

				-- Dodge intercept: the player perfectly dodged this swing.
				-- Same UX as the prior implementation — small invisible part
				-- at the hit point to anchor the indicator.
				if model:GetAttribute(Attributes.IsDodging) then
					local perfectDodgedPart = Instance.new("Part")
					perfectDodgedPart.Size = Vector3.new(1, 1, 1)
					perfectDodgedPart.Transparency = 1
					perfectDodgedPart.CFrame = part.CFrame
					perfectDodgedPart.Anchored = true
					perfectDodgedPart.CanCollide = false
					perfectDodgedPart.Parent = workspace.IgnoreInstances.ArcaneSpells
					GameClock.Debris(perfectDodgedPart, 2)

					-- One credit per roll, relics + floater (_creditPerfectDodge).
					self:_creditPerfectDodge(player, perfectDodgedPart)
				else
					DamageService:PlayerTakeDamage(player, mobModel, attack.damage, attack.canRagdoll)
					if attack.pushVelocity then
						pushCharacter(model, mobModel, attack.pushVelocity)
					end
				end
			end
		end

		-- Every hittable player is already registered (hit or dodged): the
		-- registry cannot grow, so the rest of the window has nothing left
		-- to find. Not while a Shadow Clone stands unhit: it may still step
		-- in (the early stop used to end the window the frame the player
		-- was hit, 2026-11-07).
		if hitCount >= self:_countHittablePlayers() then
			local cloneLeft = false
			if clones then
				for _, clone in clones:GetClones() do
					if clone.alive and not cloneRegistry[clone.model] then
						cloneLeft = true
						break
					end
				end
			end
			if not cloneLeft then
				return
			end
		end

		frameIndex += 1
		RunService.Heartbeat:Wait()
	end
end

-- Computes the lunge goal CFrame for an attack with lungeDistance > 0.
-- Raycasts forward — if a wall is in the way, the goal is clipped to
-- LUNGE_WALL_MARGIN short of the wall so the mob neither tweens THROUGH
-- geometry nor ends with its body half inside it. (A Humanoid rig used to
-- be pushed back out by physics; a client-simulated mob has no physics,
-- and one left inside a wall could walk out of the room through it.)
local LUNGE_WALL_MARGIN = 2.5

function MobService._computeLungeGoalCFrame(_self: typeof(MobService), root: BasePart, lungeDistance: number): CFrame
	local goalCFrame = root.CFrame + root.CFrame.LookVector * lungeDistance

	local rayOrigin = root.Position - Vector3.new(0, root.Size.Y, 0)
	local rayDirection = root.CFrame.LookVector * (lungeDistance + LUNGE_WALL_MARGIN)

	local raycastParams = RaycastParams.new()
	raycastParams.FilterType = Enum.RaycastFilterType.Include
	raycastParams.FilterDescendantsInstances = {
		workspace.IgnoreInstances.Map,
		workspace.IgnoreInstances.Boundaries,
	}

	local raycastResult = workspace:Raycast(rayOrigin, rayDirection, raycastParams)
	if raycastResult then
		-- Back off the wall along the lunge, never behind where it started,
		-- and keep the mob's facing.
		local travel = math.max(raycastResult.Distance - LUNGE_WALL_MARGIN, 0)
		goalCFrame = root.CFrame + root.CFrame.LookVector * travel
	end

	return goalCFrame
end

-- Every hit a CORRUPTED mob lands on a player scales by this
-- (Shared/Data/CorruptionData).
local function damageMultiplier(mobModel: Model): number
	return if mobModel:GetAttribute(Attributes.Corrupted) == true then CorruptionData.DamageMultiplier else 1
end

--[ Public API ]--

-- Shared mob-melee hitbox primitive. The ONE code path that turns an authored
-- GameAssets.Hitboxes.<name> Model into a telegraphed, damaging, self-cleaning
-- hitbox. BOTH the declarative generic-melee adapter (ExecuteMobAttack, below)
-- and imperative uniqueAttacks `run` callbacks call this — so a bespoke boss
-- move reuses the same telegraph + damage + interrupt/dodge handling as a basic
-- mob swing instead of hand-rolling its own overlap loop.
--
-- Owns the full hit-frame timeline (blocks for windUpDuration + hitFrameDuration):
--   1. Telegraph: client visual flash + optional onTelegraph hook (windup start).
--   2. Block windUpDuration (telegraph showing, no damage).
--   3. Interrupt gate (death / phase change stamped "AttackInterrupted").
--   4. Lunge (opt-in via lungeDistance) — synced to hit-frame start.
--   5. Hit detection for hitFrameDuration: a data hitbox is queried in
--      place; a template is cloned server-side, queried, then destroyed.
--   6. Returns once a lunge has landed, so a follow-up strike starts from
--      where the mob ended up.
--
-- config fields (one of hitbox / hitboxName):
--   hitbox           : mobHitbox.Spec?        — DATA hitbox (Shared/Functions/Mob/mobHitbox):
--                                               queried directly, telegraphed via Mob.MobTelegraph.
--                                               Preferred: nothing is cloned or replicated per swing.
--   hitboxName       : string?               — GameAssets.Hitboxes.<name> template (older attacks)
--   cframe           : CFrame | (mob) -> CFrame  — world placement, resolved ONCE so the client
--                                                  visual + server hitbox land identically
--   damage           : number
--   canRagdoll       : boolean?
--   pushVelocity     : number?               — a struck player is shoved away at this speed,
--                                               on their feet (pushCharacter); default: the
--                                               mob's plain push (DEFAULT_PUSH_STUDS)
--   windUpDuration   : number?               — default 0 (no telegraph delay)
--   hitFrameDuration : number?               — default 0 (no damage window)
--   lungeDistance    : number?               — default 0 (no lunge)
--   onTelegraph      : (mob, cframe) -> ()?   — optional; fired server-side at windup start for
--                                               signature VFX / camera shake (owns its replication)
--   rangedTelegraph  : boolean?              — a ranged attack's flash: clients show it even
--                                               with mob hitboxes hidden (2026-10-30)
--   sweepFrom        : Vector3?              — data hitboxes: where the client's windup fill
--                                               sweeps from (default: the mob; 2026-11-08)
--   follow           : Model?                — data hitboxes (2026-12-01): the telegraph rides
--                                               (the mob itself, 2026-12-20: WELDED, it also
--                                               turns with the mob until the hit)
--                                               over this character and the hit lands where it
--                                               was `followLockSeconds` before the wind-up ended
--   followLockSeconds: number?               — see follow (default 0: it follows to the hit)
--   onLock           : (cframe) -> ()?       — fired (spawned) when a following hitbox locks
--   travelSpeedScale : number?               — a dragon hitbox runs this many times its
--                                               usual speed (default 1; the Tidal lanes)
--   telegraphHitFrameDuration : number?      — the flash's hit frame, when shorter than the hit's
--   soundId          : number?               — a swing sound without a burst (see hitVFX)
--   soundVolume      : number?               — that sound's volume (default WORLD_SOUND_VOLUME)
--   onHitStart       : () -> ()?             — called (not spawned) as the hit frame starts
--   bodyRadius       : number?               — data hitboxes: a BODY hit. The box is only the
--   bodyPosition     : () -> Vector3            warning; for hitFrameDuration a player is hit
--                                               within bodyRadius of bodyPosition() (the mob
--                                               as it charges: MobSimService._runCharge)
--   telegraphEffect  : string?               — a visual the clients fly down the hitbox
--                                               ("WaterDragon"; Mob.blink `Effect`)
--   endBlast         : { radius: number, hitFrameDuration: number? }?
--                                             — a travelling box only: a circle at the box's
--                                               far end that hits as the thing reaches it
--                                               (the Executioner's dragon bursting, 2026-12-25),
--                                               warned by a circle of its own; a player the
--                                               box already hit is not hit again
--   hitVFX           : { name, forward?, turn?, scale?, soundId?, feet? }?
--                                             — a GameAssets.VFX burst at the mob as the hit
--                                               frame starts (emitVFXPart), `forward` studs
--                                               ahead of its root and turned by `turn`
-- A lane cut at a wall (see SpawnHitbox): how high its ray runs over the
-- floor, and the shortest lane a cut leaves.
local LANE_WALL_RAY_HEIGHT = 3
local LANE_MIN_STUDS = 8

function MobService.SpawnHitbox(self: typeof(MobService), mobModel: Model, config: any)
	if not mobModel or not mobModel.Parent then
		return
	end
	if not getRoot(mobModel) then
		return
	end

	-- Resolve placement ONCE (function or literal CFrame). Reused for the client
	-- visual AND the server hitbox so the two render at exactly the same place.
	local cframe = config.cframe
	if type(cframe) == "function" then
		cframe = cframe(mobModel)
	end
	if typeof(cframe) ~= "CFrame" then
		warn("[MobService] SpawnHitbox: config.cframe missing or not a CFrame")
		return
	end

	local windUpDuration = config.windUpDuration or 0
	local hitFrameDuration = config.hitFrameDuration or 0
	-- Set while this hitbox's lunge has fired but not landed (Phase 3).
	local lungePending = false

	-- ============================================================
	-- Phase 1: telegraph (visual flash + optional VFX hook) at windup start
	-- ============================================================
	-- Client uses windUpDuration to ramp the hitbox UP (transparent → opaque)
	-- during windup so the player sees the danger zone intensifying, then fades
	-- it DOWN over hitFrameDuration so the visual peaks at impact and clears as
	-- the damage window closes. Firing at windup START (not hit-frame start) is
	-- what gives the player time to react.
	local spec = config.hitbox
	-- A FOLLOWING telegraph (data hitboxes only; see `follow` above).
	local follow: Model? = if spec then config.follow else nil
	local followLock: number = math.clamp(config.followLockSeconds or 0, 0, windUpDuration)
	-- A TRAVELLING hitbox (WATER_DRAGON_EFFECT on a box): the dragon is the
	-- hit. It is RELEASED as the hit frame starts and flies on by itself
	-- (see Phase 4); the attack's own timeline is unchanged.
	local travelSpeed: number? = nil
	if spec and spec.shape == "box" and config.telegraphEffect == WATER_DRAGON_EFFECT then
		travelSpeed = waterDragonSpeed() * (config.travelSpeedScale or 1)
	elseif spec and spec.shape == "box" and config.travelSpeed then
		-- `travelSpeed` (2026-12-03, the Orb Spiral): any box flown at a speed
		-- of its own, by whatever visual `telegraphEffect` names.
		travelSpeed = config.travelSpeed
	end
	-- ITS END BLAST (config.endBlast): a circle on the box's far end, lit
	-- from the wind-up's start until the thing gets there.
	local endBlast = if travelSpeed then config.endBlast else nil
	-- IT ENDS AT A WALL (2026-12-25, the user's call: the dragon flew its
	-- whole lane through a wall and burst on the far side). A lane with an
	-- end blast is cut where its centre line meets a dungeon wall, never
	-- under LANE_MIN_STUDS: the warning, the dragon, the hits and the
	-- blast all take the cut lane, so the blast lands on the wall.
	if endBlast and spec then
		local rooms = workspace.IgnoreInstances.Map:FindFirstChild("DungeonRooms")
		local walls = rooms and rooms:FindFirstChild("Walls")
		local mobRoot = getRoot(mobModel)
		if walls and mobRoot then
			local look: Vector3 = cframe.LookVector
			if (mobRoot.Position - cframe.Position):Dot(look) > 0 then
				look = -look
			end
			local length = spec.size.Z
			local near = cframe.Position - look * (length / 2)
			local wallParams = RaycastParams.new()
			wallParams.FilterType = Enum.RaycastFilterType.Include
			wallParams.FilterDescendantsInstances = { walls }
			local hit = workspace:Raycast(near + Vector3.new(0, LANE_WALL_RAY_HEIGHT, 0), look * length, wallParams)
			if hit then
				local cut = math.max(hit.Distance, LANE_MIN_STUDS)
				if cut < length then
					spec = { shape = "box", size = Vector3.new(spec.size.X, spec.size.Y, cut) }
					cframe = cframe - look * ((length - cut) / 2)
				end
			end
		end
	end
	local endBlastSpec: any = nil
	local endBlastCFrame: CFrame? = nil
	local endBlastAfter = 0
	if endBlast and spec then
		local look: Vector3 = cframe.LookVector
		local mobRoot = getRoot(mobModel)
		local from = config.sweepFrom or (mobRoot and mobRoot.Position)
		if from and (from - cframe.Position):Dot(look) > 0 then
			look = -look
		end
		endBlastSpec = { shape = "circle", size = Vector3.new(endBlast.radius * 2, 0, endBlast.radius * 2) }
		local blastCFrame: CFrame = cframe + look * (spec.size.Z / 2)
		endBlastCFrame = blastCFrame
		endBlastAfter = spec.size.Z / (travelSpeed :: number)
		-- (Its circle was drawn here, with the lane, until 2026-12-25: the
		-- user's call, it comes up as the thing is let go, below.)
	end
	if spec then
		MobNetwork.MobTelegraph.FireAll({
			Mob = mobModel,
			Shape = if spec.shape == "circle" then "Circle" elseif spec.shape == "cone" then "Cone" else "Box",
			Size = spec.size,
			CFrame = cframe,
			StartTime = GameClock.Now(),
			WindUpDuration = windUpDuration,
			-- The FLASH's hit frame may be shorter than the hit's (a charge: the
			-- lane flashes and fades while the mob is still running it).
			HitFrameDuration = config.telegraphHitFrameDuration or hitFrameDuration,
			Ranged = config.rangedTelegraph == true,
			SweepFrom = config.sweepFrom,
			Follow = follow,
			FollowLock = if follow then followLock else nil,
			Effect = config.telegraphEffect,
			EffectSpeed = travelSpeed,
		})
	else
		Combat.MobAttack.FireAll({
			Mob = mobModel,
			HitboxName = config.hitboxName,
			CFrame = cframe,
			WindUpDuration = windUpDuration,
			HitFrameDuration = hitFrameDuration,
			Ranged = config.rangedTelegraph == true,
		})
	end
	-- The swing's sound (hitVFX.soundId), HIT_SOUND_LEAD_SECONDS before the
	-- hit frame so its whoosh is on the hit (2026-12-01: started at the hit
	-- frame it read as late), at a pitch of its own each swing so a combo is
	-- not one sound three times.
	local swingSoundId = config.soundId or (config.hitVFX and config.hitVFX.soundId)
	if swingSoundId then
		GameClock.Delay(math.max(windUpDuration - HIT_SOUND_LEAD_SECONDS, 0), function()
			local root = getRoot(mobModel)
			if not root or not mobModel.Parent or mobModel:GetAttribute("AttackInterrupted") == true then
				return
			end
			local pitch = HIT_SOUND_PITCH_MIN + math.random() * (HIT_SOUND_PITCH_MAX - HIT_SOUND_PITCH_MIN)
			-- hitVFX.soundSpeed: the whole range that much faster or slower.
			pitch *= (config.hitVFX and config.hitVFX.soundSpeed) or 1
			playSoundAt(
				swingSoundId,
				root.Position,
				pitch,
				nil,
				(config.hitVFX and config.hitVFX.soundVolume) or config.soundVolume
			)
		end)
	end
	if config.onTelegraph then
		-- Spawned so a yielding / erroring hook can't stall or break the
		-- hit-frame timeline. The hook owns its own client replication.
		task.spawn(config.onTelegraph, mobModel, cframe)
	end

	-- ============================================================
	-- Phase 2: windup wait (no damage yet)
	-- ============================================================
	if follow then
		-- It rides over `follow` until followLock before the hit, then the
		-- spot is fixed HERE: the hit is tested there, every client is told
		-- (TELEGRAPH_LOCK_ATTRIBUTE) and the caller hears (onLock).
		local tracked = windUpDuration - followLock
		if tracked > 0 then
			GameClock.Wait(tracked)
		end
		if not mobModel.Parent then
			return
		end
		local followRoot = getRoot(follow)
		local ground = followRoot and floorUnder(followRoot.Position)
		if ground then
			local rotation = cframe.Rotation
			-- FOLLOWING ITSELF (2026-12-20, the Senbon Storm): a telegraph
			-- WELDED to the mob, which turns with it too.
			local look = if follow == mobModel and followRoot
				then followRoot.CFrame.LookVector * Vector3.new(1, 0, 1)
				else nil
			if look and look.Magnitude > 0.01 then
				rotation = CFrame.lookAt(Vector3.zero, look.Unit).Rotation
			end
			cframe = CFrame.new(ground) * rotation
		end
		mobModel:SetAttribute(TELEGRAPH_LOCK_ATTRIBUTE, cframe.Position)
		-- Cleared once the hit is over, so the next one starts unlocked.
		GameClock.Delay(followLock + hitFrameDuration + TELEGRAPH_LOCK_CLEAR_SECONDS, function()
			if mobModel.Parent then
				mobModel:SetAttribute(TELEGRAPH_LOCK_ATTRIBUTE, nil)
			end
		end)
		if config.onLock then
			task.spawn(config.onLock, cframe)
		end
		if followLock > 0 then
			GameClock.Wait(followLock)
		end
	elseif windUpDuration > 0 then
		GameClock.Wait(windUpDuration)
	end
	if not mobModel.Parent then
		return
	end

	-- Interrupt gate: a boss phase change OR the mob's death (both call
	-- MobBase:_interruptAttack, which stamps "AttackInterrupted") cancels the
	-- attack HERE — before the lunge + hitbox fire. That stops the mob lunging
	-- (moving) or spawning a damage hitbox into a cutscene. The visual telegraph
	-- already fired at windup-start; it self-fades client-side.
	if mobModel:GetAttribute("AttackInterrupted") == true then
		return
	end

	-- The hit frame starts: a BODY hit sets its mob moving here (onHitStart).
	if config.onHitStart then
		config.onHitStart()
	end

	-- ============================================================
	-- Phase 3: lunge (opt-in) — fires at hit-frame start
	-- ============================================================
	if config.lungeDistance and config.lungeDistance > 0 then
		local root = getRoot(mobModel)
		if not root then
			return
		end
		local goalCFrame = self:_computeLungeGoalCFrame(root, config.lungeDistance)
		Combat.MobLunge.FireAll({
			Mob = mobModel,
			StartCFrame = root.CFrame,
			GoalCFrame = goalCFrame,
			ServerTime = GameClock.Now(),
		})

		-- Server-side: tween the mob to the goal mid-hitframe. Without this the
		-- server-authoritative position lags and the next AI tick's distance
		-- check sees stale data.
		lungePending = true
		GameClock.Delay(hitFrameDuration * 0.5, function()
			if mobModel.Parent and not mobModel:GetAttribute("AttackInterrupted") then
				mobModel:PivotTo(goalCFrame)
			end
			lungePending = false
		end)
	end

	-- The swing's own burst (MobData `strikeVFX`), as the hit frame starts.
	local hitVFX = config.hitVFX
	if hitVFX then
		local root = getRoot(mobModel)
		if root then
			local hitHue = attackHue(mobModel, hitVFX.hue)
			emitVFXPart(
				hitVFX.name,
				root.CFrame * CFrame.new(0, 0, -(hitVFX.forward or 0)) * (hitVFX.turn or CFrame.identity),
				nil,
				-- Uncapped: these slashes are authored at the 10-stud editor
				-- limit, so under the default cap `scale` did nothing to them.
				-- `color`: the whole burst in one colour. `tint`: its own
				-- colours multiplied by one (its gradients and darks kept).
				{
					Scale = hitVFX.scale or 1,
					MaxParticleSize = HIT_VFX_MAX_PARTICLE_STUDS,
					Color = hitVFX.color,
					Tint = hitVFX.tint,
					-- `blacken`: `blackenCount` of its attachments (1 if not
					-- given), different ones each swing, have every particle of
					-- their own go from red to black (black from that share of
					-- its life on).
					-- `hue`: every colour moved to that hue (hueShift).
					Prepare = if hitVFX.blacken
						then blackenAttachments(hitVFX.blacken, hitVFX.blackenCount or 1)
						elseif hitHue then hueShift(hitHue)
						else nil,
				}
			)
			-- Dust off the floor where the swing lands (`dust`: a prefab name,
			-- how far ahead of the mob, and its size).
			local dust = hitVFX.dust
			if dust then
				emitVFXPart(dust.name, root.CFrame * CFrame.new(0, 0, -(dust.forward or 0)), nil, {
					GroundSnapDistance = HIT_DUST_GROUND_SNAP_STUDS,
					Scale = dust.scale or 1,
					EmitScale = dust.emitScale or 1,
					MaxParticleSize = HIT_VFX_MAX_PARTICLE_STUDS,
				})
			end
			-- A crater where it lands (`crater`: how far ahead, and its
			-- radius; the Executioner's slam, 2026-12-22).
			-- `impactSoundId`: a second sound as it lands (the slam's ground
			-- smash, his Pounce Stomp's, 2026-12-22), where the crater is.
			if hitVFX.impactSoundId then
				local ahead = (hitVFX.crater and hitVFX.crater.forward) or hitVFX.forward or 0
				playSoundAt(
					hitVFX.impactSoundId,
					root.Position + root.CFrame.LookVector * ahead,
					nil,
					nil,
					hitVFX.impactSoundVolume
				)
			end
			-- `shake`: every player's camera (the slam's Medium, 2026-12-22).
			if hitVFX.shake then
				shakeEveryone(hitVFX.shake)
			end
			local crater = hitVFX.crater
			if crater then
				local spot = root.Position + root.CFrame.LookVector * (crater.forward or 0)
				groundImpact(
					GROUND_CRATER_EFFECT,
					floorUnder(spot) or spot,
					crater.radius or MOVE_EFFECT_DEFAULT_RADIUS
				)
			end
			-- A second burst on the floor under it (`feet`, authored with its
			-- floor FEET_VFX_LIFT_STUDS under its pivot).
			if hitVFX.feet then
				local floor = snapToGround(root.Position) or root.Position
				emitVFXPart(
					hitVFX.feet,
					CFrame.new(floor + Vector3.new(0, FEET_VFX_LIFT_STUDS, 0)) * root.CFrame.Rotation
				)
			end
		end
	end

	-- ============================================================
	-- Phase 4: hit detection
	-- ============================================================
	-- _runHitDetection only reads hitFrameDuration / damage / canRagdoll.
	local attackInfo = {
		hitFrameDuration = hitFrameDuration,
		damage = (config.damage :: number) * damageMultiplier(mobModel),
		canRagdoll = config.canRagdoll,
		-- Its own push, else the mob's plain one. A ragdoll hit throws the
		-- player already.
		pushVelocity = config.pushVelocity or (if config.canRagdoll then nil else defaultPushVelocity(mobModel)),
	}
	if spec then
		-- Data hitbox: each player is tested by where they STAND (their root's
		-- footprint, mobHitbox.contains), exactly against the shape. Their
		-- root is handed to the shared loop as the part that was hit.
		-- A travelling hitbox only hits where the dragon IS: the stretch of
		-- the box around its head, which runs from the end the fill swept
		-- from (the mob's end unless told) to the other at travelSpeed.
		local travelStarted = GameClock.Now()
		local travelLook: Vector3 = cframe.LookVector
		if travelSpeed then
			local mobRoot = getRoot(mobModel)
			local from = config.sweepFrom or (mobRoot and mobRoot.Position)
			if from and (from - cframe.Position):Dot(travelLook) > 0 then
				travelLook = -travelLook
			end
		end
		local bodyRadius: number? = config.bodyRadius
		local function struck(position: Vector3): boolean
			if bodyRadius then
				-- A BODY hit (a charge): the mob itself is the hitbox, wherever
				-- the server has it now. The box is only its warning.
				local offset = position - config.bodyPosition()
				return math.abs(offset.Y) <= BODY_HIT_HEIGHT_STUDS
					and Vector3.new(offset.X, 0, offset.Z).Magnitude <= bodyRadius
			end
			if not mobHitbox.contains(cframe, spec, position) then
				return false
			end
			if not travelSpeed then
				return true
			end
			local along = (position - cframe.Position):Dot(travelLook) + spec.size.Z / 2
			local head = (GameClock.Now() - travelStarted) * travelSpeed
			-- `travelHitAhead` / `travelHitBehind`: a smaller thing than a dragon.
			return along <= head + (config.travelHitAhead or TRAVEL_HIT_AHEAD_STUDS)
				and along >= head - (config.travelHitBehind or TRAVEL_HIT_BEHIND_STUDS)
		end
		local function standingInside(): { BasePart }
			local inside = {}
			for _, player in Players:GetPlayers() do
				local root = getRoot.fromPlayer(player)
				if root and struck(root.Position) then
					table.insert(inside, root)
				end
			end
			for _, root in cloneRoots() do
				if struck(root.Position) then
					table.insert(inside, root)
				end
			end
			return inside
		end
		if travelSpeed then
			-- A PROJECTILE, like the shaman's (2026-12-01; for an hour the
			-- mob stood in its hit frame, telegraph lit, for the whole run):
			-- the dragon is let go here and hits on its own until it has run
			-- the box, whatever the mob does next (`detached`: its death, a
			-- Jail or an interrupt no longer stop it). The mob is held only
			-- for the attack's own short hit frame.
			local flight = {
				hitFrameDuration = spec.size.Z / travelSpeed,
				damage = attackInfo.damage,
				canRagdoll = attackInfo.canRagdoll,
				-- THE DRAGON SHOVES (2026-12-03; it pushed nobody before): a
				-- player it hits is knocked back a little, the mob's plain
				-- push, away from him. Not carried down the lane as the player
				-- spell carries a mob. Only the dragon: the Orb Spiral's orbs,
				-- which fly the same way, push nobody.
				pushVelocity = if config.telegraphEffect == WATER_DRAGON_EFFECT then attackInfo.pushVelocity else nil,
				detached = true,
				hitRegistry = {},
			}
			task.spawn(self._runHitDetection, self, mobModel, flight, standingInside)
			-- Its end blast, as it reaches the far end: the circle there,
			-- sparing anyone the flight already hit.
			if endBlastSpec and endBlastCFrame then
				local blastCFrame: CFrame = endBlastCFrame
				-- Its circle, now that the thing is on its way: it fills
				-- over the flight.
				MobNetwork.MobTelegraph.FireAll({
					Mob = mobModel,
					Shape = "Circle",
					Size = endBlastSpec.size,
					CFrame = blastCFrame,
					StartTime = GameClock.Now(),
					WindUpDuration = endBlastAfter,
					HitFrameDuration = (endBlast and endBlast.hitFrameDuration) or END_BLAST_HIT_SECONDS,
					Ranged = config.rangedTelegraph == true,
				})
				local blast = {
					hitFrameDuration = (endBlast and endBlast.hitFrameDuration) or END_BLAST_HIT_SECONDS,
					damage = flight.damage,
					canRagdoll = flight.canRagdoll,
					pushVelocity = flight.pushVelocity,
					detached = true,
					hitRegistry = flight.hitRegistry,
				}
				GameClock.Delay(endBlastAfter, function()
					if not mobModel.Parent then
						return
					end
					self:_runHitDetection(mobModel, blast, function(): { BasePart }
						local inside = {}
						for _, player in Players:GetPlayers() do
							local root = getRoot.fromPlayer(player)
							if root and mobHitbox.contains(blastCFrame, endBlastSpec, root.Position) then
								table.insert(inside, root)
							end
						end
						for _, root in cloneRoots() do
							if mobHitbox.contains(blastCFrame, endBlastSpec, root.Position) then
								table.insert(inside, root)
							end
						end
						return inside
					end)
				end)
			end
			if hitFrameDuration > 0 then
				GameClock.Wait(hitFrameDuration)
			end
		else
			self:_runHitDetection(mobModel, attackInfo, standingInside)
		end
	else
		-- No / invalid hitboxName: telegraph-only (already fired).
		local hitboxTemplate = config.hitboxName and self:_resolveHitboxTemplate(config.hitboxName)
		if hitboxTemplate then
			local hitboxModel = hitboxTemplate:Clone()
			hitboxModel:PivotTo(cframe)
			hitboxModel.Parent = HITBOX_PARENT
			local hitParts = {}
			for _, descendant in hitboxModel:GetDescendants() do
				if descendant:IsA("BasePart") then
					table.insert(hitParts, descendant)
				end
			end
			self:_runHitDetection(mobModel, attackInfo, function()
				local touched = {}
				for _, hitboxPart in hitParts do
					for _, part in workspace:GetPartBoundsInBox(hitboxPart.CFrame, hitboxPart.Size, overlapParams) do
						table.insert(touched, part)
					end
				end
				-- Clones sit under IgnoreInstances, which the overlap skips.
				for _, root in cloneRoots() do
					for _, hitboxPart in hitParts do
						if insideBox(hitboxPart, root.Position) then
							table.insert(touched, root)
							break
						end
					end
				end
				return touched
			end, hitboxModel)
			if hitboxModel.Parent then
				hitboxModel:Destroy()
			end
		end
	end

	-- A detection that ended early (everyone already hit) must not hand a
	-- follow-up strike a mob that has not finished its lunge.
	while lungePending do
		RunService.Heartbeat:Wait()
	end
end

-- Called at WIND-UP START for kind="melee" generic attacks (MobBase, and
-- MobSimService for client-simulated mobs). Thin adapter mapping one MobData
-- genericAttacks entry onto SpawnHitbox (the shared primitive that owns the
-- visual + damage timeline). Blocks for (wind-up + hitFrameDuration); the
-- caller owns recoveryDuration after. `windUpOverride` is a follow-up
-- strike's shorter wind-up (MobData `strikes` / `followUpWindUpDuration`).
-- `strike` is which swing of the attack this is (1 first): it picks the
-- swing's burst from MobData `strikeVFX`, going round the list.
function MobService.ExecuteMobAttack(
	self: typeof(MobService),
	mobModel: Model,
	attack,
	windUpOverride: number?,
	strike: number?
)
	local cframe: any = attack.hitboxCFrame
	local strikeVFX = attack.strikeVFX
	local hitVFX = if strikeVFX and #strikeVFX > 0 then strikeVFX[((strike or 1) - 1) % #strikeVFX + 1] else nil
	-- A fan (MobData `fanAngles`): the same hitbox again at each angle,
	-- rotated about the mob, telegraphed and hit together with the main one.
	if attack.fanAngles then
		local root = getRoot(mobModel)
		local resolved = if type(cframe) == "function" then cframe(mobModel) else cframe
		if root and typeof(resolved) == "CFrame" then
			cframe = resolved
			local pivot = CFrame.new(root.Position)
			for _, angle in attack.fanAngles do
				local rotated = pivot * CFrame.Angles(0, math.rad(angle), 0) * pivot:Inverse() * resolved
				local config: any = {
					hitbox = attack.hitbox,
					hitboxName = attack.hitboxName,
					cframe = rotated,
					damage = attack.damage,
					canRagdoll = attack.canRagdoll,
					windUpDuration = windUpOverride or attack.windUpDuration,
					hitFrameDuration = attack.hitFrameDuration,
					rangedTelegraph = attack.rangedTelegraph,
					telegraphEffect = attack.telegraphEffect,
					endBlast = attack.endBlast,
				}
				task.spawn(self.SpawnHitbox, self, mobModel, config)
			end
		end
	end
	self:SpawnHitbox(mobModel, {
		hitbox = attack.hitbox,
		hitboxName = attack.hitboxName,
		cframe = cframe,
		damage = attack.damage,
		canRagdoll = attack.canRagdoll,
		windUpDuration = windUpOverride or attack.windUpDuration,
		hitFrameDuration = attack.hitFrameDuration,
		lungeDistance = attack.lungeDistance,
		soundVolume = attack.soundVolume,
		pushVelocity = attack.pushVelocity,
		onTelegraph = attack.onTelegraph,
		rangedTelegraph = attack.rangedTelegraph,
		telegraphEffect = attack.telegraphEffect,
		endBlast = attack.endBlast,
		hitVFX = hitVFX,
	})
end

--[ Heal zone (support mobs) ]--

-- How far above / below the square's floor a mob's root may be and still
-- be inside it (mob roots sit higher than a player's).
local HEAL_ZONE_ABOVE = 12
local HEAL_ZONE_BELOW = 4

local function mobInZone(cframe: CFrame, size: Vector3, position: Vector3): boolean
	local localPosition = cframe:PointToObjectSpace(position)
	return math.abs(localPosition.X) <= size.X / 2
		and math.abs(localPosition.Z) <= size.Z / 2
		and localPosition.Y <= HEAL_ZONE_ABOVE
		and localPosition.Y >= -HEAL_ZONE_BELOW
end

-- A support mob's heal (MobData kind = "heal"): the square telegraphs
-- and hurts players exactly like a melee hitbox (SpawnHitbox, so the
-- difficulty and corruption scaling come with it), then every living mob
-- inside it heals healFraction of its max health (encounterHealFraction
-- for minibosses and bosses), with a green "+N" and flash for everyone
-- (DamageIndicatorService.ShowHealIndicator), and so
-- does every mob in `covered` (the hurt allies the square was aimed at:
-- a chasing mob can walk out of it during the wind-up). Blocks for
-- wind-up + hit frame; the caller owns the recovery.
function MobService.CastHealZone(self: typeof(MobService), mobModel: Model, attack, cframe: CFrame, covered: { Model }?)
	-- Typed `any` like the mist cleave's: a literal CFrame here trips the
	-- inferred (CFrame | fn) config type.
	local zone: any = {
		hitbox = attack.hitbox,
		cframe = cframe,
		damage = attack.damage,
		canRagdoll = attack.canRagdoll,
		windUpDuration = attack.windUpDuration,
		hitFrameDuration = attack.hitFrameDuration,
		-- Lands on the target, away from the healer: always shown.
		rangedTelegraph = true,
	}
	self:SpawnHitbox(mobModel, zone)
	local caster = mobModel:FindFirstChildOfClass("Humanoid")
	if
		not mobModel.Parent
		or mobModel:GetAttribute("AttackInterrupted") == true
		or not caster
		or caster.Health <= 0
	then
		return
	end

	local mobs = workspace.IgnoreInstances:FindFirstChild("Mobs")
	if not mobs then
		return
	end
	local size: Vector3 = attack.hitbox.size
	local aimedAt: { [Model]: boolean } = {}
	if covered then
		for _, model in covered do
			aimedAt[model] = true
		end
	end
	for _, model in mobs:GetChildren() do
		if not model:IsA("Model") then
			continue
		end
		local humanoid = model:FindFirstChildOfClass("Humanoid")
		local root = getRoot(model)
		if not humanoid or not root or humanoid.Health <= 0 or humanoid.Health >= humanoid.MaxHealth then
			continue
		end
		if not aimedAt[model :: Model] and not mobInZone(cframe, size, root.Position) then
			continue
		end
		local fraction = if isEncounterEnemy(model) then attack.encounterHealFraction else attack.healFraction
		local amount = math.min(math.round(humanoid.MaxHealth * fraction), humanoid.MaxHealth - humanoid.Health)
		if amount <= 0 then
			continue
		end
		humanoid.Health += amount
		DamageIndicatorService:ShowHealIndicator(model :: Model, amount)
	end
end

--[ Hidden Mist Ambush (Runic Executioner) ]--

-- How long the body takes to dissolve into the mist, and to come back out.
-- 0.3 and 0.2 until 2026-12-01: he blinks out on the spot now, like a
-- perfect dodge, and is back in sight as he starts to fall.
local MIST_FADE_OUT_SECONDS = 0.1
local MIST_FADE_IN_SECONDS = 0.1
-- The dust he kicks up as he vanishes and again as he lands, and his
-- landing burst (GameAssets.VFX.ZabuzaMoveset.LandingVFX, authored with its
-- floor MIST_LANDING_LIFT studs under its pivot).
local MIST_DUST_VFX = "GroundDust"
local MIST_DUST_GROUND_SNAP_STUDS = 10
local MIST_LANDING_VFX = "ZabuzaMoveset/LandingVFX"
-- The burst a PERFECT DODGE plays on a player (RelicController, the same
-- GameAssets.VFX.DodgeVFXPart), on him as he vanishes, EXACTLY as a player
-- gets it (see emitVanishBurst; 2.4 times the size, six times the
-- particles and a stud higher until 2026-12-03). (Only the dust played at
-- first, which did not read as the dodge at all.)
local MIST_VANISH_VFX = "DodgeVFXPart"
-- His sounds: three together as he vanishes, one as he lands. (The jump was
-- 117648889501183, then the perfect dodge's own; the landing 76727846056681
-- with 74054153559436.) Each is in MobController MOB_WORLD_SOUND_IDS.
local MIST_JUMP_SOUND_IDS = { 137594339683318, 100130858076942, 74818885604525 }
local MIST_LANDING_SOUND_IDS = { 74149238738530 }
local MIST_VANISH_DEFAULT_EMIT = 25
-- SIZED TO THE MOB, AND HELD LONGER (2026-12-03). The dodge burst is made
-- for a player: 2-stud particles that live a twentieth of a second. On the
-- Executioner at 2.4 times that it showed; on the Nine Tailed Beast, 1.65
-- times his size, it was inside the body and gone in three frames, so
-- nobody saw it. Two fixes were tried and both made it far too big (the
-- user's call): growing it with the mob, and letting its particles live
-- five times as long. The second was the worse: these particles FLY, so
-- five times the life was five times the spread, whatever the size said.
-- It is exactly the Executioner's burst on every mob again (2.4 times a
-- player's, its own lifetime), only raised with a taller mob.
local MIST_LANDING_LIFT = 2.5

-- The burst a vanishing mob leaves where it stood (see MIST_VANISH_*).
-- EXACTLY THE PLAYER'S PERFECT-DODGE BURST (2026-12-03, the user's call:
-- "100% identical"; it was played 2.4 times the size with six times the
-- particles before). This is RelicController._playPerfectDodgeBurst line
-- for line, run here because that one is told a PLAYER and a mob is not
-- one: the prefab at its own size on the root, every emitter switched on
-- and burst by its own EmitCount (25 without one), switched off after
-- the same quarter second, gone after the same three. Keep the two the
-- same.
local PERFECT_DODGE_ACTIVE_SECONDS = 0.25
local PERFECT_DODGE_LIFETIME = 3
local function emitVanishBurst(_mobModel: Model, root: BasePart)
	local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
	local vfxFolder = gameAssets and gameAssets:FindFirstChild("VFX")
	local template = vfxFolder and vfxFolder:FindFirstChild(MIST_VANISH_VFX)
	if not template or not template:IsA("BasePart") then
		return
	end
	local clone = template:Clone()
	clone.Anchored = true
	clone.CanCollide = false
	clone.CanQuery = false
	clone.CanTouch = false
	clone.CFrame = root.CFrame
	local ignoreInstances = workspace:FindFirstChild("IgnoreInstances")
	clone.Parent = (ignoreInstances and ignoreInstances:FindFirstChild("ArcaneSpells")) or workspace
	local emitters: { ParticleEmitter } = {}
	for _, descendant in clone:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			descendant.Enabled = true
			local count = descendant:GetAttribute("EmitCount")
			descendant:Emit(if typeof(count) == "number" then count else MIST_VANISH_DEFAULT_EMIT)
			table.insert(emitters, descendant)
		end
	end
	GameClock.Delay(PERFECT_DODGE_ACTIVE_SECONDS, function()
		for _, emitter in emitters do
			if emitter.Parent then
				emitter.Enabled = false
			end
		end
	end)
	GameClock.Debris(clone, PERFECT_DODGE_LIFETIME)
end

-- The Runic Executioner's signature (MobData uniqueAttacks): a short cue,
-- he blinks out on the spot and turns untargetable, a circle opens under
-- the target and follows them, and he drops out of the sky onto it.
-- Blocks for the whole move; MobBase applies the recovery after.
--
-- config:
--   cueDuration       seconds of wind-up before he vanishes
--   vanishDuration    seconds vanished before the circle appears
--   vanishAnimation   the roll he starts as he vanishes (Animation?)
--   hitbox            the drop's data hitbox (centred where he lands)
--   damage, windUpDuration, hitFrameDuration   the drop (SpawnHitbox)
--   lockSeconds       how long before the hit the circle stops following
--   fallSeconds       how long his fall takes, ending on the hit (default
--                     lockSeconds)
--   fallHeight        studs above the circle he falls from
--   animation         the swing played as he falls (Animation?); every
--                     other track stops first, and MobBase settles him into
--                     idle once the move is done
--
-- Untargetable through InvulnerabilityService (the Invulnerable attribute
-- every damage path refuses), with the CUTSCENE reason so no white
-- invulnerable outline gives his position away. Unseen through the same
-- Combat.MobFade cue a despawn uses, run on every client. Unhittable too:
-- every part of him stops answering spatial queries and touches while he
-- is gone, so swings find nothing (no hit marker, no impact), not just a
-- hit that deals 0. A COLLIDABLE part answers raycasts whatever its
-- CanQuery says, so the Phased attribute tells the projectile sweep
-- (ProjectileCastService) to fly through him as well.
function MobService.RunMistAmbush(self: typeof(MobService), mobModel: Model, target: Model, config)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	-- Always ambushes a PLAYER (2026-11-07): the miniboss may be chasing a
	-- Shadow Clone, so a clone target hands over to its owner, else to the
	-- nearest living player.
	if not Players:GetPlayerFromCharacter(target) then
		local clones = Blitz.OptionalService("ShadowCloneService")
		local owner = clones and clones:OwnerOf(target)
		local ownerCharacter = owner and owner.Character
		local ownerHumanoid = ownerCharacter and ownerCharacter:FindFirstChildOfClass("Humanoid")
		if ownerCharacter and ownerHumanoid and ownerHumanoid.Health > 0 then
			target = ownerCharacter
		elseif root then
			local nearest, nearestDistance = nil, math.huge
			for _, player in Players:GetPlayers() do
				local character = player.Character
				local playerHumanoid = character and character:FindFirstChildOfClass("Humanoid")
				local playerRoot = character and getRoot(character)
				if character and playerHumanoid and playerHumanoid.Health > 0 and playerRoot then
					local distance = (playerRoot.Position - root.Position).Magnitude
					if distance < nearestDistance then
						nearest, nearestDistance = character, distance
					end
				end
			end
			if nearest then
				target = nearest
			end
		end
	end
	local targetRoot = getRoot(target)
	if not root or not humanoid or not targetRoot then
		return
	end
	local function cancelled(): boolean
		return not mobModel.Parent
			or humanoid.Health <= 0
			or mobModel:GetAttribute("AttackInterrupted") == true
			or mobModel:GetAttribute(Attributes.Jailed) == true
	end

	-- Kept so he reappears at the same height over the floor he left.
	local startGround = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	local rootHeight = root.Position.Y - startGround.Y

	-- `move` (2026-12-16, the Beast's own animation): the wind-up and the
	-- vanish, paced to the cue.
	self:PlayMobMove(mobModel, config.move)
	GameClock.Wait(config.cueDuration)
	if cancelled() then
		return
	end

	-- VANISH, ON THE SPOT (2026-12-01; a slow dissolve into mist before):
	-- the dodge roll starts, dust kicks up off the floor under him and he
	-- is gone, the way a perfect dodge blinks out. Untargetable on the
	-- server from here.
	local animator = humanoid:FindFirstChildOfClass("Animator")
	if animator and config.vanishAnimation then
		animator:LoadAnimation(config.vanishAnimation):Play(0.05)
	end
	emitVFXPart(MIST_DUST_VFX, root.CFrame, nil, { GroundSnapDistance = MIST_DUST_GROUND_SNAP_STUDS })
	emitVanishBurst(mobModel, root)
	for _, soundId in MIST_JUMP_SOUND_IDS do
		playSoundAt(soundId, root.Position, nil, true)
	end
	local InvulnerabilityService = require(ServerScriptService.Services.InvulnerabilityService) :: any
	local window = InvulnerabilityService:OpenWindow(mobModel, "Cutscene")
	Combat.MobFade.FireAll({ Mob = mobModel, Phase = "Out", Duration = MIST_FADE_OUT_SECONDS })
	-- Each part's own CanQuery / CanTouch, put back exactly on reveal.
	mobModel:SetAttribute(Attributes.Phased, true)
	local hiddenParts: { [BasePart]: { canQuery: boolean, canTouch: boolean } } = {}
	for _, part in mobModel:GetDescendants() do
		if part:IsA("BasePart") then
			hiddenParts[part] = { canQuery = part.CanQuery, canTouch = part.CanTouch }
			part.CanQuery = false
			part.CanTouch = false
		end
	end
	local revealed = false
	local function reveal()
		if revealed then
			return
		end
		revealed = true
		for part, saved in hiddenParts do
			part.CanQuery = saved.canQuery
			part.CanTouch = saved.canTouch
		end
		table.clear(hiddenParts)
		mobModel:SetAttribute(Attributes.Phased, nil)
		Combat.MobFade.FireAll({ Mob = mobModel, Phase = "In", Duration = MIST_FADE_IN_SECONDS })
		InvulnerabilityService:CloseWindow(window)
	end

	GameClock.Wait(config.vanishDuration)
	if cancelled() then
		reveal()
		return
	end

	-- THE DROP (2026-12-01; he reappeared beside the target and cleaved a
	-- square round himself before). A circle opens on the floor UNDER the
	-- target and follows them while it fills (SpawnHitbox `follow`). It
	-- locks `lockSeconds` before the hit, and at that moment he comes back
	-- into sight `fallHeight` studs above its centre and falls onto it,
	-- gathering speed, landing as the hit frame starts.
	local liveTargetRoot = getRoot(target)
	local dropGround = (liveTargetRoot and floorUnder(liveTargetRoot.Position)) or startGround
	local wasAnchored = root.Anchored
	local falling = false
	local drop: any = {
		hitbox = config.hitbox,
		cframe = CFrame.new(dropGround),
		damage = config.damage,
		canRagdoll = false,
		windUpDuration = config.windUpDuration,
		hitFrameDuration = config.hitFrameDuration,
		-- It lands on the player, away from where he stood: always shown.
		rangedTelegraph = true,
		follow = target,
		followLockSeconds = config.lockSeconds,
		onLock = function(lockCFrame: CFrame)
			if cancelled() then
				return
			end
			falling = true
			-- The circle is locked; he only shows for the fall at its end.
			local fallSeconds = math.clamp(config.fallSeconds or config.lockSeconds, 0.05, config.lockSeconds)
			if config.lockSeconds > fallSeconds then
				GameClock.Wait(config.lockSeconds - fallSeconds)
				if cancelled() then
					falling = false
					reveal()
					return
				end
			end
			local facing = root.CFrame.Rotation
			local landing = lockCFrame.Position + Vector3.new(0, rootHeight, 0)
			local above = landing + Vector3.new(0, config.fallHeight, 0)
			root.Anchored = true
			mobModel:PivotTo(CFrame.new(above) * facing)
			reveal()
			-- Nothing else plays as he comes down (no roll carried over).
			-- `fallMove`: the reappear and the landing, paced to the fall.
			if config.fallMove then
				self:PlayMobMove(mobModel, config.fallMove)
			elseif animator then
				for _, track in animator:GetPlayingAnimationTracks() do
					track:Stop(0)
				end
				if config.animation then
					animator:LoadAnimation(config.animation):Play()
				end
			end
			-- THE FALL IS DRAWN BY EACH CLIENT (Combat.MobLeap with Fall;
			-- 2026-12-02). Stepped here it reached clients as a string of
			-- position updates and could stutter, as the Nine Tailed Beast's
			-- leap did. He is held anchored at the top and written once, at
			-- the landing.
			Combat.MobLeap.FireAll({
				Mob = mobModel,
				From = above,
				To = landing,
				StartTime = GameClock.Now(),
				Duration = fallSeconds,
				Height = 0,
				Fall = true,
			})
			GameClock.Wait(fallSeconds)
			falling = false
			if not mobModel.Parent then
				return
			end
			mobModel:PivotTo(CFrame.new(landing) * facing)
			root.Anchored = wasAnchored
			emitVFXPart(MIST_LANDING_VFX, CFrame.new(lockCFrame.Position + Vector3.new(0, MIST_LANDING_LIFT, 0)))
			emitVFXPart(MIST_DUST_VFX, CFrame.new(landing), nil, { GroundSnapDistance = MIST_DUST_GROUND_SNAP_STUDS })
			for _, soundId in MIST_LANDING_SOUND_IDS do
				playSoundAt(soundId, landing)
			end
		end,
	}
	self:SpawnHitbox(mobModel, drop)
	-- Cut short before the lock (a phase change, a Jail): back where he
	-- vanished. Mid-fall the drop's own loop finishes the landing.
	if not falling then
		reveal()
		if mobModel.Parent and root.Anchored ~= wasAnchored then
			root.Anchored = wasAnchored
		end
	end
end

--[ Tidal Requiem ]--

local TIDAL_LEAP_FADE_SECONDS = 0.25
-- A lane's dragon flies between these many times the usual speed.
local TIDAL_SPEED_SCALE_MIN = 0.8
local TIDAL_SPEED_SCALE_MAX = 1.5
local TIDAL_ROOM_ATTRIBUTE = "RoomId"
-- True on the mob while its Tidal Requiem's waves run (2026-12-08): the
-- clients keep his water aura looping until it clears (MobController
-- flyStripDragon). Written only here.
local TIDAL_ACTIVE_ATTRIBUTE = "TidalRequiemActive"

-- Waits `seconds`, or until `cancelled()` says so. true when the whole wait
-- ran. For the long holds of a boss move, so that his death (which stamps
-- AttackInterrupted) ends the move there and then, not when the hold is up.
local function waitUnless(seconds: number, cancelled: () -> boolean): boolean
	local endAt = GameClock.Now() + seconds
	while GameClock.Now() < endAt do
		if cancelled() then
			return false
		end
		RunService.Heartbeat:Wait()
	end
	return not cancelled()
end

-- The arena the mob fights in: its room model's bounding box, flattened
-- (centre CFrame on the floor, X / Z extent). nil when the room is unknown.
local function arenaOf(mobModel: Model): (CFrame?, Vector2?)
	local roomId = mobModel:GetAttribute(TIDAL_ROOM_ATTRIBUTE)
	local dungeonService = Blitz.OptionalService("DungeonService")
	local dungeon = dungeonService and dungeonService:GetActiveDungeon()
	local room = dungeon and type(roomId) == "number" and dungeon.roomsById[roomId]
	local model = room and room.model
	if not model then
		return nil, nil
	end
	local boxCFrame, boxSize = model:GetBoundingBox()
	local ground = snapToGround(boxCFrame.Position) or (boxCFrame.Position - Vector3.new(0, boxSize.Y / 2, 0))
	local flat = CFrame.new(ground) * CFrame.fromEulerAnglesYXZ(0, select(2, boxCFrame:ToEulerAnglesYXZ()), 0)
	return flat, Vector2.new(boxSize.X, boxSize.Z)
end

-- Where the Nine Tailed Beast stands for his Spirit Orb (2026-12-15): on
-- the floor SPIRIT_ORB_GATE_INSET_STUDS in from his room's ExitGate,
-- towards `centre`. The centre itself when the room has no gate.
-- 26 (2026-12-16, the user's call: closer to the centre; 16 before): in
-- the 100-stud boss arenas the gate is 45 studs out, so he stands about
-- 19 studs from the centre and his orb (SPIRIT_ORB_FORWARD_STUDS in
-- front) about 11. Never past SPIRIT_ORB_GATE_INSET_MAX_SHARE of the way.
local SPIRIT_ORB_GATE_INSET_STUDS = 26
local SPIRIT_ORB_GATE_INSET_MAX_SHARE = 0.7
local function spiritOrbStandOf(mobModel: Model, centre: Vector3): Vector3
	local roomId = mobModel:GetAttribute(TIDAL_ROOM_ATTRIBUTE)
	local dungeonService = Blitz.OptionalService("DungeonService")
	local dungeon = dungeonService and dungeonService:GetActiveDungeon()
	local room = dungeon and type(roomId) == "number" and dungeon.roomsById[roomId]
	local gate = room and room.model and room.model:FindFirstChild("ExitGate")
	if not gate or not gate:IsA("PVInstance") then
		return centre
	end
	local inward = (centre - gate:GetPivot().Position) * Vector3.new(1, 0, 1)
	local distance = inward.Magnitude
	if distance < 1 then
		return centre
	end
	local inset = math.min(SPIRIT_ORB_GATE_INSET_STUDS, distance * SPIRIT_ORB_GATE_INSET_MAX_SHARE)
	local spot = centre - inward.Unit * (distance - inset)
	return floorUnder(spot + Vector3.new(0, 6, 0)) or spot
end

-- The miniboss's arena-wide move (MobData uniqueAttacks, Hard and up).
-- He fades, reappears at the arena's centre, and the floor is
-- cut into parallel lanes `laneWidth` wide along the arena's X. Wave 1
-- hits the odd lanes, wave 2 the even, wave 3 the odd again: each wave's
-- strips flash `firstWindUp` (the first) or `waveGap` (the rest) before
-- they hit. The next wave's flash starts only once the one before has hit
-- and cleared, plus `wavePause` (2026-11-08; back-to-back before, which
-- read as too fast). Blocks for the whole move.
--
-- HE CAN BE HIT THROUGHOUT (2026-12-04, the user's call: a miniboss or a
-- boss is never invulnerable in a fight; he was untargetable for the
-- whole move before). If that kills him the move ends there: no further
-- wave starts, the lanes already warned never hit (SpawnHitbox's
-- interrupt gate) and every client fades their strips and dragons
-- (MobController, on AttackInterrupted).
--
-- config: laneWidth, arenaInset, waves, firstWindUp, waveGap, wavePause?,
-- hitFrameDuration, damage, animation?, speedScale?
export type TidalRequiemConfig = {
	laneWidth: number,
	arenaInset: number,
	waves: number,
	firstWindUp: number,
	waveGap: number,
	wavePause: number?,
	hitFrameDuration: number,
	damage: number,
	animation: Animation?,
	-- His own (2026-12-16): the channel's start as he lands mid-arena, its
	-- loop through the waves and its end. In place of `animation`.
	startAnimation: Animation?,
	loopAnimation: Animation?,
	endAnimation: Animation?,
	-- Every lane's dragon this many times faster (Nightmare).
	speedScale: number?,
}

function MobService.RunTidalRequiem(self: typeof(MobService), mobModel: Model, config: TidalRequiemConfig)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	if not root or not humanoid then
		return
	end
	local arenaCFrame, arenaSize = arenaOf(mobModel)
	if not arenaCFrame or not arenaSize then
		return
	end
	local function cancelled(): boolean
		return not mobModel.Parent
			or humanoid.Health <= 0
			or mobModel:GetAttribute("AttackInterrupted") == true
			or mobModel:GetAttribute(Attributes.Jailed) == true
	end

	-- Leap to the centre: fade out, move, fade in.
	local startGround = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	local rootHeight = root.Position.Y - startGround.Y
	Combat.MobFade.FireAll({ Mob = mobModel, Phase = "Out", Duration = TIDAL_LEAP_FADE_SECONDS })
	if not waitUnless(TIDAL_LEAP_FADE_SECONDS, cancelled) then
		Combat.MobFade.FireAll({ Mob = mobModel, Phase = "In", Duration = TIDAL_LEAP_FADE_SECONDS })
		return
	end
	mobModel:PivotTo(arenaCFrame + Vector3.new(0, rootHeight, 0))
	Combat.MobFade.FireAll({ Mob = mobModel, Phase = "In", Duration = TIDAL_LEAP_FADE_SECONDS })
	local animator = humanoid:FindFirstChildOfClass("Animator")
	if config.startAnimation then
		local startTrack = self:PlayMobMove(mobModel, { animation = config.startAnimation })
		local loopAnimation = config.loopAnimation
		if startTrack and loopAnimation then
			-- (Its Length is 0 until the asset has loaded: MobBase preloads it.)
			local startSeconds = if startTrack.Length > 0 then startTrack.Length else 1
			-- The channel LOOPS until the waves are done (2026-12-22, the
			-- user's call: played once, it ran out and left him unposed).
			GameClock.Delay(math.max(startSeconds - MOVE_FADE_SECONDS, 0.05), function()
				if startTrack.IsPlaying and not cancelled() then
					self:PlayMobMove(mobModel, { animation = loopAnimation, looped = true })
				end
			end)
		end
	elseif animator and config.animation then
		animator:LoadAnimation(config.animation):Play()
	end

	-- The lanes: centred across the arena's X, each running its full Z.
	local width = math.max(arenaSize.X - config.arenaInset * 2, config.laneWidth)
	local depth = math.max(arenaSize.Y - config.arenaInset * 2, config.laneWidth)
	local laneCount = math.max(math.floor(width / config.laneWidth), 2)
	local firstOffset = -(laneCount - 1) * config.laneWidth / 2
	local function laneCFrame(index: number): CFrame
		return arenaCFrame * CFrame.new(firstOffset + (index - 1) * config.laneWidth, 0, 0)
	end
	local laneSpec = { shape = "box", size = Vector3.new(config.laneWidth, 0, depth) }
	-- Each lane's fill sweeps end to end across the arena (2026-11-08): he
	-- stands mid-lane, so from him it would grow out of the centre. Waves
	-- alternate the end they start from.
	local function laneSweepFrom(index: number, wave: number): Vector3
		local edge = (depth / 2 + 1) * (if wave % 2 == 1 then -1 else 1)
		return (laneCFrame(index) * CFrame.new(0, 0, edge)).Position
	end

	mobModel:SetAttribute(TIDAL_ACTIVE_ATTRIBUTE, true)
	for wave = 1, config.waves do
		if cancelled() then
			break
		end
		local windUp = if wave == 1 then config.firstWindUp else config.waveGap
		-- EVERY LANE'S DRAGON AT A SPEED OF ITS OWN (2026-12-02): rolled per
		-- lane, per wave, so they cross in a ragged line and not as a wall.
		local slowest = TIDAL_SPEED_SCALE_MAX * (config.speedScale or 1)
		-- Odd lanes on odd waves, even lanes on even waves.
		for lane = 1, laneCount do
			if lane % 2 == wave % 2 then
				local speedScale = (
					TIDAL_SPEED_SCALE_MIN + math.random() * (TIDAL_SPEED_SCALE_MAX - TIDAL_SPEED_SCALE_MIN)
				) * (config.speedScale or 1)
				slowest = math.min(slowest, speedScale)
				task.spawn(function()
					local strike: any = {
						hitbox = laneSpec,
						cframe = laneCFrame(lane),
						damage = config.damage,
						canRagdoll = false,
						windUpDuration = windUp,
						hitFrameDuration = config.hitFrameDuration,
						rangedTelegraph = true,
						sweepFrom = laneSweepFrom(lane, wave),
						-- His red Water Dragon down each lane (2026-12-01).
						telegraphEffect = WATER_DRAGON_EFFECT,
						travelSpeedScale = speedScale,
					}
					self:SpawnHitbox(mobModel, strike)
				end)
			end
		end
		-- This wave hits and clears; a breather, then the next one's flash.
		-- (Each lane's hit lasts its dragon's run down it: SpawnHitbox. The
		-- wave is over when its slowest dragon is across.)
		if not waitUnless(windUp + depth / (waterDragonSpeed() * slowest), cancelled) then
			break
		end
		if wave < config.waves and not waitUnless(config.wavePause or 0, cancelled) then
			break
		end
	end
	if mobModel.Parent then
		mobModel:SetAttribute(TIDAL_ACTIVE_ATTRIBUTE, nil)
		-- His idle under the sword-out, so its end fades into him standing
		-- (2026-12-22: it ended into his bind pose).
		local data = (MobData :: any)[mobModel.Name]
		local idleTrack = data and data.idle and self:LoadMobTrack(mobModel, data.idle)
		if idleTrack and not idleTrack.IsPlaying then
			idleTrack:Play(MOVE_FADE_SECONDS)
		end
		if config.endAnimation and humanoid.Health > 0 then
			-- Fades the looping channel out as it starts (StopMobMoves).
			self:PlayMobMove(mobModel, { animation = config.endAnimation })
		elseif config.loopAnimation then
			local loopTrack = self:LoadMobTrack(mobModel, config.loopAnimation)
			if loopTrack and loopTrack.IsPlaying then
				loopTrack:Stop(MOVE_END_FADE_SECONDS)
			end
		end
	end
end

--[ Nine Tailed Beast ]--

-- The final boss's moves (MobData uniqueAttacks, 2026-12-02). Each blocks
-- for the whole move; MobBase applies the recovery after. Each plays his
-- own animation (config `move`, PlayMobMove) since 2026-12-16.

type AlivePlayer = { player: Player, character: Model, root: BasePart, humanoid: Humanoid }

-- Every player who can be hit right now.
local function alivePlayers(): { AlivePlayer }
	local alive = {}
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		local root = character and getRoot(character)
		if
			character
			and humanoid
			and root
			and humanoid.Health > 0
			and character:GetAttribute(Attributes.Death) ~= true
		then
			table.insert(alive, { player = player, character = character, root = root, humanoid = humanoid })
		end
	end
	return alive
end

-- A leaping mob stops this far short of a wall.
local POUNCE_WALL_MARGIN_STUDS = 4
-- The Tail Barrage's blast (GameAssets.VFX.Ninetails.BarrageBlast,
-- 2026-12-03; on the Orb Volley for an hour, wrongly): one on each circle
-- as it goes off. The burst is authored about 28 studs across, so it is
-- sized by the circle's radius (0.65 at the 6.5 studs of today; 0.5 at
-- first), and sits this far over the floor. Red, as his claws are, with a
-- little ground dust under it and its own sound at a pitch of its own
-- each time.
local BARRAGE_BLAST_VFX = "Ninetails/BarrageBlast"
local BARRAGE_BLAST_SCALE_PER_RADIUS_STUD = 0.75 / 6.5 -- 0.65, then 15% more
local BARRAGE_BLAST_LIFT_STUDS = 1
local BARRAGE_BLAST_COLOR = Color3.fromRGB(255, 45, 40)
local BARRAGE_DUST_VFX = "GroundDust"
local BARRAGE_DUST_SCALE = 1.2
local BARRAGE_SOUND_ID = 86580255667832
-- A landing burst (config.landingVFX) is authored with the floor this far
-- under its pivot, at scale 1.
local POUNCE_LANDING_LIFT_STUDS = 2.25

-- POUNCE STOMP: the wolf's pounce (MobSimService._runPounce) for a server
-- mob. A circle opens where `target` stands as the move starts (at most
-- `maxDistance` away, short of a wall) and fills over the wind-up; he
-- crouches, then leaps onto its centre over the last `airSeconds` on a
-- quadratic Bezier `height` studs high, and everyone in the circle as he
-- lands is hit.
--
-- config: radius, maxDistance, airSeconds, height, damage, windUpDuration,
-- hitFrameDuration, mistSounds?, landingVFX?, landingVFXScale?, landingVFXLift? (how far
-- under its pivot the burst was authored with its floor; 2.25 if not given),
-- crater? ({ radius }: a crater where he lands)
function MobService.RunPounce(self: typeof(MobService), mobModel: Model, target: Model, config: any)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	local targetRoot = getRoot(target)
	if not root or not humanoid or not targetRoot then
		return
	end
	local function cancelled(): boolean
		return not mobModel.Parent
			or humanoid.Health <= 0
			or mobModel:GetAttribute("AttackInterrupted") == true
			or mobModel:GetAttribute(Attributes.Jailed) == true
	end

	local startGround = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	local rootHeight = root.Position.Y - startGround.Y
	local toTarget = (targetRoot.Position - root.Position) * Vector3.new(1, 0, 1)
	local direction = if toTarget.Magnitude > 0.05 then toTarget.Unit else root.CFrame.LookVector
	local distance = math.min(toTarget.Magnitude, config.maxDistance)
	local wallParams = RaycastParams.new()
	wallParams.FilterType = Enum.RaycastFilterType.Include
	wallParams.FilterDescendantsInstances = { workspace.IgnoreInstances.Map }
	local wall = workspace:Raycast(root.Position, direction * distance, wallParams)
	if wall then
		distance = math.max((wall.Position - root.Position).Magnitude - POUNCE_WALL_MARGIN_STUDS, 0)
	end
	-- `bladeForward` (2026-12-22, the Executioner): his blade comes down that
	-- far ahead of him, so he lands that much short of `distance` and the
	-- hit (its circle, the crater, the smash) is IMPACT, where the blade is.
	local bladeForward: number = config.bladeForward or 0
	local impactDistance = distance
	distance = math.max(distance - bladeForward, 0)
	local landing = floorUnder(startGround + direction * distance + Vector3.new(0, 4, 0)) or startGround
	local impact = if bladeForward > 0
		then (floorUnder(startGround + direction * impactDistance + Vector3.new(0, 4, 0)) or landing)
		else landing

	-- `move` (2026-12-16): his crouch, leap and landing, paced to the wind-up.
	self:PlayMobMove(mobModel, config.move)
	local windUp: number = config.windUpDuration
	local airSeconds = math.clamp(config.airSeconds, 0.1, windUp)
	task.spawn(function()
		GameClock.Wait(windUp - airSeconds)
		if cancelled() then
			return
		end
		local from = root.Position
		local to = landing + Vector3.new(0, rootHeight, 0)
		local level = Vector3.new(to.X, from.Y, to.Z)
		local facing = if (level - from).Magnitude > 0.05
			then CFrame.lookAt(from, level).Rotation
			else root.CFrame.Rotation
		-- DRAWN BY EACH CLIENT (Combat.MobLeap, MobController), not stepped
		-- here: the server stepping it reached clients as a string of
		-- position updates and stuttered. He is held anchored where he left,
		-- turned to face the landing, and written ONCE at the landing when
		-- the leap is over.
		local wasAnchored = root.Anchored
		root.Anchored = true
		mobModel:PivotTo(CFrame.new(from) * facing)
		-- `mistSounds`: the three sounds the Mist Ambush leaves on, as he
		-- leaves the ground.
		if config.mistSounds then
			for _, soundId in MIST_JUMP_SOUND_IDS do
				playSoundAt(soundId, from, nil, true)
			end
		end
		Combat.MobLeap.FireAll({
			Mob = mobModel,
			From = from,
			To = to,
			StartTime = GameClock.Now(),
			Duration = airSeconds,
			-- `heightAt` (2026-12-23, the user's call: a hop onto a player
			-- beside him rose as high as one across the room): `height` is
			-- for a leap that long, and the arc scales with the leap's
			-- length, kept within `minHeight` to `maxHeight`.
			Height = if config.heightAt
				then math.clamp(
					config.height * (level - from).Magnitude / config.heightAt,
					config.minHeight or 0,
					config.maxHeight or math.huge
				)
				else config.height,
		})
		-- `slashVFX` (2026-12-22, his Pounce Stomp): his cleave coming down,
		-- `lead` seconds before he lands (MobData hitVFX's name, forward,
		-- scale and turn). Laid where the leap puts him, `to` and `facing`:
		-- the server's root is still back where he left (the leap is drawn
		-- by the clients), so his root put it there (2026-12-22).
		local slash = config.slashVFX
		local lead: number = if slash then math.clamp(slash.lead or 0, 0, airSeconds) else 0
		GameClock.Wait(airSeconds - lead)
		if slash and not cancelled() then
			local slashHue = attackHue(mobModel, slash.hue)
			emitVFXPart(
				slash.name,
				CFrame.new(to) * facing * CFrame.new(0, 0, -(slash.forward or 0)) * (slash.turn or CFrame.identity),
				nil,
				{
					Scale = slash.scale or 1,
					MaxParticleSize = HIT_VFX_MAX_PARTICLE_STUDS,
					Prepare = if slashHue then hueShift(slashHue) else nil,
				}
			)
		end
		GameClock.Wait(lead)
		if mobModel.Parent then
			mobModel:PivotTo(CFrame.new(to) * facing)
			root.Anchored = wasAnchored
		end
	end)

	local stomp: any = {
		hitbox = { shape = "circle", size = Vector3.new(config.radius * 2, 0, config.radius * 2) },
		cframe = CFrame.new(impact),
		damage = config.damage,
		canRagdoll = false,
		-- Its own push (config.pushVelocity), else the mob's plain one.
		pushVelocity = config.pushVelocity,
		windUpDuration = windUp,
		hitFrameDuration = config.hitFrameDuration,
		-- It lands on the player, away from where he stood: always shown.
		rangedTelegraph = true,
		sweepFrom = impact,
		-- The dust where he comes down (the wolf's, sized to his circle).
		onHitStart = function()
			-- ... and the Mist Ambush's landing sound as he comes down.
			if config.mistSounds and not cancelled() then
				for _, soundId in MIST_LANDING_SOUND_IDS do
					playSoundAt(soundId, impact, nil, nil, config.landingSoundVolume)
				end
			end
			if config.landingVFX and not cancelled() then
				local scale: number = config.landingVFXScale or 1
				local lift: number = (config.landingVFXLift or POUNCE_LANDING_LIFT_STUDS) * scale
				emitVFXPart(
					config.landingVFX,
					CFrame.new(impact + Vector3.new(0, lift, 0)),
					nil,
					{ Scale = scale, MaxParticleSize = HIT_VFX_MAX_PARTICLE_STUDS }
				)
			end
			-- `crater` (2026-12-22): a crater where the blade comes down.
			if config.crater and not cancelled() then
				groundImpact(GROUND_CRATER_EFFECT, impact, config.crater.radius or MOVE_EFFECT_DEFAULT_RADIUS)
			end
			-- `shake` (2026-12-23): every player's camera as he lands.
			if config.shake and not cancelled() then
				shakeEveryone(config.shake)
			end
		end,
	}
	self:SpawnHitbox(mobModel, stomp)
end

-- TAIL BARRAGE: his tails come up under the players. `count` circles, one
-- every `interval` seconds, each under a living player (taken in turn, so a
-- party shares them out and a lone player gets them all) where they stand
-- at that moment, each with its own wind-up. The answer is to keep moving.
--
-- config: count, interval, radius, damage, windUpDuration, hitFrameDuration
function MobService.RunTailBarrage(self: typeof(MobService), mobModel: Model, config: any)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		return
	end
	-- `move` (2026-12-16): his tail stabs, paced to the circles.
	self:PlayMobMove(mobModel, config.move)
	local function cancelled(): boolean
		return not mobModel.Parent
			or humanoid.Health <= 0
			or mobModel:GetAttribute("AttackInterrupted") == true
			or mobModel:GetAttribute(Attributes.Jailed) == true
	end
	for index = 1, config.count do
		if cancelled() then
			return
		end
		local victims = alivePlayers()
		if #victims == 0 then
			return
		end
		local victim = victims[(index - 1) % #victims + 1]
		local ground = floorUnder(victim.root.Position)
		if ground then
			local eruption: any = {
				hitbox = { shape = "circle", size = Vector3.new(config.radius * 2, 0, config.radius * 2) },
				cframe = CFrame.new(ground),
				damage = config.damage,
				canRagdoll = false,
				windUpDuration = config.windUpDuration,
				hitFrameDuration = config.hitFrameDuration,
				rangedTelegraph = true,
				sweepFrom = ground,
				onHitStart = function()
					emitVFXPart(
						BARRAGE_BLAST_VFX,
						CFrame.new(ground + Vector3.new(0, BARRAGE_BLAST_LIFT_STUDS, 0)),
						nil,
						{
							Scale = config.radius * BARRAGE_BLAST_SCALE_PER_RADIUS_STUD,
							MaxParticleSize = HIT_VFX_MAX_PARTICLE_STUDS,
							-- `blastColor`: the Runic Puppeteer's Tangle Snare.
							Color = config.blastColor or BARRAGE_BLAST_COLOR,
						}
					)
					emitVFXPart(BARRAGE_DUST_VFX, CFrame.new(ground + Vector3.new(0, 1, 0)), nil, {
						GroundSnapDistance = HIT_DUST_GROUND_SNAP_STUDS,
						Scale = BARRAGE_DUST_SCALE,
					})
					playSoundAt(
						BARRAGE_SOUND_ID,
						ground,
						HIT_SOUND_PITCH_MIN + math.random() * (HIT_SOUND_PITCH_MAX - HIT_SOUND_PITCH_MIN)
					)
				end,
			}
			task.spawn(self.SpawnHitbox, self, mobModel, eruption)
		end
		GameClock.Wait(config.interval)
	end
	-- The last one lands before he moves on.
	GameClock.Wait(config.windUpDuration + config.hitFrameDuration)
end

-- CLOSING RINGS (Hard and up, 2026-12-03): `rings` bands about where he
-- stands, the first a disc under him and each next one the band outside
-- the last, hitting one after another every `interval` seconds. Standing
-- still is a hit and so is running straight out (the next band is where
-- that leads): the way through is to step across each line just after its
-- band has gone off. He does not move. Each band is a ring hitbox
-- (mobHitbox: a circle with a hole, size.Y).
--
-- config: rings, bandWidth, interval, damage, windUpDuration,
-- hitFrameDuration
local CLOSING_RINGS_SOUND_IDS = { 140726534248280, 116960797667774 }

function MobService.RunClosingRings(self: typeof(MobService), mobModel: Model, config: any)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	if not root or not humanoid then
		return
	end
	local function cancelled(): boolean
		return not mobModel.Parent
			or humanoid.Health <= 0
			or mobModel:GetAttribute("AttackInterrupted") == true
			or mobModel:GetAttribute(Attributes.Jailed) == true
	end
	local ground = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	-- `move` (2026-12-16): his slam, paced to the first two bands.
	self:PlayMobMove(mobModel, config.move)
	local width: number = config.bandWidth
	for index = 1, config.rings do
		if cancelled() then
			return
		end
		local ring: any = {
			hitbox = {
				shape = "circle",
				size = Vector3.new(index * width * 2, (index - 1) * width * 2, index * width * 2),
			},
			cframe = CFrame.new(ground),
			damage = config.damage,
			canRagdoll = false,
			windUpDuration = config.windUpDuration,
			hitFrameDuration = config.hitFrameDuration,
			-- The outer bands land far from him: always shown.
			rangedTelegraph = true,
			sweepFrom = ground,
			-- Its two sounds, together and at one pitch, as each band goes off.
			onHitStart = function()
				local pitch = MOB_SOUND_PITCH_MIN + math.random() * (MOB_SOUND_PITCH_MAX - MOB_SOUND_PITCH_MIN)
				for _, soundId in CLOSING_RINGS_SOUND_IDS do
					playSoundAt(soundId, ground, pitch)
				end
			end,
		}
		task.spawn(self.SpawnHitbox, self, mobModel, ring)
		GameClock.Wait(config.interval)
	end
	-- The last one lands before he moves on.
	GameClock.Wait(config.windUpDuration + config.hitFrameDuration)
end

local SPIRIT_ORB_FADE_SECONDS = 0.25
-- How long the orb takes to shrink away, and its sound to fade, when the
-- charge is called off (he died mid-charge).
local SPIRIT_ORB_CANCEL_SECONDS = 0.35
local SPIRIT_ORB_BLAST_VFX = "Ninetails/SpiritBomb"
local SPIRIT_ORB_BLAST_LIFT_STUDS = 0.5
-- SMALLER, WITH MORE OF IT (2026-12-03): the burst is authored with
-- particles up to 140 studs across, wider than the game's camera sees,
-- so most of it was off screen or one flat wash. At 0.4 its largest are
-- about 56 studs, with half as many particles again.
local SPIRIT_ORB_BLAST_SCALE = 0.4
-- STILL HARD TO SEE (the same day): it went off over a floor that had just
-- turned white (the hit flash of the floor-wide telegraph) and behind a
-- white flash of the whole screen. So: three times the particles (1.5
-- before), living half as long again; tinted RED, as his claws and tails
-- are; the floor's white flash cut to SPIRIT_ORB_FLOOR_FLASH_SECONDS; and
-- the screen's flash turned well down (CameraShakeController).
local SPIRIT_ORB_BLAST_EMIT_SCALE = 3
local SPIRIT_ORB_BLAST_LIFETIME_SCALE = 1.5
local SPIRIT_ORB_BLAST_TINT = Color3.fromRGB(255, 55, 45)
local SPIRIT_ORB_FLOOR_FLASH_SECONDS = 0.1
-- 120 since the prefab got its LARGE pieces (2026-12-03: a blast twice
-- the size and floor rings four times the size, so the wipe reads from a
-- corner of the room too; at the old 60 they would all have been clamped
-- back to the size of the ones they were made to dwarf).
local SPIRIT_ORB_BLAST_MAX_PARTICLE_STUDS = 120
-- The ground dust under it (the Executioner's, GameAssets.VFX.GroundDust;
-- the claw's is 2.2 times its size, a Tail Barrage blast's 1.2).
local SPIRIT_ORB_DUST_VFX = "GroundDust"
-- 3 times its size, not 6: the dust is made with particles 20 studs
-- across, so at 6 they were all at the 60-stud cap and flung six times as
-- far, a thin haze. Six times the particles, living half as long again.
local SPIRIT_ORB_DUST_SCALE = 3
local SPIRIT_ORB_DUST_EMIT_SCALE = 6
-- CameraShakePresets.SpiritBlast: its own, stronger and longer than Large
-- (Medium, then Large, before).
local SPIRIT_ORB_BLAST_SHAKE = "SpiritBlast"
-- THE FREEZE ON THE BLAST (2026-12-04): as it goes off the whole game
-- drops to this share of its speed at once, holds for this long (real
-- seconds) and eases back over the last number: a held frame on the
-- explosion (TimeScaleService, the same slow motion a perfect dodge uses).
local SPIRIT_ORB_FREEZE_SCALE = 0.08
local SPIRIT_ORB_FREEZE_HOLD_SECONDS = 0.14
local SPIRIT_ORB_FREEZE_OUT_SECONDS = 0.3
-- THE CHARGE (2026-12-03, GameAssets.VFX.Ninetails, from the artist's
-- workspace.Ninetails.ChargeSpiritOrb). Both are STREAMS: their emitters
-- are switched on for the charge and off at its end, never burst.
--   ChargeParticles  on the floor round him (its emitters hang
--                    SPIRIT_ORB_CHARGE_FLOOR_STUDS under its pivot);
--   ChargeBomb       on the orb itself.
-- THE ORB IS A PLACEHOLDER: a plain glowing ball over him that grows for
-- the whole charge, until the real one is made.
-- ITS SOUND: one 6 s clip whose explosion is 5 s in, started with the
-- charge at its true pitch, so the explosion is the hit (MobData
-- SPIRIT_ORB chargeSeconds is 5 on every difficulty for this).
local SPIRIT_ORB_CHARGE_SOUND_ID = 83680922290300
local SPIRIT_ORB_CHARGE_FOLDER = "Ninetails"
local SPIRIT_ORB_CHARGE_FLOOR_VFX = "ChargeParticles"
local SPIRIT_ORB_CHARGE_ORB_VFX = "ChargeBomb"
local SPIRIT_ORB_CHARGE_FLOOR_STUDS = 2.25
-- The orb's centre over his root, and its size from start to full.
-- SMALLER AND SEE-THROUGH (2026-12-03; 11 studs at 0.25 at first: a solid
-- white ball, and the ChargeBomb stream at its centre could not be seen
-- for it). The streams are also played LARGER than they were made, with
-- more particles: at their own size they were lost in a boss arena.
local SPIRIT_ORB_HEIGHT_STUDS = 10
local SPIRIT_ORB_START_STUDS = 1
local SPIRIT_ORB_FULL_STUDS = 7
local SPIRIT_ORB_COLOR = Color3.fromRGB(150, 210, 255)
local SPIRIT_ORB_TRANSPARENCY = 0.7
local SPIRIT_ORB_FLOOR_STREAM_SCALE = 2.5
local SPIRIT_ORB_FLOOR_STREAM_RATE_SCALE = 2
local SPIRIT_ORB_ORB_STREAM_SCALE = 1.5
-- FIRED FROM THE EXIT GATE (2026-12-15, the user's call; he charged at the
-- arena's centre and threw the orb at his feet before): he stands this far
-- in from the boss room's ExitGate (SPIRIT_ORB_GATE_INSET_STUDS, by
-- spiritOrbStandOf), holds the orb this far in front of him, and fires it
-- at the arena's
-- centre over the charge's last `SPIRIT_ORB_FLIGHT_SECONDS`, so it lands
-- as the charge sound's explosion plays.
local SPIRIT_ORB_FORWARD_STUDS = 8
local SPIRIT_ORB_FLIGHT_SECONDS = 0.45
-- THE SCREEN (CameraShakeController): for the charge every client turns
-- the world's contrast inside out and holds a low rumble, off this
-- two attributes of workspace: when the charge started and when it ends,
-- on the game clock. The END is cleared when the charge is over or cut
-- short, and is the one clients listen to (so the start is written
-- first). TWO NUMBERS, not one Vector2 (as it was for an hour): the game
-- clock is seconds since 1970, and a Vector2 holds 32-bit floats, good to
-- about two minutes at that size. No client ever saw a charge.
local SPIRIT_ORB_CHARGE_START_ATTRIBUTE = "SpiritOrbChargeStart"
local SPIRIT_ORB_CHARGE_END_ATTRIBUTE = "SpiritOrbChargeEnd"
-- The sound's explosion is 4 s into the clip (heard in play; 5 s was the
-- brief), and the charge is 5 s: played this much slower, it is the hit.
local SPIRIT_ORB_CHARGE_SOUND_SPEED = 0.8
-- THE EXPLOSION LOUDER (2026-12-05, the user's call): the clip plays at
-- the usual world volume for the charge and is turned up to this as the
-- charge ends, the moment its explosion starts, so only the blast is louder.
local SPIRIT_ORB_EXPLOSION_VOLUME = 0.5
-- How long a stream's last particles are given to die once it is off.
local SPIRIT_ORB_CHARGE_LINGER_SECONDS = 3

-- Starts one of the charge streams at `cframe`. Returns what stops it
-- (its emitters go off, and the part is removed once they have died out).
-- `scale`: its particles (size, speed, where its emitters hang) this many
-- times as made. `rateScale`: this many times as many of them. `tint`:
-- every particle this colour (the Runic Puppeteer's red channel).
local function startChargeStream(
	name: string,
	cframe: CFrame,
	scale: number,
	rateScale: number,
	tint: Color3?
): () -> ()
	local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
	local vfx = gameAssets and gameAssets:FindFirstChild("VFX")
	local folder = vfx and vfx:FindFirstChild(SPIRIT_ORB_CHARGE_FOLDER)
	local template = folder and folder:FindFirstChild(name)
	if not template or not template:IsA("BasePart") then
		return function() end
	end
	local clone = template:Clone()
	clone.Anchored = true
	clone.CanCollide = false
	clone.CanQuery = false
	clone.CanTouch = false
	clone.CFrame = cframe
	for _, descendant in clone:GetDescendants() do
		if descendant:IsA("Attachment") then
			descendant.Position = descendant.Position * scale
		elseif descendant:IsA("ParticleEmitter") then
			local sizes = {}
			for _, keypoint in descendant.Size.Keypoints do
				table.insert(
					sizes,
					NumberSequenceKeypoint.new(keypoint.Time, keypoint.Value * scale, keypoint.Envelope * scale)
				)
			end
			descendant.Size = NumberSequence.new(sizes)
			descendant.Speed = NumberRange.new(descendant.Speed.Min * scale, descendant.Speed.Max * scale)
			descendant.Rate = descendant.Rate * rateScale
			if tint then
				descendant.Color = ColorSequence.new(tint)
			end
		end
	end
	local ignoreInstances = workspace:FindFirstChild("IgnoreInstances")
	clone.Parent = (ignoreInstances and ignoreInstances:FindFirstChild("ArcaneSpells")) or workspace
	for _, emitter in clone:GetDescendants() do
		if emitter:IsA("ParticleEmitter") then
			emitter.Enabled = true
		end
	end
	return function()
		for _, emitter in clone:GetDescendants() do
			if emitter:IsA("ParticleEmitter") then
				emitter.Enabled = false
			end
		end
		GameClock.Debris(clone, SPIRIT_ORB_CHARGE_LINGER_SECONDS)
	end
end
-- Tries at a spot for a safe zone before any floor point will do.
local SPIRIT_ORB_PLACE_TRIES = 30
-- A hit that kills whatever the player's health.
local SPIRIT_ORB_LETHAL_HEALTHS = 100

-- ORB SPIRAL (2026-12-03, in the Orb Volley's place: four aimed strips
-- before). He stands and charges for `chargeSeconds`, then throws `shots`
-- orbs one every `interval` seconds, each `360 / perRotation` degrees round
-- from the last, so the fire sweeps round him like a radar arm; every full
-- turn starts `rotationOffsetDegrees` further on, so a gap that was safe
-- on one pass has an orb down it on the next.
-- EACH ORB IS A TRAVELLING HITBOX (SpawnHitbox `travelSpeed`), not one of
-- the Shaman's projectiles: those are each bound to ONE player (only that
-- player can be hit, and their client reports the hit), which is no use
-- for a ring thrown at a whole party. Here the server flies each orb down
-- its lane and hits whoever its head reaches; the lane shows as a thin
-- strip for `windUpDuration` first, and every client flies the Shaman's
-- orb down it (MobController, Effect "ShamanOrb").
--
-- config: chargeSeconds, shots, perRotation, rotationOffsetDegrees,
-- interval, width, length, speed, damage, windUpDuration
local ORB_SPIRAL_EFFECT = "ShamanOrb"
-- How far from his middle each lane starts, and how close to an orb's
-- middle (along its lane) a player must be for it to hit.
local ORB_SPIRAL_START_STUDS = 2
local ORB_SPIRAL_HIT_AHEAD_STUDS = 2
local ORB_SPIRAL_HIT_BEHIND_STUDS = 2.5
-- The height its wall ray runs at (the height the orb is drawn at), and
-- the shortest a lane may be (he cast with his back to a wall).
local ORB_SPIRAL_WALL_RAY_HEIGHT_STUDS = 3
local ORB_SPIRAL_MIN_LENGTH_STUDS = 4
-- ITS SOUNDS (2026-12-03). A wind that fades in over the charge, holds
-- through the cast and fades out when the last orb has left; and the
-- Shaman's cast sound on every orb, quieter than a mob sound is (twenty
-- a second).
local ORB_SPIRAL_WIND_SOUND_ID = 138164652526396
local ORB_SPIRAL_WIND_VOLUME = 0.5
local ORB_SPIRAL_WIND_FADE_OUT_SECONDS = 0.8
local ORB_SPIRAL_ORB_SOUND_ID = 130293516985070
local ORB_SPIRAL_ORB_VOLUME = 0.2
local ORB_SPIRAL_ORB_SOUND_SKIP_EVERY = 2
-- The burst on each orb as it leaves: the player Rasenshuriken's release,
-- smaller (it is made for one throw, and this is twenty a second).
local ORB_SPIRAL_RELEASE_VFX = "Rasenshuriken/Release"
local ORB_SPIRAL_RELEASE_SCALE = 0.6

function MobService.RunOrbSpiral(self: typeof(MobService), mobModel: Model, config: any)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	if not root or not humanoid then
		return
	end
	local function cancelled(): boolean
		return not mobModel.Parent
			or humanoid.Health <= 0
			or mobModel:GetAttribute("AttackInterrupted") == true
			or mobModel:GetAttribute(Attributes.Jailed) == true
	end
	local ground = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	-- `move` (2026-12-16): his charge and spin, paced to the charge and the
	-- shots.
	self:PlayMobMove(mobModel, config.move)
	-- The charge round his feet, for the charge and the cast (the Spirit
	-- Orb's floor stream, at its own size).
	local stopCharge = startChargeStream(
		SPIRIT_ORB_CHARGE_FLOOR_VFX,
		CFrame.new(ground + Vector3.new(0, SPIRIT_ORB_CHARGE_FLOOR_STUDS, 0)),
		1,
		2
	)
	local windHolder = Instance.new("Attachment")
	windHolder.WorldPosition = root.Position
	windHolder.Parent = workspace.Terrain
	local wind = Instance.new("Sound")
	wind.SoundId = "rbxassetid://" .. tostring(ORB_SPIRAL_WIND_SOUND_ID)
	wind.Looped = true
	wind.Volume = 0
	wind.RollOffMode = Enum.RollOffMode.Linear
	wind.RollOffMinDistance = 20
	wind.RollOffMaxDistance = 140
	wind.Parent = windHolder
	wind:Play()
	local fadeIn = TweenInfo.new(math.max(config.chargeSeconds, 0.05), Enum.EasingStyle.Quad, Enum.EasingDirection.In)
	GameClock.Tween(wind, fadeIn, { Volume = ORB_SPIRAL_WIND_VOLUME }):Play()
	local function fadeWind()
		GameClock.Tween(wind, TweenInfo.new(ORB_SPIRAL_WIND_FADE_OUT_SECONDS), { Volume = 0 }):Play()
		GameClock.Debris(windHolder, ORB_SPIRAL_WIND_FADE_OUT_SECONDS + 0.5)
	end
	GameClock.Wait(config.chargeSeconds)

	local wallParams = RaycastParams.new()
	wallParams.FilterType = Enum.RaycastFilterType.Include
	wallParams.FilterDescendantsInstances = { workspace.IgnoreInstances.Map.DungeonRooms }

	-- Round from where he is facing.
	local look = root.CFrame.LookVector
	local baseAngle = math.atan2(look.X, look.Z)
	local step = math.pi * 2 / config.perRotation
	local offset = math.rad(config.rotationOffsetDegrees or 0)
	for index = 0, config.shots - 1 do
		if cancelled() then
			break
		end
		local angle = baseAngle + index * step + math.floor(index / config.perRotation) * offset
		local direction = Vector3.new(math.sin(angle), 0, math.cos(angle))
		local from = ground + direction * ORB_SPIRAL_START_STUDS
		-- IT FLIES UNTIL A WALL, as the Shaman's orb does (2026-12-03; it
		-- vanished 45 studs out before): `length` is only the furthest it may
		-- go where nothing stops it.
		local length: number = config.length
		local wall = workspace:Raycast(
			from + Vector3.new(0, ORB_SPIRAL_WALL_RAY_HEIGHT_STUDS, 0),
			direction * length,
			wallParams
		)
		if wall then
			length = math.max(wall.Distance, ORB_SPIRAL_MIN_LENGTH_STUDS)
		end
		local centre = from + direction * (length / 2)
		local orb: any = {
			hitbox = { shape = "box", size = Vector3.new(config.width, 0, length) },
			cframe = CFrame.lookAt(centre, centre + direction),
			damage = config.damage,
			canRagdoll = false,
			windUpDuration = config.windUpDuration,
			-- The orb is let go and flies on by itself; he is not held for it.
			hitFrameDuration = 0,
			telegraphHitFrameDuration = 0.15,
			rangedTelegraph = true,
			sweepFrom = from,
			telegraphEffect = ORB_SPIRAL_EFFECT,
			travelSpeed = config.speed,
			travelHitAhead = ORB_SPIRAL_HIT_AHEAD_STUDS,
			travelHitBehind = ORB_SPIRAL_HIT_BEHIND_STUDS,
		}
		task.spawn(self.SpawnHitbox, self, mobModel, orb)
		-- Every other orb makes the sound (every one, then three in four, at
		-- first: too much).
		if index % ORB_SPIRAL_ORB_SOUND_SKIP_EVERY ~= ORB_SPIRAL_ORB_SOUND_SKIP_EVERY - 1 then
			playSoundAt(ORB_SPIRAL_ORB_SOUND_ID, from, nil, nil, ORB_SPIRAL_ORB_VOLUME)
		end
		-- The Rasenshuriken's release burst where the orb leaves, facing the
		-- way it goes (GameAssets.VFX.Rasenshuriken.Release).
		local muzzle = from + Vector3.new(0, ORB_SPIRAL_WALL_RAY_HEIGHT_STUDS, 0)
		emitVFXPart(ORB_SPIRAL_RELEASE_VFX, CFrame.lookAt(muzzle, muzzle + direction), nil, {
			Scale = ORB_SPIRAL_RELEASE_SCALE,
			MaxParticleSize = HIT_VFX_MAX_PARTICLE_STUDS,
		})
		GameClock.Wait(config.interval)
	end
	stopCharge()
	fadeWind()
	-- The last orb leaves before he moves on (they fly on without him).
	if not cancelled() then
		GameClock.Wait(config.windUpDuration)
	end
end

-- SPIRIT ORB: his gimmick, and the lesson of this boss: to live through a
-- hit that takes the whole room, stand in the safe zone. He goes to the
-- arena's centre, and the whole floor fills as a hit over
-- `chargeSeconds`. SAFE ZONES appear only now (nothing to camp between
-- casts): one per living player, up to `maxZones`, `safeRadius` wide, at
-- random spots at least `minFromCentre` from him and apart from each other.
-- When the charge ends, every living player outside all of them takes
-- `damageFraction` of their maximum health (as fixed damage: armour and
-- reductions do not soften it), or dies when `lethal`. A dodge roll does not
-- save them: only the zone does.
--
-- HE CAN BE HIT THROUGHOUT (2026-12-04, the user's call; untargetable for
-- the whole move before). KILLED WHILE HE CHARGES, the move is called off
-- at once and nobody is hit: the orb shrinks away, both streams and the
-- charge's sound stop, the floor and the safe zones fade on every client
-- (MobController, on AttackInterrupted) and the turned contrast eases
-- back without its flash (CameraShakeController, on the cleared
-- attributes).
--
-- config: chargeSeconds, safeRadius, maxZones, minFromCentre, arenaInset,
-- damageFraction?, lethal?, hitFrameDuration
function MobService.RunSpiritOrb(self: typeof(MobService), mobModel: Model, config: any)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	if not root or not humanoid then
		return
	end
	local arenaCFrame, arenaSize = arenaOf(mobModel)
	if not arenaCFrame or not arenaSize then
		return
	end
	local function cancelled(): boolean
		return not mobModel.Parent
			or humanoid.Health <= 0
			or mobModel:GetAttribute("AttackInterrupted") == true
			or mobModel:GetAttribute(Attributes.Jailed) == true
	end

	-- To the centre: fade out, move, fade in.
	local startGround = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	local rootHeight = root.Position.Y - startGround.Y
	-- He leaves as the Runic Executioner does for his Mist Ambush
	-- (2026-12-03): the same dust, burst and three sounds where he stood.
	emitVFXPart(MIST_DUST_VFX, root.CFrame, nil, { GroundSnapDistance = MIST_DUST_GROUND_SNAP_STUDS })
	emitVanishBurst(mobModel, root)
	for _, soundId in MIST_JUMP_SOUND_IDS do
		playSoundAt(soundId, root.Position, nil, true)
	end
	Combat.MobFade.FireAll({ Mob = mobModel, Phase = "Out", Duration = SPIRIT_ORB_FADE_SECONDS })
	if not waitUnless(SPIRIT_ORB_FADE_SECONDS, cancelled) then
		Combat.MobFade.FireAll({ Mob = mobModel, Phase = "In", Duration = SPIRIT_ORB_FADE_SECONDS })
		return
	end
	-- BY THE EXIT GATE, FACING THE CENTRE (2026-12-15; at the centre
	-- before): see SPIRIT_ORB_GATE_INSET_STUDS.
	local centre = arenaCFrame.Position
	local arrival = spiritOrbStandOf(mobModel, centre)
	local facing = (centre - arrival) * Vector3.new(1, 0, 1)
	local standCFrame = if facing.Magnitude > 0.1
		then CFrame.lookAt(arrival, arrival + facing)
		else arenaCFrame.Rotation + arrival
	mobModel:PivotTo(standCFrame + Vector3.new(0, rootHeight, 0))
	Combat.MobFade.FireAll({ Mob = mobModel, Phase = "In", Duration = SPIRIT_ORB_FADE_SECONDS })
	-- `move` (2026-12-16): his charge and throw. `moveFireAt`, the throw's
	-- moment in it, lands as the orb leaves him (the charge less its flight).
	local move = config.move
	if move and config.moveFireAt then
		local release = config.chargeSeconds - math.min(SPIRIT_ORB_FLIGHT_SECONDS, config.chargeSeconds)
		local beats = table.clone(move.beats or {})
		table.insert(beats, { at = config.moveFireAt, seconds = release })
		move = table.clone(move)
		move.beats = beats
	end
	self:PlayMobMove(mobModel, move)
	-- And arrives as he lands: his landing burst, dust and sound where he
	-- stands.
	emitVFXPart(MIST_LANDING_VFX, CFrame.new(arrival + Vector3.new(0, MIST_LANDING_LIFT, 0)))
	emitVFXPart(MIST_DUST_VFX, CFrame.new(arrival + Vector3.new(0, rootHeight, 0)), nil, {
		GroundSnapDistance = MIST_DUST_GROUND_SNAP_STUDS,
	})
	for _, soundId in MIST_LANDING_SOUND_IDS do
		playSoundAt(soundId, arrival + Vector3.new(0, rootHeight, 0))
	end

	-- The safe zones.
	local radius: number = config.safeRadius
	local halfX = math.max(arenaSize.X / 2 - config.arenaInset - radius, 0)
	local halfZ = math.max(arenaSize.Y / 2 - config.arenaInset - radius, 0)
	local zones: { Vector3 } = {}
	local wanted = math.clamp(#alivePlayers(), 1, config.maxZones)
	for _ = 1, wanted do
		local placed: Vector3? = nil
		for attempt = 1, SPIRIT_ORB_PLACE_TRIES do
			local spot = arenaCFrame * CFrame.new((math.random() * 2 - 1) * halfX, 6, (math.random() * 2 - 1) * halfZ)
			local ground = floorUnder(spot.Position)
			if not ground then
				continue
			end
			-- The last few tries take any floor point at all.
			local strict = attempt <= SPIRIT_ORB_PLACE_TRIES - 5
			-- Clear of the blast's centre and of where he stands (2026-12-15).
			local clear = ((ground - centre) * Vector3.new(1, 0, 1)).Magnitude >= config.minFromCentre
				and ((ground - arrival) * Vector3.new(1, 0, 1)).Magnitude >= config.minFromCentre
			for _, other in zones do
				if ((ground - other) * Vector3.new(1, 0, 1)).Magnitude < radius * 2.5 then
					clear = false
				end
			end
			if clear or not strict then
				placed = ground
				break
			end
		end
		if placed then
			table.insert(zones, placed)
		end
	end

	-- The warnings: the whole floor as the hit, and each zone in green over
	-- it (on a dark pad the red cannot show through). Drawn only (Mob.MobTelegraph): the hit below is this function's
	-- own, so that a dodge roll is no answer to it.
	local chargeSeconds: number = config.chargeSeconds
	local hitFrame: number = config.hitFrameDuration
	local startedAt = GameClock.Now()
	-- A CIRCLE swelling from him to the far corners (the blast), drawn only
	-- inside the arena's own box (Clip): none of it shows through a wall.
	local floorX = arenaSize.X - config.arenaInset * 2
	local floorZ = arenaSize.Y - config.arenaInset * 2
	local across = math.sqrt(floorX * floorX + floorZ * floorZ)
	MobNetwork.MobTelegraph.FireAll({
		Mob = mobModel,
		Shape = "Circle",
		Size = Vector3.new(across, 0, across),
		Clip = Vector3.new(floorX, 0, floorZ),
		CFrame = arenaCFrame,
		StartTime = startedAt,
		WindUpDuration = chargeSeconds,
		-- Its white flash is short, so the blast is not lost on a white floor.
		HitFrameDuration = math.min(hitFrame, SPIRIT_ORB_FLOOR_FLASH_SECONDS),
		Ranged = true,
	})
	for _, zone in zones do
		MobNetwork.MobTelegraph.FireAll({
			Mob = mobModel,
			Shape = "Circle",
			Size = Vector3.new(radius * 2, 0, radius * 2),
			CFrame = CFrame.new(zone),
			StartTime = startedAt,
			WindUpDuration = chargeSeconds,
			HitFrameDuration = hitFrame,
			Ranged = true,
			Safe = true,
		})
	end
	for _, alive in alivePlayers() do
		local head = alive.character:FindFirstChild("Head")
		if head and head:IsA("BasePart") then
			TextIndicatorService:ShowIndicator(alive.player, head, "Get to the Runic Safezone!")
		end
	end

	-- The charge: the stream on the floor round him, and the orb growing
	-- over him with its own stream on it (see SPIRIT_ORB_CHARGE_*).
	local floorCentre = arenaCFrame.Position
	local chargeSound =
		playSoundAt(SPIRIT_ORB_CHARGE_SOUND_ID, arrival + Vector3.new(0, rootHeight, 0), SPIRIT_ORB_CHARGE_SOUND_SPEED)
	workspace:SetAttribute(SPIRIT_ORB_CHARGE_START_ATTRIBUTE, startedAt)
	workspace:SetAttribute(SPIRIT_ORB_CHARGE_END_ATTRIBUTE, startedAt + chargeSeconds)
	-- The orb in front of him (over him at the centre before 2026-12-15).
	local orbCentre = arrival
		+ standCFrame.LookVector * SPIRIT_ORB_FORWARD_STUDS
		+ Vector3.new(0, rootHeight + SPIRIT_ORB_HEIGHT_STUDS, 0)
	local floorStreamLift = SPIRIT_ORB_CHARGE_FLOOR_STUDS * SPIRIT_ORB_FLOOR_STREAM_SCALE
	local stopFloorStream = startChargeStream(
		SPIRIT_ORB_CHARGE_FLOOR_VFX,
		CFrame.new(arrival + Vector3.new(0, floorStreamLift, 0)),
		SPIRIT_ORB_FLOOR_STREAM_SCALE,
		SPIRIT_ORB_FLOOR_STREAM_RATE_SCALE
	)
	local stopOrbStream =
		startChargeStream(SPIRIT_ORB_CHARGE_ORB_VFX, CFrame.new(orbCentre), SPIRIT_ORB_ORB_STREAM_SCALE, 1)
	local orb = Instance.new("Part")
	orb.Name = "SpiritOrb"
	orb.Shape = Enum.PartType.Ball
	orb.Material = Enum.Material.Neon
	orb.Color = SPIRIT_ORB_COLOR
	orb.Transparency = SPIRIT_ORB_TRANSPARENCY
	orb.Size = Vector3.one * SPIRIT_ORB_START_STUDS
	orb.CFrame = CFrame.new(orbCentre)
	orb.Anchored = true
	orb.CanCollide = false
	orb.CanQuery = false
	orb.CanTouch = false
	orb.CastShadow = false
	local ignoreInstances = workspace:FindFirstChild("IgnoreInstances")
	orb.Parent = (ignoreInstances and ignoreInstances:FindFirstChild("ArcaneSpells")) or workspace
	GameClock.Tween(orb, TweenInfo.new(chargeSeconds, Enum.EasingStyle.Linear), {
		Size = Vector3.one * SPIRIT_ORB_FULL_STUDS,
	}):Play()

	-- THE SHOT (2026-12-15): he holds it for the charge less its flight,
	-- then fires it at the arena's centre, where it lands as the charge ends.
	local flight = math.min(SPIRIT_ORB_FLIGHT_SECONDS, chargeSeconds)
	local charged = waitUnless(chargeSeconds - flight, cancelled)
	stopOrbStream()
	if charged then
		GameClock.Tween(orb, TweenInfo.new(flight, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
			CFrame = CFrame.new(floorCentre + Vector3.new(0, SPIRIT_ORB_FULL_STUDS / 2, 0)),
		}):Play()
		charged = waitUnless(flight, cancelled)
	end
	stopFloorStream()
	workspace:SetAttribute(SPIRIT_ORB_CHARGE_END_ATTRIBUTE, nil)
	if not charged then
		-- CALLED OFF (he died, or was otherwise interrupted, mid-charge): the
		-- orb shrinks away and its sound fades with it; nothing goes off.
		local away = TweenInfo.new(SPIRIT_ORB_CANCEL_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
		GameClock.Tween(orb, away, { Size = Vector3.one * 0.1, Transparency = 1 }):Play()
		GameClock.Tween(chargeSound, away, { Volume = 0 }):Play()
		GameClock.Debris(orb, SPIRIT_ORB_CANCEL_SECONDS)
		GameClock.Delay(SPIRIT_ORB_CANCEL_SECONDS, function()
			chargeSound:Stop()
		end)
		return
	end
	orb:Destroy()
	chargeSound.Volume = SPIRIT_ORB_EXPLOSION_VOLUME
	if not cancelled() then
		-- The blast (GameAssets.VFX.Ninetails.SpiritBomb, 2026-12-03): the
		-- orb goes off ON THE FLOOR at the arena's centre, where his shot
		-- lands (at his feet there before 2026-12-15), and every screen
		-- shakes.
		emitVFXPart(
			SPIRIT_ORB_BLAST_VFX,
			CFrame.new(floorCentre + Vector3.new(0, SPIRIT_ORB_BLAST_LIFT_STUDS, 0)),
			nil,
			{
				Scale = SPIRIT_ORB_BLAST_SCALE,
				EmitScale = SPIRIT_ORB_BLAST_EMIT_SCALE,
				MaxParticleSize = SPIRIT_ORB_BLAST_MAX_PARTICLE_STUDS,
				LifetimeScale = SPIRIT_ORB_BLAST_LIFETIME_SCALE,
				Tint = SPIRIT_ORB_BLAST_TINT,
			}
		)
		-- Dust off the floor under it, sized to the blast.
		emitVFXPart(SPIRIT_ORB_DUST_VFX, CFrame.new(floorCentre + Vector3.new(0, 1, 0)), nil, {
			GroundSnapDistance = HIT_DUST_GROUND_SNAP_STUDS,
			Scale = SPIRIT_ORB_DUST_SCALE,
			EmitScale = SPIRIT_ORB_DUST_EMIT_SCALE,
			MaxParticleSize = SPIRIT_ORB_BLAST_MAX_PARTICLE_STUDS,
			LifetimeScale = SPIRIT_ORB_BLAST_LIFETIME_SCALE,
		})
		local cameraShakeService = Blitz.OptionalService("CameraShakeService")
		if cameraShakeService then
			for _, player in Players:GetPlayers() do
				cameraShakeService:Shake(player, SPIRIT_ORB_BLAST_SHAKE)
			end
		end
		local timeScaleService = Blitz.OptionalService("TimeScaleService")
		if timeScaleService then
			timeScaleService:Slow(
				SPIRIT_ORB_FREEZE_SCALE,
				SPIRIT_ORB_FREEZE_HOLD_SECONDS,
				SPIRIT_ORB_FREEZE_OUT_SECONDS,
				0
			)
		end
		for _, alive in alivePlayers() do
			local sheltered = false
			for _, zone in zones do
				if ((alive.root.Position - zone) * Vector3.new(1, 0, 1)).Magnitude <= radius then
					sheltered = true
					break
				end
			end
			if not sheltered then
				local share = if config.lethal then SPIRIT_ORB_LETHAL_HEALTHS else (config.damageFraction or 0.5)
				DamageService:PlayerTakeDamage(alive.player, mobModel, alive.humanoid.MaxHealth * share, false, true)
			end
		end
	end
	waitUnless(hitFrame, cancelled)
	-- `spentMove`: worn out after it (his recovery, MobData).
	if not cancelled() then
		self:PlayMobMove(mobModel, config.spentMove)
	end
end

--[ Runic Puppeteer ]--

-- THE RUNIC PUPPETEER, REWORKED (2026-12-20, the user's design): a ranged
-- summoner who keeps his distance (MobData keepAway) and fights through
-- his moves:
--   Puppet Theater  his gimmick (RunPuppetTheater), on his health
--   Senbon Storm    a cone welded to his front, hit after hit while he
--                   turns to track his target (RunSenbonStorm)
--   Summon          floor mobs out of rune signs (RunSummon)
--   Chakra Pulse    rings rolling out from him (RunChakraPulse)
--   Puppet Clones   copies of him that fire the Senbon Storm with him
--                   (RunPuppetClones)
--   Hidden Blade    a plain MobData box (his answer to a player close up)
-- Each is told its numbers by MobData; nothing here is his alone except
-- the looks.

-- Shared looks.
-- The chains (2026-12-20): the exit gate's chain (GameAssets.VFX.
-- ExitGateParticlePart.Chain*.Top: its texture, length and glow), red.
local PUPPET_CHAIN_TEXTURE = "rbxassetid://11729593148"
local PUPPET_CHAIN_TEXTURE_LENGTH = 2
local PUPPET_CHAIN_TEXTURE_SPEED = 0.75
local PUPPET_CHAIN_COLOR = Color3.fromRGB(255, 60, 60)
local PUPPET_CHAIN_WIDTH = 0.8
local PUPPET_CHAIN_BRIGHTNESS = 2.5
local PUPPET_CHAIN_LIGHT_EMISSION = 0.1
local PUPPET_CHAIN_HAND_LIFT = 3
local PUPPET_CHAIN_ATTACHMENT = "PuppetChain"
-- How long a chain takes to fade and thin away as it snaps.
local PUPPET_CHAIN_SNAP_SECONDS = 0.35
-- The channel (the Nine Tailed Beast's charge stream on the floor round
-- him), red.
local PUPPET_CHANNEL_TINT = Color3.fromRGB(255, 70, 70)
local PUPPET_CHANNEL_STREAM_SCALE = 1.5
local PUPPET_CHANNEL_STREAM_RATE_SCALE = 1
-- Each puppet's drop circle.
local PUPPET_DROP_RADIUS = 4.5
-- How often the Theater checks its puppets.
local PUPPET_THEATER_POLL_SECONDS = 0.2
local PUPPET_THEATER_HINT = "Destroy his puppets!"
local PUPPET_THEATER_BROKEN = "Strings Cut!"
-- The summon's rune sign (GameAssets.VFX.ArcaneSigil, the Mystical
-- Staff's floor runes), red.
local SUMMON_SIGN_VFX = "ArcaneSigil"
local SUMMON_SIGN_SCALE = 1.2
local SUMMON_SIGN_TINT = Color3.fromRGB(255, 70, 70)
local SUMMON_SIGN_FLOOR_LIFT = 0.25
local SUMMON_SIGN_LINGER_SECONDS = 2
-- Where summons appear: this far from a player, at most.
local SUMMON_SPOT_MIN_STUDS = 6
local SUMMON_SPOT_MAX_STUDS = 14
local SUMMON_SPOT_TRIES = 8

-- His Senbon Storm's sound on each volley (the Shaman's cast).
local SENBON_SOUND_ID = 130293516985070

-- A Beam's look while it fades: Transparency is a NumberSequence, which a
-- tween cannot drive, so the chain is stepped by hand.
local function snapChain(beam: Beam)
	local startedAt = GameClock.Now()
	local connection: RBXScriptConnection? = nil
	connection = RunService.Heartbeat:Connect(function()
		local share = math.clamp((GameClock.Now() - startedAt) / PUPPET_CHAIN_SNAP_SECONDS, 0, 1)
		if not beam.Parent or share >= 1 then
			if connection then
				connection:Disconnect()
			end
			if beam.Parent then
				beam:Destroy()
			end
			return
		end
		beam.Transparency = NumberSequence.new(share)
		beam.Width0 = PUPPET_CHAIN_WIDTH * (1 - share)
		beam.Width1 = PUPPET_CHAIN_WIDTH * (1 - share)
	end)
end

-- Ties a red chain from the master's hands to `puppet`. The Beam lives on
-- the master, so it can snap on its own when the puppet falls.
local function tieChain(handAttachment: Attachment, puppet: Model): Beam?
	local puppetRoot = getRoot(puppet)
	if not puppetRoot then
		return nil
	end
	local end1 = Instance.new("Attachment")
	end1.Name = PUPPET_CHAIN_ATTACHMENT
	end1.Parent = puppetRoot
	local beam = Instance.new("Beam")
	beam.Name = "PuppetChain"
	beam.Attachment0 = handAttachment
	beam.Attachment1 = end1
	beam.Texture = PUPPET_CHAIN_TEXTURE
	beam.TextureMode = Enum.TextureMode.Static
	beam.TextureLength = PUPPET_CHAIN_TEXTURE_LENGTH
	beam.TextureSpeed = PUPPET_CHAIN_TEXTURE_SPEED
	beam.Color = ColorSequence.new(PUPPET_CHAIN_COLOR)
	beam.Brightness = PUPPET_CHAIN_BRIGHTNESS
	beam.LightEmission = PUPPET_CHAIN_LIGHT_EMISSION
	beam.LightInfluence = 0
	beam.Width0 = PUPPET_CHAIN_WIDTH
	beam.Width1 = PUPPET_CHAIN_WIDTH
	beam.FaceCamera = true
	beam.Segments = 8
	beam.Transparency = NumberSequence.new(0)
	beam.Parent = handAttachment
	return beam
end

local function puppetStands(puppet: Model): boolean
	local humanoid = puppet.Parent and puppet:FindFirstChildOfClass("Humanoid")
	return humanoid ~= nil and humanoid.Health > 0
end

-- Every living player sees `text` over `anchor`.
local function announceOver(anchor: BasePart, text: string)
	for _, alive in alivePlayers() do
		TextIndicatorService:ShowIndicator(alive.player, anchor, text)
	end
end

-- The room a mob fights in (DungeonService), or nil.
local function roomOf(mobModel: Model): any
	local dungeonService = Blitz.OptionalService("DungeonService")
	local dungeon = dungeonService and dungeonService:GetActiveDungeon()
	local roomId = mobModel:GetAttribute(TIDAL_ROOM_ATTRIBUTE)
	return dungeon and type(roomId) == "number" and dungeon.roomsById[roomId] or nil
end

-- How many players are in the fight, 1 at least.
local function partySize(): number
	return math.max(#alivePlayers(), 1)
end

-- The hand attachment the chains run from.
local function handOf(root: BasePart): Attachment
	local hand = root:FindFirstChild(PUPPET_CHAIN_ATTACHMENT)
	if hand and hand:IsA("Attachment") then
		return hand
	end
	local made = Instance.new("Attachment")
	made.Name = PUPPET_CHAIN_ATTACHMENT
	made.Position = Vector3.new(0, PUPPET_CHAIN_HAND_LIFT, 0)
	made.Parent = root
	return made
end

-- Vanishes `mobModel` where it stands and brings it back at `arrival`
-- (the Spirit Orb's way: dust, the dodge burst, the sounds, a fade).
-- false when he died on the way.
local function blinkTo(mobModel: Model, root: BasePart, arrival: Vector3, cancelled: () -> boolean): boolean
	local startGround = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	local rootHeight = root.Position.Y - startGround.Y
	emitVFXPart(MIST_DUST_VFX, root.CFrame, nil, { GroundSnapDistance = MIST_DUST_GROUND_SNAP_STUDS })
	emitVanishBurst(mobModel, root)
	for _, soundId in MIST_JUMP_SOUND_IDS do
		playSoundAt(soundId, root.Position, nil, true)
	end
	Combat.MobFade.FireAll({ Mob = mobModel, Phase = "Out", Duration = SPIRIT_ORB_FADE_SECONDS })
	if not waitUnless(SPIRIT_ORB_FADE_SECONDS, cancelled) then
		Combat.MobFade.FireAll({ Mob = mobModel, Phase = "In", Duration = SPIRIT_ORB_FADE_SECONDS })
		return false
	end
	local look = root.CFrame.LookVector * Vector3.new(1, 0, 1)
	local facing = if look.Magnitude > 0.01 then look.Unit else Vector3.new(0, 0, -1)
	mobModel:PivotTo(CFrame.lookAt(arrival, arrival + facing) + Vector3.new(0, rootHeight, 0))
	Combat.MobFade.FireAll({ Mob = mobModel, Phase = "In", Duration = SPIRIT_ORB_FADE_SECONDS })
	emitVFXPart(MIST_LANDING_VFX, CFrame.new(arrival + Vector3.new(0, MIST_LANDING_LIFT, 0)))
	emitVFXPart(MIST_DUST_VFX, CFrame.new(arrival + Vector3.new(0, rootHeight, 0)), nil, {
		GroundSnapDistance = MIST_DUST_GROUND_SNAP_STUDS,
	})
	for _, soundId in MIST_LANDING_SOUND_IDS do
		playSoundAt(soundId, arrival + Vector3.new(0, rootHeight, 0))
	end
	return true
end

-- PUPPET THEATER (2026-12-20, the user's design): his gimmick, at the
-- health marks MobData gives. He vanishes and reappears at the arena's
-- centre, IMMUNE (an InvulnerabilityService "Combat" window: the white
-- outline shows and a hit on him says "Invulnerable!"), channelling (the
-- Beast's charge stream on the floor round him, red). `count` puppets
-- drop in round him (one more than the party, `minCount` to `maxCount`),
-- each tied to his hands by a red chain. A puppet's chain snaps as it
-- falls; when the last one falls the channel ends, "Strings Cut!", and he
-- can be hit again. No timer. Blocks for the whole Theater.
--
-- config: radius, puppetName, minCount, maxCount, dropDamage,
-- windUpDuration, hitFrameDuration
function MobService.RunPuppetTheater(self: typeof(MobService), mobModel: Model, config: any)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	local room = roomOf(mobModel)
	if not root or not humanoid or not room then
		return
	end
	local function gone(): boolean
		return not mobModel.Parent or humanoid.Health <= 0
	end

	-- To the centre.
	local arenaCFrame = arenaOf(mobModel)
	if arenaCFrame then
		local centre = floorUnder(arenaCFrame.Position + Vector3.new(0, 6, 0)) or arenaCFrame.Position
		if not blinkTo(mobModel, root, centre, gone) then
			return
		end
	end

	-- Immune, channelling.
	local InvulnerabilityService = require(ServerScriptService.Services.InvulnerabilityService) :: any
	local window = InvulnerabilityService:OpenWindow(mobModel, "Combat")
	local ground = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	local stopChannel = startChargeStream(
		SPIRIT_ORB_CHARGE_FLOOR_VFX,
		CFrame.new(ground + Vector3.new(0, SPIRIT_ORB_CHARGE_FLOOR_STUDS * PUPPET_CHANNEL_STREAM_SCALE, 0)),
		PUPPET_CHANNEL_STREAM_SCALE,
		PUPPET_CHANNEL_STREAM_RATE_SCALE,
		PUPPET_CHANNEL_TINT
	)
	announceOver(root, PUPPET_THEATER_HINT)

	-- The puppets drop in, evenly round him from a random start.
	local hand = handOf(root)
	local count = math.clamp(partySize() + 1, config.minCount, config.maxCount)
	local spawner = (require :: any)(ServerScriptService.Services.MobSpawnService)
	local chains: { [Model]: Beam } = {}
	local puppets: { Model } = {}
	local pending = 0
	local startAngle = math.random() * math.pi * 2
	for index = 1, count do
		local angle = startAngle + (index - 1) / count * math.pi * 2
		local spot = root.Position + Vector3.new(math.cos(angle), 0, math.sin(angle)) * config.radius
		local landing = floorUnder(spot + Vector3.new(0, 6, 0)) or floorUnder(spot)
		if not landing then
			continue
		end
		local at = landing :: Vector3
		pending += 1
		task.spawn(self.SpawnHitbox, self, mobModel, {
			hitbox = { shape = "circle", size = Vector3.new(PUPPET_DROP_RADIUS * 2, 0, PUPPET_DROP_RADIUS * 2) },
			cframe = CFrame.new(at),
			damage = config.dropDamage,
			canRagdoll = false,
			windUpDuration = config.windUpDuration,
			hitFrameDuration = config.hitFrameDuration,
			rangedTelegraph = true,
			onHitStart = function()
				pending -= 1
				if gone() then
					return
				end
				emitVFXPart(MIST_LANDING_VFX, CFrame.new(at + Vector3.new(0, MIST_LANDING_LIFT, 0)))
				for _, soundId in MIST_LANDING_SOUND_IDS do
					playSoundAt(soundId, at)
				end
				local puppet = spawner:SpawnNamedMobAt(room, config.puppetName, at + Vector3.new(0, 3, 0))
				if puppet then
					table.insert(puppets, puppet)
					local chain = tieChain(hand, puppet)
					if chain then
						chains[puppet] = chain
					end
				end
			end,
		})
	end

	-- Until every puppet has fallen (or he is gone, or none could land).
	local landBy = GameClock.Now() + config.windUpDuration + config.hitFrameDuration + 1
	while not gone() do
		GameClock.Wait(PUPPET_THEATER_POLL_SECONDS)
		local standing = 0
		for _, puppet in puppets do
			if puppetStands(puppet) then
				standing += 1
			elseif chains[puppet] then
				snapChain(chains[puppet])
				chains[puppet] = nil
			end
		end
		if standing == 0 and (pending <= 0 or GameClock.Now() > landBy) then
			break
		end
	end

	-- The strings are cut.
	for puppet, chain in chains do
		snapChain(chain)
		chains[puppet] = nil
		if gone() then
			local puppetHumanoid = puppet:FindFirstChildOfClass("Humanoid")
			if puppetHumanoid then
				puppetHumanoid.Health = 0
			end
		end
	end
	stopChannel()
	InvulnerabilityService:CloseWindow(window)
	if not gone() then
		emitVanishBurst(mobModel, root)
		announceOver(root, PUPPET_THEATER_BROKEN)
	end
end

-- Turns a rooted mob (its `root`) towards the player nearest it, at most
-- `degreesPerSecond`, until the returned stop is called.
local function trackNearest(root: BasePart, degreesPerSecond: number): () -> ()
	local connection = RunService.Heartbeat:Connect(function(deltaTime: number)
		if not root.Parent then
			return
		end
		local nearest: Vector3? = nil
		local nearestDistance = math.huge
		for _, alive in alivePlayers() do
			local distance = (alive.root.Position - root.Position).Magnitude
			if distance < nearestDistance then
				nearest, nearestDistance = alive.root.Position, distance
			end
		end
		if not nearest then
			return
		end
		local want = ((nearest :: Vector3) - root.Position) * Vector3.new(1, 0, 1)
		local look = root.CFrame.LookVector * Vector3.new(1, 0, 1)
		if want.Magnitude < 0.1 or look.Magnitude < 0.01 then
			return
		end
		local current = math.atan2(-look.X, -look.Z)
		local target = math.atan2(-want.X, -want.Z)
		local delta = (target - current + math.pi) % (math.pi * 2) - math.pi
		local step = math.rad(degreesPerSecond) * deltaTime
		local yaw = current + math.clamp(delta, -step, step)
		root.CFrame = CFrame.new(root.Position) * CFrame.fromEulerAnglesYXZ(0, yaw, 0)
	end)
	return function()
		connection:Disconnect()
	end
end

-- SENBON STORM (2026-12-20, the user's design): he plants his feet and
-- fires `hits` volleys of needles down a cone WELDED to his front: each
-- volley's telegraph rides on him and turns as he does (SpawnHitbox
-- `follow` on the mob itself), and he turns towards the nearest player at
-- `turnDegreesPerSecond` the whole time. Each volley tweens its own cone,
-- like any hitbox. Blocks until the last volley is over.
--
-- config: hits, angle, radius, damage, windUpDuration, hitFrameDuration,
-- turnDegreesPerSecond
function MobService.RunSenbonStorm(self: typeof(MobService), mobModel: Model, config: any)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	if not root or not humanoid then
		return
	end
	local stopTurning = trackNearest(root, config.turnDegreesPerSecond)
	for _ = 1, config.hits do
		if not mobModel.Parent or humanoid.Health <= 0 or mobModel:GetAttribute("AttackInterrupted") == true then
			break
		end
		local ground = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
		self:SpawnHitbox(mobModel, {
			hitbox = { shape = "cone", size = Vector3.new(config.angle, 0, config.radius) },
			cframe = CFrame.new(ground) * root.CFrame.Rotation,
			follow = mobModel,
			followLockSeconds = 0,
			damage = config.damage,
			canRagdoll = false,
			windUpDuration = config.windUpDuration,
			hitFrameDuration = config.hitFrameDuration,
			rangedTelegraph = true,
			soundId = SENBON_SOUND_ID,
		})
	end
	stopTurning()
end

-- Lights a red rune sign on the floor at `ground` for `seconds`.
local function runeSign(ground: Vector3, seconds: number)
	local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
	local vfx = gameAssets and gameAssets:FindFirstChild("VFX")
	local folder = vfx and vfx:FindFirstChild(SUMMON_SIGN_VFX)
	local model = folder and folder:FindFirstChild("Model")
	if not model or not model:IsA("Model") then
		return
	end
	local sign = model:Clone()
	sign:ScaleTo(sign:GetScale() * SUMMON_SIGN_SCALE)
	local main: Attachment? = nil
	for _, descendant in sign:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.Anchored = true
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
		elseif descendant:IsA("ParticleEmitter") or descendant:IsA("Beam") then
			descendant.Color = ColorSequence.new(SUMMON_SIGN_TINT)
		elseif descendant:IsA("Attachment") and descendant.Name == "Main" then
			main = descendant
		end
	end
	local lift = SUMMON_SIGN_FLOOR_LIFT - (if main then main.Position.Y else 0)
	sign:PivotTo(CFrame.new(ground + Vector3.new(0, lift, 0)))
	local ignoreInstances = workspace:FindFirstChild("IgnoreInstances")
	sign.Parent = (ignoreInstances and ignoreInstances:FindFirstChild("ArcaneSpells")) or workspace
	for _, descendant in sign:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			descendant:Emit(1)
		end
	end
	GameClock.Delay(seconds, function()
		for _, descendant in sign:GetDescendants() do
			if descendant:IsA("ParticleEmitter") or descendant:IsA("Beam") then
				descendant.Enabled = false
			end
		end
	end)
	GameClock.Debris(sign, seconds + SUMMON_SIGN_LINGER_SECONDS)
end

-- Each boss's living summons (weak keys).
local summonedBy: { [Model]: { Model } } = setmetatable({}, { __mode = "k" }) :: any

-- SUMMON (2026-12-20, the user's design): a red rune sign opens on the
-- floor near each player in turn and, `signSeconds` later, a mob from the
-- floor's own pool fades in on it (MobSpawnService.SpawnMobsAt; every mob
-- fades in as it spawns). `perCastBase` + one per player a cast (at most
-- `perCastMax`), never more than `aliveBase` + `alivePerPlayer` per player
-- of his alive at once (at most `aliveMax`). Blocks through the signs.
--
-- config: perCastBase, perCastMax, aliveBase, alivePerPlayer, aliveMax,
-- signSeconds
function MobService.RunSummon(_self: typeof(MobService), mobModel: Model, config: any)
	local root = getRoot(mobModel)
	local room = roomOf(mobModel)
	if not root or not room then
		return
	end
	local living: { Model } = {}
	local before: { Model } = summonedBy[mobModel] or {}
	for _, mob in before do
		if puppetStands(mob) then
			table.insert(living, mob)
		end
	end
	summonedBy[mobModel] = living
	local party = partySize()
	local cap = math.min(config.aliveBase + config.alivePerPlayer * party, config.aliveMax)
	local wanted = math.min(config.perCastBase + party, config.perCastMax, cap - #living)
	if wanted <= 0 then
		return
	end
	local players = alivePlayers()
	local spots: { Vector3 } = {}
	for index = 1, wanted do
		local anchor = if #players > 0 then players[(index - 1) % #players + 1].root.Position else root.Position
		for _ = 1, SUMMON_SPOT_TRIES do
			local angle = math.random() * math.pi * 2
			local distance = SUMMON_SPOT_MIN_STUDS + math.random() * (SUMMON_SPOT_MAX_STUDS - SUMMON_SPOT_MIN_STUDS)
			local spot = anchor + Vector3.new(math.cos(angle), 0, math.sin(angle)) * distance
			local ground = floorUnder(spot + Vector3.new(0, 6, 0))
			if ground then
				table.insert(spots, ground)
				break
			end
		end
	end
	for _, spot in spots do
		runeSign(spot, config.signSeconds)
	end
	GameClock.Wait(config.signSeconds)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	if not mobModel.Parent or not humanoid or humanoid.Health <= 0 then
		return
	end
	local spawner = (require :: any)(ServerScriptService.Services.MobSpawnService)
	for _, spot in spots do
		for _, mob in spawner:SpawnMobsAt(room, spot, 1) do
			table.insert(living, mob)
		end
	end
end

-- ENEMIES IN A BOSS FIGHT (2026-12-26, the user's design: relics that
-- work on Takedowns did nothing against a boss alone, but the old timed
-- waves pulled the fight off him). ON A CLOCK since later that day (the
-- user's call; at 75 / 50 / 25% of his health before): a small group of
-- the floor's own enemies, at their normal strength, comes in
-- BOSS_ADD_FIRST_SECONDS after the fight goes live (the intro cutscene
-- over) and again every BOSS_ADD_EVERY_SECONDS, on the game clock. They
-- spawn at the room's SpawnPoints attachments, exactly as a combat
-- room's enemies do (every boss and miniboss room prefab has six). A
-- group is BOSS_ADD_BASE + one per player (BOSS_ADD_MAX at most), so the
-- COUNT follows the party and the STRENGTH the difficulty; a new group
-- only tops the last one back up to that, so they never pile up. He does
-- not cast it: his own moves go on. They drop Orbs and count as
-- Takedowns, but roll no gear (Attributes.NoGearDrop), and go with him
-- when he dies (EncounterService despawns the room). NONE COME ONCE HE
-- IS DEAD: the spawner asks before each one (a group half spawned as he
-- fell used to finish arriving after the room was cleared).
local BOSS_ADD_FIRST_SECONDS = 5
local BOSS_ADD_EVERY_SECONDS = 60
local BOSS_ADD_BASE = 1
local BOSS_ADD_MAX = 5

local bossAdds: { [Model]: { Model } } = setmetatable({}, { __mode = "k" }) :: any

-- Called by EncounterService as a boss's or miniboss's fight goes live.
-- Once per boss; runs until he is dead or gone.
function MobService.StartBossAdds(_self: typeof(MobService), mobModel: Model)
	if bossAdds[mobModel] or not puppetStands(mobModel) then
		return
	end
	local living: { Model } = {}
	bossAdds[mobModel] = living
	local function bossStands(): boolean
		return puppetStands(mobModel)
	end
	task.spawn(function()
		GameClock.Wait(BOSS_ADD_FIRST_SECONDS)
		while bossStands() do
			local room = roomOf(mobModel)
			if not room then
				return
			end
			for index = #living, 1, -1 do
				if not puppetStands(living[index]) then
					table.remove(living, index)
				end
			end
			local wanted = math.min(BOSS_ADD_BASE + partySize(), BOSS_ADD_MAX) - #living
			if wanted > 0 then
				local spawner = (require :: any)(ServerScriptService.Services.MobSpawnService)
				for _, mob in spawner:SpawnAddsAtSpawnPoints(room, wanted, bossStands) do
					mob:SetAttribute(Attributes.NoGearDrop, true)
					table.insert(living, mob)
				end
			end
			GameClock.Wait(BOSS_ADD_EVERY_SECONDS)
		end
	end)
end

-- CHAKRA PULSE (2026-12-20, the user's pick): `pulses` waves roll out
-- from him one after another, `pulseGap` apart. Each is `bands` rings
-- `bandWidth` wide, the next ring out `bandStep` seconds after the last,
-- so the warning and the hit run outwards: get outside it, or roll
-- through it. The Beast's Closing Rings' sounds on each wave.
--
-- config: pulses, bands, bandWidth, bandStep, pulseGap, damage,
-- windUpDuration, hitFrameDuration
function MobService.RunChakraPulse(self: typeof(MobService), mobModel: Model, config: any)
	local root = getRoot(mobModel)
	local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
	if not root or not humanoid then
		return
	end
	local ground = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	local width: number = config.bandWidth
	for pulse = 1, config.pulses do
		for band = 1, config.bands do
			if not mobModel.Parent or humanoid.Health <= 0 or mobModel:GetAttribute("AttackInterrupted") == true then
				return
			end
			task.spawn(self.SpawnHitbox, self, mobModel, {
				hitbox = {
					shape = "circle",
					size = Vector3.new(band * width * 2, (band - 1) * width * 2, band * width * 2),
				},
				cframe = CFrame.new(ground),
				damage = config.damage,
				canRagdoll = false,
				windUpDuration = config.windUpDuration,
				hitFrameDuration = config.hitFrameDuration,
				rangedTelegraph = true,
				sweepFrom = ground,
				onHitStart = if band == 1
					then function()
						local pitch = MOB_SOUND_PITCH_MIN + math.random() * (MOB_SOUND_PITCH_MAX - MOB_SOUND_PITCH_MIN)
						for _, soundId in CLOSING_RINGS_SOUND_IDS do
							playSoundAt(soundId, ground, pitch)
						end
					end
					else nil,
			})
			GameClock.Wait(config.bandStep)
		end
		if pulse < config.pulses then
			GameClock.Wait(config.pulseGap)
		end
	end
	-- The last ring lands before he moves on.
	GameClock.Wait(config.windUpDuration + config.hitFrameDuration)
end

-- PUPPET CLONES (2026-12-20, the user's pick): `count` copies of him
-- (`cloneName`, a MobData row on his rig) appear in a puff of dust either
-- side of his target, and he and every copy fire the Senbon Storm at
-- once. One hit pops a copy (dust, gone, its cone with it). Whatever is
-- left vanishes once the storm is over. Blocks for the storm.
--
-- config: count, cloneName, spreadDegrees, appearSeconds, senbon (the
-- Senbon Storm's config)
function MobService.RunPuppetClones(self: typeof(MobService), mobModel: Model, target: Model, config: any)
	local root = getRoot(mobModel)
	local room = roomOf(mobModel)
	local targetRoot = getRoot(target)
	if not root or not room or not targetRoot then
		return
	end
	local spawner = (require :: any)(ServerScriptService.Services.MobSpawnService)
	local offset = (root.Position - targetRoot.Position) * Vector3.new(1, 0, 1)
	if offset.Magnitude < 1 then
		offset = Vector3.new(0, 0, 15)
	end
	local clones: { Model } = {}
	local function pop(clone: Model)
		local cloneRoot = getRoot(clone)
		if cloneRoot and clone.Parent then
			emitVFXPart(MIST_DUST_VFX, cloneRoot.CFrame, nil, { GroundSnapDistance = MIST_DUST_GROUND_SNAP_STUDS })
			emitVanishBurst(clone, cloneRoot)
		end
		clone:SetAttribute("AttackInterrupted", true)
		GameClock.Debris(clone, 0.05)
	end
	for index = 1, config.count do
		-- Spread evenly round the target, starting either side of him.
		local turn = math.rad(config.spreadDegrees) * (if index % 2 == 1 then 1 else -1) * math.ceil(index / 2)
		local spot = targetRoot.Position + (CFrame.fromEulerAnglesYXZ(0, turn, 0) * offset)
		local ground = floorUnder(spot + Vector3.new(0, 6, 0))
		if not ground then
			continue
		end
		emitVFXPart(MIST_DUST_VFX, CFrame.new(ground + Vector3.new(0, 3, 0)), nil, {
			GroundSnapDistance = MIST_DUST_GROUND_SNAP_STUDS,
		})
		local clone = spawner:SpawnNamedMobAt(room, config.cloneName, ground + Vector3.new(0, 3, 0))
		if clone then
			table.insert(clones, clone)
		end
	end
	for _, soundId in MIST_JUMP_SOUND_IDS do
		playSoundAt(soundId, targetRoot.Position, nil, true)
	end
	-- They fade in, then all fire together. One hit pops a copy from here
	-- on (armed only now: a spawning mob's health is set and scaled as it
	-- appears, which is no hit).
	GameClock.Wait(config.appearSeconds)
	for _, clone in clones do
		local cloneHumanoid = clone:FindFirstChildOfClass("Humanoid")
		if cloneHumanoid then
			cloneHumanoid.HealthChanged:Connect(function(health: number)
				if health < cloneHumanoid.MaxHealth and clone.Parent then
					pop(clone)
				end
			end)
		end
	end
	for _, clone in clones do
		if clone.Parent then
			local cloneRoot = getRoot(clone)
			if cloneRoot then
				cloneRoot.CFrame = CFrame.lookAt(
					cloneRoot.Position,
					Vector3.new(targetRoot.Position.X, cloneRoot.Position.Y, targetRoot.Position.Z)
				)
			end
			task.spawn(self.RunSenbonStorm, self, clone, config.senbon)
		end
	end
	self:RunSenbonStorm(mobModel, config.senbon)
	for _, clone in clones do
		if clone.Parent then
			pop(clone)
		end
	end
end

--[ Ranged attack pipeline ]--

-- Called by MobBase at WIND-UP END for kind="ranged" attacks. Owns:
--   1. Generates a castUuid + registers the pending cast (target,
--      damage, canRagdoll, hitRadius) so the impact callback below
--      can validate against the registry.
--   2. Fires OnReplicateMobRangedAttack to all clients with the
--      projectile name, origin CFrame, target position (fire-and-
--      forget aim), and projectile physics config (speed, lifetime,
--      hitRadius).
--   3. Schedules a task.delay(projectileLifetime + grace) safety to
--      clean up the registry entry if no impact callback ever fires.
--
-- Returns the castUuid (mostly for testing / diagnostics).
function MobService.FireMobRangedAttack(self: typeof(MobService), mobModel: Model, target: Player, attack): string?
	if not mobModel.Parent or not target or not target.Parent then
		return nil
	end
	local targetHRP = getRoot.fromPlayer(target)
	if not targetHRP then
		return nil
	end
	local mobRoot = getRoot(mobModel)
	if not mobRoot then
		return nil
	end

	local castUuid = HttpService:GenerateGUID(false)
	local expireToken = {}

	self._pendingRangedCasts[castUuid] = {
		mob = mobModel,
		target = target,
		damage = (attack.damage :: number) * damageMultiplier(mobModel),
		canRagdoll = attack.canRagdoll,
		hitRadius = attack.hitRadius or 4,
		explosionRadius = attack.explosionRadius or 10,
		expireToken = expireToken,
		-- For a reflection (_reflectProjectile).
		projectileName = attack.projectileName,
		speed = attack.projectileSpeed or 40,
	}

	-- Stale-cast cleanup: if the impact callback never arrives (player
	-- left, projectile despawned via lifetime, packet lost), clear the
	-- registry entry so the table doesn't accumulate.
	local lifetime = attack.projectileLifetime or 2
	GameClock.Delay(lifetime + PROJECTILE_REGISTRY_EXPIRE_GRACE, function()
		local entry = self._pendingRangedCasts[castUuid]
		if entry and entry.expireToken == expireToken then
			self._pendingRangedCasts[castUuid] = nil
		end
	end)

	-- Resolve muzzle origin (mob-relative CFrame from per-attack function).
	local originCFrame = attack.muzzleOffset and attack.muzzleOffset(mobModel) or mobRoot.CFrame

	-- Aim point: straight ahead along the MOB's facing at cast time —
	-- NOT the target's position. The mob rotated to face the target
	-- before its windup (MobBase:_runRangedSwing), so the projectile
	-- flies where the mob is pointing; moving out of its facing line
	-- during the windup is the dodge counterplay. Flattened to the
	-- muzzle's height so shots fly level.
	local facing = mobRoot.CFrame.LookVector
	local flatFacing = Vector3.new(facing.X, 0, facing.Z)
	flatFacing = if flatFacing.Magnitude > 0.001 then flatFacing.Unit else Vector3.zAxis
	local travelDistance = (attack.projectileSpeed or 40) * lifetime
	local targetPosition = originCFrame.Position + flatFacing * travelDistance

	-- THE SERVER FLIES THE SHOT TOO (2026-12-02, the security pass; it only
	-- did for Shadow Clones before). The same straight line, step by step:
	--   * what it knows of the flight is kept on the cast, so a client's
	--     report can be checked against it (projectileNear);
	--   * a wall ends it;
	--   * a Shadow Clone it reaches takes it (2026-11-07);
	--   * the BACKSTOP: when the shot has sat on its target for
	--     PROJECTILE_BACKSTOP_SECONDS and the target's client has said
	--     nothing, the server lands the hit itself. Whether a shot hit was
	--     the target client's word alone before: a client that never
	--     reported was never hit. An honest client reports first, so it
	--     still plays as its own screen showed.
	local clonesService = Blitz.OptionalService("ShadowCloneService")
	local hitRadius: number = attack.hitRadius or 4
	local reach = hitRadius + CLONE_SHOT_REACH
	local speed = math.max(attack.projectileSpeed or 40, 1)
	local origin = originCFrame.Position
	local startedAt = GameClock.Now()
	local flight = self._pendingRangedCasts[castUuid]
	flight.origin = origin
	flight.direction = flatFacing
	flight.startedAt = startedAt
	flight.travelDistance = travelDistance
	local wallParams = RaycastParams.new()
	wallParams.FilterType = Enum.RaycastFilterType.Include
	wallParams.FilterDescendantsInstances = { workspace.IgnoreInstances.Map.DungeonRooms }
	task.spawn(function()
		local flown = 0
		local onTargetSince: number? = nil
		while true do
			GameClock.Wait(CLONE_SHOT_STEP)
			local entry = self._pendingRangedCasts[castUuid]
			-- Spent (it hit the player, or expired): nothing left to fly.
			if not entry or entry.expireToken ~= expireToken then
				return
			end
			local now = GameClock.Now()
			local travelled = math.min((now - startedAt) * speed, travelDistance)
			local shotAt = origin + flatFacing * travelled
			-- A wall: the cast is over (every client stops its copy there too).
			-- Not within PROJECTILE_MUZZLE_CLEARANCE_STUDS of the muzzle, where
			-- the clients' copies ignore walls as well (a mob casting from
			-- against one).
			if
				travelled > flown
				and travelled > PROJECTILE_MUZZLE_CLEARANCE_STUDS
				and workspace:Raycast(origin + flatFacing * flown, flatFacing * (travelled - flown), wallParams)
			then
				self._pendingRangedCasts[castUuid] = nil
				Combat.MobProjectileDespawn.FireAll(castUuid)
				return
			end
			flown = travelled
			if clonesService then
				for _, clone in clonesService:GetClones() do
					if not clone.alive then
						continue
					end
					local offset = clone.root.Position - shotAt
					if Vector3.new(offset.X, 0, offset.Z).Magnitude <= reach then
						self._pendingRangedCasts[castUuid] = nil
						clonesService:HitClone(clone.model)
						Combat.MobProjectileDespawn.FireAll(castUuid)
						return
					end
				end
			end
			-- The backstop (see above). Tighter than the real radius, and a
			-- dodging target is left to its own report (the perfect dodge).
			local targetRoot = getRoot.fromPlayer(entry.target)
			local targetCharacter = entry.target.Character
			local overlapping = false
			if targetRoot and targetCharacter and targetCharacter:GetAttribute(Attributes.IsDodging) ~= true then
				local offset = targetRoot.Position - shotAt
				overlapping = math.abs(offset.Y) <= PROJECTILE_BACKSTOP_HEIGHT_STUDS
					and Vector3.new(offset.X, 0, offset.Z).Magnitude
						<= math.max(hitRadius - PROJECTILE_BACKSTOP_TIGHTEN_STUDS, PROJECTILE_BACKSTOP_MIN_STUDS)
			end
			if overlapping then
				local since = onTargetSince or now
				onTargetSince = since
				if now - since >= PROJECTILE_BACKSTOP_SECONDS then
					self:_onMobProjectileHit(entry.target, castUuid, CFrame.new(shotAt), true)
					return
				end
			else
				onTargetSince = nil
			end
			if travelled >= travelDistance then
				return
			end
		end
	end)

	-- Its cast sound (MobData `castSoundId`), where the shot leaves.
	-- `castSoundDelay`: that long after the shot (after its burst's own sound).
	if attack.castSoundId then
		local castAt = originCFrame.Position
		GameClock.Delay(attack.castSoundDelay or 0, function()
			playSoundAt(attack.castSoundId, castAt, nil, nil, attack.castSoundVolume)
		end)
	end
	-- ... and its cast burst (MobData `castVFX`, a GameAssets.VFX prefab;
	-- `castVFXScale` its size), facing the way the shot goes.
	if attack.castVFX then
		emitVFXPart(attack.castVFX, CFrame.lookAt(origin, origin + flatFacing), nil, {
			Scale = attack.castVFXScale or 1,
			MaxParticleSize = HIT_VFX_MAX_PARTICLE_STUDS,
		})
		-- The burst's own sound (`castVFXSoundId`), with it.
		if attack.castVFXSoundId then
			playSoundAt(attack.castVFXSoundId, origin)
		end
	end

	Combat.MobRangedAttack.FireAll({
		Mob = mobModel,
		ProjectileName = attack.projectileName,
		OriginCFrame = originCFrame,
		TargetPosition = targetPosition,
		CastUuid = castUuid,
		Speed = attack.projectileSpeed,
		Lifetime = lifetime,
		HitRadius = attack.hitRadius or 4,
		ExplosionRadius = attack.explosionRadius or 10,
	})

	return castUuid
end

-- Client → server impact report. Mirrors VFXService:OnVFXHitboxRequested
-- in shape: the client that detected the impact tells the server WHERE
-- the projectile landed, and the server runs the physics query +
-- applies damage. Server-authoritative for damage, smooth for visuals.
--
-- Validation:
--   1. castUuid must be in _pendingRangedCasts (anti-replay).
--   2. player must match the registered target (anti-spoof — only the
--      targeted player can report their own hit).
--   3. mob must still exist (defensive — registered cast outlived its mob).
--
-- After damage applies, the registry entry is cleared so a second
-- callback for the same uuid is a no-op.
-- Is `position` where the server has this cast's shot, give or take a
-- client's latency? The server flies every shot (FireMobRangedAttack):
-- along its line the place may be anywhere the shot has been, or up to
-- PROJECTILE_REPORT_LEAD_SECONDS ahead of it; across the line, within the
-- shot's radius plus PROJECTILE_REPORT_SLACK_STUDS.
local function projectileNear(entry: any, position: Vector3): boolean
	local origin: Vector3? = entry.origin
	local direction: Vector3? = entry.direction
	if not origin or not direction then
		return false
	end
	local speed = math.max(entry.speed or 40, 1)
	local travelled = math.min((GameClock.Now() - entry.startedAt) * speed, entry.travelDistance)
	local offset = (position - origin) * Vector3.new(1, 0, 1)
	local along = offset:Dot(direction)
	local across = (offset - direction * along).Magnitude
	return across <= (entry.hitRadius or 4) + PROJECTILE_REPORT_SLACK_STUDS
		and along >= -PROJECTILE_REPORT_SLACK_STUDS
		and along <= travelled + speed * PROJECTILE_REPORT_LEAD_SECONDS + PROJECTILE_REPORT_SLACK_STUDS
end

-- Client → server perfect-dodge notification. Fired by the projectile
-- client module when the local player is in their dodge i-frames at the
-- moment the projectile would have overlapped them. Unlike
-- OnMobProjectileHitRequested below, this does NOT clear the registry
-- entry — the client lets the projectile keep flying through the
-- dodged player, so a subsequent real impact on the same cast (player
-- re-enters the path after i-frames end, or a different overlap point)
-- still triggers damage.
--
-- Side effects fired here mirror the melee perfect-dodge path
-- (MobService._runHitDetection lines ~213-215):
--   * Experimental Jetpack relic procs via RelicService.
--   * Server-side TextIndicator broadcast (so other players see the
--     "Perfect Dodge!" floater, not just the local client).
--
-- Anti-spoof: same as OnMobProjectileHitRequested — cast must exist,
-- caller must be the registered target, AND the character must
-- actually have the IsDodging attribute server-side. The IsDodging
-- check closes the obvious exploit of spamming this signal to proc
-- Jetpack without a dodge.
-- Combat.MobProjectilePerfectDodged handler (was a client-callable method).
function MobService._onMobProjectilePerfectDodged(self: typeof(MobService), player: Player, castUuid: string)
	local registry = self._pendingRangedCasts
	local entry = registry[castUuid]
	if not entry then
		return -- expired or never existed
	end
	if player ~= entry.target then
		return
	end

	local character = player.Character
	if not character then
		return
	end
	-- The shot must actually be ON them (2026-12-02): any roll while a cast
	-- aimed at them was in the air, however far off, used to count as a
	-- perfect dodge of it (a free relic proc per roll).
	local dodgerRoot = getRoot.fromPlayer(player)
	if not dodgerRoot or not projectileNear(entry, dodgerRoot.Position) then
		return
	end
	if character:GetAttribute(Attributes.IsDodging) ~= true then
		-- Client claimed a dodge but server doesn't see one. Drop the
		-- signal — Jetpack:Invoke would also no-op via its own guards,
		-- but we don't want to pay the cost of a relic-registry lookup
		-- on a spammed packet.
		return
	end

	-- Same credit as the melee branch: once per roll (_creditPerfectDodge).
	self:_creditPerfectDodge(player, nil)
	-- Intentionally do NOT clear registry[castUuid] — the projectile
	-- keeps flying client-side; the registry needs to stay alive so
	-- a real impact later in the projectile's flight can apply damage.
	-- Natural cleanup happens via the lifetime task.delay in
	-- FireMobRangedAttack.
end

-- Sends a mob's projectile back toward it from where it reached `player`
-- (the Rotation's mark, 2026-12-01). It is a REAL projectile: the server
-- flies it in a straight, level line toward where the mob stood, and it
-- hits the FIRST mob it reaches (within REFLECT_HIT_RADIUS of its line;
-- any mob, not only the one that fired), stops on a wall, and dies out
-- after REFLECT_RANGE studs. The mob it hits takes the Rotation's
-- `reflectDamage` as a spell hit of the player's (VFXService's spell-hit
-- path, so Arcane Rank and the spell relics apply). Every client draws
-- the same shot (Combat.MobRangedAttack with Reflected set: it hits no
-- player) and is told the moment it ends.
-- (For its first hour it was a timed hit, not a projectile: the firing
-- mob took the damage when the trip's time was up, wherever it had gone
-- and whatever stood in the way.)
function MobService._reflectProjectile(
	_self: typeof(MobService),
	player: Player,
	entry: { [string]: any },
	hitCFrame: CFrame
)
	local mobModel: Model = entry.mob
	local mobRoot = getRoot(mobModel)
	if not mobRoot then
		return
	end
	local from = hitCFrame.Position
	local toMob = (mobRoot.Position - from) * Vector3.new(1, 0, 1)
	local direction = if toMob.Magnitude > 0.05 then toMob.Unit else Vector3.zAxis
	local speed = math.max(entry.speed or 40, 1)
	local castUuid = HttpService:GenerateGUID(false)
	Combat.MobRangedAttack.FireAll({
		Mob = mobModel,
		ProjectileName = entry.projectileName,
		OriginCFrame = CFrame.lookAt(from, from + direction),
		TargetPosition = from + direction * REFLECT_RANGE,
		CastUuid = castUuid,
		Speed = speed,
		Lifetime = REFLECT_RANGE / speed,
		HitRadius = entry.hitRadius,
		ExplosionRadius = 0,
		Reflected = true,
	})
	local head = player.Character and player.Character:FindFirstChild("Head")
	if head and head:IsA("BasePart") then
		TextIndicatorService:ShowIndicator(player, head, "Reflected!")
	end
	local data = ArcaneData[ROTATION_SPELL]
	local damage = data and data.reflectDamage
	if type(damage) ~= "number" or damage <= 0 then
		return
	end
	local card = table.clone(data)
	card.damage = damage
	card.knockbackStuds = data.reflectKnockbackStuds or 0
	local wallParams = RaycastParams.new()
	wallParams.FilterType = Enum.RaycastFilterType.Include
	wallParams.FilterDescendantsInstances = { workspace.IgnoreInstances.Map.DungeonRooms }
	local mobsFolder = workspace.IgnoreInstances:FindFirstChild("Mobs")
	task.spawn(function()
		local travelled = 0
		local last = GameClock.Now()
		while travelled < REFLECT_RANGE and player.Parent do
			GameClock.Wait(CLONE_SHOT_STEP)
			local now = GameClock.Now()
			local step = math.min(speed * (now - last), REFLECT_RANGE - travelled)
			last = now
			local at = from + direction * travelled
			if workspace:Raycast(at, direction * step, wallParams) then
				break
			end
			travelled += step
			at = from + direction * travelled
			-- The first living mob the shot has reached.
			local struck: Model? = nil
			local nearest = math.huge
			for _, model in if mobsFolder then mobsFolder:GetChildren() else {} do
				local humanoid = model:FindFirstChildOfClass("Humanoid")
				local root = model:FindFirstChild("HumanoidRootPart")
				if
					not model:IsA("Model")
					or not humanoid
					or humanoid.Health <= 0
					or not root
					or not root:IsA("BasePart")
				then
					continue
				end
				local offset = (root.Position - at) * Vector3.new(1, 0, 1)
				local gap = offset.Magnitude - root.Size.X / 2
				if gap <= REFLECT_HIT_RADIUS and gap < nearest then
					struck = model
					nearest = gap
				end
			end
			if struck then
				local vfxService = Blitz.OptionalService("VFXService")
				if vfxService then
					vfxService:_spellHit(struck, CFrame.new(at - direction * 2), player, ROTATION_SPELL, card)
				end
				break
			end
		end
		-- Over (a mob, a wall, or its range): every client's copy stops.
		Combat.MobProjectileDespawn.FireAll(castUuid)
	end)
end

-- Combat.MobProjectileHit handler (was a client-callable method).
function MobService._onMobProjectileHit(
	self: typeof(MobService),
	player: Player,
	castUuid: string,
	hitCFrame: CFrame,
	-- The server's own word (the backstop): not checked against itself.
	trusted: boolean?
)
	local registry = self._pendingRangedCasts
	local entry = registry[castUuid]
	if not entry then
		return -- expired or never existed
	end

	-- Anti-spoof: only the registered target can report this cast's hit.
	if player ~= entry.target then
		return
	end
	-- WHERE it says the shot landed must be where the server has the shot
	-- (2026-12-02). The place was taken on trust, and both the blast and a
	-- Rotation reflection are worked out from it: a client could report a
	-- hit across the room to step out of its own blast (and spend the
	-- cast), or to start a reflection beside the mob. A false report is
	-- dropped and the cast stays live for the backstop.
	if not trusted and (typeof(hitCFrame) ~= "CFrame" or not projectileNear(entry, hitCFrame.Position)) then
		return
	end

	-- Defensive: mob may have been killed/despawned before the impact
	-- callback arrived. Damage application would still work via
	-- DamageService but it's cleaner to skip rather than show a dead
	-- mob as the damage source.
	if not entry.mob or not entry.mob.Parent then
		registry[castUuid] = nil
		return
	end

	-- REFLECTED (2026-12-01): a player standing in an Eight Trigrams
	-- Rotation mark (anyone's: they carry its timed reduction while inside
	-- it) takes nothing from a projectile; it is sent back at the mob that
	-- fired it.
	if DamageService:HasTimedReduction(player, ROTATION_SPELL) then
		self:_reflectProjectile(player, entry, hitCFrame)
		Combat.MobProjectileDespawn.FireAll(castUuid)
		registry[castUuid] = nil
		return
	end

	-- Single-shot overlap check at the impact position (checked above
	-- against the server's own flight of the shot).
	local localOverlapParams = OverlapParams.new()
	localOverlapParams.FilterType = Enum.RaycastFilterType.Exclude
	localOverlapParams.FilterDescendantsInstances = { workspace.IgnoreInstances }

	if entry.explosionRadius and entry.explosionRadius > 0 then
		local parts = workspace:GetPartBoundsInRadius(hitCFrame.Position, entry.explosionRadius, localOverlapParams)
		for _, part in parts do
			local character = part:FindFirstAncestorWhichIsA("Model")
			if not character then
				continue
			end
			local humanoid = character:FindFirstChildOfClass("Humanoid")
			if not humanoid or humanoid.Health <= 0 then
				continue
			end
			local hitPlayer = Players:GetPlayerFromCharacter(character)
			if hitPlayer ~= entry.target then
				-- Only damage the registered target. Splash to other
				-- players would require a different attack design.
				continue
			end
			-- Dodge intercept matches the melee path's UX. Triggering
			-- the Experimental Jetpack relic here mirrors the melee
			-- path's `GetRelicActiveModule(..., "Jetpack")` call —
			-- without it the relic only procs on dodged melee swings
			-- and silently no-ops on dodged ranged casts, which QA
			-- caught: "Perfect Dodging the Wizard Fireball does not
			-- trigger Experimental Jetpack."
			if character:GetAttribute(Attributes.IsDodging) then
				-- Through the one credit path: relic fan-out (jetpack AND
				-- the burst) + floater, once per roll. This used to call
				-- the jetpack module directly and skip the burst.
				self:_creditPerfectDodge(hitPlayer, nil)
			else
				DamageService:PlayerTakeDamage(hitPlayer, entry.mob, entry.damage, entry.canRagdoll)
			end
			break -- only the registered target gets hit, no need to keep scanning
		end
	else
		local character = player.Character :: Model

		if character:GetAttribute(Attributes.IsDodging) then
			self:_creditPerfectDodge(player, nil)
		else
			DamageService:PlayerTakeDamage(player, entry.mob, entry.damage, entry.canRagdoll)
		end
	end

	-- Tell EVERY client this cast is over so their local copy despawns.
	--
	-- Each client simulates the projectile independently off the original
	-- FireAll — but only the targeted player's client can detect the hit
	-- (the others' loops treat every non-local character as passable, by
	-- design, so a teammate's body doesn't block a shot). Without this
	-- broadcast, the target saw the fireball vanish on impact while everyone
	-- else watched it sail straight through them and keep going until its
	-- 60s lifetime or a wall.
	--
	-- (THAT WAS THE RULE UNTIL 2026-12-03. The orb now flies on through its
	-- target on every screen, until a wall or its lifetime ends each
	-- client's copy: nobody is told to remove it here any more. A reflected
	-- shot, above, still is.)
	--
	-- Fired AFTER damage resolution so the despawn can't race the hit.
	--
	-- `self.Client`, NOT `self.Client`: this is a Client-table method,
	-- so `self` IS the Client table and has no `.Client` field. Server-side
	-- methods elsewhere in this file (FireMobRangedAttack et al.) can write
	-- `self.Client.X` because there `self` is the service — same expression,
	-- different meaning depending on which table the method hangs off. Note
	-- the `self._pendingRangedCasts` read at the top of this very
	-- function for the matching idiom.

	-- One impact per cast — clear the registry.
	registry[castUuid] = nil
end

--[ Lifecycle ]--

function MobService.Start(self: typeof(MobService))
	Players.PlayerRemoving:Connect(function(player: Player)
		self._perfectDodgeCredited[player] = nil
	end)

	Combat.MobProjectilePerfectDodged.On(function(player: Player, castUuid: string)
		self:_onMobProjectilePerfectDodged(player, castUuid)
	end)
	Combat.MobProjectileHit.On(function(player: Player, payload)
		self:_onMobProjectileHit(player, payload.CastUuid, payload.HitCFrame)
	end)
end

return MobService
