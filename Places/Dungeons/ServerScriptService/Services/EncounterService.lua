--!strict
--[[
     Module: EncounterService.lua
     Description: Owns the full lifecycle of a "boss-tier" encounter — the
                  pre-fight lobby, the cinematic intro (fade / walk / camera),
                  the mob spawn + wave spawner, and the defeat hook. Handles
                  both minibosses (mid-dungeon) and the final boss (end of
                  dungeon) with one parameterized flow.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Exports & Types & Defaults ]--

local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local DungeonService = require(ServerScriptService.Services.DungeonService)
local MobSpawnService = require(ServerScriptService.Services.MobSpawnService)
local IsometricCameraService = require(ServerScriptService.Submodules.Core.Source.Services.IsometricCameraService)
local EncounterChestService = require(ServerScriptService.Services.EncounterChestService)
local InvulnerabilityService = require(ServerScriptService.Services.InvulnerabilityService)
local ArcaneService = require(ServerScriptService.Services.ArcaneService)
local DungeonNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Dungeon)
local RemoteProperty = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Network.RemoteProperty)
local EnemyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.EnemyTypes)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local dungeonContent = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.dungeonContent)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

type Room = DungeonService.Room

-- "NextDungeon" is the run-loop VOTE: same pad / timers / HUD as an
-- encounter lobby, but expiry advances the run instead of starting a fight.
export type EncounterKind = "Miniboss" | "Boss" | "NextDungeon"
local NEXT_DUNGEON_KIND: "NextDungeon" = "NextDungeon"

-- The two replicated properties' payloads (Network/Dungeon: EncounterData
-- and EncounterLobbyData). nil = no encounter / no lobby.
export type EncounterData = {
	kind: string,
	name: string,
	level: number,
	currentHP: number,
	maxHP: number,
}
export type EncounterLobbyData = {
	kind: string,
	label: string,
	remainingSeconds: number,
	totalSeconds: number,
	playersOnPad: number,
	totalPlayers: number,
	accelerated: boolean,
	padPosition: Vector3,
	readyLabel: string?,
}

-- PlayPhaseCutscene's options.
export type PhaseCutsceneOptions = { duration: number?, onCutsceneBeat: (() -> ())? }

local EncounterService = {
	-- The kill cutscene's camera has started back to the player.
	_outroLeaving = false,
	Name = "EncounterService",
	Dependencies = {
		DungeonService,
		MobSpawnService,
		IsometricCameraService,
		EncounterChestService,
		InvulnerabilityService,
		ArcaneService,
	} :: { any },
}

-- Active encounter HUD data, nil when no encounter is active (was a replicated
-- property): { kind, name, level, currentHP, maxHP }
EncounterService._dataProperty = RemoteProperty.Server({
	changed = DungeonNetwork.EncounterDataChanged,
	get = DungeonNetwork.GetEncounterData,
}, nil :: EncounterData?)

-- Pre-fight lobby state, nil when no lobby is active (was a replicated
-- property). CoffinEventService publishes its tally through it too.
EncounterService._lobbyProperty = RemoteProperty.Server({
	changed = DungeonNetwork.EncounterLobbyDataChanged,
	get = DungeonNetwork.GetEncounterLobbyData,
}, nil :: EncounterLobbyData?)

--[ Constants ]--

local ROOM_TYPES = {
	Miniboss = "Miniboss",
	Boss = "Boss",
}

-- Teleport offset: how many studs forward of the gate (along LookVector) the
-- party lands at when the cinematic fades to black.
local ENCOUNTER_TELEPORT_FORWARD_OFFSET = 6

-- The level on the encounter bar: the top of the run's Item Level range for
-- this dungeon and difficulty. 1 outside a run.
local function encounterLevel(): number
	local dungeon = DungeonService and DungeonService:GetActiveDungeon()
	if not dungeon then
		return 1
	end
	local config = DungeonData[dungeon.id]
	local tier = config and config.difficulties[dungeon.difficulty]
	if not tier then
		return 1
	end
	local base = DifficultyData.Tiers[dungeon.difficulty]
	local growth = if base then DungeonService:GetDifficultyScale().levelRange.max - base.levelRange.max else 0
	return tier.levelRange.max + growth
end

-- Cinematic intro timings. The server orchestrates the whole sequence; clients
-- run their local fade / walk / control-lock logic in response to the
-- EncounterIntroFade / EncounterIntroWalk / EncounterIntroEnd signals.
local ENCOUNTER_INTRO_FADE_DURATION = 1
local ENCOUNTER_INTRO_WALK_UP_STUDS = 20
-- Party spread on arrival: the same fan the dungeon landing uses
-- (LandingService's LANDING_SPREAD_STUDS), so a party walks into the
-- arena as a LINE instead of arriving in one overlapping pile and
-- shoving each other apart on the first physics step.
local ENCOUNTER_INTRO_SPREAD_STUDS = 5
local ENCOUNTER_INTRO_POST_TELEPORT_WAIT = 1 -- buffer for HRP replication + constraint catch-up
local ENCOUNTER_INTRO_WALK_UP_DURATION = 1.5
-- Per-player random delay before the walk-up starts, so the line does not
-- step off in lockstep (the same idea as the landing's drop stagger). The
-- phase timer waits the maximum on top of the walk so the last starter
-- still arrives before the camera pans.
local ENCOUNTER_INTRO_WALK_STAGGER_MIN_SECONDS = 0.1
local ENCOUNTER_INTRO_WALK_STAGGER_MAX_SECONDS = 0.5
local ENCOUNTER_INTRO_CAMERA_TWEEN_DURATION = 2 -- matches { duration = 2 } in IsometricCameraController
local ENCOUNTER_INTRO_BOSS_HOLD_DURATION = 3 -- seconds the camera holds on the mob
-- The hold runs this long past the end of a boss's intro animation:
-- negative, the camera heads back before it ends (2026-12-22, the user's
-- call, the cutscene ran long; 0.2 before): the Executioner has his
-- cleaver over his shoulder by then (OverShoulder 5.00 of 6.04 s).
local ENCOUNTER_INTRO_TAIL_SECONDS = -1
-- A boss's intro animation starts this long into the camera's pan
-- (2026-12-22: 1 s at first; the Executioner's laugh came in late).
local ENCOUNTER_INTRO_CUE_DELAY = 0.6

-- Cinematic outro (mob defeated) timings. Same camera-tween duration as the
-- intro so the pan feels consistent. HOLD is the dramatic beat the camera
-- lingers on the corpse — the boss/miniboss death animation plays during this
-- window (wired separately). Tune all three here.
local ENCOUNTER_OUTRO_CAMERA_TWEEN_DURATION = 2 -- pan-to-mob and pan-back; matches IsometricCameraController slack
-- 1.5 since 2026-12-25 (3 before, the user's call: the death cutscenes ran
-- long). With the pan in, that is 3.5 s on him: past the Executioner's
-- kneel (2.12 s into his death clip).
local ENCOUNTER_OUTRO_HOLD_DURATION = 1.5 -- seconds the camera holds on the defeated mob
-- THE DEATH CUTSCENE IS BACK ON (2026-12-24, the user's call, hours after
-- asking for it off): true pans to the dying mob and back with the
-- players held. false: no bars, no lock, no pan; the rewards drop after
-- ENCOUNTER_OUTRO_BEAT_SECONDS instead (EncounterIntroController's
-- EncounterOutroStart lock must come off with it). His body waits for
-- the cutscene to end before it dissolves (Miniboss._onDeathAnimation).
local ENCOUNTER_OUTRO_CUTSCENE = true
-- With no cutscene: from the kill to the outro's end (the chest falls
-- CHEST_DROP_DELAY_SECONDS later), about as his body starts to dissolve
-- (Miniboss DEATH_DISSOLVE_DELAY 4.4). Players cannot be hurt through it,
-- so a strip or a pool he left behind does not kill anyone after the win.
local ENCOUNTER_OUTRO_BEAT_SECONDS = 3

-- Boss phase-change cinematic. CUTSCENE_DURATION is the hold-on-boss beat —
-- the configurable "length of each cutscene" the boss applies its phase change
-- under. A per-phase `cutsceneDuration` in MobData overrides it. The camera
-- pan in/out reuses the intro/outro tween duration.
local ENCOUNTER_PHASE_CUTSCENE_DURATION = 3
local ENCOUNTER_PHASE_CAMERA_TWEEN_DURATION = ENCOUNTER_OUTRO_CAMERA_TWEEN_DURATION

-- Pre-fight lobby tuning. Two parallel timers: normal always ticks; fast only
-- ticks while every alive player is on the pad and resets the moment anyone
-- steps off. Lobby expires when the smaller of the two hits 0.
-- The normal timer: 25 s before a Miniboss or Boss (2026-11-16; 60 before),
-- still 60 for the next-dungeon vote, which shares this lobby.
local ENCOUNTER_LOBBY_TIMER_DURATION = 25
local NEXT_DUNGEON_VOTE_TIMER_DURATION = 60
local ENCOUNTER_LOBBY_FAST_DURATION = 3
local ENCOUNTER_LOBBY_PAD_DISTANCE = 15 -- studs back from the gate, on the player-approach side
local ENCOUNTER_LOBBY_PAD_RADIUS = 5
local ENCOUNTER_LOBBY_PAD_HEIGHT = 0.4
-- WASHED OUT since 2026-12-27 (the user's call: the purple was too
-- strong and drowned its ring): a pale lilac disc, mostly see-through
-- (144, 46, 224 at 0.35 before), under a ring a shade deeper.
-- A step back toward purple that evening (the user's call: now a little
-- too white; 205, 180, 245 at 0.82 under a 180, 140, 255 ring).
-- THE LOBBY'S BLUE since 2026-12-28 (the user's call: the boss queue and
-- the next-layer queue read as the same thing as the Lobby's queue pads;
-- purple until then, last 178, 128, 240 at 0.74 under a 160, 96, 250
-- ring). The ring is LobbyNpcAuraController's PAD_COLOR itself; the disc
-- is a paler, fainter blue under it, so the ring is what is seen.
local ENCOUNTER_LOBBY_PAD_COLOR = Color3.fromRGB(120, 190, 255)
local ENCOUNTER_LOBBY_PAD_TRANSPARENCY = 0.82
local ENCOUNTER_LOBBY_PAD_LIGHT = 0.6
local ENCOUNTER_LOBBY_RING_COLOR = Color3.fromRGB(70, 165, 255)
local ENCOUNTER_LOBBY_TICK_INTERVAL = 0.1
local CUTSCENE_CAMERA_DELAY = 0.75

-- Optional Model under ServerStorage.GameAssets with a PrimaryPart. When
-- present, _createLobbyPad clones it instead of building the cylinder fallback.
local ENCOUNTER_LOBBY_PAD_PREFAB_NAME = "MinibossLobbyPad"
-- THE PAD'S RING (2026-12-27, the user's call): the Lobby's queue-pad
-- ring (GameAssets.VFX.AuraRing_Pad, baked by LobbyNpcAuraController:
-- its rays, its floor glow and its two particles), scaled so its rim
-- sits exactly on the pad's edge and tinted the pad's purple. The Lobby
-- emits the particles by hand from one moving point; here the same two
-- emitters are copied to RING_SPRAY_POINTS points round the rim and left
-- to run, at the Lobby's rates for a rim this long.
local ENCOUNTER_LOBBY_RING_NAME = "AuraRing_Pad"
-- The glow decal's rim line, as a share of its half-width (the aura
-- controller's GLOW_RIM), and the tint's boost on it (GLOW_BOOST).
local ENCOUNTER_LOBBY_RING_RIM_SHARE = 0.94
-- 2.2 since 2026-12-27 (1.5, the Lobby's: the glow could barely be seen).
-- 1.8 with the blue (2.2 for the lilac): the dungeon is darker than the
-- Lobby (1.5 there), and blue carries further in it than lilac did.
local ENCOUNTER_LOBBY_RING_GLOW_BOOST = 1.8
local ENCOUNTER_LOBBY_RING_PALE_TINT = 0.85
-- How far over the pad's top the glow sits.
local ENCOUNTER_LOBBY_RING_LIFT = 0.05
-- Particles a second round a rim of RATE_RADIUS studs (the aura
-- controller's SPARKLE_RATE, SPARK_RATE and RING_RADIUS).
-- Three times the Lobby's since 2026-12-27 (4 and 7: the user saw no
-- sparkles at all on a rim this short), bigger and brighter too.
local ENCOUNTER_LOBBY_RING_RATES = { AuraSparkles = 12, AuraSparks = 21 }
-- 1.4 that evening (1.8: a little too large, the user's call).
local ENCOUNTER_LOBBY_RING_PARTICLE_SIZE = 1.4
local ENCOUNTER_LOBBY_RING_PARTICLE_LIGHT = 1
local ENCOUNTER_LOBBY_RING_RATE_RADIUS = 8.5

-- Lobby-pad marker (placeholder image; replace at the asset layer).
local LOBBY_MARKER_NAME = "EncounterLobbyMarker"
local LOBBY_MARKER_IMAGE = "rbxassetid://8239524757"
local LOBBY_MARKER_COLOR = Color3.fromRGB(255, 170, 0)
local LOBBY_MARKER_SIZE = 0.06
local LOBBY_MARKER_Y_OFFSET = 3

-- Color override for the DungeonDone particles fired on the encounter-approach
-- gate (miniboss / boss). Passed to DungeonService:EmitDungeonDoneEffect so
-- that specific gate's celebration plays in encounter purple instead of the
-- prefab-authored color.
local ENCOUNTER_GATE_PARTICLE_COLOR = Color3.fromRGB(170, 85, 255)

-- Beat between the outro cinematic ending and the reward chests falling.
local CHEST_DROP_DELAY_SECONDS = 1.5
-- The encounter-death slow motion (TimeScaleService, 2026-11-01): a quarter
-- speed, held 1.5 s for the Boss and 1 s for a Miniboss.
local ENCOUNTER_SLOW_SCALE = 0.25
local BOSS_SLOW_HOLD_SECONDS = 1.5
local MINIBOSS_SLOW_HOLD_SECONDS = 1.0
-- Hard ceiling on the encounter gate staying shut. The gate normally
-- opens when the last chest is opened; this only ever fires if that
-- path never runs at all, and must outlast the outro plus the chest
-- service's own batch timeout.
local ENCOUNTER_GATE_FAILSAFE_SECONDS = 150
-- The gate cycle's hold after an encounter, started the moment the reward
-- chests land: the door counts down from WAIT_SECONDS ("Waiting for
-- Players...") and opens EARLY once every living player has opened their
-- chest (isDone reads EncounterChestService), exactly like the relic
-- gate ends early once everyone picked. Unopened chests stay where they
-- are and remain openable. OPEN_DELAY lets the moment land before the
-- door moves. The old shape waited on the whole chest batch and THEN ran
-- a 5s ceiling that broke on its first poll -- the flash of a timer you
-- saw after the last chest.
local ENCOUNTER_GATE_OPEN_DELAY_SECONDS = 1
local ENCOUNTER_GATE_WAIT_SECONDS = 30

--[ Server-side signals (hookable by BossService, etc.) ]--

EncounterService.OnEncounterStarted = Signal.new() -- (kind: EncounterKind, room, mob: Model)
EncounterService.OnEncounterDefeated = Signal.new() -- (kind: EncounterKind, room)

-- Fires AFTER the outro cinematic fully completes (camera returned, controls
-- released). MobBase listens here to drop the HELD miniboss/boss coin + gear
-- rewards, so they land when control returns to the player instead of
-- mid-cinematic. The vending-machine drop is handled alongside this fire (see
-- _dropEncounterRewards).
EncounterService.OnEncounterOutroFinished = Signal.new() -- (kind, room, mob: Model)

-- Music + cutscene-driven systems listen to these to swap themes /
-- volumes on intro start vs. intro end. They fire at the bookends of
-- _startFight's cinematic — IntroStarted at Phase 1 (before the fade-
-- to-black) and IntroEnded at Phase 9 (when controls are released).
-- Separate from OnEncounterStarted (which fires AFTER the mob is
-- spawned in Phase 2 — too late for music to start its intro-volume
-- ramp).
EncounterService.OnEncounterIntroStarted = Signal.new() -- (kind: EncounterKind, room)
EncounterService.OnEncounterIntroEnded = Signal.new() -- (kind: EncounterKind, room)

--[ Properties ]--

-- Active encounter (the fight, not the lobby). Set once the cinematic
-- teleports players in + spawns the mob; cleared on defeat.
-- CUTSCENE WINDOW. Every encounter cinematic (intro, outro, boss phase
-- change) is bracketed by _beginCutscene / _endCutscene. While the depth is
-- > 0: every player character AND the encounter mob carry
-- Attributes.Invulnerable (DamageService refuses damage both ways -- direct
-- hits, status ticks, Ghost Dragon, everything), and RelicService skips its
-- periodic relic ticks (Fireworks / Ghost Dragon) so nothing fires into a
-- cinematic. Depth-counted so overlapping windows can't release early.
-- Bumped by CleanupAll, which the dungeon runs on every regeneration.
-- Anything scheduled against a floor captures this first and compares it
-- on the way back in, so a timer from the last floor cannot act on this
-- one. Room tables, segment ids and models are all reused across floors,
-- which makes a stale callback look perfectly valid without it.
EncounterService._floorGeneration = 0
EncounterService._cutsceneDepth = 0
-- How many of those are a kill's beat with no cinematic (IsCutsceneActive).
EncounterService._freeBeats = 0
EncounterService._cutsceneMob = nil :: Model?
-- The InvulnerabilityService windows the open cutscene holds: one per
-- player character (opened by every _beginCutscene, all closed by the last
-- _endCutscene) and the encounter mob's.
EncounterService._cutsceneWindows = {} :: { InvulnerabilityService.WindowHandle }
EncounterService._cutsceneMobWindow = nil :: InvulnerabilityService.WindowHandle?

EncounterService._activeEncounter = nil :: {
	kind: EncounterKind,
	room: Room,
	mob: Model,
	humanoid: Humanoid,
	hpConn: RBXScriptConnection?,
}?

-- Active lobby state. nil when no lobby is running.
EncounterService._activeLobby = nil :: {
	kind: EncounterKind,
	room: Room,
	gateCFrame: CFrame,
	padInstance: Instance,
	padReference: BasePart,
	marker: Model?,
	thread: thread?,
	startedAt: number,
	fastStartedAt: number?,
}?

--[ Helpers: mob lookup ]--

-- Pulls the mob asset name for a kind from the active dungeon's config.
-- Returns nil if no dungeon is active or the kind isn't configured.
function EncounterService._getMobNameForKind(_self: typeof(EncounterService), kind: EncounterKind): string?
	local dungeon = DungeonService and DungeonService:GetActiveDungeon()
	if not dungeon then
		return nil
	end
	-- The FLOOR's row (DungeonData floors[n], merged over floor 1).
	local content = dungeonContent.FloorContent(dungeon.id, DungeonService:GetFloor())
	if not content then
		return nil
	end
	if kind == ROOM_TYPES.Miniboss then
		return content.miniboss
	elseif kind == ROOM_TYPES.Boss then
		return content.boss
	end
	return nil
end

--[ Helpers: lobby pad ]--

-- Looks up the optional lobby-pad prefab under ServerStorage.GameAssets.
function EncounterService._findLobbyPadPrefab(_self: typeof(EncounterService)): Model?
	local gameAssets = ServerStorage:FindFirstChild("GameAssets")
	if not gameAssets then
		return nil
	end
	local prefab = gameAssets:FindFirstChild(ENCOUNTER_LOBBY_PAD_PREFAB_NAME)
	if not prefab or not prefab:IsA("Model") then
		return nil
	end
	if not prefab.PrimaryPart then
		warn(
			("[EncounterService] %s prefab found but has no PrimaryPart; falling back to programmatic pad."):format(
				ENCOUNTER_LOBBY_PAD_PREFAB_NAME
			)
		)
		return nil
	end
	return prefab
end

-- Builds the Battle Ready pad inside the just-cleared room. Returns
-- (padInstance, padReference) — first is destroyable root, second is the
-- BasePart whose Position drives the occupancy check.
-- Raycasts straight down from `xzPosition` to find the dungeon floor's Y.
-- The gate's Y sits mid-wall, so we drop the pad onto the actual ground rather
-- than leaving it floating in air. Returns nil if no DungeonRooms surface is
-- found within RAYCAST_DEPTH studs (caller falls back to the original Y).
function EncounterService._findLobbyPadFloorY(_self: typeof(EncounterService), xzPosition: Vector3): number?
	local dungeonRooms = workspace.IgnoreInstances:FindFirstChild("Map")
	dungeonRooms = dungeonRooms and dungeonRooms:FindFirstChild("DungeonRooms")
	if not dungeonRooms then
		return nil
	end

	local raycastParams = RaycastParams.new()
	raycastParams.FilterType = Enum.RaycastFilterType.Include
	raycastParams.FilterDescendantsInstances = { dungeonRooms }

	-- Start a few studs above the gate's Y so a gate sitting in the floor's
	-- bounding box doesn't fail to register a hit.
	local origin = xzPosition + Vector3.new(0, 10, 0)
	local result = workspace:Raycast(origin, Vector3.new(0, -100, 0), raycastParams)
	return result and result.Position.Y or nil
end

-- The pad's ring (see ENCOUNTER_LOBBY_RING_NAME): under `pad`, so it goes
-- with it. `top` is the middle of the pad's top face.
function EncounterService._dressLobbyPad(_self: typeof(EncounterService), pad: Instance, top: Vector3)
	local assets = ReplicatedStorage:FindFirstChild("GameAssets")
	local vfx = assets and assets:FindFirstChild("VFX")
	local template = vfx and vfx:FindFirstChild(ENCOUNTER_LOBBY_RING_NAME)
	if not template or not template:IsA("Model") then
		return
	end
	local ring = template:Clone()
	local glow = ring:FindFirstChild("Glow")
	if not glow or not glow:IsA("BasePart") then
		ring:Destroy()
		return
	end
	local tint = ENCOUNTER_LOBBY_RING_COLOR
	local radius = ENCOUNTER_LOBBY_PAD_RADIUS
	ring:ScaleTo(ring:GetScale() * radius / (glow.Size.X / 2 * ENCOUNTER_LOBBY_RING_RIM_SHARE))
	local particleColor = ColorSequence.new(Color3.new(1, 1, 1):Lerp(tint, ENCOUNTER_LOBBY_RING_PALE_TINT), tint)
	for _, descendant in ring:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.Anchored = true
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
		elseif descendant:IsA("Beam") then
			descendant.Color = ColorSequence.new(tint)
		elseif descendant:IsA("Decal") then
			local boost = ENCOUNTER_LOBBY_RING_GLOW_BOOST
			descendant.Color3 = Color3.new(tint.R * boost, tint.G * boost, tint.B * boost)
		elseif descendant:IsA("ParticleEmitter") then
			descendant.Color = particleColor
			descendant.LightEmission = ENCOUNTER_LOBBY_RING_PARTICLE_LIGHT
			-- Back up to the size they are round a Lobby pad (the ring's
			-- scale shrank them with it), and a little over.
			local sizes = {}
			for _, keypoint in descendant.Size.Keypoints do
				table.insert(
					sizes,
					NumberSequenceKeypoint.new(
						keypoint.Time,
						keypoint.Value * ENCOUNTER_LOBBY_RING_PARTICLE_SIZE,
						keypoint.Envelope * ENCOUNTER_LOBBY_RING_PARTICLE_SIZE
					)
				)
			end
			descendant.Size = NumberSequence.new(sizes)
			-- EMITTED BY EACH CLIENT, one at a time at a random point of
			-- the rim and at random intervals, as the Lobby's rings are
			-- (2026-12-27: twelve fixed points on a steady Rate read as a
			-- row of evenly spaced jets). The emitter stays off; its
			-- EmitRate is how many a second the whole rim gets.
			descendant.Enabled = false
			descendant.Rate = 0
			local total = ENCOUNTER_LOBBY_RING_RATES[descendant.Name]
			if total then
				descendant:SetAttribute("EmitRate", total * (radius / ENCOUNTER_LOBBY_RING_RATE_RADIUS))
			end
		end
	end
	ring:SetAttribute("RimRadius", radius)
	ring:AddTag(TagList.EncounterPadRing)
	-- Its glow just over the pad's top.
	ring:PivotTo(CFrame.new(top))
	local lift = top.Y + ENCOUNTER_LOBBY_RING_LIFT - (glow.Position.Y + glow.Size.Y / 2)
	ring:PivotTo(CFrame.new(top + Vector3.new(0, lift, 0)))
	ring.ModelStreamingMode = Enum.ModelStreamingMode.Atomic
	ring.Parent = pad
end

function EncounterService._createLobbyPad(self: typeof(EncounterService), gateCFrame: CFrame): (Instance, BasePart)
	-- Gate convention in the project's prefabs: LookVector points *out* of the
	-- arena (toward the player-approach side). The pad goes in the just-cleared
	-- room so players can step on it without crossing the gate — so +LookVector
	-- from the gate is exactly where we want it.
	local rawPosition = gateCFrame.Position + (gateCFrame.LookVector * ENCOUNTER_LOBBY_PAD_DISTANCE)

	-- Snap Y to the actual dungeon floor. The gate's CFrame sits mid-wall, so
	-- without this the pad floats in mid-air. Fall back to the raw gate Y if
	-- the raycast misses (room geometry edge cases).
	local floorY = self:_findLobbyPadFloorY(rawPosition) or rawPosition.Y

	local prefab = self:_findLobbyPadPrefab()
	if prefab then
		local clone = prefab:Clone()

		-- Pivot the clone to a placeholder X/Z first so we can read its world
		-- bounding box at the intended placement, then re-pivot so the
		-- bounding-box BOTTOM sits flush on the floor regardless of how the
		-- prefab's pivot was authored (base, center, etc.).
		clone:PivotTo(CFrame.new(rawPosition.X, floorY, rawPosition.Z))
		local bbCFrame, bbSize = clone:GetBoundingBox()
		local bbBottomY = bbCFrame.Position.Y - (bbSize.Y / 2)
		local liftY = floorY - bbBottomY
		clone:PivotTo(CFrame.new(rawPosition.X, floorY + liftY, rawPosition.Z))

		clone.Parent = workspace.IgnoreInstances.Map.DungeonRooms
		local padBoxCFrame, padBoxSize = clone:GetBoundingBox()
		self:_dressLobbyPad(
			clone,
			Vector3.new(rawPosition.X, padBoxCFrame.Position.Y + padBoxSize.Y / 2, rawPosition.Z)
		)
		return clone, clone.PrimaryPart :: BasePart
	end

	-- Programmatic fallback: flat neon cylinder. Center sits at floorY plus
	-- half the cylinder's thickness so the cylinder face is flush with the floor.
	local pad = Instance.new("Part")
	pad.Name = "EncounterBattleReadyPad"
	pad.Shape = Enum.PartType.Cylinder
	pad.Size = Vector3.new(ENCOUNTER_LOBBY_PAD_HEIGHT, ENCOUNTER_LOBBY_PAD_RADIUS * 2, ENCOUNTER_LOBBY_PAD_RADIUS * 2)
	pad.CFrame = CFrame.new(rawPosition.X, floorY + (ENCOUNTER_LOBBY_PAD_HEIGHT / 2), rawPosition.Z)
		* CFrame.Angles(0, 0, math.rad(90))
	pad.Material = Enum.Material.Neon
	pad.Color = ENCOUNTER_LOBBY_PAD_COLOR
	pad.Transparency = ENCOUNTER_LOBBY_PAD_TRANSPARENCY
	pad.Anchored = true
	pad.CanCollide = false
	pad.CanQuery = false
	pad.CanTouch = false

	local light = Instance.new("PointLight")
	light.Color = ENCOUNTER_LOBBY_PAD_COLOR
	light.Brightness = ENCOUNTER_LOBBY_PAD_LIGHT
	light.Range = ENCOUNTER_LOBBY_PAD_RADIUS * 2
	light.Parent = pad

	pad.Parent = workspace.IgnoreInstances.Map.DungeonRooms
	self:_dressLobbyPad(pad, Vector3.new(rawPosition.X, floorY + ENCOUNTER_LOBBY_PAD_HEIGHT, rawPosition.Z))
	return pad, pad
end

-- Counts alive players whose HRP sits within the pad's horizontal radius.
function EncounterService._countPlayersOnLobbyPad(
	_self: typeof(EncounterService),
	padReference: BasePart
): (number, number, { Player })
	local padPos = padReference.Position
	local onPad = 0
	local totalAlive = 0
	local onPadPlayers: { Player } = {}
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if not character or not humanoid or humanoid.Health <= 0 then
			continue
		end
		-- Run loop: a player who EXTRACTED (took the exit portal, even with
		-- their summary still open) is out of the count, so the crossroads
		-- can complete without them.
		if DungeonService and DungeonService:IsPlayerExtracted(player) then
			continue
		end
		totalAlive += 1
		-- A Descend choice over the remote counts as standing on it.
		if DungeonService and DungeonService:IsDescending(player) then
			onPad += 1
			table.insert(onPadPlayers, player)
			continue
		end
		local hrp = character:FindFirstChild("HumanoidRootPart")
		if hrp then
			local delta = hrp.Position - padPos
			local horizontal = Vector3.new(delta.X, 0, delta.Z).Magnitude
			if horizontal <= ENCOUNTER_LOBBY_PAD_RADIUS then
				onPad += 1
				table.insert(onPadPlayers, player)
			end
		end
	end
	return onPad, totalAlive, onPadPlayers
end

-- Builds the LocationMarker model above the pad.
function EncounterService._createLobbyMarker(_self: typeof(EncounterService), padReference: BasePart): Model?
	local mapMarkers = workspace.IgnoreInstances:FindFirstChild("MapMarkers")
	if not mapMarkers then
		warn("[EncounterService] workspace.IgnoreInstances.MapMarkers missing — lobby marker skipped.")
		return nil
	end

	local model = Instance.new("Model")
	model.Name = LOBBY_MARKER_NAME

	local primary = Instance.new("Part")
	primary.Name = "Marker"
	primary.Size = Vector3.new(1, 1, 1)
	primary.Position = padReference.Position + Vector3.new(0, LOBBY_MARKER_Y_OFFSET, 0)
	primary.Transparency = 1
	primary.Anchored = true
	primary.CanCollide = false
	primary.CanQuery = false
	primary.CanTouch = false
	primary.Parent = model
	model.PrimaryPart = primary

	local attachment = Instance.new("Attachment")
	attachment.Name = "Indicator"
	attachment:SetAttribute("Image", LOBBY_MARKER_IMAGE)
	attachment:SetAttribute("Color", LOBBY_MARKER_COLOR)
	attachment:SetAttribute("Enabled", true)
	attachment:SetAttribute("IndicatorSize", LOBBY_MARKER_SIZE)
	attachment.Parent = primary

	model.Parent = mapMarkers
	return model
end

--[ Lobby lifecycle ]--

-- Tears down the lobby state. Idempotent.
-- `keepSeconds`: the pad and its marker stay that long first (the fight's
-- fade to black, 2026-12-27, the user's call: the pad vanished under the
-- party the moment the countdown ended).
function EncounterService._cleanupLobby(self: typeof(EncounterService), keepSeconds: number?)
	local lobby = self._activeLobby
	if not lobby then
		return
	end
	if lobby.thread and coroutine.status(lobby.thread) ~= "dead" then
		pcall(task.cancel, lobby.thread)
	end
	local padInstance, marker = lobby.padInstance, lobby.marker
	local function clear()
		if padInstance and padInstance.Parent then
			padInstance:Destroy()
		end
		if marker and marker.Parent then
			marker:Destroy()
		end
	end
	if keepSeconds and keepSeconds > 0 then
		task.delay(keepSeconds, clear)
	else
		clear()
	end
	self._activeLobby = nil
	self._lobbyProperty:Set(nil)
end

-- Fires when the displayed countdown hits 0. Tears the lobby down, moves
-- every player's cursor onto the encounter room (via SetPlayerRoom so the
-- combat→arena gate stays solid behind them), and hands off to the cinematic.
function EncounterService._onLobbyExpired(self: typeof(EncounterService))
	local lobby = self._activeLobby
	if not lobby then
		return
	end
	local kind: EncounterKind = lobby.kind
	local room = lobby.room
	local gateCFrame = lobby.gateCFrame
	-- The crossroads: who is going down, read before the pad goes.
	local onPadPlayers: { Player } = {}
	if kind == NEXT_DUNGEON_KIND and lobby.padReference then
		local _, _, players = self:_countPlayersOnLobbyPad(lobby.padReference)
		onPadPlayers = players
	end

	-- A fight fades to black first: the pad goes once the screen is dark.
	self:_cleanupLobby(if kind == NEXT_DUNGEON_KIND then nil else ENCOUNTER_INTRO_FADE_DURATION + 0.1)

	-- The crossroads (2026-12-14, extraction): no fight -- RunFlowService
	-- extracts whoever is not going down and takes the rest to the next
	-- floor.
	if kind == NEXT_DUNGEON_KIND then
		if DungeonService then
			DungeonService:ResolveCrossroads(onPadPlayers)
		end
		return
	end

	if DungeonService then
		for _, p in Players:GetPlayers() do
			DungeonService:SetPlayerRoom(p, room.id)
		end
	end

	self:_startFight(kind, room, gateCFrame)
end

-- Kicks off the pre-fight lobby for `kind` in `room`. Spawns pad + marker,
-- replicates lobby state, starts the two-parallel-timer ticker.
function EncounterService._startLobby(
	self: typeof(EncounterService),
	kind: EncounterKind,
	room: Room,
	gateCFrame: CFrame
)
	if not room or not room.model then
		return
	end
	-- Defensive: only one lobby at a time.
	if self._activeLobby then
		return
	end

	local timerDuration = if kind == NEXT_DUNGEON_KIND
		then NEXT_DUNGEON_VOTE_TIMER_DURATION
		else ENCOUNTER_LOBBY_TIMER_DURATION

	local padInstance, padReference = self:_createLobbyPad(gateCFrame)
	local marker = self:_createLobbyMarker(padReference)

	local lobby = {
		kind = kind,
		room = room,
		gateCFrame = gateCFrame,
		padInstance = padInstance,
		padReference = padReference,
		marker = marker,
		thread = nil :: thread?,
		startedAt = workspace:GetServerTimeNow(),
		fastStartedAt = nil :: number?,
	}
	self._activeLobby = lobby

	if DungeonService then
		DungeonService:DestroyNextGateMarker()

		-- Lobby-trigger celebration: play the DungeonDone particles + Unlock
		-- sound on the cleared room's exit gate (the gate the players just
		-- walked up to). Same FX used for normal segment opens, just fired
		-- here at queue-start instead of at gate-open, and tinted encounter
		-- purple to visually mark the approach gate.
		local dungeon = DungeonService:GetActiveDungeon()

		-- (Vote lobbies sit IN the boss room; the boss branch already fired
		-- the dungeon-done effect there, so only encounter lobbies celebrate.)
		local clearedRoom = kind ~= NEXT_DUNGEON_KIND and dungeon and dungeon.rooms[room.id - 1] or nil
		if clearedRoom then
			DungeonService:EmitDungeonDoneEffect(clearedRoom.model, ENCOUNTER_GATE_PARTICLE_COLOR)
		end
	end

	task.delay(0.75, function()
		-- Initial property push so the HUD renders right away.
		local _, initialTotalPlayers = self:_countPlayersOnLobbyPad(padReference)
		local initialData: EncounterLobbyData = {
			kind = kind,
			label = self:_lobbyLabel(kind),
			remainingSeconds = timerDuration,
			totalSeconds = timerDuration,
			playersOnPad = 0,
			totalPlayers = initialTotalPlayers,
			accelerated = false,
			padPosition = padReference.Position,
		}
		self._lobbyProperty:Set(initialData)

		-- Ticker. Two parallel timers — normal always ticks; fast only ticks while
		-- everyone's on the pad and resets the moment anyone steps off. Lobby
		-- expires on min(normal, fast) == 0.
		lobby.thread = task.spawn(function()
			while self._activeLobby == lobby do
				task.wait(ENCOUNTER_LOBBY_TICK_INTERVAL)

				if self._activeLobby ~= lobby then
					return
				end

				local now = workspace:GetServerTimeNow()
				-- Held (the tutorial's pause cards, SetLobbyHeld): the clock
				-- stands still, so the countdown starts on Continue.
				if self._lobbyHeld then
					lobby.startedAt += ENCOUNTER_LOBBY_TICK_INTERVAL
					lobby.fastStartedAt = nil
				end
				local normalRemaining = math.max(0, timerDuration - (now - lobby.startedAt))

				local onPad, totalAlive, onPadPlayers = self:_countPlayersOnLobbyPad(padReference)
				local everyoneOnPad = totalAlive > 0 and onPad >= totalAlive
				-- The crossroads: mirror the party's choices, and end at once
				-- when nobody is left to decide (everyone extracted).
				if lobby.kind == NEXT_DUNGEON_KIND and DungeonService then
					DungeonService:SyncCrossroads(onPadPlayers)
					if totalAlive == 0 then
						self:_onLobbyExpired()
						return
					end
				end

				local fastRemaining: number? = nil
				if everyoneOnPad then
					if lobby.fastStartedAt == nil then
						lobby.fastStartedAt = now
					end
					fastRemaining = math.max(0, ENCOUNTER_LOBBY_FAST_DURATION - (now - lobby.fastStartedAt))
				else
					lobby.fastStartedAt = nil
				end

				local displayedRemaining: number
				local displayedTotal: number
				local accelerated: boolean
				if fastRemaining ~= nil and fastRemaining < normalRemaining then
					displayedRemaining = fastRemaining
					displayedTotal = ENCOUNTER_LOBBY_FAST_DURATION
					accelerated = true
				else
					displayedRemaining = normalRemaining
					displayedTotal = timerDuration
					accelerated = false
				end

				local tickData: EncounterLobbyData = {
					kind = kind,
					label = self:_lobbyLabel(kind),
					remainingSeconds = displayedRemaining,
					totalSeconds = displayedTotal,
					playersOnPad = onPad,
					totalPlayers = totalAlive,
					accelerated = accelerated,
					padPosition = padReference.Position,
				}
				self._lobbyProperty:Set(tickData)

				if displayedRemaining <= 0 then
					self:_onLobbyExpired()
					return
				end
			end
		end)
	end)
end

--[ Cinematic intro + fight ]--

-- Runs the full cinematic (fade → teleport → walk → camera pan → reveal HP →
-- camera back → controls released → waves start), then wires the defeat hook.
-- Identical flow for Miniboss and Boss; only the mob name differs.
-- Whether a cinematic holds the players now. Not the beat after a kill
-- (ENCOUNTER_OUTRO_CUTSCENE false): its window only keeps the players
-- from being hurt; they still move, fight and deal damage through it.
function EncounterService.IsCutsceneActive(self: typeof(EncounterService)): boolean
	return self._cutsceneDepth > self._freeBeats
end

-- Whether a cinematic's camera is still ON the fallen boss: true through
-- the kill's cutscene until its camera starts back to the player
-- (2026-12-25, the user's call: bosses fade a little earlier. Miniboss
-- waited for the whole cutscene, the 2 s pan back included).
function EncounterService.IsCutsceneOnBoss(self: typeof(EncounterService)): boolean
	return self:IsCutsceneActive() and not self._outroLeaving
end

-- Through InvulnerabilityService, never a direct attribute write: each
-- cutscene opens a "Cutscene" WINDOW on every player character (and the
-- encounter mob) and closes exactly those windows when it ends. The
-- service unions the open windows, so a revive grace or a Jetpack flight
-- that overlaps the cinematic keeps its own protection when the cutscene
-- closes -- the old direct `Invulnerable = false` on every character
-- clobbered them. The "Cutscene" reason is what keeps the white
-- invulnerable highlight off on every client for the cinematic.
type WindowHandle = InvulnerabilityService.WindowHandle

-- Opens a cutscene window on every player character, appending the
-- handles to `into` (the caller closes them).
local function openCharacterWindows(into: { WindowHandle })
	for _, player in Players:GetPlayers() do
		local character = player.Character
		if character then
			local handle = InvulnerabilityService:OpenWindow(character, "Cutscene")
			if handle then
				table.insert(into, handle)
			end
		end
	end
end

local function closeWindows(handles: { WindowHandle })
	for _, handle in handles do
		InvulnerabilityService:CloseWindow(handle)
	end
	table.clear(handles)
end

-- Opens a cutscene window: players (and `mob`, if given) become invulnerable.
function EncounterService._beginCutscene(self: typeof(EncounterService), mob: Model?)
	self._cutsceneDepth += 1
	openCharacterWindows(self._cutsceneWindows)
	if mob then
		self:_addCutsceneMob(mob)
	end
end

-- A mob that spawns INSIDE an already-open window (the intro) joins it.
function EncounterService._addCutsceneMob(self: typeof(EncounterService), mob: Model?)
	if not mob or self._cutsceneDepth <= 0 then
		return
	end
	-- One mob window at a time: a previous mob's (a failed spawn's) closes.
	InvulnerabilityService:CloseWindow(self._cutsceneMobWindow)
	self._cutsceneMob = mob
	self._cutsceneMobWindow = InvulnerabilityService:OpenWindow(mob, "Cutscene")
end

-- Closes a window; the LAST close releases everyone -- from the cutscene
-- windows only, never from anything else they earned meanwhile.
function EncounterService._endCutscene(self: typeof(EncounterService))
	self._cutsceneDepth = math.max(0, self._cutsceneDepth - 1)
	if self._cutsceneDepth > 0 then
		return
	end
	closeWindows(self._cutsceneWindows)
	self._cutsceneMob = nil
	InvulnerabilityService:CloseWindow(self._cutsceneMobWindow)
	self._cutsceneMobWindow = nil
end

function EncounterService._startFight(
	self: typeof(EncounterService),
	kind: EncounterKind,
	room: Room,
	gateCFrame: CFrame,
	-- DEBUG (/fightboss): fight this mob instead of the floor's own.
	mobOverride: string?
)
	if not room or not room.model or not MobSpawnService then
		return
	end

	local mobName = mobOverride or self:_getMobNameForKind(kind)
	if not mobName then
		warn(("[EncounterService] No mob configured for kind %s in active dungeon"):format(tostring(kind)))
		return
	end

	if DungeonService then
		DungeonService:DestroyNextGateMarker()
	end

	-- Gate convention in the project's prefabs: gateCFrame.LookVector points
	-- *out* of the arena (toward the player-approach side). So -LookVector is
	-- "into the arena" — the direction we teleport + walk during the intro.
	-- (The lobby pad sits on the +LookVector side, in the just-cleared room.)
	local walkDirection = -gateCFrame.LookVector
	-- The CENTRE of the arrival line. Each player's own slot is this
	-- fanned sideways in Phase 2 (ENCOUNTER_INTRO_SPREAD_STUDS).
	local teleportPosition = gateCFrame.Position + (walkDirection * ENCOUNTER_TELEPORT_FORWARD_OFFSET)
	local teleportCFrame = CFrame.new(teleportPosition, teleportPosition + walkDirection)

	task.spawn(function()
		-- Intro window: nothing can hurt anyone until Phase 9 releases it.
		self:_beginCutscene(nil)
		-- Music + cutscene listeners get a heads-up BEFORE the fade-to-
		-- black so they can start the intro-volume theme transition in
		-- parallel with the fade. The fade hides the world swap; the
		-- music intro plays underneath both.
		self.OnEncounterIntroStarted:Fire(kind, room)

		-- Phase 1: fade clients to black.
		DungeonNetwork.EncounterIntroFade.FireAll({
			Phase = "in",
			Duration = ENCOUNTER_INTRO_FADE_DURATION,
		})

		task.wait(ENCOUNTER_INTRO_FADE_DURATION)

		-- Phase 2: while black, teleport players + spawn the mob (idle, no waves yet).
		--
		-- Constraint-driven accessories like Ghost Dragon (AlignPosition under
		-- the character) get their rotation corrupted by a raw PivotTo: the
		-- constraint solver carries residual state across the teleport and
		-- dumps it on the next physics step. Disable every AlignPosition on
		-- each character before the pivot, yield a frame so the engine sees
		-- the new positions cleanly, then re-enable. No anchoring involved.
		local disabledAlignPositions = {}

		-- Who actually ARRIVES. Collected before the fan below so the slots
		-- are centred on the players being teleported: counting a dead
		-- teammate would leave a hole in the line and push everyone else
		-- off-centre.
		--
		-- Skip dead/spectating players. Without this, a teammate who died in
		-- the previous room gets yanked into the miniboss arena along with
		-- their ragdoll, and their spectate camera then teleports them right
		-- back out — looks broken in QA. Attributes.Death is the canonical
		-- "is currently in the death/revive/spectate window" flag set by
		-- LifeService.
		local arriving: { Player } = {}
		for _, player in Players:GetPlayers() do
			local character = player.Character
			if character and character:GetAttribute(Attributes.Death) ~= true then
				table.insert(arriving, player)
			end
		end

		-- [player] = the slot they landed on. Phase 4 walks each of them the
		-- SAME distance forward from their OWN slot, so the party advances as
		-- a line rather than converging on one point.
		local arrivalPositions: { [Player]: Vector3 } = {}

		for slot, player in arriving do
			local character = player.Character
			if not character then
				-- Lost their character between the two passes.
				continue
			end
			for _, descendant in character:GetDescendants() do
				if descendant:IsA("AlignPosition") and descendant.Enabled then
					descendant.Enabled = false
					table.insert(disabledAlignPositions, descendant)
				end
			end

			-- Slot i of n sits at (i - (n+1)/2) x SPREAD in the arrival
			-- CFrame's OWN right axis, so the line is centred on
			-- teleportPosition and square to the walk direction. Identical
			-- shape to the landing fan in DungeonService.
			local lateral = (slot - (#arriving + 1) / 2) * ENCOUNTER_INTRO_SPREAD_STUDS
			local slotCFrame = teleportCFrame * CFrame.new(lateral, 0, 0)
			arrivalPositions[player] = slotCFrame.Position
			character:PivotTo(slotCFrame)
		end

		task.wait(1)

		for _, alignPosition in disabledAlignPositions do
			alignPosition.Enabled = true
		end

		task.wait(1)

		local mob = MobSpawnService:SpawnMinibossInRoom(room, mobName, kind == ROOM_TYPES.Boss)
		self:_addCutsceneMob(mob)
		-- Face the players: they were just placed on the arrival line, so
		-- the intro opens on the miniboss / boss looking at them.
		local mobRoot = mob and mob:FindFirstChild("HumanoidRootPart")
		if mob and mobRoot and mobRoot:IsA("BasePart") then
			local flatArrival = Vector3.new(teleportPosition.X, mobRoot.Position.Y, teleportPosition.Z)
			if (flatArrival - mobRoot.Position).Magnitude > 0.05 then
				mob:PivotTo(CFrame.lookAt(mobRoot.Position, flatArrival))
			end
		end
		if not mob then
			warn(("[EncounterService] Failed to spawn %s '%s' in room %s"):format(kind, mobName, room.model.Name))

			DungeonNetwork.EncounterIntroFade.FireAll({ Phase = "out", Duration = ENCOUNTER_INTRO_FADE_DURATION })
			DungeonNetwork.EncounterIntroEnd.FireAll()
			self:_endCutscene()
			if DungeonService then
				DungeonService:UpdateNextGateMarker()
			end
			return
		end

		local humanoid = mob:FindFirstChildOfClass("Humanoid")
		if not humanoid then
			warn(("[EncounterService] %s '%s' has no Humanoid"):format(kind, mobName))

			DungeonNetwork.EncounterIntroFade.FireAll({ Phase = "out", Duration = ENCOUNTER_INTRO_FADE_DURATION })
			DungeonNetwork.EncounterIntroEnd.FireAll()
			self:_endCutscene()
			return
		end

		-- Record the active encounter + fire the server-side OnEncounterStarted
		-- signal so external listeners (BossService, etc.) can hook in.
		self._activeEncounter = {
			kind = kind,
			room = room,
			mob = mob,
			humanoid = humanoid,
			hpConn = nil,
		}
		self.OnEncounterStarted:Fire(kind, room, mob)

		-- Every Miniboss and Boss fight opens on a full mana bar.
		for _, player in Players:GetPlayers() do
			ArcaneService:RefillMana(player)
		end

		-- Phase 3: fade back from black.
		DungeonNetwork.EncounterIntroFade.FireAll({
			Phase = "out",
			Duration = ENCOUNTER_INTRO_FADE_DURATION,
		})
		task.wait(ENCOUNTER_INTRO_FADE_DURATION)

		-- Phase 4: post-teleport buffer + auto walk-up. Target computed on the
		-- server in world space so the client doesn't read a stale HRP.
		task.wait(ENCOUNTER_INTRO_POST_TELEPORT_WAIT)

		-- Straight forward from each player's OWN arrival slot, the same
		-- distance for everyone: the line that walked in stays a line.
		-- Per player rather than FireAll — a target computed from someone
		-- else's slot would drag them sideways, and a player who never
		-- arrived (dead) has no walk to run.
		for player, arrivalPosition in arrivalPositions do
			local stagger = ENCOUNTER_INTRO_WALK_STAGGER_MIN_SECONDS
				+ math.random()
					* (ENCOUNTER_INTRO_WALK_STAGGER_MAX_SECONDS - ENCOUNTER_INTRO_WALK_STAGGER_MIN_SECONDS)
			task.delay(stagger, function()
				if player.Parent then
					DungeonNetwork.EncounterIntroWalk.Fire(
						player,
						arrivalPosition + (walkDirection * ENCOUNTER_INTRO_WALK_UP_STUDS)
					)
				end
			end)
		end
		task.wait(ENCOUNTER_INTRO_WALK_UP_DURATION + ENCOUNTER_INTRO_WALK_STAGGER_MAX_SECONDS)

		-- Phase 5: pan the camera onto the mob.
		local cameraTarget = mob:WaitForChild("HumanoidRootPart") :: BasePart
		if cameraTarget and IsometricCameraService then
			IsometricCameraService.OnCameraTargetChanged:Fire(nil, cameraTarget, true)
		end
		-- HIS ENTRANCE STARTS WITH THE PAN (2026-12-22): held on its first
		-- frame since he spawned (MobBase, MobData introAnimation), it was
		-- mostly over by the time the camera arrived. The hold below runs
		-- long enough to see it out.
		-- It starts ENCOUNTER_INTRO_CUE_DELAY into the pan (2026-12-22, the
		-- user's call: at the pan's start it began before the camera got
		-- there).
		task.wait(ENCOUNTER_INTRO_CUE_DELAY)
		local mobService = Blitz.OptionalService("MobService")
		local introTrack = mobService and mobService:CueMobIntro(mob)
		local introSeconds = if introTrack and introTrack.Length > 0 then introTrack.Length else 0
		task.wait(math.max(ENCOUNTER_INTRO_CAMERA_TWEEN_DURATION - ENCOUNTER_INTRO_CUE_DELAY, 0))

		-- HP-change stream. We attach now so any damage between attach and the
		-- end of the cinematic still flows; the property is only Set later
		-- (Phase 8) to delay the HP bar reveal until the camera returns.
		-- Sent at most every HP_SEND_SECONDS (2026-11-05; on every change
		-- before, so every DoT tick and every hit replicated the whole table
		-- to every client): the latest value is flushed at the window's end.
		local HP_SEND_SECONDS = 0.1
		local encounter = self._activeEncounter
		local hpConn: RBXScriptConnection?
		local flushPending = false
		-- Set when the mob dies: a flush scheduled by a hit just before the
		-- death would otherwise land AFTER the encounter's Set(nil) and put
		-- the data back, leaving the HUD bar stuck (2026-11-07).
		local streamEnded = false
		local function sendHealth()
			flushPending = false
			if streamEnded then
				return
			end
			local healthData: EncounterData = {
				kind = kind,
				name = mobName,
				level = encounterLevel(),
				currentHP = humanoid.Health,
				maxHP = humanoid.MaxHealth,
			}
			self._dataProperty:Set(healthData)
		end
		hpConn = humanoid.HealthChanged:Connect(function(newHealth)
			if flushPending then
				return
			end
			flushPending = true
			-- A death goes out at once; anything else rides the window.
			if newHealth <= 0 then
				sendHealth()
			else
				GameClock.Delay(HP_SEND_SECONDS, sendHealth)
			end
		end)
		if encounter then
			encounter.hpConn = hpConn
		end

		humanoid.Died:Once(function()
			streamEnded = true
			if hpConn then
				hpConn:Disconnect()
				hpConn = nil
			end
			self:_onMobDefeated(kind, room)
		end)

		-- Phase 6: hold on the mob for the dramatic beat (through his whole
		-- intro, when it outlasts the beat).
		task.wait(
			math.max(
				ENCOUNTER_INTRO_BOSS_HOLD_DURATION,
				introSeconds
					- math.max(ENCOUNTER_INTRO_CAMERA_TWEEN_DURATION - ENCOUNTER_INTRO_CUE_DELAY, 0)
					+ ENCOUNTER_INTRO_TAIL_SECONDS
			)
		)

		-- Phase 7: camera back to the local player.
		if IsometricCameraService then
			IsometricCameraService.OnCameraTargetReset:Fire(nil, true)
		end
		task.wait(ENCOUNTER_INTRO_CAMERA_TWEEN_DURATION)

		-- Phase 8: HP bar reveal. We Set the property explicitly (rather than
		-- relying on the HealthChanged hook, which only fires on damage) so the
		-- bar always reveals at the same beat regardless of whether the mob
		-- has been hit during the cinematic.
		local revealData: EncounterData = {
			kind = kind,
			name = mobName,
			level = encounterLevel(),
			currentHP = humanoid.Health,
			maxHP = humanoid.MaxHealth,
		}
		self._dataProperty:Set(revealData)

		-- Phase 9: end the cinematic. Controls released, bars lowered, and
		-- the invulnerability window closes -- the fight is live.
		DungeonNetwork.EncounterIntroEnd.FireAll()
		self:_endCutscene()

		-- Server-side signal so MusicService can ramp the encounter
		-- theme from INTRO_VOLUME up to FULL the moment controls return.
		self.OnEncounterIntroEnded:Fire(kind, room)

		-- Defensive: skip starting waves if the mob died during the cinematic.
		if humanoid.Health > 0 then
			MobSpawnService:StartMinibossWaves(room)
			-- The fight is live: its small groups of enemies start their
			-- clock (MobService.StartBossAdds, 2026-12-26).
			local addsService = Blitz.OptionalService("MobService")
			if addsService then
				addsService:StartBossAdds(mob)
			end
		end
	end)
end

-- Plays the "mob defeated" cinematic: raise bars + lock controls on all
-- clients (no screen fade), pan the camera onto the dead mob, hold for the
-- dramatic beat (the death animation plays here — wired separately), then pan
-- the camera back to each player and release the lock.
--
-- Runs in a task.spawn so the surrounding _onMobDefeated cleanup (waves,
-- despawn, gate open) proceeds in parallel — those happen "off-camera" while
-- the player watches the boss, and are there when the camera returns. `mob` is
-- captured by the caller BEFORE _activeEncounter is cleared; it may already be
-- in the dead-mob folder but its HumanoidRootPart still exists, which is all
-- the camera needs as an origin part. When the cinematic finishes it releases
-- the held rewards (coins + gear + vending machine) via _dropEncounterRewards.
function EncounterService._playOutroCinematic(
	self: typeof(EncounterService),
	kind: EncounterKind,
	room: Room,
	mob: Model?
)
	-- Snapshot the last-room check NOW, synchronously at death time, while the
	-- dungeon is still active. The boss (last) room tears the dungeon down on
	-- defeat (lobby teleport), so GetActiveDungeon() may be nil by the time the
	-- cinematic below finishes ~8s later.
	local isLastRoom = self:_isLastRoomInSequence(room)

	task.spawn(function()
		if not ENCOUNTER_OUTRO_CUTSCENE then
			-- No cinematic (see ENCOUNTER_OUTRO_CUTSCENE). The two outro
			-- events still go out, for what hangs off them on the clients
			-- (the mist lifts, his telegraphs clear, the companion's bark);
			-- EncounterIntroController no longer locks anything on them.
			self._freeBeats += 1
			self:_beginCutscene(nil)
			DungeonNetwork.EncounterOutroStart.FireAll()
			GameClock.Wait(ENCOUNTER_OUTRO_BEAT_SECONDS)
			DungeonNetwork.EncounterOutroEnd.FireAll()
			self:_endCutscene()
			self._freeBeats = math.max(self._freeBeats - 1, 0)
			self:_dropEncounterRewards(kind, room, mob, isLastRoom)
			return
		end
		-- Outro window: players are invulnerable until controls return (the
		-- mob is dead; nothing to protect there).
		self:_beginCutscene(nil)
		-- Lock controls + raise cinematic bars + cancel dashes / ability
		-- cutscenes (handled client-side by EncounterIntroController:_lockControls
		-- via the EncounterOutroStart handler).
		DungeonNetwork.EncounterOutroStart.FireAll()

		-- Pan the camera onto the defeated mob. Same service path the intro
		-- uses. Skipped gracefully if the HRP is gone (mob fully cleaned up
		-- before this ran) — the bars + lock still play out so the timing
		-- stays consistent for every client.
		local cameraTarget = mob and mob:FindFirstChild("HumanoidRootPart") :: BasePart?

		if cameraTarget and IsometricCameraService then
			GameClock.Wait(CUTSCENE_CAMERA_DELAY)

			IsometricCameraService.OnCameraTargetChanged:Fire(nil, cameraTarget, true)
		end

		GameClock.Wait(ENCOUNTER_OUTRO_CAMERA_TWEEN_DURATION)

		-- Hold on the mob — the death animation beat.
		GameClock.Wait(ENCOUNTER_OUTRO_HOLD_DURATION)

		-- Camera back to the local player.
		if IsometricCameraService then
			IsometricCameraService.OnCameraTargetReset:Fire(nil, true)
		end
		self._outroLeaving = true
		GameClock.Wait(ENCOUNTER_OUTRO_CAMERA_TWEEN_DURATION)

		-- Release controls + lower the cinematic bars + close the window.
		DungeonNetwork.EncounterOutroEnd.FireAll()
		self:_endCutscene()
		self._outroLeaving = false

		-- Outro fully done → release the held rewards (coins + gear via the
		-- mob, vending machine here) so they land as control returns.
		self:_dropEncounterRewards(kind, room, mob, isLastRoom)
	end)
end

-- Opens the encounter room's exit gate. Idempotent (OpenSegmentGate
-- guards on _openedSegments), so every caller here can fire freely.
--
-- skipDungeonDoneEffect=true: _onMobDefeated already emitted the effect
-- directly for instant feedback on the kill. Without this, the post-Boss
-- / normal path re-emits 0.5s later and doubles the celebration.
function EncounterService._openEncounterGate(_self: typeof(EncounterService), room: Room?)
	-- THE funnel for every way this gate opens, and the one place the
	-- "is this room still real" question can be asked once.
	--
	-- Two callers schedule work that outlives a floor. The 150s failsafe
	-- is one (generation-guarded at its own call site). The other is the
	-- reward-chest batch: every chest connects Destroying -> _resolveChest
	-- so a despawn cannot strand the batch, which means TEARING DOWN THE
	-- FLOOR resolves every unopened chest at once, completes the batch,
	-- and fires onAllOpened — this — with the previous floor's room.
	--
	-- The damage was not the stale gate but where its segmentId landed:
	-- the new dungeon resolved it to ITS boss segment, whose
	-- _openedSegments guard the regeneration had just cleared. That ran
	-- the whole post-Boss branch on a fresh floor — the clear effect, the
	-- green "Boss Defeated / Collect your rewards..." toast, silence from
	-- MusicService's OnDungeonCompleted handler — and left the floor's real
	-- boss segment marked open before anyone reached it.
	--
	-- Room tables are rebuilt per generation, so identity against the
	-- ACTIVE dungeon is exact: a stale room can never match, and a live
	-- one always does. Cheaper and stricter than comparing ids, which are
	-- reused floor to floor.
	if not DungeonService or not room then
		return
	end
	local dungeon = DungeonService:GetActiveDungeon()
	local roomsById = dungeon and dungeon.roomsById
	if not roomsById or roomsById[room.id] ~= room then
		return
	end

	DungeonService:OpenSegmentGate(room.segmentId, true, {
		seconds = ENCOUNTER_GATE_WAIT_SECONDS,
		openDelaySeconds = ENCOUNTER_GATE_OPEN_DELAY_SECONDS,
		-- Early open: every living player has opened their chest.
		isDone = function(player: Player): boolean
			return EncounterChestService == nil or EncounterChestService:HasPlayerOpenedChest(player)
		end,
	})
end

-- Drops the rewards held back during the outro. Encounter loot now lands
-- in a CHEST per player (EncounterChestService) rather than as a vending
-- machine plus a scatter around the corpse: the gear and coins the mob
-- used to drop are the chest's contents, and encounter kills no longer
-- award a relic at all (design call — that was the machine's job).
--
-- The chest drops on EVERY encounter including the run's last, unlike the
-- machine it replaces: its coins still bank on extraction, so `isLastRoom`
-- no longer gates anything here.
function EncounterService._dropEncounterRewards(
	self: typeof(EncounterService),
	kind: EncounterKind,
	room: Room,
	mob: Model?,
	isLastRoom: boolean
)
	-- Still fired: other listeners hang off this beat. MobBase no longer
	-- drops anything for an encounter mob — that loot is the chest's.
	self.OnEncounterOutroFinished:Fire(kind, room, mob)

	task.wait(CHEST_DROP_DELAY_SECONDS)
	-- Never while still slowed: the chest falls at full speed.
	task.wait(GameClock.RealSecondsUntilNormal())

	local enemyType = if kind == ROOM_TYPES.Boss then EnemyTypes.Boss else EnemyTypes.Miniboss
	if EncounterChestService then
		-- onAllOpened still funnels into _openEncounterGate (idempotent):
		-- for the Boss it is the "everyone opened" early edge of the timer
		-- below; for a Miniboss the running gate cycle already handles the
		-- early open and this is a no-op.
		EncounterChestService:DropChestsForEncounter(enemyType, mob, function()
			self:_openEncounterGate(room)
		end)

		if kind == ROOM_TYPES.Boss then
			-- The boss gate never opens; the run continues through the
			-- portal + vote that OpenSegmentGate's boss path starts. Same
			-- rule as the miniboss door: ENCOUNTER_GATE_WAIT_SECONDS from
			-- the chest drop, or as soon as every chest is opened.
			local generation = self._floorGeneration
			task.delay(ENCOUNTER_GATE_WAIT_SECONDS, function()
				if self._floorGeneration ~= generation then
					return
				end
				self:_openEncounterGate(room)
			end)
		else
			-- Miniboss: the gate cycle starts NOW and counts down on the
			-- door, ending early once every living player opened theirs.
			self:_openEncounterGate(room)
		end
	else
		-- No chests to wait on.
		self:_openEncounterGate(room)
	end
	local _ = isLastRoom -- kept in the signature; no longer gates the reward
end

-- True when `room` is the LAST room of the active dungeon's sequence (the final
-- main-path room — roomsList is built in sequence order, so the last entry is
-- the sequence's final room). Gates the vending-machine drop off the
-- dungeon-ending encounter.
function EncounterService._isLastRoomInSequence(_self: typeof(EncounterService), room: Room): boolean
	local dungeon = DungeonService and DungeonService:GetActiveDungeon()
	if not dungeon or not dungeon.rooms or not room then
		return false
	end
	local lastRoom = dungeon.rooms[#dungeon.rooms]
	return lastRoom ~= nil and lastRoom.id == room.id
end

function EncounterService._onMobDefeated(self: typeof(EncounterService), kind: EncounterKind, room: Room)
	if not room or not MobSpawnService then
		return
	end

	local mob = self._activeEncounter and self._activeEncounter.mob
	-- The kill's slash and title card on every client (2026-12-26,
	-- EncounterIntroController). The name is the health bar's.
	local shown = self._dataProperty:Get()
	DungeonNetwork.EncounterDefeated.FireAll({
		Name = if type(shown) == "table" and type(shown.name) == "string"
			then shown.name
			else (if mob then mob.Name else ""),
		Mob = mob,
	})
	-- THE BEAT (2026-11-01): the killing blow slows the whole server, the
	-- body falls in slow motion, time comes back, then the chest drops
	-- (_dropEncounterRewards waits out the slow-down on the real clock).
	local timeScale = Blitz.OptionalService("TimeScaleService")
	if timeScale then
		timeScale:Slow(
			ENCOUNTER_SLOW_SCALE,
			if kind == ROOM_TYPES.Boss then BOSS_SLOW_HOLD_SECONDS else MINIBOSS_SLOW_HOLD_SECONDS
		)
	end
	-- Kick off the outro cinematic; it releases the held rewards (coins + gear
	-- + vending machine) when it finishes, via _dropEncounterRewards.
	self:_playOutroCinematic(kind, room, mob)

	MobSpawnService:StopMinibossWaves(room)
	MobSpawnService:DespawnMobsInRoom(room)

	self._dataProperty:Set(nil)

	if DungeonService then
		-- The final floor's boss: the run is WON here, so the next-gate
		-- marker below is destroyed rather than re-placed on the ExitGate
		-- (the players have completed the dungeon; the portal is the way out).
		if kind == ROOM_TYPES.Boss and DungeonService:IsFinalDungeon() then
			DungeonService:MarkRunCleared()
		end
		DungeonService:EmitDungeonDoneEffect(room.model)
		DungeonService:UpdateNextGateMarker()

		-- The gate NO LONGER opens on the kill. It opens once every player
		-- has opened their reward chest (wired in _dropEncounterRewards),
		-- so the party leaves together with their loot in hand.
		--
		-- FAILSAFE: if the outro never reaches the reward drop (an error in
		-- the spawned cinematic would kill that thread silently), the run
		-- would be unfinishable. OpenSegmentGate is idempotent, so this is
		-- free insurance — it no-ops on the normal path.
		--
		-- GENERATION-GUARDED, because 150 seconds outlasts a floor. Beat the
		-- boss and move on, and this used to fire on the NEXT floor with the
		-- old room's segmentId — which the new dungeon happily resolved to
		-- its own boss segment, whose _openedSegments guard had been cleared
		-- by the regeneration. That ran the whole post-Boss branch two
		-- minutes into a fresh floor: the clear effect, the green "Boss
		-- Defeated / Collect your rewards..." notification, and
		-- OnDungeonCompleted, with the floor's real boss segment left marked
		-- open before anyone had reached it.
		local generation = self._floorGeneration
		task.delay(ENCOUNTER_GATE_FAILSAFE_SECONDS, function()
			if self._floorGeneration ~= generation then
				return
			end
			self:_openEncounterGate(room)
		end)
	end

	self._activeEncounter = nil
	self.OnEncounterDefeated:Fire(kind, room)
end

--[ Public ]--

-- Plays a boss PHASE-CHANGE cinematic and BLOCKS until it finishes (the boss's
-- _runPhase awaits this, then un-freezes + resumes Chase). Mirrors the outro's
-- control-lock + camera treatment, plus the "freeze everything" rules:
--   * all players: controls locked + dashes / ability cutscenes cancelled
--     (client, via EncounterPhaseStart → _lockControls), and Invulnerable set
--     so an in-flight boss attack can't land mid-cutscene.
--   * the boss: AI idled (Enabled=false), pinned (WalkSpeed/AutoRotate=0/off),
--     anims stopped, Invulnerable. The boss already cancelled its OWN cast
--     (_interruptAttack) before calling this.
--   * every OTHER live mob in the room: instakilled — a clean slate for the
--     new phase.
-- opts = { duration: number?, onCutsceneBeat: (() -> ())? }. `duration` is the
-- hold-on-boss beat (defaults to ENCOUNTER_PHASE_CUTSCENE_DURATION).
-- `onCutsceneBeat` fires while the camera holds on the boss — that's where the
-- boss injects its new attacks + VFX / anim / HP.
function EncounterService.PlayPhaseCutscene(self: typeof(EncounterService), mob: Model, opts: PhaseCutsceneOptions?)
	local options: PhaseCutsceneOptions = opts or {}
	local duration = options.duration or ENCOUNTER_PHASE_CUTSCENE_DURATION
	local room = self._activeEncounter and self._activeEncounter.room
	local humanoid = mob:FindFirstChildOfClass("Humanoid")

	-- Lock + raise bars + cancel dashes / ability cutscenes on every client.
	DungeonNetwork.EncounterPhaseStart.FireAll()
	self:_beginCutscene(mob)

	-- Players invulnerable for the cutscene (controls are locked anyway; this
	-- also nullifies any boss attack still in flight). Windows of this
	-- cutscene's own, closed at its end.
	local phaseWindows: { WindowHandle } = {}
	openCharacterWindows(phaseWindows)

	-- Freeze the boss. Enabled=false idles its AI loop; WalkSpeed/AutoRotate
	-- pin it in place; anims stop; Invulnerable shields it.
	mob:SetAttribute(Attributes.Enabled, false)
	local phaseMobWindow = InvulnerabilityService:OpenWindow(mob, "Cutscene")
	if humanoid then
		humanoid.WalkSpeed = 0
		humanoid.AutoRotate = false
		-- Humanoid:GetPlayingAnimationTracks is deprecated (Animator owns it
		-- now) and missing from the type definitions; the call still works.
		for _, track in (humanoid :: any):GetPlayingAnimationTracks() do
			track:Stop()
		end
	end

	-- Clean slate: instakill every OTHER live mob in the room, and freeze the
	-- wave spawner so no new adds appear (or finish appearing) during the
	-- cutscene. Resumed at the end.
	if room and MobSpawnService then
		MobSpawnService:PauseMinibossWaves(room)
		MobSpawnService:DespawnMobsInRoom(room, mob)
	end

	-- Pan the camera onto the boss.
	local cameraTarget = mob:FindFirstChild("HumanoidRootPart") :: BasePart?

	task.wait(CUTSCENE_CAMERA_DELAY)

	if cameraTarget and IsometricCameraService then
		IsometricCameraService.OnCameraTargetChanged:Fire(nil, cameraTarget, true)
	end

	task.wait(ENCOUNTER_PHASE_CAMERA_TWEEN_DURATION)

	-- The beat: apply the phase's mechanical change while the camera holds.
	local onCutsceneBeat = options.onCutsceneBeat
	if onCutsceneBeat then
		-- The beat returns nothing; pcall's (ok, err) pair needs the
		-- variadic return to type.
		local ok, err = pcall(onCutsceneBeat :: () -> ...any)
		if not ok then
			warn(("[EncounterService] Phase cutscene beat callback errored: %s"):format(tostring(err)))
		end
	end
	task.wait(duration)

	-- Camera back to the local player.
	if IsometricCameraService then
		IsometricCameraService.OnCameraTargetReset:Fire(nil, true)
	end
	task.wait(ENCOUNTER_PHASE_CAMERA_TWEEN_DURATION)

	-- Un-freeze the boss (WalkSpeed is restored by the boss's _enterChase
	-- once this returns).
	mob:SetAttribute(Attributes.Enabled, true)
	InvulnerabilityService:CloseWindow(phaseMobWindow)
	if humanoid then
		humanoid.AutoRotate = true
	end

	-- Close this cutscene's player windows + release controls.
	closeWindows(phaseWindows)
	self:_endCutscene()
	DungeonNetwork.EncounterPhaseEnd.FireAll()

	-- Resume the wave spawner for the (harder) new phase.
	if room and MobSpawnService then
		MobSpawnService:ResumeMinibossWaves(room)
	end
end

-- Entry point from DungeonService:OpenSegmentGate when the cleared segment's
-- next room is RoomTypes.Miniboss or RoomTypes.Boss. Starts the lobby; the
-- lobby's ticker eventually calls _startFight, which wires defeat back to
-- _onMobDefeated.
-- HUD title for a lobby kind ("Miniboss" -> "- Miniboss Room -" is built
-- client-side from `label`).
function EncounterService._lobbyLabel(_self: typeof(EncounterService), kind: string): string
	if kind == NEXT_DUNGEON_KIND then
		-- Floors of one dungeon (the normal run). Plain on purpose
		-- (2026-12-15, the user's call: no floor number, name or Power).
		-- A chain of different dungeons would read "Next Dungeon".
		local run = DungeonService:GetRun()
		local nextId = run and run.sequence[run.index + 1]
		if run and nextId == run.sequence[run.index] then
			-- "Layer", not "Floor" (2026-12-15, the user's call).
			return ("Descend to Layer %d"):format(DungeonService:GetFloor() + 1)
		end
		return "Next Dungeon"
	end
	return kind .. " Room"
end

-- THE CROSSROADS after a non-final floor's boss (2026-12-14, extraction):
-- the encounter-lobby pad + timers, in front of the boss room's exit gate,
-- whose portal is open too. Standing on the pad (or pressing Descend) =
-- going down; the ExitPortal's Extract prompt = extracting. Expiry (60 s, or 3 s
-- once everyone still here is on the pad) -> RunFlowService
-- .ResolveCrossroads: everyone who has not extracted descends.
function EncounterService.StartNextDungeonVote(self: typeof(EncounterService), room: Room, gateCFrame: CFrame)
	self:_startLobby(NEXT_DUNGEON_KIND, room, gateCFrame)
end

function EncounterService.StartEncounter(
	self: typeof(EncounterService),
	kind: EncounterKind,
	room: Room,
	gateCFrame: CFrame
)
	if kind ~= ROOM_TYPES.Miniboss and kind ~= ROOM_TYPES.Boss then
		warn(("[EncounterService] Unknown encounter kind: %s"):format(tostring(kind)))
		return
	end
	self:_startLobby(kind, room, gateCFrame)
end

-- DEBUG (ChatCommandsService /fight): starts the active floor's miniboss or
-- boss fight NOW, skipping the walk there and the pre-fight pad. Finds the
-- room, the gate that leads into it (the previous room's ExitGate, the same
-- gate the segment-clear flow hands StartEncounter), clears any open lobby,
-- moves every player's room cursor in, and runs the normal fight start --
-- fade, teleport into the arena, spawn, intro. Returns a line for the chat.
-- `mobOverride` (/fightboss): fight that mob in the room instead of the
-- floor's own (the floor's scaling and music stay).
function EncounterService.DebugStartEncounter(
	self: typeof(EncounterService),
	kind: EncounterKind,
	mobOverride: string?
): string
	local dungeon = DungeonService and DungeonService:GetActiveDungeon()
	if not dungeon then
		return "No dungeon is running."
	end
	local index: number? = nil
	for i, room in dungeon.rooms do
		if room.roomType == kind then
			index = i
			break
		end
	end
	if not index then
		return ("This floor has no %s room."):format(kind)
	end
	local room = dungeon.rooms[index]

	-- The gate into it: the previous room's ExitGate, else the room's own
	-- pivot (facing out of the arena, the convention _startFight reads).
	local previous = dungeon.rooms[index - 1]
	local gate = previous and previous.model and previous.model:FindFirstChild("ExitGate")
	local gateCFrame = if gate and gate:IsA("BasePart") then gate.CFrame else room.model:GetPivot()

	if self._activeLobby then
		self:_cleanupLobby()
	end
	-- Nobody walked here, so no gate behind them was crossed: the gate
	-- cycles still running would park them out of every mob's sight
	-- (GateService.AbandonGateCycles; it requires this service, so it is
	-- looked up at call time).
	local gateService = Blitz.OptionalService("GateService")
	if gateService then
		gateService:AbandonGateCycles()
	end
	for _, player in Players:GetPlayers() do
		DungeonService:SetPlayerRoom(player, room.id)
	end
	self:_startFight(kind, room, gateCFrame, mobOverride)
	if mobOverride then
		return ("Starting the %s fight against the %s."):format(kind, mobOverride)
	end
	return ("Starting the %s fight."):format(kind)
end

-- Starts `room`'s fight NOW, with no pre-fight pad (the Endless Tower's
-- boss floor, TowerService: the lever was the ready-up). `gateCFrame` is
-- the door the party came in by, facing out of the arena.
function EncounterService.StartFightNow(
	self: typeof(EncounterService),
	kind: EncounterKind,
	room: Room,
	gateCFrame: CFrame
)
	if kind ~= ROOM_TYPES.Miniboss and kind ~= ROOM_TYPES.Boss then
		warn(("[EncounterService] Unknown encounter kind: %s"):format(tostring(kind)))
		return
	end
	if self._activeEncounter then
		return
	end
	if self._activeLobby then
		self:_cleanupLobby()
	end
	for _, player in Players:GetPlayers() do
		DungeonService:SetPlayerRoom(player, room.id)
	end
	self:_startFight(kind, room, gateCFrame)
end

-- True while a pre-fight lobby (or the next-dungeon vote) is running.
-- Holds the lobby countdown where it stands (2026-12-23: the tutorial's
-- pause cards; the boss room started under the card before).
EncounterService._lobbyHeld = false
function EncounterService.SetLobbyHeld(self: typeof(EncounterService), held: boolean)
	self._lobbyHeld = held
end

function EncounterService.IsLobbyActive(self: typeof(EncounterService)): boolean
	return self._activeLobby ~= nil
end

-- Publishes `data` (nil = clear) through the replicated lobby property the
-- encounter HUD draws -- for a system that wants the same countdown widget
-- outside an encounter lobby (CoffinEventService's challenge tally).
-- Refused while a real lobby is running: its ticker owns the property and
-- would fight the caller for it. Returns whether it was published.
function EncounterService.PublishLobbyData(self: typeof(EncounterService), data: EncounterLobbyData?): boolean
	if self._activeLobby ~= nil then
		return false
	end
	self._lobbyProperty:Set(data)
	return true
end

-- Tear down any in-flight lobby + clear the encounter HUD. Runs on every
-- floor teardown (DungeonService.Signals.OnFloorTeardown) and again when a
-- floor is wired, so a mid-encounter regen doesn't leave a phantom pad /
-- HUD.
function EncounterService.CleanupAll(self: typeof(EncounterService))
	-- Invalidate everything the last floor scheduled (see _floorGeneration).
	self._floorGeneration += 1
	self:_cleanupLobby()
	if self._activeEncounter and self._activeEncounter.hpConn then
		self._activeEncounter.hpConn:Disconnect()
	end
	self._activeEncounter = nil
	self._dataProperty:Set(nil)
end

--[ Initializers ]--

function EncounterService.Start(self: typeof(EncounterService))
	-- The floor is going: every lobby, encounter and floor-scheduled timer
	-- with it (see _floorGeneration).
	DungeonService.Signals.OnFloorTeardown:Connect(function()
		self:CleanupAll()
	end)
end

return EncounterService
