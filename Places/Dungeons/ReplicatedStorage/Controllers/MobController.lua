--!strict
--[[
	Module: MobController.lua
	Description:
	Client-side visual response to server-driven mob attacks. Two
	signals it reacts to:

	  OnReplicateMobAttack(mobModel, hitboxName, hitboxCFrame, windUpDuration, hitFrameDuration)
	    Server fires at WIND-UP START (not hit-frame start) so the
	    player sees the danger zone telegraph in time to react. Client:
	      1. Clones the same Hitbox Model the server used (from
	         GameAssets.Hitboxes.<hitboxName>), positions via the
	         server-computed world hitboxCFrame.
	      2. Phase 1 (windup): Tween Transparency 1 → 0.75 over windUpDuration.
	         Color stays at the template (red). Visual: red ramps in.
	      3. Flash (at hit-frame start): tween Color to white over
	         hitFrameDuration, and half-way through that tween Transparency
	         0.75 → 0 — the peak lands while damage is applying server-side.
	      4. Phase 2 (hit-frame): Tween Transparency 0 → 1 over hitFrameDuration.
	         Color stays white from the flash. Visual: white fades to invisible.
	    Net visual sequence: red ramp-in → white flash → fade out.

	  OnReplicateMobAttack(mobModel, startCFrame, goalCFrame, _ts)
	    Server fires only when the attack has lungeDistance > 0. Client
	    tweens the mob's HRP to the goal CFrame for the cosmetic
	    "step into swing" effect. Tween duration is a fixed client-side
	    constant — the lunge is purely visual, server-side position is
	    set authoritatively via PivotTo.

	It also runs the MOB BODY FADES for every mob on this screen. The
	server fires Combat.MobFade once per spawn (Phase In: the parts it
	spawned at Transparency 1 bloom to 0) and once per despawn (Phase Out:
	every part and decal dissolves to 1); this controller tweens the parts
	locally, so a 20-part mob costs one packet instead of 20 replicated
	property streams. MobFadeData holds the numbers both sides share; the
	server lands Transparency 0 itself once the In fade is over, so a
	client that joins mid-fade catches up from replication.

	And the overhead HEALTH BAR: every mob under
	workspace.IgnoreInstances.Mobs has its Humanoid.HealthChanged
	watched here and its RedBar tweened locally (the billboard itself is
	server-cloned; only its animation is client-driven). The bar is
	snapped to the live ratio when the mob is first seen, so a late joiner
	never sees a full bar over a wounded mob.

	It also owns the ARCANE-CUTSCENE DIM (SetCutsceneDim): for the length
	of a arcane cutscene every mob under workspace.IgnoreInstances.Mobs
	-- regular, miniboss, boss, and any that spawn meanwhile -- is held
	semi-transparent on this client only, and put back exactly where it
	was when the cutscene ends. CutsceneController.PlayArcaneCutscene is
	the caller. See the "Cutscene dim" section for the rules.

	==========================================================
	Memory note (kept from prior refactor)
	==========================================================
	Hitbox flash helpers are module-scope and take a `state` table by
	reference instead of capturing closures per-event. Death-mid-flash
	cleanup uses a single `aborted` flag the flash coroutine checks at
	every yield point.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

--[ Imports ]--

local VFXController = require(ReplicatedStorage.Controllers.VFXController)
local DungeonNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Dungeon)
local Combat = require(ReplicatedStorage.Submodules.Core.Source.Network.Combat)
local MobNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Mob)
local MobTelegraphVisibilityController = require(script.Parent.MobTelegraphVisibilityController)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local playWaterDragon = require(ReplicatedStorage.Controllers.VFXController.WaterDragon)
local mobHitbox = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.mobHitbox)
local attachCorruptVFX = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.attachCorruptVFX)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local MobFadeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobFadeData)
local CorruptionData = require(ReplicatedStorage.Submodules.Core.Shared.Data.CorruptionData)
local tweenGui = require(ReplicatedStorage.Submodules.Core.Shared.Functions.UI.tweenGui)
local fadeSubtree = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.fadeSubtree)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local MobController = {
	Name = "MobController",
	Dependencies = { VFXController } :: { any },
}

--[ Constants ]--

-- Death-mid-flash cleanup: how long the fade-to-invisible takes when
-- the mob dies during its swing. Slightly longer than the normal
-- flash fade so the player can register the cancellation.
local HITBOX_DEATH_FADE_DURATION = 0.5

-- Lunge tween duration. Cosmetic only — server already PivotTo'd the
-- mob mid-hitframe; this just smooths the visual jump.
local LUNGE_TWEEN_DURATION = 0.4

-- Max Y jitter applied to each cloned hitbox to prevent z-fighting when
-- multiple mobs swing simultaneously (15+ mobs on the same floor
-- produce overlapping hitboxes at the same Y → flicker as the depth
-- test ties). 0.05 studs is well below visible threshold but breaks
-- the tie so each clone wins/loses depth consistently per-frame.
local HITBOX_Y_JITTER_MAX = 0.05

-- Folder under workspace.IgnoreInstances where the client-side visual
-- hitbox clones live. Same folder the prior implementation used so
-- LifeController's clearMobHitboxes sweep still picks them up.
local HITBOX_PARENT = workspace.IgnoreInstances.ArcaneSpells

-- Where live mobs are parented (a corpse moves to DeadMobs on death,
-- keeping its connections until it is destroyed).
local MOBS_FOLDER = workspace.IgnoreInstances.Mobs

-- The overhead health bar: GameAssets.BillboardGuis.HealthInterface, cloned
-- under the mob's Head by MobBase._buildHealthUI (regular mobs only;
-- minibosses and bosses have none and are skipped by the nil check).
local HEALTH_INTERFACE_NAME = "HealthInterface"
local HEALTH_BAR_INNER_FRAME_NAME = "InnerFrame"
local HEALTH_BAR_NAME = "RedBar"
-- The fill's authored height scale, and the per-hit tween length.
local HEALTH_BAR_HEIGHT_SCALE = 1.3
local HEALTH_BAR_TWEEN_SECONDS = 0.1
-- THE HIT FLASH (2026-11-19; play-testers could not tell a hit had
-- landed): on every hit the fill flashes HEALTH_FLASH_COLOR and settles
-- back over HEALTH_FLASH_SECONDS, and the health just lost stays behind
-- as a pale strip (HEALTH_GHOST_NAME, under the fill) that holds for
-- HEALTH_GHOST_HOLD_SECONDS and then drains to the new health. Hits that
-- land while it is still draining add to the same strip.
local HEALTH_FLASH_COLOR = Color3.fromRGB(255, 255, 255)
local HEALTH_FLASH_SECONDS = 0.25
local HEALTH_GHOST_NAME = "DamageGhost"
local HEALTH_GHOST_COLOR = Color3.fromRGB(255, 240, 205)
local HEALTH_GHOST_HOLD_SECONDS = 0.2
local HEALTH_GHOST_DRAIN_SECONDS = 0.35
-- How long to wait for a mob model's Humanoid to replicate before giving
-- up on it (a model with no Humanoid is not a mob).
local HUMANOID_WAIT_SECONDS = 5

--[ Cutscene dim ]--

-- Transparency every mob body part is held at while a arcane cutscene runs
-- (SetCutsceneDim). The dim only ever makes a part MORE transparent: one
-- already at or past this value -- the invisible HumanoidRootPart, the
-- hitbox parts, a corpse mid-fade -- is left exactly where it is.
local CUTSCENE_DIM_TRANSPARENCY = 0.75

-- Everything under a mob model that carries a Transparency the dim
-- touches: BaseParts and Decals (Texture inherits Decal, so the face and
-- any skin textures ride along with the part they sit on).
type Fadeable = BasePart | Decal

local function isFadeable(instance: Instance): boolean
	return instance:IsA("BasePart") or instance:IsA("Decal")
end

-- Reads go through the union fine; a WRITE needs the concrete class, so
-- every Transparency write the dim makes goes through here.
local function setTransparency(fadeable: Fadeable, value: number)
	if fadeable:IsA("BasePart") then
		fadeable.Transparency = value
	else
		(fadeable :: Decal).Transparency = value
	end
end

-- How many SetCutsceneDim(true) calls are outstanding. Overlapping
-- cutscenes dim once (0 -> 1) and restore once (1 -> 0).
MobController._cutsceneDimDepth = 0

-- What each tracked part looked like before the dim -- the value it goes
-- back to. STRONG keys, deliberately: a server-replicated mob part that
-- no client script references is only kept alive in Lua by a strong
-- reference, so a weak-keyed table would silently drop entries (and
-- their restore) mid-cutscene. Cleared on restore, so nothing is
-- retained past the window.
MobController._cutsceneDimOriginals = {} :: { [Fadeable]: number }

-- One Transparency-changed connection per tracked part, plus the
-- DescendantAdded watch on the mob folder that catches parts arriving
-- mid-cutscene (a mob spawning, a late-replicating accessory).
MobController._cutsceneDimConnections = {} :: { RBXScriptConnection }
MobController._cutsceneDimArrival = nil :: RBXScriptConnection?

--[ Local-player death gate ]--

-- Suppression window for mob-attack VISUALS, deliberately narrow: true
-- only for the first few seconds after the local player dies — the
-- death cinematic — not for the whole death state.
--
-- The previous version checked the Death attribute alone — written as a
-- race guard for the ~3s death animation back when death was a short
-- revive window. Under hardcore, Death stays true for the REST OF THE
-- RUN, so that gate silently became "spectators never see mob
-- telegraphs, projectiles, or lunges again". Replicated visuals must
-- reach spectators — they're watching living teammates fight.
--
-- Time-based rather than attribute-based because the death flow never
-- stamps CutscenePlaying (only scripted cutscenes / boss intros / the
-- landing do) — there is no attribute that marks exactly this window.
-- localDeathStartedAt is stamped by the Death listener in Start.
local DEATH_CINEMATIC_SUPPRESS_SECONDS = 4
local localDeathStartedAt = 0

local function isLocalDeathCinematicPlaying(): boolean
	local character = Players.LocalPlayer.Character
	if character == nil or character:GetAttribute(Attributes.Death) ~= true then
		return false
	end
	return (os.clock() - localDeathStartedAt) < DEATH_CINEMATIC_SUPPRESS_SECONDS
end

-- THE MOBS' WORLD SOUNDS, LOADED AHEAD (2026-12-01). The server plays
-- these by id (MobService playSoundAt: the Runic Executioner's landing and
-- cleaves), and a sound this client has never fetched starts late, well
-- after the hit it belongs to. ADD EVERY NEW ID HERE.
-- (His jump, three together; his landing; his cleave.)
local MOB_WORLD_SOUND_IDS = {
	137594339683318,
	100130858076942,
	74818885604525,
	74149238738530,
	129132458685715,
	-- The Walker's charge.
	1251738497,
	-- PotHead's pounce: the leap, and the bite.
	133566103090841,
	88967797911082,
	-- The Nine Tailed Beast: his claw, a Tail Barrage blast, the Spirit
	-- Orb's charge.
	71234116852411,
	86580255667832,
	83680922290300,
	-- His Orb Spiral's wind, and the orb sound (the Shaman's cast too).
	138164652526396,
	130293516985070,
	-- The Shaman's cast burst.
	182765513,
	-- His Closing Rings: two together as each band goes off.
	140726534248280,
	116960797667774,
}
task.spawn(function()
	-- As Sound instances: a bare id is fetched as an image and fails.
	local sounds: { Instance } = {}
	for _, soundId in MOB_WORLD_SOUND_IDS do
		local sound = Instance.new("Sound")
		sound.SoundId = "rbxassetid://" .. tostring(soundId)
		table.insert(sounds, sound)
	end
	pcall(function()
		game:GetService("ContentProvider"):PreloadAsync(sounds)
	end)
end)

--[ Hitbox telegraphs ]--

-- A mob attack's warning on the floor, from the moment its wind-up starts
-- until its hit has landed. What it LOOKS like is mobHitbox's (THE LOOK in
-- Shared/Functions/Mob/mobHitbox: a faint base, a fill that grows to the
-- edge, a thin outline); this owns WHEN, posing it every frame on the game
-- clock (2026-11-30; it was a chain of tweens on flat parts before):
--   wind-up    the outline and base fade in over HITBOX_APPEAR_SECONDS and
--              the fill grows at a steady pace from the mob (or from the
--              centre of an area) to the edge: full fill = the hit.
--   hit frame  it turns white and the fill comes up to full strength.
--   after      it fades out over one more hit-frame's length.
-- A kill, a stun, a carry or a boss phase change (the mob's
-- AttackInterrupted) fades it from wherever it is instead, over
-- HITBOX_DEATH_FADE_DURATION.
-- A FOLLOWING telegraph (2026-12-01, the Mist Ambush's drop; Mob.blink
-- Follow): the whole warning, fill and all, rides over `target` until
-- `lockSeconds` before the wind-up ends, then glides to where the server
-- locked it (the mob's TelegraphLockAt attribute) and holds there. `lift`
-- is how far the telegraph sits above the floor point it was sent at.
type FlashFollow = {
	target: Model,
	mob: Model?,
	lockSeconds: number,
	lift: number,
	lastRootY: number?,
}
local TELEGRAPH_LOCK_ATTRIBUTE = "TelegraphLockAt"
-- How fast it closes on where it is going (per second, exponential): the
-- target while it follows, then the locked spot. 9 puts it about 2 studs
-- behind a running player and settles it within a third of a second.
-- (It sat exactly on the target, then closed on the lock at 25, at
-- first: a rigid follow and a snap to a stop.)
local FOLLOW_EASE_RATE = 9

type FlashState = {
	telegraph: mobHitbox.Telegraph,
	startedAt: number,
	windUp: number,
	hitFrame: number,
	-- What it was last posed at, for a fade that starts mid-way.
	grow: number,
	alpha: number,
	white: number,
	punch: number,
	aborted: boolean,
	abortedAt: number?,
	abortFrom: number,
	diedConn: RBXScriptConnection?,
	-- The mob's AttackInterrupted watch (stun, carry, death, phase change).
	interruptConn: RBXScriptConnection?,
	frameConn: RBXScriptConnection?,
	-- A telegraph that follows a character (see FlashFollow).
	follow: FlashFollow?,
	lastStepAt: number,
}

-- WHERE THE SAFE ZONES ARE (2026-12-03, the Nine Tailed Beast's Spirit
-- Orb). Every SAFE telegraph (Mob.blink Safe) carries a LOCATION MARKER
-- for as long as it is up: the same marker the next gate and the lobby
-- exit use (LocationMarkerSystem draws any Attachment named "Indicator"),
-- in its usual orange (green for an hour) and PULSING softly (a slow,
-- faint ring: PulseScale / PulseSeconds / PulseOpacity), on the zone
-- itself, with its arrow at the edge of
-- the screen when the zone is out of view. (For a few hours the guide
-- path, the golden wisp, ran to the nearest zone instead: the user's
-- call, the marker says it at a glance.)
local SAFE_MARKER_FOLDER = "MapMarkers"
local SAFE_MARKER_IMAGE = "rbxassetid://8239524757"
local SAFE_MARKER_COLOR = Color3.fromRGB(255, 170, 0)
local SAFE_MARKER_PULSE_SCALE = 1.22
local SAFE_MARKER_PULSE_SECONDS = 2.2
local SAFE_MARKER_PULSE_OPACITY = 0.45
local SAFE_MARKER_SIZE = 0.06
local SAFE_MARKER_HEIGHT_STUDS = 4

local function markSafeZone(position: Vector3, seconds: number)
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local folder = (ignore and ignore:FindFirstChild(SAFE_MARKER_FOLDER)) or HITBOX_PARENT
	local anchor = Instance.new("Part")
	anchor.Name = "SafeZoneMarker"
	anchor.Size = Vector3.one
	anchor.Transparency = 1
	anchor.Anchored = true
	anchor.CanCollide = false
	anchor.CanQuery = false
	anchor.CanTouch = false
	anchor.CastShadow = false
	anchor.CFrame = CFrame.new(position + Vector3.new(0, SAFE_MARKER_HEIGHT_STUDS, 0))
	-- Everything is on the attachment before it reaches the world: the
	-- marker system reads it as it arrives.
	local indicator = Instance.new("Attachment")
	indicator.Name = "Indicator"
	indicator:SetAttribute("Image", SAFE_MARKER_IMAGE)
	indicator:SetAttribute("Color", SAFE_MARKER_COLOR)
	indicator:SetAttribute("IndicatorSize", SAFE_MARKER_SIZE)
	indicator:SetAttribute("PulseScale", SAFE_MARKER_PULSE_SCALE)
	indicator:SetAttribute("PulseSeconds", SAFE_MARKER_PULSE_SECONDS)
	indicator:SetAttribute("PulseOpacity", SAFE_MARKER_PULSE_OPACITY)
	indicator:SetAttribute("Pulse", true)
	indicator:SetAttribute("Enabled", true)
	indicator.Parent = anchor
	anchor.Parent = folder
	GameClock.Debris(anchor, math.max(seconds, 0.1))
end

-- How long the outline and the base take to appear.
local HITBOX_APPEAR_SECONDS = 0.12
-- How far a SAFE telegraph (Mob.blink Safe) floats over a hit's.
local SAFE_TELEGRAPH_LIFT = 0.2
-- How far a leaping server mob tips: nose up as it leaves, down as it lands.
local LEAP_PITCH_DEGREES = 20
-- The fade after the hit is one hit frame long, but no longer than this
-- (2026-12-01: a travelling hitbox has a hit frame of a second or more).
local HITBOX_FADE_MAX_SECONDS = 0.3

-- Set of in-flight telegraphs, so a boss phase change / outro cutscene can
-- abort every one at once (abortAllHitboxFlashes).
local activeFlashes: { [any]: boolean } = {}

-- Drops a telegraph for good.
local function endFlash(state: FlashState)
	activeFlashes[state] = nil
	if state.frameConn then
		state.frameConn:Disconnect()
		state.frameConn = nil
	end
	if state.diedConn then
		state.diedConn:Disconnect()
		state.diedConn = nil
	end
	if state.interruptConn then
		state.interruptConn:Disconnect()
		state.interruptConn = nil
	end
	state.telegraph.model:Destroy()
end

-- Starts fading a telegraph out from however it looks now. Idempotent.
-- Called from the death listener (mob killed mid-attack), the interrupt
-- watch, or at once when the mob was already dead as the attack arrived.
local function fadeOutHitbox(state: FlashState)
	if state.aborted then
		return
	end
	state.aborted = true
	state.abortedAt = GameClock.Now()
	state.abortFrom = state.alpha
end

local function poseFlash(state: FlashState, grow: number, alpha: number, white: number, punch: number)
	state.grow = grow
	state.alpha = alpha
	state.white = white
	state.punch = punch
	mobHitbox.pose(state.telegraph, grow, alpha, white, punch)
end

-- One frame of a telegraph's life (see the notes above).
local function stepFlash(state: FlashState)
	if not state.telegraph.model.Parent then
		endFlash(state)
		return
	end
	local now = GameClock.Now()
	local abortedAt = state.abortedAt
	if abortedAt then
		local share = (now - abortedAt) / HITBOX_DEATH_FADE_DURATION
		if share >= 1 then
			endFlash(state)
			return
		end
		mobHitbox.pose(state.telegraph, state.grow, state.abortFrom * (1 - share) ^ 3, state.white, state.punch)
		return
	end

	local elapsed = now - state.startedAt
	local windUp, hitFrame = state.windUp, state.hitFrame
	local frameSeconds = now - state.lastStepAt
	state.lastStepAt = now
	local follow = state.follow
	if follow then
		local model = state.telegraph.model
		local pivot = model:GetPivot()
		local locked = follow.mob and follow.mob:GetAttribute(TELEGRAPH_LOCK_ATTRIBUTE)
		-- It EASES after its goal at one rate the whole time, never set onto
		-- it: trailing the target a little as they run, and settling onto
		-- the locked spot (where the target stood as it locked) instead of
		-- stopping dead.
		local share = 1 - math.exp(-FOLLOW_EASE_RATE * math.max(frameSeconds, 0))
		if follow.target == follow.mob then
			-- WELDED (2026-12-20, the Runic Puppeteer's Senbon Storm): it
			-- rides on the mob and turns with it until the hit, then holds.
			local root = follow.target:FindFirstChild("HumanoidRootPart")
			if elapsed < windUp and root and root:IsA("BasePart") then
				local rootY = root.Position.Y
				local y = pivot.Position.Y + (rootY - (follow.lastRootY or rootY))
				follow.lastRootY = rootY
				local look = root.CFrame.LookVector * Vector3.new(1, 0, 1)
				local rotation = if look.Magnitude > 0.01
					then CFrame.lookAt(Vector3.zero, look.Unit).Rotation
					else pivot.Rotation
				model:PivotTo(CFrame.new(root.Position.X, y, root.Position.Z) * rotation)
			end
		elseif typeof(locked) == "Vector3" then
			local goal = locked + Vector3.new(0, follow.lift, 0)
			model:PivotTo(CFrame.new(pivot.Position:Lerp(goal, share)) * pivot.Rotation)
		elseif elapsed < windUp - follow.lockSeconds then
			local root = follow.target:FindFirstChild("HumanoidRootPart")
			if root and root:IsA("BasePart") then
				-- Level with the floor it was sent on, rising and falling
				-- with the target (a step, a ramp).
				local rootY = root.Position.Y
				local y = pivot.Position.Y + (rootY - (follow.lastRootY or rootY))
				follow.lastRootY = rootY
				local goal = Vector3.new(root.Position.X, y, root.Position.Z)
				local eased = pivot.Position:Lerp(goal, share)
				model:PivotTo(CFrame.new(eased.X, y, eased.Z) * pivot.Rotation)
			end
		end
	end
	if elapsed < windUp then
		-- A steady pace, so the fill's front touches the edge exactly as the
		-- hit frame starts.
		local appear = math.min(HITBOX_APPEAR_SECONDS, windUp)
		poseFlash(state, elapsed / windUp, math.min(elapsed / appear, 1), 0, 0)
	elseif elapsed < windUp + hitFrame then
		local share = (elapsed - windUp) / hitFrame
		poseFlash(state, 1, 1, 1 - (1 - share) ^ 2, math.min(share * 2, 1))
	elseif elapsed < windUp + hitFrame + math.min(hitFrame, HITBOX_FADE_MAX_SECONDS) then
		local share = (elapsed - windUp - hitFrame) / math.min(hitFrame, HITBOX_FADE_MAX_SECONDS)
		poseFlash(state, 1, (1 - share) ^ 3, 1, 1)
	else
		endFlash(state)
	end
end

-- THE NINE TAILED BEAST'S ORB SPIRAL (2026-12-03): the Shaman's orb
-- (GameAssets.VFX.ShamanFireball.Projectile), flown down a box telegraph
-- from the end its fill sweeps from, at the speed the server sweeps its
-- hit at (EffectSpeed), let go as the wind-up ends. Only a picture: the
-- server decides who it hit (MobService.RunOrbSpiral).
local SHAMAN_ORB_EFFECT = "ShamanOrb"
local SHAMAN_ORB_VFX = "ShamanFireball"
local SHAMAN_ORB_HEIGHT_STUDS = 3
local SHAMAN_ORB_DEFAULT_SPEED = 15
local SHAMAN_ORB_LINGER_SECONDS = 1

local function flyStripOrb(
	mobModel: Model?,
	stripCFrame: CFrame,
	size: Vector3,
	sweepFrom: Vector3?,
	windUp: number,
	serverSpeed: number?
)
	local look = stripCFrame.LookVector
	local from = sweepFrom or (if mobModel then mobModel:GetPivot().Position else nil)
	if from and (from - stripCFrame.Position):Dot(look) > 0 then
		look = -look
	end
	local length = size.Z
	local start = stripCFrame.Position - look * length / 2 + Vector3.new(0, SHAMAN_ORB_HEIGHT_STUDS, 0)
	local speed = math.max(serverSpeed or SHAMAN_ORB_DEFAULT_SPEED, 1)
	GameClock.Delay(math.max(windUp, 0), function()
		if mobModel then
			local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
			if
				not mobModel.Parent
				or mobModel:GetAttribute("AttackInterrupted") == true
				or (humanoid and humanoid.Health <= 0)
			then
				return
			end
		end
		if isLocalDeathCinematicPlaying() then
			return
		end
		local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
		local vfx = gameAssets and gameAssets:FindFirstChild("VFX")
		local folder = vfx and vfx:FindFirstChild(SHAMAN_ORB_VFX)
		local template = folder and folder:FindFirstChild("Projectile")
		if not template or not template:IsA("Model") then
			return
		end
		local orb = template:Clone()
		for _, descendant in orb:GetDescendants() do
			if descendant:IsA("BasePart") then
				descendant.Anchored = true
				descendant.CanCollide = false
				descendant.CanQuery = false
				descendant.CanTouch = false
			elseif descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") or descendant:IsA("Beam") then
				descendant.Enabled = true
			end
		end
		local facing = CFrame.lookAt(start, start + look).Rotation
		orb:PivotTo(CFrame.new(start) * facing)
		orb.Parent = HITBOX_PARENT
		local startedAt = GameClock.Now()
		local connection: RBXScriptConnection
		connection = RunService.Heartbeat:Connect(function()
			local travelled = (GameClock.Now() - startedAt) * speed
			if not orb.Parent or travelled >= length then
				connection:Disconnect()
				-- Its trail dies out where it stopped, then it goes.
				for _, descendant in orb:GetDescendants() do
					if descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") or descendant:IsA("Beam") then
						descendant.Enabled = false
					elseif descendant:IsA("BasePart") then
						descendant.Transparency = 1
					end
				end
				GameClock.Debris(orb, SHAMAN_ORB_LINGER_SECONDS)
				return
			end
			orb:PivotTo(CFrame.new(start + look * travelled) * facing)
		end)
	end)
end

-- THE MINIBOSS'S RED WATER DRAGON (2026-12-01): the player spell's dragon
-- (VFXController/WaterDragon, its strip mode), red, flown down a box
-- telegraph from the end its fill sweeps from to the other. THE DRAGON IS
-- THE HIT, and a projectile: it is let go as the hit frame starts and runs
-- the strip at the server's speed, hitting each player as its head reaches
-- them (MobService's travelling hitbox), while the telegraph flashes and
-- fades as for any attack and the mob moves on. Not let go by a mob that
-- is dead or interrupted by then.
local WATER_DRAGON_EFFECT = "WaterDragon"
local STRIP_DRAGON_WATER = Color3.fromRGB(190, 25, 30)
local STRIP_DRAGON_FOAM = Color3.fromRGB(255, 140, 130)
local STRIP_DRAGON_EYE = Color3.fromRGB(255, 45, 45)
local STRIP_DRAGON_BLAST_STUDS = 6
-- The player's dragon roars from the cast, 0.75 s (the rise) before it
-- comes down the lane, so the roar has swelled by the time it flies. His
-- gets the same head start, during his wind-up (0.15 s at first: the roar
-- was still coming up with the dragon half way across, and read as late).
local STRIP_DRAGON_ROAR_LEAD_SECONDS = 0.75
-- MobService's mark on him while his Tidal Requiem runs: his aura loops
-- until it clears or he dies, then fades (2026-12-08).
local TIDAL_ACTIVE_ATTRIBUTE = "TidalRequiemActive"

local function flyStripDragon(
	mobModel: Model?,
	stripCFrame: CFrame,
	size: Vector3,
	sweepFrom: Vector3?,
	windUp: number,
	serverSpeed: number?
)
	local look = stripCFrame.LookVector
	-- From the end the fill sweeps from (the mob's end when not told).
	local from = sweepFrom or (if mobModel then mobModel:GetPivot().Position else nil)
	if from and (from - stripCFrame.Position):Dot(look) > 0 then
		look = -look
	end
	local length = size.Z
	local start = stripCFrame.Position - look * length / 2
	-- The server's speed for it: sent (EffectSpeed; the Tidal lanes each
	-- have their own), else worked out as MobService waterDragonSpeed does.
	local spell = ArcaneData[ArcaneNames["Water Dragon"]]
	local speed = serverSpeed
		or math.max(((spell and spell.dragonSpeed) or 35) * ((spell and spell.mobDragonSpeedScale) or 1), 1)
	if isLocalDeathCinematicPlaying() then
		return
	end
	local function standing(): boolean
		if not mobModel then
			return true
		end
		local humanoid = mobModel:FindFirstChildOfClass("Humanoid")
		return mobModel.Parent ~= nil
			and mobModel:GetAttribute("AttackInterrupted") ~= true
			and not (humanoid and humanoid.Health <= 0)
	end
	local tidal = mobModel ~= nil and mobModel:GetAttribute(TIDAL_ACTIVE_ATTRIBUTE) == true
	-- Called as the wind-up starts (2026-12-08): his water aura rises at
	-- once and fades 0.2 s after the dragon is let go, at the wind-up's
	-- end; the roar leads the dragon (WaterDragon Strip.launchIn /
	-- roarLead), and neither goes if he is dead or interrupted by then.
	playWaterDragon(Players.LocalPlayer, false, nil, {
		cframe = CFrame.lookAt(start, start + look),
		length = length,
		seconds = length / speed,
		water = STRIP_DRAGON_WATER,
		foam = STRIP_DRAGON_FOAM,
		eye = STRIP_DRAGON_EYE,
		blastRadius = STRIP_DRAGON_BLAST_STUDS,
		roarLead = STRIP_DRAGON_ROAR_LEAD_SECONDS,
		caster = mobModel,
		launchIn = math.max(windUp, 0),
		stillGo = function(): boolean
			return standing() and not isLocalDeathCinematicPlaying()
		end,
		auraWhile = if tidal and mobModel
			then function(): boolean
				return standing() and mobModel:GetAttribute(TIDAL_ACTIVE_ATTRIBUTE) == true
			end
			else nil,
	})
end

-- Fades out every in-flight hitbox telegraph immediately. Called when a boss
-- phase change / outro cutscene starts so no danger-zone flash lingers on the
-- frozen mob during the cinematic (the server already cancelled the
-- corresponding damage hitbox + lunge — see MobService AttackInterrupted).
local function abortAllHitboxFlashes()
	local snapshot = {}
	for state in activeFlashes do
		table.insert(snapshot, state)
	end
	for _, state in snapshot do
		fadeOutHitbox(state)
	end
end

-- Y jitter: per-clone random nudge to break depth ties when multiple mobs
-- swing on the same floor. Sub-visible offset (0-0.05 studs), but enough to
-- give each telegraph a distinct Y so the depth test resolves consistently
-- per-frame instead of flickering. See HITBOX_Y_JITTER_MAX comment for why.
local function jittered(hitboxCFrame: CFrame): CFrame
	return hitboxCFrame + Vector3.new(0, math.random() * HITBOX_Y_JITTER_MAX, 0)
end

-- The telegraph for a TEMPLATE hitbox (Combat.MobAttack): drawn from the
-- GameAssets.Hitboxes Model the server names, where it computed. The
-- template is only read (it was cloned into the world before 2026-11-30).
local function templateTelegraph(hitboxName: string, hitboxCFrame: CFrame, origin: Vector3?): mobHitbox.Telegraph?
	local hitboxesFolder = ReplicatedStorage.GameAssets:FindFirstChild("Hitboxes")
	if not hitboxesFolder then
		warn("[MobController] Missing ReplicatedStorage.GameAssets.Hitboxes folder")
		return nil
	end
	local template = hitboxesFolder:FindFirstChild(hitboxName)
	if not template or not template:IsA("Model") then
		warn(("[MobController] Hitbox template '%s' missing or not a Model"):format(hitboxName))
		return nil
	end
	return mobHitbox.fromTemplate(template, jittered(hitboxCFrame), origin)
end

-- Per-event entry point. `buildHitbox` makes the telegraph (a template's,
-- Combat.MobAttack, or a data hitbox's, Mob.MobTelegraph) given where the
-- attack comes from, already placed; this runs it over
-- (windUpDuration + hitFrameDuration) and its fade.
-- `mobModel` is nil when this client has no copy of the mob (streamed
-- out, or not replicated yet): the flash still draws at the CFrame the
-- server sent (2026-11-01; it used to be skipped, which is one way a
-- telegraph showed for one player and not another), only the
-- mob-death fade hook is skipped.
local function spawnHitboxFlash(
	mobModel: Model?,
	buildHitbox: (origin: Vector3?) -> mobHitbox.Telegraph?,
	windUpDuration: number,
	hitFrameDuration: number,
	sweepFrom: Vector3?,
	follow: FlashFollow?
)
	-- Race gate #1: server fired this RIGHT as the local player died.
	-- Suppressed only while the death CINEMATIC owns the screen —
	-- spectators (death state, cinematic over) see every telegraph.
	if isLocalDeathCinematicPlaying() then
		return
	end

	-- Where the fill sweeps from: the server's SweepFrom (an attack cast
	-- from mid-telegraph, the Tidal Requiem's lanes), else the mob.
	local telegraph = buildHitbox(sweepFrom or (if mobModel then mobModel:GetPivot().Position else nil))
	if not telegraph then
		return
	end
	-- Tagged so a cutscene can hide telegraphs among the spell effects
	-- (CutsceneIsolationController).
	telegraph.model:SetAttribute(Attributes.MobTelegraph, true)
	telegraph.model.Parent = HITBOX_PARENT

	local state: FlashState = {
		telegraph = telegraph,
		startedAt = GameClock.Now(),
		windUp = math.max(windUpDuration, 0),
		hitFrame = math.max(hitFrameDuration, 0.01),
		grow = 0,
		alpha = 0,
		white = 0,
		punch = 0,
		aborted = false,
		abortedAt = nil,
		abortFrom = 0,
		diedConn = nil,
		interruptConn = nil,
		frameConn = nil,
		follow = follow,
		lastStepAt = GameClock.Now(),
	}
	activeFlashes[state] = true
	poseFlash(state, 0, 0, 0, 0)
	state.frameConn = RunService.RenderStepped:Connect(function()
		stepFlash(state)
	end)

	-- Any interrupt the server stamps on the mob (a stun, a carry, a boss
	-- phase change; MobService AttackInterrupted) cancels its damage, so
	-- the telegraph fades with it rather than playing out a hit that never
	-- comes. Only a CHANGE to true counts: the flag is reset as each new
	-- attack starts.
	if mobModel then
		state.interruptConn = mobModel:GetAttributeChangedSignal("AttackInterrupted"):Connect(function()
			if mobModel:GetAttribute("AttackInterrupted") == true then
				fadeOutHitbox(state)
			end
		end)
	end

	-- Hook the mob's death so a kill mid-flash fades the visual.
	local humanoid = if mobModel then mobModel:FindFirstChildOfClass("Humanoid") else nil
	if humanoid then
		if humanoid.Health <= 0 then
			-- Already dead when the attack event arrived: nothing to show.
			endFlash(state)
			return
		end
		-- HealthChanged instead of Died:Once. Died has subtle timing
		-- quirks (doesn't fire reliably if the Humanoid is reparented
		-- or destroyed on the same frame Health hits 0 — MobBase's
		-- _relocateToDeadFolder reparents to DeadMobs in the same
		-- death tick, which can race the Died event). HealthChanged
		-- fires on every health write, so we just check `<= 0` inside.
		state.diedConn = humanoid.HealthChanged:Connect(function(newHealth: number)
			if newHealth <= 0 then
				fadeOutHitbox(state)
			end
		end)
	end
end

--[ Mob body fades ]--

-- One Combat.MobFade cue: every client tweens the parts locally. In
-- covers the parts the server spawned invisible (MobFadeData's exclusion
-- list mirrors MobBase._fadeInOnSpawn); Out covers every part and decal,
-- like the corpse dissolve always did. Emitters are already off (the
-- server flips them, one replicated bool each).
-- An Out fade's restore, per mob, for an In that brings the SAME body
-- back (the Runic Executioner's Hidden Mist Ambush): everything returns to
-- exactly how it looked, particles included. Weak keys: a despawned mob's
-- entry goes with it.
local fadeRestores: { [Model]: (TweenInfo?) -> () } = setmetatable({} :: any, { __mode = "k" })

local function runMobFade(mob: Model, phase: "In" | "Out", duration: number)
	local tweenInfo = TweenInfo.new(duration, MobFadeData.EasingStyle, MobFadeData.EasingDirection)
	if phase == "In" then
		local restore = fadeRestores[mob]
		if restore then
			fadeRestores[mob] = nil
			restore(tweenInfo)
			return
		end
		-- The spawn bloom. The corruption aura's parts are emitter carriers,
		-- invisible by design, and stay that way.
		local aura = mob:FindFirstChild(CorruptionData.VFXName)
		fadeSubtree(mob, {
			targetTransparency = 0,
			tweenInfo = tweenInfo,
			skip = function(part)
				return MobFadeData.SkipsSpawnFade(part) or (aura ~= nil and part:IsDescendantOf(aura))
			end,
		})
		return
	end
	-- Out hides the body AND everything it emits (status flames, the
	-- corruption aura, trails), so a vanished mob gives nothing away.
	fadeRestores[mob] = fadeSubtree(mob, {
		targetTransparency = 1,
		tweenInfo = tweenInfo,
		includeDecals = true,
		disable = { "ParticleEmitter", "Trail", "Beam" },
		-- Faded out during an arcane cutscene's dim: what comes back is
		-- the part's real value, not the dim's 0.75 (2026-11-09: the Runic
		-- Executioner reappeared from its ambush half see-through).
		originalOf = function(instance: Instance, property: string): any
			if property == "Transparency" then
				return MobController._cutsceneDimOriginals[instance :: any]
			end
			return nil
		end,
	})
end

--[ Health bar ]--

-- The fill frame of a mob's overhead bar, or nil (no billboard yet, or
-- an encounter mob that never gets one).
local function findHealthBar(mob: Model): GuiObject?
	local head = mob:FindFirstChild("Head")
	local interface = head and head:FindFirstChild(HEALTH_INTERFACE_NAME)
	local inner = interface and interface:FindFirstChild(HEALTH_BAR_INNER_FRAME_NAME)
	local bar = inner and inner:FindFirstChild(HEALTH_BAR_NAME)
	return if bar and bar:IsA("GuiObject") then bar else nil
end

local function healthBarSize(humanoid: Humanoid): UDim2
	local ratio = if humanoid.MaxHealth > 0 then humanoid.Health / humanoid.MaxHealth else 0
	return UDim2.fromScale(math.clamp(ratio, 0, 1), HEALTH_BAR_HEIGHT_SCALE)
end

-- Each fill's own colour (read before its first flash) and each strip's
-- running drain. Weak-keyed: a destroyed bar drops out on its own.
local healthBarColors: { [GuiObject]: Color3 } = setmetatable({}, { __mode = "k" }) :: any
local healthGhostTweens: { [GuiObject]: Tween } = setmetatable({}, { __mode = "k" }) :: any

-- The hit flash (see HEALTH_FLASH_COLOR): call BEFORE the fill is tweened
-- to `target`, while it still shows the health the mob had.
local function flashHealthBar(bar: GuiObject, target: UDim2)
	local parent = bar.Parent
	if parent then
		local found = parent:FindFirstChild(HEALTH_GHOST_NAME)
		local ghost: Frame
		if found and found:IsA("Frame") then
			ghost = found
			-- Still draining from an earlier hit: keep the wider strip.
			if ghost.Size.X.Scale < bar.Size.X.Scale then
				ghost.Size = bar.Size
			end
		else
			ghost = Instance.new("Frame")
			ghost.Name = HEALTH_GHOST_NAME
			ghost.BackgroundColor3 = HEALTH_GHOST_COLOR
			ghost.BorderSizePixel = 0
			ghost.AnchorPoint = bar.AnchorPoint
			ghost.Position = bar.Position
			ghost.Size = bar.Size
			ghost.ZIndex = bar.ZIndex - 1
			ghost.Parent = parent
		end
		local running = healthGhostTweens[ghost]
		if running then
			running:Cancel()
		end
		local drain = TweenService:Create(
			ghost,
			TweenInfo.new(
				HEALTH_GHOST_DRAIN_SECONDS,
				Enum.EasingStyle.Quad,
				Enum.EasingDirection.Out,
				0,
				false,
				HEALTH_GHOST_HOLD_SECONDS
			),
			{ Size = target }
		)
		healthGhostTweens[ghost] = drain
		drain:Play()
	end

	local base = healthBarColors[bar]
	if not base then
		base = bar.BackgroundColor3
		healthBarColors[bar] = base
	end
	bar.BackgroundColor3 = HEALTH_FLASH_COLOR
	TweenService:Create(bar, TweenInfo.new(HEALTH_FLASH_SECONDS, Enum.EasingStyle.Quad), { BackgroundColor3 = base })
		:Play()
end

-- Per mob: the HealthChanged watch that drives its bar. Keyed by model so
-- a model seen twice (folder churn) is wired once; dropped on destroy.
MobController._healthWatches = {} :: { [Model]: RBXScriptConnection }

function MobController._watchMobHealth(self: typeof(MobController), mob: Instance)
	if not mob:IsA("Model") or self._healthWatches[mob] then
		return
	end
	local humanoid = mob:FindFirstChildOfClass("Humanoid") or mob:WaitForChild("Humanoid", HUMANOID_WAIT_SECONDS)
	if not humanoid or not humanoid:IsA("Humanoid") or self._healthWatches[mob] then
		return
	end

	-- Snap, no tween: this client may be seeing a wounded mob for the
	-- first time (late join, stream-in), and the bar must not animate
	-- down from full.
	local bar = findHealthBar(mob)
	if bar then
		bar.Size = healthBarSize(humanoid)
	end

	local lastHealth = humanoid.Health
	self._healthWatches[mob] = humanoid.HealthChanged:Connect(function(health: number)
		local dropped = health < lastHealth
		lastHealth = health
		-- Looked up per hit: the billboard is cloned in after the model
		-- (MobBase.Start), so it may not have been there on registration.
		local liveBar = findHealthBar(mob)
		if liveBar then
			if dropped then
				flashHealthBar(liveBar, healthBarSize(humanoid))
			end
			tweenGui.size(
				liveBar,
				healthBarSize(humanoid),
				Enum.EasingDirection.Out,
				Enum.EasingStyle.Quad,
				HEALTH_BAR_TWEEN_SECONDS,
				true
			)
		end
	end)
	mob.Destroying:Once(function()
		local watch = self._healthWatches[mob]
		if watch then
			watch:Disconnect()
			self._healthWatches[mob] = nil
		end
	end)
end

--[ Corruption aura ]--

-- A CORRUPTED server rig (a miniboss / boss, MobBase) gets its aura here,
-- locally (Shared/Functions/Mob/attachCorruptVFX, scaled to the rig).
-- Client-simulated mobs get theirs from MobRenderController, on the rig it
-- draws. The Corrupted attribute is stamped before the spawner parents
-- the mob, so it is readable on arrival. The flames go out on death.
function MobController._dressCorruption(_self: typeof(MobController), mob: Instance)
	if not mob:IsA("Model") or mob:GetAttribute(Attributes.MobSimId) ~= nil then
		return
	end
	if mob:GetAttribute(Attributes.Corrupted) ~= true or mob:FindFirstChild(CorruptionData.VFXName) then
		return
	end
	local root = mob:WaitForChild("HumanoidRootPart", HUMANOID_WAIT_SECONDS)
	if not root or not root:IsA("BasePart") or not mob.Parent then
		return
	end
	local vfx = attachCorruptVFX(mob, root)
	local humanoid = mob:FindFirstChildOfClass("Humanoid")
	if not vfx or not humanoid then
		return
	end
	local connection: RBXScriptConnection
	connection = humanoid.HealthChanged:Connect(function(health: number)
		if health > 0 then
			return
		end
		connection:Disconnect()
		for _, emitter in vfx:GetDescendants() do
			if emitter:IsA("ParticleEmitter") then
				emitter.Enabled = false
			end
		end
	end)
end

--[ Cutscene dim ]--

-- Takes one part under the dim: remembers what it looks like, dims it,
-- and follows every later write to it for as long as the dim lasts.
--
-- A write the DIM did not make is the new truth. The other writers are
-- this controller's own fade tweens -- the spawn bloom (1 -> 0 over
-- MobFadeData.SpawnFadeSeconds) and the despawn dissolve (-> 1), run
-- locally off Combat.MobFade (runMobFade) -- and the server's single
-- landing write of 0 once the bloom is over. Each such write, whether a
-- tween step or the replicated landing, replaces the remembered original
-- and is dimmed again if it dropped below the dim. That is what keeps a
-- mob that spawns mid-cutscene dim as it fades in (and restores it to
-- the opaque value the fade ended on, not the transparent one it started
-- at), and what lets a corpse fade out through the cutscene without
-- snapping back to solid when it ends. The dim's own write is recognised
-- by its value and ignored, so the re-dim inside the handler cannot loop.
-- There is exactly ONE fade owner on this client -- runMobFade -- and it
-- never reads the dim, so the two cannot deadlock.
function MobController._trackCutsceneDim(self: typeof(MobController), instance: Instance)
	if not isFadeable(instance) then
		return
	end
	local fadeable = instance :: Fadeable
	if self._cutsceneDimOriginals[fadeable] ~= nil then
		return
	end
	self._cutsceneDimOriginals[fadeable] = fadeable.Transparency

	table.insert(
		self._cutsceneDimConnections,
		fadeable:GetPropertyChangedSignal("Transparency"):Connect(function()
			local current = fadeable.Transparency
			if current == CUTSCENE_DIM_TRANSPARENCY then
				return
			end
			self._cutsceneDimOriginals[fadeable] = current
			if current < CUTSCENE_DIM_TRANSPARENCY then
				setTransparency(fadeable, CUTSCENE_DIM_TRANSPARENCY)
			end
		end)
	)

	if fadeable.Transparency < CUTSCENE_DIM_TRANSPARENCY then
		setTransparency(fadeable, CUTSCENE_DIM_TRANSPARENCY)
	end
end

-- Dims every part of every live mob now, then every part that arrives
-- under the mob folder for as long as the dim lasts. The folder, not the
-- Mob tag, because it is exactly the set of LIVE mobs (a corpse leaves
-- it for DeadMobs on death, keeping its tag) and is the same source
-- CharacterHighlightController reads.
function MobController._startCutsceneDim(self: typeof(MobController))
	local mobsFolder = workspace.IgnoreInstances.Mobs
	for _, descendant in mobsFolder:GetDescendants() do
		self:_trackCutsceneDim(descendant)
	end
	self._cutsceneDimArrival = mobsFolder.DescendantAdded:Connect(function(descendant: Instance)
		self:_trackCutsceneDim(descendant)
	end)
end

-- Drops every watch, then puts back only the parts still showing OUR
-- value. A part someone else has written since -- a corpse that faded
-- out, a part whose replicated value moved past the dim -- already shows
-- the truth and is left alone. A part destroyed or unparented
-- mid-cutscene has nothing to come back to.
function MobController._stopCutsceneDim(self: typeof(MobController))
	if self._cutsceneDimArrival then
		self._cutsceneDimArrival:Disconnect()
		self._cutsceneDimArrival = nil
	end
	for _, connection in self._cutsceneDimConnections do
		connection:Disconnect()
	end
	table.clear(self._cutsceneDimConnections)

	for fadeable, original in self._cutsceneDimOriginals do
		if fadeable.Parent and fadeable.Transparency == CUTSCENE_DIM_TRANSPARENCY then
			setTransparency(fadeable, original)
		end
	end
	table.clear(self._cutsceneDimOriginals)
end

-- Public: renders every mob semi-transparent for the LOCAL player while a
-- arcane cutscene runs (active = true) and restores them when it ends
-- (active = false). Reference-counted, so two overlapping cutscenes dim
-- once and restore once, when the last of them releases; a release with
-- nothing outstanding is a no-op. Local-only -- nothing here replicates.
-- The only other client writer of mob part Transparency is this
-- controller's runMobFade, which the dim's tracker is written for (see
-- _trackCutsceneDim); CharacterHighlightController drives the mob
-- Highlight, never part Transparency.
function MobController.SetCutsceneDim(self: typeof(MobController), active: boolean)
	if active then
		self._cutsceneDimDepth += 1
		if self._cutsceneDimDepth == 1 then
			self:_startCutsceneDim()
		end
		return
	end

	if self._cutsceneDimDepth == 0 then
		return
	end
	self._cutsceneDimDepth -= 1
	if self._cutsceneDimDepth == 0 then
		self:_stopCutsceneDim()
	end
end

--[ Initializers ]--

function MobController.Start(self: typeof(MobController))
	-- Stamps the death-cinematic suppression window (see
	-- isLocalDeathCinematicPlaying above). Re-wired per character so a
	-- respawn's fresh instance gets its own listener.
	local function watchDeathAttribute(character: Model)
		if character:GetAttribute(Attributes.Death) == true then
			localDeathStartedAt = os.clock()
		end
		character:GetAttributeChangedSignal(Attributes.Death):Connect(function()
			if character:GetAttribute(Attributes.Death) == true then
				localDeathStartedAt = os.clock()
			end
		end)
	end

	if Players.LocalPlayer.Character then
		watchDeathAttribute(Players.LocalPlayer.Character)
	end
	Players.LocalPlayer.CharacterAdded:Connect(watchDeathAttribute)

	-- The "Mob Hitboxes" setting (2026-10-30): melee flashes can be hidden;
	-- ranged ones always draw.
	local function hiddenBySetting(ranged: boolean?): boolean
		return not ranged
			and MobTelegraphVisibilityController ~= nil
			and MobTelegraphVisibilityController:IsMeleeHidden()
	end

	Combat.MobAttack.On(function(payload)
		if hiddenBySetting(payload.Ranged) then
			return
		end
		spawnHitboxFlash(payload.Mob, function(origin: Vector3?)
			return templateTelegraph(payload.HitboxName, payload.CFrame, origin)
		end, payload.WindUpDuration, payload.HitFrameDuration)
	end)

	-- Data hitboxes (MobData `hitbox`): the same flash on a telegraph this
	-- client builds from the shape the server is about to query.
	MobNetwork.MobTelegraph.On(function(payload)
		if hiddenBySetting(payload.Ranged) then
			return
		end
		local spec: mobHitbox.Spec = {
			shape = if payload.Shape == "Circle" then "circle" elseif payload.Shape == "Cone" then "cone" else "box",
			size = payload.Size,
			clip = if payload.Clip then Vector2.new(payload.Clip.X, payload.Clip.Z) else nil,
		}
		-- On the server's clock: the wind-up started when the server sent
		-- this, so the flash gives up however late it arrived and peaks when
		-- the server tests the hit. Nothing left to show past the hit frame.
		local late = math.max(GameClock.Now() - payload.StartTime, 0)
		local windUp = payload.WindUpDuration - late
		local hitFrame = payload.HitFrameDuration
		if windUp < 0 then
			hitFrame += windUp
			windUp = 0
		end
		-- AN ORB HAS NO LANE (2026-12-03, the user's call; a thin red strip
		-- for 0.4 s at first): the Orb Spiral's orbs are read off the orbs
		-- themselves, as the Shaman's are. Only the orb is flown.
		if payload.Effect == SHAMAN_ORB_EFFECT then
			flyStripOrb(payload.Mob, payload.CFrame, payload.Size, payload.SweepFrom, windUp, payload.EffectSpeed)
			return
		end
		if hitFrame <= 0 then
			return
		end
		local placed = jittered(payload.CFrame)
		-- A safe zone sits just over the hit it shelters from, so it shows
		-- through a floor-wide warning.
		local safe = payload.Safe == true
		if safe then
			placed += Vector3.new(0, SAFE_TELEGRAPH_LIFT, 0)
		end
		local followed = payload.Follow
		local follow: FlashFollow? = if followed
			then {
				target = followed,
				mob = payload.Mob,
				lockSeconds = payload.FollowLock or 0,
				lift = placed.Position.Y - payload.CFrame.Position.Y,
				lastRootY = nil,
			}
			else nil
		spawnHitboxFlash(payload.Mob, function(origin: Vector3?)
			return mobHitbox.build(placed, spec, origin, safe)
		end, windUp, hitFrame, payload.SweepFrom, follow)
		if safe then
			markSafeZone(payload.CFrame.Position, windUp)
		end
		-- The attack's own visual down its hitbox (Mob.blink Effect).
		if payload.Effect == WATER_DRAGON_EFFECT then
			flyStripDragon(payload.Mob, payload.CFrame, payload.Size, payload.SweepFrom, windUp, payload.EffectSpeed)
		end
	end)

	-- Abort any lingering hitbox telegraphs when a boss phase change / outro
	-- cutscene begins — the frozen (or dead) mob shouldn't show a danger zone
	-- mid-scene. The server already cancelled the matching damage hitbox +
	-- lunge (MobService AttackInterrupted); this clears the client visual.
	DungeonNetwork.EncounterPhaseStart.On(abortAllHitboxFlashes)
	DungeonNetwork.EncounterOutroStart.On(abortAllHitboxFlashes)

	-- Lunge tween: cosmetic only. Fires only for attacks with
	-- lungeDistance > 0. Server already PivotTo'd authoritatively;
	-- this just smooths the visual jump on the client.
	Combat.MobLunge.On(function(payload)
		local mobModel = payload.Mob
		local goalCFrame = payload.GoalCFrame
		if not mobModel then
			return
		end
		if isLocalDeathCinematicPlaying() then
			return
		end
		-- A client-simulated mob's proxy is invisible; MobRenderController
		-- lunges the rig it draws.
		if mobModel:GetAttribute(Attributes.MobSimId) ~= nil then
			return
		end

		local root = getRoot(mobModel)
		if not root then
			warn("[MobController] Replicated mob model is missing HumanoidRootPart.")
			return
		end

		GameClock.Tween(root, TweenInfo.new(LUNGE_TWEEN_DURATION, Enum.EasingStyle.Cubic), { CFrame = goalCFrame })
			:Play()
	end)

	-- A server mob's LEAP (Combat.MobLeap: the Nine Tailed Beast's Pounce
	-- Stomp), drawn here every frame on the shared clock: a quadratic
	-- Bezier from From to To with its control point Height * 2 over the
	-- midpoint (so it tops out at Height), the nose following the curve.
	-- The server holds the root anchored meanwhile and writes it at To when
	-- the leap is over, which is where this leaves it.
	Combat.MobLeap.On(function(payload)
		local mobModel = payload.Mob
		local root = mobModel and getRoot(mobModel)
		if not mobModel or not root then
			return
		end
		local from, to = payload.From, payload.To
		local level = Vector3.new(to.X, from.Y, to.Z)
		local facing = if (level - from).Magnitude > 0.05
			then CFrame.lookAt(from, level).Rotation
			else root.CFrame.Rotation
		local duration = math.max(payload.Duration, 0.05)
		local connection: RBXScriptConnection
		connection = RunService.RenderStepped:Connect(function()
			if not root.Parent then
				connection:Disconnect()
				return
			end
			local t = math.clamp((GameClock.Now() - payload.StartTime) / duration, 0, 1)
			if payload.Fall then
				-- Straight down, gathering speed.
				root.CFrame = CFrame.new(from:Lerp(to, t * t)) * facing
			else
				local lift = 2 * t * (1 - t) * (payload.Height * 2)
				local pitch = math.rad(LEAP_PITCH_DEGREES) * (1 - 2 * t)
				root.CFrame = CFrame.new(from:Lerp(to, t) + Vector3.new(0, lift, 0))
					* facing
					* CFrame.Angles(pitch, 0, 0)
			end
			if t >= 1 then
				connection:Disconnect()
				root.CFrame = CFrame.new(to) * facing
			end
		end)
	end)

	-- Body fades: see the module header and runMobFade. Not gated on the
	-- death cinematic -- a mob that blooms in behind the cinematic must
	-- still be opaque when it ends.
	Combat.MobFade.On(function(payload)
		if not payload.Mob then
			return
		end
		runMobFade(payload.Mob, payload.Phase, payload.Duration)
	end)

	-- Health bars: every live mob now, and every one that arrives. The
	-- Humanoid wait yields, so each registration runs in its own thread.
	-- The corruption aura rides along for the server rigs.
	for _, mob in MOBS_FOLDER:GetChildren() do
		task.spawn(self._watchMobHealth, self, mob)
		task.spawn(self._dressCorruption, self, mob)
	end
	MOBS_FOLDER.ChildAdded:Connect(function(mob: Instance)
		task.spawn(self._watchMobHealth, self, mob)
		task.spawn(self._dressCorruption, self, mob)
	end)

	-- Ranged projectile cast. Delegates to VFXController's
	-- MobProjectiles dispatcher — each projectile type has its own
	-- per-projectile module (ShamanFireball.lua etc.) that owns the
	-- full client-side trajectory + impact callback. MobController
	-- stays a thin plumbing layer; the actual VFX logic lives co-
	-- located with the player arcane spell modules under VFXController/.
	Combat.MobRangedAttack.On(function(payload)
		local mobModel = payload.Mob
		if not mobModel then
			return
		end
		local projectileName = payload.ProjectileName
		local originCFrame = payload.OriginCFrame
		local targetPosition = payload.TargetPosition
		local castUuid = payload.CastUuid
		local attackConfig = {
			speed = payload.Speed,
			lifetime = payload.Lifetime,
			hitRadius = payload.HitRadius,
			explosionRadius = payload.ExplosionRadius,
			reflected = payload.Reflected == true,
		}
		if isLocalDeathCinematicPlaying() then
			return
		end
		VFXController:RunMobProjectile(projectileName, mobModel, originCFrame, targetPosition, castUuid, attackConfig)
	end)
end

return MobController
