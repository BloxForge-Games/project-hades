--!strict
--[[
	Module: RelicGimmickFXController
	Description:
	Draws the relic GIMMICK effects (RelicGimmickService) on every client:
	the server sends one RelicNetwork.GimmickEffect per effect and owns
	every hit and position check; this only animates, on RenderStepped, so
	waves, shards and orbs move smoothly instead of stepping with server
	replication. StartTime (server clock) lets a late packet start part
	way through, in step with the server's own hit timing.

	The persistent ones are keyed by their caster and kept alive by the
	server re-sending them:
	  * the Ice Dragon Slayer's FROST WYRM, the Ice Dragon mesh
	    (GameAssets.VFX["Ice Dragon"], 2026-11-10; a neon ice cube before
	    and still the fallback when the asset is missing) that follows
	    its caster like a larger Spirit Companion (the same spring follow,
	    shoulder-to-shoulder drift and bob, on Heartbeat; 2026-10-30), fades
	    in and out and turns to face each FrostOrb it fires. Its orbs home
	    on their Target as the server's do;
	  * the Spartan Sword and Shield's ORBITING SHIELD, whose angle comes
	    from the server clock, so it sits where the server hits with it;
	  * the Korblox Ice Claws duo's SHELL, a translucent ice sphere around its
	    caster while they hold a Barrier.

	MELTED mobs (Fire Breathing Friend, Attributes.Melted) wear green fire
	while the attribute is set; that one is watched here, not sent.

	The 2026-10-30 relics (ranged and duo) are PROTOTYPE visuals: simple
	parts and the status emitters, to be replaced with authored VFX. The
	Earth rework (2026-11-01) adds the Horn's SHOCKWAVE disc and the
	Golem's QUAKE, which plays the authored Tremor rig (it was built on
	the server before).

	AUTHORED PREFABS (2026-11-26). The artist's effects live in
	GameAssets.VFX.RelicFX, one Model per effect, and replace the
	prototype parts wherever one exists: the Black Flame detonation, the
	Brew's puddle, the dragon's orb and the Fowl's shard (and their
	impacts), the Ban Hammer's landing, the Rot Eye and its laser, the
	Frost Zone and its pulses, the Flame Wave, the Bo Staff's crit, the
	Gloves' smash, the Golem's quake, Phoenix's eruption, the Horn's ring
	and the TNT blast. Each handler still draws its old parts when its
	prefab is missing (the assets are in the place file, not the repo).
	See "Authored prefabs" below for the prefab contract.

	See bfg-core/Network/Relic.blink (GimmickEffectPayload) for the kinds.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local ContentProvider = game:GetService("ContentProvider")
local SoundService = game:GetService("SoundService")

local RelicNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Relic)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local getRelicModelTemplate = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Relic.getRelicModelTemplate)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local SpiritCompanionData = require(ReplicatedStorage.Submodules.Core.Shared.Data.SpiritCompanionData)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local relicProcColors = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.relicProcColors)
local vfxBudget = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.vfxBudget)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local recolorSaturated = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.recolorSaturated)
local ChainLightningVFXController = require(script.Parent.ChainLightningVFXController)
local CameraShakeController = require(script.Parent.CameraShakeController)
local CameraShakePresets = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CameraShakePresets)
local RelicShotVFXController = require(script.Parent.RelicShotVFXController)

--[ Constants ]--

local FIRE_COLOR = Color3.fromRGB(255, 120, 35)
local ICE_COLOR = Color3.fromRGB(120, 210, 255)
local BOLT_COLOR = Color3.fromRGB(150, 210, 255)
local STONE_COLOR = Color3.fromRGB(150, 140, 120)
local GOLD_COLOR = Color3.fromRGB(255, 205, 80)
local BLACK_FLAME_COLOR = Color3.fromRGB(70, 35, 80)
local BAN_COLOR = Color3.fromRGB(255, 85, 85)
local PLASMA_COLOR = Color3.fromRGB(255, 120, 200)
local SHOCK_COLOR = Color3.fromRGB(185, 87, 255)
-- Zombie Bomb's Rot Eye (2026-11-10, PROTOTYPE until the artist's eye is
-- in): a purple ball with a green slit, and a purple / green laser.
local ROT_EYE_COLOR = Color3.fromRGB(150, 60, 230)
local ROT_EYE_SIZE = 2.2

-- The caster's relics, for the procs whose colour follows them
-- (relicProcColors: Death Venom's purple Poison, Coil Shocked's yellow
-- Shock; 2026-11-05).
local function relicsOf(caster: Player?): { [string]: number }?
	if not caster then
		return nil
	end
	local relicController = Blitz.OptionalController("RelicController")
	return relicController and relicController:GetRelicsFromUserId(caster.UserId)
end

local function toxicColorFor(caster: Player?): Color3
	return relicProcColors.poison(relicsOf(caster))
end

local function shockColorFor(caster: Player?): Color3
	return relicProcColors.shock(relicsOf(caster))
end

-- The bursts whose colour follows the caster's relics.
local CASTER_BURST_COLORS: { [string]: (Player?) -> Color3 } = {
	ShockBurst = shockColorFor,
}

local BURST_COLORS: { [string]: Color3 } = {
	FireBurst = FIRE_COLOR,
	FrostBurst = ICE_COLOR,
	BlackBurst = BLACK_FLAME_COLOR,
	-- 2026-10-30 prototypes.
	ShockBurst = SHOCK_COLOR,
	PlasmaNova = PLASMA_COLOR,
}
local BURST_SECONDS = 0.3

-- The travelling slashes.
local FLAME_WAVE_SIZE = Vector3.new(9, 0.6, 2.2)
local THUNDER_BLADE_SIZE = Vector3.new(8, 0.5, 1.4)
local SLASH_FADE_SECONDS = 0.2
-- Chance per frame of a stray spark around a Thunder Blade.
local THUNDER_SPARK_CHANCE = 0.35

-- Phoenix Dash embers.
local TRAIL_SPACING = 3
local TRAIL_DROP = 2.5

-- Lightning bolts: a white-hot core inside a wider blue glow, a fork or
-- two off the main line, and a flash where it lands.
-- The chain bolt (2026-11-01: thicker, brighter and about twice as long on
-- screen as the first cut, which read as a flicker). A bolt is drawn
-- BOLT_STROKES times with fresh jitter, BOLT_RESTRIKE_SECONDS apart, so
-- it crackles instead of flashing once; each stroke holds for
-- BOLT_HOLD_SECONDS before it fades over BOLT_FADE_SECONDS.
local BOLT_SEGMENTS = 6
local BOLT_JITTER = 0.9
-- Calmed again 2026-11-01 evening: two strokes, thinner, no forks.
local BOLT_STROKES = 2
local BOLT_RESTRIKE_SECONDS = 0.08
local BOLT_HOLD_SECONDS = 0.08
local BOLT_FADE_SECONDS = 0.22
local BOLT_CORE_COLOR = Color3.fromRGB(235, 248, 255)
-- Trimmed the same day: the first pass read as too much. No light.
local BOLT_CORE_THICKNESS = 0.18
local BOLT_GLOW_THICKNESS = 0.5
local BOLT_GLOW_TRANSPARENCY = 0.55
local BOLT_FORK_CHANCE = 0
local BOLT_FORKS = 1
local BOLT_FLASH_RADIUS = 1.4
-- Chain Lightning (Lightning Bolt Sword) is its own controller since
-- 2026-11-04 (ChainLightningVFXController: the pack's beam, shock and smoke).

-- Lobbed bubbles arc high. (Blizzard's ice shards home since 2026-11-05:
-- iceShard, flown from the Fowl's data like the server's.)
local ARC_HEIGHT = 6

-- Frost Wyrm: the cube and its fade. It follows like a Spirit Companion
-- WYRM_SCALE times the size (SpiritCompanionData's orbit, drift, spring
-- and bob), a touch lazier so it trails a run or a roll.
local WYRM_SIZE = Vector3.new(3, 3, 3)
local WYRM_TRANSPARENCY = 0.15
-- The authored dragon (GameAssets.VFX["Ice Dragon"], its first part):
-- faded in to this, and turned by this on top of the wyrm's facing in case
-- the mesh's nose is not on its -Z (set it if the dragon flies sideways).
local WYRM_MODEL_NAME = "Ice Dragon"
local WYRM_MODEL_TRANSPARENCY = 0
local WYRM_MODEL_ROTATION = CFrame.Angles(0, 0, 0)
local WYRM_FADE_SECONDS = 0.35
-- THE RIGGED DRAGON (2026-11-30): GameAssets.VFX.IceDragonRigged, the
-- user's ICE DRAGON model jointed in Studio (a Motor6D named "Joint" in
-- each part, its frame -Z the nose, +Y up, +X the dragon's right; the
-- anchored Root carries the rest). Used in place of the one-mesh dragon
-- when it is there. It is animated here, in code, by turning those joints
-- every frame (animateDragon):
--   THE FLYING IDLE  a steady wingbeat, each wing in three pieces that
--                    follow one another (shoulder, elbow, wrist) so the
--                    tips whip; the body lifts on each downstroke, the
--                    head stays level and looks about, the tail trails.
--   THE SHOT         as it fires an orb (frostOrb): the jaw snaps open,
--                    the head thrusts, the wings beat down hard and the
--                    body kicks back, then it settles over
--                    DRAGON_SHOT_SECONDS. The orb leaves from its Mouth.
local WYRM_RIG_NAME = "IceDragonRigged"
-- Wingbeats a second, and how far each piece swings either side of its
-- middle (degrees). The middle sits DRAGON_WING_DROOP below the model's
-- raised rest pose.
local DRAGON_FLAP_RATE = 1.5
local DRAGON_SHOULDER_SWING = 24
local DRAGON_ELBOW_SWING = 15
local DRAGON_WRIST_SWING = 11
local DRAGON_WING_DROOP = 10
-- How far behind the shoulder the elbow and the wrist run (radians).
local DRAGON_ELBOW_LAG = 0.7
local DRAGON_WRIST_LAG = 1.3
-- The body's lift on each downstroke (studs) and its nod (degrees).
local DRAGON_BODY_LIFT = 0.09
local DRAGON_BODY_NOD = 3
local DRAGON_TAIL_SWING = 7
local DRAGON_TAIL_SWAY = 9
local DRAGON_HEAD_LOOK = 5
-- The jaw hangs this far open at rest, breathing a little (degrees).
local DRAGON_JAW_REST = 4
-- The shot: how long it takes, how fast it snaps in, and its pose.
local DRAGON_SHOT_SECONDS = 0.55
local DRAGON_SHOT_SNAP_SECONDS = 0.14 -- 0.06 at first: a jolt
local DRAGON_SHOT_JAW = 34
local DRAGON_SHOT_HEAD = 12
local DRAGON_SHOT_WINGS = 34
local DRAGON_SHOT_KICK = 0.45
local DRAGON_SHOT_TAIL = 16
-- Particles its Mouth throws as it fires.
local DRAGON_SHOT_PUFF = 8
-- Its two wings, and which way each rolls about the nose to lift.
local DRAGON_SIDES = { { name = "Right", roll = 1 }, { name = "Left", roll = -1 } }
local WYRM_SCALE = 2
local WYRM_SMOOTH_TIME = 0.45
-- How long the wyrm keeps facing a shot before it turns back to your look.
-- 0.8 -> 1.6 -> 3.2 (2026-11-30): longer than the gap between shots
-- (2.5 s), so in a fight it stays turned to where it last fired and only
-- comes back to your look once the shooting stops. It flicked to the
-- enemy and straight back after every shot before. It keeps looking AT
-- THE SPOT it fired on (Wyrm.faceAt), not along a fixed direction, so
-- its facing follows as you carry it about.
local WYRM_FACE_SECONDS = 3.2
-- HOW IT TURNS (2026-11-30). Its facing is a damped swing, not a lerp: it
-- gathers speed, swings round and settles over about WYRM_TURN_SMOOTH_TIME
-- (the lerp started at full speed and stopped dead, a flick there and a
-- flick back). The rigged dragon's HEAD goes first: it looks at the
-- target at once (over DRAGON_HEAD_TURN_SMOOTH_TIME, up to
-- DRAGON_HEAD_TURN_MAX degrees off the body) and the body comes round
-- under it, so the head's turn fades as the body arrives.
-- Slower still (later that day; 0.45, 0.14 and 55 read as abrupt).
local WYRM_TURN_SMOOTH_TIME = 0.85
local DRAGON_HEAD_TURN_SMOOTH_TIME = 0.32
local DRAGON_HEAD_TURN_MAX = 40
local FROST_ORB_SIZE = 1.4
-- The orb bursts this close to its target's root, or after ORB_MAX_SECONDS
-- (the server's FrostOrb rules, RelicGimmickService/Frost).
local ORB_CONTACT_STUDS = 2.5
local ORB_MAX_SECONDS = 1.5
-- The companion's orbit centre (directly behind, at SHOULDER_OFFSET's
-- radius and height), scaled up.
local WYRM_ORBIT_BASE = Vector3.new(
	0,
	SpiritCompanionData.SHOULDER_OFFSET.Y,
	Vector3.new(SpiritCompanionData.SHOULDER_OFFSET.X, 0, SpiritCompanionData.SHOULDER_OFFSET.Z).Magnitude
) * WYRM_SCALE

-- Ban Hammer: the drop starts this high over the target, at this scale
-- of the relic's display model (3 until 2026-11-29).
local BAN_HAMMER_DROP_HEIGHT = 18
local BAN_HAMMER_SCALE = 3.75
-- It fades in over this share of the fall.
local BAN_HAMMER_FADE_IN_SHARE = 0.4
-- The landing: squashed to this share of its height and this much wider
-- over SQUASH_SECONDS, back over RECOVER_SECONDS, held, then faded out.
local BAN_HAMMER_SQUASH_HEIGHT = 0.6
local BAN_HAMMER_SQUASH_WIDTH = 1.3
local BAN_HAMMER_SQUASH_SECONDS = 0.07
-- THE SPRING BACK (2026-12-27, the user's call: it landed flat). It
-- rebounds past its own height and settles, a damped wobble of
-- RECOVER_WOBBLES swings over RECOVER_SECONDS (0.18 s straight back
-- before), then fades out eased over FADE_SECONDS (0.4 linear before).
local BAN_HAMMER_RECOVER_SECONDS = 0.5
local BAN_HAMMER_RECOVER_WOBBLES = 1.5
local BAN_HAMMER_RECOVER_DAMPING = 5
local BAN_HAMMER_HOLD_SECONDS = 0.1
local BAN_HAMMER_FADE_SECONDS = 0.6

-- Orbiting Shield: its slab and how it fades in and out.
-- Taller and a touch wider (2026-10-31; 3 x 3.4 before), and carried
-- SHIELD_LIFT studs above the root so the slab reads at chest height.
local SHIELD_SIZE = Vector3.new(3.6, 4.6, 0.7)
local SHIELD_LIFT = Vector3.new(0, 1, 0)
local SHIELD_FADE_SECONDS = 0.35
-- How fast the local clock is eased onto the server's: GetServerTimeNow
-- steps a little frame to frame, and an angle read straight off it
-- jitters the slab.
local SHIELD_CLOCK_RATE = 2

-- The 2026-10-30 prototypes: War Rocks's boulder, the Static Charge,
-- Hailstorm's cloud and shards, and the Korblox Ice Claws.
local BOULDER_SIZE = Vector3.new(2.2, 2.2, 2.2)
local STATIC_CHARGE_SIZE = 1.2
local HAIL_SHARD_SIZE = Vector3.new(0.5, 1.6, 0.5)
local HAIL_CLOUD_HEIGHT = 16
local ICE_SHELL_SIZE = 8
local ICE_SHELL_TRANSPARENCY = 0.75
local ICE_SHELL_FADE_SECONDS = 0.3
-- The Katana's primed sparks (2026-11-01): a small Shock orb over the
-- caster, throwing a short bolt every so often.
local PRIME_SIZE = 1.2
local PRIME_HEIGHT = 3.4
local PRIME_SPARK_SECONDS = 0.3
local PRIME_SPARK_REACH = 2.5
local PRIME_FADE_SECONDS = 0.2

-- Earth (2026-11-01): the Horn's shockwave disc, and the Golem's quake,
-- which scales GameAssets.VFX.Tremor.Tremor (authored at
-- QUAKE_VFX_AUTHORED_RADIUS) to the payload's radius and drops it
-- QUAKE_Y_OFFSET below the caster so it reads as ground shaking. Its
-- emitters burst at full authored opacity (ramping Transparency in spends
-- a short spark's whole life invisible) and everything fades out together.
local SHOCKWAVE_COLOR = Color3.fromRGB(190, 170, 130)
local SHOCKWAVE_THICKNESS = 0.4
local SHOCKWAVE_LIFT = 0.3
local QUAKE_VFX_AUTHORED_RADIUS = 10
local QUAKE_Y_OFFSET = 1.5
local QUAKE_EMIT_COUNT = 5
local QUAKE_HOLD_SECONDS = 0.5
local QUAKE_FADE_OUT_SECONDS = 0.9

-- The authored prefabs (GameAssets.VFX.RelicFX, see "Authored prefabs").
local PREFAB_FOLDER_NAME = "RelicFX"
-- The floor ray under a ground prefab: from this far above the point, this
-- far down; the prefab rests this far over the hit. With no floor found it
-- is put a character's root height below the point.
local PREFAB_GROUND_RAY_LIFT = 3
local PREFAB_GROUND_RAY_REACH = 16
local PREFAB_GROUND_LIFT = 0.05
local PREFAB_ROOT_HEIGHT = 3
-- Past its last particle's life before a stopped prefab is removed.
local PREFAB_PADDING_SECONDS = 0.5
-- Earth Summoning Horn's ring: its particles' speed, of the authored one.
local HORN_PULSE_TIME_SCALE = 0.7
-- A revive's ring: the Horn's, in this green, at this much of its
-- authored speed (slower than the Horn's own 0.7), and the reviving
-- player's screen edges in the same green at this transparency.
local REVIVE_WAVE_COLOR = Color3.fromRGB(85, 255, 127)
local REVIVE_WAVE_TIME_SCALE = 0.4
local REVIVE_SCREEN_TRANSPARENCY = 0.35
local REVIVE_SCREEN_CLEAR_SECONDS = 0.6
-- The wind-up authored into three prefabs before their hit; the server
-- waits the same before it deals the damage (RelicGimmickService/Frost
-- FIELD_WINDUP_SECONDS, /Earth QUAKE_WINDUP_SECONDS,
-- StatusConditionService BLACK_FLAME_WINDUP_SECONDS).
local FROST_FIELD_WINDUP_SECONDS = 0.55
-- The Frost Zone's first burst: the emitters authored to fire from this
-- EmitDelay on, and the share of their size they are drawn at (frostField).
local FROST_FIELD_BURST_FROM_DELAY = 0.5
-- A BIGGER BURST (2026-12-24, the user's call: it was hard to tell when
-- the zone triggers). 0.9 of the authored size (0.6 since 2026-12-04, when
-- the full-size one was too much), with a fuller puff of dust under it
-- (FROST_BURST_DUST_EMIT_SCALE) and the snowflake thrown out by it (below).
local FROST_FIELD_BURST_SCALE = 0.9
-- The part inside GameAssets.VFX.RelicFX.FrostField that holds the
-- lingering disc's layers.
local FROST_FIELD_DISC_NAME = "Enabled"
-- THE BIG SNOWFLAKE ON THE DISC IS ONE FLAKE (2026-12-04, the user's call).
-- Authored as a stream of flat copies (eleven at once), it popped in and,
-- once each copy was set turning, read as several flakes spinning over
-- each other. Now the stream is off and exactly ONE particle is emitted
-- and lives as long as the zone does.
-- THE BURST THROWS IT OUT (2026-12-24, the user's call: it "just kind of
-- appears"; it faded in quietly through the build-up before). It is now
-- emitted AS the burst goes off: over FROST_SNOWFLAKE_POP_SECONDS it snaps
-- out from FROST_SNOWFLAKE_START_SCALE of its size, past it to
-- FROST_SNOWFLAKE_OVERSHOOT_SCALE, and settles; it flashes at
-- FROST_SNOWFLAKE_FLASH_TRANSPARENCY on the way and dims to
-- FROST_SNOWFLAKE_PEAK_TRANSPARENCY, where it holds. It turns at
-- FROST_SNOWFLAKE_SPIN degrees a second throughout and fades out over the
-- last FROST_SNOWFLAKE_FADE_OUT_SECONDS as the zone ends. Its emitter is
-- the one of this name inside the disc part.
local FROST_SNOWFLAKE_NAME = "Snowflake"
local FROST_SNOWFLAKE_POP_SECONDS = 0.35
local FROST_SNOWFLAKE_FADE_OUT_SECONDS = 0.8
local FROST_SNOWFLAKE_START_SCALE = 0.25
local FROST_SNOWFLAKE_OVERSHOOT_SCALE = 1.2
local FROST_SNOWFLAKE_FLASH_TRANSPARENCY = 0.05
local FROST_SNOWFLAKE_SPIN = 12
local FROST_SNOWFLAKE_PEAK_TRANSPARENCY = 0.35
-- The OTHER big snowflakes in the two prefabs, switched off so the disc's
-- one is the only flake (2026-12-04): FrostField's "Blink" in its
-- "Starter" attachment popped a flake 20 studs wide at the cast, for half
-- a second, and FrostPulse's "Snow" popped two more on every damage tick.
-- Those were the flake that "just appears instantly" and the extra flakes.
local FROST_FIELD_STARTER_NAME = "Starter"
local FROST_FIELD_STARTER_FLAKE_NAME = "Blink"
local FROST_PULSE_FLAKE_NAME = "Snow"
-- The spike emitter inside GameAssets.VFX.RelicFX.FrostPulse.
local FROST_PULSE_SPIKES_NAME = "Lines"
local QUAKE_WINDUP_SECONDS = 0.7
-- Flame Wave: half its hit width (the prefab is scaled to it), and how far
-- above the wave's start the launch flare sits (the swinger's hands).
local FLAME_WAVE_HALF_WIDTH = 4.5
local FLAME_WAVE_SHOOT_LIFT = 2.2
-- The launch flare sits this far ahead of the swinger, and its particles
-- leave at this much of their authored speed (2026-11-28: they are thrown
-- backwards, and at full speed from the body they trailed too far behind).
-- (2.5 studs and 0.55 for an hour: still too far back.)
local FLAME_WAVE_SHOOT_FORWARD = 4.5
local FLAME_WAVE_SHOOT_SPEED_SCALE = 0.35
-- Flame Wave's looping flames start with this many seconds' worth already
-- out, so the crescent is full the frame it appears; over the last part of
-- its travel (from this share on) its flames stop and its beams and light
-- fade, so it is gone before it stops moving.
local FLAME_WAVE_PREWARM_SECONDS = 0.2
local FLAME_WAVE_FADE_FROM = 0.5
-- Golden Steampunk Gloves: the smash's sound, an existing ground-smash clip
-- (the Susanoo armour's, else the Tremor rig's stomp), at this volume.
local GLOVES_SMASH_SOUND_PATHS = {
	{ "Susanoo Armor", "Armor", "HumanoidRootPart", "GroundSmash" },
	{ "Tremor", "Tremor", "EarthTremor", "Stomp" },
}
local GLOVES_SMASH_VOLUME = 0.35
-- The smash is drawn at this much of the relic's radius (2026-11-28: at
-- 1:1 it read too big). The hit's own radius is the relic's.
local GLOVES_SMASH_VISUAL_SCALE = 0.85

--[ Types ]--

type Prefab = {
	model: Model,
	emitters: { ParticleEmitter },
	-- Seconds until its last timed emitter has finished.
	busy: number,
	stopped: boolean,
}

type Payload = {
	Kind: string,
	Caster: Player?,
	Target: Model?,
	From: Vector3,
	To: Vector3,
	Radius: number,
	Duration: number,
	StartTime: number,
}

-- The rigged dragon's moving joints, each with the C0 it rests at.
type DragonJoint = { motor: Motor6D, rest: CFrame }
type DragonRig = {
	model: Model,
	joints: { [string]: DragonJoint },
	-- Each visible part and how see-through it is authored.
	parts: { [BasePart]: number },
	emitters: { ParticleEmitter },
	mouth: BasePart?,
	flapPhase: number,
	-- When it last fired (GameClock.Now), nil until it has.
	shotAt: number?,
	-- The head's own turn toward what the dragon is facing (radians, left
	-- positive), ahead of the body's, and how fast it is turning.
	headYaw: number,
	headYawVelocity: number,
}

type Wyrm = {
	-- Its facing as a damped swing (see HOW IT TURNS): the angle about Y
	-- and how fast it is turning.
	yaw: number,
	yawVelocity: number,
	part: BasePart,
	-- The rigged dragon, when that is what `part` (its Root) carries.
	rig: DragonRig?,
	-- Its facing (turned toward each frame), and the mesh's own turn on top.
	rotation: CFrame,
	modelRotation: CFrame,
	expiresAt: number,
	facing: Vector3?,
	-- The spot it last fired on: what it looks at until faceUntil.
	faceAt: Vector3?,
	faceUntil: number,
	fading: boolean,
	-- The spring follow (SpiritCompanion's): carried velocity, the drift
	-- angle and its next target, and the bob phase.
	velocity: Vector3,
	orbitAngle: number,
	orbitTarget: number,
	orbitNextMoveAt: number,
	bobPhase: number,
}

type Shield = { parts: { BasePart }, expiresAt: number, fading: boolean }

type Shell = { part: BasePart, expiresAt: number, fading: boolean }

-- `aura`: the authored Overcharged rig's clones on the caster's root.
-- `part`: the stand-in ball, only when that asset is missing.
type Prime = {
	part: BasePart?,
	aura: { Instance }?,
	-- The Overcharged loop on the caster's root while the aura is up.
	sound: Sound?,
	emitters: { ParticleEmitter },
	expiresAt: number,
	lastSpark: number,
	fading: boolean,
}

--[ Module ]--

local RelicGimmickFXController = {
	Name = "RelicGimmickFXController",
}

local wyrms: { [Player]: Wyrm } = {}
local orbitRandom = Random.new()
local shields: { [Player]: Shield } = {}
local shells: { [Player]: Shell } = {}
local primes: { [Player]: Prime } = {}
-- Melted mobs' green fire, by mob.
local meltedFire: { [Model]: { ParticleEmitter } } = {}

--[ Helpers ]--

local function effectsFolder(): Instance
	return workspace.IgnoreInstances:FindFirstChild("ArcaneSpells") or workspace.IgnoreInstances
end

local function makePart(name: string, size: Vector3, color: Color3, material: Enum.Material?): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Size = size
	part.Color = color
	part.Material = material or Enum.Material.Neon
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	return part
end

-- The status visual's emitters (GameAssets.Auras.<visualKey>, the rig a
-- Burning mob wears) cloned onto `part`.
local function statusEmitters(visualKey: string, part: BasePart): { ParticleEmitter }
	local auras = ReplicatedStorage.GameAssets:FindFirstChild("Auras")
	local template = auras and auras:FindFirstChild(visualKey)
	local emitters = {}
	if not template then
		return emitters
	end
	for _, descendant in template:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			local clone = descendant:Clone()
			clone.Enabled = true
			clone.Parent = part
			table.insert(emitters, clone)
		end
	end
	return emitters
end

-- Fades `part` out, stops its emitters, and removes it once they clear.
local function retire(part: BasePart, emitters: { ParticleEmitter }?, fadeSeconds: number, linger: number?)
	if emitters then
		for _, emitter in emitters do
			emitter.Enabled = false
		end
	end
	GameClock.Tween(part, TweenInfo.new(fadeSeconds), { Transparency = 1 }):Play()
	GameClock.Debris(part, fadeSeconds + (linger or 0.1))
end

local function elapsedOf(payload: Payload): number
	return math.max(GameClock.Now() - payload.StartTime, 0)
end

-- Calls `step(alpha)` every frame from `startElapsed` into `duration`
-- until alpha reaches 1, then `done()`.
local function animate(duration: number, startElapsed: number, step: (number) -> (), done: (() -> ())?)
	local began = GameClock.Now() - startElapsed
	local connection: RBXScriptConnection
	connection = RunService.RenderStepped:Connect(function()
		local alpha = if duration > 0 then math.clamp((GameClock.Now() - began) / duration, 0, 1) else 1
		step(alpha)
		if alpha >= 1 then
			connection:Disconnect()
			if done then
				done()
			end
		end
	end)
end

--[ Authored prefabs ]--

-- THE PREFAB CONTRACT. GameAssets.VFX.RelicFX.<name> is a Model, authored
-- facing -Z, whose pivot is the point it is placed at. Attributes on the
-- Model:
--   Anchor          "floor" / "lowest": a ground effect, placed on the floor
--                   under the point and kept upright. Anything else is
--                   placed at the point itself, turned to its facing.
--   AuthoredRadius  the radius it was built at; a caller's radius scales
--                   the whole Model (parts, particles, beams) to match.
-- Per ParticleEmitter (the artist's plugin vocabulary):
--   EmitCount       particles burst once, EmitDelay seconds in.
--   EmitDuration    the emitter STREAMS at its Rate for this long INSTEAD
--                   of bursting, as the artist's plugin and emitVFXPart
--                   play it (2026-11-27; both played before, which poured
--                   out the Frost Zone's spikes).
--   An emitter left Enabled with none of these LOOPS until the prefab is
--   stopped; one left disabled with none never fires.
-- Beams, Trails and lights are left as authored until the prefab stops.

local function numberAttribute(instance: Instance, name: string): number?
	local value = instance:GetAttribute(name)
	return if typeof(value) == "number" then value else nil
end

-- `name` is a prefab in RelicFX, or (2026-12-07) a slash path from
-- GameAssets.VFX itself ("PoisonCrater/Explosion"), so relics can borrow
-- other effects' models.
local function prefabTemplate(name: string): Model?
	local vfxFolder = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	local node: Instance? = if string.find(name, "/", 1, true)
		then vfxFolder
		else vfxFolder and vfxFolder:FindFirstChild(PREFAB_FOLDER_NAME)
	for segment in string.gmatch(name, "[^/]+") do
		node = node and node:FindFirstChild(segment)
	end
	return if node and node:IsA("Model") then node else nil
end

-- The floor under `position` (the map's or the terrain's, never a mob or
-- another effect), or a root's height below it when there is none.
local function groundBelow(position: Vector3): Vector3
	local include: { Instance } = { workspace.Terrain }
	local ignoreInstances = workspace:FindFirstChild("IgnoreInstances")
	if ignoreInstances then
		for _, folderName in { "Map", "Terrain" } do
			local folder = ignoreInstances:FindFirstChild(folderName)
			if folder then
				table.insert(include, folder)
			end
		end
	end
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = include
	local result = workspace:Raycast(
		position + Vector3.new(0, PREFAB_GROUND_RAY_LIFT, 0),
		Vector3.new(0, -PREFAB_GROUND_RAY_REACH, 0),
		params
	)
	return if result
		then result.Position + Vector3.new(0, PREFAB_GROUND_LIFT, 0)
		else position - Vector3.new(0, PREFAB_ROOT_HEIGHT, 0)
end

-- Where a prefab sits for `position` and `facing`: on the floor and
-- upright for a ground one, at the point and along its facing otherwise.
local function prefabFrame(template: Model, position: Vector3, facing: Vector3?): CFrame
	local anchor = template:GetAttribute("Anchor")
	local grounded = anchor == "floor" or anchor == "lowest"
	local origin = if grounded then groundBelow(position) else position
	local look = facing or Vector3.zero
	if grounded then
		look *= Vector3.new(1, 0, 1)
	end
	return if look.Magnitude > 0.01 then CFrame.lookAt(origin, origin + look) else CFrame.new(origin)
end

-- Clones prefab `name` into the world and starts its timed emitters. nil
-- when the asset is missing, so the caller draws its old parts instead.
-- A looping prefab runs until stopPrefab.
-- `streamCap` shortens every emitter's EmitDuration stream to at most that
-- many seconds AND plays its EmitCount burst as well (a detonation that
-- should pop, not pour).
-- `prepare` is handed the clone before its emitters are read, so a caller
-- can retime one (its EmitDelay / EmitDuration attributes) for this spawn.
local function spawnPrefab(
	name: string,
	position: Vector3,
	radius: number?,
	facing: Vector3?,
	color: Color3?,
	streamCap: number?,
	prepare: ((Model) -> ())?
): Prefab?
	local template = prefabTemplate(name)
	if not template then
		return nil
	end
	local model = template:Clone()
	local authored = numberAttribute(template, "AuthoredRadius")
	if radius and radius > 0 and authored and authored > 0 then
		model:ScaleTo(model:GetScale() * radius / authored)
	end
	if color then
		recolorSaturated(model, color)
	end
	model:PivotTo(prefabFrame(template, position, facing))
	if prepare then
		prepare(model)
	end
	model.Parent = effectsFolder()

	local prefab: Prefab = { model = model, emitters = {}, busy = 0, stopped = false }
	for _, descendant in model:GetDescendants() do
		if not descendant:IsA("ParticleEmitter") then
			continue
		end
		local emitter = descendant
		table.insert(prefab.emitters, emitter)
		local count = numberAttribute(emitter, "EmitCount")
		local delay = math.max(numberAttribute(emitter, "EmitDelay") or 0, 0)
		local duration = math.max(numberAttribute(emitter, "EmitDuration") or 0, 0)
		local streamsOnly = duration > 0 and streamCap == nil
		if streamCap then
			duration = math.min(duration, streamCap)
		end
		if emitter.Enabled and count == nil and duration <= 0 then
			continue
		end
		emitter.Enabled = false
		local hasBurst = count ~= nil and count > 0 and not streamsOnly
		if not hasBurst and duration <= 0 then
			continue
		end
		prefab.busy = math.max(prefab.busy, delay + duration)
		local function fire()
			if prefab.stopped or not emitter.Parent then
				return
			end
			if hasBurst and count then
				emitter:Emit(vfxBudget.burst(emitter, count))
			end
			if duration > 0 then
				emitter.Enabled = true
				GameClock.Delay(duration, function()
					if emitter.Parent then
						emitter.Enabled = false
					end
				end)
			end
		end
		if delay > 0 then
			GameClock.Delay(delay, fire)
		else
			fire()
		end
	end
	return prefab
end

-- Stops a prefab: its emitters, beams and lights switch off, any visible
-- part is hidden, and the Model goes once its last particles have died
-- (`linger`, or the longest authored particle life).
local function stopPrefab(prefab: Prefab, linger: number?)
	if prefab.stopped then
		return
	end
	prefab.stopped = true
	local longest = 0
	for _, emitter in prefab.emitters do
		emitter.Enabled = false
		longest = math.max(longest, emitter.Lifetime.Max / math.max(emitter.TimeScale, 0.1))
	end
	for _, descendant in prefab.model:GetDescendants() do
		if descendant:IsA("Beam") or descendant:IsA("Light") then
			(descendant :: any).Enabled = false
		elseif descendant:IsA("BasePart") or descendant:IsA("Decal") then
			(descendant :: any).Transparency = 1
		end
	end
	GameClock.Debris(prefab.model, math.max(linger or 0, longest) + PREFAB_PADDING_SECONDS)
end

-- A one-shot prefab: played, then stopped once its timed emitters are done.
-- False when the asset is missing.
local function playPrefab(
	name: string,
	position: Vector3,
	radius: number?,
	facing: Vector3?,
	color: Color3?,
	streamCap: number?
): boolean
	local prefab = spawnPrefab(name, position, radius, facing, color, streamCap)
	if not prefab then
		return false
	end
	GameClock.Delay(prefab.busy + 0.05, function()
		stopPrefab(prefab)
	end)
	return true
end

-- Multiplies every particle, beam and trail colour in `root` by `tint`.
local function tintEffects(root: Instance, tint: Color3)
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("ParticleEmitter") or descendant:IsA("Beam") or descendant:IsA("Trail") then
			local keypoints = {}
			local effect = descendant :: any
			for _, keypoint in effect.Color.Keypoints do
				local value = keypoint.Value
				table.insert(
					keypoints,
					ColorSequenceKeypoint.new(
						keypoint.Time,
						Color3.new(value.R * tint.R, value.G * tint.G, value.B * tint.B)
					)
				)
			end
			effect.Color = ColorSequence.new(keypoints)
		end
	end
end

-- A borrowed model prefab (prefabTemplate's slash path), `scale` times
-- its authored size and tinted; false when the asset is missing. Older
-- prefabs carry no EmitCount on their bursts (spawnPrefab would skip
-- them, or leave an authored-Enabled one streaming for a frame): those
-- burst once, BORROWED_DEFAULT_EMIT_COUNT, or BORROWED_FLASH_EMIT_COUNT
-- for a big flash (any keypoint over BORROWED_FLASH_SIZE studs), which
-- whited the screen out at the full count.
local BORROWED_DEFAULT_EMIT_COUNT = 15
local BORROWED_FLASH_EMIT_COUNT = 2
local BORROWED_FLASH_SIZE = 4
local function playBorrowed(name: string, position: Vector3, scale: number, tint: Color3?): boolean
	local prefab = spawnPrefab(name, position, nil, nil, nil, nil, function(model: Model)
		for _, descendant in model:GetDescendants() do
			if descendant:IsA("ParticleEmitter") and descendant:GetAttribute("EmitCount") == nil then
				descendant.Enabled = false
				local largest = 0
				for _, keypoint in descendant.Size.Keypoints do
					largest = math.max(largest, keypoint.Value)
				end
				descendant:SetAttribute(
					"EmitCount",
					if largest > BORROWED_FLASH_SIZE then BORROWED_FLASH_EMIT_COUNT else BORROWED_DEFAULT_EMIT_COUNT
				)
			end
		end
		if scale ~= 1 then
			model:ScaleTo(model:GetScale() * scale)
		end
		if tint then
			tintEffects(model, tint)
		end
	end)
	if not prefab then
		return false
	end
	GameClock.Delay(prefab.busy + 0.05, function()
		stopPrefab(prefab)
	end)
	return true
end

-- Sound stacking guard (2026-11-27): effects that fire together (a crit
-- detonating several Black Flames, a quake's hits) each asked for their
-- sound, and the copies summed into one very loud hit. Every effect sound
-- in this controller starts through playLimited: the same SoundId starts at
-- most once per SOUND_REPEAT_GAP_SECONDS, and at most SOUND_MAX_VOICES
-- copies of it ring at once (the oldest fades out to make room).
local SOUND_REPEAT_GAP_SECONDS = 0.12
local SOUND_MAX_VOICES = 3
local SOUND_STEAL_FADE_SECONDS = 0.15
local lastSoundAt: { [string]: number } = {}
local soundVoices: { [string]: { Sound } } = {}

local function playLimited(sound: Sound): boolean
	local key = sound.SoundId
	local now = os.clock()
	if now - (lastSoundAt[key] or -math.huge) < SOUND_REPEAT_GAP_SECONDS then
		return false
	end
	lastSoundAt[key] = now

	local voices = soundVoices[key]
	if not voices then
		voices = {}
		soundVoices[key] = voices
	end
	for index = #voices, 1, -1 do
		local voice = voices[index]
		if voice.Parent == nil or not voice.IsPlaying then
			table.remove(voices, index)
		end
	end
	while #voices >= SOUND_MAX_VOICES do
		local oldest = table.remove(voices, 1) :: Sound
		GameClock.Tween(oldest, TweenInfo.new(SOUND_STEAL_FADE_SECONDS), { Volume = 0 }):Play()
	end
	table.insert(voices, sound)
	sound:Play()
	return true
end

-- Plays every Sound authored under `source` at `position`, `delay` seconds
-- from now: the older prefabs' audio, kept while their particles are
-- replaced.
local function playSoundsOf(source: Instance?, position: Vector3, delay: number)
	if not source then
		return
	end
	local holder: Attachment? = nil
	for _, descendant in source:GetDescendants() do
		if not descendant:IsA("Sound") then
			continue
		end
		if not holder then
			local attachment = Instance.new("Attachment")
			attachment.WorldPosition = position
			attachment.Parent = workspace.Terrain
			GameClock.Debris(attachment, delay + 8)
			holder = attachment
		end
		local sound = descendant:Clone()
		sound.Parent = holder
		if delay > 0 then
			GameClock.Delay(delay, function()
				if sound.Parent then
					playLimited(sound)
				end
			end)
		else
			playLimited(sound)
		end
	end
end

-- Plays a clone of GameAssets.VFX sound `paths[n]` (the first that exists)
-- at `position`.
local function playVFXSound(paths: { { string } }, position: Vector3, volume: number)
	local vfxFolder = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	for _, path in paths do
		local found: Instance? = vfxFolder
		for _, segment in path do
			found = found and found:FindFirstChild(segment)
		end
		if found and found:IsA("Sound") then
			local holder = Instance.new("Attachment")
			holder.WorldPosition = position
			holder.Parent = workspace.Terrain
			local sound = found:Clone()
			sound.Volume = volume
			sound.Parent = holder
			playLimited(sound)
			GameClock.Debris(holder, 6)
			return
		end
	end
end

--[ Relic sounds by asset id (2026-11-28) ]--

-- A one-off Sound by asset id at `position`, through the stacking guard.
-- `skip`: seconds into the recording it starts (so it lands sooner).
local function playSoundId(soundId: string, position: Vector3, volume: number, skip: number?)
	local holder = Instance.new("Attachment")
	holder.WorldPosition = position
	holder.Parent = workspace.Terrain
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Volume = volume
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 20
	sound.RollOffMaxDistance = 140
	sound.Parent = holder
	if skip and skip > 0 then
		sound.TimePosition = skip
	end
	playLimited(sound)
	GameClock.Debris(holder, 8)
end

-- The relic effects' one-shot sounds. An entry with two ids ALTERNATES
-- them, sound 1 then sound 2, each time it plays (two takes of one sound,
-- so a repeated effect does not machine-gun a single sample). `skip`
-- starts it that many seconds into the recording.
local RELIC_SOUNDS: { [string]: { ids: { string }, volume: number, skip: number? } } = {
	-- Flaming Bo Staff's burst.
	BoStaffBurst = { ids = { "rbxassetid://130419893886081" }, volume = 0.6 },
	-- Phoenix's eruption (in place of the two Sounds authored in the prefab).
	PhoenixBurst = { ids = { "rbxassetid://74558077693975" }, volume = 0.6 },
	-- Korblox Evil Eye's poison arrow landing.
	EvilEyeImpact = { ids = { "rbxassetid://109540970633405", "rbxassetid://111567060430211" }, volume = 0.5 },
	-- Zombie Bomb's Rot Eye firing (one take: 71493661546030 alternated
	-- with it for an hour on 2026-11-28).
	RotLaser = { ids = { "rbxassetid://123067956349093" }, volume = 0.5 },
	-- Ice Dragon Slayer's blast leaving the dragon, and landing.
	FrostOrbLaunch = { ids = { "rbxassetid://747238556" }, volume = 0.45 },
	FrostOrbImpact = { ids = { "rbxassetid://112797079504478" }, volume = 0.15 },
	-- Icy Arctic Fowl's shard rising out of the floor, and landing.
	IceShardLaunch = { ids = { "rbxassetid://15749927835" }, volume = 0.4 },
	IceShardImpact = { ids = { "rbxassetid://104849421436739" }, volume = 0.45 },
	-- Static Shock Sheep's blast (2026-12-08; the electric explosion,
	-- 2674547670, earlier that day, and the Earth Summoning Horn's ring
	-- before).
	SheepBlast = { ids = { "rbxassetid://118075222341359" }, volume = 0.5 },
	-- Dragon's Flame Sword: the Flame Wave leaving the swing. (It had a
	-- flight loop too, 112698874460325, for an hour on 2026-11-28.)
	-- Starts 0.1 s in (2026-11-28): from its first sample it read as late.
	FlameWaveLaunch = { ids = { "rbxassetid://138329677886038" }, volume = 0.3, skip = 0.1 },
	-- Ban Hammer: the hammer appearing overhead, and its smash.
	-- (0.5 and 0.65 until 2026-11-28: the smash, 0.35 s after the drop
	-- sound started, could not be heard under it.)
	BanHammerDrop = { ids = { "rbxassetid://97955031766345" }, volume = 0.3 },
	BanHammerSmash = { ids = { "rbxassetid://129405412975757" }, volume = 1.3 },
	-- Staff of Azure Ever Ice: the Frost Zone bursting open.
	-- (0.6 until 2026-11-29: too loud. 0.3 until 2026-12-24: the burst was
	-- hard to notice.)
	FrostFieldBurst = { ids = { "rbxassetid://120052762591633" }, volume = 0.4 },
	-- Earth Summoning Horn's ring.
	-- (0.5 until 2026-11-28: it could barely be heard.)
	HornPulse = { ids = { "rbxassetid://93989620006639" }, volume = 1.2 },
	-- Golem's Hammer: the quake gathering, before the ground breaks.
	-- (138498992667102 until 2026-11-28.)
	GolemWindup = { ids = { "rbxassetid://182765513" }, volume = 0.3 },
	-- Lightning Bolt Sword: each link of the chain (the Shock status sound
	-- plays on top as the bolt Shocks its enemy).
	ChainLightning = { ids = { "rbxassetid://98224440847043" }, volume = 0.25 },
	-- Bundle of TNT: the blast as its Shield ends (RelicController draws it).
	TntBlast = { ids = { "rbxassetid://131756915295707" }, volume = 0.6 },
}
local relicSoundTurn: { [string]: number } = {}

local function playRelicSound(key: string, position: Vector3)
	local entry = RELIC_SOUNDS[key]
	if not entry then
		return
	end
	local turn = (relicSoundTurn[key] or 0) % #entry.ids + 1
	relicSoundTurn[key] = turn
	playSoundId(entry.ids[turn], position, entry.volume, entry.skip)
end

-- The LOOPING sounds: faded in, held while their effect lasts, faded out.
-- 103076518786222 until 2026-11-29.
local FROST_FIELD_LOOP_SOUND_ID = "rbxassetid://123902330294565"
local BREW_PUDDLE_LOOP_SOUND_ID = "rbxassetid://83499221169328"
-- (The Katana's charge loop, rbxassetid://5948753051, was removed
-- 2026-12-01: its prime is silent.)
local FROST_FIELD_LOOP_VOLUME = 0.25 -- 0.35 with the old loop
-- 0.35 until 2026-11-28: the bubbling could not be heard under a fight.
local BREW_PUDDLE_LOOP_VOLUME = 1
local LOOP_FADE_IN_SECONDS = 0.4
local LOOP_FADE_OUT_SECONDS = 0.6

local function startLoop(soundId: string, parent: Instance, volume: number): Sound
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Looped = true
	sound.Volume = 0
	-- Full volume out to 40 studs: the camera, which is what hears, sits
	-- well above the floor these loops lie on (15 until 2026-11-28).
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 40
	sound.RollOffMaxDistance = 140
	sound.Parent = parent
	sound:Play()
	GameClock.Tween(sound, TweenInfo.new(LOOP_FADE_IN_SECONDS), { Volume = volume }):Play()
	return sound
end

local function endLoop(sound: Sound)
	if not sound.Parent then
		return
	end
	GameClock.Tween(sound, TweenInfo.new(LOOP_FADE_OUT_SECONDS), { Volume = 0 }):Play()
	GameClock.Debris(sound, LOOP_FADE_OUT_SECONDS + 0.1)
end

-- PRELOAD (2026-11-28). Every relic sound is a Sound made from its asset
-- id when it plays, so the first play of each waited for the download and
-- came out late. All of them are fetched once at Start instead, and one
-- Sound per id is kept under SoundService so the audio stays cached.
-- OTHER_RELIC_SOUND_IDS are the ids the other relic effect modules play
-- (RelicShotVFXController, RelicController/ThrownRelic and LightningStrike,
-- LightningDashController, ShieldService): add a new one here too.
local OTHER_RELIC_SOUND_IDS = {
	"rbxassetid://80067573243829",
	"rbxassetid://131413100923405",
	"rbxassetid://114994994288241",
	"rbxassetid://9113573976",
	"rbxassetid://134526200875251",
	"rbxassetid://121164775085900",
	"rbxassetid://127532852787880",
	"rbxassetid://97955031766345",
	"rbxassetid://87048487607804",
	-- Mechatronic Spider's arrows: the bow's release and landing.
	"rbxassetid://131139741604825",
	"rbxassetid://126298119160368",
}

local function preloadRelicSounds()
	local ids: { [string]: boolean } = {}
	for _, entry in RELIC_SOUNDS do
		for _, id in entry.ids do
			ids[id] = true
		end
	end
	for _, id in OTHER_RELIC_SOUND_IDS do
		ids[id] = true
	end
	ids[FROST_FIELD_LOOP_SOUND_ID] = true
	ids[BREW_PUDDLE_LOOP_SOUND_ID] = true
	local folder = Instance.new("Folder")
	folder.Name = "RelicSoundPreload"
	folder.Parent = SoundService
	local sounds: { Instance } = {}
	for id in ids do
		local sound = Instance.new("Sound")
		sound.SoundId = id
		sound.Parent = folder
		table.insert(sounds, sound)
	end
	pcall(function()
		ContentProvider:PreloadAsync(sounds)
	end)
end

-- A loop at `position` for `seconds`, fades included.
local function loopAt(soundId: string, position: Vector3, volume: number, seconds: number)
	local holder = Instance.new("Attachment")
	holder.WorldPosition = position
	holder.Parent = workspace.Terrain
	local sound = startLoop(soundId, holder, volume)
	GameClock.Delay(math.max(seconds - LOOP_FADE_OUT_SECONDS, 0), function()
		endLoop(sound)
	end)
	GameClock.Debris(holder, seconds + 1)
end

-- `sequence` faded toward invisible by `fade` (0 = as authored, 1 = gone).
local function fadedSequence(sequence: NumberSequence, fade: number): NumberSequence
	local keypoints = {}
	for _, keypoint in sequence.Keypoints do
		table.insert(keypoints, NumberSequenceKeypoint.new(keypoint.Time, 1 - (1 - keypoint.Value) * (1 - fade)))
	end
	return NumberSequence.new(keypoints)
end

-- The Death Venom recolour of a Poison prefab for a caster who owns
-- Skeletal Scythe; nil (as authored, green) otherwise.
local function venomTintFor(caster: Player?): Color3?
	return if relicProcColors.hasDeathVenom(relicsOf(caster)) then relicProcColors.DEATH_VENOM else nil
end

--[ Effects ]--

local function burst(position: Vector3, radius: number, color: Color3)
	local ball = makePart("GimmickBurst", Vector3.one, color)
	ball.Shape = Enum.PartType.Ball
	ball.Transparency = 0.35
	ball.Position = position
	ball.Parent = effectsFolder()
	GameClock.Tween(ball, TweenInfo.new(BURST_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Size = Vector3.one * radius * 2,
		Transparency = 1,
	}):Play()
	GameClock.Debris(ball, BURST_SECONDS + 0.1)
end

local function boltPoints(from: Vector3, to: Vector3, segments: number, jitter: number): { Vector3 }
	local points = { from }
	for index = 1, segments - 1 do
		local offset = Vector3.new(
			(math.random() * 2 - 1) * jitter,
			(math.random() * 2 - 1) * jitter,
			(math.random() * 2 - 1) * jitter
		)
		table.insert(points, from:Lerp(to, index / segments) + offset)
	end
	table.insert(points, to)
	return points
end

-- One zig-zag line through `points`, `thickness` wide, flashing out.
local function drawLine(points: { Vector3 }, thickness: number, color: Color3, transparency: number)
	for index = 1, #points - 1 do
		local a, b = points[index], points[index + 1]
		local length = (b - a).Magnitude
		if length < 0.05 then
			continue
		end
		local segment = makePart("GimmickBolt", Vector3.new(thickness, thickness, length), color)
		segment.Transparency = transparency
		segment.CFrame = CFrame.lookAt(a:Lerp(b, 0.5), b)
		segment.Parent = effectsFolder()
		-- Holds at full for a beat, then thins out as it fades.
		local fade = TweenInfo.new(
			BOLT_FADE_SECONDS,
			Enum.EasingStyle.Quad,
			Enum.EasingDirection.In,
			0,
			false,
			BOLT_HOLD_SECONDS
		)
		GameClock.Tween(segment, fade, {
			Transparency = 1,
			Size = Vector3.new(thickness * 0.3, thickness * 0.3, length),
		}):Play()
		GameClock.Debris(segment, BOLT_HOLD_SECONDS + BOLT_FADE_SECONDS + 0.05)
	end
end

-- One stroke of a bolt: glow, core and up to BOLT_FORKS short forks off
-- its middle points. `scale` thins the later strokes of a crackle.
local function boltStroke(from: Vector3, to: Vector3, scale: number)
	local points = boltPoints(from, to, BOLT_SEGMENTS, BOLT_JITTER)
	drawLine(points, BOLT_GLOW_THICKNESS * scale, BOLT_COLOR, BOLT_GLOW_TRANSPARENCY)
	drawLine(points, BOLT_CORE_THICKNESS * scale, BOLT_CORE_COLOR, 0)
	local span = (to - from).Magnitude
	for _ = 1, BOLT_FORKS do
		if math.random() < BOLT_FORK_CHANCE and #points > 3 then
			local root = points[math.random(2, #points - 2)]
			local tip = root
				+ ((to - from).Unit + Vector3.new(math.random() - 0.5, math.random() - 0.5, math.random() - 0.5)).Unit
					* span
					* 0.3
			drawLine(
				boltPoints(root, tip, 3, BOLT_JITTER * 0.6),
				BOLT_CORE_THICKNESS * scale * 0.7,
				BOLT_CORE_COLOR,
				0.15
			)
		end
	end
end

-- `spark` (2026-11-05): a small ambient crackle (the Katana's prime, a
-- Static Charge, the Thunder Blade's trail) -- one stroke and no landing
-- flash or ring, which were 26 parts a spark. The full bolt's restrikes
-- follow the device budget (vfxBudget).
local function bolt(from: Vector3, to: Vector3, spark: boolean?)
	-- The crackle: the first stroke at once, the rest re-jittered a beat
	-- apart and a little thinner, so the arc dances for half a second.
	boltStroke(from, to, 1)
	if spark then
		return
	end
	for stroke = 2, vfxBudget.count(BOLT_STROKES, 1) do
		GameClock.Delay(BOLT_RESTRIKE_SECONDS * (stroke - 1), boltStroke, from, to, 1 - (stroke - 1) * 0.2)
	end
	-- The landing flash: a bright pop and a small ring on the ground.
	local flash = makePart("GimmickBoltFlash", Vector3.one * 0.5, BOLT_CORE_COLOR)
	flash.Shape = Enum.PartType.Ball
	flash.Position = to
	flash.Parent = effectsFolder()
	GameClock.Tween(flash, TweenInfo.new(0.24, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Size = Vector3.one * BOLT_FLASH_RADIUS * 2,
		Transparency = 1,
	}):Play()
	GameClock.Debris(flash, 0.4)
	local ring = makePart("GimmickBoltRing", Vector3.new(0.6, 0.1, 0.6), BOLT_COLOR)
	ring.Shape = Enum.PartType.Cylinder
	ring.CFrame = CFrame.new(to - Vector3.new(0, 2.4, 0)) * CFrame.Angles(0, 0, math.rad(90))
	ring.Transparency = 0.3
	ring.Parent = effectsFolder()
	GameClock.Tween(ring, TweenInfo.new(0.3, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Size = Vector3.new(0.1, BOLT_FLASH_RADIUS * 2, BOLT_FLASH_RADIUS * 2),
		Transparency = 1,
	}):Play()
	GameClock.Debris(ring, 0.35)
end

-- A slash travelling From -> To over Duration (Flame Wave, Thunder Blade).
local function travellingSlash(payload: Payload, size: Vector3, color: Color3, visualKey: string?, sparks: boolean)
	local from, to = payload.From, payload.To
	local direction = to - from
	if direction.Magnitude < 0.05 then
		return
	end
	local look = direction.Unit
	local slash = makePart("GimmickSlash", size, color)
	slash.Transparency = 0.25
	slash.CFrame = CFrame.lookAt(from, from + look)
	slash.Parent = effectsFolder()
	local emitters = if visualKey then statusEmitters(visualKey, slash) else nil
	local light = Instance.new("PointLight")
	light.Color = color
	light.Brightness = 2
	light.Range = 10
	light.Parent = slash
	animate(payload.Duration, elapsedOf(payload), function(alpha: number)
		local position = from:Lerp(to, alpha)
		slash.CFrame = CFrame.lookAt(position, position + look)
		if sparks and math.random() < THUNDER_SPARK_CHANCE then
			local side = slash.CFrame.RightVector * (math.random() * 2 - 1) * size.X * 0.5
			bolt(position + side, position + side + look * 2.5 + Vector3.new(0, math.random() * 1.5, 0), true)
		end
	end, function()
		retire(slash, emitters, SLASH_FADE_SECONDS, 1.2)
	end)
end

-- Dragon's Flame Sword's wave: the authored crescent travelling From -> To
-- along the floor, with its launch flare at the swinger's hands.
local function flameWave(payload: Payload)
	local direction = (payload.To - payload.From) * Vector3.new(1, 0, 1)
	local wave = if direction.Magnitude > 0.05
		then spawnPrefab("FlameWave", payload.From, FLAME_WAVE_HALF_WIDTH, direction)
		else nil
	if not wave then
		travellingSlash(payload, FLAME_WAVE_SIZE, FIRE_COLOR, "Burn", false)
		return
	end
	-- The launch flare, built by hand: spawnPrefab fires each emitter's
	-- burst as it clones, and these have to be slowed before they emit.
	local flareAt = payload.From + Vector3.new(0, FLAME_WAVE_SHOOT_LIFT, 0) + direction.Unit * FLAME_WAVE_SHOOT_FORWARD
	local flareTemplate = prefabTemplate("FlameWaveShoot")
	if flareTemplate then
		local flare = flareTemplate:Clone()
		local longest = 0
		for _, descendant in flare:GetDescendants() do
			if descendant:IsA("ParticleEmitter") then
				local speed = descendant.Speed
				descendant.Speed =
					NumberRange.new(speed.Min * FLAME_WAVE_SHOOT_SPEED_SCALE, speed.Max * FLAME_WAVE_SHOOT_SPEED_SCALE)
				descendant.Enabled = false
				longest = math.max(longest, descendant.Lifetime.Max)
			end
		end
		flare:PivotTo(prefabFrame(flareTemplate, flareAt, direction))
		flare.Parent = effectsFolder()
		for _, descendant in flare:GetDescendants() do
			if descendant:IsA("ParticleEmitter") then
				local count = numberAttribute(descendant, "EmitCount")
				if count and count > 0 then
					descendant:Emit(vfxBudget.burst(descendant, count))
				end
			end
		end
		GameClock.Debris(flare, longest + PREFAB_PADDING_SECONDS)
	end
	playRelicSound("FlameWaveLaunch", flareAt)
	-- Full from its first frame: each looping emitter starts with a burst.
	local beams: { [Beam]: NumberSequence } = {}
	local lights: { [Light]: number } = {}
	for _, emitter in wave.emitters do
		if emitter.Enabled then
			emitter:Emit(math.max(math.floor(emitter.Rate * FLAME_WAVE_PREWARM_SECONDS), 1))
		end
	end
	for _, descendant in wave.model:GetDescendants() do
		if descendant:IsA("Beam") then
			beams[descendant] = descendant.Transparency
		elseif descendant:IsA("Light") then
			lights[descendant] = descendant.Brightness
		end
	end
	local start = wave.model:GetPivot().Position
	local fading = false
	animate(payload.Duration, elapsedOf(payload), function(alpha: number)
		local position = start + direction * alpha
		wave.model:PivotTo(CFrame.lookAt(position, position + direction))
		if alpha < FLAME_WAVE_FADE_FROM then
			return
		end
		if not fading then
			fading = true
			for _, emitter in wave.emitters do
				emitter.Enabled = false
			end
		end
		local fade = (alpha - FLAME_WAVE_FADE_FROM) / (1 - FLAME_WAVE_FADE_FROM)
		for beam, authored in beams do
			beam.Transparency = fadedSequence(authored, fade)
		end
		for light, brightness in lights do
			light.Brightness = brightness * (1 - fade)
		end
	end, function()
		stopPrefab(wave, 1.2)
	end)
end

local function phoenixTrail(payload: Payload)
	local from, to = payload.From, payload.To
	local flat = Vector3.new(to.X - from.X, 0, to.Z - from.Z)
	local steps = math.max(1, math.floor(flat.Magnitude / TRAIL_SPACING))
	local remaining = math.max(payload.Duration - elapsedOf(payload), 0.2)
	for index = 0, steps do
		local ember = makePart("PhoenixTrail", Vector3.new(2, 0.2, 2), FIRE_COLOR)
		ember.Transparency = 0.6
		ember.Position = from:Lerp(to, index / steps) - Vector3.new(0, TRAIL_DROP, 0)
		ember.Parent = effectsFolder()
		local emitters = statusEmitters("Burn", ember)
		GameClock.Delay(remaining, function()
			retire(ember, emitters, 0.4, 1.5)
		end)
	end
end

-- (THE FROST ZONE'S EDGE, a thin ring of ice-blue strips on the zone's
-- radius from 2026-12-03, was removed 2026-12-04, the user's call: the
-- blue circle on the cast.)

-- A LIGHT PUFF OF GROUND DUST ON EVERY HIT of the Frost Zone (2026-12-03):
-- the burst as the build-up ends, and each later tick. Sized to the zone
-- (the dust prefab at its own size suits a zone of FROST_DUST_AUTHORED_RADIUS)
-- and thin: a fraction of its particles, in the ice colour.
-- Its dust is washed toward the ice colour (a multiply: its own shading stays).
local ICE_DUST_TINT = Color3.fromRGB(200, 235, 255)
local FROST_DUST_VFX = "GroundDust"
local FROST_DUST_AUTHORED_RADIUS = 15
local FROST_DUST_EMIT_SCALE = 0.35
local FROST_DUST_SNAP_STUDS = 10
local FROST_DUST_MAX_PARTICLE_STUDS = 40

-- The first burst's puff: fuller than a tick's (2026-12-24).
local FROST_BURST_DUST_EMIT_SCALE = 0.8

local function frostDust(center: Vector3, radius: number, emitScale: number?)
	emitVFXPart(FROST_DUST_VFX, CFrame.new(center + Vector3.new(0, 1, 0)), nil, {
		GroundSnapDistance = FROST_DUST_SNAP_STUDS,
		Scale = radius / FROST_DUST_AUTHORED_RADIUS,
		EmitScale = emitScale or FROST_DUST_EMIT_SCALE,
		MaxParticleSize = FROST_DUST_MAX_PARTICLE_STUDS,
		Tint = ICE_DUST_TINT,
	})
end

-- A SMALL GROUND SHOCKWAVE (2026-12-07): the same GroundDust ring, kept
-- small, under a blast of `radius` (the Ice Nova, the Static Shock
-- Sheep's), washed toward `tint`.
local SHOCK_DUST_SCALE = 0.7
local SHOCK_DUST_EMIT_SCALE = 0.6
-- Only GroundDust's rings on the floor (2026-12-08): its two debris
-- sprays (EmissionDirection Front, 15-47 studs a second for up to 3 s)
-- streamed off to one side, so the dust did not sit under the blast.
local function shockDust(center: Vector3, radius: number, tint: Color3, scale: number?, emitScale: number?)
	emitVFXPart(FROST_DUST_VFX, CFrame.new(center + Vector3.new(0, 1, 0)), nil, {
		Prepare = function(prepared: BasePart)
			for _, descendant in prepared:GetDescendants() do
				if
					descendant:IsA("ParticleEmitter")
					and descendant.EmissionDirection ~= Enum.NormalId.Top
					and descendant.EmissionDirection ~= Enum.NormalId.Bottom
				then
					descendant:Destroy()
				end
			end
		end,
		GroundSnapDistance = FROST_DUST_SNAP_STUDS,
		Scale = radius / FROST_DUST_AUTHORED_RADIUS * (scale or SHOCK_DUST_SCALE),
		EmitScale = emitScale or SHOCK_DUST_EMIT_SCALE,
		MaxParticleSize = FROST_DUST_MAX_PARTICLE_STUDS,
		Tint = tint,
	})
end

local function frostField(payload: Payload)
	-- The authored zone: it builds for FROST_FIELD_WINDUP_SECONDS, bursts,
	-- then lingers; a pulse marks each later damage tick (one a second).
	-- THE CIRCLE IS DOWN BEFORE THE BURST (2026-12-04, the user's call: the
	-- burst and the circle together). The lingering disc's layers (the part
	-- named FROST_FIELD_DISC_NAME) were authored to start 0.4 s in and fade
	-- up from there, so the burst at 0.55 s went off over bare floor and the
	-- circle arrived after it. They now start with the cast, each running
	-- that much longer so the disc still ends when it did: by the burst the
	-- circle is fully there and the burst lands on it.
	local field = spawnPrefab("FrostField", payload.From, payload.Radius, nil, nil, nil, function(model: Model)
		local starter = model:FindFirstChild(FROST_FIELD_STARTER_NAME, true)
		local starterFlake = starter and starter:FindFirstChild(FROST_FIELD_STARTER_FLAKE_NAME)
		if starterFlake and starterFlake:IsA("ParticleEmitter") then
			starterFlake.Enabled = false
			starterFlake:SetAttribute("EmitCount", 0)
			starterFlake:SetAttribute("EmitDuration", 0)
		end
		local disc = model:FindFirstChild(FROST_FIELD_DISC_NAME)
		if not disc then
			return
		end
		for _, emitter in disc:GetDescendants() do
			if emitter:IsA("ParticleEmitter") and emitter.Name == FROST_SNOWFLAKE_NAME then
				-- Its size as the prefab was scaled to this zone (ScaleTo has
				-- run), so the flake still fits the zone it lies in.
				local size = 0
				for _, keypoint in emitter.Size.Keypoints do
					size = math.max(size, keypoint.Value)
				end
				-- It leaves with the burst, as the build-up ends (at once for
				-- a late joiner who missed that), and lives from there to the
				-- zone's end; the pop and the fade are shares of that life.
				local late = elapsedOf(payload)
				local burstIn = math.max(FROST_FIELD_WINDUP_SECONDS - late, 0)
				local life = math.max(FROST_FIELD_WINDUP_SECONDS + payload.Duration - late - burstIn, 1)
				local pop = math.min(FROST_SNOWFLAKE_POP_SECONDS / life, 0.3)
				local fadeOut = math.max(1 - FROST_SNOWFLAKE_FADE_OUT_SECONDS / life, pop * 2 + 0.05)
				emitter.Size = NumberSequence.new({
					NumberSequenceKeypoint.new(0, size * FROST_SNOWFLAKE_START_SCALE),
					-- Thrown out past its size, then settling back into it.
					NumberSequenceKeypoint.new(pop * 0.45, size * FROST_SNOWFLAKE_OVERSHOOT_SCALE),
					NumberSequenceKeypoint.new(pop, size),
					NumberSequenceKeypoint.new(1, size * 1.04),
				})
				emitter.Transparency = NumberSequence.new({
					NumberSequenceKeypoint.new(0, 0.6),
					NumberSequenceKeypoint.new(pop * 0.45, FROST_SNOWFLAKE_FLASH_TRANSPARENCY),
					NumberSequenceKeypoint.new(pop * 2, FROST_SNOWFLAKE_PEAK_TRANSPARENCY),
					NumberSequenceKeypoint.new(fadeOut, FROST_SNOWFLAKE_PEAK_TRANSPARENCY),
					NumberSequenceKeypoint.new(1, 1),
				})
				emitter.Rotation = NumberRange.new(0, 360)
				emitter.RotSpeed = NumberRange.new(FROST_SNOWFLAKE_SPIN)
				emitter.Lifetime = NumberRange.new(life)
				-- One burst of one, with the zone's burst, and no stream after it.
				emitter:SetAttribute("EmitCount", 1)
				emitter:SetAttribute("EmitDelay", burstIn)
				emitter:SetAttribute("EmitDuration", 0)
				continue
			end
			if emitter:IsA("ParticleEmitter") then
				local delay = emitter:GetAttribute("EmitDelay")
				local streams = emitter:GetAttribute("EmitDuration")
				if type(delay) == "number" and delay > 0 then
					emitter:SetAttribute("EmitDelay", 0)
					if type(streams) == "number" and streams > 0 then
						emitter:SetAttribute("EmitDuration", streams + delay)
					end
				end
			end
		end
	end)
	if field then
		local late = elapsedOf(payload)
		-- THE FIRST BURST'S SIZE (smaller 2026-12-04, most of the way back
		-- 2026-12-24, both the user's call; FROST_FIELD_BURST_SCALE): every emitter
		-- that fires as the build-up ends (its EmitDelay at or past
		-- FROST_FIELD_BURST_FROM_DELAY: the flash, the two waves, the smoke,
		-- the spikes and the sparkles) is drawn at this share of its size.
		-- The build-up before it and the zone that lies after are as authored.
		for _, emitter in field.emitters do
			local delay = emitter:GetAttribute("EmitDelay")
			local streams = emitter:GetAttribute("EmitDuration")
			if
				type(delay) == "number"
				and delay >= FROST_FIELD_BURST_FROM_DELAY
				and not (type(streams) == "number" and streams > 0)
				-- The disc's flake leaves with the burst now, but it is
				-- sized to the zone, not to the burst.
				and emitter.Name ~= FROST_SNOWFLAKE_NAME
			then
				local keypoints = {}
				for _, keypoint in emitter.Size.Keypoints do
					table.insert(
						keypoints,
						NumberSequenceKeypoint.new(
							keypoint.Time,
							keypoint.Value * FROST_FIELD_BURST_SCALE,
							keypoint.Envelope * FROST_FIELD_BURST_SCALE
						)
					)
				end
				emitter.Size = NumberSequence.new(keypoints)
			end
		end
		-- Its burst as the build-up ends, and its hum for as long as it lies.
		local center = payload.From
		GameClock.Delay(math.max(FROST_FIELD_WINDUP_SECONDS - late, 0), function()
			playRelicSound("FrostFieldBurst", center)
			frostDust(center, payload.Radius, FROST_BURST_DUST_EMIT_SCALE)
		end)
		loopAt(
			FROST_FIELD_LOOP_SOUND_ID,
			center,
			FROST_FIELD_LOOP_VOLUME,
			math.max(FROST_FIELD_WINDUP_SECONDS + payload.Duration - late, 0.2)
		)
		for tick = 1, math.max(math.floor(payload.Duration) - 1, 0) do
			local wait = FROST_FIELD_WINDUP_SECONDS + tick - late
			if wait > 0 then
				GameClock.Delay(wait, function()
					-- The tick's pulse, without its spikes ("Lines"): the
					-- lingering zone has none, only the build-up and the
					-- burst do (2026-11-27).
					frostDust(payload.From, payload.Radius)
					local pulse = spawnPrefab("FrostPulse", payload.From, payload.Radius)
					if pulse then
						for _, emitter in pulse.emitters do
							-- Its snowflake too (FROST_PULSE_FLAKE_NAME): the disc
							-- already wears one, turning.
							if emitter.Name == FROST_PULSE_SPIKES_NAME or emitter.Name == FROST_PULSE_FLAKE_NAME then
								emitter.Enabled = false
								emitter:Clear()
							end
						end
						GameClock.Delay(pulse.busy + 0.05, function()
							stopPrefab(pulse)
						end)
					end
				end)
			end
		end
		GameClock.Delay(math.max(FROST_FIELD_WINDUP_SECONDS + payload.Duration - late, 0.2), function()
			stopPrefab(field, 2.5)
		end)
		return
	end
	local radius = payload.Radius
	local disc = makePart("FrostField", Vector3.new(0.3, radius * 2, radius * 2), ICE_COLOR)
	disc.Shape = Enum.PartType.Cylinder
	disc.Transparency = 1
	disc.CFrame = CFrame.new(payload.From + Vector3.new(0, 0.2, 0)) * CFrame.Angles(0, 0, math.rad(90))
	disc.Parent = effectsFolder()
	GameClock.Tween(disc, TweenInfo.new(0.25), { Transparency = 0.7 }):Play()
	local emitters = statusEmitters("Chill", disc)
	GameClock.Delay(math.max(payload.Duration - elapsedOf(payload), 0.2), function()
		retire(disc, emitters, 0.4, 1.5)
	end)
end

-- A lobbed shard or bubble arcing From -> To, bursting where it lands.
-- `smooth` eases the travel (sine in-out) so the shard leaves and lands
-- softly instead of at a constant clip (2026-11-02, the Fowl's shards).
local function lob(
	payload: Payload,
	part: BasePart,
	burstColor: Color3,
	spins: boolean,
	arcHeight: number,
	smooth: boolean?
)
	local from, to = payload.From, payload.To
	part.Position = from
	part.Parent = effectsFolder()
	local last = from
	animate(payload.Duration, elapsedOf(payload), function(alpha: number)
		local travel = if smooth then (1 - math.cos(alpha * math.pi)) / 2 else alpha
		local point = from:Lerp(to, travel) + Vector3.new(0, math.sin(travel * math.pi) * arcHeight, 0)
		local heading = point - last
		part.CFrame = if spins and heading.Magnitude > 0.01
			then CFrame.lookAt(point, point + heading)
			else CFrame.new(point)
		last = point
	end, function()
		part:Destroy()
		burst(to, payload.Radius, burstColor)
	end)
end

--[ Frost Wyrm ]--

-- SpiritCompanion's critically damped spring: the new position and the
-- velocity to carry into the next frame.
local function smoothDamp(
	current: Vector3,
	target: Vector3,
	velocity: Vector3,
	smoothTime: number,
	deltaTime: number
): (Vector3, Vector3)
	local omega = 2 / math.max(smoothTime, 0.0001)
	local x = omega * deltaTime
	local expTerm = 1 / (1 + x + 0.48 * x * x + 0.235 * x * x * x)
	local change = current - target
	local temp = (velocity + change * omega) * deltaTime
	return target + (change + temp) * expTerm, (velocity - temp * omega) * expTerm
end

-- smoothDamp for one number.
local function smoothDampNumber(
	current: number,
	target: number,
	velocity: number,
	smoothTime: number,
	deltaTime: number
): (number, number)
	local omega = 2 / math.max(smoothTime, 0.0001)
	local x = omega * deltaTime
	local expTerm = 1 / (1 + x + 0.48 * x * x + 0.235 * x * x * x)
	local change = current - target
	local temp = (velocity + change * omega) * deltaTime
	return target + (change + temp) * expTerm, (velocity - temp * omega) * expTerm
end

-- What the wyrm follows: the animated Torso's POSITION, like a Spirit
-- Companion, so it sways with the walk instead of riding the rigid root
-- -- but the root's YAW for its facing and orbit (2026-10-30): the Torso
-- pitches and rolls through the dodge roll, and an orbit hung off its
-- full rotation swung the wyrm in a 360 around the player on every dodge.
local function wyrmAnchorPart(character: Model): BasePart?
	local part = character:FindFirstChild("Torso")
		or character:FindFirstChild("UpperTorso")
		or character:FindFirstChild("HumanoidRootPart")
	return if part and part:IsA("BasePart") then part else nil
end

-- The anchor's position with the character's yaw only (the root's look
-- flattened; the anchor's own if there is no root).
local function wyrmFrame(character: Model?, anchor: BasePart): CFrame
	local root = character and character:FindFirstChild("HumanoidRootPart")
	local look = (if root and root:IsA("BasePart") then root.CFrame.LookVector else anchor.CFrame.LookVector)
		* Vector3.new(1, 0, 1)
	if look.Magnitude < 1e-3 then
		look = Vector3.zAxis
	end
	return CFrame.lookAt(anchor.Position, anchor.Position + look.Unit)
end

local function wyrmHome(frame: CFrame, orbitAngle: number): Vector3
	return (frame * CFrame.Angles(0, orbitAngle, 0) * CFrame.new(WYRM_ORBIT_BASE)).Position
end

-- The next drift angle: near one shoulder or the other, the RIGHT one
-- IDLE_ORBIT_LEFT_CHANCE of the time -- the Spirit Companion's odds,
-- mirrored, since it favours the left (SpiritCompanion:_pickOrbitTarget)
-- and the two would share a shoulder. 2026-11-07: this read the removed
-- IDLE_ORBIT_SAME_SIDE_CHANCE, threw every frame and froze the wyrm.
local function pickOrbitTarget(_current: number): number
	local halfSweep = math.rad(SpiritCompanionData.IDLE_ORBIT_DEGREES)
	local sign = if orbitRandom:NextNumber() < SpiritCompanionData.IDLE_ORBIT_LEFT_CHANCE then 1 else -1
	return sign * halfSweep * orbitRandom:NextNumber(SpiritCompanionData.IDLE_ORBIT_MIN_MAGNITUDE, 1)
end

-- A fresh copy of the rigged dragon (WYRM_RIG_NAME), invisible, with its
-- joints found; nil when the asset is missing or not rigged.
local function buildDragonRig(vfxFolder: Instance?): DragonRig?
	local template = vfxFolder and vfxFolder:FindFirstChild(WYRM_RIG_NAME)
	if not template or not template:IsA("Model") or not template.PrimaryPart then
		return nil
	end
	local model = template:Clone()
	model.Name = "FrostWyrm"
	local joints: { [string]: DragonJoint } = {}
	local parts: { [BasePart]: number } = {}
	local emitters: { ParticleEmitter } = {}
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("BasePart") then
			-- The carriers (Root, Mouth, Chest) are authored invisible.
			if descendant.Transparency < 1 then
				parts[descendant] = descendant.Transparency
				descendant.Transparency = 1
			end
			local motor = descendant:FindFirstChild("Joint")
			if motor and motor:IsA("Motor6D") then
				joints[descendant.Name] = { motor = motor, rest = motor.C0 }
			end
		elseif descendant:IsA("ParticleEmitter") then
			table.insert(emitters, descendant)
		end
	end
	local mouth = model:FindFirstChild("Mouth")
	return {
		model = model,
		joints = joints,
		parts = parts,
		emitters = emitters,
		mouth = if mouth and mouth:IsA("BasePart") then mouth else nil,
		flapPhase = orbitRandom:NextNumber() * 2 * math.pi,
		shotAt = nil,
		headYaw = 0,
		headYawVelocity = 0,
	}
end

-- Turns the joint `name` to `turn` from its rest (the joint's own frame:
-- -Z the nose, +Y up, +X the dragon's right).
local function poseDragonJoint(rig: DragonRig, name: string, turn: CFrame)
	local joint = rig.joints[name]
	if joint then
		joint.motor.C0 = joint.rest * turn
	end
end

-- One frame of the rigged dragon's animation (the notes at WYRM_RIG_NAME).
local function animateDragon(rig: DragonRig, now: number, deltaTime: number)
	rig.flapPhase += deltaTime * DRAGON_FLAP_RATE * 2 * math.pi
	local phase = rig.flapPhase
	-- The shot's strength now: up in a snap, then easing away.
	local shot = 0
	local shotAt = rig.shotAt
	if shotAt then
		local since = now - shotAt
		if since >= DRAGON_SHOT_SECONDS then
			rig.shotAt = nil
		elseif since < DRAGON_SHOT_SNAP_SECONDS then
			-- Eased in and out, so the pose arrives without a jolt.
			local share = since / DRAGON_SHOT_SNAP_SECONDS
			shot = share * share * (3 - 2 * share)
		else
			local left = 1 - (since - DRAGON_SHOT_SNAP_SECONDS) / (DRAGON_SHOT_SECONDS - DRAGON_SHOT_SNAP_SECONDS)
			shot = left * left
		end
	end
	local idle = 1 - 0.7 * shot

	-- THE WINGS. A beat whose downstroke is quicker than its upstroke; up
	-- is positive. The shot drives all three pieces down together.
	local function beat(lag: number): number
		local at = phase - lag
		return math.sin(at + 0.35 * math.sin(at))
	end
	local shoulder = (DRAGON_SHOULDER_SWING * beat(0) - DRAGON_WING_DROOP) * idle - DRAGON_SHOT_WINGS * shot
	local elbow = DRAGON_ELBOW_SWING * beat(DRAGON_ELBOW_LAG) * idle - DRAGON_SHOT_WINGS * 0.5 * shot
	local wrist = DRAGON_WRIST_SWING * beat(DRAGON_WRIST_LAG) * idle - DRAGON_SHOT_WINGS * 0.35 * shot
	-- The right wing lifts by rolling one way about the nose, the left the
	-- other.
	for _, side in DRAGON_SIDES do
		poseDragonJoint(rig, side.name .. "Wing", CFrame.Angles(0, 0, math.rad(shoulder) * side.roll))
		poseDragonJoint(rig, side.name .. "Wing2", CFrame.Angles(0, 0, math.rad(elbow) * side.roll))
		poseDragonJoint(rig, side.name .. "Wing3", CFrame.Angles(0, 0, math.rad(wrist) * side.roll))
	end

	-- THE BODY: up as the wings come down, nodding with it; kicked back
	-- and nose-up by a shot.
	local lift = -beat(0.5) * DRAGON_BODY_LIFT * idle
	local nod = DRAGON_BODY_NOD * beat(0.9) * idle + 6 * shot
	poseDragonJoint(rig, "Torso", CFrame.new(0, lift, DRAGON_SHOT_KICK * shot) * CFrame.Angles(math.rad(nod), 0, 0))
	-- THE HEAD: level against the body's nod, looking slowly about; thrust
	-- down the line of a shot.
	poseDragonJoint(
		rig,
		"Head",
		CFrame.Angles(
			math.rad(-nod * 0.8 * idle - DRAGON_SHOT_HEAD * shot),
			rig.headYaw + math.rad(DRAGON_HEAD_LOOK * math.sin(now * 0.7) * idle),
			0
		)
	)
	-- THE JAW: breathing; wide open for a shot (down is negative).
	local jaw = DRAGON_JAW_REST + 2 * math.sin(now * 1.1)
	poseDragonJoint(rig, "LowerJaw", CFrame.Angles(math.rad(-(jaw * idle + DRAGON_SHOT_JAW * shot)), 0, 0))
	-- THE TAIL: trailing the beat, swaying; whipped up by a shot.
	poseDragonJoint(
		rig,
		"Tail",
		CFrame.Angles(
			math.rad(DRAGON_TAIL_SWING * beat(1.6) * idle - DRAGON_SHOT_TAIL * shot),
			math.rad(DRAGON_TAIL_SWAY * math.sin(now * 1.3) * idle),
			0
		)
	)
end

local function dismissWyrm(caster: Player)
	local wyrm = wyrms[caster]
	if not wyrm or wyrm.fading then
		return
	end
	wyrm.fading = true
	GameClock.Tween(wyrm.part, TweenInfo.new(WYRM_FADE_SECONDS), { Transparency = 1 }):Play()
	local rig = wyrm.rig
	if rig then
		for part in rig.parts do
			GameClock.Tween(part, TweenInfo.new(WYRM_FADE_SECONDS), { Transparency = 1 }):Play()
		end
		for _, emitter in rig.emitters do
			emitter.Enabled = false
		end
	end
	local light = wyrm.part:FindFirstChildOfClass("PointLight")
	if light then
		GameClock.Tween(light, TweenInfo.new(WYRM_FADE_SECONDS), { Brightness = 0 }):Play()
	end
	GameClock.Delay(WYRM_FADE_SECONDS, function()
		if wyrms[caster] == wyrm then
			wyrms[caster] = nil
		end
		if wyrm.rig then
			wyrm.rig.model:Destroy()
		else
			wyrm.part:Destroy()
		end
	end)
end

local function summonWyrm(payload: Payload)
	local caster = payload.Caster
	local character = caster and caster.Character
	local root = character and wyrmAnchorPart(character)
	if not caster or not root then
		return
	end
	local expiresAt = GameClock.Now() + math.max(payload.Duration - elapsedOf(payload), 0)
	local existing = wyrms[caster]
	if existing and not existing.fading then
		existing.expiresAt = expiresAt
		return
	end
	-- The authored dragon when it is there, else the prototype cube.
	local vfxFolder = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	local template = vfxFolder and vfxFolder:FindFirstChild(WYRM_MODEL_NAME)
	local templatePart = if template and template:IsA("BasePart")
		then template
		elseif template then template:FindFirstChildWhichIsA("BasePart", true)
		else nil
	local part: BasePart
	local opaque: number
	local modelRotation: CFrame
	local rig = buildDragonRig(vfxFolder)
	if rig then
		-- The Root: never seen, it carries the dragon.
		part = rig.model.PrimaryPart :: BasePart
		opaque = 1
		modelRotation = CFrame.identity
	elseif templatePart then
		part = templatePart:Clone()
		part.Name = "FrostWyrm"
		part.Anchored = true
		part.CanCollide = false
		part.CanQuery = false
		part.CanTouch = false
		part.CastShadow = false
		opaque = WYRM_MODEL_TRANSPARENCY
		modelRotation = WYRM_MODEL_ROTATION
	else
		part = makePart("FrostWyrm", WYRM_SIZE, ICE_COLOR)
		opaque = WYRM_TRANSPARENCY
		modelRotation = CFrame.identity
	end
	part.Transparency = 1
	local home = wyrmHome(wyrmFrame(character, root), 0)
	local rotation =
		CFrame.lookAt(Vector3.zero, root.CFrame.LookVector * Vector3.new(1, 0, 1) + Vector3.new(0, 0, 1e-4))
	part.CFrame = CFrame.new(home) * rotation * modelRotation
	local light = Instance.new("PointLight")
	light.Color = ICE_COLOR
	light.Brightness = 0
	light.Range = 14
	light.Parent = part
	if rig then
		rig.model.Parent = effectsFolder()
		for rigPart, authored in rig.parts do
			GameClock.Tween(rigPart, TweenInfo.new(WYRM_FADE_SECONDS), { Transparency = authored }):Play()
		end
	else
		part.Parent = effectsFolder()
	end
	GameClock.Tween(part, TweenInfo.new(WYRM_FADE_SECONDS), { Transparency = opaque }):Play()
	GameClock.Tween(light, TweenInfo.new(WYRM_FADE_SECONDS), { Brightness = 2 }):Play()
	local startLook = root.CFrame.LookVector
	wyrms[caster] = {
		yaw = math.atan2(-startLook.X, -startLook.Z),
		yawVelocity = 0,
		part = part,
		rig = rig,
		rotation = rotation,
		modelRotation = modelRotation,
		expiresAt = expiresAt,
		facing = nil,
		faceAt = nil,
		faceUntil = 0,
		fading = false,
		velocity = Vector3.zero,
		orbitAngle = 0,
		orbitTarget = 0,
		orbitNextMoveAt = 0,
		bobPhase = orbitRandom:NextNumber() * 2 * math.pi,
	}
end

-- Icy Arctic Fowl's shard: the server's flight (RelicGimmickService/Frost
-- flyShard, the Fowl's data). It rises out of the floor lying level and
-- fading in (parts, decals), already turning toward its Target as it
-- comes up (SHARD_START_YAW off it, on it by the end of the hang), then
-- flies at it gathering speed.
-- The server says where it burst ("IceShardEnd", Duration = the shard's
-- id): the first enemy it touched, which may not be its Target. Without
-- that packet it bursts on its Target or when its time is up.
local SHARD_END_GRACE_SECONDS = 0.5
-- How far off its target (radians, about the vertical) the shard's nose
-- points as it surfaces.
local SHARD_START_YAW = math.rad(130)
-- [caster's UserId .. ":" .. id] = ends that shard at a position.
local liveShards: { [string]: (Vector3) -> () } = {}

-- THE RELEASE GUST (2026-12-01): the Rasenshuriken throw's burst of wind
-- (GameAssets.VFX.Rasenshuriken.Release), small, where a Frost shot sets
-- off and facing the way it goes: at the dragon's mouth as it spits an
-- orb, and on an Icy Arctic Fowl shard as it leaves its hang. The scales
-- are of the size the spell plays it at.
local RELEASE_GUST_VFX = "Rasenshuriken/Release"
local FROST_ORB_RELEASE_SCALE = 0.5 -- 0.4 at first
local ICE_SHARD_RELEASE_SCALE = 0.375 -- 0.25 at first

local function releaseGust(at: Vector3, toward: Vector3, scale: number)
	local facing = if toward.Magnitude > 0.05 then toward.Unit else Vector3.new(0, 0, -1)
	local up = if math.abs(facing.Y) > 0.98 then Vector3.new(1, 0, 0) else Vector3.new(0, 1, 0)
	emitVFXPart(RELEASE_GUST_VFX, CFrame.lookAt(at, at + facing, up), nil, { Scale = scale })
end

local function shardKey(payload: Payload): string
	local caster = payload.Caster
	return tostring(if caster then caster.UserId else 0) .. ":" .. tostring(payload.Duration)
end

local function iceShard(payload: Payload)
	playRelicSound("IceShardLaunch", payload.From)
	local fowl = RelicData[RelicNames["Icy Arctic Fowl"]].data or {}
	local speed: number = fowl.shardSpeed or 70
	local acceleration: number = fowl.shardAcceleration or 220
	local contact: number = fowl.shardContact or 2.5
	local maxSeconds: number = fowl.shardMaxSeconds or 2
	local hover: number = fowl.shardHoverHeight or 4.5
	local riseSeconds: number = fowl.shardRiseSeconds or 0.4
	local aimSeconds: number = fowl.shardAimSeconds or 0.25
	local target = payload.Target
	local targetRoot = target and target:FindFirstChild("HumanoidRootPart")
	local ground = payload.From
	local top = ground + Vector3.new(0, hover, 0)
	local position = ground
	local aim = payload.To
	local holdSeconds = riseSeconds + aimSeconds
	-- Odd shards turn in from one side, even ones from the other.
	local yawSign = if (payload.Duration // 1) % 2 == 0 then 1 else -1

	-- The nose `alpha` of the way through the turn: level and
	-- SHARD_START_YAW off the target at 0, straight at it at 1.
	local function noseAt(alpha: number): Vector3
		local gap = aim - position
		local flat = Vector3.new(gap.X, 0, gap.Z)
		if flat.Magnitude < 0.05 then
			flat = Vector3.new(0, 0, -1)
		end
		local eased = alpha * alpha * (3 - 2 * alpha)
		local level = CFrame.Angles(0, yawSign * SHARD_START_YAW * (1 - eased), 0):VectorToWorldSpace(flat.Unit)
		local nose = if gap.Magnitude > 0.05 then level:Lerp(gap.Unit, eased) else level
		return if nose.Magnitude > 0.05 then nose.Unit else level
	end
	local facing = noseAt(0)

	local function frame(): CFrame
		local up = if math.abs(facing.Y) > 0.98 then Vector3.new(1, 0, 0) else Vector3.new(0, 1, 0)
		return CFrame.lookAt(position, position + facing, up)
	end

	-- The authored shard (its tip on -Z), else the prototype part (its long
	-- axis on Y).
	local prefab = spawnPrefab("IceShard", position, nil, facing)
	local shard: Part? = nil
	local emitters: { ParticleEmitter }? = nil
	if not prefab then
		local part = makePart("BlizzardShard", Vector3.new(0.8, 2.2, 0.8), ICE_COLOR)
		part.Transparency = 1
		part.Parent = effectsFolder()
		GameClock.Tween(part, TweenInfo.new(riseSeconds, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
			Transparency = 0.1,
		}):Play()
		emitters = statusEmitters("Chill", part)
		shard = part
	end
	-- The prefab's visible surfaces, faded in over the rise.
	local faded: { { instance: Instance, shown: number } } = {}
	if prefab then
		for _, descendant in prefab.model:GetDescendants() do
			if descendant:IsA("BasePart") or descendant:IsA("Decal") then
				local shown: number = (descendant :: any).Transparency
				if shown < 1 then
					table.insert(faded, { instance = descendant :: Instance, shown = shown });
					(descendant :: any).Transparency = 1
				end
			end
		end
	end
	local function fade(alpha: number)
		for _, entry in faded do
			(entry.instance :: any).Transparency = 1 - (1 - entry.shown) * alpha
		end
	end
	local function place()
		if prefab then
			prefab.model:PivotTo(frame())
		elseif shard then
			-- The part's long axis (Y) along its nose.
			shard.CFrame = frame() * CFrame.Angles(-math.pi / 2, 0, 0)
		end
	end
	place()

	local key = shardKey(payload)
	local connection: RBXScriptConnection? = nil
	local function finish(at: Vector3)
		if liveShards[key] == nil then
			return
		end
		liveShards[key] = nil
		if connection then
			connection:Disconnect()
		end
		playRelicSound("IceShardImpact", at)
		if not playPrefab("IceShardImpact", at, payload.Radius) then
			burst(at, payload.Radius, ICE_COLOR)
		end
		if prefab then
			stopPrefab(prefab, 1)
		elseif shard then
			retire(shard, emitters, 0.1, 1)
		end
	end
	liveShards[key] = finish

	local clock = elapsedOf(payload)
	local flown = 0
	local released = false
	connection = RunService.RenderStepped:Connect(function(frameSeconds: number)
		local deltaTime = GameClock.Dt(frameSeconds)
		clock += deltaTime
		if targetRoot and targetRoot:IsA("BasePart") and targetRoot.Parent then
			aim = targetRoot.Position
		end
		if clock < holdSeconds then
			-- Up out of the floor, slowing as it reaches its height, fading
			-- in and turning to its target the whole way; it is on it as
			-- the hang ends.
			local rise = math.min(clock / riseSeconds, 1)
			position = ground:Lerp(top, 1 - (1 - rise) * (1 - rise))
			fade(rise)
			facing = noseAt(clock / holdSeconds)
		else
			if #faded > 0 then
				fade(1)
				table.clear(faded)
			end
			-- The gust, once, as it leaves its hang.
			if not released then
				released = true
				releaseGust(position, aim - position, ICE_SHARD_RELEASE_SCALE)
			end
			flown += deltaTime
			local gap = aim - position
			if gap.Magnitude <= contact or flown >= maxSeconds + SHARD_END_GRACE_SECONDS then
				finish(position)
				return
			end
			facing = gap.Unit
			local step = math.min(speed, acceleration * flown) * deltaTime
			position += facing * math.min(step, gap.Magnitude)
		end
		place()
	end)
end

-- The server's word on where shard `Duration` of `Caster` burst.
local function iceShardEnd(payload: Payload)
	local finish = liveShards[shardKey(payload)]
	if finish then
		finish(payload.From)
	end
end

local function frostOrb(payload: Payload)
	local caster = payload.Caster
	local wyrm = caster and wyrms[caster]
	local from = if wyrm then wyrm.part.Position else payload.From
	local to = payload.To
	-- The rigged dragon spits it: from its mouth, with the shot's pose.
	local dragon = wyrm and wyrm.rig
	if dragon then
		dragon.shotAt = GameClock.Now()
		local mouth = dragon.mouth
		if mouth then
			from = mouth.Position
			for _, emitter in dragon.emitters do
				if emitter.Parent == mouth then
					emitter:Emit(DRAGON_SHOT_PUFF)
				end
			end
		end
	end
	if wyrm then
		local flat = (to - from) * Vector3.new(1, 0, 1)
		if flat.Magnitude > 0.05 then
			wyrm.facing = flat.Unit
			wyrm.faceAt = to
			wyrm.faceUntil = GameClock.Now() + WYRM_FACE_SECONDS
		end
	end
	local launched = GameClock.Now()
	playRelicSound("FrostOrbLaunch", from)
	releaseGust(from, to - from, FROST_ORB_RELEASE_SCALE)
	-- The authored orb, else the prototype ball.
	local prefab = spawnPrefab("FrostOrb", from, nil, to - from)
	local orb: Part? = nil
	local emitters: { ParticleEmitter }? = nil
	if not prefab then
		local ball = makePart("FrostOrb", Vector3.one * FROST_ORB_SIZE, ICE_COLOR)
		ball.Shape = Enum.PartType.Ball
		ball.Position = from
		ball.Parent = effectsFolder()
		emitters = statusEmitters("Chill", ball)
		local light = Instance.new("PointLight")
		light.Color = ICE_COLOR
		light.Brightness = 2
		light.Range = 8
		light.Parent = ball
		orb = ball
	end
	-- Home on the Target's root (where it last was once it is gone), at
	-- the server's speed, starting as far along as the packet is late.
	local target = payload.Target
	local targetRoot = target and target:FindFirstChild("HumanoidRootPart")
	local speed = (RelicData[RelicNames["Ice Dragon Slayer"]].data or {}).orbSpeed or 55
	local position = from
	local aim = to
	local flown = elapsedOf(payload)
	local connection: RBXScriptConnection
	connection = RunService.RenderStepped:Connect(function(deltaTime: number)
		local step = speed * (deltaTime + flown)
		flown = 0
		if targetRoot and targetRoot:IsA("BasePart") and targetRoot.Parent then
			aim = targetRoot.Position
		end
		local gap = aim - position
		local done = gap.Magnitude <= step + ORB_CONTACT_STUDS
		position = if done then aim else position + gap.Unit * step
		if prefab then
			prefab.model:PivotTo(
				if gap.Magnitude > 0.05 then CFrame.lookAt(position, position + gap) else CFrame.new(position)
			)
		elseif orb then
			orb.Position = position
		end
		if done or GameClock.Now() - launched >= ORB_MAX_SECONDS then
			connection:Disconnect()
			playRelicSound("FrostOrbImpact", position)
			if not playPrefab("FrostOrbImpact", position, payload.Radius) then
				burst(position, payload.Radius, ICE_COLOR)
			end
			if prefab then
				stopPrefab(prefab, 1)
			elseif orb then
				retire(orb, emitters, 0.1, 1)
			end
		end
	end)
end

local function stepWyrms(deltaTime: number)
	local now = GameClock.Now()
	local orbitEase = 1 - math.exp(-SpiritCompanionData.IDLE_ORBIT_EASE_PER_SECOND * deltaTime)
	for caster, wyrm in wyrms do
		local character = caster.Character
		local anchor = character and wyrmAnchorPart(character)
		if not anchor or not caster.Parent then
			dismissWyrm(caster)
			continue
		end
		if now >= wyrm.expiresAt then
			dismissWyrm(caster)
		end

		-- Dwell near a shoulder, then drift to the other (the companion's
		-- idle orbit).
		if now >= wyrm.orbitNextMoveAt then
			wyrm.orbitTarget = pickOrbitTarget(wyrm.orbitAngle)
			wyrm.orbitNextMoveAt = now
				+ orbitRandom:NextNumber(
					SpiritCompanionData.IDLE_ORBIT_DWELL_MIN_SECONDS,
					SpiritCompanionData.IDLE_ORBIT_DWELL_MAX_SECONDS
				)
		end
		wyrm.orbitAngle += (wyrm.orbitTarget - wyrm.orbitAngle) * orbitEase
		local frame = wyrmFrame(character, anchor)
		local home = wyrmHome(frame, wyrm.orbitAngle)

		-- Strip last frame's bob, spring toward home, bob again on top.
		local bobAmplitude = SpiritCompanionData.BOB_AMPLITUDE * WYRM_SCALE
		local current = wyrm.part.CFrame
		local unbobbed = current.Position - Vector3.new(0, math.sin(wyrm.bobPhase) * bobAmplitude, 0)
		local position
		if (home - unbobbed).Magnitude > SpiritCompanionData.TELEPORT_SNAP_DISTANCE then
			wyrm.velocity = Vector3.zero
			position = home
		else
			position, wyrm.velocity = smoothDamp(unbobbed, home, wyrm.velocity, WYRM_SMOOTH_TIME, deltaTime)
		end
		wyrm.bobPhase += deltaTime * (2 * math.pi / SpiritCompanionData.BOB_CYCLE_SECONDS)
		position += Vector3.new(0, math.sin(wyrm.bobPhase) * bobAmplitude, 0)

		local look = if wyrm.facing and now < wyrm.faceUntil then wyrm.facing else frame.LookVector
		local faceAt = wyrm.faceAt
		if faceAt and now < wyrm.faceUntil then
			local toward = (faceAt - position) * Vector3.new(1, 0, 1)
			if toward.Magnitude > 1 then
				look = toward.Unit
			end
		end
		-- The facing as an angle about Y, swung toward the wanted one the
		-- short way round (see HOW IT TURNS).
		local wantedYaw = math.atan2(-look.X, -look.Z)
		local gap = (wantedYaw - wyrm.yaw + math.pi) % (2 * math.pi) - math.pi
		local swung
		swung, wyrm.yawVelocity = smoothDampNumber(0, gap, wyrm.yawVelocity, WYRM_TURN_SMOOTH_TIME, deltaTime)
		wyrm.yaw += swung
		wyrm.rotation = CFrame.Angles(0, wyrm.yaw, 0)
		wyrm.part.CFrame = CFrame.new(position) * wyrm.rotation * wyrm.modelRotation
		local dragon = wyrm.rig
		if dragon then
			-- The head covers what the body has still to turn, up to its
			-- limit.
			local limit = math.rad(DRAGON_HEAD_TURN_MAX)
			local headWanted = math.clamp(gap - swung, -limit, limit)
			dragon.headYaw, dragon.headYawVelocity = smoothDampNumber(
				dragon.headYaw,
				headWanted,
				dragon.headYawVelocity,
				DRAGON_HEAD_TURN_SMOOTH_TIME,
				deltaTime
			)
			animateDragon(dragon, now, deltaTime)
		end
	end
end

--[ Phoenix: the Blaze pet ]--

-- THE PHOENIX (2026-12-07, the user's design; rebuilt twice the same day).
-- GameAssets.VFX.PhoenixRigged, all flat cards (the relic's meshes are
-- Roblox's and can be neither cut nor read, so the cards are pictures of
-- them, a decal on each face): per wing five feather WEDGES (LeftWing1..5,
-- RightWing1..5, 1 the lowest fan, 5 the arm), each on its own Motor6D
-- "Joint" from Body at the shoulder; and the body as a chain of four
-- (BodyChest from Body, then BodyBelly, BodyTail, BodyTailTip, each
-- hinged on the one before at the waist, the tail's root and its middle),
-- its front art on the front face and its back art on the back. Body is an
-- invisible hub. Frame: -Z the beak, +Y up the spine, +X the bird's right;
-- the anchored Root carries the rest. It follows its owner as the Frost
-- Dragon does (the same spring, drift and bob), on the other shoulder when
-- both are out, and is animated in code every frame (animatePhoenix):
--   POSE    flying, not standing (upright it read as "a flying limping
--           fish"): pitched PHOENIX_PITCH forward, head up and leading,
--           tail streaming out behind, facing its owner's way; leaning
--           further the faster it flies and banking into its turns.
--   FLAP    every wedge turns about the spine, so with the body laid
--           forward the wings beat down and up (in their own plane, the
--           first try, they swept forward and back like fanning). The arm
--           leads and each lower fan trails it (PHOENIX_WEDGES), the
--           downstroke quicker than the upstroke; the body heaves on it.
--   BODY    the chain ripples after the beat, each card later and further
--           than the one before (PHOENIX_BODY_CHAIN), a slow wag runs down
--           it, and the tail swings out against a turn.
--   STRIKE  on its burst (PhoenixPetBurst): the wings throw up with the
--           feathers fanned wide, the body rears and the tail flares, for
--           PHOENIX_STRIKE_SECONDS.
local PHOENIX_RIG_NAME = "PhoenixRigged"
local PHOENIX_COLOR = Color3.fromRGB(255, 140, 40)
local PHOENIX_FADE_SECONDS = 0.35
local PHOENIX_SMOOTH_TIME = 0.4
local PHOENIX_TURN_SMOOTH_TIME = 0.6
-- Its place: the dragon's, a little higher (it is a smaller body).
local PHOENIX_ORBIT_BASE = WYRM_ORBIT_BASE + Vector3.new(0, 1.5, 0)
-- The flying pose (degrees): pitched forward, PHOENIX_SPEED_PITCH more per
-- stud a second it flies (up to PHOENIX_SPEED_PITCH_MAX), and banked
-- PHOENIX_BANK per radian a second it turns (up to PHOENIX_BANK_MAX).
local PHOENIX_PITCH = 40
local PHOENIX_SPEED_PITCH = 1
local PHOENIX_SPEED_PITCH_MAX = 8
local PHOENIX_BANK = 14
local PHOENIX_BANK_MAX = 28
-- Its size over the asset's (2026-12-07, the user's call: bigger, in
-- place of turning it to the camera, which they did not want).
local PHOENIX_SCALE = 1.4
-- Beats a second, and the wings' beat (degrees, + down): about
-- PHOENIX_FLAP_MIDDLE, PHOENIX_FLAP_SWING either way, the authored V
-- opened PHOENIX_WING_SPREAD so they reach out to the sides.
local PHOENIX_FLAP_RATE = 1.5
local PHOENIX_FLAP_MIDDLE = 4
local PHOENIX_FLAP_SWING = 24
local PHOENIX_WING_SPREAD = 18
local PHOENIX_BODY_BOB = 0.18
local PHOENIX_BODY_HEAVE = 5
-- Each wedge: its lag behind the arm (radians of the beat), its share of
-- the swing, and how far it fans (degrees) in a strike.
local PHOENIX_WEDGES = {
	{ lag = 0.9, swing = 0.65, fan = 12 },
	{ lag = 0.68, swing = 0.9, fan = 4 },
	{ lag = 0.45, swing = 0.95, fan = -6 },
	{ lag = 0.22, swing = 1, fan = -16 },
	{ lag = 0, swing = 1, fan = -26 },
}
-- The body chain, chest first (degrees, each on the card before it): its
-- lag behind the beat (radians), how far it curls out of its plane with
-- the beat and wags in it, the curl it holds (- streams the tail out
-- behind), and how far it flares in a strike.
local PHOENIX_BODY_CHAIN = {
	{ name = "BodyChest", lag = 0.5, curl = -3, wag = 1.5, hold = 0, flare = -6 },
	{ name = "BodyBelly", lag = 0.9, curl = 5, wag = 4, hold = -4, flare = 6 },
	{ name = "BodyTail", lag = 1.4, curl = 8, wag = 7, hold = -8, flare = 10 },
	{ name = "BodyTailTip", lag = 1.9, curl = 11, wag = 10, hold = -8, flare = 14 },
}
-- The wag's own rate (a second), slower than the beat, and the share of
-- the bank each tail card swings out by.
local PHOENIX_WAG_RATE = 0.55
local PHOENIX_TAIL_TURN = 0.35
-- The strike: up in PHOENIX_STRIKE_SNAP_SECONDS, eased off over the rest.
local PHOENIX_STRIKE_SECONDS = 0.6
local PHOENIX_STRIKE_SNAP_SECONDS = 0.12
local PHOENIX_STRIKE_REAR = 18
local PHOENIX_STRIKE_WINGS_UP = 35
local PHOENIX_STRIKE_LIFT = 0.5
-- Its burst (2026-12-07, third pass: the user wanted it around them,
-- brighter, more orange and more fire, not an explosion), every piece's
-- colours pushed to flame orange and lit (phoenixFire):
--   the Flaming Bo Staff's fire particles (its burst's "Part" alone, the
--   slash and wind taken out), PHOENIX_CORE_SCALE of the burst's size,
--   a little shorter-lived and thinner than the staff's own (the user:
--   too strong, too long at 1.5x);
--   a ring of PHOENIX_RING_COLUMNS flame columns round the owner (the Fire
--   Blast's cast flames, streaming PHOENIX_RING_STREAM_SECONDS), lit one
--   after another round the ring;
--   the Rasenshuriken's ground charge swirling under them.
local PHOENIX_CORE_VFX = "RelicFX/BoStaffBurst/Part"
local PHOENIX_CORE_AUTHORED_RADIUS = 6.62
local PHOENIX_CORE_SCALE = 0.7
local PHOENIX_CORE_LIFETIME_SCALE = 0.9
local PHOENIX_CORE_EMIT_SCALE = 0.8
local PHOENIX_CORE_LIFT = 1.2
-- The bo staff's slash and wind are its own look; its Filler whited the
-- middle out once lit.
local PHOENIX_CORE_DROPS = { Slash = true, Wind = true, Filler = true }
local PHOENIX_RING_VFX = "Fire Blast/CastFX"
local PHOENIX_RING_KEEPS = { Flame = true, Flame1 = true, Dust = true }
local PHOENIX_RING_COLUMNS = 6
local PHOENIX_RING_SHARE = 0.5
local PHOENIX_RING_MAX_RADIUS = 5
local PHOENIX_RING_SCALE = 0.85
local PHOENIX_RING_STREAM_SECONDS = 0.18
local PHOENIX_RING_STAGGER_SECONDS = 0.03
local PHOENIX_RING_SECONDS = 0.8
local PHOENIX_FLARE_VFX = "Rasenshuriken/GroundCharge"
local PHOENIX_FLARE_SCALE = 0.5
local PHOENIX_FLARE_SECONDS = 0.45
local PHOENIX_FIRE_ORANGE = Color3.fromRGB(255, 150, 30)
local PHOENIX_FIRE_SHIFT = 0.75
local PHOENIX_FIRE_LIGHT = 0.45
local PHOENIX_FIRE_BRIGHTNESS = 1.4
local PHOENIX_SNAP_STUDS = 12
-- Its wings: which way each turns in its plane to go down (about the
-- bird's forward axis) and out of it to beat down (about the spine).
local PHOENIX_SIDES = {
	{ name = "LeftWing", down = 1, beat = -1 },
	{ name = "RightWing", down = -1, beat = 1 },
}

type PhoenixRig = {
	model: Model,
	root: BasePart,
	joints: { [string]: DragonJoint },
	parts: { [BasePart]: number },
	decals: { [Decal]: number },
	flapPhase: number,
	wagPhase: number,
	strikeAt: number?,
}

type Phoenix = {
	rig: PhoenixRig,
	light: PointLight,
	expiresAt: number,
	fading: boolean,
	yaw: number,
	yawVelocity: number,
	velocity: Vector3,
	orbitAngle: number,
	orbitTarget: number,
	orbitNextMoveAt: number,
	bobPhase: number,
}

local phoenixes: { [Player]: Phoenix } = {}

-- A fresh, invisible copy of the rigged phoenix; nil without the asset.
local function buildPhoenixRig(): PhoenixRig?
	local vfxFolder = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	local template = vfxFolder and vfxFolder:FindFirstChild(PHOENIX_RIG_NAME)
	if not template or not template:IsA("Model") or not template.PrimaryPart then
		return nil
	end
	local model = template:Clone()
	model.Name = "PhoenixPet"
	-- Scaled before the joints' rest poses are read (ScaleTo scales them).
	model:ScaleTo(model:GetScale() * PHOENIX_SCALE)
	local joints: { [string]: DragonJoint } = {}
	local parts: { [BasePart]: number } = {}
	local decals: { [Decal]: number } = {}
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("Decal") then
			decals[descendant] = descendant.Transparency
			descendant.Transparency = 1
		elseif descendant:IsA("BasePart") then
			if descendant.Transparency < 1 then
				parts[descendant] = descendant.Transparency
				descendant.Transparency = 1
			end
			local motor = descendant:FindFirstChild("Joint")
			if motor and motor:IsA("Motor6D") then
				joints[descendant.Name] = { motor = motor, rest = motor.C0 }
			end
		end
	end
	return {
		model = model,
		root = model.PrimaryPart :: BasePart,
		joints = joints,
		parts = parts,
		decals = decals,
		flapPhase = orbitRandom:NextNumber() * 2 * math.pi,
		wagPhase = orbitRandom:NextNumber() * 2 * math.pi,
		strikeAt = nil,
	}
end

local function posePhoenixJoint(rig: PhoenixRig, name: string, turn: CFrame)
	local joint = rig.joints[name]
	if joint then
		joint.motor.C0 = joint.rest * turn
	end
end

-- One frame of the phoenix's animation (see THE PHOENIX): `turnRate` is
-- its yaw rate (radians a second, + to its left) and `speed` how fast it
-- flies (studs a second).
local function animatePhoenix(rig: PhoenixRig, now: number, deltaTime: number, turnRate: number, speed: number)
	rig.flapPhase += deltaTime * PHOENIX_FLAP_RATE * 2 * math.pi
	rig.wagPhase += deltaTime * PHOENIX_WAG_RATE * 2 * math.pi
	local strike = 0
	local strikeAt = rig.strikeAt
	if strikeAt then
		local since = now - strikeAt
		if since >= PHOENIX_STRIKE_SECONDS then
			rig.strikeAt = nil
		elseif since < PHOENIX_STRIKE_SNAP_SECONDS then
			local share = since / PHOENIX_STRIKE_SNAP_SECONDS
			strike = share * share * (3 - 2 * share)
		else
			local left = 1
				- (since - PHOENIX_STRIKE_SNAP_SECONDS) / (PHOENIX_STRIKE_SECONDS - PHOENIX_STRIKE_SNAP_SECONDS)
			strike = left * left
		end
	end
	local idle = 1 - 0.85 * strike
	-- A beat whose downstroke is quicker than its return (+1 wings down).
	local function beatAt(phase: number): number
		return math.sin(phase + 0.35 * math.sin(phase))
	end
	local beat = beatAt(rig.flapPhase)
	for index, wedge in PHOENIX_WEDGES do
		local flap = (PHOENIX_FLAP_MIDDLE + PHOENIX_FLAP_SWING * wedge.swing * beatAt(rig.flapPhase - wedge.lag)) * idle
			- PHOENIX_STRIKE_WINGS_UP * strike
		local spread = PHOENIX_WING_SPREAD + wedge.fan * strike
		for _, side in PHOENIX_SIDES do
			posePhoenixJoint(
				rig,
				side.name .. index,
				CFrame.Angles(0, 0, math.rad(spread) * side.down) * CFrame.Angles(0, math.rad(flap) * side.beat, 0)
			)
		end
	end
	-- The body: laid forward, further the faster it flies, banked into a
	-- turn, rising and heaving on the downstroke; a strike rears it.
	local bank = math.clamp(turnRate * PHOENIX_BANK, -PHOENIX_BANK_MAX, PHOENIX_BANK_MAX)
	local pitch = PHOENIX_PITCH + math.min(speed * PHOENIX_SPEED_PITCH, PHOENIX_SPEED_PITCH_MAX)
	local lift = beat * PHOENIX_BODY_BOB * idle + PHOENIX_STRIKE_LIFT * strike
	local lean = -pitch + PHOENIX_BODY_HEAVE * beat * idle + PHOENIX_STRIKE_REAR * strike
	posePhoenixJoint(
		rig,
		"Body",
		CFrame.new(0, lift, 0) * CFrame.Angles(0, 0, math.rad(bank)) * CFrame.Angles(math.rad(lean), 0, 0)
	)
	-- The chain ripples after the beat and the wag, swings out against the
	-- turn, and flares in a strike.
	for index, card in PHOENIX_BODY_CHAIN do
		local curl = card.hold + card.curl * beatAt(rig.flapPhase - card.lag) * idle + card.flare * strike
		local wag = card.wag * math.sin(rig.wagPhase - card.lag)
		if index > 1 then
			wag += bank * PHOENIX_TAIL_TURN / (#PHOENIX_BODY_CHAIN - 1)
		end
		posePhoenixJoint(rig, card.name, CFrame.Angles(math.rad(curl), 0, math.rad(wag)))
	end
end

local function dismissPhoenix(caster: Player)
	local phoenix = phoenixes[caster]
	if not phoenix or phoenix.fading then
		return
	end
	phoenix.fading = true
	for part in phoenix.rig.parts do
		GameClock.Tween(part, TweenInfo.new(PHOENIX_FADE_SECONDS), { Transparency = 1 }):Play()
	end
	for decal in phoenix.rig.decals do
		GameClock.Tween(decal, TweenInfo.new(PHOENIX_FADE_SECONDS), { Transparency = 1 }):Play()
	end
	GameClock.Tween(phoenix.light, TweenInfo.new(PHOENIX_FADE_SECONDS), { Brightness = 0 }):Play()
	GameClock.Delay(PHOENIX_FADE_SECONDS, function()
		if phoenixes[caster] == phoenix then
			phoenixes[caster] = nil
		end
		phoenix.rig.model:Destroy()
	end)
end

-- PhoenixSummon: Caster's phoenix is up for Duration more (the server's
-- keep-alive, once a second while the relic is held).
local function summonPhoenix(payload: Payload)
	local caster = payload.Caster
	local character = caster and caster.Character
	local anchor = character and wyrmAnchorPart(character)
	if not caster or not anchor then
		return
	end
	local expiresAt = GameClock.Now() + math.max(payload.Duration - elapsedOf(payload), 0)
	local existing = phoenixes[caster]
	if existing and not existing.fading then
		existing.expiresAt = expiresAt
		return
	end
	local rig = buildPhoenixRig()
	if not rig then
		return
	end
	local frame = wyrmFrame(character, anchor)
	rig.root.CFrame = CFrame.new((frame * CFrame.new(PHOENIX_ORBIT_BASE)).Position) * (frame - frame.Position)
	local light = Instance.new("PointLight")
	light.Color = PHOENIX_COLOR
	light.Brightness = 0
	light.Range = 12
	light.Parent = rig.root
	rig.model.Parent = effectsFolder()
	for part, authored in rig.parts do
		GameClock.Tween(part, TweenInfo.new(PHOENIX_FADE_SECONDS), { Transparency = authored }):Play()
	end
	for decal, authored in rig.decals do
		GameClock.Tween(decal, TweenInfo.new(PHOENIX_FADE_SECONDS), { Transparency = authored }):Play()
	end
	GameClock.Tween(light, TweenInfo.new(PHOENIX_FADE_SECONDS), { Brightness = 1.5 }):Play()
	local look = frame.LookVector
	phoenixes[caster] = {
		rig = rig,
		light = light,
		expiresAt = expiresAt,
		fading = false,
		yaw = math.atan2(-look.X, -look.Z),
		yawVelocity = 0,
		velocity = Vector3.zero,
		orbitAngle = 0,
		orbitTarget = 0,
		orbitNextMoveAt = 0,
		bobPhase = orbitRandom:NextNumber() * 2 * math.pi,
	}
end

-- Every emitter in `root` pushed to flame orange and lit, never past
-- PHOENIX_FIRE_LIGHT (the overlapping pieces burned white at full light).
local function phoenixFire(root: Instance)
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			local keypoints = {}
			for _, keypoint in descendant.Color.Keypoints do
				table.insert(
					keypoints,
					ColorSequenceKeypoint.new(
						keypoint.Time,
						keypoint.Value:Lerp(PHOENIX_FIRE_ORANGE, PHOENIX_FIRE_SHIFT)
					)
				)
			end
			descendant.Color = ColorSequence.new(keypoints)
			descendant.LightEmission = PHOENIX_FIRE_LIGHT
			descendant.Brightness = PHOENIX_FIRE_BRIGHTNESS
		end
	end
end

-- PhoenixPetBurst: Caster's phoenix strikes, and its burst goes off round
-- the owner (From), Radius wide (see the burst's constants).
local function phoenixPetBurst(payload: Payload)
	local caster = payload.Caster
	local phoenix = caster and phoenixes[caster]
	if phoenix and not phoenix.fading then
		phoenix.rig.strikeAt = GameClock.Now()
	end
	local at = payload.From
	playRelicSound("BoStaffBurst", at)
	emitVFXPart(PHOENIX_FLARE_VFX, CFrame.new(at), nil, {
		GroundSnapDistance = PHOENIX_SNAP_STUDS,
		Scale = PHOENIX_FLARE_SCALE,
		Lifetime = PHOENIX_FLARE_SECONDS,
		Prepare = function(clone: BasePart)
			phoenixFire(clone)
		end,
	})
	local core = emitVFXPart(PHOENIX_CORE_VFX, CFrame.new(at + Vector3.new(0, PHOENIX_CORE_LIFT, 0)), nil, {
		Scale = payload.Radius / PHOENIX_CORE_AUTHORED_RADIUS * PHOENIX_CORE_SCALE,
		LifetimeScale = PHOENIX_CORE_LIFETIME_SCALE,
		EmitScale = PHOENIX_CORE_EMIT_SCALE,
		Prepare = function(clone: BasePart)
			for _, descendant in clone:GetDescendants() do
				if PHOENIX_CORE_DROPS[descendant.Name] and descendant:IsA("ParticleEmitter") then
					descendant:Destroy()
				end
			end
			phoenixFire(clone)
		end,
	})
	if not core then
		burst(at, payload.Radius, PHOENIX_COLOR)
	end
	local ringRadius = math.min(payload.Radius * PHOENIX_RING_SHARE, PHOENIX_RING_MAX_RADIUS)
	local startAngle = math.random() * 2 * math.pi
	for index = 1, PHOENIX_RING_COLUMNS do
		local angle = startAngle + (index - 1) * 2 * math.pi / PHOENIX_RING_COLUMNS
		local point = at + Vector3.new(math.cos(angle), 0, math.sin(angle)) * ringRadius
		emitVFXPart(PHOENIX_RING_VFX, CFrame.new(point), nil, {
			GroundSnapDistance = PHOENIX_SNAP_STUDS,
			Scale = PHOENIX_RING_SCALE,
			Lifetime = PHOENIX_RING_SECONDS,
			DelayOffset = (index - 1) * PHOENIX_RING_STAGGER_SECONDS,
			Prepare = function(clone: BasePart)
				for _, descendant in clone:GetDescendants() do
					if descendant:IsA("ParticleEmitter") then
						if PHOENIX_RING_KEEPS[descendant.Name] then
							descendant.Enabled = false
							descendant:SetAttribute("EmitDuration", PHOENIX_RING_STREAM_SECONDS)
						else
							descendant:Destroy()
						end
					elseif descendant:IsA("Light") then
						descendant:Destroy()
					end
				end
				phoenixFire(clone)
			end,
		})
	end
end

local function stepPhoenixes(deltaTime: number)
	local now = GameClock.Now()
	local orbitEase = 1 - math.exp(-SpiritCompanionData.IDLE_ORBIT_EASE_PER_SECOND * deltaTime)
	for caster, phoenix in phoenixes do
		local character = caster.Character
		local anchor = character and wyrmAnchorPart(character)
		if not anchor or not caster.Parent or now >= phoenix.expiresAt then
			dismissPhoenix(caster)
			if not anchor then
				continue
			end
		end
		-- The other shoulder from the Frost Dragon when both are out, else
		-- its own drift.
		local wyrm = wyrms[caster]
		if wyrm and not wyrm.fading then
			phoenix.orbitTarget = -wyrm.orbitTarget
		elseif now >= phoenix.orbitNextMoveAt then
			phoenix.orbitTarget = pickOrbitTarget(phoenix.orbitAngle)
			phoenix.orbitNextMoveAt = now
				+ orbitRandom:NextNumber(
					SpiritCompanionData.IDLE_ORBIT_DWELL_MIN_SECONDS,
					SpiritCompanionData.IDLE_ORBIT_DWELL_MAX_SECONDS
				)
		end
		phoenix.orbitAngle += (phoenix.orbitTarget - phoenix.orbitAngle) * orbitEase
		local frame = wyrmFrame(character, anchor :: BasePart)
		local home = (frame * CFrame.Angles(0, phoenix.orbitAngle, 0) * CFrame.new(PHOENIX_ORBIT_BASE)).Position

		local bobAmplitude = SpiritCompanionData.BOB_AMPLITUDE * WYRM_SCALE
		local root = phoenix.rig.root
		local unbobbed = root.Position - Vector3.new(0, math.sin(phoenix.bobPhase) * bobAmplitude, 0)
		local position
		if (home - unbobbed).Magnitude > SpiritCompanionData.TELEPORT_SNAP_DISTANCE then
			phoenix.velocity = Vector3.zero
			position = home
		else
			position, phoenix.velocity = smoothDamp(unbobbed, home, phoenix.velocity, PHOENIX_SMOOTH_TIME, deltaTime)
		end
		phoenix.bobPhase += deltaTime * (2 * math.pi / SpiritCompanionData.BOB_CYCLE_SECONDS)
		position += Vector3.new(0, math.sin(phoenix.bobPhase) * bobAmplitude, 0)

		-- It faces its owner's way, swung round smoothly.
		local look = frame.LookVector
		local wantedYaw = math.atan2(-look.X, -look.Z)
		local gap = (wantedYaw - phoenix.yaw + math.pi) % (2 * math.pi) - math.pi
		local swung
		swung, phoenix.yawVelocity = smoothDampNumber(0, gap, phoenix.yawVelocity, PHOENIX_TURN_SMOOTH_TIME, deltaTime)
		phoenix.yaw += swung
		root.CFrame = CFrame.new(position) * CFrame.Angles(0, phoenix.yaw, 0)
		local flat = phoenix.velocity * Vector3.new(1, 0, 1)
		animatePhoenix(phoenix.rig, now, deltaTime, phoenix.yawVelocity, flat.Magnitude)
	end
end

--[ Takedown and dodge relics (2026-12-07) ]--

-- Each borrows pieces of other effects in the game (2026-12-07, the
-- user's call: none a copy of another relic's look), picked in a
-- playtest with the bursts frozen side by side.
-- Ice Nova (fourth pass, the user's call: the icicle impact itself, just
-- slightly larger, then 20% more, then 2.0, then 2.3 with the 15-stud Nova
-- of 2026-12-08, 2.0 having been sized for 13): the Icy Arctic Fowl's icicle impact as
-- authored, at NOVA_SCALE, one emission. (Earlier passes scaled it to the Nova's
-- Radius, stretched its lifetime and added a second wave: too strong.)
local NOVA_IMPACT_VFX = "RelicFX/IceShardImpact/Icy Arctic Fowl Ice Shard [Impact]"
local NOVA_SCALE = 2.3
local NOVA_LIFT = 1.5
local VENOM_BURST_PREFAB = "PoisonCrater/Crater"
local VENOM_BURST_SCALE = 0.6
local SHEEP_SPARK_VFX = "Chidori/Impact"
local SHEEP_SPARK_TINT = Color3.fromRGB(175, 150, 255)
-- The Chidori impact's size at Scale 1 (studs of radius), and the most
-- any of its particles may glow (it whites out scaled up at full light).
local SHEEP_SPARK_AUTHORED_RADIUS = 3
local SHEEP_SPARK_LIGHT = 0.5
local SANDWICH_VFX = "Ninetails/Stomp"
local SANDWICH_TINT = Color3.fromRGB(235, 195, 140)
local SANDWICH_SCALE = 0.5

-- Korblox Spell Book's Ice Nova (see NOVA_IMPACT_VFX).
local function iceNova(payload: Payload)
	playRelicSound("IceShardImpact", payload.From)
	local at = CFrame.new(payload.From + Vector3.new(0, NOVA_LIFT, 0))
	if not emitVFXPart(NOVA_IMPACT_VFX, at, nil, { Scale = NOVA_SCALE }) then
		burst(payload.From, payload.Radius, ICE_COLOR)
	end
	shockDust(payload.From, payload.Radius or 10, ICE_DUST_TINT)
end

-- Mechatronic Spider: VenomBurst on the enemy (the poison crater's green
-- impact). Its arrows are real shots since 2026-12-07
-- (RelicShotVFXController's SpiderArrowShot).

local function venomBurst(payload: Payload)
	local tint = toxicColorFor(payload.Caster)
	if not playBorrowed(VENOM_BURST_PREFAB, groundBelow(payload.From), VENOM_BURST_SCALE, nil) then
		burst(payload.From, 3, tint)
	end
end

-- Static Shock Sheep's Perfect Dodge blast: the Chidori's impact web,
-- violet, out to the blast's Radius, and SHEEP_ARCS small white
-- lightning arcs flicking out from it. It goes off where the dodger is
-- as this client sees them (the server's position is a beat behind a
-- dodge) and stays there (it rode along with them, welded, for an hour).
local SHEEP_ARCS = 6
-- Its ground shockwave's dust, a pale violet.
local SHEEP_DUST_TINT = Color3.fromRGB(225, 215, 255)
-- Its dust out to the blast's edge and fuller (2026-12-08: at the nova's
-- 0.7 and 0.6 it barely showed round a 6-stud blast).
local SHEEP_DUST_SCALE = 1.68 -- 1.4 until 2026-12-13 (the user's call: 20% bigger)
local SHEEP_DUST_EMIT_SCALE = 1
-- And Sparkle Time Hoverboard's take-off dust under it, as it is (2026-12-13,
-- the user's call): GroundDust whole and untinted, puffs and debris.
local SHEEP_PUFF_SCALE = 0.66 -- 0.55 for an hour on 2026-12-13
local SHEEP_PUFF_EMIT_SCALE = 0.6
-- The lightning web's particles live this many times their authored
-- lifetime (2026-12-08: it was over in well under a second).
local SHEEP_SPARK_LIFETIME_SCALE = 1.8
-- The web's particles at this share of the blast's size (2026-12-08:
-- at full size they read too large).
local SHEEP_SPARK_SIZE = 0.8
local SHEEP_ARC_COLOR = Color3.new(1, 1, 1)
local function sheepArcs(at: Vector3, radius: number)
	local start = math.random() * 2 * math.pi
	for index = 1, SHEEP_ARCS do
		local angle = start + (index - 1) / SHEEP_ARCS * 2 * math.pi + (math.random() - 0.5) * 0.6
		local reach = radius * (0.45 + math.random() * 0.4)
		local from = at + Vector3.new(math.cos(angle), 0, math.sin(angle)) * 0.8
		local to = at + Vector3.new(math.cos(angle) * reach, (math.random() - 0.6) * 2.5, math.sin(angle) * reach)
		local points = boltPoints(from, to, 4, 0.45)
		drawLine(points, 0.3, SHEEP_ARC_COLOR, 0.7)
		drawLine(points, 0.1, SHEEP_ARC_COLOR, 0)
	end
end
local function sheepBlast(payload: Payload)
	local character = payload.Caster and payload.Caster.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	local at = if root and root:IsA("BasePart") then root.Position else payload.From
	playRelicSound("SheepBlast", at)
	emitVFXPart(SHEEP_SPARK_VFX, CFrame.new(at), nil, {
		Tint = SHEEP_SPARK_TINT,
		Scale = payload.Radius / SHEEP_SPARK_AUTHORED_RADIUS * SHEEP_SPARK_SIZE,
		Prepare = function(prepared: BasePart)
			for _, descendant in prepared:GetDescendants() do
				if descendant:IsA("ParticleEmitter") then
					descendant.LightEmission = math.min(descendant.LightEmission, SHEEP_SPARK_LIGHT)
					descendant.Lifetime = NumberRange.new(
						descendant.Lifetime.Min * SHEEP_SPARK_LIFETIME_SCALE,
						descendant.Lifetime.Max * SHEEP_SPARK_LIFETIME_SCALE
					)
				end
			end
		end,
	})
	sheepArcs(at, payload.Radius)
	shockDust(at, payload.Radius, SHEEP_DUST_TINT, SHEEP_DUST_SCALE, SHEEP_DUST_EMIT_SCALE)
	emitVFXPart(FROST_DUST_VFX, if root and root:IsA("BasePart") then root.CFrame else CFrame.new(at), nil, {
		GroundSnapDistance = FROST_DUST_SNAP_STUDS,
		Scale = SHEEP_PUFF_SCALE,
		EmitScale = SHEEP_PUFF_EMIT_SCALE,
	})
end

-- Leland the Lolturtle (Space Sandwich's until 2026-12-08): the Nine Tails' stomp, small and earthen, where the
-- Fractured enemy fell.
-- (Ghost Dragon's fire ring on each tick went 2026-12-08: the relic,
-- renamed Phoenix, shows its ticks with the PhoenixParticle aura.)

local function sandwichFeast(payload: Payload)
	emitVFXPart(SANDWICH_VFX, CFrame.new(payload.From), nil, {
		GroundSnapDistance = PHOENIX_SNAP_STUDS,
		Tint = SANDWICH_TINT,
		Scale = SANDWICH_SCALE,
	})
end

--[ Orbiting Shield ]--

local function orbitConfig(): (number, number, number)
	local row = RelicData[RelicNames["Spartan Sword and Shield"]]
	local data = (row and row.data) or {}
	return data.orbitRadius or 9, data.orbitSecondsPerTurn or 2.6, data.shields or 2
end

local function destroyShield(shield: Shield)
	for _, part in shield.parts do
		part:Destroy()
	end
end

local function keepShield(payload: Payload)
	local caster = payload.Caster
	if not caster then
		return
	end
	local expiresAt = GameClock.Now() + math.max(payload.Duration - elapsedOf(payload), 0)
	local shield = shields[caster]
	if shield and not shield.fading then
		shield.expiresAt = expiresAt
		return
	end
	if shield then
		destroyShield(shield)
	end
	local _, _, count = orbitConfig()
	local parts: { BasePart } = {}
	for _ = 1, count do
		local part = makePart("OrbitingShield", SHIELD_SIZE * 0.4, STONE_COLOR, Enum.Material.Slate)
		part.Transparency = 1
		part.Parent = effectsFolder()
		GameClock.Tween(
			part,
			TweenInfo.new(SHIELD_FADE_SECONDS, Enum.EasingStyle.Back, Enum.EasingDirection.Out),
			{ Transparency = 0, Size = SHIELD_SIZE }
		):Play()
		table.insert(parts, part)
	end
	shields[caster] = { parts = parts, expiresAt = expiresAt, fading = false }
end

-- The local clock's offset onto the server's, eased (SHIELD_CLOCK_RATE).
local clockOffset: number? = nil

local function stepShields(deltaTime: number)
	local now = GameClock.Now()
	local radius, secondsPerTurn = orbitConfig()
	local target = GameClock.Now() - now
	clockOffset = if clockOffset
		then clockOffset + (target - clockOffset) * (1 - math.exp(-SHIELD_CLOCK_RATE * deltaTime))
		else target
	-- The server's angle, from the shared clock; the slabs spread evenly.
	local base = ((now + (clockOffset :: number)) / secondsPerTurn) * math.pi * 2
	for caster, shield in shields do
		local character = caster.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if not root or not root:IsA("BasePart") then
			shields[caster] = nil
			destroyShield(shield)
			continue
		end
		-- Gone at the keep-alive's end (the server re-sends once a second
		-- while the relic is owned; 2026-10-31, no Stonebound gate any
		-- more); they keep orbiting while they fade.
		if not shield.fading and now >= shield.expiresAt then
			shield.fading = true
			for _, part in shield.parts do
				GameClock.Tween(
					part,
					TweenInfo.new(SHIELD_FADE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
					{ Transparency = 1, Size = SHIELD_SIZE * 0.4 }
				):Play()
			end
			GameClock.Delay(SHIELD_FADE_SECONDS, function()
				if shields[caster] == shield then
					shields[caster] = nil
				end
				destroyShield(shield)
			end)
		end
		for index, part in shield.parts do
			local angle = base + (index - 1) * (math.pi * 2 / #shield.parts)
			local offset = Vector3.new(math.cos(angle), 0, math.sin(angle)) * radius
			local position = root.Position + offset + SHIELD_LIFT
			part.CFrame = CFrame.lookAt(position, position + offset)
		end
	end
end

--[ 2026-10-30 prototypes ]--

-- Witches Brew's puddle: Frost Field's disc in poison green.
local function toxicPuddle(payload: Payload)
	local puddle = spawnPrefab("WitchesBrewPuddle", payload.From, payload.Radius, nil, venomTintFor(payload.Caster))
	if puddle then
		loopAt(
			BREW_PUDDLE_LOOP_SOUND_ID,
			payload.From,
			BREW_PUDDLE_LOOP_VOLUME,
			math.max(payload.Duration - elapsedOf(payload), 0.2)
		)
		GameClock.Delay(math.max(payload.Duration - elapsedOf(payload), 0.2), function()
			stopPrefab(puddle, 1.5)
		end)
		return
	end
	local radius = payload.Radius
	local disc = makePart("ToxicPuddle", Vector3.new(0.3, radius * 2, radius * 2), toxicColorFor(payload.Caster))
	disc.Shape = Enum.PartType.Cylinder
	disc.Transparency = 1
	disc.CFrame = CFrame.new(payload.From + Vector3.new(0, 0.15, 0)) * CFrame.Angles(0, 0, math.rad(90))
	disc.Parent = effectsFolder()
	GameClock.Tween(disc, TweenInfo.new(0.25), { Transparency = 0.6 }):Play()
	local emitters = statusEmitters("Poison", disc)
	GameClock.Delay(math.max(payload.Duration - elapsedOf(payload), 0.2), function()
		retire(disc, emitters, 0.4, 1.5)
	end)
end

-- Rubber Chicken Launcher: a crackling ball stuck to its Target for the
-- fuse (the server's ShockBurst packet is the detonation).
local function staticCharge(payload: Payload)
	local target = payload.Target
	local targetRoot = target and target:FindFirstChild("HumanoidRootPart")
	local shockColor = shockColorFor(payload.Caster)
	local ball = makePart("StaticCharge", Vector3.one * STATIC_CHARGE_SIZE, shockColor)
	ball.Shape = Enum.PartType.Ball
	ball.Transparency = 0.2
	ball.Position = payload.From
	ball.Parent = effectsFolder()
	local light = Instance.new("PointLight")
	light.Color = shockColor
	light.Brightness = 3
	light.Range = 8
	light.Parent = ball
	local emitters = statusEmitters("Shock", ball)
	local lastSpark = 0
	animate(payload.Duration, elapsedOf(payload), function(alpha: number)
		local anchor = if targetRoot
				and targetRoot:IsA("BasePart")
				and targetRoot.Parent
			then targetRoot.Position
			else ball.Position
		-- Swells and flickers faster as the fuse runs out.
		local pulse = 1 + 0.25 * math.sin(alpha * alpha * 60)
		ball.Size = Vector3.one * STATIC_CHARGE_SIZE * (1 + alpha * 0.8) * pulse
		ball.Position = anchor + Vector3.new(0, 1.5, 0)
		if GameClock.Now() - lastSpark > 0.25 - alpha * 0.18 then
			lastSpark = GameClock.Now()
			local spark = ball.Position
				+ Vector3.new(math.random() - 0.5, math.random() - 0.5, math.random() - 0.5).Unit * 3
			bolt(ball.Position, spark, true)
		end
	end, function()
		retire(ball, emitters, 0.1, 1)
	end)
end

-- Hailstorm: a dark cloud over the zone and a frosted ring on the ground
-- for its Duration; each shard is its own HailShard packet.
local function hailstorm(payload: Payload)
	local radius = payload.Radius
	local ring = makePart("HailstormRing", Vector3.new(0.2, radius * 2, radius * 2), ICE_COLOR)
	ring.Shape = Enum.PartType.Cylinder
	ring.Transparency = 1
	ring.CFrame = CFrame.new(payload.From + Vector3.new(0, 0.12, 0)) * CFrame.Angles(0, 0, math.rad(90))
	ring.Parent = effectsFolder()
	local cloud = makePart("HailstormCloud", Vector3.new(radius * 2.2, 2.5, radius * 2.2), Color3.fromRGB(70, 90, 120))
	cloud.Material = Enum.Material.SmoothPlastic
	cloud.Shape = Enum.PartType.Ball
	cloud.Transparency = 1
	cloud.Position = payload.From + Vector3.new(0, HAIL_CLOUD_HEIGHT, 0)
	cloud.Parent = effectsFolder()
	GameClock.Tween(ring, TweenInfo.new(0.3), { Transparency = 0.8 }):Play()
	GameClock.Tween(cloud, TweenInfo.new(0.3), { Transparency = 0.35 }):Play()
	local emitters = statusEmitters("Chill", cloud)
	GameClock.Delay(math.max(payload.Duration - elapsedOf(payload), 0.2), function()
		retire(ring, nil, 0.4)
		retire(cloud, emitters, 0.5, 1.5)
	end)
end

local function hailShard(payload: Payload)
	local shard = makePart("HailShard", HAIL_SHARD_SIZE, ICE_COLOR)
	shard.Transparency = 0.1
	shard.CFrame = CFrame.new(payload.From)
	shard.Parent = effectsFolder()
	local from, to = payload.From, payload.To
	animate(payload.Duration, elapsedOf(payload), function(alpha: number)
		shard.CFrame = CFrame.new(from:Lerp(to, alpha * alpha))
	end, function()
		shard:Destroy()
		burst(to, payload.Radius * 0.6, ICE_COLOR)
	end)
end

-- Korblox Ice Claws: a translucent ice sphere on its caster, kept alive by the
-- server's once-a-second re-send like the Orbiting Shield.
local function dismissShell(caster: Player)
	local shell = shells[caster]
	if not shell or shell.fading then
		return
	end
	shell.fading = true
	GameClock.Tween(shell.part, TweenInfo.new(ICE_SHELL_FADE_SECONDS), { Transparency = 1 }):Play()
	GameClock.Delay(ICE_SHELL_FADE_SECONDS, function()
		if shells[caster] == shell then
			shells[caster] = nil
		end
		shell.part:Destroy()
	end)
end

local function keepIceShell(payload: Payload)
	local caster = payload.Caster
	if not caster then
		return
	end
	local expiresAt = GameClock.Now() + math.max(payload.Duration - elapsedOf(payload), 0)
	local shell = shells[caster]
	if shell and not shell.fading then
		shell.expiresAt = expiresAt
		return
	end
	local part = makePart("IceShell", Vector3.one * ICE_SHELL_SIZE * 0.6, ICE_COLOR, Enum.Material.Glass)
	part.Shape = Enum.PartType.Ball
	part.Transparency = 1
	part.Position = payload.From
	part.Parent = effectsFolder()
	GameClock.Tween(
		part,
		TweenInfo.new(ICE_SHELL_FADE_SECONDS, Enum.EasingStyle.Back, Enum.EasingDirection.Out),
		{ Transparency = ICE_SHELL_TRANSPARENCY, Size = Vector3.one * ICE_SHELL_SIZE }
	):Play()
	shells[caster] = { part = part, expiresAt = expiresAt, fading = false }
end

local function stepShells()
	local now = GameClock.Now()
	for caster, shell in shells do
		local character = caster.Character
		local found = character and character:FindFirstChild("HumanoidRootPart")
		local root: BasePart? = if found and found:IsA("BasePart") then found else nil
		if not root or not caster.Parent or now >= shell.expiresAt then
			dismissShell(caster)
		end
		if root then
			shell.part.Position = root.Position
		end
	end
end

-- The shatter: a big frost burst and a ring of shards flung outward.
local function iceShellShatter(payload: Payload)
	burst(payload.From, payload.Radius, ICE_COLOR)
	for index = 1, 10 do
		local angle = index / 10 * math.pi * 2
		local outward = Vector3.new(math.cos(angle), 0.15, math.sin(angle))
		local shard = makePart("IceShellShard", Vector3.new(0.6, 0.6, 2), ICE_COLOR)
		shard.Transparency = 0.1
		local from = payload.From
		local to = from + outward * payload.Radius
		shard.CFrame = CFrame.lookAt(from, to)
		shard.Parent = effectsFolder()
		animate(0.3, 0, function(alpha: number)
			shard.CFrame = CFrame.lookAt(from:Lerp(to, alpha), to)
		end, function()
			retire(shard, nil, 0.2)
		end)
	end
end

-- The Katana's PRIMED state (2026-11-01): worn like an aura for Duration,
-- GameAssets.Auras.Overcharged cloned onto the caster's root (2026-11-27;
-- a ball of Shock sparks over their head before, and still when that
-- asset is missing). The server re-sends it with Duration 0 to end it
-- early once the prime is spent.
local PRIME_AURA_NAME = "Overcharged"
local PRIME_AURA_LINGER_SECONDS = 1
local PRIME_AURA_EXTRA_RATE = 1

local function dismissPrime(caster: Player)
	local prime = primes[caster]
	if not prime or prime.fading then
		return
	end
	prime.fading = true
	primes[caster] = nil
	if prime.sound then
		endLoop(prime.sound)
	end
	if prime.part then
		retire(prime.part, prime.emitters, PRIME_FADE_SECONDS)
	end
	if prime.aura then
		for _, emitter in prime.emitters do
			emitter.Enabled = false
		end
		for _, piece in prime.aura do
			GameClock.Debris(piece, PRIME_AURA_LINGER_SECONDS)
		end
	end
end

-- The Overcharged rig on `root`: its pieces and their emitters, streaming,
-- with their EmitCount thrown at once so it shows the moment it is
-- primed. Nil when the asset is missing.
local function primeAura(root: BasePart, color: Color3): ({ Instance }?, { ParticleEmitter })
	local auras = ReplicatedStorage.GameAssets:FindFirstChild("Auras")
	local template = auras and auras:FindFirstChild(PRIME_AURA_NAME)
	if not template then
		return nil, {}
	end
	local pieces: { Instance } = {}
	local emitters: { ParticleEmitter } = {}
	for _, child in template:GetChildren() do
		local piece = child:Clone()
		piece.Parent = root
		table.insert(pieces, piece)
		for _, descendant in piece:GetDescendants() do
			if descendant:IsA("ParticleEmitter") then
				-- Its owner's Shock colour (2026-11-28): purple, or Coil
				-- Shocked's yellow.
				descendant.Color = ColorSequence.new(color)
				-- One more a second than authored (2026-11-30): a particle
				-- died a frame before the next was born, so the aura blinked.
				descendant.Rate += PRIME_AURA_EXTRA_RATE
				descendant.Enabled = true
				descendant:Emit(numberAttribute(descendant, "EmitCount") or 1)
				table.insert(emitters, descendant)
			end
		end
	end
	return pieces, emitters
end

local function keepStormPrime(payload: Payload)
	local caster = payload.Caster
	if not caster then
		return
	end
	if payload.Duration <= 0 then
		dismissPrime(caster)
		return
	end
	local expiresAt = GameClock.Now() + math.max(payload.Duration - elapsedOf(payload), 0)
	local prime = primes[caster]
	if prime and not prime.fading then
		prime.expiresAt = expiresAt
		return
	end
	local character = caster.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if root and root:IsA("BasePart") then
		local aura, auraEmitters = primeAura(root, shockColorFor(caster))
		if aura then
			primes[caster] = {
				part = nil,
				aura = aura,
				sound = nil,
				emitters = auraEmitters,
				expiresAt = expiresAt,
				lastSpark = 0,
				fading = false,
			}
			return
		end
	end
	local shockColor = shockColorFor(caster)
	local part = makePart("StormPrime", Vector3.one * PRIME_SIZE, shockColor)
	part.Shape = Enum.PartType.Ball
	part.Transparency = 0.5
	part.Position = payload.From + Vector3.new(0, PRIME_HEIGHT, 0)
	part.Parent = effectsFolder()
	local light = Instance.new("PointLight")
	light.Color = shockColor
	light.Brightness = 1.5
	light.Range = 8
	light.Parent = part
	primes[caster] = {
		part = part,
		aura = nil,
		sound = nil,
		emitters = statusEmitters("Shock", part),
		expiresAt = expiresAt,
		lastSpark = 0,
		fading = false,
	}
end

local function stepPrimes()
	local now = GameClock.Now()
	for caster, prime in primes do
		local character = caster.Character
		local found = character and character:FindFirstChild("HumanoidRootPart")
		local root: BasePart? = if found and found:IsA("BasePart") then found else nil
		if not root or not caster.Parent or now >= prime.expiresAt then
			dismissPrime(caster)
			continue
		end
		local part = prime.part
		if not part then
			-- The authored aura rides the root by itself.
			continue
		end
		part.Position = root.Position + Vector3.new(0, PRIME_HEIGHT, 0)
		if now - prime.lastSpark > PRIME_SPARK_SECONDS then
			prime.lastSpark = now
			local away = Vector3.new(math.random() - 0.5, math.random() - 0.5, math.random() - 0.5).Unit
			bolt(part.Position, part.Position + away * PRIME_SPARK_REACH, true)
		end
	end
end

-- Melted (Fire Breathing Friend): GameAssets.Auras.Melted on the mob while
-- the attribute is set (a temporary green-fire stand-in for now).
local function setMelted(model: Model, melted: boolean)
	local existing = meltedFire[model]
	if melted and not existing then
		local root = model:FindFirstChild("HumanoidRootPart")
		if not root or not root:IsA("BasePart") then
			return
		end
		meltedFire[model] = statusEmitters("Melted", root)
	elseif not melted and existing then
		meltedFire[model] = nil
		for _, emitter in existing do
			emitter.Enabled = false
			GameClock.Debris(emitter, 1.5)
		end
	end
end

local function watchMelted(model: Model)
	model:GetAttributeChangedSignal(Attributes.Melted):Connect(function()
		setMelted(model, model:GetAttribute(Attributes.Melted) == true)
	end)
	model.AncestryChanged:Connect(function()
		if not model.Parent then
			meltedFire[model] = nil
		end
	end)
	if model:GetAttribute(Attributes.Melted) == true then
		setMelted(model, true)
	end
end

--[ Ban Hammer ]--

-- The Ban Hammer relic model (getRelicModelTemplate: the tree / rarity
-- layout, the old flat one, or anywhere under Relics by name) drops onto
-- the executed enemy and lands in Duration. A plain red block stands in if
-- the asset is gone.
--
-- 2026-11-29: it falls STRAIGHT upside down (the display model holds the
-- hammer at an angle, and the old flip kept that angle), fading in over
-- the first part of the fall; on landing it squashes against the floor,
-- springs back and fades away.
local function banHammer(payload: Payload)
	local template = getRelicModelTemplate(RelicNames["Ban Hammer"])
	local hammer: PVInstance
	if template and (template:IsA("Model") or template:IsA("BasePart")) then
		local clone = template:Clone()
		if clone:IsA("Model") then
			clone:ScaleTo(clone:GetScale() * BAN_HAMMER_SCALE)
		end
		-- The display model's rarity dressing (its Legendary sparkle, any
		-- beam, trail, light or highlight) stays off the falling hammer
		-- (2026-12-27, the user's call: it showed for a moment).
		for _, descendant in clone:GetDescendants() do
			if
				descendant:IsA("ParticleEmitter")
				or descendant:IsA("Beam")
				or descendant:IsA("Trail")
				or descendant:IsA("Light")
				or descendant:IsA("Highlight")
			then
				descendant:Destroy()
			end
		end
		hammer = clone :: any
	else
		hammer = makePart("BanHammer", Vector3.new(3, 6, 3), BAN_COLOR, Enum.Material.SmoothPlastic)
	end
	local parts: { BasePart } = {}
	if hammer:IsA("BasePart") then
		table.insert(parts, hammer)
	end
	for _, descendant in (hammer :: Instance):GetDescendants() do
		if descendant:IsA("BasePart") then
			table.insert(parts, descendant)
		end
	end
	-- The hammer itself: the biggest part that can be seen (the display
	-- model also carries an invisible primary part).
	local body: BasePart? = nil
	local baseTransparency: { [BasePart]: number } = {}
	for _, part in parts do
		part.Anchored = true
		part.CanCollide = false
		part.CanQuery = false
		part.CanTouch = false
		baseTransparency[part] = part.Transparency
		if part.Transparency < 1 then
			local volume = part.Size.X * part.Size.Y * part.Size.Z
			if not body or volume > body.Size.X * body.Size.Y * body.Size.Z then
				body = part
			end
		end
	end

	-- Head straight down: the hammer's long axis, by the end the display
	-- model holds UP (its head), is turned onto world down.
	local orientation = hammer:GetPivot().Rotation
	local bodyLength = 0
	if body then
		local size = body.Size
		local axis = body.CFrame.UpVector
		bodyLength = size.Y
		if size.X >= size.Y and size.X >= size.Z then
			axis = body.CFrame.RightVector
			bodyLength = size.X
		elseif size.Z >= size.Y then
			axis = body.CFrame.ZVector
			bodyLength = size.Z
		end
		local head = if axis.Y >= 0 then axis else -axis
		local down = -Vector3.yAxis
		local cross = head:Cross(down)
		local dot = math.clamp(head:Dot(down), -1, 1)
		if cross.Magnitude > 1e-4 then
			orientation = CFrame.fromAxisAngle(cross.Unit, math.acos(dot)) * orientation
		elseif dot < 0 then
			orientation = CFrame.Angles(math.pi, 0, 0) * orientation
		end
	else
		orientation = CFrame.Angles(math.pi, 0, 0) * orientation
	end
	orientation = CFrame.Angles(0, math.random() * math.pi * 2, 0) * orientation

	-- Its head rests ON the floor: how far the pivot sits above the
	-- hammer's lowest point once it is turned.
	hammer:PivotTo(CFrame.new(payload.From) * orientation)
	local pivotAboveFloor = 0
	if body then
		pivotAboveFloor = payload.From.Y - (body.Position.Y - bodyLength / 2)
	else
		local extents = if hammer:IsA("Model") then hammer:GetExtentsSize() else (hammer :: BasePart).Size
		pivotAboveFloor = extents.Y / 2
	end
	local landing = payload.From + Vector3.new(0, pivotAboveFloor, 0)
	local top = landing + Vector3.new(0, BAN_HAMMER_DROP_HEIGHT, 0)

	local function setVisibility(visible: number)
		for _, part in parts do
			part.Transparency = 1 - (1 - baseTransparency[part]) * visible
		end
	end
	setVisibility(0)
	hammer:PivotTo(CFrame.new(top) * orientation)
	hammer.Parent = effectsFolder()
	-- The authored landing: its ring marks the spot at once and its blast is
	-- timed to the fall (0.35 s in, the relic's fallSeconds).
	local landed = playPrefab("BanHammerDrop", payload.From, payload.Radius)
	playRelicSound("BanHammerDrop", payload.From)
	animate(payload.Duration, elapsedOf(payload), function(alpha: number)
		local eased = alpha * alpha
		hammer:PivotTo(CFrame.new(top:Lerp(landing, eased)) * orientation)
		setVisibility(math.clamp(alpha / BAN_HAMMER_FADE_IN_SHARE, 0, 1))
	end, function()
		playRelicSound("BanHammerSmash", payload.From)
		if not landed then
			burst(payload.From, payload.Radius, BAN_COLOR)
			burst(payload.From, payload.Radius * 0.5, GOLD_COLOR)
		end

		-- The squash: flattened against the floor and widened, then back.
		-- Each part is resized along its own axes by how upright that axis
		-- is, and kept at its height over the floor times the squash; a
		-- part drawn by a SpecialMesh is resized through the mesh.
		local floor = payload.From
		local base: { { part: BasePart, cframe: CFrame, size: Vector3, mesh: SpecialMesh?, meshScale: Vector3 } } = {}
		for _, part in parts do
			local mesh = part:FindFirstChildOfClass("SpecialMesh")
			table.insert(base, {
				part = part,
				cframe = part.CFrame,
				size = part.Size,
				mesh = mesh,
				meshScale = if mesh then mesh.Scale else Vector3.one,
			})
		end
		local function squash(amount: number)
			local tall = 1 - (1 - BAN_HAMMER_SQUASH_HEIGHT) * amount
			local wide = 1 + (BAN_HAMMER_SQUASH_WIDTH - 1) * amount
			for _, entry in base do
				local rotation = entry.cframe.Rotation
				local function along(axis: Vector3): number
					return wide + (tall - wide) * axis.Y * axis.Y
				end
				local factor =
					Vector3.new(along(rotation.RightVector), along(rotation.UpVector), along(rotation.ZVector))
				local offset = entry.cframe.Position - floor
				local mesh = entry.mesh
				if mesh then
					mesh.Scale = entry.meshScale * factor
				else
					entry.part.Size = entry.size * factor
				end
				entry.part.CFrame = rotation + (floor + Vector3.new(offset.X * wide, offset.Y * tall, offset.Z * wide))
			end
		end
		local squashTotal = BAN_HAMMER_SQUASH_SECONDS + BAN_HAMMER_RECOVER_SECONDS
		animate(squashTotal, 0, function(alpha: number)
			local elapsed = alpha * squashTotal
			if elapsed < BAN_HAMMER_SQUASH_SECONDS then
				local t = elapsed / BAN_HAMMER_SQUASH_SECONDS
				squash(1 - (1 - t) * (1 - t))
			else
				local t = (elapsed - BAN_HAMMER_SQUASH_SECONDS) / BAN_HAMMER_RECOVER_SECONDS
				local wobble = math.cos(2 * math.pi * BAN_HAMMER_RECOVER_WOBBLES * t)
				squash(if t >= 1 then 0 else math.exp(-BAN_HAMMER_RECOVER_DAMPING * t) * wobble)
			end
		end, function()
			GameClock.Delay(BAN_HAMMER_HOLD_SECONDS, function()
				animate(BAN_HAMMER_FADE_SECONDS, 0, function(alpha: number)
					-- Eased both ways, so it neither pops nor lingers.
					setVisibility(1 - alpha * alpha * (3 - 2 * alpha))
				end, function()
					hammer:Destroy()
				end)
			end)
		end)
	end)
end

--[ Earth ]--

-- Earth Summoning Horn: a flat stone disc racing out to Radius over
-- Duration and thinning to nothing, with a small burst at its centre.
local function shockwave(payload: Payload)
	playVFXSound(GLOVES_SMASH_SOUND_PATHS, payload.From, GLOVES_SMASH_VOLUME)
	if playPrefab("GlovesSmash", payload.From, payload.Radius * GLOVES_SMASH_VISUAL_SCALE) then
		return
	end
	local radius = math.max(payload.Radius, 1)
	local duration = math.max(payload.Duration, 0.2)
	local disc = makePart("Shockwave", Vector3.new(SHOCKWAVE_THICKNESS, 0.5, 0.5), SHOCKWAVE_COLOR, Enum.Material.Slate)
	disc.Shape = Enum.PartType.Cylinder
	disc.Transparency = 0.2
	disc.CFrame = CFrame.new(payload.From + Vector3.new(0, SHOCKWAVE_LIFT, 0)) * CFrame.Angles(0, 0, math.rad(90))
	disc.Parent = effectsFolder()
	burst(payload.From, radius * 0.35, SHOCKWAVE_COLOR)
	animate(duration, elapsedOf(payload), function(alpha: number)
		local eased = 1 - (1 - alpha) * (1 - alpha)
		local diameter = math.max(eased * radius * 2, 0.5)
		disc.Size = Vector3.new(SHOCKWAVE_THICKNESS, diameter, diameter)
		disc.Transparency = 0.2 + alpha * 0.8
	end, function()
		disc:Destroy()
	end)
end

-- Golem's Hammer: the Tremor rig under the caster's feet, scaled to
-- Radius; its Explode and Main emitters burst and every authored Sound on
-- it plays (so a sound added in Studio needs no code change). A stone
-- burst stands in when the asset is missing.
local function quake(payload: Payload)
	local vfxFolder = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	local tremorFolder = vfxFolder and vfxFolder:FindFirstChild("Tremor")
	local template = tremorFolder and tremorFolder:FindFirstChild("Tremor")
	-- The authored quake (2026-11-26): a ring and a swirl gather for
	-- QUAKE_WINDUP_SECONDS, then the ground breaks, as the server's hit
	-- lands. The Tremor rig's sounds still play, on the break.
	if playPrefab("GolemQuake", payload.From, payload.Radius) then
		playRelicSound("GolemWindup", payload.From)
		playSoundsOf(template, payload.From, math.max(QUAKE_WINDUP_SECONDS - elapsedOf(payload), 0))
		return
	end
	if not template or not template:IsA("Model") then
		burst(payload.From, payload.Radius, STONE_COLOR)
		return
	end
	local tremor = template:Clone()
	tremor:ScaleTo(tremor:GetScale() * math.max(payload.Radius, 1) / QUAKE_VFX_AUTHORED_RADIUS)
	local emitters: { ParticleEmitter } = {}
	for _, descendant in tremor:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.Anchored = true
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
		elseif descendant:IsA("ParticleEmitter") then
			table.insert(emitters, descendant)
		end
	end
	tremor:PivotTo(CFrame.new(payload.From - Vector3.new(0, QUAKE_Y_OFFSET, 0)))
	tremor.Parent = effectsFolder()

	local earthTremor = tremor:FindFirstChild("EarthTremor")
	local explode = earthTremor and earthTremor:FindFirstChild("Explode")
	local main = earthTremor and earthTremor:FindFirstChild("Main")
	for _, emitter in emitters do
		if explode and emitter:IsDescendantOf(explode) then
			emitter:Emit(QUAKE_EMIT_COUNT)
		elseif main and emitter:IsDescendantOf(main) then
			emitter:Emit(1)
		end
	end
	for _, descendant in tremor:GetDescendants() do
		if descendant:IsA("Sound") then
			playLimited(descendant)
		end
	end
	GameClock.Delay(QUAKE_HOLD_SECONDS, function()
		for _, emitter in emitters do
			emitter.Enabled = false
		end
		GameClock.Debris(tremor, QUAKE_FADE_OUT_SECONDS)
	end)
end

--[ Poison bursts ]--

-- The Korblox Evil Eye impact (GameAssets.VFX.RelicFX.EvilEyeImpact) sized
-- to a burst of `radius`: authored as a point impact reaching about
-- EVIL_EYE_IMPACT_REACH studs. False when the asset is missing.
local EVIL_EYE_IMPACT_REACH = 4.5
local POISON_BURST_SOUND_ID = "rbxassetid://87048487607804"
local POISON_BURST_VOLUME = 0.5

local function poisonBurst(position: Vector3, radius: number, caster: Player?, volume: number?): boolean
	playSoundId(POISON_BURST_SOUND_ID, position, volume or POISON_BURST_VOLUME)
	return playPrefab("EvilEyeImpact", position, radius / EVIL_EYE_IMPACT_REACH, nil, venomTintFor(caster))
end

-- Witches Brew's bottle breaking where it landed.
local function toxicBurst(payload: Payload)
	if not poisonBurst(payload.From, payload.Radius, payload.Caster) then
		burst(payload.From, payload.Radius, toxicColorFor(payload.Caster))
	end
end

--[ Rot Eye ]--

-- Zombie Bomb's eye (2026-11-27): ONE per owner, floating at their
-- shoulder for as long as the server keeps re-sending it (RotEye, a
-- keep-alive; Duration is how long it stays past each). It fires a laser
-- (RotLaser) when its owner's gun shot hits a Poisoned enemy. Always its
-- authored colours: never Death Venom's purple.
-- It hovers the way the spirit companion does (SpiritCompanionData's idle
-- orbit): on an arc behind its owner's head, ROT_EYE_ORBIT_RADIUS out and
-- ROT_EYE_HEIGHT up, settling somewhere within ROT_EYE_ORBIT_DEGREES of
-- straight behind (left or right), dwelling, then drifting to a new spot,
-- with a slow bob. Higher than the companion: the eye is tall.
local ROT_EYE_HEIGHT = 4.8
local ROT_EYE_ORBIT_RADIUS = 2.6
local ROT_EYE_ORBIT_DEGREES = 60
-- A new spot is at least this fraction of the sweep from centre.
local ROT_EYE_ORBIT_MIN_MAGNITUDE = 0.45
local ROT_EYE_DWELL_MIN_SECONDS = 2
local ROT_EYE_DWELL_MAX_SECONDS = 5
local ROT_EYE_ORBIT_EASE_PER_SECOND = 0.9
local ROT_EYE_BOB_STUDS = 0.25
local ROT_EYE_BOB_CYCLE_SECONDS = 2.5
-- How quickly it catches up with its owner.
local ROT_EYE_FOLLOW_SECONDS = 0.12
local ROT_EYE_FLARE_NAME = "Texture [When Activated]"
-- The laser is a shot, not a channel: it flashes for ROT_LASER_SECONDS at
-- ROT_LASER_WIDTH_SCALE its authored width, then thins to nothing over
-- ROT_LASER_FADE_SECONDS. (2026-11-27: 0.35 s at the authored width was
-- hard to see; 0.55 + 0.25 s read as a drain.)
local ROT_LASER_SECONDS = 0.12
local ROT_LASER_FADE_SECONDS = 0.1
local ROT_LASER_WIDTH_SCALE = 2
-- Made to read in so short a flash (2026-11-27): the beam and the orbs at
-- its two ends draw ROT_LASER_Z_OFFSET studs toward the camera (over the
-- enemy and its other effects) and ROT_LASER_BRIGHTNESS brighter, unlit by
-- the room, and each end emitter throws ROT_LASER_END_BURST particles at
-- once (they are authored as slow streams that grow from nothing).
local ROT_LASER_Z_OFFSET = 2
local ROT_LASER_BRIGHTNESS = 1.75
local ROT_LASER_END_BURST = 4
local ROT_LASER_SPLASH_VOLUME = 0.3
-- The goop splash sits this far under the enemy's middle, where the beam
-- ends (2026-11-27: at the middle it covered the enemy).
local ROT_LASER_SPLASH_DROP = 1.5

type RotEye = {
	prefab: Prefab,
	position: Vector3,
	expiresAt: number,
	flare: ParticleEmitter?,
	-- Where on the arc it is and is drifting to, -1 (left) to 1 (right).
	orbit: number,
	orbitGoal: number,
	orbitMoveAt: number,
	bobPhase: number,
}
local rotEyes: { [Player]: RotEye } = {}

-- Where `eye` hovers now, in the world. Nil without its owner's character.
local function rotEyeHome(caster: Player, eye: RotEye): Vector3?
	local character = caster.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then
		return nil
	end
	local angle = math.rad(ROT_EYE_ORBIT_DEGREES) * eye.orbit
	local offset = Vector3.new(
		math.sin(angle) * ROT_EYE_ORBIT_RADIUS,
		ROT_EYE_HEIGHT + math.sin(eye.bobPhase) * ROT_EYE_BOB_STUDS,
		math.cos(angle) * ROT_EYE_ORBIT_RADIUS
	)
	return (root.CFrame * CFrame.new(offset)).Position
end

-- Drifts `eye` along its arc and bobs it, one frame on.
local function rotEyeDrift(eye: RotEye, frameSeconds: number)
	local now = GameClock.Now()
	if now >= eye.orbitMoveAt then
		local magnitude = orbitRandom:NextNumber(ROT_EYE_ORBIT_MIN_MAGNITUDE, 1)
		eye.orbitGoal = if orbitRandom:NextNumber() < 0.5 then -magnitude else magnitude
		eye.orbitMoveAt = now + orbitRandom:NextNumber(ROT_EYE_DWELL_MIN_SECONDS, ROT_EYE_DWELL_MAX_SECONDS)
	end
	eye.orbit += (eye.orbitGoal - eye.orbit) * (1 - math.exp(-ROT_EYE_ORBIT_EASE_PER_SECOND * frameSeconds))
	eye.bobPhase += frameSeconds * 2 * math.pi / ROT_EYE_BOB_CYCLE_SECONDS
end

local function rotEye(payload: Payload)
	local caster = payload.Caster
	if not caster then
		return
	end
	local expiresAt = GameClock.Now() + math.max(payload.Duration - elapsedOf(payload), 0)
	local existing = rotEyes[caster]
	if existing then
		existing.expiresAt = expiresAt
		return
	end
	local eye: RotEye = {
		prefab = nil :: any,
		position = Vector3.zero,
		expiresAt = expiresAt,
		flare = nil,
		orbit = 0.75,
		orbitGoal = 0.75,
		orbitMoveAt = GameClock.Now() + ROT_EYE_DWELL_MIN_SECONDS,
		bobPhase = 0,
	}
	local home = rotEyeHome(caster, eye)
	local prefab = if home then spawnPrefab("RotEye", home, ROT_EYE_SIZE / 2) else nil
	if not home or not prefab then
		return
	end
	local flare = prefab.model:FindFirstChild(ROT_EYE_FLARE_NAME, true)
	eye.prefab = prefab
	eye.position = home
	eye.flare = if flare and flare:IsA("ParticleEmitter") then flare else nil
	rotEyes[caster] = eye
	local connection: RBXScriptConnection
	connection = RunService.RenderStepped:Connect(function(frameSeconds: number)
		rotEyeDrift(eye, frameSeconds)
		local target = rotEyeHome(caster, eye)
		if not target or not caster.Parent or GameClock.Now() >= eye.expiresAt then
			connection:Disconnect()
			if rotEyes[caster] == eye then
				rotEyes[caster] = nil
			end
			stopPrefab(prefab, 0.6)
			return
		end
		eye.position = eye.position:Lerp(target, 1 - math.exp(-frameSeconds / ROT_EYE_FOLLOW_SECONDS))
		prefab.model:PivotTo(CFrame.new(eye.position))
	end)
end

-- The eye's laser at its Target: the authored beam strung from the eye to
-- the enemy (it follows both while it holds, then thins out), the eye's
-- flare while it fires, and a goop splash of Radius on the enemy.
local function rotLaser(payload: Payload)
	local caster = payload.Caster
	local eye = caster and rotEyes[caster]
	local from = if eye then eye.position else payload.From
	playRelicSound("RotLaser", from)
	local flare = eye and eye.flare
	if flare then
		flare.Enabled = true
		GameClock.Delay(ROT_LASER_SECONDS + ROT_LASER_FADE_SECONDS, function()
			if flare.Parent then
				flare.Enabled = false
			end
		end)
	end
	local target = payload.Target
	local targetRoot = target and target:FindFirstChild("HumanoidRootPart")
	local to = if targetRoot and targetRoot:IsA("BasePart") then targetRoot.Position else payload.To

	local drawn = false
	local laser = spawnPrefab("RotLaser", from)
	if laser then
		local startPart = laser.model:FindFirstChild("Start")
		local endPart = laser.model:FindFirstChild("End")
		if startPart and startPart:IsA("BasePart") and endPart and endPart:IsA("BasePart") then
			startPart.CFrame = CFrame.new(from)
			endPart.CFrame = CFrame.new(to)
			local widths: { [Beam]: number } = {}
			for _, descendant in laser.model:GetDescendants() do
				if descendant:IsA("Beam") then
					widths[descendant] = descendant.Width0 * ROT_LASER_WIDTH_SCALE
					descendant.Width0 = widths[descendant]
					descendant.Width1 = widths[descendant]
					descendant.ZOffset += ROT_LASER_Z_OFFSET
					descendant.Brightness *= ROT_LASER_BRIGHTNESS
					descendant.LightInfluence = 0
				elseif descendant:IsA("ParticleEmitter") then
					descendant.ZOffset += ROT_LASER_Z_OFFSET
					descendant.Brightness *= ROT_LASER_BRIGHTNESS
					descendant.LightInfluence = 0
					descendant:Emit(ROT_LASER_END_BURST)
				end
			end
			local total = ROT_LASER_SECONDS + ROT_LASER_FADE_SECONDS
			animate(total, 0, function(alpha: number)
				if eye and rotEyes[caster :: Player] == eye then
					startPart.CFrame = CFrame.new(eye.position)
				end
				if targetRoot and targetRoot:IsA("BasePart") and targetRoot.Parent then
					endPart.CFrame = CFrame.new(targetRoot.Position)
				end
				local fade = math.clamp((alpha * total - ROT_LASER_SECONDS) / ROT_LASER_FADE_SECONDS, 0, 1)
				for beam, width in widths do
					beam.Width0 = width * (1 - fade)
					beam.Width1 = width * (1 - fade)
				end
			end, function()
				stopPrefab(laser, 1)
			end)
			drawn = true
		else
			laser.model:Destroy()
		end
	end
	if not drawn then
		drawLine({ from, to }, 0.5, ROT_EYE_COLOR, 0.35)
	end
	-- The splash alone takes Death Venom's purple (Skeletal Scythe); the eye
	-- and its beam keep their authored colours.
	local splashAt = to - Vector3.new(0, ROT_LASER_SPLASH_DROP, 0)
	if not poisonBurst(splashAt, payload.Radius, caster, ROT_LASER_SPLASH_VOLUME) then
		burst(splashAt, payload.Radius, toxicColorFor(caster))
	end
end

--[ Dispatch ]--

local HANDLERS: { [string]: (Payload) -> () } = {
	FlameWave = flameWave,
	ThunderBlade = function(payload)
		travellingSlash(payload, THUNDER_BLADE_SIZE, BOLT_COLOR, nil, true)
	end,
	BanHammer = banHammer,
	PhoenixTrail = phoenixTrail,
	FrostField = frostField,
	IceShard = iceShard,
	IceShardEnd = iceShardEnd,
	ToxicBubble = function(payload)
		local toxicColor = toxicColorFor(payload.Caster)
		local bubble = makePart("ToxicBubble", Vector3.one * 1.1, toxicColor)
		bubble.Shape = Enum.PartType.Ball
		bubble.Transparency = 0.25
		lob(payload, bubble, toxicColor, false, ARC_HEIGHT)
	end,
	Bolt = function(payload)
		playRelicSound("ChainLightning", payload.To)
		ChainLightningVFXController:Play(payload.From, payload.Target, payload.To, payload.Caster)
	end,
	-- The ranged relics' straight shots (RelicShotVFXController).
	IceArrowShot = function(payload)
		RelicShotVFXController:Launch(payload)
	end,
	PaintballShot = function(payload)
		RelicShotVFXController:Launch(payload)
	end,
	-- The shooter's draw, Duration after the shot (the server's StartTime):
	-- the Paintball's and the Ice Arrow's (2026-11-08).
	PaintballDraw = function(payload)
		RelicShotVFXController:DoubleShot(payload.Caster, math.max(payload.Duration - elapsedOf(payload), 0))
	end,
	IceArrowDraw = function(payload)
		RelicShotVFXController:DoubleShot(payload.Caster, math.max(payload.Duration - elapsedOf(payload), 0))
	end,
	VolleyballShot = function(payload)
		RelicShotVFXController:Launch(payload)
	end,
	SpiderArrowShot = function(payload)
		RelicShotVFXController:Launch(payload)
	end,
	BrewShot = function(payload)
		RelicShotVFXController:Throw(payload)
	end,
	RelicShotEnd = function(payload)
		RelicShotVFXController:Land(payload)
	end,
	WyrmSummon = summonWyrm,
	-- The Blaze pet and its burst (2026-12-07).
	PhoenixSummon = summonPhoenix,
	PhoenixPetBurst = phoenixPetBurst,
	-- Korblox Spell Book, Mechatronic Spider, Static Shock Sheep (2026-12-07).
	IceNova = iceNova,
	VenomBurst = venomBurst,
	SheepBlast = sheepBlast,
	SandwichFeast = sandwichFeast,
	FrostOrb = frostOrb,
	OrbitShield = keepShield,
	-- 2026-10-30 prototypes.
	Boulder = function(payload)
		local rock = makePart("Boulder", BOULDER_SIZE, STONE_COLOR, Enum.Material.Slate)
		rock.Shape = Enum.PartType.Ball
		lob(payload, rock, STONE_COLOR, true, ARC_HEIGHT)
	end,
	StaticCharge = staticCharge,
	ToxicPuddle = toxicPuddle,
	Hailstorm = hailstorm,
	HailShard = hailShard,
	IceShell = keepIceShell,
	IceShellShatter = iceShellShatter,
	-- Earth (2026-11-01).
	Shockwave = shockwave,
	Quake = quake,
	-- Storm (2026-11-01): the Katana's primed sparks on Caster for Duration (0 ends it).
	StormPrime = keepStormPrime,
	-- Venom (2026-11-10): Zombie Bomb's Rot Eye.
	RotEye = rotEye,
	RotLaser = rotLaser,
	ToxicBurst = toxicBurst,
	-- 2026-11-26, authored prefabs only (nothing is drawn without them):
	-- Earth Summoning Horn's ring around its owner out to Radius, and
	-- Flaming Bo Staff's burst around its owner (From), out to Radius.
	-- The Horn's particles play at HORN_PULSE_TIME_SCALE of their authored
	-- speed (2026-11-28: the ring read as too quick).
	HornPulse = function(payload)
		local prefab = spawnPrefab("HornPulse", payload.From, payload.Radius)
		if not prefab then
			return
		end
		playRelicSound("HornPulse", payload.From)
		for _, emitter in prefab.emitters do
			emitter.TimeScale *= HORN_PULSE_TIME_SCALE
		end
		GameClock.Delay(prefab.busy + 0.05, function()
			stopPrefab(prefab)
		end)
	end,
	-- A REVIVE (2026-12-03, LifeService.Revive): the Horn's ring in green,
	-- slower and so smoother, out to Radius round the spot (From), with no
	-- sound of its own. On the screen of the player being revived (Caster)
	-- the edges go green for Duration, the whole sequence, and ease off.
	ReviveWave = function(payload)
		local prefab = spawnPrefab("HornPulse", payload.From, payload.Radius, nil, REVIVE_WAVE_COLOR)
		if prefab then
			for _, emitter in prefab.emitters do
				emitter.TimeScale *= REVIVE_WAVE_TIME_SCALE
			end
			GameClock.Delay(prefab.busy / REVIVE_WAVE_TIME_SCALE + 0.05, function()
				stopPrefab(prefab)
			end)
		end
		if payload.Caster == Players.LocalPlayer then
			local gradient: any = Blitz.OptionalController("ScreenGradientInterfaceController")
			if gradient and gradient.Signals then
				gradient.Signals.OnSetHold:Fire(REVIVE_WAVE_COLOR, REVIVE_SCREEN_TRANSPARENCY)
				GameClock.Delay(math.max(payload.Duration, 0.1), function()
					gradient.Signals.OnClearHold:Fire(REVIVE_SCREEN_CLEAR_SECONDS)
				end)
			end
		end
	end,
	BoStaffBurst = function(payload)
		playRelicSound("BoStaffBurst", payload.From)
		playPrefab("BoStaffBurst", payload.From, payload.Radius)
	end,
}

-- The bursts with an authored prefab (played in place of the swelling
-- ball when the asset is there).
local BURST_PREFABS: { [string]: string } = {
	BlackBurst = "BlackFlameDetonation",
	FireBurst = "PhoenixBurst",
}
-- The Black Flame detonation is authored with a 1 s stream on every
-- emitter, which read as lingering (2026-11-26): its bursts play whole and
-- the stream is cut to this, so it pops and clears.
local BURST_STREAM_CAPS: { [string]: number } = {
	BlackBurst = 0.15,
	-- The Phoenix explosion: its bursts whole, no pour.
	FireBurst = 0.12,
}
-- The Black Flame detonation kicks up ground dust and jolts the camera of
-- anyone within this many studs, a small shake, as the blast lands (its
-- wind-up after the packet;
-- StatusConditionService BLACK_FLAME_WINDUP_SECONDS).
local BLACK_FLAME_SHAKE_STUDS = 45
local BLACK_FLAME_WINDUP_SECONDS = 0.3
-- The dust the blast kicks up off the floor under it (2026-11-28, as the
-- Lightning Horn's strike does): GameAssets.VFX.GroundDust at this much of
-- its authored size.
local BLACK_FLAME_DUST_VFX = "GroundDust"
-- 15% larger and 1.6 times the particles since 2026-11-30 (the user's
-- call: stronger); its authored size and counts before.
local BLACK_FLAME_DUST_SCALE = 1.15
local BLACK_FLAME_DUST_EMIT_SCALE = 1.6
local BLACK_FLAME_DUST_GROUND_SNAP_STUDS = 12
-- The Phoenix explosion kicks up the same dust off the floor under it
-- (2026-11-28), at this much of its authored size.
local PHOENIX_DUST_SCALE = 1

local function blackFlameShake(payload: Payload)
	GameClock.Delay(math.max(BLACK_FLAME_WINDUP_SECONDS - elapsedOf(payload), 0), function()
		emitVFXPart(BLACK_FLAME_DUST_VFX, CFrame.new(payload.From), nil, {
			GroundSnapDistance = BLACK_FLAME_DUST_GROUND_SNAP_STUDS,
			Scale = BLACK_FLAME_DUST_SCALE,
			EmitScale = BLACK_FLAME_DUST_EMIT_SCALE,
		})
		local character = Players.LocalPlayer.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if root and root:IsA("BasePart") and (root.Position - payload.From).Magnitude <= BLACK_FLAME_SHAKE_STUDS then
			CameraShakeController:Shake(CameraShakePresets.Small)
		end
	end)
end

-- Plays the authored prefab `name` (GameAssets.VFX.RelicFX) once at
-- `position`, scaled to `radius` and turned to `facing` when given, for the
-- effects other controllers own (RelicController's TNT blast, the
-- projectile renderer's Evil Eye shot). `soundSource`: an older prefab
-- whose Sounds play with it. `lower`: studs it sits below where it would
-- (a floor prefab is put on the floor whatever `position`'s height). False
-- when the asset is missing, so the caller keeps its old visual.
function RelicGimmickFXController.PlayPrefab(
	_self: typeof(RelicGimmickFXController),
	name: string,
	position: Vector3,
	radius: number?,
	facing: Vector3?,
	color: Color3?,
	soundSource: Instance?,
	lower: number?
): boolean
	local prefab = spawnPrefab(name, position, radius, facing, color)
	if not prefab then
		return false
	end
	if lower and lower ~= 0 then
		prefab.model:PivotTo(prefab.model:GetPivot() - Vector3.new(0, lower, 0))
	end
	GameClock.Delay(prefab.busy + 0.05, function()
		stopPrefab(prefab)
	end)
	playSoundsOf(soundSource, position, 0)
	return true
end

-- Plays relic sound `key` (RELIC_SOUNDS) at `position`, for the effects
-- other controllers draw (the projectile renderer's Evil Eye impact).
function RelicGimmickFXController.PlayRelicSound(
	_self: typeof(RelicGimmickFXController),
	key: string,
	position: Vector3
)
	playRelicSound(key, position)
end

-- Dresses a flying projectile `part` in prefab `name`: the part's own
-- emitters, trails and beams are switched off and the prefab's are moved
-- onto it (Korblox Evil Eye's goop on the gun's bullet). False when the
-- asset is missing.
function RelicGimmickFXController.DressPart(
	_self: typeof(RelicGimmickFXController),
	name: string,
	part: BasePart,
	color: Color3?
): boolean
	local template = prefabTemplate(name)
	local source = template and template:FindFirstChildWhichIsA("BasePart")
	if not source then
		return false
	end
	for _, descendant in part:GetDescendants() do
		if descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") or descendant:IsA("Beam") then
			(descendant :: any).Enabled = false
		end
	end
	local clone = source:Clone()
	if color then
		recolorSaturated(clone, color)
	end
	for _, child in clone:GetChildren() do
		child.Parent = part
	end
	clone:Destroy()
	return true
end

function RelicGimmickFXController.Start(_self: typeof(RelicGimmickFXController))
	task.spawn(preloadRelicSounds)
	RelicNetwork.GimmickEffect.On(function(payload: Payload)
		if payload.Kind == "BlackBurst" then
			blackFlameShake(payload)
		end
		local burstPrefab = BURST_PREFABS[payload.Kind]
		if payload.Kind == "FireBurst" then
			-- The Phoenix's own sound (2026-11-28), not the two explosions
			-- authored inside its prefab.
			playRelicSound("PhoenixBurst", payload.From)
			emitVFXPart(BLACK_FLAME_DUST_VFX, CFrame.new(payload.From), nil, {
				GroundSnapDistance = BLACK_FLAME_DUST_GROUND_SNAP_STUDS,
				Scale = PHOENIX_DUST_SCALE,
			})
		elseif burstPrefab then
			-- The Sounds authored inside the prefab (Black Flame's
			-- "Detonation").
			playSoundsOf(prefabTemplate(burstPrefab), payload.From, 0)
		end
		if
			burstPrefab
			and playPrefab(burstPrefab, payload.From, payload.Radius, nil, nil, BURST_STREAM_CAPS[payload.Kind])
		then
			return
		end
		local casterColor = CASTER_BURST_COLORS[payload.Kind]
		local color = if casterColor then casterColor(payload.Caster) else BURST_COLORS[payload.Kind]
		if color then
			burst(payload.From, payload.Radius, color)
			return
		end
		local handler = HANDLERS[payload.Kind]
		if handler then
			handler(payload)
		end
	end)

	RunService.RenderStepped:Connect(stepShields)
	RunService.RenderStepped:Connect(stepShells)
	RunService.RenderStepped:Connect(stepPrimes)

	-- Melted: every mob under the Mobs folder, as it arrives.
	task.spawn(function()
		local ignore = workspace:WaitForChild("IgnoreInstances")
		local mobs = ignore:WaitForChild("Mobs")
		local function onDescendant(descendant: Instance)
			local model = descendant.Parent
			if descendant:IsA("Humanoid") and model and model:IsA("Model") then
				watchMelted(model)
			end
		end
		mobs.DescendantAdded:Connect(onDescendant)
		for _, descendant in mobs:GetDescendants() do
			onDescendant(descendant)
		end
	end)
	-- Heartbeat, as SpiritCompanion: after physics, so the anchor holds
	-- this frame's position rather than last frame's.
	RunService.Heartbeat:Connect(stepWyrms)
	RunService.Heartbeat:Connect(stepPhoenixes)
end

return RelicGimmickFXController
