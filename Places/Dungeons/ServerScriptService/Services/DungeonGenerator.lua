--!strict
--[[
     Author(s):
     Module: DungeonGenerator.lua
     Description: Generates dungeon layouts. Snaps prefab chunks together via
                  EntryAnchor/ExitAnchor and produces a list of room models. Pure
                  placement only: no player state, no run state. RunFlowService
                  calls Generate, then wires the floor into the run (the exit
                  portal, the active-dungeon flip, the landing).

     Prefab contract — each room Model in ServerStorage.GameAssets.DungeonRooms.<pool>
     should have:
        - PrimaryPart set
        - Floor (BasePart, one or more) — used as the room's collision footprint
        - EntryAnchor (BasePart) — face the room is entered from
        - ExitAnchor (BasePart, optional for terminal rooms like Boss) — face the next
          room is glued to
        - BranchAnchor (BasePart, optional, may appear multiple times) — faces a
          Treasure branch can sprout from
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Exports & Types & Defaults ]--

local DungeonService = require(ServerScriptService.Services.DungeonService)
local GateService = require(ServerScriptService.Services.GateService)
local CollisionGroupService = require(ServerScriptService.Submodules.Core.Source.Services.CollisionGroupService)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local dungeonContent = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.dungeonContent)
local Planner = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.Planner)
local TutorialData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TutorialData)
local RoomTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RoomTypes)
local EventWeights = require(ReplicatedStorage.Submodules.Core.Shared.Data.EventWeights)
local Log = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Log)

type Room = DungeonService.Room
type Dungeon = DungeonService.Dungeon

-- What Generate needs to place one floor.
export type GenerateDescriptor = {
	dungeonId: string,
	difficulty: string,
	seed: number?,
	originCFrame: CFrame?,
}

local DungeonGenerator = {
	Name = "DungeonGenerator",
	Dependencies = { DungeonService, GateService, CollisionGroupService } :: { any },
}

--[ Constants ]--

local PREFAB_FOLDER_NAME = "DungeonRooms"
local RUNTIME_FOLDER_NAME = "DungeonRooms"

local ENTRY_ANCHOR_NAME = "EntryAnchor"
local EXIT_ANCHOR_NAME = "ExitAnchor"
local BRANCH_ANCHOR_NAME = "BranchAnchor"
local EXIT_GATE_NAME = "ExitGate"
local BRANCH_WALL_NAME = "BranchWall"

local TRAPS_FOLDER_NAME = "Traps"
local TRAP_SPAWN_CHANCE = 0.75
-- Components/Trap's tag (not in TagList: the component declares it inline).
local TRAP_TAG = "Trap"
-- Same coin flip for the chunk's authored buildings (pillars): each one
-- spawns with this chance, before the survivors move to Map.Buildings
-- (_relocateChunkBuildings).
local BUILDING_SPAWN_CHANCE = TRAP_SPAWN_CHANCE

-- Runtime-folder children that are INFRASTRUCTURE, not dungeon content:
-- kept across teardown (Walls has its children cleared; the rest are left
-- entirely alone).
local RUNTIME_FOLDER_KEEP = { Walls = "clearChildren", Highlight = "keep" }
-- A chunk prefab may carry a "Buildings" folder of breakable building
-- Models. They are moved out to the map's Buildings folder at generation
-- (_relocateChunkBuildings) so they behave exactly like the static ones.
local BUILDINGS_FOLDER_NAME = "Buildings"

local FLOOR_NAME = "Floor"
local MAX_BACKTRACKS = 200 -- safety cap to prevent infinite loops on broken pools
-- A slot carrying a Planner-forced prefab (the guaranteed MerchantShop)
-- never seats a substitute while it has this many backtracks left: a
-- forced prefab that collides sends the loop back a room so the previous
-- room re-seats and the shop gets a fresh geometric context. Past the
-- budget the slot gives the guarantee up (warned) and rolls the pool,
-- so a shop that fits nowhere cannot burn the whole MAX_BACKTRACKS.
local FORCED_PREFAB_BACKTRACK_BUDGET = 24
-- The placement loop yields one frame (task.wait()) once it has spent this
-- much of the current frame, where a placement is one prefab cloned and
-- snapped into the world to be tested -- a clone, a PivotTo, a floor scan
-- and a GetPartsInPart per candidate, whether or not it stays. A
-- backtracking floor burns hundreds of those; run without a break they
-- stall every other player's server tick for the whole swap. A TIME
-- budget rather than a placement count: placements measured 10-15ms each
-- (a 40-backtrack floor ran 100-150ms frames at the old every-8 cadence),
-- and the budget holds the frame at ~30ms however expensive a prefab is,
-- while a cheap floor still yields rarely. Callers already tolerate
-- GenerateDungeon yielding (its bounded character wait always could):
-- both run it from their own thread and read nothing back until it
-- returns.
local GENERATION_FRAME_BUDGET_SECONDS = 0.03

-- The prefabPools name for Event rooms (DungeonData). Only this pool is
-- weight-picked; every other pool stays uniform.
local EVENT_POOL_NAME = "Event"
-- The Planner forces one Event slot per floor to this prefab; placement
-- keeps it to AT MOST one (see the merchant rule in the placement loop).
local ROOM_ATTRIBUTE = "RoomId" -- set on each room model so encounter systems can map back to room data
local WALLS_PARENT_FOLDER = workspace.IgnoreInstances.Map.DungeonRooms.Walls

--[ Properties ]--

-- Set for the duration of Generate so prefab lookups resolve the dungeon
-- being built (before the active dungeon flips over to it).
DungeonGenerator._generatingDungeonId = nil :: string?
-- Buildings moved out of this floor's chunks (see _relocateChunkBuildings);
-- Map.Buildings sits outside the runtime folder, so DestroyFloor destroys
-- these explicitly or they pile up across floors.
DungeonGenerator._floorBuildings = {} :: { Model }
-- Debug Event rooms placed by /event this floor (SpawnDebugEventRoom).
DungeonGenerator._debugRoomCount = 0

--[ Private Functions ]--

-- The dungeon being GENERATED (or the active one).
function DungeonGenerator._contentDungeonId(self: typeof(DungeonGenerator)): string?
	local active = DungeonService:GetActiveDungeon()
	return self._generatingDungeonId or (active and active.id)
end

-- ServerStorage.GameAssets.DungeonRooms.<assetFolder>.Dungeon<floor> -- each
-- dungeon has its own prefab folder (Combat / Shrine / Miniboss / Boss /
-- Treasure / Event pools + Start), named by its DungeonData assetFolder,
-- with one subfolder per floor (the floor's recoloured set). This is the
-- folder the floor reads FIRST; the per-pool lookup (_getPrefabPool) walks
-- dungeonContent's fallback chain -- the biome's Dungeon1, the biome,
-- RunegroveForest's, the flat folder -- so an unauthored dungeon or floor
-- still generates, with a warn, rather than asserting.
function DungeonGenerator._getPrefabRoot(self: typeof(DungeonGenerator)): Folder?
	local gameAssets = ServerStorage:FindFirstChild("GameAssets")
	local root = gameAssets and gameAssets:FindFirstChild(PREFAB_FOLDER_NAME)
	if not root then
		return nil
	end
	return dungeonContent.PrimaryFolder(root, self:_contentDungeonId(), DungeonService:GetFloor()) :: Folder
end

-- The pool folder (or the Start prefab) `name` for the floor being built,
-- from the first folder in the chain that has it.
function DungeonGenerator._getPrefabPool(self: typeof(DungeonGenerator), name: string): Instance?
	local gameAssets = ServerStorage:FindFirstChild("GameAssets")
	local root = gameAssets and gameAssets:FindFirstChild(PREFAB_FOLDER_NAME)
	if not root then
		return nil
	end
	return dungeonContent.FindFloorAsset(root, self:_contentDungeonId(), DungeonService:GetFloor(), name)
end

function DungeonGenerator._pickPrefab(self: typeof(DungeonGenerator), poolName: string, rng: Random): Model
	assert(self:_getPrefabRoot(), "[DungeonGenerator] Missing ServerStorage.GameAssets." .. PREFAB_FOLDER_NAME)
	local folder = self:_getPrefabPool(poolName)
	assert(folder, "[DungeonGenerator] Missing prefab pool folder: " .. poolName)
	local prefabs = folder:GetChildren()
	assert(#prefabs > 0, "[DungeonGenerator] Empty prefab pool: " .. poolName)
	return prefabs[rng:NextInteger(1, #prefabs)] :: Model
end

-- Picks a prefab from the pool, skipping any in `excluded`. Returns nil if
-- every variant has been tried.
-- Exact-name lookup in a pool folder, for Planner-forced prefabs.
function DungeonGenerator._findPrefabByName(
	self: typeof(DungeonGenerator),
	poolName: string,
	prefabName: string
): Model?
	local folder = self:_getPrefabPool(poolName)
	local model = folder and folder:FindFirstChild(prefabName)
	return if model and model:IsA("Model") then model else nil
end

-- Picks one prefab from `poolName`, skipping anything already tried for
-- this slot. Uniform for every pool EXCEPT Event, which is weighted by
-- Shared/Data/EventWeights so some events show up more than others.
--
-- The weighting re-normalises over what is actually available, so a
-- retry after a collision (the tried set grows) still spreads the
-- remaining prefabs by their authored ratios rather than falling back
-- to uniform. Weights are drawn from the SAME seeded rng as every other
-- layout roll, so a seed still reproduces its floor exactly.
function DungeonGenerator._pickPrefabExcluding(
	self: typeof(DungeonGenerator),
	poolName: string,
	excluded: { [Model]: true },
	rng: Random,
	excludedNames: { string }?
): Model?
	local folder = self:_getPrefabPool(poolName)
	if not folder then
		return nil
	end
	-- `excludedNames` (the Planner's per-node rule, e.g. no second shop on
	-- the first floor) drops those prefabs from the pool outright, so the
	-- remaining weights renormalise over what is left.
	local available: { Model } = {}
	for _, prefab in folder:GetChildren() do
		local prefabModel = prefab :: Model
		if not excluded[prefabModel] and not (excludedNames and table.find(excludedNames, prefabModel.Name)) then
			table.insert(available, prefabModel)
		end
	end
	if #available == 0 then
		return nil
	end

	if poolName ~= EVENT_POOL_NAME then
		return available[rng:NextInteger(1, #available)]
	end

	local totalWeight = 0
	for _, prefab in available do
		totalWeight += EventWeights[prefab.Name] or EventWeights.DEFAULT_WEIGHT
	end
	if totalWeight <= 0 then
		return available[rng:NextInteger(1, #available)]
	end

	local roll = rng:NextNumber() * totalWeight
	for _, prefab in available do
		roll -= EventWeights[prefab.Name] or EventWeights.DEFAULT_WEIGHT
		if roll <= 0 then
			return prefab
		end
	end
	-- Float drift only; the loop above all but always returns.
	return available[#available]
end

function DungeonGenerator._getRoomFloors(_self: typeof(DungeonGenerator), model: Model): { BasePart }
	local floors = {}
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("BasePart") and descendant.Name == FLOOR_NAME then
			table.insert(floors, descendant)
		end
	end
	return floors
end

-- A floor's world-space bounding box (min, max), its footprint shrunk by
-- FLOOR_OVERLAP_SLACK on every side so rooms that only TOUCH at a doorway
-- edge do not count.
local FLOOR_OVERLAP_SLACK = 1.5
-- Floors closer than this vertically are on the same level.
local FLOOR_LEVEL_STUDS = 8

local function floorBox(floor: BasePart): (Vector3, Vector3)
	local cframe = floor.CFrame
	local half = floor.Size / 2
	local extent = Vector3.new(
		math.abs(cframe.XVector.X) * half.X + math.abs(cframe.YVector.X) * half.Y + math.abs(cframe.ZVector.X) * half.Z,
		math.abs(cframe.XVector.Y) * half.X + math.abs(cframe.YVector.Y) * half.Y + math.abs(cframe.ZVector.Y) * half.Z,
		math.abs(cframe.XVector.Z) * half.X + math.abs(cframe.YVector.Z) * half.Y + math.abs(cframe.ZVector.Z) * half.Z
	)
	local shrink = Vector3.new(FLOOR_OVERLAP_SLACK, 0, FLOOR_OVERLAP_SLACK)
	return cframe.Position - extent + shrink, cframe.Position + extent - shrink
end

local function boxesOverlap(aMin: Vector3, aMax: Vector3, bMin: Vector3, bMax: Vector3): boolean
	if aMin.X >= bMax.X or bMin.X >= aMax.X or aMin.Z >= bMax.Z or bMin.Z >= aMax.Z then
		return false
	end
	local aMid = (aMin.Y + aMax.Y) / 2
	local bMid = (bMin.Y + bMax.Y) / 2
	return math.abs(aMid - bMid) < FLOOR_LEVEL_STUDS
end

-- Any of `candidateFloors` overlapping any of `placedFloors`. By GEOMETRY
-- first (2026-11-10: the physics query alone let combat rooms through onto
-- the start room -- it never sees a floor with CanQuery off, or one the
-- spatial index has not caught up with), then by the physics query, which
-- catches non-box floor shapes.
function DungeonGenerator._floorsOverlapAny(
	_self: typeof(DungeonGenerator),
	candidateFloors: { BasePart },
	placedFloors: { BasePart }
): boolean
	if #placedFloors == 0 then
		return false
	end
	for _, candidate in candidateFloors do
		local aMin, aMax = floorBox(candidate)
		for _, placed in placedFloors do
			local bMin, bMax = floorBox(placed)
			if boxesOverlap(aMin, aMax, bMin, bMax) then
				return true
			end
		end
	end
	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = placedFloors :: { any }
	params.MaxParts = 1

	for _, floor in candidateFloors do
		local overlapping = workspace:GetPartsInPart(floor, params)
		if #overlapping > 0 then
			return true
		end
	end
	return false
end

-- World CFrame for either a BasePart (CFrame) or an Attachment (WorldCFrame).
function DungeonGenerator._anchorCFrame(_self: typeof(DungeonGenerator), anchor: Instance): CFrame?
	if anchor:IsA("BasePart") then
		return anchor.CFrame
	elseif anchor:IsA("Attachment") then
		return anchor.WorldCFrame
	end
	return nil
end

function DungeonGenerator._findAllAnchors(
	self: typeof(DungeonGenerator),
	instance: Instance,
	anchorName: string
): { Instance }
	local matches = {}
	for _, descendant in instance:GetDescendants() do
		if descendant.Name == anchorName and self:_anchorCFrame(descendant) then
			table.insert(matches, descendant)
		end
	end
	return matches
end

function DungeonGenerator._findAnchor(
	self: typeof(DungeonGenerator),
	instance: Instance,
	anchorName: string,
	optional: boolean?
): Instance?
	local direct = instance:FindFirstChild(anchorName)
	if direct and self:_anchorCFrame(direct) then
		return direct
	end
	local nested = instance:FindFirstChild(anchorName, true)
	if nested and self:_anchorCFrame(nested) then
		return nested
	end

	if optional then
		return nil
	end

	-- Diagnostic for required anchors: dump what we actually see so the user
	-- can tell whether the name has whitespace, the class is unexpected, or
	-- Archivable=false stripped the child during Clone.
	local wrongClass = direct or nested
	if wrongClass then
		warn(
			("[DungeonGenerator] Found something named %q in %s but it is a %s (need BasePart or Attachment)"):format(
				anchorName,
				instance.Name,
				wrongClass.ClassName
			)
		)
	else
		local childList = {}
		for _, child in instance:GetChildren() do
			table.insert(
				childList,
				("%q (%s, Archivable=%s)"):format(child.Name, child.ClassName, tostring(child.Archivable))
			)
		end
		warn(
			("[DungeonGenerator] %s has no child named %q. Direct children: [%s]"):format(
				instance.Name,
				anchorName,
				table.concat(childList, ", ")
			)
		)
	end
	return nil
end

function DungeonGenerator._snapPrefab(
	self: typeof(DungeonGenerator),
	prefab: Model,
	anchorOnNew: string,
	targetAnchorCFrame: CFrame,
	parentFolder: Instance
): Model
	-- ORDER: pivot BEFORE parenting into the workspace tree.
	--
	-- Parenting into workspace fires CollectionService tag signals
	-- for every tagged descendant, which causes Component-package
	-- components (Trap, Breakable, etc.) to queue their Construct
	-- + Start via task.defer. If any caller of _snapPrefab yields
	-- between this function returning and the next chunk being
	-- placed, those deferred Starts run at the prefab's TEMPLATE
	-- CFrame, not the dungeon-grid position — so e.g. Trap captures
	-- its zone bounds in the void where the prefab was originally
	-- stored, and never fires when a player or mob actually
	-- walks on the trap in its real dungeon location.
	--
	-- Pivoting an unparented Model is well-defined (CFrames are
	-- absolute), so we lock in the final transform first and only
	-- then enter the workspace tree, ensuring every tag-driven
	-- component sees the correct geometry.
	local clone = prefab:Clone()

	local newAnchor = self:_findAnchor(clone, anchorOnNew)
	assert(
		newAnchor,
		("[DungeonGenerator] Prefab %s missing BasePart/Attachment named %s (searched recursively)"):format(
			prefab.Name,
			anchorOnNew
		)
	)

	local newAnchorCFrame = self:_anchorCFrame(newAnchor) :: CFrame
	local targetCFrame = targetAnchorCFrame * CFrame.Angles(0, math.pi, 0)
	local anchorLocal = clone:GetPivot():Inverse() * newAnchorCFrame
	clone:PivotTo(targetCFrame * anchorLocal:Inverse())

	-- Randomize WHICH of the chunk's pre-placed traps actually spawn.
	-- Done BEFORE parenting so destroyed traps never enter the
	-- workspace tree, never tag-trigger the Trap Component, and never
	-- flash a one-tick existence before disappearing. No-op for
	-- prefabs that don't ship a Traps folder.
	self:_randomizeChunkTraps(clone)
	self:_randomizeChunkBuildings(clone)
	self:_atomizeComponentModels(clone)

	clone.Parent = parentFolder

	return clone
end

-- Stamps every Trap / Chest model in the chunk Atomic so each replicates
-- in one go: their client components read parts (the spikes, the chest's
-- PrimaryPart) that could otherwise stream in after the tagged Model
-- does. The same treatment the drop services give their models. Called
-- BEFORE parenting, like the trap randomisation.
function DungeonGenerator._atomizeComponentModels(_self: typeof(DungeonGenerator), chunk: Model)
	for _, descendant in chunk:GetDescendants() do
		if
			descendant:IsA("Model")
			and (CollectionService:HasTag(descendant, TRAP_TAG) or CollectionService:HasTag(descendant, TagList.Chest))
		then
			descendant.ModelStreamingMode = Enum.ModelStreamingMode.Atomic
		end
	end
end

-- Randomly destroys children of the chunk's "Traps" folder so each
-- run's trap layout is a random subset of the designer-authored
-- positions. Positions stay deterministic (the chunk template owns
-- the placement); only the spawn/no-spawn coin flip is random.
--
-- Why per-child (not per-folder) randomization: gives the designer
-- the option to author a wider variety of trap layouts in one chunk
-- template — e.g. eight spike pads across a Combat room — and have
-- each run feel different without authoring eight separate chunk
-- variants.
function DungeonGenerator._randomizeChunkTraps(_self: typeof(DungeonGenerator), chunk: Model)
	local trapsFolder = chunk:FindFirstChild(TRAPS_FOLDER_NAME)
	if not trapsFolder then
		return
	end

	for _, trap in trapsFolder:GetChildren() do
		if math.random() > TRAP_SPAWN_CHANCE then
			trap:Destroy()
		end
	end
end

-- The traps' coin flip, for the chunk's "Buildings" folder: each authored
-- building (pillar) spawns with BUILDING_SPAWN_CHANCE, so a room's pillar
-- layout is a random subset of the designer's positions. Runs before the
-- chunk parents, and before _relocateChunkBuildings moves the survivors
-- out to Map.Buildings.
function DungeonGenerator._randomizeChunkBuildings(_self: typeof(DungeonGenerator), chunk: Model)
	local buildingsFolder = chunk:FindFirstChild(BUILDINGS_FOLDER_NAME)
	if not buildingsFolder then
		return
	end

	for _, building in buildingsFolder:GetChildren() do
		if math.random() > BUILDING_SPAWN_CHANCE then
			building:Destroy()
		end
	end
end

function DungeonGenerator._ensureRuntimeFolder(_self: typeof(DungeonGenerator)): Folder
	local map = workspace.IgnoreInstances:FindFirstChild("Map")
	assert(map, "[DungeonGenerator] workspace.IgnoreInstances.Map is missing")
	local folder = map:FindFirstChild(RUNTIME_FOLDER_NAME)
	if not folder then
		folder = Instance.new("Folder")
		folder.Name = RUNTIME_FOLDER_NAME
		folder.Parent = map
	end
	return folder
end

function DungeonGenerator._makeRoom(_self: typeof(DungeonGenerator), node: Planner.RoomNode, model: Model): Room
	model:SetAttribute(ROOM_ATTRIBUTE, node.id)
	return {
		id = node.id,
		roomType = node.roomType,
		segmentId = node.segmentId,
		chunkIndex = node.chunkIndex,
		chunkCount = node.chunkCount,
		isFirstChunk = node.chunkIndex == 1,
		isLastChunk = node.chunkIndex == node.chunkCount,
		model = model,
		branch = nil,
	}
end

-- Moves every building Model in the chunk's "Buildings" folder into
-- workspace.IgnoreInstances.Map.Buildings and gives it the static-building
-- setup (CollisionGroupService:SetupBuilding: tags, collision group, Base
-- to Terrain). Arcane with canBreakBuildings then breaks them through
-- VFXService's Destructable path, and BuildingTransparencyController fades
-- their roofs, with no code that knows they came from a chunk.
--
-- Recorded on `room.buildings` so FogOfWarService hides / reveals them with
-- the room they left, and on _floorBuildings so teardown destroys them.
function DungeonGenerator._relocateChunkBuildings(self: typeof(DungeonGenerator), room: Room, chunkModel: Model)
	local folder = chunkModel:FindFirstChild(BUILDINGS_FOLDER_NAME)
	if not folder then
		return
	end

	local map = workspace.IgnoreInstances:FindFirstChild("Map")
	if not map then
		return
	end
	local destination = map:FindFirstChild(BUILDINGS_FOLDER_NAME)
	if not destination then
		destination = Instance.new("Folder")
		destination.Name = BUILDINGS_FOLDER_NAME
		destination.Parent = map
	end

	local buildings = room.buildings or {}
	room.buildings = buildings
	for _, building in folder:GetChildren() do
		if not building:IsA("Model") then
			continue
		end
		building.Parent = destination
		if CollisionGroupService then
			CollisionGroupService:SetupBuilding(building)
		end
		table.insert(buildings, building)
		table.insert(self._floorBuildings, building)
	end

	folder:Destroy()
end

--[ Public Functions ]--

-- Anchor lookups, for the landing (the Start room's StartCFrame marker).
function DungeonGenerator.FindAnchor(
	self: typeof(DungeonGenerator),
	instance: Instance,
	anchorName: string,
	optional: boolean?
): Instance?
	return self:_findAnchor(instance, anchorName, optional)
end

function DungeonGenerator.AnchorCFrame(self: typeof(DungeonGenerator), anchor: Instance): CFrame?
	return self:_anchorCFrame(anchor)
end

-- Places one floor: the Start prefab at the origin, then every planned room
-- snapped on in sequence (with backtracking), branches, gates, buildings.
-- Returns the Dungeon record; nothing here touches the active dungeon, the
-- run or any player. May yield (see GENERATION_FRAME_BUDGET_SECONDS).
function DungeonGenerator.Generate(self: typeof(DungeonGenerator), descriptor: GenerateDescriptor): Dungeon
	local dungeonId = descriptor.dungeonId
	local difficulty = descriptor.difficulty
	local seed = descriptor.seed
	local originCFrame = descriptor.originCFrame

	local resolvedSeed: number = seed or (os.time() + math.random(1, 1_000_000))
	local resolvedOrigin: CFrame = originCFrame or CFrame.new(0, 0, 0)

	local dungeonConfig = DungeonData[dungeonId]
	assert(dungeonConfig, "[DungeonGenerator] Unknown dungeon: " .. tostring(dungeonId))

	self._generatingDungeonId = dungeonId

	-- The first-run tutorial's layout (TutorialService sets the attribute
	-- before the run generates).
	local plan = Planner.Plan(dungeonId, difficulty, resolvedSeed, DungeonService:GetFloor(), {
		tutorial = workspace:GetAttribute(TutorialData.RUN_ATTRIBUTE) == true,
		-- An Endless Tower stage: the boss arena alone.
		tower = DungeonService:IsTowerRun(),
	})
	local rng = Random.new(resolvedSeed)
	local runtimeFolder = self:_ensureRuntimeFolder()

	-- Place start room
	assert(self:_getPrefabRoot(), "[DungeonGenerator] Missing ServerStorage.GameAssets." .. PREFAB_FOLDER_NAME)
	local startPrefab = self:_getPrefabPool(dungeonConfig.startPrefabName) :: Model?
	assert(startPrefab, "[DungeonGenerator] Missing start prefab: " .. dungeonConfig.startPrefabName)

	local startModel = startPrefab:Clone()
	startModel:PivotTo(resolvedOrigin)
	startModel.Name = "Start"
	self:_atomizeComponentModels(startModel)
	startModel.Parent = runtimeFolder

	for _, wall in startModel:GetChildren() do
		if wall:IsA("BasePart") and wall.Name == "Wall" then
			wall.Parent = WALLS_PARENT_FOLDER
		end
	end

	local roomsList: { Room } = {}
	local roomsById: { [number]: Room } = {}
	local startExitAnchor = self:_findAnchor(startModel, EXIT_ANCHOR_NAME)
	assert(startExitAnchor, "[DungeonGenerator] Start prefab missing BasePart/Attachment named " .. EXIT_ANCHOR_NAME)

	-- Track every placed room's Floor parts so we can reject placements whose
	-- own Floor would overlap any of them.
	local placedFloors: { BasePart } = {}
	for _, floor in self:_getRoomFloors(startModel) do
		table.insert(placedFloors, floor)
	end

	-- Per-slot state for backtracking. `tried` is preserved across backtracks
	-- so we never re-pick a prefab that already failed at this slot in the
	-- current context (cleared only when the *parent* slot picks a new variant,
	-- which changes the geometry).
	type SlotState = {
		tried: { [Model]: true },
		model: Model?,
		prefabName: string?, -- name of the prefab `model` was cloned from
		floors: { BasePart },
		branchModel: Model?,
		branchFloors: { BasePart },
		-- Backtracks this slot's forced prefab has spent (survives the
		-- `tried` reset, see FORCED_PREFAB_BACKTRACK_BUDGET).
		forcedBacktracks: number,
	}
	local slots: { SlotState } = {}
	for i = 1, #plan.rooms do
		slots[i] = {
			tried = {},
			model = nil,
			floors = {},
			branchModel = nil,
			branchFloors = {},
			forcedBacktracks = 0,
		}
	end

	local function removeFloors(floors: { BasePart })
		for _, f in floors do
			local idx = table.find(placedFloors, f)
			if idx then
				table.remove(placedFloors, idx)
			end
		end
	end

	local function popSlot(slot: SlotState)
		if slot.branchModel then
			removeFloors(slot.branchFloors)
			slot.branchModel:Destroy()
			slot.branchModel = nil
			slot.branchFloors = {}
		end
		if slot.model then
			removeFloors(slot.floors)
			slot.model:Destroy()
			slot.model = nil
			slot.prefabName = nil
			slot.floors = {}
		end
	end

	local backtracks = 0
	local collisionsForced = 0
	local slotIdx = 1
	-- See GENERATION_FRAME_BUDGET_SECONDS: called once per candidate
	-- snapped into the world.
	local frameStart = os.clock()
	local function countPlacement()
		if os.clock() - frameStart >= GENERATION_FRAME_BUDGET_SECONDS then
			task.wait()
			frameStart = os.clock()
		end
	end
	while slotIdx <= #plan.rooms do
		local slot = slots[slotIdx]
		local node = plan.rooms[slotIdx]
		-- A forced prefab is the Planner's guaranteed MerchantShop event or
		-- its DEBUG first-room pin; other events roll EventWeights freely,
		-- repeats included, minus the node's excludedPrefabNames (the first
		-- floor's free events never roll a second shop). A forced slot
		-- does NOT substitute on a collision: it backtracks (budgeted) so
		-- the previous room re-seats and the forced prefab is retried.
		local forcedPrefabName = node.forcedPrefabName
		if forcedPrefabName and slot.forcedBacktracks >= FORCED_PREFAB_BACKTRACK_BUDGET then
			warn(
				("[DungeonGenerator] Forced prefab '%s' did not fit slot %d after %d backtracks — rolling the pool"):format(
					forcedPrefabName,
					slotIdx,
					slot.forcedBacktracks
				)
			)
			forcedPrefabName = nil
		end
		-- Where does this slot snap from?
		local prevExitAnchor: Instance?
		if slotIdx == 1 then
			prevExitAnchor = startExitAnchor
		else
			prevExitAnchor = self:_findAnchor(slots[slotIdx - 1].model :: Model, EXIT_ANCHOR_NAME, true)
		end
		if not prevExitAnchor then
			warn(
				("[DungeonGenerator] Slot %d (%s) cannot place: previous room has no ExitAnchor"):format(
					slotIdx,
					node.roomType
				)
			)
			break
		end

		local exitAnchorCFrame = self:_anchorCFrame(prevExitAnchor) :: CFrame

		-- Try every untried variant until one fits. A node carrying a
		-- forcedPrefabName (the guaranteed shop, or the Planner's DEBUG pin)
		-- tries THAT model and nothing else: when it has already failed
		-- here the slot is left unplaced so the loop below backtracks
		-- (the previous room re-seats, this slot's `tried` clears, the
		-- forced prefab goes again). Only a prefab missing from the pool
		-- falls back to the general roll.
		local placed = false
		while true do
			local prefab: Model?
			if forcedPrefabName then
				local forced = self:_findPrefabByName(node.prefabPool, forcedPrefabName)
				if not forced then
					warn(
						(
							"[DungeonGenerator] Forced prefab '%s' not found in pool '%s' "
							.. "— rolling the pool instead"
						):format(forcedPrefabName, node.prefabPool)
					)
					forcedPrefabName = nil
				elseif slot.tried[forced] then
					slot.forcedBacktracks += 1
					break
				else
					prefab = forced
				end
			end
			prefab = prefab or self:_pickPrefabExcluding(node.prefabPool, slot.tried, rng, node.excludedPrefabNames)
			if not prefab then
				break
			end
			slot.tried[prefab] = true

			local candidate = self:_snapPrefab(prefab, ENTRY_ANCHOR_NAME, exitAnchorCFrame, runtimeFolder)
			local candidateFloors = self:_getRoomFloors(candidate)
			countPlacement()

			if not self:_floorsOverlapAny(candidateFloors, placedFloors) then
				slot.model = candidate
				slot.prefabName = prefab.Name
				slot.floors = candidateFloors
				for _, f in candidateFloors do
					table.insert(placedFloors, f)
				end
				placed = true
				break
			end

			candidate:Destroy()
		end

		if placed then
			-- Optional branch off this room. Best-effort: if it can't fit, skip
			-- silently — branches don't affect downstream chain placement.
			--
			-- A prefab may have multiple BranchAnchors (one per wall, for example).
			-- We shuffle them so the same anchor isn't always tried first, then
			-- try each Treasure variant at each anchor until something fits.
			if node.branch then
				local branchAnchors = self:_findAllAnchors(slot.model :: Model, BRANCH_ANCHOR_NAME)
				-- Shuffle for variety across runs
				for i = #branchAnchors, 2, -1 do
					local j = rng:NextInteger(1, i)
					branchAnchors[i], branchAnchors[j] = branchAnchors[j], branchAnchors[i]
				end

				for _, branchHostAnchor in branchAnchors do
					local branchTried: { [Model]: true } = {}
					local branchPlaced = false
					while true do
						local bp = self:_pickPrefabExcluding(node.branch.prefabPool, branchTried, rng)
						if not bp then
							break
						end
						branchTried[bp] = true

						local bc = self:_snapPrefab(
							bp,
							ENTRY_ANCHOR_NAME,
							self:_anchorCFrame(branchHostAnchor) :: CFrame,
							runtimeFolder
						)
						local bcFloors = self:_getRoomFloors(bc)
						countPlacement()

						if not self:_floorsOverlapAny(bcFloors, placedFloors) then
							slot.branchModel = bc
							slot.branchFloors = bcFloors
							for _, f in bcFloors do
								table.insert(placedFloors, f)
							end
							branchPlaced = true
							break
						end

						bc:Destroy()
					end

					if branchPlaced then
						break
					end
				end
			end

			slotIdx += 1
		elseif backtracks >= MAX_BACKTRACKS then
			-- Safety net: stop backtracking, force-place this slot and continue.
			-- Overlap is accepted here anyway, so a forced prefab (the shop)
			-- is force-placed as itself rather than swapped for a random event.
			collisionsForced += 1
			local fp = (
				if node.forcedPrefabName then self:_findPrefabByName(node.prefabPool, node.forcedPrefabName) else nil
			)
				or self:_pickPrefabExcluding(node.prefabPool, slot.tried, rng)
				or self:_pickPrefab(node.prefabPool, rng)
			local forcedPrefab = fp :: Model
			local forcedModel = self:_snapPrefab(forcedPrefab, ENTRY_ANCHOR_NAME, exitAnchorCFrame, runtimeFolder)
			countPlacement()
			slot.model = forcedModel
			slot.prefabName = forcedPrefab.Name
			slot.floors = self:_getRoomFloors(forcedModel)
			for _, f in slot.floors do
				table.insert(placedFloors, f)
			end
			warn(
				("[DungeonGenerator] Max backtracks (%d) hit at slot %d (%s); force-placed."):format(
					MAX_BACKTRACKS,
					slotIdx,
					node.roomType
				)
			)
			slotIdx += 1
		elseif slotIdx == 1 then
			warn(
				("[DungeonGenerator] Cannot place first room (%s) — no Combat/Shrine variant fits start room's exit"):format(
					node.roomType
				)
			)
			break
		else
			-- Backtrack: clear THIS slot's tried list (parent will pick a new
			-- variant, changing the geometric context), pop parent, retry parent.
			backtracks += 1
			slot.tried = {}
			slotIdx -= 1
			popSlot(slots[slotIdx])
		end
	end

	-- Build the final room objects from the placed slots.
	for i, node in ipairs(plan.rooms) do
		local slot = slots[i]
		if not slot.model then
			break -- generation was aborted before reaching this slot
		end

		-- The rename erases WHICH prefab this room came from, but Event
		-- rooms are identified by prefab (SwordStone vs MerchantShop vs
		-- CursedShrine) — EventService wires interactables off this.
		local placedModel = slot.model :: Model
		placedModel:SetAttribute("PrefabName", placedModel.Name)
		placedModel.Name = ("Room_%d_%s"):format(node.id, node.roomType)
		local room = self:_makeRoom(node, slot.model :: Model)

		if slot.branchModel and node.branch then
			local placedBranchModel = slot.branchModel :: Model
			placedBranchModel:SetAttribute("PrefabName", placedBranchModel.Name)
			placedBranchModel.Name = ("Branch_%d_%s"):format(node.id, node.branch.roomType)
			local branchRoom = self:_makeRoom(node.branch, slot.branchModel :: Model)
			room.branch = branchRoom
			roomsById[node.branch.id] = branchRoom

			for _, wall in slot.branchModel:GetChildren() do
				if wall:IsA("BasePart") and wall.Name == "Wall" then
					wall.Parent = WALLS_PARENT_FOLDER
				end
			end

			local branchEntryAnchor = placedBranchModel:FindFirstChild(ENTRY_ANCHOR_NAME)
			if branchEntryAnchor then
				branchEntryAnchor:Destroy()
			end

			-- The host room had a BranchWall blocking the doorway to the branch.
			-- Now that a branch was actually placed, swap it for a breakable
			-- barricade (the same DungeonBarricade the segment's inner
			-- doorways wear), so the treasure is broken into, not walked into.
			-- (If no branch was placed, the wall stays and the doorway remains
			-- sealed.)
			local branchWall = slot.model:FindFirstChild(BRANCH_WALL_NAME)
			if branchWall then
				if branchWall:IsA("BasePart") then
					GateService:PlaceBranchBarricade(slot.model, branchWall)
				end
				branchWall:Destroy()
			end
		end

		for _, wall in slot.model:GetChildren() do
			if wall:IsA("BasePart") and wall.Name == "Wall" then
				wall.Parent = WALLS_PARENT_FOLDER
			end
		end

		self:_relocateChunkBuildings(room, slot.model)

		for _, anchorName in { ENTRY_ANCHOR_NAME, EXIT_ANCHOR_NAME, BRANCH_ANCHOR_NAME } do
			local anchor = placedModel:FindFirstChild(anchorName)
			if anchor then
				anchor:Destroy()
			end
		end

		-- Inner chunks' ExitGates serve as touch-triggers: when a player touches
		-- one, the gate is destroyed, mobs spawn in the next chunk, and every
		-- player's cursor advances. Last-chunk ExitGates are left alone for the
		-- external encounter system to lock/unlock manually.
		if not room.isLastChunk then
			GateService:SetupGateTrigger(room.model, room.id + 1)
		else
			-- The room's REAL gate. Tagged so every client dresses it with the
			-- chained ExitGateParticlePart rig (DungeonGateController); the
			-- touch-trigger doorways above are barricade doorways and stay bare.
			local lockedGate = room.model:FindFirstChild(EXIT_GATE_NAME)
			if lockedGate and lockedGate:IsA("BasePart") then
				CollectionService:AddTag(lockedGate, TagList.LockedExitGate)
			end
		end

		table.insert(roomsList, room)
		roomsById[node.id] = room
	end

	local startExitAnchorInstance = startModel:FindFirstChild(EXIT_ANCHOR_NAME)
	if startExitAnchorInstance then
		startExitAnchorInstance:Destroy()
	end

	-- Start room's ExitGate is also a touch trigger: walking out of Start
	-- spawns the first room's mobs and advances every player to room 1.
	GateService:SetupGateTrigger(startModel, 1)

	-- Which events this floor seated, in sequence order, and a loud check
	-- that every Planner-forced prefab (the guaranteed shop) is really there.
	local eventNames = {}
	for _, placedRoom in roomsList do
		if placedRoom.roomType == RoomTypes.Event and placedRoom.model then
			table.insert(eventNames, tostring(placedRoom.model:GetAttribute("PrefabName") or placedRoom.model.Name))
		end
	end
	Log.debug(("[DungeonGenerator] Events this floor: %s"):format(table.concat(eventNames, ", ")))
	for i, node in ipairs(plan.rooms) do
		local seated = slots[i].prefabName
		if node.forcedPrefabName and seated and seated ~= node.forcedPrefabName then
			warn(
				("[DungeonGenerator] Slot %d lost its forced prefab '%s' (seated '%s', seed %d)"):format(
					i,
					node.forcedPrefabName,
					seated,
					resolvedSeed
				)
			)
		end
	end

	Log.debug(
		("[DungeonGenerator] Generated %s/%s with %d rooms (seed %d, %d backtracks, %d forced)"):format(
			dungeonId,
			difficulty,
			#roomsList,
			resolvedSeed,
			backtracks,
			collisionsForced
		)
	)

	-- Stamp each COMBAT room's dungeon-wide SEGMENT ordinal (1..N in path
	-- order). Treasure/Shrine branches and Miniboss/Boss rooms don't consume
	-- an ordinal, so the ramp runs continuously across the miniboss.
	--
	-- Counts SEGMENTS, not chunks: chunksPerRoom explodes one Combat entry in
	-- the difficulty sequence into 2-3 physical rooms, and every chunk of a
	-- segment shares its segmentId — so they all get the same ordinal and
	-- therefore the same mob queue. A 3-chunk segment is three fights of
	-- equal size, not a ramp within itself. MobSpawnService's queue
	-- formula scales off this, so deeper SEGMENTS field bigger queues.
	--
	-- Relies on a segment's chunks being contiguous in roomsList, which the
	-- Planner guarantees (it emits chunkCount rooms per sequence entry before
	-- moving on). Non-Combat rooms between chunks are skipped without
	-- disturbing the run, since lastSegmentId only updates inside the branch.
	local combatSegmentOrdinal = 0
	local lastCombatSegmentId: number? = nil
	for _, room in roomsList do
		if room.roomType == RoomTypes.Combat then
			if room.segmentId ~= lastCombatSegmentId then
				combatSegmentOrdinal += 1
				lastCombatSegmentId = room.segmentId
			end
			room.combatSegmentIndex = combatSegmentOrdinal
		end
	end

	local dungeon: Dungeon = {
		id = dungeonId,
		difficulty = difficulty,
		seed = resolvedSeed,
		plan = plan,
		startModel = startModel,
		rooms = roomsList,
		roomsById = roomsById,
	}

	self._generatingDungeonId = nil

	return dungeon
end

-- DEBUG (the /event chat command): places a fresh copy of Event prefab
-- `prefabName` (this floor's Event pool) in open air above the floor's
-- Start, apart from the rooms and from each other, and registers it in
-- `dungeon.roomsById` under an id no generated room uses. It joins no
-- chain (nothing before or after it), so it is reached only by teleport;
-- it lives in the runtime folder, so DestroyFloor clears it with the
-- floor. Returns the room, or nil and why.
-- The Event prefab names this floor's pool offers (sorted), for /event.
function DungeonGenerator.GetEventPrefabNames(self: typeof(DungeonGenerator)): { string }
	local folder = self:_getPrefabPool(EVENT_POOL_NAME)
	local names = {}
	if folder then
		for _, child in folder:GetChildren() do
			if child:IsA("Model") then
				table.insert(names, child.Name)
			end
		end
	end
	table.sort(names)
	return names
end

local DEBUG_ROOM_ID_BASE = 10000
local DEBUG_ROOM_HEIGHT = 400
local DEBUG_ROOM_SPACING = 160
function DungeonGenerator.SpawnDebugEventRoom(
	self: typeof(DungeonGenerator),
	dungeon: Dungeon,
	prefabName: string
): (Room?, string?)
	local prefab = self:_findPrefabByName(EVENT_POOL_NAME, prefabName)
	if not prefab then
		return nil, ("No Event prefab named %s on this floor"):format(prefabName)
	end
	self._debugRoomCount += 1
	local id = DEBUG_ROOM_ID_BASE + self._debugRoomCount
	local origin = if dungeon.startModel then dungeon.startModel:GetPivot().Position else Vector3.zero
	local model = prefab:Clone()
	model:PivotTo(CFrame.new(origin + Vector3.new(self._debugRoomCount * DEBUG_ROOM_SPACING, DEBUG_ROOM_HEIGHT, 0)))
	model:SetAttribute("PrefabName", model.Name)
	model.Name = ("Room_%d_%s"):format(id, RoomTypes.Event)
	for _, anchorName in { ENTRY_ANCHOR_NAME, EXIT_ANCHOR_NAME, BRANCH_ANCHOR_NAME } do
		local anchor = model:FindFirstChild(anchorName)
		if anchor then
			anchor:Destroy()
		end
	end
	self:_atomizeComponentModels(model)
	model.Parent = self:_ensureRuntimeFolder()
	local node: any = {
		id = id,
		roomType = RoomTypes.Event,
		segmentId = id,
		chunkIndex = 1,
		chunkCount = 1,
	}
	local room = self:_makeRoom(node, model)
	dungeon.roomsById[id] = room
	return room, nil
end

-- Un-places the floor: every room model in the runtime folder (Walls has its
-- children cleared, Highlight is left alone -- see RUNTIME_FOLDER_KEEP) and
-- the chunk buildings relocated to Map.Buildings.
function DungeonGenerator.DestroyFloor(self: typeof(DungeonGenerator))
	local map = workspace.IgnoreInstances:FindFirstChild("Map")
	local runtimeFolder = map and map:FindFirstChild(RUNTIME_FOLDER_NAME)
	if runtimeFolder then
		for _, child in runtimeFolder:GetChildren() do
			local keep = RUNTIME_FOLDER_KEEP[child.Name]
			if child == WALLS_PARENT_FOLDER or keep == "clearChildren" then
				for _, wall in child:GetChildren() do
					wall:Destroy()
				end
			elseif keep == "keep" then
				continue
			else
				child:Destroy()
			end
		end
	end

	-- Chunk buildings live in Map.Buildings, outside the runtime folder.
	for _, building in self._floorBuildings do
		if building.Parent then
			building:Destroy()
		end
	end
	table.clear(self._floorBuildings)
	self._debugRoomCount = 0
end

return DungeonGenerator
