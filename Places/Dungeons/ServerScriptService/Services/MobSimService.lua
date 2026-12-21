--!strict
--[[
	Module: MobSimService.lua
	Description:
	Server half of the CLIENT-SIMULATED mob (MobData `useMobSim`). The
	client half is MobRenderController; the movement maths both run is
	Shared/Functions/Mob/mobPath; the stream between them is Mob.blink.

	What the server keeps per mob is a PROXY, not a rig:
	  * a Model with the template's HumanoidRootPart (anchored), Torso,
	    Head, RaycastHitbox and MobHitbox, plus a Hurtbox sized to the body,
	    all invisible, CanCollide off and welded to the root, so every
	    existing hit query (melee boxes, bullets, arcane / relic radii,
	    traps, aim assist) finds it exactly as it found the old rig
	  * a DORMANT Humanoid (EvaluateStateMachine off, no joints, no
	    Animator) that only holds Health, so DamageService, status ticks,
	    EnemyScalingService and every HealthChanged reader keep working
	  * the template's attributes and tags (Zombie), plus MobSimId /
	    MobTemplate / MobRootOffset for the renderer
	No Humanoid physics, no server animations, no per-mob Highlight,
	billboard or sound: every client draws, animates and kills its own
	copy of the real rig.

	One Heartbeat drives every sim mob. Each mob THINKS on its own
	staggered clock (THINK_INTERVAL_NEAR, slower the further it is from
	the nearest player) and, when it thinks, the proxy root is moved to
	where its current Move puts it -- all roots in one BulkMoveTo. Between
	thinks the proxy holds still; the clients walk their copies smoothly
	along the same Move, and the proxy's replicated CFrame is their
	correction.

	State machine (same rules as MobBase):
	  Roaming  -- player within detectionRange, roam timer up --> Chase
	  Chase    -- target inside the picked attack's range (+ LOS) --> Attacking
	  Chase    -- target escapes detectionRange --> Roaming
	  Attacking -- wind-up, hit frame, recovery done --> Roaming (2-4 s)
	  any      -- Health <= 0 --> dead (MobDeath rewards, client ragdoll)

	Movement: line of sight to the target = one straight leg to a point
	beside it (each mob keeps its own approach angle so a pack surrounds
	the player instead of stacking). No line of sight = a PathfindingService
	path, through a server-wide queue (PATH_STARTS_PER_FRAME,
	PATH_MAX_IN_FLIGHT), at most once per PATH_RECOMPUTE_SECONDS per mob and
	only once the target has moved PATH_RECOMPUTE_MOVE_STUDS, backing off
	after failures. A leg is re-sent whenever its speed changes (Chill,
	Jail).

	Attack turns and flanking (2026-12-19): at most TURNS_MELEE_PER_TARGET
	melee and TURNS_RANGED_PER_TARGET ranged mobs attack one target at a
	time; the rest circle on a ring just outside the fight, facing it,
	until a turn frees (_holdsTurn, waitBand). A melee mob that takes a
	turn first walks round to the target's open side, its sides and back
	before its front (_startFlank), and every chase aims where a running
	target is going, not where it stands (leadPoint).

	Support mobs (MobData `support`, the Healer) HEAL FIRST (2026-12-08):
	while any ally near it is hurt, it walks until one is in range and
	casts the heal on it (_supportStep). With nobody to heal it works the
	player like the Shaman: the square goes on the player, and between
	casts it circles them at a distance (_enterStrafe), breaking off the
	moment an ally needs healing. (Until 2026-12-08 it rolled a 35% chance
	per cast to hit the player even with allies hurt, and roamed between
	casts.)

	Knockback (ApplyKnockback, from DamageService): a hit queues a push;
	the next frame sums the queue, wall- and ledge-checks it, moves the
	mob there and sends ONE leg from the pushed spot that starts a
	stagger later, so it holds there before walking on. Every client
	eases its rig across the gap (MobRenderController's leg blend) and
	the proxy -- the hitboxes -- is already there.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local PathfindingService = game:GetService("PathfindingService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local MobService = require(ServerScriptService.Services.MobService)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local MobSpawnService = require(ServerScriptService.Services.MobSpawnService)
local EnemyScalingService = require(ServerScriptService.Services.EnemyScalingService)
local MobDeath = require(ServerScriptService.Mobs.MobDeath)
local CombatNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Combat)
local MobNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Mob)
local MobData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobData)
local MobFadeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobFadeData)
local CorruptionData = require(ReplicatedStorage.Submodules.Core.Shared.Data.CorruptionData)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local mobPath = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.mobPath)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)

-- Mobs (their records) whose close-range attacks stand aside for their
-- next attack (see `closeChance` in _startAttack).
local skipCloseAttacks: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any

--[ Constants ]--

-- Think rate by distance to the nearest living player. A mob in the fight
-- keeps MobBase's 10 Hz; one a room away cannot reach anyone before its
-- next think anyway.
local THINK_INTERVAL_NEAR = 0.1
local THINK_INTERVAL_MID = 0.25
local THINK_INTERVAL_FAR = 0.5
local THINK_NEAR_STUDS = 60
local THINK_MID_STUDS = 150
-- Inside this range of a player the proxy follows its leg every frame, not
-- only on thinks (see _step). 90 studs (2026-11-05; THINK_MID_STUDS, 150,
-- before): every proxy write replicates to every client, and past 90 a
-- mob's 4 Hz think keeps it close enough for anything aimed that far.
local TRACK_EVERY_FRAME_STUDS = 90

-- Spawn: the mob holds still this long before its first decision (MobBase's
-- START_GRACE_DELAY), while every client fades its body in.
-- 2026-12-02: 1.5 s in all, three quarters of a second after the fade-in
-- (1 s before).
local START_GRACE_SECONDS = 1.5
-- How far under a spawn point (attachment + 2 studs) to look for its floor.
local SPAWN_FLOOR_SEARCH_STUDS = 20

-- A sim mob's body has no physics to push it out of a pillar or off
-- another mob, so a spawn lands on the nearest CLEAR spot (no geometry
-- inside its body, no other sim mob closer than SPAWN_MOB_SPACING of their
-- combined radii) on rings of CLEAR_SEARCH_RINGS studs, CLEAR_SEARCH_DIRECTIONS
-- around. A standing mob that finds itself inside geometry anyway (a lunge
-- into a corner) walks out to the nearest clear spot; checked once per
-- UNSTICK_CHECK_SECONDS while it stands still.
local CLEAR_SEARCH_RINGS = { 2, 4, 6, 8 }
local CLEAR_SEARCH_DIRECTIONS = 8
local SPAWN_MOB_SPACING = 0.8
local UNSTICK_CHECK_SECONDS = 1
-- How long a corpse lies before it starts to fade and sink (1 s, MobData
-- despawnFadeSeconds). 5 until 2026-12-02, then 2.5, then 1.5; at 0.75
-- (2026-12-03) a ragdoll is still settling when it starts to go, and the
-- Boar's and the Wolf's death animations (about 1.9 s) end inside the fade.
-- 1 since 2026-12-08 (0.75 before; 1.5 for a few hours that day).
local DESPAWN_SECONDS = 1

-- Knockback: a pushed mob holds where it lands for this many seconds
-- per stud of push (melee 3 studs = 0.3 s), capped, before it walks on,
-- so a chasing mob visibly gives ground instead of walking straight
-- back through the push. A push the walk checks refuse is tried at
-- half length once, then dropped.
local KNOCKBACK_STAGGER_PER_STUD = 0.1
local KNOCKBACK_STAGGER_MAX = 0.35
local KNOCKBACK_MIN_STUDS = 0.1

-- Support mobs: how far they look for hurt allies to walk to, how far
-- short of a target spot they stop (inside the heal's range), how close
-- to a goal counts as there, and how far a goal may drift before a
-- walking mob re-aims.
local SUPPORT_HEAL_SEARCH_STUDS = 60
local SUPPORT_STANDOFF_STUDS = 8
local SUPPORT_ARRIVE_STUDS = 1.5
local SUPPORT_REGOAL_STUDS = 4

-- Roaming (MobBase's numbers): a point 20-25 studs away at half speed, a
-- fresh one every 2-4 s. A candidate needs a clear ray from the root and a
-- floor under it, so a mob never roams off a ledge.
local ROAM_DURATION_MIN = 2
local ROAM_DURATION_MAX = 4
local ROAM_RADIUS_MIN = 20
local ROAM_RADIUS_MAX = 25
local ROAM_PICK_ATTEMPTS = 6
-- Attempts past the first half try a shorter hop, so a mob boxed in by
-- walls still finds somewhere to wander instead of standing still.
local ROAM_SHORT_RADIUS_MIN = 8
local ROAM_SHORT_RADIUS_MAX = 15
local ROAM_FLOOR_SLOP_STUDS = 6
local DEFAULT_DETECTION_RANGE = 60

-- Chasing in the open: stop this far from the target (clamped to the
-- picked attack's reach), at the mob's own approach angle off the line
-- between them. A new leg goes out once the target has moved from the last
-- leg's goal by CHASE_REGOAL_STUDS, or by CHASE_REGOAL_DISTANCE_FRACTION of
-- the gap when that is larger: a mob across the room re-aims less often
-- than one about to swing, which is most of the leg traffic.
local CHASE_STOP_MIN_STUDS = 2.5
local CHASE_STOP_MAX_STUDS = 4
local CHASE_STOP_RANGE_FRACTION = 0.6
local CHASE_REGOAL_STUDS = 3
local CHASE_REGOAL_DISTANCE_FRACTION = 0.15
-- Two chasers never aim within this many studs of each other's goal: the
-- later one swings its approach angle by CHASE_SEPARATION_STEP (either
-- side, up to twice) so a pack fans out around the player.
local CHASE_SEPARATION_STUDS = 2.5
-- A re-aimed chase goal this close to where the mob stands is not sent.
local CHASE_SAME_SPOT_STUDS = 0.5
local CHASE_SEPARATION_STEP = math.rad(35)

-- A sim mob has no physics, so nothing but these checks keeps a straight
-- leg out of walls and off ledges. A leg is walkable when a sphere of the
-- mob's BODY radius (half its widest horizontal extent, so arms and
-- shoulders count, not just the centre line) clears the way at root
-- height, the same sphere fits at the end without touching anything, and
-- a floor sits within WALK_STEP_STUDS of the straight line every
-- WALK_FLOOR_SAMPLE_STUDS (at most WALK_FLOOR_SAMPLES_MAX probes). The
-- sphere is kept WALK_PROBE_FLOOR_GAP clear of the floor so it never reads
-- the ground as a wall. Only checked when a leg is about to be sent; a
-- failed check is not retried for WALK_RECHECK_SECONDS.
local WALK_PROBE_RADIUS_MIN = 0.5
local WALK_PROBE_FLOOR_GAP = 0.5
local WALK_FLOOR_SAMPLE_STUDS = 4
local WALK_FLOOR_SAMPLES_MAX = 8
local WALK_STEP_STUDS = 3
local WALK_RECHECK_SECONDS = 0.3
-- How far under a (possibly jumping) player's root to look for the floor
-- a chase leg ends on.
local GOAL_FLOOR_SEARCH_STUDS = 10
local APPROACH_ANGLE_MAX = math.rad(50)
-- A player's root sits about this high over the floor under them.
local PLAYER_ROOT_HEIGHT = 3

-- Pathfinding (QA 2026-10-21 #22): 4-stud waypoints instead of 1, Plastic
-- strongly avoided rather than impassable (an all-Plastic floor used to
-- fail every compute), a server-wide budget, and a per-mob back-off.
local PATH_WAYPOINT_SPACING = 4
local PATH_PLASTIC_COST = 25
local PATH_RECOMPUTE_SECONDS = 1
local PATH_RECOMPUTE_MOVE_STUDS = 4
local PATH_FAILURE_BACKOFF_MAX = 8
local PATH_STARTS_PER_FRAME = 2
local PATH_MAX_IN_FLIGHT = 6
-- Mob.blink caps a leg at this many points; a longer path is re-planned
-- when the mob reaches the end of the part it was sent.
local MAX_LEG_POINTS = 24

-- A proxy root moves (and replicates) only when it is this far off, or
-- turned this much.
local WRITE_EPSILON_STUDS = 0.05
local WRITE_EPSILON_YAW = math.rad(1)

-- Rig parts the proxy keeps, by name. Everything else in the template is
-- the clients' to draw.
local PROXY_PART_NAMES = { "HumanoidRootPart", "Torso", "Head", "RaycastHitbox", "MobHitbox" }
-- Parts that are not the body (excluded from the root offset and Hurtbox).
local NON_BODY_PART_NAMES = { HumanoidRootPart = true, RaycastHitbox = true, MobHitbox = true }
local HURTBOX_NAME = "Hurtbox"
-- A support cast's target, for the clients' animation (keep in step with
-- MobRenderController).
local SUPPORT_ON_PLAYER_ATTRIBUTE = "SupportCastOnPlayer"

local MAX_SIM_ID = 65535

local STATE_ROAMING = "roaming"
local STATE_CHASE = "chase"
local STATE_ATTACKING = "attacking"
-- Circling its target between attacks (see _enterStrafe).
local STATE_STRAFE = "strafe"
-- It circles at this share of its walk speed.
local STRAFE_SPEED_FRACTION = 0.45
-- The band it keeps to, as shares of its attack ranges, and its limits.
local STRAFE_BAND_NEAR = 0.55
local STRAFE_BAND_FAR = 0.8
local STRAFE_RANGE_CAP_STUDS = 25
-- How far round the target one leg takes it.
local STRAFE_ARC_MIN_STUDS = 4
local STRAFE_ARC_MAX_STUDS = 7
-- A leg is re-aimed once the target has moved this far from where it was
-- aimed; a new leg turns the other way round this often.
local STRAFE_REAIM_STUDS = 5
local STRAFE_FLIP_CHANCE = 0.25
local STRAFE_BLOCKED_RETRY_SECONDS = 0.4
-- SOFT SPACING between sim mobs: the clear gap kept between two bodies
-- when a spot is chosen, and when a standing mob steps out of another.
local MOB_SPACING_STUDS = 1
local STEP_APART_OVERLAP_SHARE = 0.7
local STEP_APART_EXTRA_STUDS = 0.5
local STEP_APART_CHECK_SECONDS = 0.5
-- Proxy attribute: the UserId every client turns a circling mob to face.
local FACE_USER_ATTRIBUTE = "FaceUserId"
local STATE_DEAD = "dead"

-- ATTACK TURNS (2026-12-19): at most this many sim mobs attack one target
-- at a time, melee and ranged counted apart. The rest WAIT their turn on a
-- ring just outside the fight (TURN_WAIT_BAND_*, shares of the same base
-- as the strafe band), facing the target, and step in when a turn frees.
-- Support mobs (the Healer) never wait. The same on every difficulty (the
-- user's call).
local TURNS_MELEE_PER_TARGET = 2
local TURNS_RANGED_PER_TARGET = 2
-- A turn held this long without an attack starting (stuck behind a wall,
-- chasing a runner) lapses, and the mob may not take another for
-- TURN_LAPSE_COOLDOWN_SECONDS, so a waiting mob gets in.
local TURN_MAX_HOLD_SECONDS = 5
local TURN_LAPSE_COOLDOWN_SECONDS = 1.5
local TURN_WAIT_BAND_NEAR = 0.95
local TURN_WAIT_BAND_FAR = 1.25
-- A waiting mob this much past its ring's far edge closes in first (at its
-- full walk, pathing if it must) before it starts to circle.
local TURN_WAIT_JOIN_SLACK_STUDS = 4
-- How often a waiting mob looks for a free turn.
local TURN_RECHECK_MIN_SECONDS = 0.6
local TURN_RECHECK_MAX_SECONDS = 1.2

-- FLANK AND CUT OFF (2026-12-19). A melee mob that takes its turn within
-- FLANK_START_STUDS first walks round to the best side of the target: away
-- from the target's other attackers, towards its sides and back, without
-- straying far from the side it is on (FLANK_*_WEIGHT score; directions
-- every FLANK_STEP_RADIANS, up to FLANK_STEPS_EACH_SIDE either way). A swing
-- of more than FLANK_WAYPOINT_ANGLE goes round through a midpoint, a little
-- wider, so it never walks through the target. It holds its attack for at
-- most FLANK_MAX_SECONDS while it gets there.
local FLANK_START_STUDS = 25
local FLANK_STEP_RADIANS = math.rad(30)
local FLANK_STEPS_EACH_SIDE = 4
local FLANK_SPREAD_WEIGHT = 1
local FLANK_BEHIND_WEIGHT = 0.6
local FLANK_DETOUR_WEIGHT = 0.5
local FLANK_WAYPOINT_ANGLE = math.rad(65)
local FLANK_WAYPOINT_EXTRA_STUDS = 2
local FLANK_RADIUS_MIN_STUDS = 4
local FLANK_RADIUS_RANGE_FRACTION = 0.7
local FLANK_MAX_SECONDS = 1.2
-- Chasing a moving target from further than LEAD_MIN_STUDS, a mob aims
-- where the target will be by the time it gets there (its run, up to
-- LEAD_MAX_SECONDS ahead and LEAD_MAX_STUDS), so it cuts a runner off
-- instead of trailing behind it.
local LEAD_MIN_STUDS = 8
local LEAD_MAX_SECONDS = 0.8
local LEAD_MAX_STUDS = 12

--[ Types ]--

-- What a template resolves to once: where its root sits over the floor, the
-- body box the Hurtbox copies, and its path under GameAssets.Mobs.
type TemplateInfo = {
	rootOffset: number,
	-- Half the body's widest horizontal extent: the clearance a leg keeps.
	bodyRadius: number,
	hurtboxSize: Vector3,
	hurtboxOffset: CFrame,
	templatePath: string,
}

type Record = {
	id: number,
	model: Model,
	root: BasePart,
	humanoid: Humanoid,
	data: any,
	rootOffset: number,
	bodyRadius: number,
	attackPool: { any },
	-- Indices into attackPool a chase may pick at random (everything but
	-- the close-range attacks), and the close-range ones (MobData
	-- `closeRange`), which take over whenever the target is that near.
	randomAttackIndices: { number },
	closeAttackIndices: { number },
	detectionRange: number,
	walkSpeed: number,
	approachAngle: number,

	state: string,
	alive: boolean,
	stateEndTime: number,
	-- When the current attack began (server time): MobData attackInterval
	-- rests the mob for what the attack did not use of its roll.
	attackStartedAt: number?,
	nextThink: number,
	attackGeneration: number,
	chosenAttack: any,
	chosenAttackIndex: number,

	-- Movement
	move: mobPath.Move,
	moveKind: string,
	baseSpeed: number,
	ground: Vector3,
	yaw: number,
	written: CFrame,
	chaseGoal: Vector3?,
	-- Where the target stood when the current chase leg was aimed.
	chaseTargetAt: Vector3?,
	-- The strafe: its band, which way round it goes, the beat it holds
	-- between legs, and who clients turn it to face.
	strafeNear: number,
	strafeFar: number,
	strafeSign: number,
	strafePauseUntil: number,
	faceUserId: number?,
	-- Attack turns: the target and pool (melee / ranged) of the turn it
	-- holds, when it took it, when it may take one again, whether it is
	-- circling as a WAITER, and its flank (see FLANK_START_STUDS).
	turnTarget: Model?,
	turnPool: string?,
	turnTakenAt: number,
	turnBlockedUntil: number,
	waitingTurn: boolean,
	flankPending: boolean,
	flankUntil: number,
	-- No step-apart check before this.
	stepApartCheckAt: number,
	-- No straight-leg walkability check before this (a failed one backs off).
	walkCheckAt: number,
	-- No stuck-in-geometry check before this (see UNSTICK_CHECK_SECONDS).
	unstickCheckAt: number,
	-- Knockback queued this frame (summed, flat) and the hold it earns;
	-- the mob makes no decisions before staggerUntil (ApplyKnockback).
	pushPending: Vector3,
	staggerPending: number,
	staggerUntil: number,

	-- Targeting
	target: Model?,
	targetRoot: BasePart?,
	nearestPlayerDistance: number,

	-- Pathfinding
	path: Path?,
	pathPending: boolean,
	lastPathAt: number,
	pathFailures: number,
	pathGoal: Vector3?,

	assists: { [string]: number },
	connections: { RBXScriptConnection },
}

--[ Service ]--

local MobSimService = {
	Name = "MobSimService",
	Dependencies = { MobService, MobSpawnService, EnemyScalingService } :: { any },

	_records = {} :: { [number]: Record },
	_byModel = {} :: { [Model]: Record },
	_count = 0,
	_nextId = 1,
	_templateInfo = {} :: { [Model]: TemplateInfo },
	_pathQueue = {} :: { Record },
	_pathsInFlight = 0,
	_heartbeat = nil :: RBXScriptConnection?,
}

--[ Shared caches ]--

-- One RaycastParams for every line-of-sight and roam ray (MobBase's list).
local losParams: RaycastParams? = nil

local function getLOSParams(): RaycastParams
	if losParams then
		return losParams
	end
	local ignore = workspace.IgnoreInstances
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = {
		ignore.Mobs,
		ignore.DeadMobs,
		workspace.PlayerBaseplates,
		workspace.Terrain,
		ignore.Boundaries,
		ignore.ActBarriers,
		ignore.CameraPoints,
		ignore.ArcaneSpells,
		ignore.MapMarkers,
		ignore.Regions,
		ignore.Terrain,
	}
	losParams = params
	return params
end

-- What a straight leg must not pass through: the LOS list minus the
-- invisible walls (Boundaries, ActBarriers), which sight ignores but a
-- body never could. Player characters are allowed through (isCharacterPart).
local walkParams: RaycastParams? = nil

local function getWalkParams(): RaycastParams
	if walkParams then
		return walkParams
	end
	local ignore = workspace.IgnoreInstances
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = {
		ignore.Mobs,
		ignore.DeadMobs,
		workspace.PlayerBaseplates,
		ignore.CameraPoints,
		ignore.ArcaneSpells,
		ignore.MapMarkers,
		ignore.Regions,
		ignore.Terrain,
	}
	-- Only what a body would actually bump into: dropped Gems and orbs,
	-- effects and trigger volumes are queryable but not collidable, and
	-- read as walls otherwise (a chaser refusing a free spot beside loot).
	params.RespectCanCollide = true
	walkParams = params
	return params
end

-- The same exclusions for the overlap test at a leg's end.
local walkOverlapParams: OverlapParams? = nil

local function getWalkOverlapParams(): OverlapParams
	if walkOverlapParams then
		return walkOverlapParams
	end
	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = getWalkParams().FilterDescendantsInstances
	params.RespectCanCollide = true
	walkOverlapParams = params
	return params
end

-- What counts as floor: everything solid except mobs, effects, the
-- invisible walls (a probe must never land on a barrier's top) and the
-- living players' characters, which refreshAlivePlayers keeps in the
-- filter as they come and go.
local groundParams = RaycastParams.new()
groundParams.FilterType = Enum.RaycastFilterType.Exclude
-- A floor is something you can stand on, not a pickup or a trigger volume.
groundParams.RespectCanCollide = true
local groundFilterCharacters: { Model } = {}

local function setGroundFilter(characters: { Model })
	local ignore = workspace.IgnoreInstances
	local filter: { Instance } = {
		ignore.Mobs,
		ignore.DeadMobs,
		ignore.Boundaries,
		ignore.ActBarriers,
		ignore.CameraPoints,
		ignore.ArcaneSpells,
		ignore.MapMarkers,
		ignore.Regions,
		ignore.Terrain,
	}
	for _, character in characters do
		table.insert(filter, character)
	end
	groundParams.FilterDescendantsInstances = filter
	groundFilterCharacters = characters
end

-- Living, targetable players, rebuilt at most once per frame for every mob.
type PlayerEntry = { character: Model, root: BasePart }
local alivePlayers: { PlayerEntry } = {}
local alivePlayersAt = -1

local function refreshAlivePlayers(now: number)
	if now == alivePlayersAt then
		return
	end
	alivePlayersAt = now
	table.clear(alivePlayers)
	-- Every character (alive or not) is kept out of the floor probes; the
	-- filter is only rebuilt when that set changes.
	local characters: { Model } = {}
	local charactersChanged = false
	-- Players parked under workspace.DesyncedPlayers haven't walked through
	-- the open Dungeon Gate yet; the wave ahead must not target them.
	local desyncedPlayers = workspace:FindFirstChild("DesyncedPlayers")
	for _, player in Players:GetPlayers() do
		local character = player.Character
		if not character then
			continue
		end
		table.insert(characters, character)
		if groundFilterCharacters[#characters] ~= character then
			charactersChanged = true
		end
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if not humanoid or humanoid.Health < 1 then
			continue
		end
		if character:GetAttribute(Attributes.Death) == true then
			continue
		end
		if desyncedPlayers and character:IsDescendantOf(desyncedPlayers) then
			continue
		end
		local root = getRoot(character)
		if root then
			table.insert(alivePlayers, { character = character, root = root })
		end
	end
	if charactersChanged or #characters ~= #groundFilterCharacters then
		setGroundFilter(characters)
	end
end

local function isCharacterPart(instance: Instance): boolean
	for _, character in groundFilterCharacters do
		if instance:IsDescendantOf(character) then
			return true
		end
	end
	return false
end

-- The floor under `point` within `depth` studs, or nil.
local function floorBelow(point: Vector3, depth: number): Vector3?
	local hit = workspace:Raycast(point, Vector3.new(0, -depth, 0), groundParams)
	return if hit then hit.Position else nil
end

--[ Helpers ]--

local function flat(vector: Vector3): Vector3
	return Vector3.new(vector.X, 0, vector.Z)
end

-- Path of `template` under GameAssets.Mobs, "/"-separated, which is how
-- the renderer finds the same rig.
local function templatePathOf(template: Model): string
	local mobsFolder = ReplicatedStorage.GameAssets.Mobs
	local segments = {}
	local node: Instance? = template
	while node and node ~= mobsFolder do
		table.insert(segments, 1, node.Name)
		node = node.Parent
	end
	return table.concat(segments, "/")
end

-- The vertical half-extent of a (possibly rotated) part in world space.
local function halfHeight(part: BasePart): number
	local cframe, size = part.CFrame, part.Size
	return 0.5
		* (
			math.abs(cframe.RightVector.Y) * size.X
			+ math.abs(cframe.UpVector.Y) * size.Y
			+ math.abs(cframe.LookVector.Y) * size.Z
		)
end

function MobSimService._resolveTemplate(self: typeof(MobSimService), template: Model): TemplateInfo?
	local cached = self._templateInfo[template]
	if cached then
		return cached
	end
	local root = template:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then
		warn("[MobSimService] Template has no HumanoidRootPart: " .. template:GetFullName())
		return nil
	end

	local bottom = math.huge
	local boxMin = Vector3.one * math.huge
	local boxMax = -Vector3.one * math.huge
	for _, part in template:GetDescendants() do
		-- A held weapon (MobProp; the Sentinel's sword and shield, the
		-- Shaman's staff, 2026-12-08) is not the body: the Shaman's staff
		-- reaches below his feet and stood him off the floor.
		if not part:IsA("BasePart") or NON_BODY_PART_NAMES[part.Name] or part:GetAttribute("MobProp") then
			continue
		end
		bottom = math.min(bottom, part.Position.Y - halfHeight(part))
		local half = part.Size / 2
		for _, corner in
			{
				Vector3.new(half.X, half.Y, half.Z),
				Vector3.new(-half.X, half.Y, half.Z),
				Vector3.new(half.X, -half.Y, half.Z),
				Vector3.new(half.X, half.Y, -half.Z),
				Vector3.new(-half.X, -half.Y, half.Z),
				Vector3.new(-half.X, half.Y, -half.Z),
				Vector3.new(half.X, -half.Y, -half.Z),
				Vector3.new(-half.X, -half.Y, -half.Z),
			}
		do
			local localCorner = root.CFrame:PointToObjectSpace(part.CFrame:PointToWorldSpace(corner))
			boxMin = boxMin:Min(localCorner)
			boxMax = boxMax:Max(localCorner)
		end
	end
	if bottom == math.huge then
		warn("[MobSimService] Template has no body parts: " .. template:GetFullName())
		return nil
	end

	local info: TemplateInfo = {
		rootOffset = root.Position.Y - bottom,
		hurtboxSize = boxMax - boxMin,
		hurtboxOffset = CFrame.new((boxMin + boxMax) / 2),
		bodyRadius = math.max(boxMax.X - boxMin.X, boxMax.Z - boxMin.Z) / 2,
		templatePath = templatePathOf(template),
	}
	self._templateInfo[template] = info
	return info
end

-- Builds the invisible proxy for `template`, standing at `rootCFrame`.
-- Returns the model, its root and its Humanoid, unparented.
local function buildProxy(template: Model, info: TemplateInfo, rootCFrame: CFrame): (Model, BasePart, Humanoid)
	local templateRoot = template:FindFirstChild("HumanoidRootPart") :: BasePart
	local proxy = Instance.new("Model")
	proxy.Name = template.Name
	proxy.ModelStreamingMode = Enum.ModelStreamingMode.Atomic

	local root: BasePart? = nil
	local function addPart(part: BasePart, offset: CFrame)
		for _, child in part:GetChildren() do
			if not child:IsA("Attachment") then
				child:Destroy()
			end
		end
		part.Transparency = 1
		part.CanCollide = false
		part.CanTouch = false
		part.CastShadow = false
		part.Massless = true
		part.CFrame = rootCFrame * offset
		if root then
			part.Anchored = false
			local weld = Instance.new("WeldConstraint")
			weld.Part0 = root
			weld.Part1 = part
			weld.Parent = part
		else
			part.Anchored = true
			root = part
		end
		part.Parent = proxy
	end

	-- The root first, so every other part welds to it.
	for _, name in PROXY_PART_NAMES do
		local source = template:FindFirstChild(name)
		if source and source:IsA("BasePart") then
			addPart(source:Clone(), templateRoot.CFrame:ToObjectSpace(source.CFrame))
		end
	end

	-- One box over the whole body: the limbs the proxy drops are what a
	-- swing used to clip, so melee reach against a sim mob matches the rig.
	local hurtbox = Instance.new("Part")
	hurtbox.Name = HURTBOX_NAME
	hurtbox.Size = info.hurtboxSize
	local torso = template:FindFirstChild("Torso")
	if torso and torso:IsA("BasePart") then
		hurtbox.CollisionGroup = torso.CollisionGroup
	end
	addPart(hurtbox, info.hurtboxOffset)

	local humanoid = Instance.new("Humanoid")
	humanoid.EvaluateStateMachine = false
	humanoid.RequiresNeck = false
	humanoid.BreakJointsOnDeath = false
	humanoid.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
	humanoid.HealthDisplayType = Enum.HumanoidHealthDisplayType.AlwaysOff
	humanoid.Parent = proxy

	local proxyRoot = root :: BasePart
	proxy.PrimaryPart = proxyRoot

	-- Not Roblox's own (RBX...: an imported mesh's RBX_ReimportId, which
	-- only core scripts may write; copying it threw, and no Boar or Wolf
	-- could spawn, 2026-12-02).
	for name, value in template:GetAttributes() do
		if string.sub(name, 1, 3) ~= "RBX" then
			proxy:SetAttribute(name, value)
		end
	end
	for _, tag in template:GetTags() do
		proxy:AddTag(tag)
	end
	proxy:AddTag(TagList.Zombie)

	return proxy, proxyRoot, humanoid
end

-- Walk speed after status: Jailed stops it, Slowed cuts it to 40%, and
-- the Chill multiplier (StatusConditionService) composes on top -- the
-- same pipe as MobBase._resyncWalkSpeed.
local function effectiveSpeed(record: Record): number
	local model = record.model
	if model:GetAttribute(Attributes.Jailed) then
		return 0
	end
	local slowAttribute = model:GetAttribute("StatusSlowMultiplier")
	local slow: number = if type(slowAttribute) == "number" then slowAttribute else 1
	if model:GetAttribute(Attributes.Slowed) then
		return (record.baseSpeed / 2.5) * slow
	end
	return record.baseSpeed * slow
end

local function rootPosition(record: Record): Vector3
	return record.ground + Vector3.new(0, record.rootOffset, 0)
end

local function hasLineOfSight(from: Vector3, targetRoot: BasePart): boolean
	local direction = targetRoot.Position - from
	if direction.Magnitude < 0.05 then
		return true
	end
	local hit = workspace:Raycast(from, direction, getLOSParams())
	return hit == nil or hit.Instance:IsDescendantOf(targetRoot.Parent :: Instance)
end

-- The body sphere every walk and fit check uses: the body radius, kept
-- WALK_PROBE_FLOOR_GAP off the floor so the ground never reads as a wall.
local function probeRadius(rootOffset: number, bodyRadius: number): number
	return math.clamp(
		bodyRadius,
		WALK_PROBE_RADIUS_MIN,
		math.max(rootOffset - WALK_PROBE_FLOOR_GAP, WALK_PROBE_RADIUS_MIN)
	)
end

-- Does a body of this size fit standing on `ground` (nothing solid inside
-- its sphere; players do not count)?
local function bodyFitsAt(rootOffset: number, bodyRadius: number, ground: Vector3): boolean
	local center = ground + Vector3.new(0, rootOffset, 0)
	local radius = probeRadius(rootOffset, bodyRadius)
	for _, part in workspace:GetPartBoundsInRadius(center, radius, getWalkOverlapParams()) do
		if not isCharacterPart(part) then
			return false
		end
	end
	return true
end

-- The nearest spot to `ground` (itself first) where the body fits, on a
-- floor, and `crowded` (when given) does not object; nil if none within
-- the last ring. See CLEAR_SEARCH_RINGS.
local function findClearGround(
	rootOffset: number,
	bodyRadius: number,
	ground: Vector3,
	crowded: ((Vector3) -> boolean)?
): Vector3?
	if bodyFitsAt(rootOffset, bodyRadius, ground) and not (crowded and crowded(ground)) then
		return ground
	end
	local lift = Vector3.new(0, rootOffset, 0)
	for _, ring in CLEAR_SEARCH_RINGS do
		for step = 0, CLEAR_SEARCH_DIRECTIONS - 1 do
			local angle = step * (2 * math.pi / CLEAR_SEARCH_DIRECTIONS)
			local probe = ground + lift + Vector3.new(math.cos(angle) * ring, 0, math.sin(angle) * ring)
			local floor = floorBelow(probe, rootOffset + WALK_STEP_STUDS)
			if floor and bodyFitsAt(rootOffset, bodyRadius, floor) and not (crowded and crowded(floor)) then
				return floor
			end
		end
	end
	return nil
end

-- Can the mob walk a straight leg from `fromGround` to `toGround` (both
-- ground points)? See the WALK_* constants.
local function canWalkStraight(record: Record, fromGround: Vector3, toGround: Vector3): boolean
	local lift = Vector3.new(0, record.rootOffset, 0)
	local delta = toGround - fromGround
	local flatLength = flat(delta).Magnitude
	if flatLength < 0.05 then
		return true
	end

	local radius = probeRadius(record.rootOffset, record.bodyRadius)
	local hit = workspace:Spherecast(fromGround + lift, radius, delta, getWalkParams())
	if hit and not isCharacterPart(hit.Instance) then
		return false
	end
	-- The body must FIT where the leg ends: a sweep stops at the goal, so a
	-- goal hugging a wall would otherwise park the mob half inside it.
	if not bodyFitsAt(record.rootOffset, record.bodyRadius, toGround) then
		return false
	end
	-- And back from the goal: a cast ignores any part it STARTS inside, so
	-- a mob already pressed into a wall would pass the forward check and
	-- walk out through it. From the far side the wall's face is hit.
	local back = workspace:Raycast(toGround + lift, -delta, getWalkParams())
	if back and not isCharacterPart(back.Instance) then
		return false
	end

	local samples = math.clamp(math.ceil(flatLength / WALK_FLOOR_SAMPLE_STUDS), 1, WALK_FLOOR_SAMPLES_MAX)
	local probeLift = Vector3.new(0, WALK_STEP_STUDS, 0)
	for index = 1, samples do
		local expected = fromGround:Lerp(toGround, index / samples)
		if not floorBelow(expected + probeLift, WALK_STEP_STUDS * 2) then
			return false
		end
	end
	return true
end

--[ Movement ]--

-- Starts a new leg from where the mob is now and tells every client.
function MobSimService._issueMove(
	_self: typeof(MobSimService),
	record: Record,
	now: number,
	points: { Vector3 },
	kind: string,
	-- A forced speed (Carry: the mob is moved, not walking). Nil = its own.
	speedOverride: number?
)
	if #points > MAX_LEG_POINTS then
		points = table.move(points, 1, MAX_LEG_POINTS, 1, table.create(MAX_LEG_POINTS))
	end
	local speed = speedOverride or effectiveSpeed(record)
	record.move = mobPath.new(now, speed, record.ground, points, record.yaw)
	record.moveKind = kind
	MobNetwork.MobMove.FireAll({
		Id = record.id,
		StartTime = now,
		Speed = speed,
		Start = record.ground,
		Points = points,
		Yaw = record.yaw,
	})
end

function MobSimService._stop(self: typeof(MobSimService), record: Record, now: number)
	self:_issueMove(record, now, {}, "stop")
end

-- The points of the current leg still ahead of the mob.
local function remainingPoints(move: mobPath.Move): { Vector3 }
	local remaining = {}
	for index = move.hint, #move.points do
		table.insert(remaining, move.points[index])
	end
	return remaining
end

--[ Pathfinding ]--

function MobSimService._requestPath(self: typeof(MobSimService), record: Record, now: number, goal: Vector3)
	if record.pathPending then
		return
	end
	local backoff = math.min(PATH_RECOMPUTE_SECONDS * 2 ^ record.pathFailures, PATH_FAILURE_BACKOFF_MAX)
	if now - record.lastPathAt < backoff then
		return
	end
	-- Still walking a path to (roughly) where the target still is: keep it.
	local _, _, moving = mobPath.sample(record.move, now)
	if
		moving
		and record.moveKind == "path"
		and record.pathGoal
		and (goal - record.pathGoal).Magnitude <= PATH_RECOMPUTE_MOVE_STUDS
	then
		return
	end
	record.pathPending = true
	record.lastPathAt = now
	record.pathGoal = goal
	table.insert(self._pathQueue, record)
end

function MobSimService._computePath(self: typeof(MobSimService), record: Record)
	self._pathsInFlight += 1
	local path = record.path
	if not path then
		path = PathfindingService:CreatePath({
			-- Never narrower than the body, or a path would hug walls the
			-- body then clips into.
			AgentRadius = math.max(record.data.agentRadius or 2, record.bodyRadius),
			AgentHeight = 5,
			AgentCanJump = false,
			WaypointSpacing = PATH_WAYPOINT_SPACING,
			Costs = {
				SmoothPlastic = 1,
				Plastic = PATH_PLASTIC_COST,
			},
		})
		record.path = path
	end
	local goal = record.pathGoal :: Vector3
	local from = rootPosition(record)
	local ok = pcall(function()
		(path :: Path):ComputeAsync(from, goal)
	end)
	self._pathsInFlight -= 1
	record.pathPending = false

	-- The mob may have died, started an attack or lost its target while the
	-- compute yielded.
	if not record.alive or record.state ~= STATE_CHASE then
		return
	end
	local now = GameClock.Now()
	record.ground = (mobPath.sample(record.move, now))

	if ok and (path :: Path).Status == Enum.PathStatus.Success then
		local points = {}
		for index, waypoint in (path :: Path):GetWaypoints() do
			-- Waypoint 1 is where the mob already stands.
			if index > 1 then
				table.insert(points, waypoint.Position)
			end
		end
		if #points > 0 then
			record.pathFailures = 0
			self:_issueMove(record, now, points, "path")
			return
		end
	end

	-- No path (the navmesh does not reach, a prop walls the goal off): back
	-- off before asking the pathfinder again, and meanwhile walk straight
	-- at the target only if that leg is genuinely walkable. MobBase walked
	-- straight regardless and let the Humanoid bump into the wall; with no
	-- body to stop it, a sim mob would walk through, so it holds instead.
	record.pathFailures += 1
	local floor = floorBelow(goal, PLAYER_ROOT_HEIGHT + GOAL_FLOOR_SEARCH_STUDS)
	if floor and canWalkStraight(record, record.ground, floor) then
		record.chaseGoal = floor
		record.chaseTargetAt = goal
		self:_issueMove(record, now, { floor }, "direct")
	else
		self:_stop(record, now)
	end
end

function MobSimService._pumpPathQueue(self: typeof(MobSimService))
	local started = 0
	while #self._pathQueue > 0 and started < PATH_STARTS_PER_FRAME and self._pathsInFlight < PATH_MAX_IN_FLIGHT do
		local record = table.remove(self._pathQueue, 1) :: Record
		if record.alive and record.state == STATE_CHASE then
			started += 1
			task.spawn(self._computePath, self, record)
		else
			record.pathPending = false
		end
	end
end

--[ States ]--

-- `afterAttack`: the roam that follows an attack. A mob with a MobData
-- `attackInterval` (hit to hit, 2026-10-30) rests only what is left of a
-- roll in that range once the attack's own time is taken off; everything
-- else roams ROAM_DURATION_MIN-MAX.
function MobSimService._enterRoaming(self: typeof(MobSimService), record: Record, now: number, afterAttack: boolean?)
	record.state = STATE_ROAMING
	-- Its attack is over (or its target gone): the turn frees for the next.
	self:_releaseTurn(record)
	record.waitingTurn = false
	record.chosenAttack = nil
	record.chaseGoal = nil
	record.baseSpeed = record.walkSpeed / 2
	if record.faceUserId then
		record.faceUserId = nil
		record.model:SetAttribute(FACE_USER_ATTRIBUTE, nil)
	end
	local interval = record.data and record.data.attackInterval
	if afterAttack and interval and record.attackStartedAt then
		local roll = interval[1] + math.random() * (interval[2] - interval[1])
		record.stateEndTime = now + math.max(roll - (now - record.attackStartedAt), 0)
	else
		record.stateEndTime = now + math.random(ROAM_DURATION_MIN, ROAM_DURATION_MAX)
	end

	-- After an attack, with its target still there: it circles it for that
	-- long instead of wandering off (a support mob too, when nobody needs
	-- its heal).
	local targetRoot = record.targetRoot
	if
		afterAttack
		and record.target
		and targetRoot
		and targetRoot.Parent
		and (not record.data.support or not self:_someoneToHeal(record, now))
	then
		self:_enterStrafe(record, now, record.stateEndTime)
		if record.state == STATE_STRAFE then
			return
		end
	end

	local origin = rootPosition(record)
	for attempt = 1, ROAM_PICK_ATTEMPTS do
		local angle = math.random() * math.pi * 2
		local distance = if attempt <= ROAM_PICK_ATTEMPTS / 2
			then math.random(ROAM_RADIUS_MIN, ROAM_RADIUS_MAX)
			else math.random(ROAM_SHORT_RADIUS_MIN, ROAM_SHORT_RADIUS_MAX)
		local candidate = origin + Vector3.new(math.cos(angle) * distance, 0, math.sin(angle) * distance)
		local floor = floorBelow(candidate, record.rootOffset + ROAM_FLOOR_SLOP_STUDS)
		if floor and canWalkStraight(record, record.ground, floor) then
			self:_issueMove(record, now, { floor }, "roam")
			return
		end
	end
	self:_stop(record, now)
end

-- One of the random-pick attacks, by MobData `weight` (default 1; the
-- sim pick was even until 2026-12-10, when the Sentinel's Slam got 2).
local function pickRandomAttack(record: Record): number?
	local candidates = record.randomAttackIndices
	local total = 0
	for _, index in candidates do
		total += math.max(record.attackPool[index].weight or 1, 0)
	end
	if total <= 0 then
		return if #candidates > 0 then candidates[math.random(1, #candidates)] else nil
	end
	local roll = math.random() * total
	for _, index in candidates do
		roll -= math.max(record.attackPool[index].weight or 1, 0)
		if roll <= 0 then
			return index
		end
	end
	return candidates[#candidates]
end

-- THE STRAFE (2026-12-02). Between attacks a mob with a target no longer
-- wanders off: it CIRCLES the target at the edge of its own reach, facing
-- it, drifting in and out, until its rest is up, and then attacks from
-- where it stands. Every regular mob but a support one (the Healer flees).
--
-- The band it keeps to comes from its attacks' ranges (the close-range
-- ones aside): STRAFE_BAND_NEAR to STRAFE_BAND_FAR of the longest.
local function strafeBand(record: Record): (number?, number?)
	local nearest, farthest = math.huge, 0
	for _, index in record.randomAttackIndices do
		local range = record.attackPool[index].attackRange
		if type(range) == "number" then
			nearest = math.min(nearest, range)
			farthest = math.max(farthest, range)
		end
	end
	if farthest <= 0 then
		return nil, nil
	end
	-- Round its attack range itself (2026-12-02): a little inside it to a
	-- few studs past it, so it often has to step in to attack.
	-- CLOSER (2026-12-02, third pass): well inside its range, ranged mobs
	-- included (the Shaman, range 50, circles as if it were
	-- STRAFE_RANGE_CAP_STUDS).
	local base = math.min(farthest, STRAFE_RANGE_CAP_STUDS)
	return base * STRAFE_BAND_NEAR, base * STRAFE_BAND_FAR
end

-- The ring a mob WAITING for an attack turn circles on: just outside its
-- strafe band (see TURN_WAIT_BAND_NEAR).
local function waitBand(record: Record): (number?, number?)
	local _, far = strafeBand(record)
	if not far then
		return nil, nil
	end
	local base = far / STRAFE_BAND_FAR
	return base * TURN_WAIT_BAND_NEAR, base * TURN_WAIT_BAND_FAR
end

-- Which turn pool an attack draws from.
local function turnPoolOf(attack: any): string
	return if attack and attack.kind == "ranged" then "ranged" else "melee"
end

-- Where to aim a chase at a moving target (see LEAD_MIN_STUDS).
local function leadPoint(record: Record, targetRoot: BasePart, targetDistance: number): Vector3
	local position = targetRoot.Position
	if targetDistance <= LEAD_MIN_STUDS then
		return position
	end
	local lead = math.min(targetDistance / math.max(record.walkSpeed, 1), LEAD_MAX_SECONDS)
	local offset = flat(targetRoot.AssemblyLinearVelocity) * lead
	if offset.Magnitude > LEAD_MAX_STUDS then
		offset = offset.Unit * LEAD_MAX_STUDS
	end
	return position + offset
end

-- Who every client turns this mob to face while it circles (the proxy's
-- FaceUserId attribute; MobRenderController). Nil: it faces where it walks.
local function setFacing(record: Record, userId: number?)
	if record.faceUserId ~= userId then
		record.faceUserId = userId
		record.model:SetAttribute(FACE_USER_ATTRIBUTE, userId)
	end
end

-- SOFT SPACING: true when another sim mob stands on `spot` or is on its
-- way there (its claimed goal). Mobs do not collide with each other; this
-- is what keeps them from choosing to stand inside one another.
function MobSimService._spotTaken(self: typeof(MobSimService), record: Record, spot: Vector3): boolean
	for _, other in self._records do
		if other ~= record and other.alive then
			local spacing = record.bodyRadius + other.bodyRadius + MOB_SPACING_STUDS
			-- Only a spot that brings it NEARER the other counts. Two mobs
			-- already overlapping found every spot within a step "taken" by
			-- each other and stood there for good (2026-12-02): a step that
			-- takes them apart is always free.
			local gap = flat(other.ground - spot).Magnitude
			if gap < spacing and gap < flat(other.ground - record.ground).Magnitude then
				return true
			end
			local goal = other.chaseGoal
			if goal then
				local goalGap = flat(goal - spot).Magnitude
				if goalGap < spacing and goalGap < flat(goal - record.ground).Magnitude then
					return true
				end
			end
		end
	end
	return false
end

-- A mob standing inside another steps out of it (the one made later
-- moves, or whichever is not mid-attack).
function MobSimService._stepApart(self: typeof(MobSimService), record: Record, now: number)
	for _, other in self._records do
		if other == record or not other.alive then
			continue
		end
		if other.id > record.id and other.state ~= STATE_ATTACKING then
			continue
		end
		local spacing = record.bodyRadius + other.bodyRadius + MOB_SPACING_STUDS
		local gap = flat(record.ground - other.ground)
		if gap.Magnitude >= spacing * STEP_APART_OVERLAP_SHARE then
			continue
		end
		local angle = math.random() * math.pi * 2
		local direction = if gap.Magnitude > 0.05 then gap.Unit else Vector3.new(math.cos(angle), 0, math.sin(angle))
		local candidate = rootPosition(record) + direction * (spacing - gap.Magnitude + STEP_APART_EXTRA_STUDS)
		local floor = floorBelow(candidate, record.rootOffset + ROAM_FLOOR_SLOP_STUDS)
		if floor and canWalkStraight(record, record.ground, floor) then
			self:_issueMove(record, now, { floor }, "roam")
		end
		return
	end
end

function MobSimService._enterStrafe(
	self: typeof(MobSimService),
	record: Record,
	now: number,
	restUntil: number,
	-- True: it circles as a mob WAITING for an attack turn (waitBand).
	waiting: boolean?
)
	local near, far
	if waiting then
		near, far = waitBand(record)
	else
		near, far = strafeBand(record)
	end
	if not near or not far then
		self:_enterRoaming(record, now)
		return
	end
	-- A waiter re-entering after a turn check keeps going the same way round.
	local keepSign = waiting == true and record.waitingTurn
	record.state = STATE_STRAFE
	record.waitingTurn = waiting == true
	record.chosenAttack = nil
	record.chaseGoal = nil
	record.chaseTargetAt = nil
	record.stateEndTime = restUntil
	record.strafeNear, record.strafeFar = near, far
	if not keepSign then
		record.strafeSign = if math.random() < 0.5 then 1 else -1
	end
	record.strafePauseUntil = now
	record.baseSpeed = record.walkSpeed * STRAFE_SPEED_FRACTION
end

--[ Attack turns ]--

-- How many OTHER mobs hold a live turn on `target` from `pool`.
function MobSimService._turnsInUse(
	self: typeof(MobSimService),
	target: Model,
	pool: string,
	now: number,
	except: Record
): number
	local count = 0
	for _, other in self._records do
		if
			other ~= except
			and other.alive
			and other.turnTarget == target
			and other.turnPool == pool
			and (other.state == STATE_ATTACKING or now - other.turnTakenAt < TURN_MAX_HOLD_SECONDS)
		then
			count += 1
		end
	end
	return count
end

function MobSimService._releaseTurn(_self: typeof(MobSimService), record: Record)
	record.turnTarget = nil
	record.turnPool = nil
	record.flankPending = false
end

-- True when this mob may attack its target now: it holds a turn on it, or
-- takes a free one. Support mobs, and mobs with no ring to wait on, never
-- wait.
function MobSimService._holdsTurn(self: typeof(MobSimService), record: Record, now: number): boolean
	local target = record.target
	if not target or record.data.support or not (waitBand(record)) then
		return true
	end
	local pool = turnPoolOf(record.chosenAttack)
	if record.turnTarget == target and record.turnPool == pool then
		if now - record.turnTakenAt < TURN_MAX_HOLD_SECONDS then
			return true
		end
		self:_releaseTurn(record)
		record.turnBlockedUntil = now + TURN_LAPSE_COOLDOWN_SECONDS
		return false
	end
	if record.turnTarget then
		self:_releaseTurn(record)
	end
	if now < record.turnBlockedUntil then
		return false
	end
	local cap = if pool == "ranged" then TURNS_RANGED_PER_TARGET else TURNS_MELEE_PER_TARGET
	if self:_turnsInUse(target, pool, now, record) >= cap then
		return false
	end
	record.turnTarget = target
	record.turnPool = pool
	record.turnTakenAt = now
	record.flankPending = pool == "melee"
	return true
end

function MobSimService._strafeStep(self: typeof(MobSimService), record: Record, now: number)
	if record.model:GetAttribute(Attributes.Jailed) then
		return
	end
	local targetRoot = record.targetRoot :: BasePart
	local targetPosition = targetRoot.Position
	local player = if record.target then Players:GetPlayerFromCharacter(record.target) else nil
	setFacing(record, if player then player.UserId else nil)

	local toTarget = flat(targetPosition - rootPosition(record))
	local _, _, moving = mobPath.sample(record.move, now)
	if moving then
		-- Keep the leg while the target is still about where it was aimed.
		local aimedAt = record.chaseTargetAt
		if
			record.moveKind ~= "strafe"
			or (aimedAt and flat(targetPosition - aimedAt).Magnitude <= STRAFE_REAIM_STUDS)
		then
			return
		end
	else
		-- Standing: the proxy faces the target too (its next leg and its
		-- attack start from this facing).
		record.yaw = mobPath.yawFromDirection(toTarget) or record.yaw
		if record.moveKind == "strafe" then
			-- A leg just ended: the next starts at once. No mob stands still
			-- while it circles (they held a beat half the time at first).
			record.moveKind = "stop"
			record.chaseGoal = record.ground
		end
		if now < record.strafePauseUntil then
			return
		end
	end

	-- The next spot: round the target one way (it turns about now and
	-- then), at a fresh distance inside its band, so it also walks in and
	-- backs off. Tried the other way round, then in shorter steps, when the
	-- first is off the floor, behind a wall or taken by another mob.
	local away = if toTarget.Magnitude > 0.05 then -toTarget.Unit else Vector3.xAxis
	local depth = PLAYER_ROOT_HEIGHT + GOAL_FLOOR_SEARCH_STUDS
	if math.random() < STRAFE_FLIP_CHANCE then
		record.strafeSign = -record.strafeSign
	end
	local radius = record.strafeNear + math.random() * (record.strafeFar - record.strafeNear)
	local arc = STRAFE_ARC_MIN_STUDS + math.random() * (STRAFE_ARC_MAX_STUDS - STRAFE_ARC_MIN_STUDS)
	for attempt = 1, 4 do
		local sign = if attempt % 2 == 1 then record.strafeSign else -record.strafeSign
		local step = if attempt <= 2 then arc else arc / 2
		local angle = sign * step / math.max(radius, 1)
		local point = targetPosition + CFrame.Angles(0, angle, 0):VectorToWorldSpace(away) * radius
		local floor = floorBelow(point, depth)
		local walkable = floor ~= nil
			and flat(floor - record.ground).Magnitude > CHASE_SAME_SPOT_STUDS
			and canWalkStraight(record, record.ground, floor)
		-- Every spot crowded: the last walkable one is taken anyway (it
		-- keeps moving rather than stand inside a pack).
		if floor and walkable and (attempt == 4 or not self:_spotTaken(record, floor)) then
			record.strafeSign = sign
			record.chaseGoal = floor
			record.chaseTargetAt = targetPosition
			-- One speed, in or out (it closed at its full walk on a target
			-- that had got away, which read as faster forwards than back).
			record.baseSpeed = record.walkSpeed * STRAFE_SPEED_FRACTION
			self:_issueMove(record, now, { floor }, "strafe")
			return
		end
	end
	-- Nowhere to go: it holds where it is and looks again shortly.
	record.strafePauseUntil = now + STRAFE_BLOCKED_RETRY_SECONDS
	if moving then
		self:_stop(record, now)
	end
end

function MobSimService._enterChase(_self: typeof(MobSimService), record: Record)
	record.state = STATE_CHASE
	if record.faceUserId then
		record.faceUserId = nil
		record.model:SetAttribute(FACE_USER_ATTRIBUTE, nil)
	end
	record.baseSpeed = record.walkSpeed
	record.chaseGoal = nil
	record.pathFailures = 0
	record.lastPathAt = 0
	local picked = pickRandomAttack(record)
	if picked then
		record.chosenAttackIndex = picked
		record.chosenAttack = record.attackPool[picked]
	end
end

function MobSimService._chaseStep(self: typeof(MobSimService), record: Record, now: number)
	-- Jailed: no attack, no movement (MobBase._chaseStep's first gate).
	if record.model:GetAttribute(Attributes.Jailed) then
		return
	end
	local targetRoot = record.targetRoot :: BasePart
	local from = rootPosition(record)
	local targetPosition = targetRoot.Position

	-- ONE line-of-sight ray per think, shared by the attack gate and the
	-- movement choice below.
	local lineOfSight: boolean? = nil
	local function sight(): boolean
		if lineOfSight == nil then
			lineOfSight = hasLineOfSight(from, targetRoot)
		end
		return lineOfSight :: boolean
	end

	-- A close-range attack (the Shaman's slash) takes over from the chase's
	-- pick whenever the target is inside its closeRange.
	local targetDistance = (from - targetPosition).Magnitude
	local overridden = false
	for _, index in record.closeAttackIndices do
		local closeAttack = record.attackPool[index]
		-- (Passed over this time: see `closeChance`.)
		if targetDistance <= closeAttack.closeRange and not skipCloseAttacks[record] then
			record.chosenAttack = closeAttack
			record.chosenAttackIndex = index
			overridden = true
			break
		end
	end
	-- The target backed out of every close range: hand the chase back to a
	-- random pick (the Shaman goes back to casting, not chasing to melee).
	local current = record.chosenAttack
	if not overridden and current and current.closeRange and #record.randomAttackIndices > 0 then
		local picked = pickRandomAttack(record) :: number
		record.chosenAttackIndex = picked
		record.chosenAttack = record.attackPool[picked]
	end

	local attack = record.chosenAttack
	-- ATTACK TURNS: with no free turn on this target it waits on the ring
	-- outside the fight (closing to it first when further out).
	local waiting = attack ~= nil and not self:_holdsTurn(record, now)
	if waiting then
		local _, waitFar = waitBand(record)
		if waitFar and targetDistance <= waitFar + TURN_WAIT_JOIN_SLACK_STUDS and sight() then
			local recheck = TURN_RECHECK_MIN_SECONDS
				+ math.random() * (TURN_RECHECK_MAX_SECONDS - TURN_RECHECK_MIN_SECONDS)
			self:_enterStrafe(record, now, now + recheck, true)
			if record.state == STATE_STRAFE then
				self:_strafeStep(record, now)
			end
			return
		end
	elseif attack and record.flankPending and targetDistance <= FLANK_START_STUDS then
		-- Its turn just began: round to the target's open side first.
		record.flankPending = false
		if sight() and self:_startFlank(record, now, targetRoot, from, attack) then
			return
		end
	end

	-- Mid-flank it holds its attack until it gets there (FLANK_MAX_SECONDS).
	local _, _, flankMoving = mobPath.sample(record.move, now)
	local flanking = record.moveKind == "flank" and flankMoving and now < record.flankUntil
	if flanking then
		return
	end
	if record.moveKind == "flank" then
		-- Round its side: it faces where it walks again.
		setFacing(record, nil)
	end

	if attack and not waiting and targetDistance <= attack.attackRange then
		if not attack.requiresLineOfSight or sight() then
			self:_startAttack(record, now)
			return
		end
	end

	if sight() then
		-- Where this mob would stand: beside the target at its own approach
		-- angle, at the target's FLOOR height (a jumping player must not
		-- lift the leg). Compared flat, so a jump does not re-aim either.
		-- A waiter stops on its ring instead.
		local reach = if attack then attack.attackRange else CHASE_STOP_MAX_STUDS
		local waitNear = if waiting then waitBand(record) else nil
		local stopDistance = waitNear
			or math.clamp(reach * CHASE_STOP_RANGE_FRACTION, CHASE_STOP_MIN_STUDS, CHASE_STOP_MAX_STUDS)
		-- Aimed where a running target is going (see LEAD_MIN_STUDS).
		local aimAt = leadPoint(record, targetRoot, targetDistance)
		local away = flat(from - aimAt)
		away = if away.Magnitude > 0.05 then away.Unit else Vector3.xAxis

		local _, _, moving = mobPath.sample(record.move, now)
		local chaseGoal = record.chaseGoal
		-- Standing on the goal already (the target is above or below the
		-- attack's reach): no zero-length leg every think.
		local arrived = not moving
			and chaseGoal ~= nil
			and flat(chaseGoal - record.ground).Magnitude < CHASE_REGOAL_STUDS
		local regoal = math.max(CHASE_REGOAL_STUDS, (from - targetPosition).Magnitude * CHASE_REGOAL_DISTANCE_FRACTION)
		-- Standing but out of reach: the target drifted a little since this
		-- leg was aimed (under the re-aim distance), which used to leave the
		-- mob waiting beside it until the player moved further. Re-aim now.
		local outOfReach = not moving and targetDistance > reach
		local needsLeg = record.moveKind ~= "direct"
			or (not moving and not arrived)
			or outOfReach
			or chaseGoal == nil
			or record.chaseTargetAt == nil
			or flat(targetPosition - (record.chaseTargetAt :: Vector3)).Magnitude > regoal
		if not needsLeg then
			return
		end

		if now >= record.walkCheckAt then
			-- The lead point first, then the target itself (a lead into a
			-- wall or off a ledge).
			local aims: { Vector3 } = { targetPosition }
			if aimAt ~= targetPosition then
				aims = { aimAt, targetPosition }
			end
			for _, aim in aims do
				local aimAway = flat(from - aim)
				aimAway = if aimAway.Magnitude > 0.05 then aimAway.Unit else away
				local goal = self:_pickChaseGoal(record, aim, aimAway, stopDistance)
				-- A goal the mob already stands on is no leg at all (the target
				-- is straight above or below): nothing to send.
				if goal and flat(goal - record.ground).Magnitude < CHASE_SAME_SPOT_STUDS then
					return
				end
				if goal and canWalkStraight(record, record.ground, goal) then
					record.chaseGoal = goal
					record.chaseTargetAt = targetPosition
					self:_issueMove(record, now, { goal }, "direct")
					return
				end
			end
			record.walkCheckAt = now + WALK_RECHECK_SECONDS
		end
		-- Seen but not walkable straight (a railing, a gap, a low wall):
		-- path around it below.
	end

	record.chaseGoal = nil
	record.chaseTargetAt = nil
	self:_requestPath(record, now, targetPosition)
end

-- The floor point this mob should stand on beside the target: its own
-- approach angle first, then swung CHASE_SEPARATION_STEP either way (twice)
-- while another sim mob already aims within CHASE_SEPARATION_STUDS of it,
-- so a pack spreads round the player instead of stacking on one spot.
-- nil when there is no floor there.
function MobSimService._pickChaseGoal(
	self: typeof(MobSimService),
	record: Record,
	targetPosition: Vector3,
	away: Vector3,
	stopDistance: number
): Vector3?
	local depth = PLAYER_ROOT_HEIGHT + GOAL_FLOOR_SEARCH_STUDS
	local fallback: Vector3? = nil
	for _, swing in { 0, 1, -1, 2, -2 } do
		local angle = record.approachAngle + swing * CHASE_SEPARATION_STEP
		local point = targetPosition + CFrame.Angles(0, angle, 0):VectorToWorldSpace(away) * stopDistance
		local floor = floorBelow(point, depth)
		if not floor then
			continue
		end
		fallback = fallback or floor
		local crowded = false
		for _, other in self._records do
			local otherGoal = other.chaseGoal
			if other ~= record and otherGoal and flat(otherGoal - floor).Magnitude < CHASE_SEPARATION_STUDS then
				crowded = true
				break
			end
		end
		if not crowded then
			return floor
		end
	end
	return fallback
end

-- FLANK (see FLANK_START_STUDS): sends the leg round to the target's best
-- open side and returns true, or false when its own side is already the
-- best (or nothing round there is walkable) and it closes in as usual.
function MobSimService._startFlank(
	self: typeof(MobSimService),
	record: Record,
	now: number,
	targetRoot: BasePart,
	from: Vector3,
	attack: any
): boolean
	local targetPosition = targetRoot.Position
	local offset = flat(from - targetPosition)
	local distance = offset.Magnitude
	if distance < 0.05 then
		return false
	end
	local away = offset.Unit
	local look = flat(targetRoot.CFrame.LookVector)
	look = if look.Magnitude > 0.05 then look.Unit else -away

	-- The sides the target's other attackers come from.
	local others: { Vector3 } = {}
	for _, other in self._records do
		if other ~= record and other.alive and other.turnTarget == record.target then
			local side = flat((other.chaseGoal or other.ground) - targetPosition)
			if side.Magnitude > 0.05 then
				table.insert(others, side.Unit)
			end
		end
	end

	local candidates: { { step: number, direction: Vector3, score: number } } = {}
	for step = -FLANK_STEPS_EACH_SIDE, FLANK_STEPS_EACH_SIDE do
		local direction = CFrame.Angles(0, step * FLANK_STEP_RADIANS, 0):VectorToWorldSpace(away)
		local spread = 1
		for _, side in others do
			spread = math.min(spread, (1 - direction:Dot(side)) / 2)
		end
		local behind = (1 - direction:Dot(look)) / 2
		local detour = math.abs(step) / FLANK_STEPS_EACH_SIDE
		table.insert(candidates, {
			step = step,
			direction = direction,
			score = FLANK_SPREAD_WEIGHT * spread + FLANK_BEHIND_WEIGHT * behind - FLANK_DETOUR_WEIGHT * detour,
		})
	end
	table.sort(candidates, function(a, b)
		return a.score > b.score
	end)

	local radius = math.clamp(
		distance,
		FLANK_RADIUS_MIN_STUDS,
		math.max(attack.attackRange * FLANK_RADIUS_RANGE_FRACTION, FLANK_RADIUS_MIN_STUDS)
	)
	local depth = PLAYER_ROOT_HEIGHT + GOAL_FLOOR_SEARCH_STUDS
	for _, candidate in candidates do
		if candidate.step == 0 then
			return false
		end
		local goal = floorBelow(targetPosition + candidate.direction * radius, depth)
		if not goal or self:_spotTaken(record, goal) then
			continue
		end
		local points = { goal }
		local legStart = record.ground
		if math.abs(candidate.step) * FLANK_STEP_RADIANS > FLANK_WAYPOINT_ANGLE then
			local halfway = CFrame.Angles(0, candidate.step * FLANK_STEP_RADIANS / 2, 0):VectorToWorldSpace(away)
			local mid = floorBelow(targetPosition + halfway * (radius + FLANK_WAYPOINT_EXTRA_STUDS), depth)
			if not mid or not canWalkStraight(record, legStart, mid) then
				continue
			end
			points = { mid, goal }
			legStart = mid
		end
		if canWalkStraight(record, legStart, goal) then
			record.chaseGoal = goal
			record.chaseTargetAt = targetPosition
			record.flankUntil = now + FLANK_MAX_SECONDS
			local player = if record.target then Players:GetPlayerFromCharacter(record.target) else nil
			setFacing(record, if player then player.UserId else nil)
			self:_issueMove(record, now, points, "flank")
			return true
		end
	end
	return false
end

--[ Attacks ]--

function MobSimService._setAttacking(_self: typeof(MobSimService), record: Record, attacking: boolean)
	local model = record.model
	if attacking then
		model:SetAttribute("AttackInterrupted", false)
	end
	model:SetAttribute(Attributes.MobIsAttacking, attacking)
	model:SetAttribute(Attributes.SuperArmor, attacking)
	model:SetAttribute("MobHighlightAttackActive", attacking)
end

-- Turns the standing mob to its target and pins it there: a stop leg with
-- the new facing for the clients, and the proxy written at once, because
-- the swing's hitbox and the ranged shot read the root's facing.
function MobSimService._faceTarget(self: typeof(MobSimService), record: Record, now: number)
	local targetRoot = record.targetRoot
	if targetRoot and targetRoot.Parent then
		local facing = mobPath.yawFromDirection(targetRoot.Position - rootPosition(record))
		if facing then
			record.yaw = facing
		end
	end
	self:_stop(record, now)
	local cframe = mobPath.rootCFrame(record.ground, record.yaw, record.rootOffset)
	record.root.CFrame = cframe
	record.written = cframe
end

-- THE CHARGE (MobData `chargeDistance`, 2026-12-02: the Walker). The mob
-- stands for the wind-up while a lane flashes down its facing, then RUNS
-- the lane like a boar: `chargeDistance` studs in `chargeSeconds`, cut
-- short of a wall or a drop by the walk checks. THE MOB IS THE HITBOX: a
-- player is hit when its body reaches them (within `chargeHitRadius` of
-- where the SERVER has it), not for standing in the lane.
--
-- Smooth: the run is one timed leg (MobMove), which every client plays on
-- the shared clock exactly as it plays a walk. Secure: the leg, the
-- mob's place along it and every hit test are the server's; a client
-- sends nothing. The proxy root is written as it goes, so spells and
-- weapons hit the mob where it is.
local CHARGE_SCALES = { 1, 0.9, 0.8, 0.7, 0.6, 0.5, 0.4, 0.3, 0.2, 0.1 }
-- Server time the charge ends, on the proxy: the renderer runs the mob's
-- legs and streams wind off it until then (MobRenderController).
local CHARGING_UNTIL_ATTRIBUTE = "ChargingUntil"
-- The lane's flash turns white for this long as the charge sets off, then
-- fades: from there the mob is the warning.
local CHARGE_TELEGRAPH_HIT_SECONDS = 0.25
-- How often the proxy is moved along the rest of a run whose hit is over.
local CHARGE_PROXY_STEP_SECONDS = 0.05
-- The dust it kicks up as it sets off: the combat pack's GroundDust, small
-- (the Hoverboard's take-off puff is 0.55 of it).
local CHARGE_DUST_VFX = "GroundDust"
local CHARGE_DUST_SCALE = 0.45
local CHARGE_DUST_EMIT_SCALE = 0.5
local CHARGE_DUST_GROUND_SNAP_STUDS = 10
-- The puff where it pulls up: the player's dodge dust (DodgeController
-- plays the same part, GameAssets.VFX.Dodge.Dodge.Part, at 10 a burst).
local CHARGE_STOP_VFX = "Dodge/Dodge/Part"
local CHARGE_STOP_EMIT_COUNT = 10

-- The farthest floor point up to `distance` studs along `heading` from
-- `from` that the mob can walk straight to, or nil.
local function chargeGoal(record: Record, from: Vector3, heading: Vector3, distance: number): Vector3?
	local lift = Vector3.new(0, record.rootOffset, 0)
	for _, scale in CHARGE_SCALES do
		local floor = floorBelow(
			from + heading * distance * scale + lift + Vector3.new(0, WALK_STEP_STUDS, 0),
			record.rootOffset + WALK_STEP_STUDS * 2
		)
		if floor and canWalkStraight(record, from, floor) then
			return floor
		end
	end
	return nil
end

function MobSimService._runCharge(self: typeof(MobSimService), record: Record, attack: any, generation: number)
	local from = record.ground
	local look = mobPath.rootCFrame(from, record.yaw, record.rootOffset).LookVector
	local heading = flat(look)
	heading = if heading.Magnitude > 0.05 then heading.Unit else Vector3.zAxis
	local goal = chargeGoal(record, from, heading, attack.chargeDistance)
	if not goal then
		-- Nowhere to run (its back to a wall): no charge this time.
		return
	end
	local length = flat(goal - from).Magnitude
	local speed = attack.chargeDistance / math.max(attack.chargeSeconds or 1, 0.1)
	local seconds = length / speed
	local reach: number = attack.chargeHitRadius or (record.bodyRadius + 1.5)
	local width: number = attack.chargeWidth or (reach * 2)
	-- The lane: from the mob to where it stops, exactly the run (its reach
	-- past the end was drawn too at first, 3.5 studs the mob never covers).
	local laneLength = length
	local centre = from + heading * (laneLength / 2)
	local model = record.model
	-- When the run it set off on will be over (set as it sets off).
	local chargeEndsAt: number? = nil
	local config: any = {
		hitbox = { shape = "box", size = Vector3.new(width, 0, laneLength) },
		cframe = CFrame.lookAt(centre, centre + heading),
		damage = attack.damage,
		canRagdoll = attack.canRagdoll,
		windUpDuration = attack.windUpDuration,
		hitFrameDuration = seconds,
		telegraphHitFrameDuration = CHARGE_TELEGRAPH_HIT_SECONDS,
		soundId = attack.soundId,
		soundVolume = attack.soundVolume,
		onHitStart = function()
			if not record.alive or record.attackGeneration ~= generation then
				return
			end
			-- From where it stands NOW (a knockback in the wind-up moved it),
			-- as far as it had planned.
			local now = GameClock.Now()
			local start = record.root.Position - Vector3.new(0, record.rootOffset, 0)
			local runTo = chargeGoal(record, start, heading, length)
			if not runTo then
				return
			end
			record.ground = start
			-- A small puff of dust under it as it sets off (at the start of
			-- the wind-up for an hour).
			emitVFXPart(CHARGE_DUST_VFX, CFrame.new(start + Vector3.new(0, record.rootOffset, 0)), nil, {
				GroundSnapDistance = CHARGE_DUST_GROUND_SNAP_STUDS,
				Scale = CHARGE_DUST_SCALE,
				EmitScale = CHARGE_DUST_EMIT_SCALE,
			})
			chargeEndsAt = now + flat(runTo - start).Magnitude / speed
			model:SetAttribute(CHARGING_UNTIL_ATTRIBUTE, chargeEndsAt)
			self:_issueMove(record, now, { runTo }, "charge", speed)
		end,
		bodyRadius = reach,
		bodyPosition = function(): Vector3
			-- Where the leg has it now; the proxy follows, so everything
			-- else on the server finds the mob there too.
			local ground = (mobPath.sample(record.move, GameClock.Now()))
			local cframe = mobPath.rootCFrame(ground, record.yaw, record.rootOffset)
			if record.alive and record.attackGeneration == generation then
				record.ground = ground
				record.root.CFrame = cframe
				record.written = cframe
			end
			return cframe.Position
		end,
	}
	MobService:SpawnHitbox(model, config)

	-- IT RUNS THE WHOLE LANE (2026-12-02). The hit window closes early once
	-- everyone it could hit has been hit or has dodged, and the run used to
	-- stop with it: a boar that caught its target in the first few studs
	-- pulled up there. It now keeps running to the end of its lane, hitting
	-- nobody else, unless it dies, is Jailed or is interrupted.
	while
		chargeEndsAt
		and GameClock.Now() < chargeEndsAt
		and record.alive
		and record.attackGeneration == generation
		and model.Parent
		and not model:GetAttribute(Attributes.Jailed)
		and model:GetAttribute("AttackInterrupted") ~= true
	do
		GameClock.Wait(CHARGE_PROXY_STEP_SECONDS)
		-- The proxy keeps up, so the mob can be hit where it is.
		config.bodyPosition()
	end

	-- Over (run out, or cut short by a Jail or an interrupt): it stops
	-- where it has got to.
	if model.Parent then
		model:SetAttribute(CHARGING_UNTIL_ATTRIBUTE, nil)
	end
	if record.alive and record.attackGeneration == generation then
		local now = GameClock.Now()
		local ground = (mobPath.sample(record.move, now))
		local cframe = mobPath.rootCFrame(ground, record.yaw, record.rootOffset)
		record.ground = ground
		record.root.CFrame = cframe
		record.written = cframe
		self:_stop(record, now)
		-- Where it pulls up: the puff a player's dodge kicks up, under its
		-- feet (only when it ran its lane out, not when it was cut short).
		if chargeEndsAt and now >= chargeEndsAt - CHARGE_PROXY_STEP_SECONDS then
			emitVFXPart(CHARGE_STOP_VFX, CFrame.new(ground + Vector3.new(0, record.rootOffset, 0)), nil, {
				GroundSnapDistance = CHARGE_DUST_GROUND_SNAP_STUDS,
				DefaultEmitCount = CHARGE_STOP_EMIT_COUNT,
			})
		end
	end
end

-- THE POUNCE (MobData `pounceRadius`, 2026-12-02: PotHead, the wolf). A
-- circle `pounceRadius` wide opens on the floor where the target stands as
-- the attack starts (pulled in to the nearest spot the mob can reach, at
-- most `pounceDistance` away) and fills over the wind-up. The mob crouches,
-- then LEAPS for the wind-up's last `pounceAirSeconds`, landing on the
-- circle's centre as it fills: everyone in the circle then is bitten.
--
-- The leap is one timed leg along the floor (smooth on every client, as a
-- walk is); the ARC is the renderer's, off the proxy's PounceStart /
-- PounceEnd / PounceHeight attributes. The circle, the landing and the hit
-- are the server's.
local POUNCE_START_ATTRIBUTE = "PounceStart"
local POUNCE_END_ATTRIBUTE = "PounceEnd"
local POUNCE_HEIGHT_ATTRIBUTE = "PounceHeight"
-- The proxy follows the leap this often, so spells find the mob in the air.
local POUNCE_PROXY_STEP_SECONDS = 0.05
local POUNCE_LANDING_LIFT_STUDS = 2.25

function MobSimService._runPounce(self: typeof(MobSimService), record: Record, attack: any, generation: number)
	local targetRoot = record.targetRoot
	local from = record.ground
	if not targetRoot or not targetRoot.Parent then
		return
	end
	local toTarget = flat(targetRoot.Position - (from + Vector3.new(0, record.rootOffset, 0)))
	local distance = math.min(toTarget.Magnitude, attack.pounceDistance or 24)
	local heading = if toTarget.Magnitude > 0.05
		then toTarget.Unit
		else flat(mobPath.rootCFrame(from, record.yaw, record.rootOffset).LookVector).Unit
	-- Where it lands: on the target, or as near as it can get.
	local reachable = if distance > 0.5 then chargeGoal(record, from, heading, distance) else nil
	local landing: Vector3 = reachable or from
	local windUp: number = attack.windUpDuration
	local airSeconds = math.clamp(attack.pounceAirSeconds or 0.5, 0.1, windUp)
	local leap = flat(landing - from).Magnitude
	local model = record.model

	-- The leap, for the last airSeconds of the wind-up.
	GameClock.Delay(windUp - airSeconds, function()
		if
			not record.alive
			or record.attackGeneration ~= generation
			or model:GetAttribute(Attributes.Jailed)
			or model:GetAttribute("AttackInterrupted") == true
		then
			return
		end
		local now = GameClock.Now()
		-- Three NUMBER attributes (doubles). They were one Vector3 at first:
		-- its floats cannot hold a server time to better than about two
		-- minutes, so the start and the end came out equal and no client
		-- ever drew the arc. The start is written last: it is what a client
		-- acts on.
		model:SetAttribute(POUNCE_HEIGHT_ATTRIBUTE, attack.pounceHeight or 6)
		model:SetAttribute(POUNCE_END_ATTRIBUTE, now + airSeconds)
		model:SetAttribute(POUNCE_START_ATTRIBUTE, now)
		-- Its sound, as it leaves the ground.
		if attack.leapSoundId then
			MobService:PlayWorldSound(attack.leapSoundId, record.root.Position, nil, attack.soundVolume)
		end
		if leap > 0.5 then
			record.ground = record.root.Position - Vector3.new(0, record.rootOffset, 0)
			self:_issueMove(record, now, { landing }, "pounce", leap / airSeconds)
		end
		while GameClock.Now() - now < airSeconds and record.alive and record.attackGeneration == generation do
			GameClock.Wait(POUNCE_PROXY_STEP_SECONDS)
			if not record.alive or record.attackGeneration ~= generation then
				return
			end
			local ground = (mobPath.sample(record.move, GameClock.Now()))
			local cframe = mobPath.rootCFrame(ground, record.yaw, record.rootOffset)
			record.ground = ground
			record.root.CFrame = cframe
			record.written = cframe
		end
	end)

	local config: any = {
		hitbox = { shape = "circle", size = Vector3.new(attack.pounceRadius * 2, 0, attack.pounceRadius * 2) },
		cframe = CFrame.new(landing),
		damage = attack.damage,
		canRagdoll = attack.canRagdoll,
		windUpDuration = windUp,
		hitFrameDuration = attack.hitFrameDuration,
		soundId = attack.soundId,
		-- It grows from its middle: the mob comes down on it from outside.
		sweepFrom = landing,
		-- Its burst where it comes down (authored with the floor
		-- POUNCE_LANDING_LIFT_STUDS under its pivot).
		onHitStart = function()
			if attack.landingVFX and record.alive and record.attackGeneration == generation then
				emitVFXPart(attack.landingVFX, CFrame.new(landing + Vector3.new(0, POUNCE_LANDING_LIFT_STUDS, 0)))
			end
		end,
	}
	MobService:SpawnHitbox(model, config)

	-- Down (or cut short): it stands where it has got to.
	if model.Parent then
		model:SetAttribute(POUNCE_START_ATTRIBUTE, nil)
		model:SetAttribute(POUNCE_END_ATTRIBUTE, nil)
	end
	if record.alive and record.attackGeneration == generation then
		local now = GameClock.Now()
		local ground = (mobPath.sample(record.move, now))
		local cframe = mobPath.rootCFrame(ground, record.yaw, record.rootOffset)
		record.ground = ground
		record.root.CFrame = cframe
		record.written = cframe
		self:_stop(record, now)
	end
end

-- One generic attack: face the target, stand still, wind up, strike
-- (MobService's shared melee hitbox, or the ranged cast), recover, roam.
-- Runs in its own thread; the think loop leaves an attacking mob alone.
function MobSimService._startAttack(self: typeof(MobSimService), record: Record, now: number)
	local attack = record.chosenAttack
	local targetRoot = record.targetRoot
	if not attack or not targetRoot then
		return
	end
	record.state = STATE_ATTACKING
	record.attackGeneration += 1
	record.attackStartedAt = GameClock.Now()
	local generation = record.attackGeneration
	local attackIndex = record.chosenAttackIndex
	-- `closeChance` (MobData): rolled here for the NEXT attack, once, so the
	-- think loop does not re-roll it every pass. On a miss the close attacks
	-- stand aside and the random pick is used up close as well.
	local skipNext = false
	for _, index in record.closeAttackIndices do
		local chance = record.attackPool[index].closeChance
		if chance and math.random() > chance then
			skipNext = true
		end
	end
	skipCloseAttacks[record] = skipNext

	-- Aim BEFORE the wind-up: the swing's hitbox and the ranged shot both
	-- read the root's facing (MobData hitboxCFrame / muzzleOffset).
	record.ground = (mobPath.sample(record.move, now))
	self:_faceTarget(record, now)

	self:_setAttacking(record, true)
	MobNetwork.MobAction.FireAll({
		Id = record.id,
		Kind = "Attack",
		AttackIndex = attackIndex,
	})

	task.spawn(function()
		if attack.kind == "ranged" then
			GameClock.Wait(attack.windUpDuration)
			local target = record.target
			local liveRoot = record.targetRoot
			if
				record.alive
				and record.attackGeneration == generation
				and target
				and liveRoot
				and liveRoot.Parent
				and not record.model:GetAttribute(Attributes.Jailed)
				and (not attack.requiresLineOfSight or hasLineOfSight(rootPosition(record), liveRoot))
			then
				-- A clone target fires on its owner's registry (the shot's lane
				-- decides whether the clone takes it, MobService).
				local clones = Blitz.OptionalService("ShadowCloneService")
				local player = Players:GetPlayerFromCharacter(target) or (clones and clones:OwnerOf(target))
				if player then
					MobService:FireMobRangedAttack(record.model, player, attack)
				end
			end
		elseif attack.chargeDistance then
			self:_runCharge(record, attack, generation)
		elseif attack.pounceRadius then
			self:_runPounce(record, attack, generation)
		else
			-- `strikes` swings in one attack (PotHead's double slash): each
			-- follow-up re-aims from where the last lunge left the mob, plays
			-- the swing again and runs its own telegraph + hit frame.
			local strikes = math.max(attack.strikes or 1, 1)
			-- `strikesMin`: the count is rolled for this attack (the Runic
			-- Executioner's Cleave, 1 to 3).
			if attack.strikesMin then
				strikes = math.random(math.clamp(math.floor(attack.strikesMin), 1, strikes), strikes)
			end
			for strike = 1, strikes do
				if strike > 1 then
					if
						not record.alive
						or record.attackGeneration ~= generation
						or record.model:GetAttribute(Attributes.Jailed)
					then
						break
					end
					record.ground = record.root.Position - Vector3.new(0, record.rootOffset, 0)
					self:_faceTarget(record, GameClock.Now())
					MobNetwork.MobAction.FireAll({
						Id = record.id,
						Kind = "Attack",
						AttackIndex = attackIndex,
					})
				end
				MobService:ExecuteMobAttack(
					record.model,
					attack,
					if strike > 1 then attack.followUpWindUpDuration else nil,
					strike
				)
			end
		end

		if not record.alive or record.attackGeneration ~= generation then
			return
		end
		record.model:SetAttribute("MobHighlightAttackActive", false)
		GameClock.Wait(attack.recoveryDuration or 0)
		if not record.alive or record.attackGeneration ~= generation then
			return
		end
		self:_setAttacking(record, false)

		-- A lunge moved the proxy (MobService PivotTo); pick up from there.
		-- A STAND LEG WHERE IT LANDED (2026-12-10): its leg was still the
		-- stop from before the attack, and every frame between thinks
		-- samples the leg into `ground`, so the mob slid back to where it
		-- had lunged from (the Sentinel's two lunging attacks).
		local resumeAt = GameClock.Now()
		record.ground = record.root.Position - Vector3.new(0, record.rootOffset, 0)
		record.written = record.root.CFrame
		self:_stop(record, resumeAt)
		self:_enterRoaming(record, resumeAt, true)
	end)
end

--[ Knockback ]--

-- Moves a mob by its queued push (see ApplyKnockback): the summed push,
-- or half of it, whichever the walk checks allow; nothing if neither.
function MobSimService._resolveKnockback(self: typeof(MobSimService), record: Record, now: number)
	local push = record.pushPending
	local stagger = record.staggerPending
	record.pushPending = Vector3.zero
	record.staggerPending = 0
	if not record.alive then
		return
	end

	local attacking = record.state == STATE_ATTACKING
	-- Mid-attack the proxy holds where the attack put it; otherwise the
	-- leg says where the mob is right now.
	local from = if attacking
		then record.root.Position - Vector3.new(0, record.rootOffset, 0)
		else (mobPath.sample(record.move, now))
	local lift = Vector3.new(0, record.rootOffset, 0)
	local landing: Vector3? = nil
	for _, scale in { 1, 0.5 } do
		local floor = floorBelow(
			from + push * scale + lift + Vector3.new(0, WALK_STEP_STUDS, 0),
			record.rootOffset + WALK_STEP_STUDS * 2
		)
		if floor and canWalkStraight(record, from, floor) then
			landing = floor
			break
		end
	end
	if not landing then
		return
	end

	record.ground = landing
	if attacking then
		-- The attack thread reads the proxy root when it resumes, and the
		-- step loop leaves an attacking mob's proxy alone: write it now.
		local cframe = mobPath.rootCFrame(landing, record.yaw, record.rootOffset)
		record.root.CFrame = cframe
		record.written = cframe
		self:_issueMove(record, now, {}, record.moveKind)
		return
	end

	-- Carry on with the same leg from the pushed spot, starting once the
	-- stagger is over; a chase re-aims on its first think after that.
	local resumeAt = now + stagger
	record.staggerUntil = resumeAt
	self:_issueMove(record, resumeAt, remainingPoints(record.move), record.moveKind)
end

--[ Support (the Healer) ]--

-- Every living mob model under the Mobs folder (sim proxies and MobBase
-- rigs alike), with its humanoid and root.
local function livingMobs(): { { model: Model, humanoid: Humanoid, root: BasePart } }
	local result = {}
	local folder = workspace.IgnoreInstances:FindFirstChild("Mobs")
	if not folder then
		return result
	end
	for _, model in folder:GetChildren() do
		if not model:IsA("Model") then
			continue
		end
		local humanoid = model:FindFirstChildOfClass("Humanoid")
		local root = model:FindFirstChild("HumanoidRootPart")
		if humanoid and root and root:IsA("BasePart") and humanoid.Health > 0 then
			table.insert(result, { model = model, humanoid = humanoid, root = root })
		end
	end
	return result
end

-- The heal attack in a support mob's pool, and its index (the client
-- plays that index's animation).
local function healAttackOf(record: Record): (any, number)
	for index, attack in record.attackPool do
		if attack.kind == "heal" then
			return attack, index
		end
	end
	return nil, 0
end

-- Where to drop the heal square: centred on the hurt ally (under
-- hurtBelow of its max health, within SUPPORT_HEAL_SEARCH_STUDS of the
-- caster) whose square would cover the most hurt
-- allies; ties go to the most hurt. Its floor point and the hurt allies
-- that square covers (healed even if they step out during the wind-up),
-- or nil when nobody needs healing. Out of the heal's own range is the
-- caller's business (walk there first).
-- A sim ally is placed where its leg puts it when the square LANDS (a
-- chasing Walker crosses a 10-stud square during the wind-up).
-- The caster never aims at ITSELF while any other mob is that near
-- (hurt or not): only a Healer left on its own heals itself on purpose.
-- It still heals when it happens to stand in an ally's square.
local function pickHealCenter(
	record: Record,
	heal: any,
	records: { [Model]: Record },
	now: number
): (Vector3?, { Model })
	local from = rootPosition(record)
	local landsAt = now + (heal.windUpDuration or 0)
	local mobs = livingMobs()
	local alone = true
	for _, mob in mobs do
		if mob.model ~= record.model and flat(mob.root.Position - from).Magnitude <= SUPPORT_HEAL_SEARCH_STUDS then
			alone = false
			break
		end
	end
	local hurt = {}
	for _, mob in mobs do
		if mob.model == record.model and not alone then
			continue
		end
		local humanoid = mob.humanoid
		if mob.model:GetAttribute(Attributes.Invulnerable) == true then
			continue
		end
		local fraction = humanoid.Health / math.max(humanoid.MaxHealth, 1)
		if fraction >= heal.hurtBelow then
			continue
		end
		local position = mob.root.Position
		local ally = records[mob.model]
		if ally and ally.state ~= STATE_ATTACKING then
			position = (mobPath.sample(ally.move, landsAt)) + Vector3.new(0, ally.rootOffset, 0)
		end
		if flat(position - from).Magnitude <= SUPPORT_HEAL_SEARCH_STUDS then
			table.insert(hurt, { model = mob.model, position = position, fraction = fraction })
		end
	end
	if #hurt == 0 then
		return nil, {}
	end
	local halfX, halfZ = heal.hitbox.size.X / 2, heal.hitbox.size.Z / 2
	local best, bestCount, bestFraction = nil, 0, math.huge
	for _, candidate in hurt do
		local count = 0
		for _, other in hurt do
			local offset = other.position - candidate.position
			if math.abs(offset.X) <= halfX and math.abs(offset.Z) <= halfZ then
				count += 1
			end
		end
		if count > bestCount or (count == bestCount and candidate.fraction < bestFraction) then
			best, bestCount, bestFraction = candidate, count, candidate.fraction
		end
	end
	local position = (best :: any).position
	local covered = {}
	for _, other in hurt do
		local offset = other.position - position
		if math.abs(offset.X) <= halfX and math.abs(offset.Z) <= halfZ then
			table.insert(covered, other.model)
		end
	end
	return floorBelow(position, SPAWN_FLOOR_SEARCH_STUDS) or position, covered
end

-- Where a support mob walks: SUPPORT_STANDOFF_STUDS short of `anchor`
-- (the spot it wants to drop its square on but cannot reach yet), on
-- its own side. nil when no floor is found there.
function MobSimService._supportGoal(_self: typeof(MobSimService), record: Record, heal: any, anchor: Vector3): Vector3?
	local from = rootPosition(record)
	local standoff = math.min(SUPPORT_STANDOFF_STUDS, heal.attackRange)
	local side = flat(from - anchor)
	side = if side.Magnitude > 0.05 then side.Unit else Vector3.xAxis
	local lift = Vector3.new(0, record.rootOffset + WALK_STEP_STUDS, 0)
	local depth = record.rootOffset + WALK_STEP_STUDS * 3
	return floorBelow(anchor + side * standoff + lift, depth) or floorBelow(anchor + lift, depth)
end

-- True when a support mob has an ally to heal right now (see
-- pickHealCenter).
function MobSimService._someoneToHeal(self: typeof(MobSimService), record: Record, now: number): boolean
	local heal = healAttackOf(record)
	if not heal then
		return false
	end
	local center = pickHealCenter(record, heal, self._byModel, now)
	return center ~= nil
end

-- A support mob's chase-state think. HEAL FIRST: a hurt ally in the
-- heal's range gets the square, one further out is walked toward. With
-- NOBODY to heal (every ally above hurtBelow, or it is the last mob and
-- unhurt) the square drops on the player it is chasing. Asked afresh each
-- think, so an ally hurt mid-walk turns it round. After the cast it
-- circles the player when nobody needs healing (_enterRoaming).
function MobSimService._supportStep(self: typeof(MobSimService), record: Record, now: number)
	if record.model:GetAttribute(Attributes.Jailed) then
		return
	end

	local heal, healIndex = healAttackOf(record)
	if not heal then
		return
	end
	local center: Vector3?, covered: { Model } = pickHealCenter(record, heal, self._byModel, now)
	if not center then
		local targetRoot = record.targetRoot
		if not targetRoot then
			self:_enterRoaming(record, now)
			return
		end
		center = floorBelow(targetRoot.Position, SPAWN_FLOOR_SEARCH_STUDS) or targetRoot.Position
	end
	local aimAt = center :: Vector3
	if flat(aimAt - rootPosition(record)).Magnitude <= heal.attackRange then
		record.chosenAttack = heal
		record.chosenAttackIndex = healIndex
		self:_startHeal(record, now, aimAt, covered)
		return
	end

	local goal = self:_supportGoal(record, heal, aimAt)
	if not goal then
		self:_enterRoaming(record, now)
		return
	end
	-- Already there, or already walking (straight or by path) to about
	-- this spot: nothing new to send. A goal it never managed to set off
	-- for (a refused walk, a failed path) is tried again.
	if flat(goal - record.ground).Magnitude < SUPPORT_ARRIVE_STUDS then
		record.chaseGoal = goal
		return
	end
	local _, _, moving = mobPath.sample(record.move, now)
	local current = record.chaseGoal
	if current and moving and flat(goal - current).Magnitude < SUPPORT_REGOAL_STUDS then
		return
	end
	record.chaseGoal = goal
	if now >= record.walkCheckAt then
		if canWalkStraight(record, record.ground, goal) then
			self:_issueMove(record, now, { goal }, "direct")
			return
		end
		record.walkCheckAt = now + WALK_RECHECK_SECONDS
	end
	self:_requestPath(record, now, goal)
end

-- The heal cast: face the square, stand, telegraph, then hurt and heal
-- (MobService.CastHealZone), recover, then roam 2-4 s like the Shaman
-- after a cast: that roam IS the gap between heals.
function MobSimService._startHeal(
	self: typeof(MobSimService),
	record: Record,
	now: number,
	center: Vector3,
	covered: { Model }
)
	local attack = record.chosenAttack
	record.state = STATE_ATTACKING
	record.attackGeneration += 1
	record.attackStartedAt = GameClock.Now()
	local generation = record.attackGeneration

	record.ground = (mobPath.sample(record.move, now))
	local facing = mobPath.yawFromDirection(center - rootPosition(record))
	if facing then
		record.yaw = facing
	end
	self:_stop(record, now)
	local cframe = mobPath.rootCFrame(record.ground, record.yaw, record.rootOffset)
	record.root.CFrame = cframe
	record.written = cframe

	self:_setAttacking(record, true)
	-- Which cast it is, for its look (MobRenderController: the Healer's
	-- Swipe on a player, its Heal on allies). Set before the action, which
	-- reaches the clients after it.
	record.model:SetAttribute(SUPPORT_ON_PLAYER_ATTRIBUTE, #covered == 0)
	MobNetwork.MobAction.FireAll({
		Id = record.id,
		Kind = "Attack",
		AttackIndex = record.chosenAttackIndex,
	})

	task.spawn(function()
		MobService:CastHealZone(record.model, attack, CFrame.new(center), covered)
		if not record.alive or record.attackGeneration ~= generation then
			return
		end
		record.model:SetAttribute("MobHighlightAttackActive", false)
		GameClock.Wait(attack.recoveryDuration or 0)
		if not record.alive or record.attackGeneration ~= generation then
			return
		end
		self:_setAttacking(record, false)
		record.ground = record.root.Position - Vector3.new(0, record.rootOffset, 0)
		record.written = record.root.CFrame
		-- A stand leg where it is (see the attack's own pick-up above).
		self:_stop(record, GameClock.Now())
		self:_enterRoaming(record, GameClock.Now(), true)
	end)
end

--[ Think ]--

function MobSimService._findTarget(_self: typeof(MobSimService), record: Record)
	local from = rootPosition(record)
	local nearest, nearestRoot, nearestDistance = nil, nil, math.huge
	for _, entry in alivePlayers do
		local distance = (entry.root.Position - from).Magnitude
		if distance < nearestDistance then
			nearest, nearestRoot, nearestDistance = entry.character, entry.root, distance
		end
	end
	record.nearestPlayerDistance = nearestDistance
	-- A taunt (TauntService: Sand Armor) outranks everything.
	local taunts = Blitz.OptionalService("TauntService")
	if taunts then
		local taunter, taunterRoot = taunts:GetTaunter(record.model)
		if taunter then
			record.target, record.targetRoot = taunter, taunterRoot
			return
		end
	end
	-- Shadow Clones draw aggro (ShadowCloneService:PickTarget), encounter
	-- enemies included (2026-11-07; they ignored clones before).
	local clones = Blitz.OptionalService("ShadowCloneService")
	if clones then
		local clone, cloneRoot = clones:PickTarget(from, record.detectionRange, nearestDistance)
		if clone then
			record.target, record.targetRoot = clone, cloneRoot
			return
		end
	end
	if nearestDistance < record.detectionRange then
		record.target, record.targetRoot = nearest, nearestRoot
	else
		record.target, record.targetRoot = nil, nil
	end
end

function MobSimService._think(self: typeof(MobSimService), record: Record, now: number)
	if record.state == STATE_ATTACKING then
		return
	end

	local ground, yaw, moving = mobPath.sample(record.move, now)
	record.ground, record.yaw = ground, yaw

	-- Knocked back: hold the pushed spot until the stagger ends (the leg
	-- already starts then).
	if now < record.staggerUntil then
		return
	end

	-- Chill / Jail landed or wore off mid-leg: re-send the rest of the leg
	-- at the new speed. A leg frozen at speed 0 (jailed) still has every
	-- point ahead of it, so it resumes the same way.
	local move = record.move
	local frozen = move.speed == 0 and #move.points > 0
	if (moving or frozen) and math.abs(effectiveSpeed(record) - move.speed) > 0.01 then
		self:_issueMove(record, now, remainingPoints(move), record.moveKind)
	end

	-- Standing inside geometry (spawned or lunged into a pillar)? Every
	-- walk check refuses a leg that starts in a wall, and the pathfinder
	-- cannot start inside a part, so the mob would stand there for good:
	-- walk it out to the nearest clear spot instead.
	if not moving and now >= record.unstickCheckAt then
		record.unstickCheckAt = now + UNSTICK_CHECK_SECONDS
		if not bodyFitsAt(record.rootOffset, record.bodyRadius, record.ground) then
			local clear = findClearGround(record.rootOffset, record.bodyRadius, record.ground)
			if clear then
				self:_issueMove(record, now, { clear }, "unstick")
				return
			end
		end
	end

	-- A mob without Enabled holds still, exactly as MobBase skips its tick
	-- (EncounterService freezes adds with it).
	if not record.model:GetAttribute(Attributes.Enabled) then
		return
	end

	self:_findTarget(record)
	-- A new target (a taunt, a clone, a nearer player): its old turn frees.
	if record.turnTarget and record.turnTarget ~= record.target then
		self:_releaseTurn(record)
	end

	if record.state == STATE_STRAFE then
		local targetRoot = record.targetRoot
		if not record.target or not targetRoot or not targetRoot.Parent then
			self:_enterRoaming(record, now)
		elseif record.data.support and (now >= record.stateEndTime or self:_someoneToHeal(record, now)) then
			-- A support mob casts again when rested, and breaks off at once
			-- for an ally that needs its heal.
			self:_enterChase(record)
			self:_supportStep(record, now)
		elseif now >= record.stateEndTime then
			-- Rested: it attacks from where it stands (or closes in first).
			self:_enterChase(record)
			self:_chaseStep(record, now)
		else
			self:_strafeStep(record, now)
		end
		return
	end

	if record.state == STATE_ROAMING then
		if now < record.stateEndTime then
			-- Standing inside another mob: step out of it.
			if not moving and now >= record.stepApartCheckAt then
				record.stepApartCheckAt = now + STEP_APART_CHECK_SECONDS
				self:_stepApart(record, now)
			end
			return
		end
		if record.target then
			self:_enterChase(record)
			if record.data.support then
				self:_supportStep(record, now)
			else
				self:_chaseStep(record, now)
			end
		else
			self:_enterRoaming(record, now)
		end
		return
	end

	if record.state == STATE_CHASE then
		local targetRoot = record.targetRoot
		if not targetRoot or not targetRoot.Parent then
			self:_enterRoaming(record, now)
			return
		end
		if record.data.support then
			self:_supportStep(record, now)
		else
			self:_chaseStep(record, now)
		end
	end
end

local function thinkInterval(record: Record): number
	local distance = record.nearestPlayerDistance
	if distance <= THINK_NEAR_STUDS then
		return THINK_INTERVAL_NEAR
	elseif distance <= THINK_MID_STUDS then
		return THINK_INTERVAL_MID
	end
	return THINK_INTERVAL_FAR
end

local movedParts: { BasePart } = {}
local movedCFrames: { CFrame } = {}

function MobSimService._step(self: typeof(MobSimService))
	local now = GameClock.Now()
	refreshAlivePlayers(now)

	for _, record in self._records do
		if record.pushPending ~= Vector3.zero then
			self:_resolveKnockback(record, now)
		end
		local thought = false
		if now >= record.nextThink then
			record.nextThink = now + thinkInterval(record)
			self:_think(record, now)
			thought = true
		end
		if record.state == STATE_ATTACKING then
			continue
		end
		if not thought then
			-- Between thinks, a mob within reach of a player still moves its
			-- proxy EVERY frame: melee boxes, bullets, arcane radii and aim
			-- assist all test the proxy, and must find it where the clients
			-- draw the body. Only the decisions run on the slow clock.
			if record.nearestPlayerDistance > TRACK_EVERY_FRAME_STUDS then
				continue
			end
			record.ground, record.yaw = mobPath.sample(record.move, now)
		end
		local cframe = mobPath.rootCFrame(record.ground, record.yaw, record.rootOffset)
		local written = record.written
		if
			(cframe.Position - written.Position).Magnitude > WRITE_EPSILON_STUDS
			or written.LookVector:Dot(cframe.LookVector) < math.cos(WRITE_EPSILON_YAW)
		then
			record.written = cframe
			table.insert(movedParts, record.root)
			table.insert(movedCFrames, cframe)
		end
	end

	if #movedParts > 0 then
		workspace:BulkMoveTo(movedParts, movedCFrames, Enum.BulkMoveMode.FireCFrameChanged)
		table.clear(movedParts)
		table.clear(movedCFrames)
	end

	self:_pumpPathQueue()
end

--[ Lifecycle per mob ]--

function MobSimService._allocateId(self: typeof(MobSimService)): number?
	for _ = 1, MAX_SIM_ID do
		local id = self._nextId
		self._nextId = if id >= MAX_SIM_ID then 1 else id + 1
		if not self._records[id] then
			return id
		end
	end
	return nil
end

function MobSimService._register(self: typeof(MobSimService), record: Record)
	self._records[record.id] = record
	self._byModel[record.model] = record
	self._count += 1
	if not self._heartbeat then
		self._heartbeat = RunService.Heartbeat:Connect(function()
			self:_step()
		end)
	end
end

function MobSimService._unregister(self: typeof(MobSimService), record: Record)
	if self._records[record.id] ~= record then
		return
	end
	self._records[record.id] = nil
	self._byModel[record.model] = nil
	self._count -= 1
	for _, connection in record.connections do
		connection:Disconnect()
	end
	table.clear(record.connections)
	if record.path then
		record.path:Destroy()
		record.path = nil
	end
	if self._count == 0 and self._heartbeat then
		self._heartbeat:Disconnect()
		self._heartbeat = nil
		table.clear(self._pathQueue)
	end
end

function MobSimService._die(self: typeof(MobSimService), record: Record)
	if not record.alive then
		return
	end
	record.alive = false
	record.state = STATE_DEAD
	record.attackGeneration += 1
	local model = record.model
	model:SetAttribute("AttackInterrupted", true)
	self:_setAttacking(record, false)
	self:_unregister(record)
	MobSpawnService:DecrementMobCount(model)

	local deathContext: MobDeath.Context = {
		model = model,
		rootPart = record.root,
		enemyType = record.data.enemyType,
		gems = record.data.gems,
		assists = record.assists,
		isEncounter = false,
	}
	MobDeath.GrantKill(deathContext)
	local killer = MobDeath.ResolveKiller(model)
	local direction: Vector3? = nil
	if killer then
		local killerRoot = getRoot.fromPlayer(killer)
		if killerRoot then
			local away = flat(record.root.Position - killerRoot.Position)
			direction = if away.Magnitude > 0.05 then away.Unit else nil
		end
	end
	-- Every takedown (the killer and each recent assister), even when the
	-- killer has left.
	MobDeath.RunTakedownRewards(deathContext, killer)

	MobNetwork.MobAction.FireAll({
		Id = record.id,
		Kind = "Death",
		AttackIndex = 0,
		Direction = direction,
	})

	-- The corpse leaves the live folder (forEachEnemyInRadius, the spawn
	-- caps and the highlight registry all key off it) and stops taking hits.
	for _, name in { "RaycastHitbox", "MobHitbox", HURTBOX_NAME } do
		local part = model:FindFirstChild(name)
		if part then
			part:Destroy()
		end
	end
	model.Parent = workspace.IgnoreInstances.DeadMobs

	GameClock.Delay(DESPAWN_SECONDS, function()
		if not model.Parent then
			return
		end
		-- Its own fade length where MobData names one (despawnFadeSeconds:
		-- every sim mob today, which also sink as they go).
		local fadeSeconds: number = (record.data :: any).despawnFadeSeconds or MobFadeData.DespawnFadeSeconds
		CombatNetwork.MobFade.FireAll({
			Mob = model,
			Phase = "Out",
			Duration = fadeSeconds,
		})
		GameClock.Wait(fadeSeconds)
		model:Destroy()
	end)
end

--[ Public ]--

-- True when MobData asks for this mob to be client-simulated.
function MobSimService.UsesSim(_self: typeof(MobSimService), mobName: string): boolean
	local data = MobData[mobName]
	return data ~= nil and data.useMobSim == true
end

-- Spawns a sim mob from `template` near `position` (a spawn point; snapped
-- down to the floor) and parents its proxy under the live Mobs folder.
-- Returns the proxy, or nil (no MobData row, a broken template, the id
-- space full).
function MobSimService.Spawn(
	self: typeof(MobSimService),
	template: Model,
	mobName: string,
	position: Vector3,
	roomId: number?
): Model?
	local data = MobData[mobName]
	if not data then
		warn("[MobSimService] No MobData for " .. mobName)
		return nil
	end
	local info = self:_resolveTemplate(template)
	if not info then
		return nil
	end
	local id = self:_allocateId()
	if not id then
		warn("[MobSimService] Out of mob ids")
		return nil
	end

	-- The floor under the spawn point (a short probe that ignores players,
	-- spell parts and invisible volumes), never something far below it.
	refreshAlivePlayers(GameClock.Now())
	local ground = floorBelow(position, SPAWN_FLOOR_SEARCH_STUDS) or position
	-- Not inside a pillar, not on top of another mob (no physics will part
	-- them later). Falls back to the spawn point when nothing nearby is clear.
	ground = findClearGround(info.rootOffset, info.bodyRadius, ground, function(candidate: Vector3): boolean
		for _, other in self._records do
			local spacing = (info.bodyRadius + other.bodyRadius) * SPAWN_MOB_SPACING
			if flat(other.ground - candidate).Magnitude < spacing then
				return true
			end
		end
		return false
	end) or ground
	local yaw = math.random() * math.pi * 2
	local rootCFrame = mobPath.rootCFrame(ground, yaw, info.rootOffset)
	local proxy, root, humanoid = buildProxy(template, info, rootCFrame)

	proxy:SetAttribute(Attributes.MobSimId, id)
	proxy:SetAttribute(Attributes.MobTemplate, info.templatePath)
	proxy:SetAttribute(Attributes.MobRootOffset, info.rootOffset)
	if roomId then
		proxy:SetAttribute("RoomId", roomId)
	end
	-- MobBase._resetAttributes, so every reader sees the same defaults.
	proxy:SetAttribute(Attributes.MobIsAttacking, false)
	proxy:SetAttribute(Attributes.SuperArmor, false)
	proxy:SetAttribute(Attributes.SlainBy, "")
	proxy:SetAttribute(Attributes.Jailed, false)
	proxy:SetAttribute(Attributes.Slowed, false)
	proxy:SetAttribute(Attributes.CCDebounce, false)
	proxy:SetAttribute(Attributes.EnemyType, data.enemyType)
	-- The health ladder archetype (EnemyScalingService, 2026-11-02).
	proxy:SetAttribute("HealthArchetype", (data :: any).healthArchetype or "grunt")

	-- CORRUPTION (Shared/Data/CorruptionData): the run's difficulty tier
	-- rolls it once, here. Stamped before parenting so every reader -- the
	-- damage scaling in MobService, the rewards in MobDeath, the clients'
	-- CorruptVFX -- sees it from the first frame.
	local corrupted = MobSpawnService:RollCorruption()
	if corrupted then
		proxy:SetAttribute(Attributes.Corrupted, true)
	end

	local health = data.health
	local baseHealth: number = if type(health) == "function" then health() else health
	if corrupted then
		baseHealth *= CorruptionData.HealthMultiplier
	end
	EnemyScalingService:ApplyToMob(proxy, humanoid, baseHealth)

	local now = GameClock.Now()
	local attackPool = {}
	local randomAttackIndices = {}
	local closeAttackIndices = {}
	for index, attack in data.genericAttacks or {} do
		table.insert(attackPool, attack)
		table.insert(if attack.closeRange then closeAttackIndices else randomAttackIndices, index)
	end
	if #attackPool == 0 then
		warn("[MobSimService] " .. mobName .. " has no generic attacks; it will only roam")
	end

	local record: Record = {
		id = id,
		model = proxy,
		root = root,
		humanoid = humanoid,
		data = data,
		rootOffset = info.rootOffset,
		bodyRadius = info.bodyRadius,
		attackPool = attackPool,
		randomAttackIndices = randomAttackIndices,
		closeAttackIndices = closeAttackIndices,
		detectionRange = data.detectionRange or DEFAULT_DETECTION_RANGE,
		walkSpeed = data.walkSpeed,
		approachAngle = (math.random() * 2 - 1) * APPROACH_ANGLE_MAX,

		state = STATE_ROAMING,
		alive = true,
		stateEndTime = now + START_GRACE_SECONDS,
		nextThink = now + math.random() * THINK_INTERVAL_NEAR,
		attackGeneration = 0,
		chosenAttack = nil,
		chosenAttackIndex = 0,

		move = mobPath.new(now, 0, ground, {}, yaw),
		moveKind = "stop",
		baseSpeed = data.walkSpeed,
		ground = ground,
		yaw = yaw,
		written = rootCFrame,
		chaseGoal = nil,
		chaseTargetAt = nil,
		strafeNear = 0,
		strafeFar = 0,
		strafeSign = 1,
		strafePauseUntil = 0,
		faceUserId = nil,
		turnTarget = nil,
		turnPool = nil,
		turnTakenAt = 0,
		turnBlockedUntil = 0,
		waitingTurn = false,
		flankPending = false,
		flankUntil = 0,
		stepApartCheckAt = now + START_GRACE_SECONDS,
		walkCheckAt = 0,
		unstickCheckAt = 0,
		pushPending = Vector3.zero,
		staggerPending = 0,
		staggerUntil = 0,

		target = nil,
		targetRoot = nil,
		nearestPlayerDistance = math.huge,

		path = nil,
		pathPending = false,
		lastPathAt = 0,
		pathFailures = 0,
		pathGoal = nil,

		assists = {},
		connections = {},
	}

	for _, connection in MobDeath.TrackAssists(proxy, humanoid, record.assists) do
		table.insert(record.connections, connection)
	end
	table.insert(
		record.connections,
		humanoid.HealthChanged:Connect(function(newHealth: number)
			if newHealth <= 0 then
				self:_die(record)
			end
		end)
	)
	-- Destroyed from outside (a floor teardown clears the Mobs folder):
	-- drop the record without a death.
	table.insert(
		record.connections,
		proxy.AncestryChanged:Connect(function()
			if record.alive and not proxy:IsDescendantOf(workspace) then
				record.alive = false
				self:_unregister(record)
			end
		end)
	)

	self:_register(record)
	proxy.Parent = workspace.IgnoreInstances.Mobs
	MobNetwork.MobMove.FireAll({
		Id = id,
		StartTime = now,
		Speed = 0,
		Start = ground,
		Points = {},
		Yaw = yaw,
	})
	-- Deferred so OnMobSpawn fires after the spawner has added the mob to
	-- its room list (MobSpawnService._spawnMobAt), the order MobBase's
	-- delayed fire always gave listeners.
	task.defer(function()
		if record.alive then
			MobSpawnService:IncrementMobCount(proxy)
		end
	end)
	return proxy
end

-- Queues a knockback of `distance` studs on a sim mob, flat and away from
-- `origin`; resolved on the next frame (_resolveKnockback), summed with
-- any other push that frame. `fallbackOrigin` (the attacker) is used
-- when `origin` sits on top of the mob, or would push it TOWARD the
-- fallback (a box spell centred past its near edge). Not a sim mob,
-- dead, jailed, or in an attack that lunges: no push. Minibosses and
-- bosses are kept out by DamageService.
function MobSimService.ApplyKnockback(
	self: typeof(MobSimService),
	model: Model,
	origin: Vector3,
	distance: number,
	fallbackOrigin: Vector3?
)
	local record = self._byModel[model]
	if not record or not record.alive or distance < KNOCKBACK_MIN_STUDS then
		return
	end
	-- SUPER ARMOR STOPS EVERY PUSH (2026-12-02, the user's rule: a mob with
	-- super armor is not knocked back or crowd-controlled in any way). A mob
	-- carries it for the whole of an attack, wind-up to recovery
	-- (_setAttacking). Jail, Hold, Stun and Carry already refused a mob
	-- mid-attack; a push only meant "no flinch" until now, and slid a mob
	-- off its own telegraph. Encounter enemies are kept out by DamageService.
	if model:GetAttribute(Attributes.Jailed) or model:GetAttribute(Attributes.SuperArmor) == true then
		return
	end
	-- A lunge's own PivotTo lands mid hit-frame and would undo the push.
	-- (Nor a charge or a pounce: the push would stop it dead.)
	if
		record.state == STATE_ATTACKING
		and record.chosenAttack
		and (
			(record.chosenAttack.lungeDistance or 0) > 0
			or record.chosenAttack.chargeDistance ~= nil
			or record.chosenAttack.pounceRadius ~= nil
			-- ROOTED (MobData): planted for the whole attack. Its hitbox was
			-- placed where it stood as the wind-up began, so a push would
			-- slide it off its own telegraph.
			or record.chosenAttack.rooted == true
		)
	then
		return
	end

	local at = record.root.Position
	local direction = flat(at - origin)
	local fallback = if fallbackOrigin then flat(at - fallbackOrigin) else nil
	if fallback and fallback.Magnitude > 0.05 and (direction.Magnitude < 0.05 or direction:Dot(fallback) < 0) then
		direction = fallback
	end
	if direction.Magnitude < 0.05 then
		return
	end

	record.pushPending += direction.Unit * distance
	record.staggerPending =
		math.min(math.max(record.staggerPending, distance * KNOCKBACK_STAGGER_PER_STUD), KNOCKBACK_STAGGER_MAX)
end

-- Stuns a live sim mob for `seconds` (2026-11-07; Hurricane Leaf Kick's, removed 2026-11-08):
-- it holds where it is, making no decisions until the stun ends
-- (staggerUntil, as a knockback does). A mob mid-attack is left to finish
-- it (2026-11-08: magic never cancels a mob's attack; see Hold). Callers
-- keep encounter enemies out. Returns whether the stun took.
function MobSimService.Stun(self: typeof(MobSimService), model: Model, seconds: number): boolean
	-- A Hold: its stand-still leg starts now, so a Carry landing during the
	-- stun (Water Dragon, Rasenshuriken) still plays on every client.
	return self:Hold(model, seconds)
end

-- Holds a live sim mob in place for `seconds` (2026-11-07, Rasenshuriken):
-- an attack in progress is cancelled (as Stun does) and it makes no
-- decisions until the hold ends, but unlike Stun its stand-still leg
-- starts NOW. Stun's leg starts at its END, and clients drop any leg that
-- starts before the one they hold, so a Carry issued during a Stun never
-- showed: the mob stood, then snapped. Carries layer on top of a Hold.
function MobSimService.Hold(self: typeof(MobSimService), model: Model, seconds: number): boolean
	local record = self._byModel[model]
	if not record or not record.alive or seconds <= 0 then
		return false
	end
	local now = GameClock.Now()
	-- Magic never cancels a mob's attack (2026-11-08): a mob mid-attack is
	-- left to finish it, and the caller may try again later.
	if record.state == STATE_ATTACKING then
		return false
	end
	record.ground = (mobPath.sample(record.move, now))
	record.staggerUntil = math.max(record.staggerUntil, now + seconds)
	record.stateEndTime = math.max(record.stateEndTime, now + seconds)
	self:_stop(record, now)
	return true
end

-- Server time a carry ends, on the proxy (Carry; MobRenderController).
local CARRIED_UNTIL_ATTRIBUTE = "CarriedUntil"

-- Carries a live sim mob `distance` studs along `direction` at `speed`
-- studs/s (2026-11-07, Water Dragon): a timed leg every client plays back
-- smoothly, where a knockback lands the mob at its end spot at once. The
-- mob makes no decisions until it has arrived. A mob mid-attack is NOT
-- carried (2026-11-08: magic never cancels a mob's attack): it returns
-- false and the caller decides (Wind Bomb falls back to its knockback).
-- The walk checks clip the carry short of a wall or a drop. Returns
-- whether it moved.
function MobSimService.Carry(
	self: typeof(MobSimService),
	model: Model,
	direction: Vector3,
	distance: number,
	speed: number
): boolean
	local record = self._byModel[model]
	if not record or not record.alive or distance <= 0 or speed <= 0 then
		return false
	end
	if model:GetAttribute(Attributes.Jailed) then
		return false
	end
	local heading = flat(direction)
	if heading.Magnitude < 0.05 then
		return false
	end
	heading = heading.Unit
	local now = GameClock.Now()

	if record.state == STATE_ATTACKING then
		return false
	end
	record.ground = (mobPath.sample(record.move, now))

	-- The farthest share of the carry the walk checks allow.
	local from = record.ground
	local lift = Vector3.new(0, record.rootOffset, 0)
	local landing: Vector3? = nil
	for _, scale in { 1, 0.75, 0.5, 0.25 } do
		local floor = floorBelow(
			from + heading * distance * scale + lift + Vector3.new(0, WALK_STEP_STUDS, 0),
			record.rootOffset + WALK_STEP_STUDS * 2
		)
		if floor and canWalkStraight(record, from, floor) then
			landing = floor
			break
		end
	end
	if not landing then
		return false
	end

	local seconds = flat(landing - from).Magnitude / speed
	record.staggerUntil = math.max(record.staggerUntil, now + seconds)
	record.stateEndTime = math.max(record.stateEndTime, now + seconds)
	-- Clients draw a carried mob sliding as it stands, facing where it
	-- faced, not running toward where it is taken (MobRenderController).
	model:SetAttribute(CARRIED_UNTIL_ATTRIBUTE, now + seconds)
	self:_issueMove(record, now, { landing }, "carry", speed)
	return true
end

-- True when `model` is a live sim mob's proxy.
function MobSimService.IsSimMob(self: typeof(MobSimService), model: Model): boolean
	return self._byModel[model] ~= nil
end

-- Live sim mob count.
function MobSimService.GetCount(self: typeof(MobSimService)): number
	return self._count
end

return MobSimService
