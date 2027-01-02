--!strict
--[[
	Module: TowerService.lua
	Description:
	THE ENDLESS TOWER's floors (TowerData, 2026-12-27). RunFlowService owns
	the run and its stages (StartTowerRun, AdvanceRun); this module runs
	the floors INSIDE one stage, in the stage's boss arena:

	  * Stage ready: a LEVER is placed in the arena. Nothing spawns until
	    someone pulls it.
	  * A pull starts the next tower floor. The first
	    TowerData.WAVES_PER_STAGE are a wave of mobs each
	    (MobSpawnService's challenge queue, from the stage's own pool).
	    A cleared wave drops a relic machine on every living player and
	    turns the lever back on.
	  * The pull after the last wave starts the stage's boss
	    (EncounterService.StartFightNow) and the lever is gone. From the
	    boss's rewards on, the run is RunFlowService's again: the exit
	    portal and the Descend pad.
	  * Descending BANKS every remaining player's run loot first
	    (OnRunAdvancing), so a wipe only ever loses what was found since
	    the last boss.

	Single writer of Attributes.TowerFloor (workspace), of Run.tower.wave
	and of the profile's TowerBestFloor.

	UNTESTED in a live server as of 2026-12-27; every number is TowerData's.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local TweenService = game:GetService("TweenService")

--[ Imports ]--

local DungeonService = require(ServerScriptService.Services.DungeonService)
local MobSpawnService = require(ServerScriptService.Services.MobSpawnService)
local EncounterService = require(ServerScriptService.Services.EncounterService)
local RelicMachineService = require(ServerScriptService.Services.RelicMachineService)
local LifeService = require(ServerScriptService.Services.LifeService)
local RunEscrowService = require(ServerScriptService.Services.RunEscrowService)
local CameraShakeService = require(ServerScriptService.Services.CameraShakeService)
local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local CameraShakePresets = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CameraShakePresets)
local RoomTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RoomTypes)
local Constants = require(ReplicatedStorage.Submodules.Core.Shared.Data.Constants)
local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local TowerData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TowerData)
local findFloorBelow = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.findFloorBelow)

type Room = DungeonService.Room
type Dungeon = DungeonService.Dungeon

local TowerService = {
	Name = "TowerService",
	Dependencies = {
		DungeonService,
		MobSpawnService,
		EncounterService,
		RelicMachineService,
		LifeService,
		RunEscrowService,
		CameraShakeService,
		DataService,
	} :: { any },
}

--[ Constants ]--

local EXIT_GATE_NAME = "ExitGate"
local SPAWN_POINTS_FOLDER_NAME = "SpawnPoints"
-- The arena's centre: where its boss stands (the lever is gone by then).
local CENTRE_SPAWN_POINT_NAME = "MinibossSpawnPoint"

-- THE LEVER. Built from parts until it has art of its own.
local LEVER_NAME = "TowerLever"
local LEVER_BASE_SIZE = Vector3.new(3, 1.2, 3)
local LEVER_BASE_COLOR = Color3.fromRGB(58, 56, 64)
local LEVER_ARM_SIZE = Vector3.new(0.5, 3.4, 0.5)
local LEVER_ARM_COLOR = Color3.fromRGB(120, 116, 128)
local LEVER_KNOB_SIZE = Vector3.new(1.1, 1.1, 1.1)
local LEVER_KNOB_COLOR = Color3.fromRGB(255, 170, 0)
-- The arm leans this far either side of upright; a pull swings it across.
local LEVER_LEAN_DEGREES = 35
local LEVER_PULL_INFO = TweenInfo.new(0.35, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
local LEVER_PROMPT_DISTANCE = 12
local LEVER_PROMPT_HOLD_SECONDS = 0.5
local LEVER_PROMPT_ACTION = "Pull"
-- The custom prompt renderer's template (the relic machine's), so the
-- lever's prompt looks like every other one.
local PROMPT_TEMPLATE_PATH = { "VendingMachines", "Default" }
-- How far above and below the arena's centre the floor is looked for
-- (a short way up, so a canopy or roof over the arena is not the first hit).
local FLOOR_RAYCAST_HEIGHT = 8
local FLOOR_RAYCAST_DEPTH = 200

-- From the pull to the first spawn: the rumble.
local FLOOR_START_DELAY_SECONDS = 1.5
local WAVE_POLL_SECONDS = 0.5
-- Between one player's relic machine and the next (RelicMachineService's
-- own beat).
local MACHINE_DROP_INTERVAL_SECONDS = 0.25

--[ Properties ]--

-- Bumped whenever a stage starts or ends: every thread a stage spawned
-- checks it and stops.
TowerService._generation = 0
-- A floor is running (a wave is up, or the stage's boss has begun).
TowerService._busy = false
TowerService._lever = nil :: Model?
TowerService._prompt = nil :: ProximityPrompt?
TowerService._arm = nil :: BasePart?
TowerService._armLeansForward = true
TowerService._room = nil :: Room?
-- The door the party came into the arena by, facing out of it.
TowerService._gateCFrame = CFrame.identity
-- The relic machines the last cleared wave dropped, removed on the next
-- pull so unused ones do not pile up in the arena.
TowerService._machines = {} :: { Instance }

--[ Private ]--

local function isAlive(player: Player): boolean
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	return character ~= nil
		and humanoid ~= nil
		and humanoid.Health > 0
		and character:GetAttribute(Attributes.Death) ~= true
end

local function notifyAll(title: string, text: string, color: Color3)
	for _, player in Players:GetPlayers() do
		UserNotificationService:RequestUserNotification(player, {
			titleText = title,
			titleTextFont = Enum.Font.SourceSansBold,
			titleTextColor3 = color,
			titleTextTransparency = 0,

			text = text,
			textFont = Enum.Font.SourceSansBold,
			textColor3 = Color3.fromRGB(255, 255, 255),
			textTransparency = 0,
		})
	end
end

local function promptTemplate(): ProximityPrompt?
	local node: Instance? = ReplicatedStorage:FindFirstChild("GameAssets")
	for _, childName in PROMPT_TEMPLATE_PATH do
		node = node and node:FindFirstChild(childName)
	end
	local primary = if node and node:IsA("Model") then node.PrimaryPart else nil
	local attachment = primary and primary:FindFirstChild("Attachment")
	local prompt = attachment and attachment:FindFirstChildWhichIsA("ProximityPrompt")
	return if prompt then prompt else nil
end

-- What the lever's prompt reads before `nextWave` (1-based) of a stage.
local function promptObjectText(stage: number, nextWave: number): string
	local floor = TowerData.FloorNumber(stage, nextWave)
	if nextWave >= TowerData.FLOORS_PER_STAGE then
		return string.format("Floor %d: Boss", floor)
	end
	return string.format("Floor %d", floor)
end

-- Where the lever stands, on the floor's surface: under the arena's boss
-- spawn point, else under the middle of the room. With no floor found
-- there, the point itself.
function TowerService._leverPosition(_self: typeof(TowerService), room: Room): Vector3
	local folder = room.model:FindFirstChild(SPAWN_POINTS_FOLDER_NAME)
	local centre = folder and folder:FindFirstChild(CENTRE_SPAWN_POINT_NAME)
	local point = if centre and centre:IsA("Attachment")
		then centre.WorldPosition
		else room.model:GetBoundingBox().Position
	local hit = findFloorBelow(point.X, point.Z, point.Y + FLOOR_RAYCAST_HEIGHT, FLOOR_RAYCAST_DEPTH)
	return hit or point
end

local function armCFrame(basePosition: Vector3, facing: CFrame, leansForward: boolean): CFrame
	local lean = math.rad(if leansForward then LEVER_LEAN_DEGREES else -LEVER_LEAN_DEGREES)
	local hinge = CFrame.new(basePosition + Vector3.new(0, LEVER_BASE_SIZE.Y / 2, 0)) * facing.Rotation
	return hinge * CFrame.Angles(lean, 0, 0) * CFrame.new(0, LEVER_ARM_SIZE.Y / 2, 0)
end

function TowerService._destroyLever(self: typeof(TowerService))
	local lever = self._lever
	if lever then
		lever:Destroy()
	end
	self._lever = nil
	self._prompt = nil
	self._arm = nil
end

-- Builds the lever in `room`, its prompt on and reading the stage's first
-- floor.
function TowerService._buildLever(self: typeof(TowerService), room: Room, stage: number)
	self:_destroyLever()
	local ground = self:_leverPosition(room)
	local basePosition = ground + Vector3.new(0, LEVER_BASE_SIZE.Y / 2, 0)
	-- Facing the door the party came in by.
	local toGate = (self._gateCFrame.Position - basePosition) * Vector3.new(1, 0, 1)
	local facing = if toGate.Magnitude > 1
		then CFrame.lookAt(basePosition, basePosition + toGate.Unit)
		else CFrame.new(basePosition)

	local lever = Instance.new("Model")
	lever.Name = LEVER_NAME

	local base = Instance.new("Part")
	base.Name = "Base"
	base.Anchored = true
	base.Size = LEVER_BASE_SIZE
	base.Color = LEVER_BASE_COLOR
	base.Material = Enum.Material.Slate
	base.TopSurface = Enum.SurfaceType.Smooth
	base.BottomSurface = Enum.SurfaceType.Smooth
	base.CFrame = facing
	base.Parent = lever

	local arm = Instance.new("Part")
	arm.Name = "Arm"
	arm.Anchored = true
	arm.CanCollide = false
	arm.Size = LEVER_ARM_SIZE
	arm.Color = LEVER_ARM_COLOR
	arm.Material = Enum.Material.Metal
	arm.CFrame = armCFrame(basePosition, facing, true)
	arm.Parent = lever

	local knob = Instance.new("Part")
	knob.Name = "Knob"
	knob.Shape = Enum.PartType.Ball
	knob.CanCollide = false
	knob.Massless = true
	knob.Size = LEVER_KNOB_SIZE
	knob.Color = LEVER_KNOB_COLOR
	knob.Material = Enum.Material.Neon
	knob.CFrame = arm.CFrame * CFrame.new(0, LEVER_ARM_SIZE.Y / 2, 0)
	knob.Parent = lever
	local weld = Instance.new("WeldConstraint")
	weld.Part0 = arm
	weld.Part1 = knob
	weld.Parent = knob

	local attachment = Instance.new("Attachment")
	attachment.Position = Vector3.new(0, LEVER_BASE_SIZE.Y / 2 + LEVER_ARM_SIZE.Y / 2, 0)
	attachment.Parent = base
	local template = promptTemplate()
	local prompt = if template then template:Clone() else Instance.new("ProximityPrompt")
	prompt.ActionText = LEVER_PROMPT_ACTION
	prompt.ObjectText = promptObjectText(stage, 1)
	prompt.HoldDuration = LEVER_PROMPT_HOLD_SECONDS
	prompt.MaxActivationDistance = LEVER_PROMPT_DISTANCE
	prompt.RequiresLineOfSight = false
	prompt.Enabled = true
	prompt.Parent = attachment

	lever.PrimaryPart = base
	-- Under the room's model, so the floor's teardown takes it too.
	lever.Parent = room.model

	self._lever = lever
	self._prompt = prompt
	self._arm = arm
	self._armLeansForward = true

	local generation = self._generation
	prompt.Triggered:Connect(function(player: Player)
		if generation == self._generation then
			self:_onLever(player)
		end
	end)
end

-- Swings the lever's arm across and rumbles every living player's camera.
function TowerService._pull(self: typeof(TowerService))
	local lever, arm = self._lever, self._arm
	local base = lever and lever.PrimaryPart
	if arm and base then
		self._armLeansForward = not self._armLeansForward
		TweenService
			:Create(arm, LEVER_PULL_INFO, { CFrame = armCFrame(base.Position, base.CFrame, self._armLeansForward) })
			:Play()
	end
	for _, player in Players:GetPlayers() do
		if isAlive(player) then
			CameraShakeService:Shake(player, CameraShakePresets.MediumLong)
		end
	end
end

-- Removes the relic machines the last cleared wave left unused.
function TowerService._clearMachines(self: typeof(TowerService))
	for _, machine in self._machines do
		if machine.Parent then
			machine:Destroy()
		end
	end
	table.clear(self._machines)
end

-- A relic machine for every living player, remembered for _clearMachines.
function TowerService._dropMachines(self: typeof(TowerService), generation: number)
	if Constants.PLAYTEST_NO_RELICS then
		return
	end
	local map = workspace.IgnoreInstances:FindFirstChild("Map")
	local folder = map and map:FindFirstChild("RelicMachines")
	local before: { [Instance]: true } = {}
	if folder then
		for _, machine in folder:GetChildren() do
			before[machine] = true
		end
	end
	for _, player in Players:GetPlayers() do
		task.wait(MACHINE_DROP_INTERVAL_SECONDS)
		if generation ~= self._generation then
			return
		end
		RelicMachineService:DropMachineOnPlayer(player)
	end
	if folder then
		for _, machine in folder:GetChildren() do
			if not before[machine] then
				table.insert(self._machines, machine)
			end
		end
	end
end

-- Writes `floor` as the best of every player still in the run whose
-- record it beats.
function TowerService._recordFloor(_self: typeof(TowerService), floor: number)
	for _, player in Players:GetPlayers() do
		if DungeonService:IsPlayerExtracted(player) then
			continue
		end
		local profile = DataService:GetProfileData(player)
		local best = if profile then tonumber(profile.TowerBestFloor) else nil
		if best and floor > best then
			DataService:SetProfileValue(player, "TowerBestFloor", floor)
		end
	end
end

-- A wave is down: the floor counts, the relics drop, the lever comes back.
function TowerService._onWaveCleared(self: typeof(TowerService), generation: number, stage: number, wave: number)
	local floor = TowerData.FloorNumber(stage, wave)
	self:_recordFloor(floor)
	notifyAll(
		string.format("Floor %d Cleared", floor),
		if Constants.PLAYTEST_NO_RELICS
			then "Pull the lever when you are ready."
			else "Choose a relic, then pull the lever.",
		NotificationColors.Success
	)
	self:_dropMachines(generation)
	if generation ~= self._generation then
		return
	end
	local prompt = self._prompt
	if prompt then
		prompt.ObjectText = promptObjectText(stage, wave + 1)
		prompt.Enabled = true
	end
	self._busy = false
end

-- Fields `wave` of the stage and waits for it to be cleared.
function TowerService._runWave(self: typeof(TowerService), generation: number, room: Room, stage: number, wave: number)
	local total, concurrent = TowerData.WaveSize(wave, LifeService:GetActivePlayerCount())
	local fielded = MobSpawnService:StartChallengeQueue(room, 0, concurrent, total)
	if not fielded then
		-- No SpawnPoints in the arena (already warned): the floor cannot be
		-- played, so the lever stays usable rather than locking the run.
		self._busy = false
		local prompt = self._prompt
		if prompt then
			prompt.Enabled = true
		end
		return
	end
	while generation == self._generation do
		task.wait(WAVE_POLL_SECONDS)
		if generation ~= self._generation then
			return
		end
		if MobSpawnService:IsRoomQueueExhausted(room) and #MobSpawnService:GetMobsInRoom(room) == 0 then
			self:_onWaveCleared(generation, stage, wave)
			return
		end
	end
end

-- The lever was pulled: the stage's next floor begins.
function TowerService._onLever(self: typeof(TowerService), player: Player)
	local run = DungeonService:GetRun()
	local tower = run and run.tower
	local room = self._room
	if not tower or not room or self._busy or not isAlive(player) then
		return
	end
	if DungeonService:IsPlayerExtracted(player) then
		return
	end
	self._busy = true
	local prompt = self._prompt
	if prompt then
		prompt.Enabled = false
	end

	local generation = self._generation
	local stage = tower.stage
	local wave = tower.wave + 1
	tower.wave = wave
	local floor = TowerData.FloorNumber(stage, wave)
	workspace:SetAttribute(Attributes.TowerFloor, floor)
	self:_clearMachines()
	self:_pull()

	task.spawn(function()
		task.wait(FLOOR_START_DELAY_SECONDS)
		if generation ~= self._generation then
			return
		end
		if wave >= TowerData.FLOORS_PER_STAGE then
			-- The stage's boss. The lever goes; the run is RunFlowService's
			-- from the boss's rewards on.
			self:_destroyLever()
			EncounterService:StartFightNow(RoomTypes.Boss, room :: any, self._gateCFrame)
			return
		end
		self:_runWave(generation, room, stage, wave)
	end)
end

-- A stage of a tower run is up: find its arena and place the lever.
function TowerService._onFloorReady(self: typeof(TowerService), dungeon: Dungeon)
	self._generation += 1
	self._busy = false
	self._room = nil
	table.clear(self._machines)
	self:_destroyLever()

	local run = DungeonService:GetRun()
	local tower = run and run.tower
	if not tower then
		workspace:SetAttribute(Attributes.TowerFloor, nil)
		return
	end
	tower.wave = 0

	local arena: Room? = nil
	for _, room in dungeon.rooms do
		if room.roomType == RoomTypes.Boss then
			arena = room
			break
		end
	end
	if not arena or not arena.model then
		warn("[TowerService] The tower stage has no Boss room: nothing to play")
		return
	end
	self._room = arena

	-- The Start room's ExitGate is the arena's door; it is destroyed when
	-- the first player walks through, so its place is taken now. The fight
	-- start reads the door as FACING OUT of the arena: built from where
	-- the arena is, not from how the gate part happens to be turned.
	local gate = dungeon.startModel:FindFirstChild(EXIT_GATE_NAME)
	if gate and gate:IsA("BasePart") then
		local centre = arena.model:GetBoundingBox().Position
		local outward = (gate.Position - centre) * Vector3.new(1, 0, 1)
		self._gateCFrame = if outward.Magnitude > 1
			then CFrame.lookAt(gate.Position, gate.Position + outward.Unit)
			else gate.CFrame
	else
		self._gateCFrame = arena.model:GetPivot()
	end

	self:_buildLever(arena, tower.stage)
end

--[ Initializers ]--

function TowerService.Start(self: typeof(TowerService))
	DungeonService.Signals.OnFloorReady:Connect(function(dungeon: Dungeon)
		self:_onFloorReady(dungeon)
	end)
	DungeonService.Signals.OnFloorTeardown:Connect(function()
		self._generation += 1
		self._busy = false
		self._room = nil
		table.clear(self._machines)
		self:_destroyLever()
	end)

	-- The stage's boss is down: its floor counts.
	EncounterService.OnEncounterDefeated:Connect(function(kind: string)
		local run = DungeonService:GetRun()
		local tower = run and run.tower
		if tower and kind == RoomTypes.Boss then
			self:_recordFloor(TowerData.FloorsCleared(tower.stage))
		end
	end)

	-- Descending banks the run so far (the boss's chest included): a wipe
	-- on a later stage loses only what that stage found.
	DungeonService.Signals.OnRunAdvancing:Connect(function()
		local run = DungeonService:GetRun()
		if not run or not run.tower then
			return
		end
		for _, player in Players:GetPlayers() do
			if isAlive(player) and not DungeonService:IsPlayerExtracted(player) then
				RunEscrowService:BankAll(player)
			end
		end
		notifyAll("Loot Banked", "Everything you found so far is yours to keep.", NotificationColors.Success)
	end)

	local current = DungeonService:GetActiveDungeon()
	if current then
		self:_onFloorReady(current)
	end
end

return TowerService
