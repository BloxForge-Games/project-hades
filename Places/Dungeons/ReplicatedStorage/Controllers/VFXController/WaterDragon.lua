--!strict
-- Water Dragon, client side (PROTOTYPE, 2026-11-07): the cast, and a
-- serpent of water (a head and a trailing body of spheres, spray
-- streaming off it) that rushes STRAIGHT down the caster's facing at
-- `dragonSpeed` and explodes where the server says it hit (2026-11-29; it
-- wove down the whole lane before). The server's marker
-- (VFXService/ServerCasts/WaterDragon, "WaterDragonMarker") turns to
-- Phase "Burst" on the impact; with no marker the lane's end is the impact.
--
-- THE HEAD (2026-11-29): GameAssets.VFX.WaterDragonHead when the place has
-- it, a dragon head in two meshes (Head and Jaw, plus its Eye) with a
-- JawHinge attachment on the Head whose Z axis is the hinge. Its pivot
-- looks down the snout. The jaw is driven here: shut as the dragon
-- appears, thrown wide as it launches, held wide down the lane and
-- snapped shut on the impact. The glowing ball stands in when the asset
-- is missing.
local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local loadOneShotAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.loadOneShotAnimation)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local vfxFade = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.vfxFade)
local claimWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.claimWalkSpeed)
local restoreWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.restoreWalkSpeed)

local SPELL = ArcaneNames["Water Dragon"]
-- THE CAST (2026-11-30): Shadow Clone Barrage's hand seal (its id and
-- authored length, VFXController/ShadowCloneBarrage), the caster slowed to
-- CAST_WALK_SPEED for the spell's `duration`.
-- The seal is NOT squeezed into `duration` any more (same day: 0.73 s in
-- 0.5 s was 1.46x, a snap next to the Domain's 0.35x). It plays over
-- HAND_SEAL_PLAY_SECONDS, blended in over HAND_SEAL_FADE_IN, freezes on its
-- last frame while the dragon is out, and blends away over
-- HAND_SEAL_FADE_OUT. The caster can walk off after `duration`, hands
-- still in the seal.
-- QUICKER (2026-12-08, the user's call): the seal plays over 0.7 s (1.1
-- before) and is let go so its fade ends with the cast lock (`duration`),
-- not held for the dragon's whole run, which kept the hands up after the
-- caster could move again.
local HAND_SEAL_ID = "rbxassetid://121360847047261"
local HAND_SEAL_SECONDS = 0.73
local HAND_SEAL_PLAY_SECONDS = 0.7
local HAND_SEAL_FADE_IN = 0.15
local HAND_SEAL_FADE_OUT = 0.15
local HAND_SEAL_END_MARGIN = 1 / 60
local CAST_WALK_SPEED = 1
-- IN STEP WITH THE SERVER (2026-11-30). The dragon here is drawn
-- DISPLAY_LAG seconds behind the server's (its marker's StartedAt, on the
-- shared server clock), so the news of an impact gets here before the head
-- does and the head stops ON the explosion. It ran on this client's own
-- clock from the moment of the cast before: ahead of the server by the
-- trip there, so the head was past the mob when the explosion came.
-- The correction is fed in gently, during the rise: time runs no slower
-- or faster than SYNC_RATE off true, and never shifts more than SYNC_MAX.
local DISPLAY_LAG = 0.1
local SYNC_RATE = 0.25 -- 0.5 at first: it held the start of the rise back
local SYNC_MAX = 0.5
local handSeal = Instance.new("Animation")
handSeal.AnimationId = HAND_SEAL_ID
local WATER = Color3.fromRGB(70, 160, 255)
local FOAM = Color3.fromRGB(210, 240, 255)
-- How high above the caster's root the dragon flies, and its swim: it
-- rises BOB_STUDS above that line and comes back to it every BOB_LENGTH
-- studs (2026-11-29: up and down only, and only ever UP from the line, so
-- it never dips into the floor; it wove 1.2 studs side to side at first).
local FLY_HEIGHT = 0.5
-- THE RISE (2026-11-29, after the anime's: the dragon rears up before it
-- strikes; it left flat along the floor before). For the spell's
-- `riseSeconds` the head climbs RISE_HEIGHT above its flight line,
-- `riseBehindStuds` BEHIND the caster (ArcaneData; 2.5 in front until
-- 2026-11-30), the body a column of water under it, then over their head;
-- it then dives, back down to the line over the lane's first DIVE_STUDS.
-- Higher and a longer, gentler way down since the first pass (7 studs up,
-- down within 12, and a 3.5 stud corner).
local RISE_HEIGHT = 10
local DIVE_STUDS = 20
-- The top of the rise is ROUNDED over this many studs of path either side
-- of it (the head snapped from pointing up to pointing down the lane at a
-- sharp corner there before).
local RISE_CORNER_STUDS = 6
-- 1.1 studs every 14 at first; lower and twice as long since (the user's
-- call: smoother and slower), one rise in about 0.9 s at 35 studs/s.
local BOB_STUDS = 0.9
local BOB_LENGTH = 32
-- The head rolls this far about its own line of flight over a FULL lane
-- (2026-11-29): a slight spiral in towards the target.
-- (45 from 25 the other way at first; 65 from 35 since.) It starts tipped
-- HEAD_ROLL_START_DEGREES to one side, left or right by the cast, and
-- turns back through level to the other.
local HEAD_ROLL_DEGREES = 65
local HEAD_ROLL_START_DEGREES = 35
-- A very slight side-to-side sway on top of the bob, on its own, longer
-- wave so the two never line up into a corkscrew.
local SWAY_STUDS = 0.35
local SWAY_LENGTH = 26
-- The dragon's lowest point is kept this far above the floor under the
-- cast (found by a ray down FLOOR_RAY_STUDS into the dungeon's rooms).
local GROUND_CLEARANCE = 1
local FLOOR_RAY_STUDS = 14
local MARKER_NAME = "WaterDragonMarker"
-- The explosion (see explode): its prefab under ASSET_FOLDER, the blast
-- radius it was authored at (the player's spell), the burst of an emitter
-- with no EmitCount of its own, and how far down it looks for the floor.
-- Its light fades over BLAST_SECONDS. Drawn EXPLOSION_SIZE times the
-- blast's own size (2026-12-22, the user's call: at 1 it was tiny), its
-- particles let past the editor's 10 studs (EXPLOSION_MAX_PARTICLE_STUDS).
local EXPLOSION_ASSET = "Explosion"
local EXPLOSION_AUTHORED_RADIUS = 12.5
local EXPLOSION_SIZE = 2.5
local EXPLOSION_MAX_PARTICLE_STUDS = 60
local EXPLOSION_DEFAULT_EMIT_COUNT = 1
local EXPLOSION_GROUND_SNAP_STUDS = 12
local BLAST_SECONDS = 0.35
-- The head model, its scale (1 = as authored, about 9 studs long), and its
-- jaw: the angles are from the pose the mesh was modelled in (open), in
-- degrees, negative towards shut.
local HEAD_ASSET = "WaterDragonHead"
-- THE ARTIST'S PIECES (2026-12-07): GameAssets.VFX.WaterDragon holds the
-- head (its own particles, beams and trails, all switched on here; the
-- bare GameAssets.VFX.WaterDragonHead is the fallback), Ground (a
-- splash emitted where the head breaks out of the floor) and Aura (a
-- water aura round the caster on the cast: Start's trails spiral up to
-- End while the Aura part streams, then it all fades away).
local ASSET_FOLDER = "WaterDragon"
-- The floor under the caster's root.
local FLOOR_DROP = 2.9
local GROUND_EMIT_COUNT = 12
local AURA_RISE_SECONDS = 0.5 -- 0.7 until 2026-12-08
local AURA_TURNS = 1.5
local AURA_HOLD_SECONDS = 0.5
local AURA_FADE_SECONDS = 0.6
-- A strip caster's aura fades this long after their dragon comes out.
local AURA_AFTER_LAUNCH_SECONDS = 0.2
-- A looping aura (Strip.auraWhile) rises again this often.
local AURA_LOOP_SECONDS = 0.8
local HEAD_SCALE = 1.3 -- 1 until 2026-12-01 (with the 13-stud lane)
-- -22, then -25: still open. At -35 the teeth mesh (checked in Blender).
-- The head mesh only covers the jaw's back down to -26, so past that a
-- thin wedge shows behind the jaw until the mesh is recut.
-- (-40 since: clamped right down, the lower teeth inside the upper.)
-- (-44 since, and it stays there for the whole rise: see jawAt.)
local JAW_SHUT = -44
-- The pose it is cast in and returns to between bites: all but clamped
-- (2026-11-30; -39 for a day, -32 at first). The snap on impact goes to
-- JAW_SHUT.
local JAW_START = -43
-- How many times it opens and shuts over its WHOLE trajectory, the rise
-- and a full run of the lane (2026-11-30; it opened once, slowly, all the
-- way down before). A run that hits something early is cut off mid-bite.
local JAW_BITES = 2
-- 8 at first: from the game's high camera a 30 degree gape did not read
-- as opening at all, so the jaw drops further and the upper head lifts
-- HEAD_LIFT_WIDE degrees about the same hinge when it is wide.
local JAW_WIDE = 20
local HEAD_LIFT_WIDE = 16
local JAW_SNAP_SECONDS = 0.1
local HEAD_FADE_SECONDS = 0.25
local TRAILS_ASSET = "WaterDragonWindTrails"
-- The trails' (and the head's beams') fade on the explosion (2026-12-08;
-- cut at full size before): they clear over TRAIL_FADE_SECONDS at their
-- full size, and only once that is done thin away over
-- TRAIL_SHRINK_SECONDS.
local TRAIL_FADE_SECONDS = 0.45
-- BRIGHTER AND LONGER (2026-12-11, the user's call): the trail's beams at
-- this Brightness (15 as authored: at their 95% see-through that never
-- reached the Lighting bloom's threshold of 2.7), and their far ends this
-- many times as far back, with as many more segments so the curve stays
-- as smooth. Transparency and widths as authored.
local TRAIL_BRIGHTNESS = 60
local TRAIL_LENGTH_SCALE = 1.4
local TRAIL_SHRINK_SECONDS = 0.2
-- THE SOUNDS (2026-12-01, the user's): the cast, on the dragon's HEAD so
-- it travels with it (every dragon, the miniboss's too; the spell's
-- `castSound` on the caster before), and two together on the explosion.
-- Two together since 2026-12-02: the roar (104003579725868) and the cast
-- (97955031766345, which replaced the roar for an hour).
local CAST_SOUND_IDS = { "rbxassetid://104003579725868", "rbxassetid://97955031766345" }
local JUTSU_SOUND_ID = "rbxassetid://147722098"
-- Two more on the caster with the jutsu sound (2026-12-09, the user's call).
local CAST_EXTRA_SOUND_IDS = { "rbxassetid://87337078478980", "rbxassetid://94551686813628" }
-- Three on the explosion since 2026-12-09 (140462902871177 added;
-- 130293516985070, then 86489407360691, before it the same day).
local EXPLOSION_SOUND_IDS =
	{ "rbxassetid://125125924384701", "rbxassetid://77299611168406", "rbxassetid://140462902871177" }
-- A rushing-water loop on the head (2026-12-09, the user's call): faded in
-- with the roar, faded out with it on the explosion.
local WATER_LOOP_SOUND_ID = "rbxassetid://1131150296"
-- MEASURED (2026-12-09: the water sounds came late and quiet). The cast
-- pair swell to their peak 0.2 s in and the explosion's (86489407360691 then) 0.3 s in, so
-- each starts that far IN, minus a beat of attack; the loop is a quiet
-- recording (a quarter of full scale), so it plays at WATER_LOOP_GAIN
-- times the dragon's volume and comes up quickly.
local CAST_EXTRA_SOUND_START = 0.12
local EXPLOSION_WATER_SOUND_ID = "rbxassetid://140462902871177"
-- It peaks 0.17 s in (measured 2026-12-09).
local EXPLOSION_WATER_SOUND_START = 0.08
local EXPLOSION_WATER_GAIN = 1.6
local WATER_LOOP_FADE_IN = 0.12 -- 0.4 at first
local WATER_LOOP_GAIN = 2.2
-- The roar (104003579725868, by far the loudest) at this share of the
-- dragon's volume (2026-12-09, the user's call: lower).
local ROAR_SOUND_ID = "rbxassetid://104003579725868"
local ROAR_GAIN = 0.55
-- QUIETER (2026-12-02; 0.8 for every dragon before). A strip dragon (the
-- miniboss's) is quieter still, and when several sound at once (his Tidal
-- Requiem lanes) each one after the first within CROWD_SECONDS is turned
-- down further: the 2nd to a half, the 3rd to a third, and so on, so a
-- wave of them is about twice one dragon, not six times.
local SOUND_VOLUME = 0.3 -- 0.45 until 2026-12-03: the player's cast was too loud
local STRIP_SOUND_VOLUME = 0.3
local CROWD_SECONDS = 0.4
local recentSounds: { [string]: { number } } = { cast = {}, burst = {} }

-- The volume for one more `kind` of sound right now (see QUIETER).
local function crowdVolume(kind: string, base: number): number
	local now = os.clock()
	local times = recentSounds[kind]
	for index = #times, 1, -1 do
		if now - times[index] > CROWD_SECONDS then
			table.remove(times, index)
		end
	end
	table.insert(times, now)
	return base / #times
end
local SOUND_SECONDS = 8
-- The roar comes up over ROAR_FADE_IN and dies away over ROAR_FADE_OUT
-- from the impact (it started and was cut dead at first).
local ROAR_FADE_IN = 0.3
-- It starts this far INTO the sound, so the roar itself comes that much
-- sooner (the user's call: 0.15 s earlier; it cannot start before the
-- cast).
local ROAR_SKIP_SECONDS = 0.15
local ROAR_FADE_OUT = 0.5

-- LOADED AHEAD (they were fetched on first play at first, and came late).
task.spawn(function()
	-- As Sound instances: a bare id is fetched as an image and fails.
	local sounds: { Instance } = {}
	local ids = { JUTSU_SOUND_ID, WATER_LOOP_SOUND_ID, CAST_SOUND_IDS[1], CAST_SOUND_IDS[2] }
	for _, soundId in EXPLOSION_SOUND_IDS do
		table.insert(ids, soundId)
	end
	for _, soundId in CAST_EXTRA_SOUND_IDS do
		table.insert(ids, soundId)
	end
	for _, soundId in ids do
		local sound = Instance.new("Sound")
		sound.SoundId = soundId
		table.insert(sounds, sound)
	end
	pcall(function()
		ContentProvider:PreloadAsync(sounds)
	end)
end)
-- An attachment of the trails this far or more behind the head is a far
-- end, laid along the path (see the trails in the cast).
local TRAIL_FREE_FROM_STUDS = 1
local STRIP_BITE_SECONDS = 0.4

-- A STRIP DRAGON (2026-12-01, the Runic Executioner's water attacks;
-- MobController flyStripDragon): the same dragon with nobody casting it.
-- It runs flat from `cframe` (on the floor, looking down the strip) for
-- `length` studs in `seconds`, in its own colours, and bursts at the end
-- out to `blastRadius`. No hand seal, no rise, no server marker.
export type Strip = {
	cframe: CFrame,
	length: number,
	seconds: number,
	-- Its colours; none, the player spell's own (2026-12-22: the Runic
	-- Executioner's went back to blue).
	water: Color3?,
	foam: Color3?,
	eye: Color3?,
	blastRadius: number,
	-- The roar starts this long BEFORE the dragon appears (at the strip's
	-- start, then on its head).
	roarLead: number?,
	-- Who lets it go (the miniboss): the cast's water aura rises round
	-- them as the player's does, sized to them, in the strip's colour
	-- (2026-12-08).
	caster: Model?,
	-- Seconds from the call until the dragon is let go (the attack's
	-- wind-up). Given, the module is called as the wind-up STARTS: the
	-- caster's aura rises at once and holds until AURA_AFTER_LAUNCH_SECONDS
	-- after the dragon comes out (2026-12-08, the user's call; it rose as
	-- the dragon was let go before), and the roar and the dragon wait.
	launchIn: number?,
	-- Asked as the roar would start: false calls the dragon off (the
	-- caster died or was interrupted) and lets the aura fade.
	stillGo: (() -> boolean)?,
	-- While this says true the caster's aura LOOPS (its trails spiralling
	-- up again and again) and does not fade; once it says false the aura
	-- fades at once (2026-12-08: the Tidal Requiem, held for the whole
	-- move, until it ends or he dies).
	auraWhile: (() -> boolean)?,
	-- The head and its wind trails drawn this many times their size (the
	-- Runic Executioner's, 1.3 since 2026-12-25); none, 1.
	scale: number?,
}

-- The side each player's last dragon started tipped to (1 or -1).
local lastRollSide: { [Player]: number } = setmetatable({}, { __mode = "k" }) :: any

local function effectsFolder(): Instance
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	return (ignore and ignore:FindFirstChild("ArcaneSpells")) or ignore or workspace
end

local function sphere(size: number, color: Color3, transparency: number): Part
	local part = Instance.new("Part")
	part.Shape = Enum.PartType.Ball
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.Material = Enum.Material.Neon
	part.Color = color
	part.Transparency = transparency
	part.Size = Vector3.one * size
	return part
end

-- This player's marker, once it has streamed in (claimed locally, so a
-- later cast does not pick an old one).
local function findMarker(player: Player): BasePart?
	for _, child in effectsFolder():GetChildren() do
		if
			child.Name == MARKER_NAME
			and child:IsA("BasePart")
			and child:GetAttribute("OwnerId") == player.UserId
			and not child:GetAttribute("ClaimedVisual")
		then
			child:SetAttribute("ClaimedVisual", true)
			return child
		end
	end
	return nil
end

-- A 3D one-shot under `parent` (not yet playing).
local function worldSound(soundId: string, parent: Instance, volume: number): Sound
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Volume = volume
	sound.RollOffMode = Enum.RollOffMode.Linear
	sound.RollOffMinDistance = 20
	sound.RollOffMaxDistance = 140
	sound.Parent = parent
	return sound
end

-- THE JUTSU SOUND (2026-12-08, the user's call): the hand-seal cast sound
-- Fire Blast, Lighting Shatter and Shadow Clone Barrage play, on the
-- caster, at their settings (3D, heard nearby). (JUTSU_SOUND_ID is up
-- with the other sound ids, for the preload.)
local JUTSU_SOUND_VOLUME = 0.8
local CAST_EXTRA_SOUND_VOLUME = 0.7 -- 0.5 at first: too quiet
local function playJutsuSound(root: BasePart)
	local entries: { { id: string, volume: number, start: number } } = {
		{ id = JUTSU_SOUND_ID, volume = JUTSU_SOUND_VOLUME, start = 0 },
	}
	for _, soundId in CAST_EXTRA_SOUND_IDS do
		table.insert(entries, { id = soundId, volume = CAST_EXTRA_SOUND_VOLUME, start = CAST_EXTRA_SOUND_START })
	end
	for _, entry in entries do
		local sound = Instance.new("Sound")
		sound.Name = "JutsuSound"
		sound.SoundId = entry.id
		sound.Volume = entry.volume
		sound.RollOffMode = Enum.RollOffMode.InverseTapered
		sound.RollOffMinDistance = 15
		sound.RollOffMaxDistance = 90
		sound.Parent = root
		sound.TimePosition = entry.start
		sound:Play()
		-- Again once it plays: Play can put it back to the start.
		sound.TimePosition = entry.start
		GameClock.Debris(sound, 5)
	end
end

-- The explosion at `at`, out to `radius`: the artist's burst
-- (GameAssets.VFX.WaterDragon.Explosion, 2026-12-22; a swelling ball of
-- water and a puff of spray before), sized to the blast and set on the
-- floor. `recolor` turns its blue to another hue, keeping each colour's
-- own shade and its whites (the Runic Executioner's red dragons).
local function recolorEmitters(clone: Instance, recolor: Color3)
	local hue = recolor:ToHSV()
	for _, descendant in clone:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			local keypoints = {}
			for _, keypoint in descendant.Color.Keypoints do
				local _, saturation, value = keypoint.Value:ToHSV()
				table.insert(
					keypoints,
					ColorSequenceKeypoint.new(keypoint.Time, Color3.fromHSV(hue, saturation, value))
				)
			end
			descendant.Color = ColorSequence.new(keypoints)
		end
	end
end

local function explode(at: Vector3, radius: number, water: Color3, recolor: Color3?, volume: number)
	emitVFXPart(ASSET_FOLDER .. "/" .. EXPLOSION_ASSET, CFrame.new(at), effectsFolder(), {
		Scale = radius / EXPLOSION_AUTHORED_RADIUS * EXPLOSION_SIZE,
		MaxParticleSize = EXPLOSION_MAX_PARTICLE_STUDS,
		DefaultEmitCount = EXPLOSION_DEFAULT_EMIT_COUNT,
		GroundSnapDistance = EXPLOSION_GROUND_SNAP_STUDS,
		Prepare = if recolor
			then function(clone: BasePart)
				recolorEmitters(clone, recolor)
			end
			else nil,
	})
	local light = Instance.new("PointLight")
	light.Color = water
	light.Range = radius * 2
	light.Brightness = 3
	local lightHolder = Instance.new("Attachment")
	lightHolder.WorldPosition = at
	light.Parent = lightHolder
	lightHolder.Parent = workspace.Terrain
	TweenService:Create(light, TweenInfo.new(BLAST_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Brightness = 0,
	}):Play()
	GameClock.Debris(lightHolder, BLAST_SECONDS + 0.1)
	-- Its two sounds, on a holder of their own that outlives the blast.
	local holder = Instance.new("Attachment")
	holder.WorldPosition = at
	holder.Parent = workspace.Terrain
	for _, soundId in EXPLOSION_SOUND_IDS do
		local isWaterSound = soundId == EXPLOSION_WATER_SOUND_ID
		local sound = worldSound(soundId, holder, if isWaterSound then volume * EXPLOSION_WATER_GAIN else volume)
		sound:Play()
		if isWaterSound then
			sound.TimePosition = EXPLOSION_WATER_SOUND_START
		end
	end
	GameClock.Debris(holder, SOUND_SECONDS)
end

-- The dragon's head: `place` puts it at a CFrame (looking down -Z) with
-- its jaw at an angle in degrees, `fade` makes it vanish, and `part` is
-- where the spray streams from. `below` is how far it reaches under the
-- point it is placed at.
type Head = {
	part: BasePart,
	below: number,
	place: (at: CFrame, jawDegrees: number) -> (),
	fade: () -> (),
}

-- The floor's height under `position`, or nil with none in reach.
local function floorHeight(position: Vector3): number?
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local map = ignore and ignore:FindFirstChild("Map")
	local rooms = map and map:FindFirstChild("DungeonRooms")
	if not rooms then
		return nil
	end
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = { rooms }
	local hit = workspace:Raycast(position, Vector3.new(0, -FLOOR_RAY_STUDS, 0), params)
	return if hit then hit.Position.Y else nil
end

-- `beams` clear over `seconds` at full size, then thin to nothing over
-- TRAIL_SHRINK_SECONDS and switch off.
local function fadeBeams(beams: { Beam }, seconds: number)
	type Authored = { beam: Beam, transparency: NumberSequence, width0: number, width1: number }
	local authored: { Authored } = {}
	for _, beam in beams do
		table.insert(authored, {
			beam = beam,
			transparency = beam.Transparency,
			width0 = beam.Width0,
			width1 = beam.Width1,
		})
	end
	local started = GameClock.Now()
	local connection: RBXScriptConnection
	connection = RunService.RenderStepped:Connect(function()
		local since = GameClock.Now() - started
		local cleared = math.clamp(since / seconds, 0, 1)
		local eased = math.sin(cleared * math.pi / 2)
		local shrink = math.clamp((since - seconds) / TRAIL_SHRINK_SECONDS, 0, 1)
		local width = 1 - shrink * shrink
		local progress = shrink
		for _, entry in authored do
			if not entry.beam.Parent then
				continue
			end
			local keypoints = {}
			for _, keypoint in entry.transparency.Keypoints do
				table.insert(
					keypoints,
					NumberSequenceKeypoint.new(keypoint.Time, keypoint.Value + (1 - keypoint.Value) * eased)
				)
			end
			entry.beam.Transparency = NumberSequence.new(keypoints)
			entry.beam.Width0 = entry.width0 * width
			entry.beam.Width1 = entry.width1 * width
			if progress >= 1 then
				entry.beam.Enabled = false
			end
		end
		if progress >= 1 then
			connection:Disconnect()
		end
	end)
end

local function ballHead(folder: Instance): Head
	local ball = sphere(4.5, WATER, 0.05)
	ball.Parent = folder
	return {
		part = ball,
		below = ball.Size.Y / 2,
		place = function(at: CFrame, _jawDegrees: number)
			ball.CFrame = at
		end,
		fade = function()
			ball.Transparency = 1
		end,
	}
end

local function buildHead(folder: Instance, scale: number?): Head
	local assets = ReplicatedStorage.GameAssets.VFX:FindFirstChild(ASSET_FOLDER)
	local template = (assets and assets:FindFirstChild(HEAD_ASSET))
		or ReplicatedStorage.GameAssets.VFX:FindFirstChild(HEAD_ASSET)
	if not template or not template:IsA("Model") then
		return ballHead(folder)
	end
	local model = template:Clone()
	model:ScaleTo(model:GetScale() * HEAD_SCALE * (scale or 1))
	local headPart = model:FindFirstChild("Head")
	local jaw = model:FindFirstChild("Jaw")
	local hinge = headPart and headPart:FindFirstChild("JawHinge")
	if
		not headPart
		or not headPart:IsA("BasePart")
		or not jaw
		or not jaw:IsA("BasePart")
		or not hinge
		or not hinge:IsA("Attachment")
	then
		model:Destroy()
		return ballHead(folder)
	end

	-- Everything is anchored and placed by hand each frame: the fixed parts
	-- ride the pivot, the jaw turns about the hinge's Z axis. The pivot is
	-- the model's centre, faced from the hinge (the snout its -X, the top
	-- its +Y), not the model's own pivot rotation: a pivot reset in Studio
	-- (2026-12-07) turned the head sideways.
	local hingeFrame = hinge.WorldCFrame
	local pivot = CFrame.fromMatrix(model:GetPivot().Position, hingeFrame.LookVector, hingeFrame.UpVector)
	local hingeFromPivot = pivot:ToObjectSpace(hinge.WorldCFrame)
	local jawFromHinge = hinge.WorldCFrame:ToObjectSpace(jaw.CFrame)
	local fixed: { [BasePart]: CFrame } = {}
	local parts: { BasePart } = {}
	-- Its own particles, beams and trails, all on while it flies.
	local effects: { any } = {}
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("ParticleEmitter") or descendant:IsA("Beam") or descendant:IsA("Trail") then
			descendant.Enabled = true
			table.insert(effects, descendant)
		end
	end
	local below = 0
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("BasePart") then
			local offset = pivot:ToObjectSpace(descendant.CFrame)
			local size = descendant.Size
			local reach = math.abs(offset.RightVector.Y) * size.X / 2
				+ math.abs(offset.UpVector.Y) * size.Y / 2
				+ math.abs(offset.LookVector.Y) * size.Z / 2
			below = math.max(below, reach - offset.Position.Y)
			descendant.Anchored = true
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
			descendant.CastShadow = false
			table.insert(parts, descendant)
			if descendant ~= jaw then
				fixed[descendant] = pivot:ToObjectSpace(descendant.CFrame)
			end
		end
	end
	model.Parent = folder
	return {
		part = headPart,
		below = below,
		place = function(at: CFrame, jawDegrees: number)
			-- The upper head lifts (snout up, about the hinge) by its share
			-- of how far open the jaw is.
			local open = math.clamp((jawDegrees - JAW_SHUT) / (JAW_WIDE - JAW_SHUT), 0, 1)
			local hingeAt = at * hingeFromPivot
			local lifted = hingeAt * CFrame.Angles(0, 0, -math.rad(HEAD_LIFT_WIDE * open)) * hingeFromPivot:Inverse()
			for part, offset in fixed do
				part.CFrame = lifted * offset
			end
			jaw.CFrame = hingeAt * CFrame.Angles(0, 0, math.rad(jawDegrees)) * jawFromHinge
		end,
		fade = function()
			local beams: { Beam } = {}
			for _, effect in effects do
				if effect:IsA("Beam") then
					table.insert(beams, effect)
				else
					effect.Enabled = false
				end
			end
			fadeBeams(beams, TRAIL_FADE_SECONDS)
			local info = TweenInfo.new(HEAD_FADE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
			for _, part in parts do
				TweenService:Create(part, info, { Transparency = 1 }):Play()
			end
		end,
	}
end

-- The water aura round the caster (see ASSET_FOLDER): it rises with them,
-- its trails spiralling up, then fades away. `floorDrop`: the floor's
-- depth under `root` (a player's by default); `scale` sizes it to a
-- bigger caster; `tint` recolours it. `fadeAt` (os.clock time, asked
-- each frame) holds it until then in place of AURA_HOLD_SECONDS;
-- `onGone` runs once it is destroyed. While `loopWhile` says true it
-- rises again every AURA_LOOP_SECONDS (its trails cleared at each
-- restart, so none streaks back down) and never fades.
local function castAura(
	root: BasePart,
	floorDrop: number?,
	scale: number?,
	tint: Color3?,
	fadeAt: (() -> number)?,
	onGone: (() -> ())?,
	loopWhile: (() -> boolean)?
)
	local assets = ReplicatedStorage.GameAssets.VFX:FindFirstChild(ASSET_FOLDER)
	local template = assets and assets:FindFirstChild("Aura")
	if not template or not template:IsA("Model") then
		return
	end
	local aura = template:Clone()
	if scale and scale > 1 then
		aura:ScaleTo(aura:GetScale() * scale)
	end
	if tint then
		for _, descendant in aura:GetDescendants() do
			if descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") or descendant:IsA("Beam") then
				descendant.Color = ColorSequence.new(tint)
			end
		end
	end
	local start = aura:FindFirstChild("Start")
	local finish = aura:FindFirstChild("End")
	if not start or not start:IsA("BasePart") or not finish or not finish:IsA("BasePart") then
		aura:Destroy()
		if onGone then
			onGone()
		end
		return
	end
	for _, descendant in aura:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.Anchored = true
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
			descendant.CastShadow = false
		elseif descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") or descendant:IsA("Beam") then
			descendant.Enabled = true
		end
	end
	-- Every piece kept where it was authored relative to Start, which sits
	-- on the floor under the caster.
	local startAt = start.CFrame
	local offsets: { [BasePart]: CFrame } = {}
	for _, descendant in aura:GetDescendants() do
		if descendant:IsA("BasePart") and descendant ~= start then
			offsets[descendant] = startAt:ToObjectSpace(descendant.CFrame)
		end
	end
	local rise = startAt:ToObjectSpace(finish.CFrame).Position
	local trails: { Trail } = {}
	for _, descendant in aura:GetDescendants() do
		if descendant:IsA("Trail") then
			table.insert(trails, descendant)
		end
	end
	local loopStartedAt: number? = nil
	local targets = vfxFade.capture(aura)
	vfxFade.apply(targets, 0)
	local function base(): CFrame
		return CFrame.new(root.Position - Vector3.new(0, floorDrop or FLOOR_DROP, 0))
	end
	local function place(progress: number)
		local at = base()
		for part, offset in offsets do
			part.CFrame = at * offset
		end
		local eased = 1 - (1 - progress) ^ 2
		start.CFrame = at * CFrame.new(rise * eased) * CFrame.Angles(0, eased * AURA_TURNS * math.pi * 2, 0)
	end
	place(0)
	aura.Parent = effectsFolder()
	task.spawn(vfxFade.run, targets, 0, 1, 0.15)
	local started = os.clock()
	local fading = false
	local connection: RBXScriptConnection
	local gone = false
	local function destroy()
		connection:Disconnect()
		aura:Destroy()
		if not gone then
			gone = true
			if onGone then
				onGone()
			end
		end
	end
	connection = RunService.RenderStepped:Connect(function()
		if not aura.Parent or not root.Parent then
			destroy()
			return
		end
		local now = os.clock()
		local elapsed = now - started
		local holding = not fading and loopWhile ~= nil and loopWhile()
		if holding and elapsed >= AURA_LOOP_SECONDS then
			-- Looping: rise again from the floor every AURA_LOOP_SECONDS.
			local cycleStart = started + math.floor(elapsed / AURA_LOOP_SECONDS) * AURA_LOOP_SECONDS
			if loopStartedAt ~= cycleStart then
				loopStartedAt = cycleStart
				place(0)
				for _, trail in trails do
					trail:Clear()
				end
			end
			place(math.clamp((now - cycleStart) / AURA_RISE_SECONDS, 0, 1))
		else
			local from = loopStartedAt or started
			place(math.clamp((now - from) / AURA_RISE_SECONDS, 0, 1))
		end
		local due = if holding
			then false
			elseif fadeAt then now >= fadeAt()
			else elapsed >= AURA_RISE_SECONDS + AURA_HOLD_SECONDS
		if not fading and due then
			fading = true
			vfxFade.disableEmitters(targets)
			task.spawn(vfxFade.run, targets, 1, 0, AURA_FADE_SECONDS)
			GameClock.Delay(AURA_FADE_SECONDS + 0.4, destroy)
		end
	end)
end

-- A strip caster's aura (the miniboss), one per caster at a time: a
-- second dragon from the same wind-up (Tidal Requiem's lanes) pushes the
-- one aura's fade back rather than stacking another.
type CasterAura = { fadeAt: number, holdWhile: (() -> boolean)?, held: boolean }
local casterAuras: { [Model]: CasterAura } = {}

local function casterAura(strip: Strip, fadeAt: number): CasterAura?
	local caster = strip.caster
	local casterRoot = caster and (caster:FindFirstChild("HumanoidRootPart") or caster.PrimaryPart)
	if not caster or not casterRoot or not casterRoot:IsA("BasePart") then
		return nil
	end
	local entry = casterAuras[caster]
	if entry then
		entry.fadeAt = math.max(entry.fadeAt, fadeAt)
		if strip.auraWhile then
			entry.holdWhile = strip.auraWhile
		end
		return entry
	end
	local fresh: CasterAura = { fadeAt = fadeAt, holdWhile = strip.auraWhile, held = false }
	casterAuras[caster] = fresh
	-- The miniboss's cast sounds like the player's: once per aura, so the
	-- Tidal Requiem's lanes do not stack it.
	playJutsuSound(casterRoot)
	-- The floor under the mob's root, and its size next to a player's.
	local humanoid = caster:FindFirstChildOfClass("Humanoid")
	local drop = casterRoot.Size.Y / 2 + (if humanoid then humanoid.HipHeight else 0)
	castAura(casterRoot, drop, drop / FLOOR_DROP, strip.water, function()
		return fresh.fadeAt
	end, function()
		if casterAuras[caster] == fresh then
			casterAuras[caster] = nil
		end
	end, function(): boolean
		local holdWhile = fresh.holdWhile
		local holding = holdWhile ~= nil and holdWhile()
		if fresh.held and not holding then
			-- The move is over (or he died): fade now, not on a later dragon's
			-- schedule.
			fresh.fadeAt = os.clock()
		end
		fresh.held = holding
		return holding
	end)
	return fresh
end

-- The caster's side of the spell: the hand seal, the slowed walk and the
-- water aura. (Not for a strip dragon, which nobody casts.)
local function castBy(player: Player, character: Model, data: any)
	local casterRoot = character:FindFirstChild("HumanoidRootPart")
	if casterRoot and casterRoot:IsA("BasePart") then
		castAura(casterRoot)
		playJutsuSound(casterRoot)
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local animator = humanoid and humanoid:FindFirstChildOfClass("Animator")
	local castSeconds = math.max(data.duration or 0.5, 0.05)
	if animator then
		local track = loadOneShotAnimation(animator, handSeal)
		track.Priority = Enum.AnimationPriority.Action4
		local length = if track.Length > 0 then track.Length else HAND_SEAL_SECONDS
		track:Play(HAND_SEAL_FADE_IN, 1, length / HAND_SEAL_PLAY_SECONDS)
		-- Frozen on its last frame (a track that runs out drops back to
		-- the idle at once), as the Domain's cast does.
		local holdLastFrame: RBXScriptConnection
		holdLastFrame = RunService.Heartbeat:Connect(function(deltaTime: number)
			if not track.IsPlaying then
				holdLastFrame:Disconnect()
				return
			end
			local trackLength = track.Length
			if trackLength <= 0 then
				return
			end
			if track.TimePosition + deltaTime * track.Speed >= trackLength then
				track:AdjustSpeed(0)
				track.TimePosition = trackLength - HAND_SEAL_END_MARGIN
				holdLastFrame:Disconnect()
			end
		end)
		-- Let go so it has faded out as the cast lock ends.
		GameClock.Delay(math.max(castSeconds - HAND_SEAL_FADE_OUT, HAND_SEAL_PLAY_SECONDS), function()
			holdLastFrame:Disconnect()
			if track.IsPlaying then
				track:Stop(HAND_SEAL_FADE_OUT)
			end
		end)
	end
	-- The caster's own client owns their movement.
	if player == Players.LocalPlayer then
		local claim = claimWalkSpeed(character, CAST_WALK_SPEED)
		GameClock.Delay(castSeconds, function()
			restoreWalkSpeed(character, CAST_WALK_SPEED, claim)
		end)
	end
end

-- The cast's sounds, started under `parent`: each from ROAR_SKIP_SECONDS
-- into the sound and fading in.
local function startRoar(parent: Instance, volume: number): { Sound }
	local roars: { Sound } = {}
	for _, soundId in CAST_SOUND_IDS do
		local target = if soundId == ROAR_SOUND_ID then volume * ROAR_GAIN else volume
		local roar = worldSound(soundId, parent, target)
		roar.Volume = 0
		roar.TimePosition = ROAR_SKIP_SECONDS
		roar:Play()
		-- Again once it plays: Play can put it back to the start.
		roar.TimePosition = ROAR_SKIP_SECONDS
		TweenService:Create(roar, TweenInfo.new(ROAR_FADE_IN, Enum.EasingStyle.Sine, Enum.EasingDirection.Out), {
			Volume = target,
		}):Play()
		table.insert(roars, roar)
	end
	-- The water loop, from silence (it fades out with the roars).
	local water = worldSound(WATER_LOOP_SOUND_ID, parent, 0)
	water.Looped = true
	water:Play()
	TweenService:Create(water, TweenInfo.new(WATER_LOOP_FADE_IN, Enum.EasingStyle.Sine, Enum.EasingDirection.Out), {
		Volume = volume * WATER_LOOP_GAIN,
	}):Play()
	table.insert(roars, water)
	return roars
end

-- One dragon. `earlyRoar` is the cast sounds already playing for it (a
-- strip dragon's lead-in), moved onto its head.
local function fly(player: Player, preload: boolean?, cframe: CFrame?, strip: Strip?, earlyRoar: { Sound }?)
	local character = player.Character
	if preload then
		return
	end
	local data = ArcaneData[SPELL]
	local root = character and character:FindFirstChild("HumanoidRootPart")
	-- (A strip caster's aura rises with the wind-up: casterAura, from the
	-- module's entry with Strip.launchIn.)
	if not strip then
		if not character or not root or not root:IsA("BasePart") then
			return
		end
		castBy(player, character, data)
	end
	local start: CFrame = if strip then strip.cframe elseif cframe then cframe else (root :: BasePart).CFrame
	local recolor = if strip then strip.water else nil
	local water = recolor or WATER
	local foam = (if strip then strip.foam else nil) or FOAM
	-- A strip dragon does not rear up: it runs its strip flat, end to end.
	local riseHeight = if strip then 0 else RISE_HEIGHT
	local look = Vector3.new(start.LookVector.X, 0, start.LookVector.Z)
	look = if look.Magnitude > 0.01 then look.Unit else Vector3.zAxis
	local side = look:Cross(Vector3.yAxis)
	-- Which side the head starts tipped to: the other one from this
	-- player's last cast (it came from the cast's position at first, which
	-- gave the same side again and again).
	local rollSide = -(lastRollSide[player] or -1)
	lastRollSide[player] = rollSide
	-- Its path starts `behind` studs behind the caster, so it is that much
	-- longer than the lane the server sweeps.
	local behind = if strip then 0 else math.max(data.riseBehindStuds or 0, 0)
	-- The longest it can run, an empty lane (emptyTravelDistance): the
	-- server's BurstAt cuts it short where it hits.
	local total = if strip
		then strip.length
		else math.max(data.emptyTravelDistance or 0, data.travelDistance or 40) + behind
	local explosionRadius = if strip then strip.blastRadius else data.explosionRadius or 10
	local speed = if strip then strip.length / math.max(strip.seconds, 0.05) else math.max(data.dragonSpeed or 60, 1)
	local riseSeconds = if strip then 0 else math.max(data.riseSeconds or 0, 0.01)

	local folder = Instance.new("Folder")
	folder.Name = "WaterDragon"
	local stripScale = (if strip then strip.scale else nil) or 1
	local head = buildHead(folder, stripScale)
	if strip and recolor then
		-- Its own colours: the head's meshes, and the eye.
		for _, descendant in folder:GetDescendants() do
			if descendant:IsA("BasePart") then
				descendant.Color = if descendant.Name == "Eye" then strip.eye or water else water
			elseif descendant:IsA("ParticleEmitter") or descendant:IsA("Beam") or descendant:IsA("Trail") then
				(descendant :: any).Color = ColorSequence.new(foam, water)
			end
		end
	end
	local roars: { Sound } = if earlyRoar
		then earlyRoar
		else startRoar(head.part, if strip then crowdVolume("cast", STRIP_SOUND_VOLUME) else SOUND_VOLUME)
	if earlyRoar then
		for _, roar in earlyRoar do
			roar.Parent = head.part
		end
	end
	-- THE WIND TRAILS (2026-12-01): GameAssets.VFX.WaterDragonWindTrails,
	-- a part of beams streaming back off the head, kept exactly on the
	-- head's CFrame every frame and cut on the impact.
	local trails: BasePart? = nil
	local trailBeams: { Beam } = {}
	-- NOT LOCKED TO THE HEAD (later that day): each trail starts on the
	-- head, but its far end is laid back along the PATH the head has
	-- flown, as far behind as it was authored, so the trails bend over the
	-- rise and lag through the bob instead of sticking out stiff behind.
	local trailEnds: { { attachment: Attachment, offset: Vector3 } } = {}
	local trailTemplate = ReplicatedStorage.GameAssets.VFX:FindFirstChild(TRAILS_ASSET)
	if trailTemplate and trailTemplate:IsA("BasePart") then
		local copy = trailTemplate:Clone()
		copy.Anchored = true
		copy.CanCollide = false
		copy.CanQuery = false
		copy.CanTouch = false
		copy.Transparency = 1
		for _, descendant in copy:GetDescendants() do
			if descendant:IsA("Beam") then
				if recolor then
					descendant.Color = ColorSequence.new(foam)
				end
				descendant.Brightness = TRAIL_BRIGHTNESS
				descendant.Width0 *= stripScale
				descendant.Width1 *= stripScale
				descendant.Segments = math.min(math.ceil(descendant.Segments * TRAIL_LENGTH_SCALE), 1000)
				table.insert(trailBeams, descendant)
			end
		end
		for _, descendant in copy:GetDescendants() do
			if descendant:IsA("Attachment") and descendant.Position.Z > TRAIL_FREE_FROM_STUDS then
				descendant.Position *= TRAIL_LENGTH_SCALE
				table.insert(trailEnds, { attachment = descendant, offset = descendant.Position })
			end
		end
		copy.Parent = folder
		trails = copy
	end
	-- The line it flies: FLY_HEIGHT above the caster's root, raised if that
	-- would put its underside in the floor.
	local origin = start.Position + Vector3.new(0, FLY_HEIGHT, 0)
	local floor = floorHeight(start.Position)
	if strip then
		-- The strip's CFrame is on the floor already.
		origin = start.Position + Vector3.new(0, head.below + GROUND_CLEARANCE, 0)
	elseif floor then
		local lowest = floor + head.below + GROUND_CLEARANCE
		if origin.Y < lowest then
			origin = Vector3.new(origin.X, lowest, origin.Z)
		end
	end
	origin -= look * behind
	-- (No spray off the head, and no water welling up under the rise: the
	-- white smoke puffs were removed 2026-12-01, the user's call. No body of
	-- water spheres behind the head since 2026-12-07 either: the head's own
	-- particles and the wind trails are the body now.)
	-- The splash where the head breaks out of the floor (the rise starts
	-- under it, behind the caster; a strip dragon starts on its strip).
	local breakOut = origin - Vector3.new(0, head.below + GROUND_CLEARANCE, 0)
	emitVFXPart(ASSET_FOLDER .. "/Ground", CFrame.new(breakOut), nil, {
		DefaultEmitCount = GROUND_EMIT_COUNT,
		GroundSnapDistance = 10,
		GroundLift = 0,
		Tint = recolor,
	})
	-- A point on the dragon's path, by studs along it. Below 0 is the rise:
	-- straight up behind the caster, from -RISE_HEIGHT (the flight
	-- line) to 0 (the top). From 0 it is the lane: straight over the
	-- ground, diving from the top back to the line, then bobbing and
	-- swaying gently on it.
	local function cornerPoint(distance: number): Vector3
		if distance < 0 then
			if strip then
				-- Straight back from the strip's start (its body, at first).
				return origin + look * distance
			end
			-- Below -RISE_HEIGHT it is under the flight line, and soon
			-- under the floor: where it comes up from (see the rise).
			local climbed = math.min(distance + riseHeight, riseHeight)
			return origin + Vector3.yAxis * climbed
		end
		local clamped = math.min(distance, total)
		local dive = riseHeight * 0.5 * (1 + math.cos(math.pi * math.min(clamped / DIVE_STUDS, 1)))
		local rise = BOB_STUDS * 0.5 * (1 - math.cos(clamped / BOB_LENGTH * math.pi * 2))
		local sway = SWAY_STUDS * math.sin(clamped / SWAY_LENGTH * math.pi * 2)
		return origin + look * clamped + Vector3.yAxis * (dive + rise) + side * sway
	end
	-- The same path with the top of the rise rounded: a curve from a little
	-- below the top to a little down the lane, so the head turns over
	-- smoothly.
	local function pathPoint(distance: number): Vector3
		if strip or math.abs(distance) >= RISE_CORNER_STUDS then
			return cornerPoint(distance)
		end
		local t = (distance + RISE_CORNER_STUDS) / (RISE_CORNER_STUDS * 2)
		local from = cornerPoint(-RISE_CORNER_STUDS)
		local top = cornerPoint(0)
		local to = cornerPoint(RISE_CORNER_STUDS)
		return from * (1 - t) * (1 - t) + top * 2 * t * (1 - t) + to * t * t
	end
	-- The head there, pointing along the path.
	local function headFrame(distance: number): CFrame
		local at = pathPoint(distance)
		local along = pathPoint(distance + 1.5) - pathPoint(distance - 1.5)
		local tangent = if along.Magnitude > 0.01 then along.Unit else Vector3.yAxis
		-- Climbing straight up, its back is to the caster.
		local upHint = if math.abs(tangent.Y) > 0.98 then -look else Vector3.yAxis
		local roll =
			math.rad(rollSide * (HEAD_ROLL_START_DEGREES - HEAD_ROLL_DEGREES * math.clamp(distance / total, 0, 1)))
		return CFrame.lookAt(at, at + tangent, upHint) * CFrame.Angles(0, 0, roll)
	end

	-- Placed before it is shown: the head would draw for a frame where its
	-- asset was authored.
	head.place(headFrame(-riseSeconds * speed), JAW_START)
	folder.Parent = effectsFolder()

	-- The jaw `elapsed` seconds into the cast: shut, wide, shut, JAW_BITES
	-- times over the rise and a full run, on a cosine so it never jerks.
	local wholeSeconds = riseSeconds + total / speed
	-- A strip dragon snaps its jaws the whole way across, one bite every
	-- STRIP_BITE_SECONDS.
	local bites = if strip then math.max(JAW_BITES, math.floor(wholeSeconds / STRIP_BITE_SECONDS + 0.5)) else JAW_BITES
	local function jawAt(elapsed: number): number
		local progress = math.clamp(elapsed / wholeSeconds, 0, 1)
		local open = 0.5 * (1 - math.cos(progress * bites * math.pi * 2))
		return JAW_START + (JAW_WIDE - JAW_START) * open
	end

	local started = os.clock()
	local startedOnServerClock = workspace:GetServerTimeNow()
	local lastFrame = started
	-- How far this dragon's clock has been set back to match the server's.
	local shift = 0
	local marker: BasePart? = nil
	-- Where the server says it hit (studs down the lane), once known, and
	-- when the head got there.
	local impactStuds: number? = nil
	local impactedAt: number? = nil
	local stoppedStuds = 0
	local stoppedJaw = JAW_WIDE
	local connection: RBXScriptConnection? = nil
	connection = RunService.RenderStepped:Connect(function()
		local now = os.clock()
		local frame = now - lastFrame
		lastFrame = now
		-- A strip dragon has no server marker: it runs its strip and bursts.
		if not strip then
			marker = marker or findMarker(player)
		end
		local serverStarted = marker and marker:GetAttribute("StartedAt")
		if typeof(serverStarted) == "number" and not impactedAt then
			local wanted = math.clamp(serverStarted + DISPLAY_LAG - startedOnServerClock, -SYNC_MAX, SYNC_MAX)
			shift += math.clamp(wanted - shift, -SYNC_RATE * frame, SYNC_RATE * frame)
		end
		local elapsed = now - started - shift
		local burstAt = marker and marker:GetAttribute("BurstAt")
		if typeof(burstAt) == "Vector3" and not impactStuds then
			impactStuds = math.clamp((burstAt - origin):Dot(look), 0, total)
		end
		local reach = impactStuds or total
		-- Where the head is on its path: climbing (below 0) for riseSeconds,
		-- gathering speed so it goes over the top already moving (it slowed
		-- to a stop there before, then shot off), then down the lane.
		local ran = (elapsed - riseSeconds) * speed
		local onPath = math.min(ran, total)
		if ran < 0 then
			-- ONE SPEED, THE LANE'S, ALL THE WAY (2026-11-30). The climb was
			-- RISE_HEIGHT studs spread over the whole of riseSeconds: with
			-- the 0.75 s cast that is 13 studs a second on average against
			-- the lane's 35, so the head crawled up and over the top and
			-- then shot off. It now starts as far DOWN as riseSeconds at
			-- full speed takes (under the floor, behind the caster), bursts
			-- up through it and goes over the top without changing pace.
			-- The water wells up where it will break out meanwhile.
			onPath = ran
		end
		-- This client's dragon runs a little ahead of the server's, so the
		-- impact can arrive with the head already past it: the head stops
		-- where it is (never jumps back) and the explosion is the server's.
		local travelled = if impactedAt then stoppedStuds else onPath
		local headAt = headFrame(travelled)
		if trails then
			trails.CFrame = headAt
			for _, tail in trailEnds do
				local back = headFrame(travelled - tail.offset.Z)
				tail.attachment.WorldPosition = (back * CFrame.new(tail.offset.X, tail.offset.Y, 0)).Position
			end
		end

		if not impactedAt then
			head.place(headAt, jawAt(elapsed))
			if ran >= reach then
				-- The impact: it explodes there and the body is gone.
				impactedAt = now
				stoppedStuds = travelled
				stoppedJaw = jawAt(elapsed)
				explode(
					origin + look * reach,
					explosionRadius,
					water,
					recolor,
					if strip then crowdVolume("burst", STRIP_SOUND_VOLUME) else SOUND_VOLUME
				)
				fadeBeams(trailBeams, TRAIL_FADE_SECONDS)
				for _, roar in roars do
					TweenService:Create(
						roar,
						TweenInfo.new(ROAR_FADE_OUT, Enum.EasingStyle.Sine, Enum.EasingDirection.In),
						{ Volume = 0 }
					):Play()
				end
			end
			return
		end

		-- The jaws snap shut on the impact, then the head fades.
		local snap = math.clamp((now - impactedAt) / JAW_SNAP_SECONDS, 0, 1)
		head.place(headAt, stoppedJaw + (JAW_SHUT - stoppedJaw) * snap * snap)
		if snap >= 1 then
			if connection then
				connection:Disconnect()
			end
			head.fade()
			GameClock.Debris(folder, 0.7)
		end
	end)
	-- A safety net if the loop is cut short.
	GameClock.Debris(folder, total / speed + riseSeconds + 3)
end

-- A strip dragon let go now, its roar `roarLead` ahead of it.
local function startStrip(player: Player, cframe: CFrame?, strip: Strip)
	local lead = strip.roarLead or 0
	if lead > 0 then
		-- A strip dragon roars before it is let go.
		local holder = Instance.new("Attachment")
		holder.WorldPosition = strip.cframe.Position
		holder.Parent = workspace.Terrain
		local roar = startRoar(holder, crowdVolume("cast", STRIP_SOUND_VOLUME))
		GameClock.Delay(lead, function()
			fly(player, false, cframe, strip, roar)
			holder:Destroy()
		end)
		return
	end
	fly(player, false, cframe, strip, nil)
end

return function(player: Player, preload: boolean?, cframe: CFrame?, strip: Strip?)
	if strip and not preload and strip.launchIn then
		-- Called at the wind-up's start: the aura now, the roar and the
		-- dragon on time.
		local launchIn = math.max(strip.launchIn, 0)
		local aura = casterAura(strip, os.clock() + launchIn + AURA_AFTER_LAUNCH_SECONDS)
		local roarLead = math.clamp(strip.roarLead or 0, 0, launchIn)
		local launching: Strip = table.clone(strip)
		launching.launchIn = nil
		launching.roarLead = roarLead
		GameClock.Delay(launchIn - roarLead, function()
			if strip.stillGo and not strip.stillGo() then
				if aura then
					aura.fadeAt = os.clock()
				end
				return
			end
			startStrip(player, cframe, launching)
		end)
		return
	end
	if strip and not preload then
		startStrip(player, cframe, strip)
		return
	end
	fly(player, preload, cframe, nil, nil)
end
