--!strict
--[[
     Module: LifeService.lua
     Description:
     Server-authoritative lives + death lifecycle. Replaces Roblox's
     built-in Humanoid death entirely: DamageService clamps lethal damage to
     leave HP at 1 instead of 0, then calls LifeService:LoseLife. We never
     let Humanoid.Health reach 0, so Humanoid.Died never fires and the
     thousand systems that assume the character is alive don't break.

     Death is TWO phases, both server-authoritative and both replicated
     through the DeathState snapshot:

       DOWNED  Out of lives. Death attribute on, controls locked, the body
               RAGDOLLS and is knocked a little way from whatever killed
               it (2026-11-20; a death animation frozen on its last frame
               before), then lies where it comes to rest. It stays a
               ragdoll until a revive. The revive DECISION WINDOW
               (DeathCinematicData.GameOverDuration) is open: the client's
               "Game Over" screen counts down to
               `windowEndsAtServerTime` and offers the paid revive. The run
               gear does NOT spill and nothing is discarded -- a revive
               here stands the player up in place with everything intact.

       DEAD    The window closed with no revive. `fullyDiedAtServerTime`
               is stamped, OnPlayerFullyDied / PlayerFullyDied fire, and
               ONLY NOW the gear spills (RunEscrowService), the body and
               screen fade, the gravestone rises and spectate begins. A
               party WIPE is every connected player in this phase.

     The paid revive (dev product) works in both phases: prompted only
     while downed, but a receipt that lands after the window closed still
     revives (they paid). `/revive` (ChatCommandsService) is a debug tool
     that calls :Revive any time.
]]

--[ Roblox Services ]--

local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TeleportService = game:GetService("TeleportService")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Exports & Types & Defaults ]--

local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local AnalyticsService = require(ServerScriptService.Submodules.Core.Source.Services.AnalyticsService)
local TextIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.TextIndicatorService)
local InvulnerabilityService = require(ServerScriptService.Services.InvulnerabilityService)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)
local RagdollService = require(ServerScriptService.Services.RagdollService)
local PlayerNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Player)
local RemoteProperty = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Network.RemoteProperty)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local Constants = require(ReplicatedStorage.Submodules.Core.Shared.Data.Constants)
local DeathCinematicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DeathCinematicData)
local ScreenSweepData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ScreenSweepData)
local Log = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Log)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local snapToGround = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.snapToGround)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local RelicNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Relic)
local DungeonNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Dungeon)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local isEncounterEnemy = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.isEncounterEnemy)
local getRelicLevel = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Player.getRelicLevel)

-- Players whose extraction teleport is already in its sweep hold, so a
-- second portal trigger inside that window does not fire twice.
local extractionPending: { [Player]: boolean } = {}

-- DungeonService is never required here: consumers reach it through
-- Blitz.OptionalService at call time or its signals (the service graph runs
-- one way; see Docs/Architecture.md),
-- and only the Dungeons place mounts it, so every use asks Blitz for it
-- by name at call time (Blitz.OptionalService) and skips the work when it
-- is absent.

export type DeathPhase = "downed" | "dead"

-- A body lying anchored (THE DOWNED BODY, below): the upright frame it
-- stood in, and the animation or tween posing it.
type DownedBody = { stand: CFrame, track: AnimationTrack? }

-- One player's death, server side. The replicated snapshot carries every
-- field but diedAtClock (see _publishDeathState for the wire shape).
export type DeathEntry = {
	phase: DeathPhase,
	diedAtClock: number,
	diedAtServerTime: number,
	-- When the revive window opens and closes (workspace:GetServerTimeNow()
	-- base). Fixed at the moment of downing; the client bar flies in full
	-- at the opening and counts down to the close.
	windowStartsAtServerTime: number,
	windowEndsAtServerTime: number,
	-- Stamped on the downed -> dead transition; nil while downed.
	fullyDiedAtServerTime: number?,
	deathPosition: Vector3,
}

local LifeService = {
	Name = "LifeService",
	Dependencies = {
		PlayerEventService,
		TextIndicatorService,
		InvulnerabilityService,
		UserNotificationService,
		RagdollService,
	} :: { any },
}

-- Per-player lives snapshot, replicated to ALL clients (was a replicated
-- property): { [userId] = { current: number, max: number } }
LifeService._livesProperty = RemoteProperty.Server({
	changed = PlayerNetwork.LivesDataChanged,
	get = PlayerNetwork.GetLivesData,
}, {})

-- Per-player death snapshot, replicated to ALL clients:
--   { [userId] = { phase, diedAtServerTime, windowEndsAtServerTime,
--                  fullyDiedAtServerTime?, deathPosition, player } }
LifeService._deathStateProperty = RemoteProperty.Server({
	changed = PlayerNetwork.DeathStateChanged,
	get = PlayerNetwork.GetDeathState,
}, {})

-- Whole party down. Server-side only: no client ever read the old
-- GameOverState property, the GameOver broadcast is what they act on.
LifeService._isGameOver = false

--[ Constants ]--

local POST_LIFE_LOSS_INVULN_SECONDS = 3
-- A revive (downed or fully dead) stands the player back up on this share
-- of their maximum health: full (2026-10-27; 0.5 from 2026-10-25).
-- Losing a life with lives to spare also refills to full.
local REVIVE_HEALTH_FRACTION = 1
local DEFAULT_LIVES = 1

-- NATIVE deaths (QA 2026-10-21, P0 #4). The header's promise is that
-- Humanoid.Health never reaches 0, but anything outside DamageService
-- can still kill the body: a fall off the map past
-- FallenPartsDestroyHeight, a script setting Health to 0. Before this,
-- such a death simply respawned the player: no life lost, no downed
-- state, the escrow intact. Now every character is watched:
--   * a fall past the VOID line (FallenPartsDestroyHeight +
--     VOID_CATCH_MARGIN, well above where the parts are destroyed) is
--     caught: the body is put back on the last ground it stood on and
--     the ordinary life loss runs (a life gone + full heal, or downed
--     on the spot).
--   * Humanoid.Died -- a true native death -- runs the ordinary life
--     loss too. Roblox's auto-respawn follows (the body is already dead),
--     so this is the safety net, not the design path.
local VOID_CATCH_MARGIN = 60
local VOID_SCAN_SECONDS = 0.25
local VOID_RETURN_LIFT = Vector3.new(0, 3, 0)
-- THE DOWNED BODY (2026-11-28; a ragdoll pushed away from its killer
-- before, which slid, flew and sometimes stood back up). The body is
-- ANCHORED where it fell, on the floor under it, and plays its death:
-- GameAssets.Animations[DEATH_ANIMATION_NAME] held on its last frame when
-- the place has one, else the body tips onto its back and lies
-- DEATH_LIE_HEIGHT above the floor. THE TIP IS DRAWN BY THE CLIENTS
-- (LifeController, 2026-11-28): the server only says where the body stood
-- and where it lies (the DownedStand / DownedLie character attributes). A
-- server tween of the anchored root reached the clients in a few coarse
-- steps and read as a jump straight to the last frame.
local HORIZONTAL = Vector3.new(1, 0, 1)
local DEATH_ANIMATION_NAME = "PlayerDeath"
-- With no such asset the old death animation plays (2026-11-29; the one
-- used until the 2026-11-20 ragdoll), at the speed it always had. The tip
-- is left for when even that will not load.
local DEATH_ANIMATION_FALLBACK_ID = "rbxassetid://73249560309673"
local DEATH_ANIMATION_FALLBACK_SPEED = 0.35
local DEATH_LIE_HEIGHT = 0.9
-- Read by LifeController.
local DOWNED_STAND_ATTRIBUTE = "DownedStand"
local DOWNED_LIE_ATTRIBUTE = "DownedLie"
-- The floor is looked for this far under the body.
local DEATH_FLOOR_REACH = 60
-- The animation is frozen this long before its end (a finished track
-- would blend back out to standing).
local DEATH_FREEZE_MARGIN = 0.08
local DEATH_ANIMATION_LOAD_SECONDS = 5
-- An R6 rig's legs (its HipHeight is 0).
local R6_LEG_STUDS = 2
-- 6 -> 35 (2026-11-08): the DEFEATED summary (RunSummaryService) rises
-- 3.5 s in and lets each player read it for up to 30 s; its Continue
-- teleports that player at once, this takes anyone still here.
local ALL_DEAD_TELEPORT_DELAY = 35

-- The revive decision window. One source of truth with the client bar
-- (GameOverGradientInterfaceController), which nonetheless counts down to
-- the replicated `windowEndsAtServerTime` rather than this constant.
local DEATH_WINDOW_SECONDS = DeathCinematicData.GameOverDuration
-- The window OPENS when the client's bar flies in, not at the downing:
-- the client spends the impact beat and the startup pause first, and a
-- window measured from the downing had the bar appear already a third
-- drained. Same constants the client paces itself on.
local DEATH_WINDOW_LEAD_SECONDS = DeathCinematicData.GameOverImpactDelay + DeathCinematicData.GameOverStartupDelay

-- Paid revive. The dev product is prompted server-side only (and only
-- while downed); ProcessReceipt is the sole production caller of :Revive.
-- How long the stand-up holds the player (Death stays set: no moving, no
-- highlight) before the 3 s Combat grace and its highlight take over.
-- 0.5 (2026-10-27; was 4, a silent wait nothing on the client used).
local REVIVE_CUTSCENE_DURATION = 0.5
-- THE REVIVE SEQUENCE (see LifeService.Revive). The shockwave's effect
-- kind and reach; how long until the perfect-dodge burst, then until the
-- fall begins; and how long the fall takes (LandingService's
-- LANDING_DURATION: keep the two equal).
local REVIVE_WAVE_KIND = "ReviveWave"
local REVIVE_WAVE_RADIUS_STUDS = 16
local REVIVE_BURST_SECONDS = 0.5
local REVIVE_FALL_HOLD_SECONDS = 0.5
local REVIVE_FALL_SECONDS = 1.7
-- The heal flourish: a Health Orb's (DropService.PlayOrbPickupVFX).
local REVIVE_HEAL_DROP_TYPE = "Health"
-- The small puff of ground dust under the perfect-dodge burst.
local REVIVE_DUST_VFX = "GroundDust"
local REVIVE_DUST_SCALE = 0.4
local REVIVE_DUST_SNAP_STUDS = 10
-- THE REVIVE AIM (2026-12-08). Between the burst and the fall the player
-- steers a green landing circle with their movement input (WASD, the
-- thumbstick) for up to REVIVE_AIM_SECONDS; a click or tap lands at once
-- (later that day: 3 s with no early landing for a few hours, then back
-- to this, the user's calls). The
-- client streams the circle's centre (ReviveAimUpdate) and the server
-- keeps it on a floor within REVIVE_AIM_MAX_STEP of where
-- the aim began (else the last good spot). No other limit (2026-12-08,
-- the user's call: it was kept inside the room); only the START is fixed,
-- where they fell or the party's newest room. REVIVE_AIM_GRACE covers the
-- client's last message in flight.
local REVIVE_AIM_SECONDS = 4
local REVIVE_AIM_GRACE = 0.5
local REVIVE_AIM_PROBE_HEIGHT = 20
local REVIVE_AIM_MAX_STEP = 15
-- On the aiming player's character from the aim's start until the drop
-- begins: every client hides the body meanwhile (ReviveAimController).
local REVIVE_AIMING_ATTRIBUTE = "ReviveAiming"
-- THE LANDING'S HIT: every enemy inside the circle takes
-- REVIVE_LANDING_DAMAGE x the player's gear factor (getRelicLevel: Power
-- over the starter's; 90 is three of the starter sword's 30-damage hits)
-- on the relic lane (no crit), and is SLID out of it twice as far as the
-- player's melee weapon pushes (REVIVE_LANDING_KNOCKBACK_SCALE x
-- DamageService:GetMeleeKnockbackStuds, at REVIVE_LANDING_SLIDE_SPEED;
-- 2026-12-08, the user's call: a flat 25-stud shove threw mobs off the
-- screen). Minibosses and bosses take the damage, not the push;
-- super armor refuses the push as always. Breakables in it break.
local REVIVE_LANDING_RADIUS = 12
local REVIVE_LANDING_DAMAGE = 90
-- 3 since 2026-12-28 (2; the user's call: a bit more push).
local REVIVE_LANDING_KNOCKBACK_SCALE = 3
-- Studs per second (Water Dragon's slide speed).
local REVIVE_LANDING_SLIDE_SPEED = 15
local FADE_DURATION = 0.4
local REVIVE_PRODUCT_ID = 3598188186
-- The paid revive's funnel on the Analytics dashboard (AnalyticsService),
-- one pass per downing: Downed, Opened Prompt, Bought.
local REVIVE_FUNNEL_NAME = "PaidRevive"
-- A HELD PROMPT (2026-12-10, the user's call). Roblox cannot close a
-- purchase prompt for the player, so one held open past the end of the
-- bar could still be bought after the wipe, the results screen and the
-- teleport had begun. While a player's revive prompt is open (and, once
-- bought, until its receipt lands) their death waits at zero, up to this
-- long; a cancel finalises it at once.
local REVIVE_PROMPT_HOLD_MAX_SECONDS = 60
local REVIVE_PROMPT_POLL_SECONDS = 0.25

--[ Properties ]--

LifeService._lives = {} :: { [number]: { current: number, max: number } }
LifeService._deathState = {} :: { [number]: DeathEntry }
-- Players a lethal hit can't down (SetUndying: the first-run tutorial).
LifeService._undying = {} :: { [Player]: boolean? }
-- Token per open revive window; the expiry callback aborts if a revive
-- (or a leave) replaced or cleared it.
LifeService._deathWindowTokens = {} :: { [number]: any }
-- [userId] = true from the moment a Revive is committed until its
-- sequence ends. Revive yields for the fade and the cutscene, and two
-- callers inside that window (a duplicate receipt, a receipt plus
-- /revive) used to run the whole sequence twice.
LifeService._reviving = {} :: { [number]: boolean }
-- [userId] = os.clock() the revive prompt opened, until it is closed
-- unbought, its receipt revives them, or they leave (A HELD PROMPT).
LifeService._revivePromptOpenSince = {} :: { [number]: number }
-- The open revive aims, by player: the room's footprint, the floor height
-- the aim began on, the last valid centre and whether they landed early.
type ReviveAim = {
	floorY: number,
	-- os.clock() the aim began.
	startedAt: number,
	last: Vector3,
	confirmed: boolean,
}
LifeService._reviveAims = {} :: { [Player]: ReviveAim }
-- [userId] = the PaidRevive funnel's session for the current downing.
LifeService._reviveFunnelSessions = {} :: { [number]: string }
-- The bodies lying anchored (see THE DOWNED BODY): where each stood, and
-- what is posing it. Weak: an entry goes with its character.
LifeService._downedBodies = (setmetatable({}, { __mode = "k" }) :: any) :: { [Model]: DownedBody }
LifeService._lobbyTeleportToken = nil :: any

LifeService.OnLifeLost = Signal.new() -- (player)
-- An undying player's lethal hit was turned away (SetUndying).
LifeService.OnUndyingSaved = Signal.new() -- (player)
-- DOWNED: the player is out of lives and the revive window just opened.
-- Listeners that treat the player as gone for good belong on
-- OnPlayerFullyDied instead.
LifeService.OnPlayerDied = Signal.new() -- (player)
-- The window closed with no revive. isWipe: this was the last connected
-- player still not fully dead, so the run is over (GameOver follows).
LifeService.OnPlayerFullyDied = Signal.new() -- (player, isWipe: boolean)
-- Every connected player is fully dead. Fires AFTER OnPlayerFullyDied on
-- a death-triggered wipe (lastPlayer = who closed it) and on its own,
-- lastPlayer = nil, when the wipe was completed by a player LEAVING.
LifeService.OnPartyWiped = Signal.new() -- (lastPlayer: Player?)
LifeService.OnPlayerRevived = Signal.new() -- (player)

LifeService.Signals = {
	-- (player) -- TeleportPlayerToLobby has ISSUED this player's lobby
	-- teleport (TeleportAsync returned without throwing). Fires after
	-- the extraction sweep and never in Studio, where no teleport goes
	-- out. Anything that must only happen once the player is really on
	-- the way out (RunEscrowService banks the run escrow here) hangs off
	-- this, not off DungeonService.OnPlayerExtracted, which fires when
	-- the portal prompt is triggered, before the teleport is attempted.
	OnPlayerLeavingToLobby = Signal.new(),
}

--[ Private helpers ]--

-- The ONLY writer of the LivesData property: derives the snapshot from
-- _lives and publishes it. Reached through _setLives, never directly.
function LifeService._publishLives(self: typeof(LifeService))
	local snapshot = {}
	for userId, entry in self._lives do
		snapshot[userId] = { current = entry.current, max = entry.max }
	end
	self._livesProperty:Set(snapshot)
end

-- The ONLY writer of _lives. Every life change (seed / reset on a new
-- run, a life lost, a life granted, the revive's reset to 1, the leave)
-- lands here, so the table and its replicated mirror can never drift.
-- `current` = nil drops the entry (the player left). An existing entry
-- is updated in place, so a caller holding it reads the new count.
function LifeService._setLives(self: typeof(LifeService), player: Player, current: number?, max: number?)
	local userId = player.UserId
	if current == nil then
		self._lives[userId] = nil
	else
		local entry = self._lives[userId]
		local resolvedMax = max or (entry and entry.max) or current
		if entry then
			entry.current = current
			entry.max = resolvedMax
		else
			self._lives[userId] = { current = current, max = resolvedMax }
		end
	end
	self:_publishLives()
end

-- The ONLY writer of _deathState. nil clears the entry (revived, or
-- left); an entry already stored may be passed back after its fields
-- changed (the downed -> dead stamp) to republish it.
function LifeService._setDeathState(self: typeof(LifeService), player: Player, entry: DeathEntry?)
	if entry then
		self._deathState[player.UserId] = entry
	else
		self._deathState[player.UserId] = nil
	end
	self:_publishDeathState()
end

-- The ONLY writer of the DeathState property: derives the wire shape every
-- client reader (LifeController, TombstoneController, the Game Over
-- screen) sees from _deathState. diedAtClock stays server-side: it is an
-- os.clock() race token, meaningless on another machine. Reached through
-- _setDeathState, never directly.
function LifeService._publishDeathState(self: typeof(LifeService))
	local snapshot = {}
	for userId, entry in self._deathState do
		snapshot[userId] = {
			phase = entry.phase,
			diedAtServerTime = entry.diedAtServerTime,
			windowStartsAtServerTime = entry.windowStartsAtServerTime,
			windowEndsAtServerTime = entry.windowEndsAtServerTime,
			fullyDiedAtServerTime = entry.fullyDiedAtServerTime,
			deathPosition = entry.deathPosition,
			player = Players:GetPlayerByUserId(userId),
		}
	end
	self._deathStateProperty:Set(snapshot)
end

-- Lays the downed `character` down where it is (see THE DOWNED BODY): any
-- ragdoll and knockback the killing hit just added are undone, the root is
-- put on the floor under it, upright, and anchored, and the death plays.
function LifeService._layBodyDown(self: typeof(LifeService), character: Model)
	if self._downedBodies[character] then
		return
	end
	local root = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not root or not root:IsA("BasePart") or not humanoid then
		return
	end

	RagdollService:Unragdoll(character)
	for _, child in root:GetChildren() do
		if child:IsA("BodyVelocity") then
			child:Destroy()
		end
	end

	-- The MAP's floor only: the default filter counts everything but mobs
	-- as floor, the body's own legs included, which left it standing on
	-- its own feet, a few studs up in the air (2026-11-28).
	local floor = snapToGround(root.Position, { maxDistance = DEATH_FLOOR_REACH, mapOnly = true })
	local look = root.CFrame.LookVector * HORIZONTAL
	if look.Magnitude < 0.1 then
		look = -Vector3.zAxis
	end
	local legs = if humanoid.RigType == Enum.HumanoidRigType.R6 then R6_LEG_STUDS else humanoid.HipHeight
	local rootHeight = legs + root.Size.Y / 2
	local standAt = if floor then floor + Vector3.new(0, rootHeight, 0) else root.Position
	local stand = CFrame.lookAt(standAt, standAt + look.Unit)

	root.AssemblyLinearVelocity = Vector3.zero
	root.AssemblyAngularVelocity = Vector3.zero
	root.Anchored = true
	root.CFrame = stand
	local body: DownedBody = { stand = stand, track = nil }
	self._downedBodies[character] = body

	-- No animation to play: the body tips onto its back, on every client
	-- (see THE DOWNED BODY).
	local function tip()
		local lieAt = Vector3.new(standAt.X, standAt.Y - rootHeight + DEATH_LIE_HEIGHT, standAt.Z)
		local lie = CFrame.lookAt(lieAt, lieAt + look.Unit) * CFrame.Angles(math.rad(90), 0, 0)
		character:SetAttribute(DOWNED_STAND_ATTRIBUTE, stand)
		character:SetAttribute(DOWNED_LIE_ATTRIBUTE, lie)
	end

	local animator = humanoid:FindFirstChildOfClass("Animator")
	if not animator then
		tip()
		return
	end
	local animations = ReplicatedStorage.GameAssets:FindFirstChild("Animations")
	local authored = animations and animations:FindFirstChild(DEATH_ANIMATION_NAME)
	local animation: Animation
	local speed = 1
	if authored and authored:IsA("Animation") then
		animation = authored
	else
		animation = Instance.new("Animation")
		animation.AnimationId = DEATH_ANIMATION_FALLBACK_ID
		speed = DEATH_ANIMATION_FALLBACK_SPEED
	end
	local track = animator:LoadAnimation(animation)
	track.Looped = false
	track.Priority = Enum.AnimationPriority.Action4
	track:Play(0.1)
	track:AdjustSpeed(speed)
	body.track = track
	-- Held on its last frame.
	task.spawn(function()
		local waited = 0
		while track.Length <= 0 and waited < DEATH_ANIMATION_LOAD_SECONDS do
			waited += task.wait()
		end
		if track.Length <= 0 then
			-- It never loaded: the tip stands in.
			if self._downedBodies[character] == body then
				track:Stop(0)
				body.track = nil
				tip()
			end
			return
		end
		while track.IsPlaying and track.TimePosition < track.Length - DEATH_FREEZE_MARGIN do
			task.wait()
		end
		if self._downedBodies[character] == body then
			track:AdjustSpeed(0)
		end
	end)
end

-- Stands a laid-down `character` back up for a revive: its death pose is
-- dropped and the root is upright where it stood, free to move again.
function LifeService._standBodyUp(self: typeof(LifeService), character: Model)
	local body = self._downedBodies[character]
	if not body then
		return
	end
	self._downedBodies[character] = nil
	-- The clients stand the body back up where it stood as this clears.
	character:SetAttribute(DOWNED_LIE_ATTRIBUTE, nil)
	if body.track then
		body.track:Stop(0.2)
	end
	local root = character:FindFirstChild("HumanoidRootPart")
	if root and root:IsA("BasePart") then
		root.CFrame = body.stand
		root.Anchored = false
	end
end

-- True iff every connected player is FULLY dead (phase "dead"). A downed
-- player still counts as in the fight: their window may end in a revive.
-- `excluding` leaves one player out -- the one mid PlayerRemoving, who is
-- still in Players:GetPlayers() while the handlers run. Returns false on
-- an empty server so a teleport never fires when nobody's even here.
function LifeService._areAllPlayersDead(self: typeof(LifeService), excluding: Player?): boolean
	local counted = 0
	for _, player in Players:GetPlayers() do
		if player == excluding then
			continue
		end
		counted += 1
		local entry = self._deathState[player.UserId]
		if not entry or entry.phase ~= "dead" then
			return false
		end
	end
	return counted > 0
end

-- Fires OnTeleportToLobby (clients dismiss spectate / fade / cinematic UI),
-- waits a short grace period, then TeleportAsyncs every player to the lobby
-- place. pcall'd because TeleportService throws if the place isn't published
-- or the studio session isn't set up for cross-place teleport — we want a
-- warn, not a crashed service.
--
-- Public so other services (DungeonService on Boss defeat, etc.) can drive
-- the lobby teleport without duplicating the OnTeleportToLobby fire +
-- TeleportAsync + pcall scaffolding. The party-wipe path that originally
-- owned this method now goes through the public name too.
function LifeService.TeleportAllToLobby(_self: typeof(LifeService))
	local players = Players:GetPlayers()

	if #players == 0 then
		return
	end

	PlayerNetwork.TeleportToLobby.FireAll()

	-- Re-fetch in case anyone left during the grace window. TeleportAsync
	-- on an empty list throws.
	players = Players:GetPlayers()
	if #players == 0 then
		return
	end

	local ok, err = pcall(function()
		TeleportService:TeleportAsync(Constants.LOBBY_PLACE_ID, players)
	end)
	if not ok then
		warn(("[LifeService] Lobby teleport failed: %s"):format(tostring(err)))
	end
end

-- ONE player to the lobby place -- the run-loop ExitPortal (extraction).
-- The rest of the server keeps running. Cues the client's Swirl sweep
-- FIRST and holds for its length (ScreenSweepData) so the teleport lands
-- under black, then fires the same OnTeleportToLobby cue and teleports.
-- Returns true if the teleport was ISSUED (Studio can't teleport at all, so
-- callers must be able to tell and not strand the player). YIELDS for the
-- sweep hold; the ExitPortal prompt handler that calls it has its own
-- coroutine. A second call inside the hold returns true at once.
-- Signals.OnPlayerLeavingToLobby fires only on the true path, right after
-- TeleportAsync went out.
function LifeService.TeleportPlayerToLobby(self: typeof(LifeService), player: Player): boolean
	if not player or not player.Parent then
		return false
	end
	if extractionPending[player] then
		return true
	end
	extractionPending[player] = true
	PlayerNetwork.ExtractionSweep.Fire(player)
	task.wait(ScreenSweepData.SweepSeconds + ScreenSweepData.ExtractionTeleportPadSeconds)
	extractionPending[player] = nil
	if not player.Parent then
		return false
	end
	if RunService:IsStudio() then
		warn(
			("[LifeService] Studio: lobby teleport for %s skipped (TeleportAsync is unavailable in Studio)"):format(
				player.Name
			)
		)
		return false
	end
	PlayerNetwork.TeleportToLobby.Fire(player)
	local ok, err = pcall(function()
		TeleportService:TeleportAsync(Constants.LOBBY_PLACE_ID, { player })
	end)
	if not ok then
		warn(("[LifeService] Lobby teleport failed for %s: %s"):format(player.Name, tostring(err)))
		return false
	end
	self.Signals.OnPlayerLeavingToLobby:Fire(player)
	return true
end

-- Schedules the all-dead lobby teleport. Token-stamped so:
--   1. A re-schedule (another wipe evaluation while one is pending)
--      supersedes the old token, leaving the prior callback to abort
--      harmlessly
--   2. The "are still all dead?" re-check at fire time handles the rare race
--      where a player joins mid-window (joiners aren't in death state, so
--      _areAllPlayersDead returns false → teleport aborts)
function LifeService._scheduleLobbyTeleport(self: typeof(LifeService))
	local token = {}
	self._lobbyTeleportToken = token

	task.delay(ALL_DEAD_TELEPORT_DELAY, function()
		if self._lobbyTeleportToken ~= token then
			return -- cancelled by revive or superseded by re-schedule
		end
		if not self:_areAllPlayersDead() then
			return -- party-wipe condition no longer holds (rare: late joiner)
		end
		self._lobbyTeleportToken = nil
		self:TeleportAllToLobby()
	end)
end

-- The run is over: every connected player is fully dead. `lastPlayer` is
-- the one whose window just closed, or nil when a leaver completed the
-- wipe. Broadcasts GameOver, fires OnPartyWiped and schedules the
-- teleport. Re-entrant only after a revive cleared _isGameOver.
function LifeService._onPartyWiped(self: typeof(LifeService), lastPlayer: Player?)
	self._isGameOver = true
	PlayerNetwork.GameOver.FireAll()
	self.OnPartyWiped:Fire(lastPlayer)
	Log.debug(
		("[LifeService] Party wipe (%s) — lobby teleport scheduled in %.2fs"):format(
			if lastPlayer then lastPlayer.Name .. " was the last" else "last player left",
			ALL_DEAD_TELEPORT_DELAY
		)
	)
	self:_scheduleLobbyTeleport()
end

-- DOWNED -> DEAD. The window expired (or was never going to be answered:
-- see the leave path) with no revive. Stamps the phase, tells everyone,
-- and evaluates the wipe. Everything that treats the player as gone for
-- good hangs off the signals fired here.
function LifeService._finalizeDeath(self: typeof(LifeService), player: Player)
	local userId = player.UserId
	local entry = self._deathState[userId]
	if not entry or entry.phase ~= "downed" then
		return
	end

	self._deathWindowTokens[userId] = nil
	entry.phase = "dead"
	entry.fullyDiedAtServerTime = workspace:GetServerTimeNow()
	local deadCharacter = player.Character
	if deadCharacter then
		deadCharacter:SetAttribute(Attributes.Downed, false)
		-- The gear spills, and the gravestone rises, where the body lies.
		local deadRoot = deadCharacter:FindFirstChild("HumanoidRootPart")
		if deadRoot and deadRoot:IsA("BasePart") then
			entry.deathPosition = deadRoot.Position
		end
	end
	-- The client fades the body now. It stays laid down under the fade; a
	-- revive is what stands it back up.
	self:_setDeathState(player, entry)

	local isWipe = self:_areAllPlayersDead()
	if isWipe then
		self._isGameOver = true
	end

	-- isWipe rides the server signal: RunEscrowService spills the run gear
	-- on every full death and discards every escrow on a wipe, in that
	-- order.
	self.OnPlayerFullyDied:Fire(player, isWipe)
	PlayerNetwork.PlayerFullyDied.FireAll({ UserId = userId, IsWipe = isWipe })

	Log.debug(("[LifeService] %s fully died — spectate engaged"):format(player.Name))

	if isWipe then
		self:_onPartyWiped(player)
	end
end

--[ Public API ]--

-- Seeds (or resets) a player's lives to `max`. Called by DungeonService on
-- dungeon generation, and by OnPlayerAdded for late-joiners. Idempotent.
function LifeService.InitializePlayer(self: typeof(LifeService), player: Player, max: number)
	self:_setLives(player, max, max)
end

-- An undying player is never downed: a lethal hit restores them instead
-- and fires OnUndyingSaved. The first-run tutorial (TutorialService).
function LifeService.SetUndying(self: typeof(LifeService), player: Player, undying: boolean)
	self._undying[player] = if undying then true else nil
end

-- Returns (current, max). Both zero if the player isn't registered yet.
function LifeService.GetLives(self: typeof(LifeService), player: Player): (number, number)
	local entry = self._lives[player.UserId]
	if not entry then
		return 0, 0
	end
	return entry.current, entry.max
end

-- True in EITHER death phase (downed or fully dead): the player cannot act.
function LifeService.IsDeathState(self: typeof(LifeService), player: Player): boolean
	return self._deathState[player.UserId] ~= nil
end

-- True only while the revive window is open.
function LifeService.IsDowned(self: typeof(LifeService), player: Player): boolean
	local entry = self._deathState[player.UserId]
	return entry ~= nil and entry.phase == "downed"
end

-- True only once the window closed with no revive (phase "dead").
function LifeService.IsFullyDead(self: typeof(LifeService), player: Player): boolean
	local entry = self._deathState[player.UserId]
	return entry ~= nil and entry.phase == "dead"
end

-- Connected players who are still IN the run: alive or downed. A downed
-- player may yet buy a revive, so they count; a fully dead one does not.
-- `excluding` leaves out a player mid PlayerRemoving (still listed by
-- Players:GetPlayers() while its handlers run). EnemyScalingService's
-- multiplier is built on this.
function LifeService.GetActivePlayerCount(self: typeof(LifeService), excluding: Player?): number
	local count = 0
	for _, player in Players:GetPlayers() do
		if player == excluding then
			continue
		end
		if self:IsFullyDead(player) then
			continue
		end
		-- A player who EXTRACTED is out of the run (2026-12-14), even while
		-- their summary is still open: the dungeon scales to who is left.
		local dungeonService = Blitz.OptionalService("DungeonService")
		if dungeonService and dungeonService:IsPlayerExtracted(player) then
			continue
		end
		count += 1
	end
	return count
end

-- Where the player's HumanoidRootPart was when they went down, for
-- callers that need the corpse's spot after the character is gone
-- (RunEscrowService spills run gear there). While downed it is where
-- the player fell; once fully dead, where the ragdoll came to rest. nil when not
-- in the death state, or when no root part could be read at the time.
function LifeService.GetDeathPosition(self: typeof(LifeService), player: Player): Vector3?
	local state = self._deathState[player.UserId]
	if not state or state.deathPosition == Vector3.zero then
		return nil
	end
	return state.deathPosition
end

-- Called by DamageService when damage would have killed the player.
-- Decrements lives and either restores HP in place (lives left) or
-- DOWNS the player (no lives left): the revive window opens here, and
-- _finalizeDeath closes it.
-- One character's watch (see the NATIVE deaths constants): a void scan
-- on a slow tick, and Humanoid.Died. Ends with the character.
function LifeService._watchCharacter(self: typeof(LifeService), player: Player, character: Model)
	task.spawn(function()
		local humanoid = character:WaitForChild("Humanoid", 10)
		local root = character:WaitForChild("HumanoidRootPart", 10)
		if not humanoid or not humanoid:IsA("Humanoid") or not root or not root:IsA("BasePart") then
			return
		end

		local handled = false
		local lastGround: CFrame? = nil
		local diedConnection = humanoid.Died:Connect(function()
			if handled then
				return
			end
			handled = true
			self:_onNativeDeath(player, character, "Humanoid.Died", nil)
		end)

		local voidY = workspace.FallenPartsDestroyHeight + VOID_CATCH_MARGIN
		while not handled and character.Parent and humanoid.Parent and root.Parent do
			if root.Position.Y < voidY then
				if self:IsDeathState(player) then
					-- A downed body below the map: back onto the last
					-- ground it stood on, and keep watching.
					root.AssemblyLinearVelocity = Vector3.zero
					if lastGround then
						character:PivotTo(lastGround + VOID_RETURN_LIFT)
					end
				else
					handled = true
					self:_onNativeDeath(player, character, "void", lastGround)
					break
				end
			end
			if humanoid.Health > 0 and humanoid.FloorMaterial ~= Enum.Material.Air then
				lastGround = root.CFrame
			end
			task.wait(VOID_SCAN_SECONDS)
		end
		diedConnection:Disconnect()
	end)
end

-- A death the life system did not deal (see the NATIVE deaths
-- constants): routed into the ordinary life loss so a life is spent and
-- the downed / dead phases happen exactly as for a lethal hit. A void
-- fall first puts the body back on the last ground it stood on, so the
-- heal (lives left) or the downed body (none) is somewhere the party
-- can reach.
function LifeService._onNativeDeath(
	self: typeof(LifeService),
	player: Player,
	character: Model,
	reason: string,
	lastGround: CFrame?
)
	if not player.Parent or self:IsDeathState(player) then
		return
	end
	warn(("[LifeService] Native death for %s (%s): routing through the life system"):format(player.Name, reason))
	if reason == "void" then
		local root = character:FindFirstChild("HumanoidRootPart")
		if root and root:IsA("BasePart") then
			root.AssemblyLinearVelocity = Vector3.zero
		end
		if lastGround then
			character:PivotTo(lastGround + VOID_RETURN_LIFT)
		else
			local spawnPoint = workspace:FindFirstChild("IgnoreInstances")
			spawnPoint = spawnPoint and spawnPoint:FindFirstChild("DungeonSpawnPoint")
			if spawnPoint and spawnPoint:IsA("BasePart") then
				character:PivotTo(spawnPoint.CFrame + VOID_RETURN_LIFT)
			end
		end
	end
	self:LoseLife(player)
end

-- `_fromPosition`: where the killer stood. Unused since 2026-11-28 (it
-- aimed the downed ragdoll's push; the body is anchored now), kept so the
-- callers need no change.
function LifeService.LoseLife(self: typeof(LifeService), player: Player, _fromPosition: Vector3?)
	local userId = player.UserId
	local entry = self._lives[userId]
	if not entry then
		warn(("[LifeService] LoseLife called for unregistered player %s"):format(player.Name))
		return
	end

	-- Already down — don't double-decrement on lingering hits.
	if self._deathState[userId] then
		return
	end

	-- Undying (the first-run tutorial): back to full health, no life spent.
	if self._undying[player] then
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if humanoid then
			humanoid.Health = humanoid.MaxHealth
		end
		if character then
			InvulnerabilityService:ApplyTo(character, POST_LIFE_LOSS_INVULN_SECONDS, "Combat")
		end
		self.OnUndyingSaved:Fire(player)
		return
	end

	self:_setLives(player, math.max(entry.current - 1, 0), entry.max)

	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")

	if entry.current > 0 then
		local head = character and character:FindFirstChild("Head") :: BasePart?
		if TextIndicatorService and head then
			if entry.current == 1 then
				TextIndicatorService:ShowIndicator(player, head, "Last Life!", Color3.fromRGB(255, 74, 74))
			else
				TextIndicatorService:ShowIndicator(player, head, "Death Defied!", Color3.fromRGB(85, 255, 127))
			end
		end

		-- Still has lives — full HP restore + brief i-frames.
		if humanoid then
			humanoid.Health = humanoid.MaxHealth
		end

		-- ApplyTo itself no-ops on a nil character; the guard only narrows the type.
		if character then
			-- "Combat": earned in play, so the white highlight shows.
			InvulnerabilityService:ApplyTo(character, POST_LIFE_LOSS_INVULN_SECONDS, "Combat")
		end

		self.OnLifeLost:Fire(player)
		PlayerNetwork.LifeLost.FireAll(userId)
		Log.debug(("[LifeService] %s lost a life. Remaining: %d/%d"):format(player.Name, entry.current, entry.max))
		return
	end

	-- Out of lives: DOWNED. Attributes.Death=true and the body going down
	-- happen now; it lies where it fell, fully visible, and nothing is
	-- spilled or discarded until the window closes without a revive.
	if character then
		character:SetAttribute(Attributes.Death, true)
		character:SetAttribute(Attributes.Downed, true)
	end

	local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	local deathPosition = (hrp and hrp.Position) or Vector3.zero

	local deathClock = os.clock()
	local now = workspace:GetServerTimeNow()
	local deathEntry: DeathEntry = {
		phase = "downed",
		diedAtClock = deathClock,
		diedAtServerTime = now,
		windowStartsAtServerTime = now + DEATH_WINDOW_LEAD_SECONDS,
		windowEndsAtServerTime = now + DEATH_WINDOW_LEAD_SECONDS + DEATH_WINDOW_SECONDS,
		fullyDiedAtServerTime = nil,
		deathPosition = deathPosition,
	}
	self:_setDeathState(player, deathEntry)

	self.OnPlayerDied:Fire(player)
	PlayerNetwork.PlayerDied.FireAll(userId)

	if character then
		-- Anchored where it fell, playing its death (_layBodyDown). The
		-- killing hit's own knockdown ragdoll is undone there, and
		-- DamageService never ragdolls a character with Death set.
		self:_layBodyDown(character)

		-- The party learns of the fall at once: the teammate is on the
		-- floor either way, and a revive gets its own notification.
		for _, playerIndex in pairs(Players:GetPlayers()) do
			if player == playerIndex then
				continue
			end

			UserNotificationService:RequestUserNotification(playerIndex, {
				titleText = "Game Over",
				titleTextFont = Enum.Font.SourceSansBold,
				titleTextColor3 = NotificationColors.Error,
				titleTextTransparency = 0,

				text = player.Name .. " was claimed by the Spire.",
				textFont = Enum.Font.SourceSansBold,
				textColor3 = Color3.fromRGB(255, 255, 255),
				textTransparency = 0,
			})
		end

		local head = character:FindFirstChild("Head") :: BasePart?
		if TextIndicatorService and head then
			TextIndicatorService:ShowIndicator(player, head, "Game Over!", Color3.fromRGB(247, 67, 67))
		end
	end

	-- The window. Its token is cleared by a revive (Revive) or a leave
	-- (OnPlayerRemoved), and the entry identity is re-checked so a
	-- revive-then-down-again inside one window cannot close the new one.
	local windowToken = {}
	self._deathWindowTokens[userId] = windowToken
	-- The paid revive is on offer for this downing: the funnel's first step.
	if player:GetAttribute(Attributes.PaidReviveUsed) ~= true then
		local funnelSession = string.format("%d:%d", userId, os.time())
		self._reviveFunnelSessions[userId] = funnelSession
		AnalyticsService:Funnel(player, REVIVE_FUNNEL_NAME, funnelSession, 1, "Downed")
	else
		self._reviveFunnelSessions[userId] = nil
	end
	-- Lead + window: the timer must land on the same beat the replicated
	-- windowEndsAtServerTime names, or the server closes the window while
	-- the client's bar still shows time left.
	task.delay(DEATH_WINDOW_LEAD_SECONDS + DEATH_WINDOW_SECONDS, function()
		-- A revive prompt still open (or bought, its receipt not yet in):
		-- the death waits at zero (A HELD PROMPT).
		while true do
			local openSince = self._revivePromptOpenSince[userId]
			if not openSince or os.clock() - openSince >= REVIVE_PROMPT_HOLD_MAX_SECONDS then
				break
			end
			if self._deathWindowTokens[userId] ~= windowToken then
				return
			end
			task.wait(REVIVE_PROMPT_POLL_SECONDS)
		end
		self._revivePromptOpenSince[userId] = nil
		if self._deathWindowTokens[userId] ~= windowToken then
			return
		end
		if self._deathState[userId] ~= deathEntry then
			return
		end
		self:_finalizeDeath(player)
	end)

	Log.debug(("[LifeService] %s is downed — %.0fs to revive"):format(player.Name, DEATH_WINDOW_SECONDS))
end

-- Increments lives, capped at max. Use for relic/event grants.
function LifeService.AddLife(self: typeof(LifeService), player: Player)
	local entry = self._lives[player.UserId]
	if not entry then
		return
	end
	self:_setLives(player, math.min(entry.current + 1, entry.max), entry.max)
end

-- Revive, in EITHER phase. Sequence: fade to black, the body stands up
-- (_standBodyUp), (fully dead only) teleport to the spectated party's
-- current room, restore health, fade back, invuln windows, clear death
-- state, lives back to 1. A DOWNED player stands up IN PLACE: the body is
-- right there and nothing spilled, so there is nothing to teleport to or
-- recover. ProcessReceipt and the /revive debug command call this.
--
-- Escrow note: a fully dead player's run gear already spilled out of the
-- corpse (RunEscrowService). Revive does NOT restore it -- you buy your
-- way back to your feet, then walk over and pick it up.
--
-- Re-entrancy: the sequence yields (fade + cutscene), so a second call
-- while one is running -- a duplicate receipt, a receipt racing /revive
-- -- is a no-op; the latch is cleared when the sequence ends.
function LifeService.Revive(self: typeof(LifeService), player: Player)
	local userId = player.UserId
	local entry = self._deathState[userId]
	if not entry then
		return
	end
	if self._reviving[userId] then
		return
	end
	self._reviving[userId] = true
	local wasDowned = entry.phase == "downed"
	-- The pulse stops the moment the revive is committed, before the fade.
	if player.Character then
		player.Character:SetAttribute(Attributes.Downed, false)
	end
	Log.debug(("[LifeService] %s revive sequence starting (%s)"):format(player.Name, entry.phase))

	-- Close the revive window (no expiry may land mid-sequence), cancel a
	-- pending all-dead lobby teleport and clear Game Over if the wipe
	-- screen already went up -- a revive un-wipes the party.
	self._deathWindowTokens[userId] = nil
	self._revivePromptOpenSince[userId] = nil
	self._lobbyTeleportToken = nil

	self._isGameOver = false

	PlayerNetwork.RevivalFade.Fire(player, { Phase = "in", Duration = FADE_DURATION })

	for _, playerIndex in pairs(Players:GetPlayers()) do
		UserNotificationService:RequestUserNotification(playerIndex, {
			titleText = "Player Revive",
			titleTextFont = Enum.Font.SourceSansBold,
			titleTextColor3 = NotificationColors.Success,
			titleTextTransparency = 0,

			text = player.Name .. " has been revived!",
			textFont = Enum.Font.SourceSansBold,
			textColor3 = Color3.fromRGB(255, 255, 255),
			textTransparency = 0,
		})
	end

	task.wait(FADE_DURATION)

	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")

	if character then
		self:_standBodyUp(character)
		RagdollService:Unragdoll(character)
	end

	-- WHERE THEY COME BACK (2026-12-08). Where they fell, downed or fully
	-- dead, while the party is still in that room: the aim starts over the
	-- body. Only a fully dead player whose party has MOVED ON (a living
	-- teammate in a later room) is taken to the party's newest room, its
	-- centre. Either way the aim below moves them round that room before
	-- they land.
	local reviveRoom, movedOn = self:_reviveRoomModel(player, wasDowned)
	if movedOn and character and reviveRoom then
		local anchor = if reviveRoom.PrimaryPart
			then reviveRoom.PrimaryPart.Position
			else reviveRoom:GetPivot().Position
		character:PivotTo(CFrame.new(anchor + Vector3.new(0, 5, 0)))
	end

	if humanoid then
		humanoid.Health = humanoid.MaxHealth * REVIVE_HEALTH_FRACTION
	end

	PlayerNetwork.RevivalFade.Fire(player, { Phase = "out", Duration = FADE_DURATION })

	self.OnPlayerRevived:Fire(player)
	PlayerNetwork.PlayerRevived.FireAll(userId)

	-- THE REVIVE SEQUENCE (2026-12-03; a 0.5 s stand-up before). Out of the
	-- black fade, where the body now stands:
	--   0 s    a green shockwave rolls out from the spot (the Earth Summoning
	--          Horn's ring, green and slowed: RelicGimmickFXController
	--          "ReviveWave", which also turns the reviving player's screen
	--          edges green), the Health Orb's heal flourish plays on them,
	--          and they are highlighted invulnerable;
	--   0.5 s  the perfect-dodge burst on the spot, and the body is gone (it
	--          is put into the landing's first frame, 25 studs up);
	--          then they AIM (2026-12-08): a green circle they steer round
	--          the room for up to REVIVE_AIM_SECONDS (_runReviveAim);
	--   +0.5 s they FALL IN on its centre, exactly as on joining the dungeon
	--          (LandingService.RunReviveLanding: its animation, impact burst,
	--          sound and control lock), and the landing hits everything in
	--          the circle (_reviveLandingHit).
	-- Nothing can be done until they have landed: the Death attribute holds
	-- the controls for the first half second and the landing's own lock for
	-- the rest. Invulnerable throughout, with the highlight, and for the
	-- usual grace after.
	local landingService = Blitz.OptionalService("LandingService")
	local sequenceSeconds = REVIVE_BURST_SECONDS + REVIVE_FALL_HOLD_SECONDS + REVIVE_FALL_SECONDS
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if character and root and root:IsA("BasePart") then
		-- Open until the sequence is over (the aim's length is the player's).
		local invulnerable = InvulnerabilityService:OpenWindow(character, "Combat")
		-- Closed once, by whichever comes first: the impact's timer or the
		-- fallback below.
		local invulnerableClosed = false
		local function closeInvulnerable()
			if not invulnerableClosed then
				invulnerableClosed = true
				InvulnerabilityService:CloseWindow(invulnerable)
			end
		end
		local floor = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
		RelicNetwork.GimmickEffect.FireAll({
			Kind = REVIVE_WAVE_KIND,
			Caster = player,
			Target = nil,
			From = floor,
			To = floor,
			Radius = REVIVE_WAVE_RADIUS_STUDS,
			Duration = sequenceSeconds,
			StartTime = workspace:GetServerTimeNow(),
		})
		local dropService = Blitz.OptionalService("DropService")
		if dropService then
			dropService:PlayOrbPickupVFX(player, REVIVE_HEAL_DROP_TYPE)
		end

		task.wait(REVIVE_BURST_SECONDS)
		if character.Parent and root.Parent then
			-- THE PLAYER'S OWN PERFECT-DODGE BURST, by the event that plays it
			-- on a real perfect dodge (RelicController: the same prefab, size,
			-- counts and blink of the body), so it cannot differ from one.
			RelicNetwork.PerfectDodgeBurst.FireAll(player)
			-- A little dust off the floor under it: they have jumped.
			emitVFXPart(REVIVE_DUST_VFX, root.CFrame, nil, {
				GroundSnapDistance = REVIVE_DUST_SNAP_STUDS,
				Scale = REVIVE_DUST_SCALE,
			})
		end
		if landingService then
			-- After an aim the drop is at once (2026-12-08: a 0.5 s hold
			-- read as dead air after the circle went).
			local hold = if reviveRoom then 0 else REVIVE_FALL_HOLD_SECONDS
			landingService:RunReviveLanding(player, hold, function()
				if reviveRoom then
					self:_runReviveAim(player, root)
				end
			end, function()
				-- ON THE GROUND (2026-12-08, the user's call): mobs may target
				-- them from the impact (Death clears now, not at the landing's
				-- end), and the invulnerability runs POST_LIFE_LOSS_INVULN_SECONDS
				-- from here.
				if character.Parent then
					character:SetAttribute(Attributes.Death, false)
				end
				task.delay(POST_LIFE_LOSS_INVULN_SECONDS, closeInvulnerable)
				self:_reviveLandingHit(player)
			end)
			-- The aim left the root anchored for the drop, as the join holds
			-- its root still while the animation brings the body down.
			if root.Parent then
				root.Anchored = false
			end
		else
			task.wait(REVIVE_FALL_HOLD_SECONDS)
		end
		-- No impact (no landing service, or the body went): from now.
		task.delay(POST_LIFE_LOSS_INVULN_SECONDS, closeInvulnerable)
	else
		task.wait(REVIVE_CUTSCENE_DURATION)
	end

	if character then
		character:SetAttribute(Attributes.Death, false)
	end

	local lives = self._lives[userId]
	if lives then
		-- Stand up at lives = 1. Next death = same flow.
		self:_setLives(player, 1, lives.max)
	end

	-- Only clear the entry this revive started on: a leave during the
	-- cutscene already removed it, and must not have a stale write undone.
	if self._deathState[userId] == entry then
		self:_setDeathState(player, nil)
	end

	self._reviving[userId] = nil
	Log.debug(("[LifeService] %s revived. Lives reset to 1."):format(player.Name))
end

-- The room a revive lands in, and whether the party MOVED ON without the
-- player (true: they are taken there). Downed, or the party still in their
-- room: the one they fell in (their own room cursor). Fully dead with a
-- living teammate in a later room: the furthest room any has reached, and
-- the player's cursor moves up to it. Cursor 0 is the start room. nil
-- without a dungeon.
function LifeService._reviveRoomModel(self: typeof(LifeService), player: Player, wasDowned: boolean): (Model?, boolean)
	local dungeonService = Blitz.OptionalService("DungeonService")
	if not dungeonService then
		return nil, false
	end
	local dungeon = dungeonService:GetActiveDungeon()
	if not dungeon then
		return nil, false
	end
	local function cursorOf(who: Player): number
		local room = dungeonService:GetPlayerRoom(who)
		return if room then (table.find(dungeon.rooms, room) or 0) else 0
	end
	local own = cursorOf(player)
	local index = own
	if not wasDowned then
		local furthest: number? = nil
		for _, other in Players:GetPlayers() do
			if other ~= player and self._deathState[other.UserId] == nil then
				local cursor = cursorOf(other)
				if not furthest or cursor > furthest then
					furthest = cursor
				end
			end
		end
		if furthest and furthest > own then
			index = furthest
			dungeonService:SetPlayerRoom(player, index)
		end
	end
	local room = dungeon.rooms[index]
	return (if room then room.model else dungeon.startModel), index ~= own
end

-- A point flattened onto the aim's floor height.
local function flatToAim(aim: ReviveAim, point: Vector3): Vector3
	return Vector3.new(point.X, aim.floorY, point.Z)
end

-- The floor at `point` for an aim: within REVIVE_AIM_MAX_STEP of the
-- floor the aim began on, or nil (over a pit, under a ledge).
local function aimFloor(aim: ReviveAim, point: Vector3): Vector3?
	local probe = Vector3.new(point.X, aim.floorY + REVIVE_AIM_PROBE_HEIGHT, point.Z)
	local floor = snapToGround(probe, { mapOnly = true, maxDistance = REVIVE_AIM_PROBE_HEIGHT * 2 })
	if floor and math.abs(floor.Y - aim.floorY) <= REVIVE_AIM_MAX_STEP then
		return floor
	end
	return nil
end

-- A centre from the aiming client: kept if it is over a floor, or dropped
-- (the last good one stands).
function LifeService._acceptAimPoint(self: typeof(LifeService), player: Player, point: any, confirm: boolean)
	local aim = self._reviveAims[player]
	if not aim or typeof(point) ~= "Vector3" then
		return
	end
	local flat = flatToAim(aim, point)
	if aimFloor(aim, flat) then
		aim.last = flat
	end
	-- Their click, tap or timer: they drop now.
	if confirm then
		aim.confirmed = true
	end
end

-- THE REVIVE AIM (see REVIVE_AIM_SECONDS). The body is already posed out
-- of sight (the landing's first frame); the root is held where it is while
-- the player steers, then put on the circle's centre for the fall.
function LifeService._runReviveAim(self: typeof(LifeService), player: Player, root: BasePart)
	local character = root.Parent
	if not character then
		return
	end
	local floor = snapToGround(root.Position) or (root.Position - Vector3.new(0, 3, 0))
	-- STANDING height (2026-12-09): it was the root's height above the floor
	-- where it was, which on a body knocked down or slumped is low, so the
	-- landing put the legs in the floor until the humanoid stood back up
	-- on release (a split-second clip into the ground).
	-- R15: HipHeight under the root. R6 (HipHeight 0): the root's half
	-- and a leg, 3 studs on the standard rig.
	local humanoid = (character :: Instance):FindFirstChildOfClass("Humanoid")
	local leg = (character :: Instance):FindFirstChild("Left Leg")
	local rootLift = root.Position.Y - floor.Y
	if humanoid and humanoid.HipHeight > 0 then
		rootLift = humanoid.HipHeight + root.Size.Y / 2
	elseif leg and leg:IsA("BasePart") then
		rootLift = root.Size.Y / 2 + leg.Size.Y
	end
	local aim: ReviveAim = {
		floorY = floor.Y,
		startedAt = os.clock(),
		last = Vector3.zero,
		confirmed = false,
	}
	aim.last = flatToAim(aim, floor)
	local start = aim.last

	-- Held still: the client gets its movement input back to steer with.
	-- Hidden from everyone until the drop (REVIVE_AIMING_ATTRIBUTE).
	root.Anchored = true
	character:SetAttribute(REVIVE_AIMING_ATTRIBUTE, true)
	-- Seen again as the fall starts, which is at once after the aim.
	local function showAtDrop()
		if character.Parent then
			character:SetAttribute(REVIVE_AIMING_ATTRIBUTE, nil)
		end
	end
	self._reviveAims[player] = aim
	DungeonNetwork.ReviveAimStart.Fire(player, {
		Center = start,
		Seconds = REVIVE_AIM_SECONDS,
		Radius = REVIVE_LANDING_RADIUS,
	})
	local deadline = os.clock() + REVIVE_AIM_SECONDS + REVIVE_AIM_GRACE
	while os.clock() < deadline and not aim.confirmed and root.Parent and player.Parent do
		RunService.Heartbeat:Wait()
	end
	self._reviveAims[player] = nil
	if player.Parent then
		DungeonNetwork.ReviveAimEnd.Fire(player)
	end
	showAtDrop()
	if not root.Parent then
		return
	end

	local landing = aimFloor(aim, aim.last) or start
	local facing = root.CFrame.Rotation
	root.CFrame = CFrame.new(landing + Vector3.new(0, rootLift, 0)) * facing
	root.AssemblyLinearVelocity = Vector3.zero
	-- Still anchored: the landing's drop plays on a root held in place (as
	-- the join's does); the caller lets go once it has landed.
end

-- The revive landing's hit (see REVIVE_LANDING_DAMAGE), on the floor under
-- the player as they touch down.
function LifeService._reviveLandingHit(_self: typeof(LifeService), player: Player)
	local character = player.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then
		return
	end
	local centre = snapToGround(root.Position) or root.Position
	local damage = math.round(REVIVE_LANDING_DAMAGE * getRelicLevel(player))
	local damageService = Blitz.OptionalService("DamageService")
	local mobSimService = Blitz.OptionalService("MobSimService")
	local push = REVIVE_LANDING_KNOCKBACK_SCALE
		* (if damageService then damageService:GetMeleeKnockbackStuds(player) else 3)
	forEachEnemyInRadius(centre, REVIVE_LANDING_RADIUS, function(model: Model, humanoid: Humanoid)
		if damageService then
			damageService:TakeDamage(player, humanoid, damage, false, false, false, true)
		end
		if mobSimService and humanoid.Health > 0 and not isEncounterEnemy(model) then
			-- Slid smoothly away from the centre; a mob that cannot be carried
			-- (mid-attack) takes the plain push, which super armor refuses.
			local mobRoot = model:FindFirstChild("HumanoidRootPart")
			local away = if mobRoot and mobRoot:IsA("BasePart") then mobRoot.Position - centre else Vector3.zero
			away = Vector3.new(away.X, 0, away.Z)
			if away.Magnitude < 0.05 then
				away = root.CFrame.LookVector
			end
			if not mobSimService:Carry(model, away, push, REVIVE_LANDING_SLIDE_SPEED) then
				mobSimService:ApplyKnockback(model, centre, push, root.Position)
			end
		end
	end)
	-- Damaging, so it breaks what it covers.
	local breakable = ServerScriptService:FindFirstChild("Components")
	breakable = breakable and breakable:FindFirstChild("Breakable")
	if breakable and breakable:IsA("ModuleScript") then
		(require :: any)(breakable).HitInRadius(centre, REVIVE_LANDING_RADIUS, player)
	end
end

--[ Lifecycle ]--

function LifeService.Start(self: typeof(LifeService))
	DungeonNetwork.ReturnToLobby.On(function(player: Player)
		self:_onReturnToLobby(player)
	end)
	PlayerNetwork.PromptRevivePurchase.On(function(player: Player)
		self:_onPromptRevivePurchase(player)
	end)

	DungeonNetwork.ReviveAimUpdate.On(function(player: Player, point: Vector3)
		self:_acceptAimPoint(player, point, false)
	end)
	DungeonNetwork.ReviveAimConfirm.On(function(player: Player, point: Vector3)
		self:_acceptAimPoint(player, point, true)
	end)
	Players.PlayerRemoving:Connect(function(player: Player)
		self._reviveAims[player] = nil
		self._reviveFunnelSessions[player.UserId] = nil
	end)

	local dungeonService = Blitz.OptionalService("DungeonService")
	if dungeonService then
		dungeonService.Signals.OnDungeonGenerated:Connect(function(dungeon)
			-- Lives are PER RUN: seeded when the run's FIRST dungeon generates and
			-- carried across dungeons 2 / 3 -- a later dungeon must not refill them.
			if dungeonService:GetRunDungeonIndex() > 1 then
				return
			end
			local dungeonConfig = DungeonData[dungeon.id]
			local difficultyConfig = dungeonConfig and dungeonConfig.difficulties[dungeon.difficulty]
			local maxLives = (difficultyConfig and difficultyConfig.freeRevives) or DEFAULT_LIVES

			for _, player in Players:GetPlayers() do
				self:InitializePlayer(player, maxLives)
			end
		end)
	end

	PlayerEventService.OnPlayerAdded:Connect(function(player: Player)
		local maxLives = DEFAULT_LIVES
		local activeDungeonService = Blitz.OptionalService("DungeonService")
		if activeDungeonService then
			local active = activeDungeonService:GetActiveDungeon()
			if active then
				local dungeonConfig = DungeonData[active.id]
				local difficultyConfig = dungeonConfig and dungeonConfig.difficulties[active.difficulty]
				if difficultyConfig and difficultyConfig.freeRevives then
					maxLives = difficultyConfig.freeRevives
				end
			end
		end
		self:InitializePlayer(player, maxLives)
	end)

	-- Every character, for the deaths the life system did not deal (see
	-- the NATIVE deaths constants).
	PlayerEventService.OnCharacterAdded:Connect(function(player: Player, character: Model)
		self:_watchCharacter(player, character)
	end)
	for _, player in Players:GetPlayers() do
		if player.Character then
			self:_watchCharacter(player, player.Character)
		end
	end

	PlayerEventService.OnPlayerRemoved:Connect(function(player: Player)
		local userId = player.UserId
		self:_setLives(player, nil)
		self:_setDeathState(player, nil)
		self._deathWindowTokens[userId] = nil
		self._reviving[userId] = nil
		self._revivePromptOpenSince[userId] = nil

		-- The leaver may have been the last player not fully dead (alive,
		-- or downed with a window that will now never close): if everyone
		-- still here is fully dead, the run is over. The leaver is still
		-- in Players:GetPlayers() at this point, hence the exclusion.
		if not self._isGameOver and self:_areAllPlayersDead(player) then
			self:_onPartyWiped(nil)
		end
	end)

	-- A HELD PROMPT: closed unbought, the hold ends and the window's own
	-- timer (waiting on it) finalises the death at once if the bar ran
	-- out. Bought, the hold stays until the receipt revives them.
	MarketplaceService.PromptProductPurchaseFinished:Connect(
		function(userId: number, productId: number, isPurchased: boolean)
			if productId ~= REVIVE_PRODUCT_ID then
				return
			end
			if isPurchased then
				if self._revivePromptOpenSince[userId] then
					self._revivePromptOpenSince[userId] = os.clock()
				end
			else
				self._revivePromptOpenSince[userId] = nil
			end
		end
	)

	MarketplaceService.ProcessReceipt = function(receiptInfo)
		if receiptInfo.ProductId ~= REVIVE_PRODUCT_ID then
			return Enum.ProductPurchaseDecision.NotProcessedYet
		end

		local player = Players:GetPlayerByUserId(receiptInfo.PlayerId)
		if not player then
			return Enum.ProductPurchaseDecision.NotProcessedYet
		end

		-- Grant WITHOUT reviving if they somehow stood up already -- eating
		-- the robux on a no-op is worse than the refund dance, and Roblox
		-- retries NotProcessedYet receipts forever. Either death phase
		-- revives: only the PROMPT is gated on the window, a receipt that
		-- lands after it closed was still paid for.
		if not self:IsDeathState(player) then
			warn(("[LifeService] Revive receipt for %s but they're not in death state"):format(player.Name))
			return Enum.ProductPurchaseDecision.PurchaseGranted
		end

		self:Revive(player)
		-- ONCE PER RUN (2026-12-14): the paid revive is spent.
		player:SetAttribute(Attributes.PaidReviveUsed, true)
		-- This receipt never reaches PurchaseService, so its Robux and
		-- the funnel's last step are logged here.
		AnalyticsService:Custom(
			player,
			"RobuxSpent",
			tonumber(receiptInfo.CurrencySpent) or 0,
			{ tostring(receiptInfo.ProductId) }
		)
		local funnelSession = self._reviveFunnelSessions[player.UserId]
		if funnelSession then
			AnalyticsService:Funnel(player, REVIVE_FUNNEL_NAME, funnelSession, 3, "Bought")
			self._reviveFunnelSessions[player.UserId] = nil
		end
		return Enum.ProductPurchaseDecision.PurchaseGranted
	end
end

-- Return to Lobby (2026-12-14): a fully dead player leaves now instead of
-- spectating to the end. Their run loot was already lost on the death.
function LifeService._onReturnToLobby(self: typeof(LifeService), player: Player)
	if not self:IsFullyDead(player) then
		return
	end
	self:TeleportPlayerToLobby(player)
end

--[ Client-callable API ]--

-- Client requests the revive purchase prompt. Server-initiated so the dev
-- product flow can't be spoofed; validates the window is actually open
-- before prompting -- once fully dead there is no button and no prompt.
function LifeService._onPromptRevivePurchase(self: typeof(LifeService), player: Player)
	if not self:IsDowned(player) then
		warn(("[LifeService] %s tried to prompt revive but isn't downed"):format(player.Name))
		return
	end
	-- Once per run (2026-12-14).
	if player:GetAttribute(Attributes.PaidReviveUsed) == true then
		return
	end
	-- The window's own clock, not just the phase (2026-11-01): the
	-- downed -> dead flip runs on a timer that lands a beat after the
	-- replicated end time, and the client's bar is at zero by then. A
	-- prompt that arrives in that beat is refused like one after it. The
	-- /revive command and a paid receipt go through :Revive and never here.
	local entry = self._deathState[player.UserId]
	if entry and workspace:GetServerTimeNow() >= entry.windowEndsAtServerTime then
		warn(("[LifeService] %s tried to prompt revive after the window closed"):format(player.Name))
		return
	end
	self._revivePromptOpenSince[player.UserId] = os.clock()
	local funnelSession = self._reviveFunnelSessions[player.UserId]
	if funnelSession then
		AnalyticsService:Funnel(player, REVIVE_FUNNEL_NAME, funnelSession, 2, "Opened Prompt")
	end
	MarketplaceService:PromptProductPurchase(player, REVIVE_PRODUCT_ID)
end

return LifeService
