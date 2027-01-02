--!strict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local LootPlan = require(ReplicatedStorage.Submodules.Core.Libraries.LootPlan)
local MobData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobData)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local dungeonContent = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.dungeonContent)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local RoomTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RoomTypes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

-- DungeonService is never required here: consumers reach it through
-- Blitz.OptionalService at call time or its signals (the service graph runs
-- one way; see Docs/Architecture.md),
-- and only the Dungeons place mounts it, so every use asks Blitz for it
-- by name at call time (Blitz.OptionalService) and skips the work when it
-- is absent.

local SPAWN_DELAY = 0.5

-- Combat-room queue tuning. Each combat CHUNK, at ACTIVATION time (first
-- player crossing in), snapshots the player count and builds:
--   * a total QUEUE of mobs it will spawn over its lifetime:
--         QUEUE_PER_ROOM[combatSegmentIndex] + ((players - 1) × QUEUE_PER_PLAYER)
--     where combatSegmentIndex is the room's FLOOR-wide COMBAT SEGMENT
--     ordinal, stamped at generation by DungeonGenerator. Miniboss/Boss and
--     Treasure/Shrine segments do NOT consume an ordinal, so the ladder
--     runs straight across the miniboss; past the ladder's end the last
--     entry repeats. Every floor is a fresh generation, so the ladder
--     RESETS per floor (design call, 2026-10).
--
--     The ordinal counts SEGMENTS, not chunks. DungeonData's
--     chunksPerRoom explodes each Combat segment into 2-3 physical rooms,
--     and the ladder is what each chunk of a TWO-chunk room fields —
--     solo, the authored ladder (2026-11-19, +35%) is 5, 7, 10, 12.
--     A room's TOTAL is always that two-chunk amount (2026-11-19): a
--     room that rolled 3 chunks splits the same total over them (10 ->
--     4 + 3 + 3, 24 -> 8 + 8 + 8), the odd mobs going to the first
--     chunks. 44 / 68 / 92 / 92 mobs a run Easy -> Nightmare
--     (DifficultyData has the sums).
--   * a CONCURRENT cap of how many can be alive in the chunk at once:
--         CONCURRENT_BASE + (players × CONCURRENT_PER_PLAYER)
--     clamped at CONCURRENT_MAX (5 base, +5/player → 10 / 15 / 20 / 25
--     for 1-4 players since 2026-11-19, for hordes; 8 / 10 / 12 / 14
--     earlier that day, 6 / 7 / 8 / 9 before) — the anti-swarm clamp.
-- Both are FROZEN at activation: a player dying or leaving mid-room
-- never shrinks the room's budget. A per-room thread tops the room back
-- up to the concurrent cap from the queue as mobs die, until the
-- queue is dry. The segment's exit gate only opens when every combat
-- room's queue is exhausted AND every spawned mob is dead
-- (DungeonService:_areSegmentMobsCleared).
-- DEFAULTS. Every dungeon overrides these through DungeonData[id].mobQueue
-- (perRoom / perPlayer, optional concurrent*), read at chunk activation
-- via _queueTuning. Rooms with no active dungeon (hand-placed test rooms)
-- fall back to these.
local QUEUE_PER_ROOM = { 5, 7, 10, 12 }
local QUEUE_PER_PLAYER = 3
local CONCURRENT_BASE = 5
local CONCURRENT_PER_PLAYER = 5
local CONCURRENT_MAX = 25
local QUEUE_POLL_SECONDS = 0.5
local QUEUE_START_DELAY = 1 -- matches the old pre-spawn beat after gate crossing

-- ANTI-KITE spawn placement (see _PickSpawnPoints).
--
-- A chunk's queue used to spawn ONLY at that chunk's SpawnPoints. Players
-- learned to open chunk 3, then fall back and kite through the already-
-- cleared chunks 1-2, where nothing ever spawns -- the more chunks in a
-- segment, the more free room to kite. Now, once a chunk's FIRST WAVE is
-- down (the initial fill up to its concurrent cap, always entirely in the
-- chunk itself), every top-up spawn is placed round-robin: the owning chunk
-- FIRST, then one in each PREVIOUS chunk of the same segment that players
-- are physically standing in. Kite back into chunk 1 and chunk 3's queue
-- starts landing mobs in chunk 1 too; kite into 1 and 2 and all three
-- get spawns. The owning chunk keeps its slot even when nobody is in it, so
-- falling back never fully quiets the room you're meant to clear.
--
-- NOTHING about the queue changes: budget, concurrent cap, roster and
-- segment-clear all still belong to the owning chunk -- a mob chunk 3's
-- queue drops into chunk 1 is still chunk 3's mob. Only WHERE it appears
-- moves. Presence is a real physical check (HRP over one of the chunk's
-- Floor parts) -- DungeonService's room cursor is party-wide, not per player.
local FLOOR_NAME = "Floor"
local PRESENCE_MAX_HEIGHT_ABOVE_FLOOR = 25
local PRESENCE_MAX_DEPTH_BELOW_FLOOR = 3

local SPAWN_POINTS_FOLDER_NAME = "SpawnPoints"
local ROOM_SPAWN_HEIGHT_OFFSET = 2
local ROOM_ATTRIBUTE = "RoomId"
local MAX_ACTIVE_MOBS = 75
-- Encounter waves scale with the party (2026-11-02): each wave spawns
-- MINIBOSS_WAVE_MOBS_PER_PLAYER mobs per active player (2 / 4 / 6 / 8 for
-- 1-4), each at a RANDOM regular SpawnPoint of the room, and the room holds
-- at most MINIBOSS_WAVE_ALIVE_PER_PLAYER adds per player before the next
-- wave waits (one wave fired every 45 s before, one mob per point, 8 alive).
local MINIBOSS_WAVE_MOBS_PER_PLAYER = 2
local MINIBOSS_WAVE_ALIVE_PER_PLAYER = 4
local MINIBOSS_WAVE_MAX_PLAYERS = 4

local MINIBOSS_SPAWN_POINT_NAME = "MinibossSpawnPoint"
local MINIBOSS_WAVE_INTERVAL = 45
-- How often a PAUSED (phase cutscene) or CAPPED wave spawner re-checks
-- whether it may spawn again. It used to spin every frame: both `continue`
-- branches skipped the trailing interval wait, so a paused or capped room
-- scanned the whole Mobs folder and warned once per Heartbeat.
local MINIBOSS_WAVE_POLL_SECONDS = 1

-- Puts a mob's root at `rootCFrame` by moving the WHOLE model (2026-12-22:
-- the skinned rigs hang their Head on a WeldConstraint, which keeps the
-- gap it finds when the model enters the world; moving the root alone
-- left the Head, and the damage numbers on it, a room away).
local function placeRootAt(model: Model, rootCFrame: CFrame)
	local root = model:FindFirstChild("HumanoidRootPart")
	if root and root:IsA("BasePart") then
		model:PivotTo(rootCFrame * root.CFrame:Inverse() * model:GetPivot())
	end
end

-- A Combat room's mob total is what TWO chunks of `perChunk` field,
-- however many chunks it rolled (QUEUE_REFERENCE_CHUNKS). This is chunk
-- `chunkIndex`'s share of that total: an even split, the remainder going
-- to the first chunks. A room with no chunk stamp (a hand-placed test
-- room) fields `perChunk`.
local QUEUE_REFERENCE_CHUNKS = 2
local function chunkShare(perChunk: number, chunkIndex: number?, chunkCount: number?): number
	if not chunkIndex or not chunkCount or chunkCount < 1 or chunkIndex < 1 then
		return perChunk
	end
	local total = perChunk * QUEUE_REFERENCE_CHUNKS
	local share = total // chunkCount
	return share + (if chunkIndex <= total % chunkCount then 1 else 0)
end

local MobSpawnService = {
	Name = "MobSpawnService",
	_debugLook = nil :: { mobName: string, floor: number }?,

	_mobPlan = LootPlan.new("single"), -- rebuilt per dungeon (BuildMobPlanForDungeon)
	_mobPlanDungeonId = nil :: string?,
	_mobsByRoom = {}, -- [roomId]: { Model, ... } — populated by the room queue
	_roomQueues = {}, -- [roomId]: { remaining: number, concurrentCap: number } — see SpawnMobsInRoom
	_activeMinibossWaves = {}, -- [roomId]: thread — running wave spawner per miniboss room
	_minibossWavesPaused = {}, -- [roomId]: true — wave spawner frozen (boss phase cutscene),
	-- One spawn asked for corruption (SpawnMobsAt); spent by RollCorruption.
	_forceCorruption = false,
}

MobSpawnService.OnMobSpawn = Signal.new()
MobSpawnService.OnMobDespawn = Signal.new()

-- Rolls CORRUPTION for one spawning mob (Shared/Data/CorruptionData): the
-- run difficulty's `corruptChance`, every kind of mob alike -- regular
-- mobs (MobSimService), minibosses and bosses (SpawnMinibossInRoom). The
-- spawner stamps the Corrupted attribute before parenting.
function MobSpawnService.RollCorruption(self: typeof(MobSpawnService)): boolean
	-- A spawn that asked for corruption (SpawnMobsAt's `corrupted`): the
	-- spawn path rolls synchronously, so the flag is spent by that mob.
	if self._forceCorruption then
		self._forceCorruption = false
		return true
	end
	local dungeonService = Blitz.OptionalService("DungeonService")
	local chance = if dungeonService then dungeonService:GetDifficultyScale().corruptChance or 0 else 0
	return chance > 0 and math.random() < chance
end

function MobSpawnService.IncrementMobCount(self: typeof(MobSpawnService), mob: Model)
	self.OnMobSpawn:Fire(mob)
end

function MobSpawnService.DecrementMobCount(self: typeof(MobSpawnService), mob: Model)
	-- Update all registries BEFORE firing the signal so every listener observes
	-- a fully-consistent post-death state (e.g. DungeonService's segment-clear
	-- check would otherwise see the dying mob still in _mobsByRoom and
	-- never trigger the gate-open).
	local roomId = mob:GetAttribute(ROOM_ATTRIBUTE)
	if roomId then
		local roomList = self._mobsByRoom[roomId]
		if roomList then
			local roomIdx = table.find(roomList, mob)
			if roomIdx then
				table.remove(roomList, roomIdx)
			end
		end
	end

	self.OnMobDespawn:Fire(mob)
end

--[ Per-dungeon mob pool ]--

-- The floor the run is on (1 outside a run).
function MobSpawnService._floor(_self: typeof(MobSpawnService)): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	return if dungeonService then dungeonService:GetFloor() else 1
end

-- The floor whose LOOK `mobName` spawns with (its recoloured rig and its
-- attack tint): this floor's, unless a debug command asked for another's
-- (/fightboss redexecutioner on floor 1; SetDebugLook).
function MobSpawnService._lookFloor(self: typeof(MobSpawnService), mobName: string): number
	local look = self._debugLook
	if look and look.mobName == mobName then
		return look.floor
	end
	return self:_floor()
end

-- DEBUG: `mobName` spawns with `floor`'s look from now on (nil: its own
-- floor's again).
function MobSpawnService.SetDebugLook(self: typeof(MobSpawnService), mobName: string, floor: number?)
	self._debugLook = if floor then { mobName = mobName, floor = floor } else nil
end

-- ReplicatedStorage.GameAssets.Mobs.<assetFolder>.Dungeon<floor> -- each
-- dungeon has its own folder of mob templates, named by its DungeonData
-- assetFolder, with one subfolder per floor (the floor's recolours). The
-- fallback chain (the biome's Dungeon1, the biome, then RunegroveForest's,
-- then the flat folder) is dungeonContent's, shared with the generator.
function MobSpawnService._mobFolder(self: typeof(MobSpawnService), dungeonId: string?): Instance
	return dungeonContent.PrimaryFolder(ReplicatedStorage.GameAssets.Mobs, dungeonId, self:_floor())
end

function MobSpawnService._activeDungeonId(_self: typeof(MobSpawnService)): string?
	local dungeonService = Blitz.OptionalService("DungeonService")
	local dungeon = dungeonService and dungeonService:GetActiveDungeon()
	return dungeon and dungeon.id or nil
end

-- Template for `mobName` on the ACTIVE dungeon's floor: the floor's own
-- rig, else the biome's Dungeon1 rig (a floor not recoloured yet), else
-- the fallback biome's (dungeonContent warns once per fallback). nil + a
-- warn when no folder in the chain has it -- a data error, not a reason
-- to spawn something else.
function MobSpawnService._mobTemplate(self: typeof(MobSpawnService), mobName: string): Model?
	local dungeonId = self:_activeDungeonId()
	local data = MobData[mobName]
	local template = self:_findRig(dungeonId, self:_lookFloor(mobName), mobName)
	-- A BORROWED RIG (MobData `rigOf`, 2026-12-16: the Runic Puppeteer and
	-- his puppets): a mob with no model of its own spawns another's,
	-- renamed and recoloured by _dressClone.
	local rigOf = data and (data :: any).rigOf
	if not template and type(rigOf) == "string" then
		template = dungeonContent.FindFloorAsset(ReplicatedStorage.GameAssets.Mobs, dungeonId, self:_floor(), rigOf)
	end
	if not template or not template:IsA("Model") then
		warn(
			("[MobSpawnService] No mob template '%s' for %s floor %d"):format(
				mobName,
				tostring(dungeonId),
				self:_floor()
			)
		)
		return nil
	end
	return template
end

-- The model `mobName` spawns as on `floor`: its OLD R6 model while
-- MobData has it on its legacy rig (`legacyRig`, 2026-12-19: the first of
-- its `templates` found, else the `fallback` zombie rig), else its own.
function MobSpawnService._findRig(
	_self: typeof(MobSpawnService),
	dungeonId: string?,
	floor: number,
	mobName: string
): Instance?
	local mobs = ReplicatedStorage.GameAssets.Mobs
	local legacy = MobData[mobName] and (MobData[mobName] :: any).legacyRig
	if legacy then
		for _, name in legacy.templates do
			local old = dungeonContent.FindFloorAsset(mobs, dungeonId, floor, name)
			if old then
				return old
			end
		end
		local fallback = dungeonContent.FindFloorAsset(mobs, dungeonId, floor, legacy.fallback)
		if fallback then
			return fallback
		end
	end
	return dungeonContent.FindFloorAsset(mobs, dungeonId, floor, mobName)
end

-- Makes a cloned template `mobName`'s own: its Name (MobBase reads its
-- MobData by it), its size (MobData `rigScale`) and colour (`rigTint`).
-- The tint takes the rig's textures off so the colour shows; it is a
-- stand-in until the real model lands (the Runic Puppeteer on the old
-- zombie rig, his puppets on a borrowed copy of it).
function MobSpawnService._dressClone(self: typeof(MobSpawnService), clone: Model, mobName: string)
	-- This floor's colour for its attacks (DungeonData `attackTints`).
	local content = dungeonContent.FloorContent(self:_activeDungeonId(), self:_lookFloor(mobName))
	local attackTint = content and content.attackTints and content.attackTints[mobName]
	if typeof(attackTint) == "Color3" then
		clone:SetAttribute(Attributes.AttackTint, attackTint)
	end
	-- Spawned on the zombie rig in place of its old model (MobData
	-- legacyRig): recoloured so it reads as itself.
	local data = MobData[mobName] :: any
	local legacyTint = data
		and data.legacyRig
		and clone.Name == data.legacyRig.fallback
		and clone.Name ~= data.legacyRig.templates[1]
		and data.legacyRig.fallbackTint
	clone.Name = mobName
	if not data then
		return
	end
	if type(data.rigScale) == "number" and data.rigScale ~= 1 then
		clone:ScaleTo(clone:GetScale() * data.rigScale)
	end
	local tint = data.rigTint or legacyTint
	if typeof(tint) == "Color3" then
		for _, part in clone:GetDescendants() do
			if part:IsA("SurfaceAppearance") then
				part:Destroy()
			elseif part:IsA("MeshPart") then
				part.TextureID = ""
				part.Color = tint
			elseif part:IsA("BasePart") and part.Transparency < 1 then
				part.Color = tint
			end
		end
	end
end

-- Spawns one `mobName` at `position` in `room` (a boss's summons: the
-- Runic Puppeteer's puppets), registered like any room mob. Returns it.
function MobSpawnService.SpawnNamedMobAt(
	self: typeof(MobSpawnService),
	room: any,
	mobName: string,
	position: Vector3
): Model?
	if not room or not room.model then
		return nil
	end
	local template = self:_mobTemplate(mobName)
	if not template then
		return nil
	end
	local attachment = Instance.new("Attachment")
	attachment.Name = "SpawnNamedPoint"
	attachment.WorldPosition = position
	attachment.Parent = workspace.Terrain
	local mob = self:_spawnMobAt(room, mobName, template, attachment)
	task.delay(2, function()
		attachment:Destroy()
	end)
	return mob
end

-- Queue tuning for the active dungeon's floor (DungeonData floors[n]
-- .mobQueue, merged over floor 1), with the module defaults filling any gap.
function MobSpawnService._queueTuning(self: typeof(MobSpawnService))
	local content = dungeonContent.FloorContent(self:_activeDungeonId(), self:_floor())
	local tuning: { [string]: any } = if content then content.mobQueue else {}
	return {
		perRoom = tuning.perRoom or QUEUE_PER_ROOM,
		perPlayer = tuning.perPlayer or QUEUE_PER_PLAYER,
		concurrentBase = tuning.concurrentBase or CONCURRENT_BASE,
		concurrentPerPlayer = tuning.concurrentPerPlayer or CONCURRENT_PER_PLAYER,
		concurrentMax = tuning.concurrentMax or CONCURRENT_MAX,
	}
end

-- Rebuilds the random-spawn plan from the FLOOR's mobPool (DungeonData
-- floors[n], merged over floor 1): the explicit list of MobNames that
-- spawn on it, each weighted by MobData[name].spawnWeight (0 / no data =
-- skipped + warned). Every name must ALSO have a rig somewhere in the
-- floor's folder chain (dungeonContent.FindFloorAsset) -- checked here so
-- a typo warns at generation, not on the first spawn. Called by
-- DungeonService on every generation.
function MobSpawnService.BuildMobPlanForDungeon(self: typeof(MobSpawnService), dungeonId: string, difficulty: string?)
	local plan = LootPlan.new("single")
	local added = 0
	local floor = self:_floor()
	local content = dungeonContent.FloorContent(dungeonId, floor)
	local pool: { string } = if content then content.mobPool else {}
	local folder = self:_mobFolder(dungeonId)
	-- The tier's spawn weight multipliers (DifficultyData mobSpawnWeights),
	-- for the difficulty this floor is generated at.
	local tierWeights = if difficulty then DifficultyData.Resolve(difficulty).mobSpawnWeights else nil
	for _, mobName in pool do
		local data = MobData[mobName]
		local weight = data and data.spawnWeight or 0
		if weight <= 0 then
			warn(
				("[MobSpawnService] %s.mobPool: '%s' has no MobData spawnWeight > 0 -- skipped"):format(
					dungeonId,
					tostring(mobName)
				)
			)
			continue
		end
		if not self:_findRig(dungeonId, floor, mobName) then
			warn(
				("[MobSpawnService] %s floor %d mobPool: no rig '%s' under %s or its fallbacks -- skipped"):format(
					dungeonId,
					floor,
					tostring(mobName),
					folder:GetFullName()
				)
			)
			continue
		end
		plan:AddLoot(mobName, weight * ((tierWeights and tierWeights[mobName]) or 1))
		added += 1
	end
	if added == 0 then
		warn(
			("[MobSpawnService] Mob pool for %s is EMPTY -- nothing will spawn from its combat queues"):format(
				dungeonId
			)
		)
	end
	self._mobPlan = plan
	self._mobPlanDungeonId = dungeonId
end

-- Full reset between dungeons of a run: every live mob is destroyed and
-- every per-room record dropped. REQUIRED before generating the next
-- dungeon -- room ids restart at 1 in every generation, so a stale
-- _roomQueues[1] from dungeon 1 would make dungeon 2's room 1 read as
-- "already activated" and never spawn. Queue threads still running notice
-- their room model is gone and drain themselves.
function MobSpawnService.ResetForNewDungeon(self: typeof(MobSpawnService))
	for _, waveThread in pairs(table.clone(self._activeMinibossWaves)) do
		if typeof(waveThread) == "thread" then
			pcall(task.cancel, waveThread)
		end
	end
	table.clear(self._activeMinibossWaves)
	table.clear(self._minibossWavesPaused)
	for _, queue in pairs(self._roomQueues) do
		queue.remaining = 0
	end
	table.clear(self._roomQueues)
	table.clear(self._mobsByRoom)

	for _, mob in workspace.IgnoreInstances.Mobs:GetChildren() do
		mob:Destroy()
	end
end

-- Collect every Attachment under the room's "SpawnPoints" folder. Each
-- attachment is a deterministic spawn location for one mob.
function MobSpawnService._getRoomSpawnPoints(_self: typeof(MobSpawnService), roomModel: Model): { Attachment }
	local folder = roomModel:FindFirstChild(SPAWN_POINTS_FOLDER_NAME)
	if not folder then
		return {}
	end
	local points = {}
	for _, child in folder:GetChildren() do
		if child:IsA("Attachment") then
			table.insert(points, child)
		end
	end
	return points
end

-- Every Floor part under a room model (cached per chunk at activation).
local function getRoomFloors(roomModel: Model): { BasePart }
	local floors = {}
	for _, descendant in roomModel:GetDescendants() do
		if descendant:IsA("BasePart") and descendant.Name == FLOOR_NAME then
			table.insert(floors, descendant)
		end
	end
	return floors
end

-- Is a world position standing over one of these floors (XZ footprint,
-- within the vertical slop)?
local function positionOverFloors(position: Vector3, floors: { BasePart }): boolean
	for _, floor in floors do
		local localPos = floor.CFrame:PointToObjectSpace(position)
		local halfSize = floor.Size * 0.5
		if
			math.abs(localPos.X) <= halfSize.X
			and math.abs(localPos.Z) <= halfSize.Z
			and localPos.Y >= -halfSize.Y - PRESENCE_MAX_DEPTH_BELOW_FLOOR
			and localPos.Y <= halfSize.Y + PRESENCE_MAX_HEIGHT_ABOVE_FLOOR
		then
			return true
		end
	end
	return false
end

-- The PREVIOUS combat chunks of `room`'s segment (lower chunkIndex, same
-- segmentId), each with its spawn points + floors cached, ordered by
-- chunkIndex. Empty for a first chunk, for rooms with no segment stamp
-- (hand-placed test rooms), or when no dungeon is active.
function MobSpawnService._getPreviousChunks(self: typeof(MobSpawnService), room): { any }
	local previous = {}
	if room.segmentId == nil or room.chunkIndex == nil then
		return previous
	end
	local dungeonService = Blitz.OptionalService("DungeonService")
	local dungeon = dungeonService and dungeonService:GetActiveDungeon()
	if not dungeon then
		return previous
	end
	for _, candidate in dungeon.rooms do
		if
			candidate ~= room
			and candidate.model
			and candidate.roomType == RoomTypes.Combat
			and candidate.segmentId == room.segmentId
			and (candidate.chunkIndex or 0) < room.chunkIndex
		then
			local spawnPoints = self:_getRoomSpawnPoints(candidate.model)
			if #spawnPoints > 0 then
				table.insert(previous, {
					room = candidate,
					spawnPoints = spawnPoints,
					floors = getRoomFloors(candidate.model),
				})
			end
		end
	end
	table.sort(previous, function(a, b)
		return (a.room.chunkIndex or 0) < (b.room.chunkIndex or 0)
	end)
	return previous
end

-- Previous chunks that at least one ALIVE player is physically standing in.
function MobSpawnService._getOccupiedChunks(_self: typeof(MobSpawnService), previousChunks: { any }): { any }
	local occupied = {}
	if #previousChunks == 0 then
		return occupied
	end
	local seen = {}
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local hrp = character and character:FindFirstChild("HumanoidRootPart")
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if not hrp or not humanoid or humanoid.Health <= 0 then
			continue
		end
		for _, chunk in previousChunks do
			if not seen[chunk] and chunk.room.model and chunk.room.model.Parent then
				if positionOverFloors(hrp.Position, chunk.floors) then
					seen[chunk] = true
					table.insert(occupied, chunk)
				end
			end
		end
	end
	-- Keep segment order (chunk 1 before chunk 2) for a stable round-robin.
	table.sort(occupied, function(a, b)
		return (a.room.chunkIndex or 0) < (b.room.chunkIndex or 0)
	end)
	return occupied
end

-- Spawns one REGULAR mob at `attachment`, tagged with the room's id and
-- registered under _mobsByRoom[room.id] so :GetMobsInRoom returns it in
-- O(1). A MobData row with `useMobSim` spawns through MobSimService (an
-- invisible proxy every client draws its own rig for); everything else is
-- the template cloned and handed to the Mob component (MobBase).
function MobSpawnService._spawnMobAt(
	self: typeof(MobSpawnService),
	room,
	mobName: string,
	template: Model,
	attachment: Attachment
): Model?
	local position = attachment.WorldPosition + Vector3.new(0, ROOM_SPAWN_HEIGHT_OFFSET, 0)

	-- Required at call time: MobSimService requires this module for its
	-- spawn / despawn signals.
	local MobSimService = require(ServerScriptService.Services.MobSimService) :: any
	local mob: Model?
	if MobSimService:UsesSim(mobName) then
		mob = MobSimService:Spawn(template, mobName, position, room.id)
	else
		local clone = template:Clone()
		self:_dressClone(clone, mobName)
		clone:SetAttribute(ROOM_ATTRIBUTE, room.id)
		placeRootAt(clone, CFrame.new(position))
		clone.Parent = workspace.IgnoreInstances.Mobs
		mob = clone
	end
	if not mob then
		return nil
	end

	task.delay(0.5, function()
		if attachment.Parent then
			local particle = attachment:FindFirstChild("SpawnParticle") :: ParticleEmitter?
			if particle then
				particle:Emit(35)
			end
		end
	end)

	self._mobsByRoom[room.id] = self._mobsByRoom[room.id] or {}
	table.insert(self._mobsByRoom[room.id], mob)
	return mob
end

-- Spawns `count` mobs from the dungeon's own pool AT `position` (the Wheel
-- of Fortune's Ambush), registered to `room` like any room mob so
-- :GetMobsInRoom and OnMobDespawn track them. `corrupted` forces the
-- corruption roll for each. Returns the mobs that spawned.
function MobSpawnService.SpawnMobsAt(
	self: typeof(MobSpawnService),
	room,
	position: Vector3,
	count: number,
	corrupted: boolean?
): { Model }
	if not room or not room.model or not self._mobPlan then
		warn("[MobSpawnService] SpawnMobsAt: no room or mob plan")
		return {}
	end
	-- The spawn points live on Terrain: any world position, no room part
	-- needed (a placed room model may carry no PrimaryPart).
	local anchor = workspace.Terrain
	local spawned = {}
	for index = 1, math.max(math.floor(count), 0) do
		-- A ring around the point, so the pack does not stack in one spot.
		local angle = (index / math.max(count, 1)) * math.pi * 2
		local attachment = Instance.new("Attachment")
		attachment.Name = "SpawnAtPoint"
		attachment.WorldPosition = position + Vector3.new(math.cos(angle) * 3, 0, math.sin(angle) * 3)
		attachment.Parent = anchor
		local mobName = self._mobPlan:GetRandomLoot(1)
		local template = mobName and self:_mobTemplate(mobName)
		if template then
			self._forceCorruption = corrupted == true
			local mob = self:_spawnMobAt(room, mobName, template, attachment)
			if mob and corrupted and self._forceCorruption then
				-- A cloned (non-sim) mob never rolled: stamp it directly.
				mob:SetAttribute(Attributes.Corrupted, true)
			end
			self._forceCorruption = false
			if mob then
				table.insert(spawned, mob)
			end
		end
		task.delay(2, function()
			attachment:Destroy()
		end)
	end
	return spawned
end

-- Spawns one queued mob at a random SpawnPoints attachment (pure
-- random reuse — attachments host any number of spawns over the room's
-- lifetime).
function MobSpawnService._spawnQueuedMob(self: typeof(MobSpawnService), room, spawnPoints: { Attachment })
	local attachment = spawnPoints[math.random(#spawnPoints)]

	local mobName = self._mobPlan:GetRandomLoot(1)
	local template = mobName and self:_mobTemplate(mobName)
	if not template then
		return
	end
	self:_spawnMobAt(room, mobName, template, attachment)
end

-- Activates a combat room's mob QUEUE. Snapshots the player count
-- (frozen — see the constants block), then runs a per-room thread that
-- keeps the room topped up to its concurrent cap from the queue until
-- the queue is dry:
--   queue 10, cap 5 → 5 spawn in → kill 3 → thread tops back up to 5
--   (3 more spawn, queue 2) → ... → queue 0 and all dead = room done.
-- Idempotent: re-activating an already-activated room is a no-op, so a
-- double gate-crossing can't double a room's budget. The thread outlives
-- players leaving the room by design — an abandoned queue keeps spawning
-- and its mobs hunt the party (skipping ahead is punished; the
-- segment gate stays locked either way).
function MobSpawnService.SpawnMobsInRoom(self: typeof(MobSpawnService), room)
	if not room or not room.model then
		warn("[MobSpawnService] SpawnMobsInRoom called with nil room or no model")
		return
	end

	if self._roomQueues[room.id] then
		return -- already activated
	end

	local spawnPoints = self:_getRoomSpawnPoints(room.model)
	if #spawnPoints == 0 then
		warn(
			("[MobSpawnService] Room %s has no Attachments under '%s' folder"):format(
				room.model.Name,
				SPAWN_POINTS_FOLDER_NAME
			)
		)
		return
	end

	local playerCount = math.max(#Players:GetPlayers(), 1)
	-- Depth-scaled queue, LOCKED per combat segment: every chunk of the same
	-- logical combat room resolves the same ordinal here, so they all field
	-- an identical queue. Fallback 1 for rooms that predate the stamp
	-- (hand-spawned test rooms).
	local combatSegmentIndex = room.combatSegmentIndex or 1
	local tuning = self:_queueTuning()
	-- The authored per-room ladder (DungeonData mobQueue.perRoom), the last
	-- rung repeating past its end; the party term is for every player
	-- PAST the first, so solo fields exactly the authored number.
	local ladder = tuning.perRoom
	local queue = {
		remaining = chunkShare(
			ladder[math.min(combatSegmentIndex, #ladder)] + ((playerCount - 1) * tuning.perPlayer),
			room.chunkIndex,
			room.chunkCount
		),
		concurrentCap = math.min(
			tuning.concurrentBase + (playerCount * tuning.concurrentPerPlayer),
			tuning.concurrentMax
		),
	}
	self._roomQueues[room.id] = queue
	self._mobsByRoom[room.id] = self._mobsByRoom[room.id] or {}

	-- Anti-kite placement state (see the FLOOR_NAME constants block).
	-- previousChunks is fixed for the room's lifetime; which of them are
	-- OCCUPIED is re-read per spawn.
	local previousChunks = self:_getPreviousChunks(room)
	local firstWaveDone = false
	local roundRobinIndex = 1

	task.spawn(function()
		task.wait(QUEUE_START_DELAY)

		while queue.remaining > 0 do
			-- Room model destroyed (dungeon regenerated / encounter reset)
			-- → drain the queue so the thread dies and clear-checks that
			-- somehow still reference this room see it exhausted.
			if not room.model or not room.model.Parent then
				queue.remaining = 0
				break
			end

			local alive = #(self._mobsByRoom[room.id] or {})

			-- Global hard cap: never push the server past MAX_ACTIVE_MOBS
			-- live + still-initializing. Counts the Mobs folder directly so
			-- it stays accurate during the window before IncrementMobCount.
			if alive < queue.concurrentCap and #workspace.IgnoreInstances.Mobs:GetChildren() < MAX_ACTIVE_MOBS then
				queue.remaining -= 1

				-- FIRST WAVE: the initial fill up to the concurrent cap lands
				-- entirely in THIS chunk. After that, top-ups go round-robin:
				-- this chunk first, then each previous chunk players are
				-- kiting in. The mob is still THIS room's (queue, cap,
				-- roster) wherever it lands.
				local placementPoints = spawnPoints
				if firstWaveDone then
					local candidates = { spawnPoints }
					for _, chunk in self:_getOccupiedChunks(previousChunks) do
						table.insert(candidates, chunk.spawnPoints)
					end
					if roundRobinIndex > #candidates then
						roundRobinIndex = 1
					end
					placementPoints = candidates[roundRobinIndex]
					roundRobinIndex += 1
				end

				self:_spawnQueuedMob(room, placementPoints)

				-- The wave is 'down' the moment the chunk first reaches its cap
				-- (or the queue runs dry before it can).
				if not firstWaveDone and (alive + 1 >= queue.concurrentCap or queue.remaining <= 0) then
					firstWaveDone = true
				end

				GameClock.Wait(SPAWN_DELAY)
			else
				task.wait(QUEUE_POLL_SECONDS)
			end
		end
	end)
end

-- CHALLENGE queue (CoffinEventService): `waves` mobs per SpawnPoint in
-- `room`, poured in under `concurrentCap` from the dungeon's own pool,
-- every spawn at a random attachment. Registers in _roomQueues /
-- _mobsByRoom exactly like a combat queue, so IsRoomQueueExhausted,
-- GetMobsInRoom and DespawnMobsInRoom all work on it. Unlike
-- SpawnMobsInRoom it is NOT latched — an event room never runs the
-- combat queue, and a re-run just replaces the queue — and it does no
-- anti-kite placement: the room is sealed, everyone is inside. Returns
-- the total it will spawn, or nil when the room has no SpawnPoints.
-- `totalOverride` (the Endless Tower's waves, TowerService) fields exactly
-- that many, whatever the room's SpawnPoints count.
function MobSpawnService.StartChallengeQueue(
	self: typeof(MobSpawnService),
	room,
	waves: number,
	concurrentCap: number,
	totalOverride: number?
): number?
	if not room or not room.model then
		warn("[MobSpawnService] StartChallengeQueue called with nil room or no model")
		return nil
	end

	local spawnPoints = self:_getRoomSpawnPoints(room.model)
	if #spawnPoints == 0 then
		warn(
			("[MobSpawnService] Room %s has no Attachments under '%s' folder"):format(
				room.model.Name,
				SPAWN_POINTS_FOLDER_NAME
			)
		)
		return nil
	end

	local total = if totalOverride
		then math.max(math.floor(totalOverride), 0)
		else math.max(math.floor(waves), 0) * #spawnPoints
	local queue = {
		remaining = total,
		concurrentCap = math.max(math.floor(concurrentCap), 1),
	}
	self._roomQueues[room.id] = queue
	self._mobsByRoom[room.id] = self._mobsByRoom[room.id] or {}

	task.spawn(function()
		while queue.remaining > 0 do
			if not room.model or not room.model.Parent then
				queue.remaining = 0
				break
			end

			local alive = #(self._mobsByRoom[room.id] or {})
			if alive < queue.concurrentCap and #workspace.IgnoreInstances.Mobs:GetChildren() < MAX_ACTIVE_MOBS then
				queue.remaining -= 1
				self:_spawnQueuedMob(room, spawnPoints)
				GameClock.Wait(SPAWN_DELAY)
			else
				task.wait(QUEUE_POLL_SECONDS)
			end
		end
	end)

	return total
end

-- True when the room's queue has spawned everything it ever will. A room
-- is fully CLEARED when this is true AND :GetMobsInRoom is empty —
-- DungeonService:_areSegmentMobsCleared checks both, so the exit gate
-- can never open while a queue still holds unspawned mobs.
function MobSpawnService.IsRoomQueueExhausted(self: typeof(MobSpawnService), room): boolean
	if not room then
		return false
	end
	local queue = self._roomQueues[room.id]
	return queue ~= nil and queue.remaining <= 0
end

-- Remaining unspawned mobs in the room's queue (0 if exhausted or
-- never activated). Exposed for future UI ("X mobs remaining").
function MobSpawnService.GetRoomQueueRemaining(self: typeof(MobSpawnService), room): number
	if not room then
		return 0
	end
	local queue = self._roomQueues[room.id]
	return queue and queue.remaining or 0
end

-- Returns the list of mobs currently alive in the given room. Updates
-- automatically as mobs die (cleaned up on OnMobDespawn).
function MobSpawnService.GetMobsInRoom(self: typeof(MobSpawnService), room): { Model }
	if not room then
		return {}
	end
	return self._mobsByRoom[room.id] or {}
end

-- Returns true if SpawnMobsInRoom has activated this room's queue at
-- least once (regardless of how many mobs are currently alive). Used
-- by segment clear-checks to tell "never spawned" apart from "all dead".
function MobSpawnService.WasRoomSpawned(self: typeof(MobSpawnService), room): boolean
	if not room then
		return false
	end
	return self._roomQueues[room.id] ~= nil
end

--[ Miniboss fight ]--

-- Finds the MinibossSpawnPoint attachment in the room's SpawnPoints folder.
function MobSpawnService._getMinibossSpawnPoint(_self: typeof(MobSpawnService), roomModel: Model): Attachment?
	local folder = roomModel:FindFirstChild(SPAWN_POINTS_FOLDER_NAME)
	if not folder then
		return nil
	end
	local attachment = folder:FindFirstChild(MINIBOSS_SPAWN_POINT_NAME)
	if attachment and attachment:IsA("Attachment") then
		return attachment
	end
	return nil
end

-- Returns every Attachment under SpawnPoints EXCEPT MinibossSpawnPoint. Used
-- for the regular wave spawning during a miniboss fight.
function MobSpawnService._getRoomRegularSpawnPoints(_self: typeof(MobSpawnService), roomModel: Model): { Attachment }
	local folder = roomModel:FindFirstChild(SPAWN_POINTS_FOLDER_NAME)
	if not folder then
		return {}
	end
	local points = {}
	for _, child in folder:GetChildren() do
		if child:IsA("Attachment") and child.Name ~= MINIBOSS_SPAWN_POINT_NAME then
			table.insert(points, child)
		end
	end
	return points
end

-- Spawns the named mob at the room's MinibossSpawnPoint, tags it with
-- IsMiniboss for downstream detection, and registers it in _mobsByRoom.
-- Returns the miniboss model, or nil if the room is missing the attachment.
function MobSpawnService.SpawnMinibossInRoom(
	self: typeof(MobSpawnService),
	room,
	minibossName: string,
	isBoss: boolean?
): Model?
	if not room or not room.model then
		warn("[MobSpawnService] SpawnMinibossInRoom: nil room or no model")
		return nil
	end

	local attachment = self:_getMinibossSpawnPoint(room.model)

	if not attachment then
		warn(
			("[MobSpawnService] Room %s has no '%s' Attachment under '%s'"):format(
				room.model.Name,
				MINIBOSS_SPAWN_POINT_NAME,
				SPAWN_POINTS_FOLDER_NAME
			)
		)
		return nil
	end

	local template = self:_mobTemplate(minibossName)
	if not template then
		return nil
	end

	local miniboss = template:Clone()
	self:_dressClone(miniboss, minibossName)
	miniboss:SetAttribute(ROOM_ATTRIBUTE, room.id)
	-- Stamp the encounter role BEFORE parenting so the Mob Component's
	-- Construct (fires on parent + tag) dispatches the right mob class. Boss
	-- and Miniboss are kept mutually exclusive — the Component checks IsBoss
	-- first, but exclusivity keeps downstream IsMiniboss readers unambiguous.
	if isBoss then
		miniboss:SetAttribute(Attributes.IsBoss, true)
	else
		miniboss:SetAttribute(Attributes.IsMiniBoss, true)
	end
	-- Corruption rolls for encounter mobs too; MobBase scales the health,
	-- MobService the damage, every client draws the aura.
	if self:RollCorruption() then
		miniboss:SetAttribute(Attributes.Corrupted, true)
	end

	placeRootAt(miniboss, CFrame.new(attachment.WorldPosition + Vector3.new(0, ROOM_SPAWN_HEIGHT_OFFSET, 0)))

	self._mobsByRoom[room.id] = self._mobsByRoom[room.id] or {}
	table.insert(self._mobsByRoom[room.id], miniboss)

	miniboss.Parent = workspace.IgnoreInstances.Mobs

	return miniboss
end

-- Live wave adds in the room: the room's own list minus its boss /
-- miniboss. DecrementMobCount prunes the list on death, so this is what
-- the per-party alive cap (MINIBOSS_WAVE_ALIVE_PER_PLAYER) compares against — never the whole
-- Mobs folder, where another room's mobs would starve this room's waves.
function MobSpawnService._countRoomWaveMobs(self: typeof(MobSpawnService), room): number
	local roomList = self._mobsByRoom[room.id]
	if not roomList then
		return 0
	end
	local count = 0
	for _, mob in roomList do
		if mob:GetAttribute(Attributes.IsBoss) ~= true and mob:GetAttribute(Attributes.IsMiniBoss) ~= true then
			count += 1
		end
	end
	return count
end

-- Active players clamped to 1..MINIBOSS_WAVE_MAX_PLAYERS (LifeService's
-- count: the downed and the dead do not swell the waves).
function MobSpawnService._wavePartySize(_self: typeof(MobSpawnService)): number
	local lifeService = Blitz.OptionalService("LifeService")
	local active = if lifeService then lifeService:GetActivePlayerCount() else #Players:GetPlayers()
	return math.clamp(active, 1, MINIBOSS_WAVE_MAX_PLAYERS)
end

-- `count` enemies from the dungeon's own pool at the room's regular
-- SpawnPoints attachments (never the MinibossSpawnPoint), one after
-- another like a combat room's queue, each registered to `room`. For the
-- groups a boss fight sends in on its clock (MobService.StartBossAdds,
-- 2026-12-26). Held while the room's spawns are paused (a boss cutscene).
-- `stillWanted` is asked before EACH spawn (after any wait): false ends
-- the group there, so none arrives once the boss is dead. Yields.
-- Returns the mobs that spawned.
function MobSpawnService.SpawnAddsAtSpawnPoints(
	self: typeof(MobSpawnService),
	room,
	count: number,
	stillWanted: (() -> boolean)?
): { Model }
	if not room or not room.model or not self._mobPlan then
		return {}
	end
	local points = self:_getRoomRegularSpawnPoints(room.model)
	if #points == 0 then
		warn(("[MobSpawnService] Room %s has no regular SpawnPoints for its adds"):format(room.model.Name))
		return {}
	end
	-- A different point each, while there are enough.
	for index = #points, 2, -1 do
		local other = math.random(index)
		points[index], points[other] = points[other], points[index]
	end
	local spawned: { Model } = {}
	for index = 1, math.max(math.floor(count), 0) do
		while self._minibossWavesPaused[room.id] and room.model and room.model.Parent do
			task.wait(MINIBOSS_WAVE_POLL_SECONDS)
		end
		if not room.model or not room.model.Parent then
			break
		end
		if stillWanted and not stillWanted() then
			break
		end
		if #workspace.IgnoreInstances.Mobs:GetChildren() >= MAX_ACTIVE_MOBS then
			break
		end
		local mobName = self._mobPlan:GetRandomLoot(1)
		local template = mobName and self:_mobTemplate(mobName)
		if template then
			local mob = self:_spawnMobAt(room, mobName, template, points[(index - 1) % #points + 1])
			if mob then
				table.insert(spawned, mob)
			end
		end
		GameClock.Wait(SPAWN_DELAY)
	end
	return spawned
end

-- The encounter rooms whose fight has small mobs trickling in beside it
-- (StartMinibossWaves). Empty since 2026-12-04: none.
local ENCOUNTER_ADDS_ROOM_TYPES: { [string]: boolean } = {}

-- Begins a periodic wave spawner for the miniboss room. Every
-- MINIBOSS_WAVE_INTERVAL seconds, spawns one mob at each regular
-- SpawnPoint attachment (skipping MinibossSpawnPoint). Stops when
-- StopMinibossWaves is called or the room model is destroyed.
function MobSpawnService.StartMinibossWaves(self: typeof(MobSpawnService), room)
	if not room or not room.model then
		return
	end

	-- Cancel any existing waves for this room first (defensive).
	self:StopMinibossWaves(room)

	-- NO SMALL MOBS IN ANY ENCOUNTER (2026-12-04, the user's call): a
	-- miniboss fight and a boss fight are the encounter alone, on every
	-- tier. ENCOUNTER_ADDS_ROOM_TYPES lists the fights that get them (none);
	-- put RoomTypes.Miniboss back in it to bring the waves back there.
	-- (Both fights had them on every tier until 2026-12-02; then both only
	-- on Nightmare; on 2026-12-03 the miniboss fight alone, on every tier.)
	if not ENCOUNTER_ADDS_ROOM_TYPES[room.roomType] then
		return
	end

	-- The wave loop appends to the room list; make sure it exists even when
	-- the miniboss itself was placed some other way.
	self._mobsByRoom[room.id] = self._mobsByRoom[room.id] or {}

	self._activeMinibossWaves[room.id] = task.spawn(function()
		-- One warn per cap episode, not one per poll.
		local warnedCap = false
		while true do
			if not room.model or not room.model.Parent then
				break
			end

			-- Frozen during a boss phase-change cutscene — don't start a wave.
			if self._minibossWavesPaused[room.id] then
				task.wait(MINIBOSS_WAVE_POLL_SECONDS)
				continue
			end

			if self:_countRoomWaveMobs(room) >= (self:_wavePartySize() * MINIBOSS_WAVE_ALIVE_PER_PLAYER) then
				if not warnedCap then
					warnedCap = true
					warn(
						("[MobSpawnService] Hit %d-mob cap for miniboss waves; holding waves for room %s"):format(
							(self:_wavePartySize() * MINIBOSS_WAVE_ALIVE_PER_PLAYER),
							room.model.Name
						)
					)
				end
				task.wait(MINIBOSS_WAVE_POLL_SECONDS)
				continue
			end
			warnedCap = false

			local points = self:_getRoomRegularSpawnPoints(room.model)
			if #points == 0 then
				GameClock.Wait(MINIBOSS_WAVE_INTERVAL)
				continue
			end

			for _ = 1, self:_wavePartySize() * MINIBOSS_WAVE_MOBS_PER_PLAYER do
				local attachment = points[math.random(#points)]
				if #workspace.IgnoreInstances.Mobs:GetChildren() >= MAX_ACTIVE_MOBS then
					break
				end
				-- Phase change started mid-wave → exit the spawn loop early so
				-- no more mobs appear during the cutscene.
				if self._minibossWavesPaused[room.id] then
					break
				end

				local mobName = self._mobPlan:GetRandomLoot(1)
				local waveTemplate = mobName and self:_mobTemplate(mobName)
				if not waveTemplate then
					continue
				end
				self:_spawnMobAt(room, mobName, waveTemplate, attachment)
				GameClock.Wait(SPAWN_DELAY)
			end

			GameClock.Wait(MINIBOSS_WAVE_INTERVAL)
		end
	end)
end

function MobSpawnService.StopMinibossWaves(self: typeof(MobSpawnService), room)
	if not room then
		return
	end
	local thread = self._activeMinibossWaves[room.id]
	if thread then
		task.cancel(thread)
		self._activeMinibossWaves[room.id] = nil
	end
	self._minibossWavesPaused[room.id] = nil
end

-- Freezes / unfreezes the room's wave spawner WITHOUT tearing down its thread.
-- Used to halt add spawns during a boss phase-change cutscene: the spawner
-- exits any in-progress wave early and skips new waves while paused, then
-- resumes cleanly afterward.
function MobSpawnService.PauseMinibossWaves(self: typeof(MobSpawnService), room)
	if room then
		self._minibossWavesPaused[room.id] = true
	end
end

function MobSpawnService.ResumeMinibossWaves(self: typeof(MobSpawnService), room)
	if room then
		self._minibossWavesPaused[room.id] = nil
	end
end

-- Kills every tracked mob in the room (sets Humanoid.Health = 0 so the
-- normal death pipeline fires — drops, despawn registry, etc.). Used to
-- clean up wave minions when the miniboss is defeated, and to clear adds on a
-- boss phase change. Pass `exceptModel` to spare one mob (the boss itself
-- during a phase cutscene).
function MobSpawnService.DespawnMobsInRoom(self: typeof(MobSpawnService), room, exceptModel: Model?)
	if not room then
		return
	end

	-- Drain the room's queue so its spawner thread exits — an encounter
	-- reset that clears a room must not leave a spawner trickling new
	-- mobs into the emptied room.
	local queue = self._roomQueues[room.id]
	if queue then
		queue.remaining = 0
	end

	local list = self._mobsByRoom[room.id]
	if not list then
		return
	end
	-- Snapshot since the despawn signal mutates the underlying table.
	local snapshot = table.clone(list)
	for _, mob in snapshot do
		if mob == exceptModel then
			continue
		end
		local humanoid = mob:FindFirstChildOfClass("Humanoid")
		if humanoid and humanoid.Health > 0 then
			humanoid.Health = 0
		end
	end
end

function MobSpawnService.Init(_self: typeof(MobSpawnService))
	-- The spawn plan is built PER DUNGEON from that dungeon's mob folder
	-- (BuildMobPlanForDungeon, called by DungeonService on generation).
	-- Nothing static here.
end

return MobSpawnService
