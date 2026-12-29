--!strict
--[[
	Module: MobRenderController.lua
	Description:
	Client half of the CLIENT-SIMULATED mob (server half: MobSimService).

	The server keeps an invisible, anchored proxy per sim mob (hitbox parts
	plus a dormant Humanoid holding health) and streams its movement as
	legs (Mob.blink MobMove). This controller gives every proxy a body:
	  * a local clone of the real rig (the proxy's MobTemplate under
	    GameAssets.Mobs), parented UNDER the proxy, so everything that
	    walks a mob model's descendants (the despawn dissolve, the cutscene
	    dim, the MobHighlight) covers it, and it dies with the proxy
	  * walked every frame along the current leg on the server clock
	    (Shared/Functions/Mob/mobPath), with the proxy's replicated CFrame
	    as the correction: a leg that was lost or drifted gives way to
	    following the proxy
	  * idle / run / damaged / attack animations on a local Animator, the
	    lunge, the face, the death sound and a local ragdoll
	  * the MobHighlight CharacterHighlightController drives, and the
	    overhead health bar MobController tweens (parented on the proxy's
	    Head, drawn on the rig's)
	Nothing here replicates.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

--[ Imports ]--

local MobNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Mob)
local Combat = require(ReplicatedStorage.Submodules.Core.Source.Network.Combat)
local MobData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobData)
local MobFadeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobFadeData)
local MobFaceData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobFaceData)
local CorruptionData = require(ReplicatedStorage.Submodules.Core.Shared.Data.CorruptionData)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local CollisionGroups = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CollisionGroups)
local mobPath = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.mobPath)
local attachCorruptVFX = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.attachCorruptVFX)
local fadeSubtree = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.fadeSubtree)
local Log = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Log)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local MobRenderController = {
	Name = "MobRenderController",
}

--[ Constants ]--

local MOBS_FOLDER = workspace.IgnoreInstances.Mobs
local RIG_NAME = "Rig"
local HEALTH_INTERFACE_NAME = "HealthInterface"
-- No distance cut-off (2026-11-03): the template's 111 studs is measured
-- from the CAMERA, which sits ~61 studs off the player, so mobs toward
-- the screen edges lost their bars.
local HEALTH_INTERFACE_MAX_DISTANCE = math.huge
-- The bar inside it, and its authored height scale (MobController's names).
local HEALTH_BAR_INNER_FRAME_NAME = "InnerFrame"
local HEALTH_BAR_NAME = "RedBar"
local HEALTH_BAR_HEIGHT_SCALE = 1.3
local HIGHLIGHT_NAME = "MobHighlight"

-- Rig parts the proxy already provides; the local copy drops them.
local PROXY_ONLY_PARTS: { [string]: boolean } = { RaycastHitbox = true, MobHitbox = true }

-- A fresh leg starts where the server says the mob is, which can sit a
-- little off where this client drew it -- or, for a knockback, a few
-- studs away on purpose; the gap is carried as an offset
-- that decays at this rate (1/s) instead of snapping. A gap wider than
-- MAX_BLEND_STUDS snaps.
local OFFSET_DECAY_RATE = 10
local MAX_BLEND_STUDS = 8
-- A KNOCKBACK leg (MobSimService: it starts ahead of now, after the
-- stagger) slides its gap out on a timed sine ease-out instead: the
-- decay above puts ~63% of a push on screen in the first 0.1 s, which
-- reads as a snap; this starts at about half that speed and settles.
-- A leg counts as a knockback when it starts more than
-- KNOCKBACK_LEAD_SECONDS ahead (ordinary legs start at or before now).
local KNOCKBACK_SLIDE_SECONDS = 0.3
-- A BIG push slides too, and for longer (2026-11-30). Any gap over
-- MAX_BLEND_STUDS snapped, and a spell's 8 stud throw (Water Dragon, the
-- Rotation's release) on a mob that was walking is just over it: the mob
-- jumped to where it landed, where a sword's 3 studs slid. A knockback
-- now slides up to KNOCKBACK_MAX_BLEND_STUDS, over its length at
-- KNOCKBACK_SLIDE_STUDS_PER_SECOND (never under KNOCKBACK_SLIDE_SECONDS,
-- never over KNOCKBACK_SLIDE_MAX_SECONDS).
local KNOCKBACK_MAX_BLEND_STUDS = 24
local KNOCKBACK_SLIDE_STUDS_PER_SECOND = 16
local KNOCKBACK_SLIDE_MAX_SECONDS = 0.6
local KNOCKBACK_LEAD_SECONDS = 0.03
-- How fast the drawn facing turns toward the leg's (1/s).
local TURN_RATE = 14
-- With no usable leg the rig eases toward the proxy's replicated CFrame.
local FOLLOW_RATE = 12
-- Correction: the proxy is the server's truth. Near players the server
-- moves it every frame; further out only on its thinks (up to
-- CORRECTION_STALE_SECONDS apart), so a walking mob's proxy can
-- legitimately trail the leg by speed x that, plus latency. A leg
-- that keeps this client more than CORRECTION_STUDS past that allowance
-- from the proxy for CORRECTION_SECONDS is dropped.
local CORRECTION_STUDS = 6
local CORRECTION_STALE_SECONDS = 0.5
local CORRECTION_SECONDS = 0.4
-- A leg that arrives for a proxy this client cannot see yet waits this long.
local PENDING_MOVE_SECONDS = 10
-- The cosmetic lunge (MobController's number).
local LUNGE_SECONDS = 0.4

-- Death: the push off the killer and the forward topple (MobBase's
-- impulse and knockback, applied to the local copy).
local DEATH_IMPULSE_PER_MASS = 200 * 0.35
local DEATH_KNOCKBACK_PER_MASS = 2.5
-- Live physics ragdolls at once (2026-11-05): an AoE kill of 20 mobs was
-- ~300 simulated limbs. Past the cap a corpse topples as one anchored
-- piece instead (_die). Fewer on a touch-only device.
local MAX_RAGDOLLS = if UserInputService.TouchEnabled and not UserInputService.KeyboardEnabled then 3 else 8
-- The anchored topple: back by this angle over this long, sinking by this
-- share of the root's height above the ground.
local TOPPLE_ANGLE = math.rad(80)
local TOPPLE_SECONDS = 0.45
local TOPPLE_SINK = 0.6
-- KILLED IN THE AIR (2026-12-03): a mob that dies mid-leap (the Wolf's
-- pounce) comes down to the floor as it dies. Its root stays anchored for
-- a death animation or a topple, and the leap's arc stopped being drawn
-- the moment it died, so the body hung where it was hit and played its
-- death up there. The fall takes this long plus this much per stud of
-- height, up to the cap, speeding up as it goes (a drop, not a glide).
-- Under AIRBORNE_MIN_STUDS it is on the floor already.
local AIRBORNE_MIN_STUDS = 0.1
local DEATH_FALL_BASE_SECONDS = 0.12
local DEATH_FALL_SECONDS_PER_STUD = 0.03
local DEATH_FALL_MAX_SECONDS = 0.35

-- THE BODY CHECK (2026-11-30, after a live mob was seen with no body, only
-- its Shock sparks): every BODY_CHECK_SECONDS each live mob is looked at.
-- One with no rig is given one; one whose rig is still unseen
-- BODY_CHECK_GRACE_SECONDS after it was built (the spawn bloom never
-- landed) is shown at once. Each is logged in Studio with the mob's name,
-- so the cause can be found. A mob hidden on purpose (Phased) is left.
local BODY_CHECK_SECONDS = 1
local BODY_CHECK_GRACE_SECONDS = 3
local BODY_UNSEEN_TRANSPARENCY = 0.99
-- Ragdolls currently simulating (released when their rig goes).
local liveRagdolls = 0

--[ Types ]--

type Lunge = {
	startCFrame: CFrame,
	goalCFrame: CFrame,
	startedAt: number,
	serverTime: number,
}

type Entry = {
	id: number,
	proxy: Model,
	proxyRoot: BasePart,
	rootOffset: number,
	rig: Model?,
	rigRoot: BasePart?,
	-- os.clock() when the rig was built (the body check's grace).
	rigBuiltAt: number?,
	animator: Animator?,
	tracks: { [string]: AnimationTrack },
	attackTracks: { [number]: AnimationTrack },
	move: mobPath.Move?,
	offset: Vector3,
	-- A knockback slide in progress: the gap it started from and when
	-- (os.clock()); drives `offset` while set (KNOCKBACK_SLIDE_SECONDS).
	slideGap: Vector3?,
	slideStartedAt: number?,
	-- How long this slide takes (by its length).
	slideSeconds: number?,
	position: Vector3?,
	yaw: number,
	running: boolean?,
	-- Running after a player (see setRunning).
	chasing: boolean?,
	-- Circling its target (the proxy's FaceUserId; see setRunning).
	strafing: boolean?,
	-- os.clock() it was first seen standing while its walk still plays
	-- (RUN_STOP_GRACE_SECONDS).
	standingSince: number?,
	-- A skinned rig (bones, an AnimationController), and whether it was
	-- attacking on the last frame.
	skinned: boolean?,
	wasAttacking: boolean?,
	divergedFor: number,
	lunge: Lunge?,
	-- The wind streaming off a charging mob (see CHARGE TRAILS).
	chargeTrails: BasePart?,
	-- The PounceEnd its landing animation last played for.
	pounceLandedAt: number?,
	-- MobData spawnFollowsGround: the rig's bones, the lowest one's height
	-- above the root at rest, and how far the body is drawn below its
	-- standing height while the entrance plays (see SPAWN_FOLLOW_RATE).
	spawnBones: { Bone }?,
	spawnRestLowest: number?,
	spawnDrop: number?,
	-- MobData runExaggeration / an attack's exaggeration: the rig's bones,
	-- each one's pose as the Animator left it and as it was then drawn
	-- (see exaggerate).
	exaggerateBones: { Bone }?,
	exaggerateBase: { [Bone]: CFrame }?,
	exaggerateWritten: { [Bone]: CFrame }?,
	-- The bones MobData exaggerationHold leaves as authored.
	exaggerateHeld: { [Bone]: boolean }?,
	-- Held props (a skinned rig's shield and sword): pinned to their hand
	-- bone every frame (see pinProps), `offset` from the bone to the part.
	props: { { part: BasePart, bone: Bone, offset: CFrame } }?,
	dead: boolean,
	lastHealth: number,
	connections: { RBXScriptConnection },
}

--[ State ]--

MobRenderController._entries = {} :: { [number]: Entry }
MobRenderController._byProxy = {} :: { [Model]: Entry }
MobRenderController._pendingMoves = {} :: { [number]: { move: mobPath.Move, receivedAt: number } }
MobRenderController._warnedTemplates = {} :: { [string]: boolean }

--[ Helpers ]--

-- CHARGE TRAILS (2026-12-02): the Water Dragon's wind trails
-- (GameAssets.VFX.WaterDragonWindTrails: beams streaming back along +Z),
-- shrunk to a mob and kept on the body the player sees while it charges.
-- A death sound's pitch range (MobService MOB_SOUND_PITCH_MIN / MAX).
local DEATH_SOUND_PITCH_MIN = 0.9
local DEATH_SOUND_PITCH_MAX = 1.12
local CHARGING_UNTIL_ATTRIBUTE = "ChargingUntil"
-- A death animation is frozen this long before its end (see _die).
local DEATH_HOLD_MARGIN = 1 / 30
-- MobData deathFollowsGround: how quickly the root eases down after the
-- body (a share of the gap closed per second), and for how long it may.
local DEATH_FOLLOW_RATE = 30
local DEATH_FOLLOW_MAX_SECONDS = 4
-- MobData spawnFollowsGround: the same for the entrance, the body rising
-- as it gets up (its first frame is placed at once, with no ease).
local SPAWN_FOLLOW_RATE = 30
-- An exaggeration this close to none is no exaggeration (see exaggerate).
local EXAGGERATE_MIN = 0.001
-- No bone is turned further than this from the idle pose, so a big
-- authored swing never wraps round the other way (1.5 times a swing
-- past about 120 degrees did: an arm flipped up for a frame).
local EXAGGERATE_MAX_ANGLE = math.rad(170)
-- How long a weighted run (MobData runWeight) takes to blend in and out.
local RUN_BLEND_SECONDS = 0.2
-- The default fade-in of an animation track, named for a Play call that
-- also gives a speed.
local ATTACK_FADE_IN_SECONDS = 0.1
-- Set by MobSimService on a support mob as it casts: true when the square
-- is on a player (keep in step).
local SUPPORT_ON_PLAYER_ATTRIBUTE = "SupportCastOnPlayer"
-- How long an attack animation takes to let go once its attack is over.
local ATTACK_RELEASE_SECONDS = 0.2
-- The idle is never taken to nothing under a full-strength run.
local IDLE_UNDER_RUN_MIN_WEIGHT = 0.001
-- THE WALK PLAYS THROUGH (2026-12-09): a mob that stops for less than
-- this keeps its walk going. A strafing mob stands a frame or two
-- between legs, and each stop put it to idle and each leg restarted the
-- walk from its first frame, so the cycle never played out.
local RUN_STOP_GRACE_SECONDS = 0.3
-- A mob is CHASING when its leg is at least this share of its walk speed
-- (MobSimService: a roaming mob walks at half of it). The client is told
-- a leg's speed, not the mob's state; a heavily slowed chase reads as a
-- roam.
local CHASE_SPEED_SHARE = 0.75
-- A skinned rig's Head, on the drawn copy (see _buildRig).
local SKINNED_HEAD_STUDS = 0.05
local POUNCE_START_ATTRIBUTE = "PounceStart"
local POUNCE_END_ATTRIBUTE = "PounceEnd"
local POUNCE_HEIGHT_ATTRIBUTE = "PounceHeight"
-- How far a pouncing mob tips: nose up as it leaves, nose down as it lands.
local POUNCE_PITCH_DEGREES = 30
local CHARGE_TRAILS_ASSET = "WaterDragonWindTrails"
local CHARGE_TRAILS_SCALE = 0.35 -- 0.25 at first
local CHARGE_TRAILS_FADE_SECONDS = 0.45

local function buildChargeTrails(): BasePart?
	local template = ReplicatedStorage.GameAssets.VFX:FindFirstChild(CHARGE_TRAILS_ASSET)
	if not template or not template:IsA("BasePart") then
		return nil
	end
	local trails = template:Clone()
	trails.Anchored = true
	trails.CanCollide = false
	trails.CanQuery = false
	trails.CanTouch = false
	trails.Transparency = 1
	for _, descendant in trails:GetDescendants() do
		if descendant:IsA("Attachment") then
			descendant.Position *= CHARGE_TRAILS_SCALE
		elseif descendant:IsA("Beam") then
			descendant.Width0 *= CHARGE_TRAILS_SCALE
			descendant.Width1 *= CHARGE_TRAILS_SCALE
			descendant.CurveSize0 *= CHARGE_TRAILS_SCALE
			descendant.CurveSize1 *= CHARGE_TRAILS_SCALE
		end
	end
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	trails.Parent = (ignore and ignore:FindFirstChild("ArcaneSpells")) or ignore or workspace
	return trails
end

-- Lets a mob's trails go: they stay where the charge ended and FADE over
-- CHARGE_TRAILS_FADE_SECONDS (they were destroyed on the spot at first,
-- which read as a pop).
local function dropChargeTrails(entry: Entry)
	local trails = entry.chargeTrails
	if not trails then
		return
	end
	entry.chargeTrails = nil
	local beams: { { beam: Beam, shown: NumberSequence } } = {}
	for _, descendant in trails:GetDescendants() do
		if descendant:IsA("Beam") then
			table.insert(beams, { beam = descendant, shown = descendant.Transparency })
		end
	end
	local started = os.clock()
	local connection: RBXScriptConnection
	connection = RunService.RenderStepped:Connect(function()
		local share = math.clamp((os.clock() - started) / CHARGE_TRAILS_FADE_SECONDS, 0, 1)
		if share >= 1 or not trails.Parent then
			connection:Disconnect()
			trails:Destroy()
			return
		end
		for _, faded in beams do
			local keypoints = {}
			for _, keypoint in faded.shown.Keypoints do
				table.insert(
					keypoints,
					NumberSequenceKeypoint.new(keypoint.Time, 1 - (1 - keypoint.Value) * (1 - share))
				)
			end
			faded.beam.Transparency = NumberSequence.new(keypoints)
		end
	end)
end

local function lerpAngle(from: number, to: number, alpha: number): number
	local delta = (to - from + math.pi) % (2 * math.pi) - math.pi
	return from + delta * alpha
end

local function moveFromPayload(payload): mobPath.Move
	return mobPath.new(payload.StartTime, payload.Speed, payload.Start, payload.Points, payload.Yaw)
end

function MobRenderController._findTemplate(self: typeof(MobRenderController), path: string): Model?
	local node: Instance? = ReplicatedStorage.GameAssets.Mobs
	for _, segment in string.split(path, "/") do
		node = node and node:FindFirstChild(segment)
	end
	if node and node:IsA("Model") then
		return node
	end
	if not self._warnedTemplates[path] then
		self._warnedTemplates[path] = true
		warn("[MobRenderController] No mob template at GameAssets.Mobs/" .. path)
	end
	return nil
end

--[ Rig ]--

-- The local copy of the real rig: anchored at the root, every other part
-- hanging off it by its joints, nothing collidable or queryable, no tags
-- (it must never read as a second mob), the proxy-only parts dropped.
function MobRenderController._buildRig(self: typeof(MobRenderController), entry: Entry)
	local proxy = entry.proxy
	local templatePath = proxy:GetAttribute(Attributes.MobTemplate)
	if type(templatePath) ~= "string" then
		return
	end
	local template = self:_findTemplate(templatePath)
	if not template then
		return
	end

	local rig = template:Clone()
	rig.Name = RIG_NAME
	-- On the zombie rig in place of its old R6 model (MobData legacyRig,
	-- 2026-12-19): recoloured so it reads as itself (as MobSpawnService
	-- _dressClone does for the server's rigs).
	local legacy = MobData[proxy.Name] :: any
	legacy = legacy and legacy.legacyRig
	if legacy and legacy.fallbackTint and template.Name == legacy.fallback and template.Name ~= legacy.templates[1] then
		for _, part in rig:GetDescendants() do
			if part:IsA("SurfaceAppearance") then
				part:Destroy()
			elseif part:IsA("MeshPart") then
				part.TextureID = ""
				part.Color = legacy.fallbackTint
			elseif part:IsA("BasePart") and part.Transparency < 1 then
				part.Color = legacy.fallbackTint
			end
		end
	end
	for _, tag in rig:GetTags() do
		rig:RemoveTag(tag)
	end
	for name in PROXY_ONLY_PARTS do
		local part = rig:FindFirstChild(name)
		if part then
			part:Destroy()
		end
	end

	local rigRoot = rig:FindFirstChild("HumanoidRootPart")
	if not rigRoot or not rigRoot:IsA("BasePart") then
		rig:Destroy()
		return
	end
	-- A SKINNED RIG'S HELPER PARTS (2026-12-02, the Boar and the Wolf). Its
	-- template carries an invisible Torso (a box over the whole body) and
	-- Head for the server's proxy; here they are only in the way. Every
	-- fade that brings a mob into sight sets its parts to 0, and the Torso
	-- came up as a studded block with the animal inside it. The Torso is
	-- dropped from the drawn copy; the Head (the health bar hangs on it)
	-- is shrunk to a speck, so no fade can show it.
	if rig:FindFirstChildOfClass("AnimationController") then
		for _, child in rig:GetChildren() do
			if child:IsA("BasePart") and child ~= rigRoot and child.Transparency >= 1 then
				if child.Name == "Head" then
					child.Size = Vector3.one * SKINNED_HEAD_STUDS
				else
					child:Destroy()
				end
			end
		end
	end
	for _, descendant in rig:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.Anchored = descendant == rigRoot
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
		end
	end
	rig.PrimaryPart = rigRoot
	-- HELD PROPS ARE PINNED (2026-12-10). A prop on a RigidConstraint to a
	-- bone (the Sentinel's shield and sword) was put in place by physics,
	-- which trailed a fast arm (the shield left his forearm). It is
	-- anchored and set on its bone every frame instead (pinProps).
	local props = {}
	for _, constraint in rig:GetDescendants() do
		if constraint:IsA("RigidConstraint") then
			local bone, grip = constraint.Attachment0, constraint.Attachment1
			local part = grip and grip.Parent
			if bone and bone:IsA("Bone") and part and part:IsA("BasePart") then
				constraint.Enabled = false
				part.Anchored = true
				table.insert(props, { part = part, bone = bone, offset = (grip :: Attachment).CFrame:Inverse() })
			end
		end
	end
	entry.props = if #props > 0 then props else nil

	local humanoid = rig:FindFirstChildOfClass("Humanoid")
	local animator: Animator? = nil
	if humanoid then
		humanoid.EvaluateStateMachine = false
		humanoid.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
		humanoid.HealthDisplayType = Enum.HumanoidHealthDisplayType.AlwaysOff
		animator = humanoid:FindFirstChildOfClass("Animator")
		if not animator then
			local created = Instance.new("Animator")
			created.Parent = humanoid
			animator = created
		end
	end
	-- A SKINNED RIG (2026-12-02, the Boar and the Wolf): one mesh with
	-- bones and no Humanoid; its Animator hangs off an AnimationController.
	if not animator then
		local controller = rig:FindFirstChildOfClass("AnimationController")
		if controller then
			animator = controller:FindFirstChildOfClass("Animator")
			if not animator then
				local created = Instance.new("Animator")
				created.Parent = controller
				animator = created
			end
			entry.skinned = true
		end
	end

	local head = rig:FindFirstChild("Head")
	local face = head and head:FindFirstChild("Face")
	if face and face:IsA("Decal") then
		face.Texture = MobFaceData.Alive[entry.id % #MobFaceData.Alive + 1]
	end

	-- Born invisible, bloomed in (MobBase's spawn fade, run locally).
	-- A part AUTHORED invisible (a skinned rig's Torso and Head: only
	-- there for the proxy and the health bar) is left out, or the fade
	-- would bring it into sight as a grey block.
	local authoredHidden: { [Instance]: boolean } = {}
	for _, descendant in rig:GetDescendants() do
		if descendant:IsA("BasePart") and not MobFadeData.SpawnFadeExcludedParts[descendant.Name] then
			if descendant.Transparency >= 1 then
				authoredHidden[descendant] = true
			else
				descendant.Transparency = 1
			end
		end
	end

	local cframe = entry.proxyRoot.CFrame
	rigRoot.CFrame = cframe
	entry.position = cframe.Position
	local look = cframe.LookVector
	entry.yaw = mobPath.yawFromDirection(look) or 0
	rig.Parent = proxy

	entry.rig = rig
	entry.rigRoot = rigRoot
	entry.rigBuiltAt = os.clock()
	entry.animator = animator

	fadeSubtree(rig, {
		targetTransparency = 0,
		tweenInfo = TweenInfo.new(MobFadeData.SpawnFadeSeconds, MobFadeData.EasingStyle, MobFadeData.EasingDirection),
		skip = function(part)
			return MobFadeData.SpawnFadeExcludedParts[part.Name] == true or authoredHidden[part] == true
		end,
	})

	self:_loadAnimations(entry)
	self:_dressProxy(entry, head)
	if proxy:GetAttribute(Attributes.Corrupted) == true then
		attachCorruptVFX(rig, rigRoot)
	end

	-- Status emitters (StatusConditionService clones them into the mob's
	-- root) ride the rig's root here instead: the proxy root only moves
	-- when the server thinks, so world-space particles would trail the body
	-- in steps. A local reparent; the server's Destroy still removes them.
	local function adoptEmitter(child: Instance)
		if child:IsA("ParticleEmitter") and rig.Parent then
			child.Parent = rigRoot
		end
	end
	for _, child in entry.proxyRoot:GetChildren() do
		adoptEmitter(child)
	end
	table.insert(entry.connections, entry.proxyRoot.ChildAdded:Connect(adoptEmitter))
end

function MobRenderController._loadAnimations(_self: typeof(MobRenderController), entry: Entry)
	local animator = entry.animator
	local data = MobData[entry.proxy.Name]
	if not animator or not data then
		return
	end
	local locomotion: { [string]: Animation? } = { idle = data.idle, run = data.run, damaged = data.damaged }
	for key, animation in locomotion do
		if animation then
			local track = animator:LoadAnimation(animation)
			-- The walk and the idle always loop (2026-12-09: an upload not
			-- marked looping played its cycle once and stopped).
			if key == "idle" or key == "run" then
				track.Looped = true
			end
			entry.tracks[key] = track
		end
	end
	for index, attack in data.genericAttacks or {} do
		if attack.animation then
			entry.attackTracks[index] = animator:LoadAnimation(attack.animation)
		end
		-- MobData `playerAnimation` (2026-12-08, the Healer's Swipe): the
		-- support cast's look when its square is on a player, kept at the
		-- attack's negative index (see attackTrackKey).
		if attack.playerAnimation then
			entry.attackTracks[-index] = animator:LoadAnimation(attack.playerAnimation)
		end
		-- MobData chargeAnimation / landAnimation (the Boar's charge, the
		-- Wolf's bite): the first attack that names one.
		if attack.chargeAnimation and not entry.tracks.charge then
			entry.tracks.charge = animator:LoadAnimation(attack.chargeAnimation)
		end
		if attack.landAnimation and not entry.tracks.land then
			entry.tracks.land = animator:LoadAnimation(attack.landAnimation)
		end
	end
	if data.deathAnimation then
		entry.tracks.death = animator:LoadAnimation(data.deathAnimation)
	end
	-- ONE LAYER EACH (2026-12-02: the skinned rigs' animations overlapped).
	-- An uploaded animation keeps whatever priority it was saved with,
	-- often the same one for all of them, and tracks of one priority are
	-- mixed together. A skinned rig's are set here: the idle and the run
	-- share the bottom layer (setRunning blends them by weight), the flinch
	-- sits over that, and an attack over both. The older rigs keep the
	-- priorities they were authored with.
	if entry.skinned then
		for key, track in entry.tracks do
			track.Priority = if key == "damaged"
				then Enum.AnimationPriority.Action
				elseif key == "idle" or key == "run" then Enum.AnimationPriority.Idle
				elseif key == "death" then Enum.AnimationPriority.Action4
				else Enum.AnimationPriority.Action2
		end
		for _, track in entry.attackTracks do
			track.Priority = Enum.AnimationPriority.Action2
		end
	end
	local idle = entry.tracks.idle
	if idle then
		idle:Play()
	end
	-- Its entrance, once, over the idle (MobData spawnAnimation). Kept, so
	-- its first attack can cut it short (_onAction).
	if data.spawnAnimation then
		local spawn = animator:LoadAnimation(data.spawnAnimation)
		spawn.Looped = false
		spawn.Priority = Enum.AnimationPriority.Action
		spawn:Play(0)
		entry.tracks.spawn = spawn
	end
	entry.running = false
end

-- The two client-side pieces other controllers look for on the proxy:
-- the MobHighlight (CharacterHighlightController waits for it, and with
-- no Adornee it covers the rig underneath) and the overhead bar
-- (MobController tweens it; it lives on the proxy's Head and is drawn on
-- the rig's).
function MobRenderController._dressProxy(_self: typeof(MobRenderController), entry: Entry, rigHead: Instance?)
	local proxy = entry.proxy
	if not proxy:FindFirstChild(HIGHLIGHT_NAME) then
		local highlight = Instance.new("Highlight")
		highlight.Name = HIGHLIGHT_NAME
		highlight.FillColor = Color3.fromRGB(255, 255, 255)
		highlight.FillTransparency = 1
		highlight.OutlineTransparency = 1
		highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
		-- Off until CharacterHighlightController has a layer to draw
		-- (2026-11-05): an Enabled Highlight is its own render pass even
		-- fully transparent, one per mob, costly on mobile.
		highlight.Enabled = false
		highlight.Parent = proxy
	end

	local proxyHead = proxy:FindFirstChild("Head")
	-- A bar left by an earlier rig (the proxy streamed out and back in, or
	-- the body check rebuilt the rig) still points at that rig's head, which
	-- is gone: nothing draws. It is pointed at this one (2026-11-30).
	local kept = proxyHead and proxyHead:FindFirstChild(HEALTH_INTERFACE_NAME)
	if kept and kept:IsA("BillboardGui") and rigHead and rigHead:IsA("BasePart") then
		kept.Adornee = rigHead
	end
	if proxyHead and not kept then
		local healthInterface = ReplicatedStorage.GameAssets.BillboardGuis.HealthInterface:Clone() :: BillboardGui
		healthInterface.MaxDistance = HEALTH_INTERFACE_MAX_DISTANCE
		if rigHead and rigHead:IsA("BasePart") then
			healthInterface.Adornee = rigHead
		end
		healthInterface.Enabled = false
		-- Sized to the live health now: MobController sizes the bar when it
		-- first sees the mob, which can be before this billboard exists, and
		-- otherwise only on the next hit (a late joiner saw a full bar).
		local humanoid = proxy:FindFirstChildOfClass("Humanoid")
		local inner = healthInterface:FindFirstChild(HEALTH_BAR_INNER_FRAME_NAME)
		local bar = inner and inner:FindFirstChild(HEALTH_BAR_NAME)
		if humanoid and bar and bar:IsA("GuiObject") then
			local ratio = if humanoid.MaxHealth > 0 then humanoid.Health / humanoid.MaxHealth else 0
			bar.Size = UDim2.fromScale(math.clamp(ratio, 0, 1), HEALTH_BAR_HEIGHT_SCALE)
			healthInterface.Enabled = ratio < 1
		end
		healthInterface.Parent = proxyHead
	end
end

function MobRenderController._healthInterface(_self: typeof(MobRenderController), entry: Entry): BillboardGui?
	local proxyHead = entry.proxy:FindFirstChild("Head")
	local interface = proxyHead and proxyHead:FindFirstChild(HEALTH_INTERFACE_NAME)
	return if interface and interface:IsA("BillboardGui") then interface else nil
end

--[ Tracking ]--

function MobRenderController._track(self: typeof(MobRenderController), proxy: Instance)
	if not proxy:IsA("Model") or self._byProxy[proxy] then
		return
	end
	local id = proxy:GetAttribute(Attributes.MobSimId)
	if type(id) ~= "number" then
		return
	end
	local root = proxy.PrimaryPart or proxy:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then
		return
	end
	local offsetAttribute = proxy:GetAttribute(Attributes.MobRootOffset)
	local humanoid = proxy:FindFirstChildOfClass("Humanoid")

	local entry: Entry = {
		id = id,
		proxy = proxy,
		proxyRoot = root,
		rootOffset = if type(offsetAttribute) == "number" then offsetAttribute else 3,
		rig = nil,
		rigRoot = nil,
		animator = nil,
		tracks = {},
		attackTracks = {},
		move = nil,
		offset = Vector3.zero,
		position = nil,
		yaw = 0,
		running = nil,
		divergedFor = 0,
		lunge = nil,
		chargeTrails = nil,
		pounceLandedAt = nil,
		dead = false,
		lastHealth = if humanoid then humanoid.Health else 0,
		connections = {},
	}

	-- A proxy that streams back in after its mob died has no body to draw.
	if humanoid and humanoid.Health <= 0 then
		return
	end

	-- An older entry for the same id (the proxy streamed out and back in
	-- as a new instance) gives way.
	local stale = self._entries[id]
	if stale then
		self:_untrack(stale)
	end
	self._entries[id] = entry
	self._byProxy[proxy] = entry

	local pending = self._pendingMoves[id]
	if pending then
		self._pendingMoves[id] = nil
		entry.move = pending.move
	end

	self:_buildRig(entry)

	if humanoid then
		table.insert(
			entry.connections,
			humanoid.HealthChanged:Connect(function(health: number)
				self:_onHealthChanged(entry, health)
			end)
		)
	end
	table.insert(
		entry.connections,
		proxy.AncestryChanged:Connect(function()
			if not proxy:IsDescendantOf(workspace) then
				self:_untrack(entry)
			end
		end)
	)
end

function MobRenderController._untrack(self: typeof(MobRenderController), entry: Entry)
	dropChargeTrails(entry)
	if self._entries[entry.id] == entry then
		self._entries[entry.id] = nil
	end
	if self._byProxy[entry.proxy] == entry then
		self._byProxy[entry.proxy] = nil
	end
	for _, connection in entry.connections do
		connection:Disconnect()
	end
	table.clear(entry.connections)

	-- The rig goes with the entry (a replaced entry must not leave a frozen
	-- second body behind). Status emitters it adopted go back to the proxy
	-- root first, while the proxy is still in the world.
	local rig, rigRoot = entry.rig, entry.rigRoot
	if rig then
		if rigRoot and entry.proxy:IsDescendantOf(workspace) then
			for _, child in rigRoot:GetChildren() do
				if child:IsA("ParticleEmitter") then
					child.Parent = entry.proxyRoot
				end
			end
		end
		rig:Destroy()
		entry.rig = nil
		entry.rigRoot = nil
	end
end

--[ Reactions ]--

function MobRenderController._onHealthChanged(self: typeof(MobRenderController), entry: Entry, health: number)
	local wasHealth = entry.lastHealth
	entry.lastHealth = health
	if health >= wasHealth or entry.dead then
		return
	end
	local interface = self:_healthInterface(entry)
	if interface and not interface.Enabled and health > 0 then
		interface.Enabled = true
	end
	-- The flinch, unless the mob is mid-swing (SuperArmor), as MobBase did.
	if health > 0 and entry.proxy:GetAttribute(Attributes.SuperArmor) ~= true then
		local damaged = entry.tracks.damaged
		if damaged then
			damaged:Play()
		end
	end
end

function MobRenderController._onMove(self: typeof(MobRenderController), payload)
	local move = moveFromPayload(payload)
	local entry = self._entries[payload.Id]
	if not entry then
		local pending = self._pendingMoves[payload.Id]
		if not pending or pending.move.startTime <= move.startTime then
			self._pendingMoves[payload.Id] = { move = move, receivedAt = GameClock.Now() }
		end
		return
	end
	-- Unreliable: an older leg can arrive after a newer one.
	local current = entry.move
	if current and move.startTime < current.startTime then
		return
	end

	-- Carry the gap between where this client drew the mob and where the
	-- new leg says it is, and let it decay (no snap on every new leg).
	local position = entry.position
	if position then
		local now = GameClock.Now()
		local ground = mobPath.sample(move, now)
		local gap = position - (ground + Vector3.new(0, entry.rootOffset, 0))
		local knocked = move.startTime > now + KNOCKBACK_LEAD_SECONDS
		local blendLimit = if knocked then KNOCKBACK_MAX_BLEND_STUDS else MAX_BLEND_STUDS
		entry.offset = if gap.Magnitude <= blendLimit then gap else Vector3.zero
		if knocked and entry.offset ~= Vector3.zero then
			entry.slideGap = entry.offset
			entry.slideStartedAt = GameClock.Now()
			entry.slideSeconds = math.clamp(
				gap.Magnitude / KNOCKBACK_SLIDE_STUDS_PER_SECOND,
				KNOCKBACK_SLIDE_SECONDS,
				KNOCKBACK_SLIDE_MAX_SECONDS
			)
		else
			entry.slideGap = nil
			entry.slideStartedAt = nil
		end
	end
	entry.move = move
	entry.divergedFor = 0
	local lunge = entry.lunge
	if lunge and move.startTime >= lunge.serverTime then
		entry.lunge = nil
	end
end

function MobRenderController._onAction(self: typeof(MobRenderController), payload)
	local entry = self._entries[payload.Id]
	if not entry then
		return
	end
	if payload.Kind == "Attack" then
		-- The swing replaces locomotion (MobBase stopped every non-attack
		-- track): no legs running under it. Cleared so the next frame after
		-- the attack picks run or idle afresh.
		-- A SKINNED RIG KEEPS ITS IDLE UNDER THE SWING (2026-12-08, the
		-- Sentinel): the attack sits a layer above it and covers it whole,
		-- and when an attack animation runs out before the attack does, the
		-- idle shows instead of the bind pose (a T-pose for a moment).
		for _, key in { "run", "idle" } do
			local locomotion = entry.tracks[key]
			if locomotion then
				if key == "idle" and entry.skinned then
					if not locomotion.IsPlaying then
						locomotion:Play()
					end
					locomotion:AdjustWeight(1, ATTACK_FADE_IN_SECONDS)
				else
					locomotion:Stop()
				end
			end
		end
		-- On a skinned rig nothing else plays under the attack either: its
		-- entrance, a flinch, or the last attack's tail.
		local attackData = MobData[entry.proxy.Name]
		local attack = attackData and attackData.genericAttacks and attackData.genericAttacks[payload.AttackIndex]
		-- A support cast on a player plays its own animation where it has
		-- one (MobSimService sets SUPPORT_ON_PLAYER_ATTRIBUTE first).
		local onPlayer = attack ~= nil
			and attack.playerAnimation ~= nil
			and entry.proxy:GetAttribute(SUPPORT_ON_PLAYER_ATTRIBUTE) == true
		local trackKey = if onPlayer then -payload.AttackIndex else payload.AttackIndex
		if entry.skinned then
			for _, key in { "spawn", "damaged", "land", "charge" } do
				local other = entry.tracks[key]
				if other and other.IsPlaying then
					other:Stop(0.1)
				end
			end
			for index, other in entry.attackTracks do
				if index ~= trackKey and other.IsPlaying then
					other:Stop(0.1)
				end
			end
		end
		entry.running = nil
		local track = entry.attackTracks[trackKey]
		if track then
			-- MobData `animationSpeed` (`playerAnimationSpeed` for the
			-- player cast): the attack's animation played slower or faster
			-- than it was made (1 when not given).
			local speed = attack and (if onPlayer then attack.playerAnimationSpeed else attack.animationSpeed)
			if speed then
				track:Play(ATTACK_FADE_IN_SECONDS, 1, speed)
			else
				track:Play()
			end
		end
	elseif payload.Kind == "Death" then
		self:_die(entry, payload.Direction)
	end
end

function MobRenderController._onLunge(
	self: typeof(MobRenderController),
	payload: { Mob: Model?, StartCFrame: CFrame, GoalCFrame: CFrame, ServerTime: number }
)
	local proxy = payload.Mob
	local entry = proxy and self._byProxy[proxy]
	if not entry or entry.dead then
		return
	end
	entry.slideGap = nil
	entry.slideStartedAt = nil
	entry.lunge = {
		startCFrame = payload.StartCFrame,
		goalCFrame = payload.GoalCFrame,
		startedAt = GameClock.Now(),
		serverTime = payload.ServerTime,
	}
	entry.offset = Vector3.zero
end

-- Where the rig's lowest bone sits below its root at rest (feet on the
-- floor), from the Bone.CFrame chain, so a pose being played does not count.
local function restLowestOf(rig: Model, rigRoot: BasePart): number
	local lowest = math.huge
	for _, descendant in rig:GetDescendants() do
		if descendant:IsA("Bone") then
			local cframe = descendant.CFrame
			local parent = descendant.Parent
			while parent and parent:IsA("Bone") do
				cframe = parent.CFrame * cframe
				parent = parent.Parent
			end
			if parent and parent:IsA("BasePart") then
				lowest = math.min(lowest, (parent.CFrame * cframe).Position.Y - rigRoot.Position.Y)
			end
		end
	end
	return if lowest == math.huge then 0 else lowest
end

-- Lets a frozen body down until its lowest bone is `gap` above where its
-- feet stood at rest (MobData deathHoldAt).
local DEATH_SETTLE_SECONDS = 0.2
local function settleOnFloor(rig: Model, rigRoot: BasePart, restLowest: number, gap: number)
	local lowest = math.huge
	for _, descendant in rig:GetDescendants() do
		if descendant:IsA("Bone") then
			lowest = math.min(lowest, descendant.TransformedWorldCFrame.Position.Y - rigRoot.Position.Y)
		end
	end
	local drop = lowest - restLowest - gap
	if lowest == math.huge or drop <= 0.01 then
		return
	end
	GameClock.Tween(rigRoot, TweenInfo.new(DEATH_SETTLE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
		CFrame = rigRoot.CFrame - Vector3.new(0, drop, 0),
	}):Play()
end

-- The local ragdoll: every Motor6D becomes a ball socket at the same joint,
-- the root lets go, and the body takes MobBase's death push.
function MobRenderController._die(self: typeof(MobRenderController), entry: Entry, direction: Vector3?)
	if entry.dead then
		return
	end
	entry.dead = true
	entry.lunge = nil
	dropChargeTrails(entry)

	local interface = self:_healthInterface(entry)
	if interface then
		interface.Enabled = false
	end
	local highlight = entry.proxy:FindFirstChild(HIGHLIGHT_NAME)
	if highlight then
		highlight:Destroy()
	end

	local rig, rigRoot = entry.rig, entry.rigRoot
	if not rig or not rigRoot then
		return
	end
	local animator = entry.animator
	if animator then
		for _, track in animator:GetPlayingAnimationTracks() do
			track:Stop(0)
		end
	end

	local head = rig:FindFirstChild("Head")
	local face = head and head:FindFirstChild("Face")
	if face and face:IsA("Decal") then
		face.Texture = MobFaceData.Dead
	end

	-- A corrupted corpse stops burning.
	local corruption = rig:FindFirstChild(CorruptionData.VFXName)
	if corruption then
		for _, emitter in corruption:GetDescendants() do
			if emitter:IsA("ParticleEmitter") then
				emitter.Enabled = false
			end
		end
	end

	local data = MobData[entry.proxy.Name]
	if data and data.deathSound then
		local sound = (data.deathSound :: Sound):Clone()
		-- At a pitch of its own (2026-12-02: every mob sound is).
		sound.PlaybackSpeed = DEATH_SOUND_PITCH_MIN + math.random() * (DEATH_SOUND_PITCH_MAX - DEATH_SOUND_PITCH_MIN)
		sound.Parent = rigRoot
		sound:Play()
	end

	-- Where it would be standing: entry.position is the floor under a leap
	-- (_step lifts only what it draws), level and facing the way it went.
	local floorPosition: Vector3 = entry.position or rigRoot.Position
	local floorCFrame = CFrame.new(floorPosition) * CFrame.Angles(0, entry.yaw, 0)
	local height = rigRoot.Position.Y - floorPosition.Y
	local airborne = height > AIRBORNE_MIN_STUDS

	-- ITS OWN DEATH (MobData deathAnimation: the skinned rigs, which have
	-- no joints to turn into a ragdoll). It plays where the mob stands, root
	-- still anchored, and is frozen on its last frame (a track that runs
	-- out drops back to the idle pose); the corpse then goes on the usual
	-- timer.
	local deathTrack = entry.tracks.death
	if deathTrack then
		deathTrack.Looped = false
		deathTrack.Priority = Enum.AnimationPriority.Action4
		deathTrack:Play(0.1)
		local holdRestLowest = if data and data.deathHoldAt then restLowestOf(rig, rigRoot) else 0
		if airborne then
			local seconds =
				math.min(DEATH_FALL_BASE_SECONDS + height * DEATH_FALL_SECONDS_PER_STUD, DEATH_FALL_MAX_SECONDS)
			GameClock.Tween(rigRoot, TweenInfo.new(seconds, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
				CFrame = floorCFrame,
			}):Play()
		end
		-- ON THE FLOOR THROUGH IT (MobData deathFollowsGround, 2026-12-08:
		-- the Sentinel and the Shaman). Their deaths are made in place: the
		-- hips keep their height as the legs fold, so a kneeling body hung
		-- in the air. While it plays the root follows the lowest bone, down
		-- and back up, so that bone stays where the feet stand at rest: on
		-- the ground from the first frame (it eased down from standing
		-- height, never back up, for an hour that day).
		if data and data.deathFollowsGround and not airborne then
			local bones: { Bone } = {}
			for _, descendant in rig:GetDescendants() do
				if descendant:IsA("Bone") then
					table.insert(bones, descendant)
				end
			end
			local restLowest = math.huge
			for _, bone in bones do
				restLowest = math.min(restLowest, bone.WorldPosition.Y - rigRoot.Position.Y)
			end
			local dropped = 0
			local followUntil = os.clock() + DEATH_FOLLOW_MAX_SECONDS
			local follow: RBXScriptConnection
			follow = RunService.Heartbeat:Connect(function(deltaTime: number)
				if not rig.Parent or entry.rigRoot ~= rigRoot or os.clock() > followUntil or #bones == 0 then
					follow:Disconnect()
					return
				end
				local lowest = math.huge
				for _, bone in bones do
					lowest = math.min(lowest, bone.TransformedWorldCFrame.Position.Y - rigRoot.Position.Y)
				end
				local want = math.max(lowest - restLowest, 0)
				local step = (want - dropped) * math.min(deltaTime * DEATH_FOLLOW_RATE, 1)
				if math.abs(step) > 0.001 then
					dropped += step
					rigRoot.CFrame -= Vector3.new(0, step, 0)
				end
			end)
		end
		-- CUT SHORT (MobData deathHoldAt, 2026-12-11: the Wolf). Its death
		-- somersaults on past upside down and ends nose to the sky, which
		-- read as two flips: it is frozen at that time instead (on its
		-- back), and the body is let down onto the floor from there.
		local holdAt: number? = data and data.deathHoldAt
		local settleGap: number = data and data.deathSettleGap or 0
		local hold: RBXScriptConnection
		hold = RunService.Heartbeat:Connect(function(deltaTime: number)
			if not rig.Parent or not deathTrack.IsPlaying then
				hold:Disconnect()
				return
			end
			local length = deathTrack.Length
			if length <= 0 then
				return
			end
			local stopAt = length - DEATH_HOLD_MARGIN
			if holdAt then
				stopAt = math.min(holdAt, stopAt)
			end
			if deathTrack.TimePosition + deltaTime * deathTrack.Speed >= stopAt then
				-- Through GameClock, so the stop is the track's OWN speed
				-- (2026-12-27: a bare AdjustSpeed(0) left its recorded speed
				-- at 1, and the next change of the time scale, a kill's slow
				-- motion ending, set it playing again: the Wolf went on
				-- over, past the frame it is held on).
				GameClock.SetAnimationSpeed(deathTrack, 0)
				deathTrack.TimePosition = stopAt
				hold:Disconnect()
				if holdAt and not airborne and entry.rigRoot == rigRoot then
					settleOnFloor(rig, rigRoot, holdRestLowest, settleGap)
				end
			end
		end)
		return
	end

	-- Over the ragdoll cap: the body keeps its joints and its anchored
	-- root and topples back as one piece (2026-11-05). Removal is
	-- unchanged: the rig still goes with the proxy (_untrack).
	if liveRagdolls >= MAX_RAGDOLLS then
		-- From the floor when it died in the air: the one tween brings it
		-- down as it goes over.
		local pivot = if airborne then floorCFrame else rigRoot.CFrame
		GameClock.Tween(rigRoot, TweenInfo.new(TOPPLE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.In), {
			CFrame = (pivot - Vector3.yAxis * (entry.rootOffset * TOPPLE_SINK)) * CFrame.Angles(TOPPLE_ANGLE, 0, 0),
		}):Play()
		return
	end
	liveRagdolls += 1
	local released = false
	local function release()
		if not released then
			released = true
			liveRagdolls -= 1
		end
	end
	-- Destroying covers _untrack's rig:Destroy() and the proxy's own; the
	-- ancestry check covers a rig dropped out of the world without one.
	rig.Destroying:Once(release)
	rig.AncestryChanged:Connect(function()
		if not rig:IsDescendantOf(workspace) then
			release()
		end
	end)

	for _, joint in rig:GetDescendants() do
		if joint:IsA("Motor6D") and joint.Part0 and joint.Part1 then
			local attachment0 = Instance.new("Attachment")
			attachment0.CFrame = joint.C0
			attachment0.Parent = joint.Part0
			local attachment1 = Instance.new("Attachment")
			attachment1.CFrame = joint.C1
			attachment1.Parent = joint.Part1
			local socket = Instance.new("BallSocketConstraint")
			socket.Attachment0 = attachment0
			socket.Attachment1 = attachment1
			socket.LimitsEnabled = true
			socket.TwistLimitsEnabled = true
			socket.Parent = joint.Parent
			joint.Enabled = false
		end
	end
	-- The body's limbs collide as a ragdoll; the corruption aura's parts
	-- (welded on, massless) stay out of the physics.
	local aura = rig:FindFirstChild(CorruptionData.VFXName)
	for _, part in rig:GetDescendants() do
		if part:IsA("BasePart") and not (aura and part:IsDescendantOf(aura)) then
			part.CollisionGroup = CollisionGroups.Ragdoll
			part.CanCollide = part ~= rigRoot
		end
	end
	rigRoot.Anchored = false

	local mass = rigRoot.AssemblyMass
	if direction then
		GameClock.ApplyImpulse(rigRoot, (direction + Vector3.yAxis) * mass * DEATH_IMPULSE_PER_MASS)
	end
	GameClock.ApplyImpulse(rigRoot, -rigRoot.CFrame.LookVector * (DEATH_KNOCKBACK_PER_MASS * mass))
end

--[ Per frame ]--

-- Plays run or idle off whether the drawn mob is walking; an attack or
-- flinch track plays over either (MobBase's Running handler).
local function setRunning(entry: Entry, running: boolean, chasing: boolean?, strafing: boolean?)
	if running then
		entry.standingSince = nil
	elseif entry.running then
		-- Standing only a moment (between strafe legs): the walk goes on.
		local now = os.clock()
		entry.standingSince = entry.standingSince or now
		if now - (entry.standingSince :: number) < RUN_STOP_GRACE_SECONDS then
			return
		end
		entry.standingSince = nil
	end
	local chase = running and chasing == true
	local strafe = running and not chase and strafing == true
	if entry.running == running and entry.chasing == chase and entry.strafing == strafe then
		return
	end
	local wasRunning = entry.running
	entry.running = running
	entry.chasing = chase
	entry.strafing = strafe
	-- A SOFTER RUN (MobData runWeight, 2026-12-02: the Boar and the Wolf,
	-- whose run read as too much). The run is blended with the idle, which
	-- keeps playing under it: `runWeight` of the run to the rest of the
	-- idle. (Two tracks of one priority share the pose by their weights,
	-- so a lone run track at a low weight would still be all of it.)
	local data = MobData[entry.proxy.Name]
	-- `chaseRunWeight`: its own strength while the mob is after a player
	-- (a roaming mob ambles; a chasing one means it).
	-- `strafeRunWeight` (2026-12-10): lighter still while it circles its
	-- target between attacks.
	local runWeight: number? = data
		and (
			if chase
				then data.chaseRunWeight or data.runWeight
				elseif strafe then data.strafeRunWeight or data.runWeight
				else data.runWeight
		)
	local idleTrack, runTrack = entry.tracks.idle, entry.tracks.run
	if runWeight and idleTrack and runTrack then
		local weight = math.clamp(runWeight, 0.05, 1)
		if not idleTrack.IsPlaying then
			idleTrack:Play()
		end
		if running then
			idleTrack:AdjustWeight(math.max(1 - weight, IDLE_UNDER_RUN_MIN_WEIGHT), RUN_BLEND_SECONDS)
			if wasRunning and runTrack.IsPlaying then
				-- Still running: only the strength changes (roam to chase).
				runTrack:AdjustWeight(weight, RUN_BLEND_SECONDS)
			else
				runTrack:Play(RUN_BLEND_SECONDS, weight)
			end
		else
			runTrack:Stop(RUN_BLEND_SECONDS)
			idleTrack:AdjustWeight(1, RUN_BLEND_SECONDS)
		end
		return
	end
	-- No weights for this mob: nothing changes between roam and chase.
	if wasRunning == running then
		return
	end
	local stop = if running then entry.tracks.idle else entry.tracks.run
	local play = if running then entry.tracks.run else entry.tracks.idle
	if stop then
		stop:Stop()
	end
	if play then
		play:Play()
	end
end

-- UP FROM ITS KNEE (MobData spawnFollowsGround, 2026-12-09: the
-- Sentinel). Its entrance is made in place like its death: the hips keep
-- standing height while it kneels, so it knelt in the air and stood up
-- on the spot. While the entrance plays the body is drawn lower by as
-- much as its lowest bone sits below where the feet stand at rest, so
-- that bone stays on the floor and the body rises as it gets up. How far
-- down, in studs (0 once the entrance is over or cut short).
local function spawnDrop(entry: Entry, dt: number): number
	local spawnTrack = entry.tracks.spawn
	local rig, rigRoot = entry.rig, entry.rigRoot
	local current = entry.spawnDrop or 0
	local want = 0
	if spawnTrack and spawnTrack.IsPlaying and rig and rigRoot then
		local bones: { Bone } = entry.spawnBones or {}
		if not entry.spawnBones then
			-- The rest pose is built from each bone's own CFrame up its chain:
			-- in play a Bone's WorldPosition already carries the entrance's
			-- first frame (it read the kneel as standing, so nothing moved).
			local found: { Bone } = {}
			local restLowest = math.huge
			for _, descendant in rig:GetDescendants() do
				if descendant:IsA("Bone") then
					table.insert(found, descendant)
					local chain = descendant.CFrame
					local parent = descendant.Parent
					while parent and parent:IsA("Bone") do
						chain = parent.CFrame * chain
						parent = parent.Parent
					end
					if parent and parent:IsA("BasePart") then
						local rest = (parent.CFrame * chain).Position.Y - rigRoot.Position.Y
						restLowest = math.min(restLowest, rest)
					end
				end
			end
			bones = found
			entry.spawnBones = found
			entry.spawnRestLowest = restLowest
		end
		local restLowest = entry.spawnRestLowest :: number
		if #bones > 0 then
			-- Measured from the root, so the drop already drawn cancels out.
			local lowest = math.huge
			for _, bone in bones do
				lowest = math.min(lowest, bone.TransformedWorldCFrame.Position.Y - rigRoot.Position.Y)
			end
			want = math.max(lowest - restLowest, 0)
			if entry.spawnDrop == nil then
				-- The first frame: in place at once, no ease from standing.
				entry.spawnDrop = want
				return want
			end
		end
	elseif entry.spawnDrop == nil then
		return 0
	end
	local nextDrop = current + (want - current) * math.min(dt * SPAWN_FOLLOW_RATE, 1)
	if want == 0 and nextDrop < 0.001 then
		nextDrop = 0
	end
	entry.spawnDrop = nextDrop
	return nextDrop
end

-- EXAGGERATED ANIMATION (MobData runExaggeration and an attack's
-- `exaggeration`, 2026-12-09: the Sentinel's walk and Shield Bash at 1.3).
-- After the Animator has posed the rig for the frame, every bone's turn
-- is scaled by the factor, faded in and out with the track's own weight.
-- Turns only: a bone's shift is left alone, so the feet keep their
-- height. A bone the Animator did not pose this frame still holds what
-- was drawn last frame, so it is scaled from the pose it had then, never
-- twice.
-- EACH MOB'S IDLE POSE, the zero the exaggeration scales from (2026-12-10).
-- Scaled from the bind pose (arms straight out) it pushed a resting arm
-- across the body (the sword into the shield). Read once per mob off a
-- hidden copy of its rig playing its idle: bone name to Transform. False
-- while being read.
local idlePoses: { [string]: { [string]: CFrame } | false } = {}

local function readIdlePose(mobName: string, template: Model, idle: Animation)
	idlePoses[mobName] = false
	task.spawn(function()
		local copy = template:Clone()
		for _, descendant in copy:GetDescendants() do
			if descendant:IsA("BasePart") then
				descendant.Anchored = true
				descendant.Transparency = 1
				descendant.CanCollide = false
				descendant.CanQuery = false
				descendant.CanTouch = false
			elseif descendant:IsA("Decal") or descendant:IsA("ParticleEmitter") or descendant:IsA("Sound") then
				descendant:Destroy()
			end
		end
		copy:PivotTo(CFrame.new(0, -5000, 0))
		copy.Parent = workspace
		local controller = copy:FindFirstChildOfClass("AnimationController")
		local animator = controller and controller:FindFirstChildOfClass("Animator")
		if not animator then
			copy:Destroy()
			return
		end
		local track = animator:LoadAnimation(idle)
		track.Looped = true
		track:Play(0)
		local started = os.clock()
		while os.clock() - started < 10 and not (track.Length > 0 and track.TimePosition > 0) do
			RunService.PreSimulation:Wait()
		end
		RunService.PreSimulation:Wait()
		local pose: { [string]: CFrame } = {}
		for _, bone in copy:GetDescendants() do
			if bone:IsA("Bone") then
				pose[bone.Name] = bone.Transform
			end
		end
		copy:Destroy()
		idlePoses[mobName] = pose
	end)
end

local function exaggerate(entry: Entry)
	local data = MobData[entry.proxy.Name]
	local rig = entry.rig
	if not data or not rig then
		return
	end
	local idlePose = idlePoses[entry.proxy.Name]
	if idlePose == nil and data.idle then
		local template = entry.proxy:GetAttribute(Attributes.MobTemplate)
		local found = if type(template) == "string" then MobRenderController:_findTemplate(template) else nil
		if found then
			readIdlePose(entry.proxy.Name, found, data.idle)
		end
		return
	end
	if not idlePose then
		return
	end
	-- MobData animationExaggeration (2026-12-10: 1.25 on every sim mob)
	-- is every animation's factor, its death included; the walk's
	-- runExaggeration and an attack's own exaggeration take over from it
	-- as those tracks come in.
	local baseFactor: number = data.animationExaggeration or 1
	-- MobData exaggerateDeath = false (2026-12-10: the Boar and the Wolf):
	-- its death plays as authored.
	if entry.dead and data.exaggerateDeath == false then
		baseFactor = 1
	end
	local extra = baseFactor - 1
	local scaleHeld = false
	-- The walk sits under everything else: whatever plays over it (its
	-- entrance, a flinch, an attack) is drawn as authored, so the walk's
	-- share goes as that track comes in.
	local cover = 0
	for key, track in entry.tracks do
		if key ~= "run" and key ~= "idle" and track.IsPlaying then
			cover = math.max(cover, track.WeightCurrent)
		end
	end
	for _, track in entry.attackTracks do
		if track.IsPlaying then
			cover = math.max(cover, track.WeightCurrent)
		end
	end
	local runTrack = entry.tracks.run
	local runFactor: number? = data.runExaggeration
	if runFactor and runTrack and runTrack.IsPlaying then
		local share = runTrack.WeightCurrent * (1 - math.min(cover, 1))
		extra += ((runFactor - 1) - extra) * share
	end
	for index, track in entry.attackTracks do
		local attack = data.genericAttacks and data.genericAttacks[index]
		local factor: number? = attack and attack.exaggeration
		if factor and track.IsPlaying then
			extra += ((factor - 1) - extra) * math.min(track.WeightCurrent, 1)
			if attack.exaggerateHeld and track.WeightCurrent > 0.5 then
				scaleHeld = true
			end
		end
	end
	local written = entry.exaggerateWritten
	if extra < EXAGGERATE_MIN and not written then
		return
	end
	local bones = entry.exaggerateBones
	if not bones then
		-- MobData exaggerationHold: that bone and every one under it play
		-- as authored (2026-12-10: the Sentinel's shield arm keeps its
		-- guard while the rest of him swings wider).
		-- An attack with exaggerateHeld = true scales them too (the Shield
		-- Bash: that arm IS the move).
		local holdName: string? = data.exaggerationHold
		local hold = if holdName then rig:FindFirstChild(holdName, true) else nil
		local held: { [Bone]: boolean } = {}
		local found: { Bone } = {}
		for _, descendant in rig:GetDescendants() do
			if descendant:IsA("Bone") then
				table.insert(found, descendant)
				if hold and (descendant == hold or descendant:IsDescendantOf(hold)) then
					held[descendant] = true
				end
			end
		end
		entry.exaggerateHeld = held
		bones = found
		entry.exaggerateBones = found
	end
	local base = entry.exaggerateBase or {}
	entry.exaggerateBase = base
	local drawn: { [Bone]: CFrame } = written or {}
	local scale = 1 + extra
	local held = entry.exaggerateHeld or {}
	for _, bone in bones :: { Bone } do
		local pose = bone.Transform
		local last = drawn[bone]
		if last and pose == last then
			pose = base[bone] or pose
		end
		if extra < EXAGGERATE_MIN or (held[bone] and not scaleHeld) then
			-- Over (or a held bone): what was drawn goes back to the
			-- Animator's own pose.
			if last and bone.Transform == last then
				bone.Transform = pose
			end
			drawn[bone] = nil
		else
			-- Scaled from the idle pose: only how far the animation moves
			-- the bone away from its rest is made bigger.
			local rest = (idlePose :: { [string]: CFrame })[bone.Name] or CFrame.identity
			local away = rest.Rotation:Inverse() * pose.Rotation
			local axis, angle = away:ToAxisAngle()
			local scaled = math.min(angle * scale, EXAGGERATE_MAX_ANGLE)
			local turned = if math.abs(angle) > 1e-5
				then CFrame.new(pose.Position) * rest.Rotation * CFrame.fromAxisAngle(axis, scaled)
				else pose
			base[bone] = pose
			drawn[bone] = turned
			bone.Transform = turned
		end
	end
	if extra < EXAGGERATE_MIN then
		entry.exaggerateWritten = nil
		entry.exaggerateBase = nil
	else
		entry.exaggerateWritten = drawn
	end
end

-- A STRIKE BROUGHT DOWN (MobData strikePose on an attack, 2026-12-10: the
-- Sentinel's Sword Slam). Its animation is a diagonal cut across the body
-- that stops well above the floor. While it plays, the arm is turned at
-- the shoulder so the held prop's tip swings straight down in front of
-- that shoulder (no sideways angle), and at the strike reaches the floor.
-- Run after exaggerate, on the pose it left; times are the animation's
-- own seconds, eased in and out.
local function smoothStep(from: number, to: number, x: number): number
	local t = math.clamp((x - from) / math.max(to - from, 1e-3), 0, 1)
	return t * t * (3 - 2 * t)
end

local function strikeDown(entry: Entry)
	local data = MobData[entry.proxy.Name]
	local rig, rigRoot = entry.rig, entry.rigRoot
	if not data or not rig or not rigRoot or entry.dead then
		return
	end
	for index, track in entry.attackTracks do
		local attack = data.genericAttacks and data.genericAttacks[index]
		local pose = attack and attack.strikePose
		if not pose or not track.IsPlaying or track.WeightCurrent <= 0 then
			continue
		end
		local time = track.TimePosition
		local release = 1 - smoothStep(pose.releaseFrom, pose.releaseBy, time)
		local straighten = smoothStep(pose.alignFrom, pose.alignBy, time) * release * track.WeightCurrent
		local lower = smoothStep(pose.floorFrom, pose.floorBy, time) * release * track.WeightCurrent
		-- `windupKeep` (2026-12-10): until the strike the arm keeps only this
		-- share of its turn away from the idle pose, so the wind-up lifts
		-- the prop less. A turn, not a height cap: a cap had to pick a side
		-- when the sword stood straight up, and the arm jumped between them.
		local windupKeep: number? = pose.windupKeep
		local damp = 0
		if windupKeep then
			local releaseWindup = smoothStep(pose.windupReleaseFrom or 0.9, pose.windupReleaseBy or 1, time)
			damp = (1 - windupKeep) * (1 - releaseWindup) * track.WeightCurrent
		end
		if straighten <= 0 and lower <= 0 and damp <= 0 then
			continue
		end
		local arm = rig:FindFirstChild(pose.bone, true)
		local prop = rig:FindFirstChild(pose.prop)
		local constraint = prop and prop:FindFirstChildOfClass("RigidConstraint")
		local hand = constraint and constraint.Attachment0
		local grip = constraint and constraint.Attachment1
		if not (arm and arm:IsA("Bone") and prop and prop:IsA("BasePart") and hand and grip) then
			continue
		end
		local idlePose = idlePoses[entry.proxy.Name]
		if damp > 0 and idlePose then
			local poses = idlePose :: { [string]: CFrame }
			local rest = (poses[arm.Name] or CFrame.identity).Rotation
			local current = arm.Transform
			local axis, angle = (rest:Inverse() * current.Rotation):ToAxisAngle()
			if math.abs(angle) > 1e-5 then
				arm.Transform = CFrame.new(current.Position) * rest * CFrame.fromAxisAngle(axis, angle * (1 - damp))
			end
		end
		if straighten <= 0 and lower <= 0 then
			local written = entry.exaggerateWritten
			if written and written[arm] then
				written[arm] = arm.Transform
			end
			continue
		end
		-- The prop's far end along its length, in the hand's space.
		local reach = Vector3.new(0, 0, prop.Size.Z / 2)
		local forwardEnd = (reach - grip.Position).Magnitude >= (-reach - grip.Position).Magnitude
		local tipLocal = if forwardEnd then reach else -reach
		local handCFrame = if hand:IsA("Bone") then hand.TransformedWorldCFrame else hand.WorldCFrame
		local tipWorld = handCFrame * (grip.CFrame:Inverse() * tipLocal)
		local rootCFrame = rigRoot.CFrame
		local shoulder = rootCFrame:PointToObjectSpace(arm.TransformedWorldCFrame.Position)
		local tip = rootCFrame:PointToObjectSpace(tipWorld)
		local toTip = tip - shoulder
		local length = toTip.Magnitude
		-- In the shoulder's own upright plane, down to the floor (the root
		-- stands rootOffset above it), keeping the arm's reach.
		local sideways = toTip.X * (1 - straighten)
		local floorY = -entry.rootOffset + (pose.floorGap or 0.4)
		local height = toTip.Y + ((floorY - shoulder.Y) - toTip.Y) * lower
		local ahead = math.sqrt(math.max(length * length - sideways * sideways - height * height, 0))
		local want = Vector3.new(sideways, height, if toTip.Z <= 0 then -ahead else ahead)
		local from = rootCFrame:VectorToWorldSpace(toTip)
		local to = rootCFrame:VectorToWorldSpace(want)
		if from.Magnitude < 1e-3 or to.Magnitude < 1e-3 then
			continue
		end
		local angle = math.acos(math.clamp(from.Unit:Dot(to.Unit), -1, 1))
		local axis = from:Cross(to)
		if angle < 1e-4 or axis.Magnitude < 1e-6 then
			continue
		end
		local turn = CFrame.fromAxisAngle(axis.Unit, angle)
		local armRotation = arm.TransformedWorldCFrame.Rotation
		arm.Transform = arm.Transform * (armRotation:Inverse() * turn * armRotation)
		-- Kept as what was drawn, so exaggerate knows this frame's pose.
		local written = entry.exaggerateWritten
		if written and written[arm] then
			written[arm] = arm.Transform
		end
	end
end

-- Every held prop onto its hand bone, as the rig will be drawn: after
-- _step has moved the rigs and exaggerate / strikeDown have posed them.
local pinnedParts: { BasePart } = {}
local pinnedCFrames: { CFrame } = {}
local function pinProps(entries: { [number]: Entry })
	for _, entry in entries do
		local props = entry.props
		if props and entry.rig and entry.rig.Parent then
			for _, prop in props do
				if prop.part.Parent then
					table.insert(pinnedParts, prop.part)
					table.insert(pinnedCFrames, prop.bone.TransformedWorldCFrame * prop.offset)
				end
			end
		end
	end
	if #pinnedParts > 0 then
		workspace:BulkMoveTo(pinnedParts, pinnedCFrames, Enum.BulkMoveMode.FireCFrameChanged)
		table.clear(pinnedParts)
		table.clear(pinnedCFrames)
	end
end

local movedParts: { BasePart } = {}
local movedCFrames: { CFrame } = {}

function MobRenderController._step(self: typeof(MobRenderController), dt: number)
	local now = GameClock.Now()
	local clock = GameClock.Now()
	local offsetKeep = math.exp(-OFFSET_DECAY_RATE * dt)
	local turnAlpha = 1 - math.exp(-TURN_RATE * dt)
	local followAlpha = 1 - math.exp(-FOLLOW_RATE * dt)

	for _, entry in self._entries do
		local rigRoot = entry.rigRoot
		if entry.dead or not rigRoot then
			continue
		end
		local slideGap, slideStartedAt = entry.slideGap, entry.slideStartedAt
		if slideGap and slideStartedAt then
			local alpha = math.min((clock - slideStartedAt) / (entry.slideSeconds or KNOCKBACK_SLIDE_SECONDS), 1)
			entry.offset = slideGap * (1 - math.sin(alpha * math.pi / 2))
			if alpha >= 1 then
				entry.slideGap = nil
				entry.slideStartedAt = nil
			end
		end
		local proxyCFrame = entry.proxyRoot.CFrame
		local position: Vector3
		local targetYaw: number
		local running = false
		local chasing = false
		local strafing = false

		local lunge = entry.lunge
		if lunge then
			local alpha = math.clamp((clock - lunge.startedAt) / LUNGE_SECONDS, 0, 1)
			local eased = 1 - (1 - alpha) ^ 3
			local cframe = lunge.startCFrame:Lerp(lunge.goalCFrame, eased)
			position = cframe.Position
			targetYaw = mobPath.yawFromDirection(lunge.startCFrame.LookVector) or entry.yaw
		else
			local move = entry.move
			if move then
				local ground, yaw, moving = mobPath.sample(move, now)
				position = ground + Vector3.new(0, entry.rootOffset, 0) + entry.offset
				targetYaw = yaw
				-- Circling its target (MobSimService _strafeStep): it faces that
				-- player, whichever way its leg runs.
				local faceUserId = entry.proxy:GetAttribute("FaceUserId")
				strafing = type(faceUserId) == "number"
				if type(faceUserId) == "number" then
					local facePlayer = Players:GetPlayerByUserId(faceUserId)
					local faceCharacter = facePlayer and facePlayer.Character
					local faceRoot = faceCharacter and faceCharacter.PrimaryPart
					if faceRoot then
						targetYaw = mobPath.yawFromDirection(faceRoot.Position - position) or targetYaw
					end
				end
				-- A leg that starts ahead of now is a knockback's stagger hold
				-- (MobSimService): the mob stands while it slides, not runs.
				running = moving and now >= move.startTime
				local moveData = MobData[entry.proxy.Name]
				chasing = moveData ~= nil and move.speed >= (moveData.walkSpeed or math.huge) * CHASE_SPEED_SHARE
				-- Carried (MobSimService:Carry: Water Dragon, Rasenshuriken's
				-- pull): it slides standing, keeping its facing.
				local carriedUntil = entry.proxy:GetAttribute("CarriedUntil")
				if type(carriedUntil) == "number" and now < carriedUntil then
					running = false
					targetYaw = entry.yaw
				end

				local flatGap = position - proxyCFrame.Position
				local allowance = CORRECTION_STUDS + move.speed * CORRECTION_STALE_SECONDS
				if Vector3.new(flatGap.X, 0, flatGap.Z).Magnitude > allowance then
					entry.divergedFor += dt
					if entry.divergedFor > CORRECTION_SECONDS then
						Log.debug("[MobRenderController] Mob " .. entry.id .. " drifted; following the proxy")
						entry.move = nil
					end
				else
					entry.divergedFor = 0
				end
			else
				local previous = entry.position or proxyCFrame.Position
				position = previous:Lerp(proxyCFrame.Position, followAlpha)
				targetYaw = mobPath.yawFromDirection(proxyCFrame.LookVector) or entry.yaw
				running = (proxyCFrame.Position - previous).Magnitude > 0.05
			end
		end

		if not entry.slideGap then
			entry.offset *= offsetKeep
		end
		entry.yaw = lerpAngle(entry.yaw, targetYaw, turnAlpha)
		entry.position = position

		-- CHARGING (MobSimService._runCharge): its legs run under the attack
		-- and the wind streams off it, until the server says the run is over.
		local chargingUntil = entry.proxy:GetAttribute(CHARGING_UNTIL_ATTRIBUTE)
		local charging = type(chargingUntil) == "number" and now < chargingUntil
		local chargeTrack = entry.tracks.charge
		if charging then
			if chargeTrack then
				-- Its own looped charge, in place of the wind-up's swing.
				if not chargeTrack.IsPlaying then
					for _, attackTrack in entry.attackTracks do
						attackTrack:Stop(0.1)
					end
					chargeTrack.Looped = true
					chargeTrack.Priority = Enum.AnimationPriority.Action
					chargeTrack:Play(0.1)
				end
			else
				-- No charge loop of its own. When its attack animation is
				-- still playing that IS the charge (the Boar): the run is
				-- not put under it. Only once it has run out do the legs run.
				local attackPlaying = false
				for _, attackTrack in entry.attackTracks do
					if attackTrack.IsPlaying then
						attackPlaying = true
						break
					end
				end
				if not attackPlaying then
					setRunning(entry, true, true)
				end
			end
			local trails = entry.chargeTrails or buildChargeTrails()
			entry.chargeTrails = trails
			if trails then
				trails.CFrame = CFrame.new(position) * CFrame.Angles(0, entry.yaw, 0)
			end
		else
			if entry.chargeTrails then
				dropChargeTrails(entry)
			end
			if chargeTrack and chargeTrack.IsPlaying then
				chargeTrack:Stop(0.15)
			end
		end

		-- THE ATTACK IS OVER (skinned rigs): whatever is left of its
		-- animations lets go, so their tails are not mixed into the walk.
		local attacking = entry.proxy:GetAttribute(Attributes.MobIsAttacking) == true
		if entry.skinned and entry.wasAttacking and not attacking then
			for _, attackTrack in entry.attackTracks do
				if attackTrack.IsPlaying then
					attackTrack:Stop(ATTACK_RELEASE_SECONDS)
				end
			end
			for _, key in { "land", "charge" } do
				local other = entry.tracks[key]
				if other and other.IsPlaying then
					other:Stop(ATTACK_RELEASE_SECONDS)
				end
			end
		end
		entry.wasAttacking = attacking

		-- Locomotion tracks hold still mid-swing (MobIsAttacking).
		if not charging and entry.proxy:GetAttribute(Attributes.MobIsAttacking) ~= true then
			setRunning(entry, running, chasing, strafing)
		end

		table.insert(movedParts, rigRoot)
		-- A POUNCE (MobSimService._runPounce): the leap is a leg along the
		-- floor; its arc is drawn here, off the proxy's PounceStart / PounceEnd
		-- / PounceHeight. entry.position stays on the floor.
		local drawn = CFrame.new(position) * CFrame.Angles(0, entry.yaw, 0)
		-- Kneeling in its entrance: drawn that much lower (spawnDrop).
		local stepData = MobData[entry.proxy.Name]
		if stepData and stepData.spawnFollowsGround then
			local drop = spawnDrop(entry, dt)
			if drop > 0 then
				drawn -= Vector3.new(0, drop, 0)
			end
		end
		local arcStart = entry.proxy:GetAttribute(POUNCE_START_ATTRIBUTE)
		local arcEnd = entry.proxy:GetAttribute(POUNCE_END_ATTRIBUTE)
		if type(arcStart) == "number" and type(arcEnd) == "number" and now >= arcStart and now < arcEnd then
			local height = entry.proxy:GetAttribute(POUNCE_HEIGHT_ATTRIBUTE)
			local peak: number = if type(height) == "number" then height else 6
			local t = (now - arcStart) / math.max(arcEnd - arcStart, 0.01)
			-- A QUADRATIC BEZIER from where it left the floor to where it
			-- lands, its control point `peak * 2` above the midpoint: along
			-- the floor that is the leg's own straight run, and up it is
			-- 2 t (1 - t) of the control height, topping out at `peak`.
			local lift = 2 * t * (1 - t) * (peak * 2)
			-- Its nose follows the curve: up as it leaves, level at the top,
			-- down as it comes in.
			local pitch = math.rad(POUNCE_PITCH_DEGREES) * (1 - 2 * t)
			drawn = (drawn + Vector3.new(0, lift, 0)) * CFrame.Angles(pitch, 0, 0)
		end
		-- As it lands: MobData landAnimation (the Wolf's bite), once a leap.
		if type(arcEnd) == "number" and now >= arcEnd and entry.pounceLandedAt ~= arcEnd then
			entry.pounceLandedAt = arcEnd
			local landTrack = entry.tracks.land
			if landTrack then
				for _, attackTrack in entry.attackTracks do
					attackTrack:Stop(0.05)
				end
				landTrack.Looped = false
				landTrack.Priority = Enum.AnimationPriority.Action
				landTrack:Play(0.05)
			end
		end
		table.insert(movedCFrames, drawn)
	end

	if #movedParts > 0 then
		workspace:BulkMoveTo(movedParts, movedCFrames, Enum.BulkMoveMode.FireCFrameChanged)
		table.clear(movedParts)
		table.clear(movedCFrames)
	end

	-- Legs for proxies that never showed up.
	for id, pending in self._pendingMoves do
		if clock - pending.receivedAt > PENDING_MOVE_SECONDS then
			self._pendingMoves[id] = nil
		end
	end
end

--[ Lookups ]--

-- The rig this client draws for a sim mob's server proxy, or nil (not a
-- sim mob, or its rig is not built yet). Effects that should sit on the
-- body the player sees (Chain Lightning's shock) attach to this, not to
-- the invisible proxy.
function MobRenderController.GetRig(self: typeof(MobRenderController), proxy: Instance): Model?
	local entry = self._byProxy[proxy :: Model]
	return if entry then entry.rig else nil
end

-- The body this client draws for any server model: a sim mob's rig, else
-- the model itself (a MobBase rig, a player).
function MobRenderController.GetVisualModel(self: typeof(MobRenderController), model: Model): Model
	return self:GetRig(model) or model
end

local BODY_ANCHOR_PART_NAMES = { "UpperTorso", "Torso", "HumanoidRootPart" }

-- Where on `body` an effect sits, for ANY rig (R6, R15 or a custom mob):
-- a descendant Attachment named `attachmentName` when the rig has one
-- (so a custom rig can choose the spot), else its UpperTorso, Torso or
-- HumanoidRootPart, else its PrimaryPart. A part and an offset from it.
function MobRenderController.FindBodyAnchor(
	_self: typeof(MobRenderController),
	body: Model,
	attachmentName: string?
): (BasePart?, CFrame)
	if attachmentName then
		local attachment = body:FindFirstChild(attachmentName, true)
		if attachment and attachment:IsA("Attachment") then
			local parent = attachment.Parent
			if parent and parent:IsA("BasePart") then
				return parent, attachment.CFrame
			end
		end
	end
	for _, name in BODY_ANCHOR_PART_NAMES do
		local part = body:FindFirstChild(name)
		if part and part:IsA("BasePart") then
			return part, CFrame.identity
		end
	end
	return body.PrimaryPart, CFrame.identity
end

-- A function giving the world position, right now, of the anchor on the
-- body this client draws for `model` (FindBodyAnchor), or the last one it
-- had once that body is gone; `fallback` with no model or no anchor.
function MobRenderController.TrackBody(
	self: typeof(MobRenderController),
	model: Model?,
	fallback: Vector3,
	attachmentName: string?
): () -> Vector3
	if not model then
		return function()
			return fallback
		end
	end
	local part, offset = self:FindBodyAnchor(self:GetVisualModel(model), attachmentName)
	local last = if part then (part.CFrame * offset).Position else fallback
	return function()
		if part and part.Parent then
			last = (part.CFrame * offset).Position
		end
		return last
	end
end

--[ The body check ]--

function MobRenderController._checkBodies(self: typeof(MobRenderController))
	local clock = os.clock()
	for _, entry in self._entries do
		local proxy = entry.proxy
		if entry.dead or not proxy.Parent or proxy:GetAttribute(Attributes.Phased) == true then
			continue
		end
		local humanoid = proxy:FindFirstChildOfClass("Humanoid")
		if humanoid and humanoid.Health <= 0 then
			continue
		end
		local rig = entry.rig
		if not rig or not rig.Parent then
			Log.warn(
				"[MobRenderController] "
					.. proxy.Name
					.. " (mob "
					.. entry.id
					.. ") had no body; building one. Template: "
					.. tostring(proxy:GetAttribute(Attributes.MobTemplate))
			)
			entry.rig = nil
			entry.rigRoot = nil
			table.clear(entry.tracks)
			table.clear(entry.attackTracks)
			self:_buildRig(entry)
			continue
		end
		if clock - (entry.rigBuiltAt or clock) < BODY_CHECK_GRACE_SECONDS then
			continue
		end
		-- (A skinned rig is judged by its mesh, which KEEPS THE NAME IT WAS
		-- ANIMATED UNDER: an animation finds its bones through that name, and
		-- with the mesh renamed "Body" the pose of the bone under it, the
		-- whole-body one, was never applied; the death animation played to
		-- its end and the animal never fell over. Its Torso is gone
		-- from the drawn copy and its Head is an invisible speck. Judged by
		-- its hidden Torso, every Boar and Wolf read as unseen and was
		-- "shown": the Torso came up as a studded block over the animal.)
		local seen = rig:FindFirstChild("Torso")
			or rig:FindFirstChild("UpperTorso")
			or rig:FindFirstChildWhichIsA("MeshPart")
			or rig:FindFirstChild("Head")
		if seen and seen:IsA("BasePart") and seen.Transparency >= BODY_UNSEEN_TRANSPARENCY then
			Log.warn(
				"[MobRenderController] "
					.. proxy.Name
					.. " (mob "
					.. entry.id
					.. ") was alive with an unseen body "
					.. string.format("%.1f", clock - (entry.rigBuiltAt or clock))
					.. " s after it was built; showing it"
			)
			fadeSubtree(rig, {
				targetTransparency = 0,
				skip = function(part)
					return MobFadeData.SpawnFadeExcludedParts[part.Name] == true
				end,
			})
			-- Not again for this rig's next grace, whatever hid it.
			entry.rigBuiltAt = clock
		end
	end
end

--[ Lifecycle ]--

function MobRenderController.Start(self: typeof(MobRenderController))
	MobNetwork.MobMove.On(function(payload)
		self:_onMove(payload)
	end)
	MobNetwork.MobAction.On(function(payload)
		self:_onAction(payload)
	end)
	Combat.MobLunge.On(function(payload)
		self:_onLunge(payload)
	end)
	-- A CORPSE SINKS AS IT FADES (MobData despawnSinkStuds, 2026-12-02;
	-- every sim mob since 2026-12-03). The fade itself is MobController's;
	-- this only lowers the drawn body into the floor over the same time. A
	-- rig whose root is still anchored (a skinned rig in its death pose, a
	-- toppled body over the ragdoll cap) goes down as one piece. A ragdoll
	-- is loose: its parts are frozen where they lie and each is lowered.
	Combat.MobFade.On(function(payload)
		local proxy = payload.Mob
		local entry = proxy and self._byProxy[proxy]
		if not proxy or not entry or not entry.dead or payload.Phase ~= "Out" then
			return
		end
		local data = MobData[proxy.Name]
		local sink = data and data.despawnSinkStuds
		local rigRoot = entry.rigRoot
		if not sink or not rigRoot then
			return
		end
		local tweenInfo =
			TweenInfo.new(math.max(payload.Duration, 0.05), Enum.EasingStyle.Quad, Enum.EasingDirection.In)
		local drop = Vector3.new(0, sink, 0)
		if rigRoot.Anchored then
			GameClock.Tween(rigRoot, tweenInfo, { CFrame = rigRoot.CFrame - drop }):Play()
			return
		end
		local rig = entry.rig
		if not rig then
			return
		end
		for _, part in rig:GetDescendants() do
			if part:IsA("BasePart") then
				part.Anchored = true
				part.CanCollide = false
				GameClock.Tween(part, tweenInfo, { CFrame = part.CFrame - drop }):Play()
			end
		end
	end)

	for _, proxy in MOBS_FOLDER:GetChildren() do
		self:_track(proxy)
	end
	MOBS_FOLDER.ChildAdded:Connect(function(proxy: Instance)
		self:_track(proxy)
	end)

	-- After the Animator has posed every rig for the frame, and BEFORE
	-- physics: a held prop (the Sentinel's shield and sword) is a separate
	-- part on a RigidConstraint to a hand bone, put in place by the
	-- physics step. Scaled after it (PostSimulation, the first try), the
	-- arm moved and the shield stayed where the unscaled pose had left it.
	RunService.PreSimulation:Connect(function()
		for _, entry in self._entries do
			exaggerate(entry)
			strikeDown(entry)
		end
	end)

	local sinceBodyCheck = 0
	RunService.RenderStepped:Connect(function(realDt: number)
		local dt = GameClock.Dt(realDt)
		self:_step(dt)
		pinProps(self._entries)
		sinceBodyCheck += realDt
		if sinceBodyCheck >= BODY_CHECK_SECONDS then
			sinceBodyCheck = 0
			self:_checkBodies()
		end
	end)
end

return MobRenderController
