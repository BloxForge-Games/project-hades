--!strict
--[[
     Author(s):
     Module: RunFlowService.lua
     Description: The RUN LOOP. StartRun begins a run at sequence[1] (a
                  normal run is ONE dungeon: the one this place hosts, at
                  the difficulty the party arrived with); AdvanceRun (the vote passed) fades every screen to black,
                  freezes the party, tears the floor down and generates the
                  next one; GenerateDungeon is the generate-and-wire step
                  both share (DungeonGenerator places, this module flips the
                  active dungeon, readies every Boss room's buried
                  ExitPortal and fires the lifecycle signals). Also the
                  extraction: the portal rises once the boss's rewards drop,
                  and its prompt sends the player to the lobby.
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")
local TweenService = game:GetService("TweenService")

--[ Exports & Types & Defaults ]--

local DungeonService = require(ServerScriptService.Services.DungeonService)
local DungeonGenerator = require(ServerScriptService.Services.DungeonGenerator)
local GateService = require(ServerScriptService.Services.GateService)
local MobSpawnService = require(ServerScriptService.Services.MobSpawnService)
local EncounterService = require(ServerScriptService.Services.EncounterService)
local DungeonNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Dungeon)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local Difficulty = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Difficulty)
local TowerData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TowerData)
local getPlaceDungeonId = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.getPlaceDungeonId)
local Log = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Log)
local RoomTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RoomTypes)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local CameraShakePresets = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CameraShakePresets)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)

type Room = DungeonService.Room
type Dungeon = DungeonService.Dungeon
type Run = DungeonService.Run

-- EncounterService's signals carry ITS structural mirror of a room (it
-- reaches this module lazily); the object is one of ours.
type EncounterRoom = { id: number, model: Model, roomType: string, segmentId: number }

local RunFlowService = {
	Name = "RunFlowService",
	Dependencies = {
		DungeonService,
		DungeonGenerator,
		GateService,
		MobSpawnService,
		EncounterService,
	} :: { any },
}

--[ Constants ]--

local EXIT_GATE_NAME = "ExitGate"
-- THE BOSS ROOM'S ONWARD GATE (2026-12-23, the user's call, with Easy 1 /
-- Normal 2 / Hard 3 floors). On a run's last floor that is not the
-- dungeon's deepest (Easy's floor 1, Normal's floor 2) it stays chained,
-- and a custom prompt on it opens a short line in the NPC dialogue
-- billboard (DialogueRegistry/SealedDoor): the anchor is an NPC-tagged
-- model, so the billboard picks its prompt up like any NPC's (the first-
-- run tutorial's sign until that day). On the dungeon's deepest floor
-- there is no way on, so no gate at all: the doorway is walled up at
-- generation (_wallUpExitGate).
local SEALED_SIGN_NAME = "Sealed Door"
local SEALED_DIALOGUE_GRAPH = "SealedDoor"
local SEALED_PROMPT_REACH = 6
local SEALED_PROMPT_STYLE = "DefaultCustom"
-- The interact key of the boss room's two prompts (Extract and the Sealed
-- Door), the same key as chests, drops and relics.
local PROMPT_KEY = Enum.KeyCode.F
local WALLED_GATE_NAME = "WalledExit"
local WALL_PART_NAME = "Wall"

local AUTO_GENERATE_DELAY = 5
-- THE WAY HOME: the Boss prefab's ExitPortal (back 2026-12-14, the
-- extraction run; the ExitGate carried the prompt from 2026-11-06 and the
-- portal model was deleted). The portal is authored BURIED under the
-- arena floor; after the boss's rewards it rises straight up by its own
-- height over EXIT_PORTAL_RISE_SECONDS (a MediumLong shake for everyone
-- within EXIT_PORTAL_SHAKE_RADIUS), then its prompt turns on.
local EXIT_PROMPT_OBJECT_TEXT = "Exit Portal"
-- "Leave" since 2026-12-25 ("Extract" before: extraction left the game,
-- and the last floor's portal is simply the way home).
local EXIT_PROMPT_ACTION_TEXT = "Leave"
-- NO EXTRACTION BEFORE THE LAST FLOOR (2026-12-25, the user's call: the run
-- just keeps going, like Hades), and NO PORTAL there either (later that
-- day; it rose with a Descend prompt at first): on an earlier floor the
-- portal stays buried and the Descend pad is the only way on.
local EXIT_PORTAL_RISE_SECONDS = 2
local EXIT_PORTAL_SHAKE_RADIUS = 80

-- The run's difficulty when nothing asks otherwise (a direct join without
-- teleport data). A request is still clamped to the leader's unlocks.
-- Studio no longer plays it (2026-12-20): see _resolveRunDifficulty.
local DEFAULT_DIFFICULTY = Difficulty.Normal
-- How long the run waits for the leader's profile before starting without
-- the unlock check.
local LEADER_PROFILE_WAIT_SECONDS = 15
-- Studio only: workspace attributes that pick the difficulty (and skip the
-- unlock clamp, since Studio profiles are fresh).
local DEBUG_DIFFICULTY_ATTRIBUTE = "DebugDifficulty"
-- Studio only: a true boolean on workspace starts the Endless Tower
-- (TowerData) whatever the teleport data says.
local DEBUG_TOWER_ATTRIBUTE = "DebugTower"

-- RUN LOOP (see StartRun / AdvanceRun). After a boss: outro + rewards
-- (EncounterService) -> EXIT_PROMPT_DELAY -> on EVERY floor the Boss
-- room's ExitPortal rises and its prompt turns on (and the extraction theme
-- starts); on an earlier floor the Descend pad appears too (EncounterService
-- lobby, kind NextDungeon: 60s auto / 3s when everyone remaining is on it).
-- Vote expiry -> AdvanceRun: fade every screen to black, tear the whole
-- map down, generate the next DungeonSequence entry, land everyone (same
-- landing as a fresh join). Triggering the portal's prompt fires
-- OnPlayerExtracted and sends THAT player to the lobby place (the escrow
-- banks off LifeService's OnPlayerLeavingToLobby once the teleport is
-- issued). OnFinalDungeonCompleted fires as the rewards drop (progress
-- records off it).
local EXIT_PROMPT_DELAY = 3
local EXIT_PORTAL_MODEL_NAME = "ExitPortal"

local RUN_TRANSITION_FADE_SECONDS = 0.6
local RUN_TRANSITION_BLACK_HOLD_SECONDS = 1.4 -- fully black before teardown starts

local GENERATE_CHARACTER_WAIT_SECONDS = 5 -- bounded wait for characterless players

--[ Properties ]--

RunFlowService._transitioning = false
-- Players frozen (HRP anchored) for the map swap; released at their teleport.
RunFlowService._transitionFrozen = {} :: { [Player]: true }
-- THE CROSSROADS (2026-12-14, Docs/Extraction.md): open between a non-final
-- floor boss's rewards and ResolveCrossroads. Players who pressed Descend
-- (the pad counts the ones standing on it).
RunFlowService._crossroadsOpen = false
RunFlowService._descending = {} :: { [Player]: boolean }
-- The boss room's exit portal is open (any floor): extracting is allowed.
RunFlowService._exitOpen = false

--[ Public Functions ]--

-- Generates one floor and wires it into the run: the mob plan, the
-- placement (DungeonGenerator), the Boss room's exit portal, the active-
-- dungeon flip, cursor / gate / encounter resets, the first next-gate marker,
-- a bounded wait for characterless players, then OnDungeonGenerated and
-- OnFloorReady. Yields.
function RunFlowService.GenerateDungeon(
	self: typeof(RunFlowService),
	dungeonId: string,
	difficulty: string,
	seed: number?,
	originCFrame: CFrame?
): Dungeon
	-- The mob pool is per dungeon (its GameAssets.Mobs folder).
	if MobSpawnService then
		MobSpawnService:BuildMobPlanForDungeon(dungeonId, difficulty)
	end

	-- The floor's prefab set is GameAssets.DungeonRooms.<assetFolder>
	-- .Dungeon<floor> (DungeonGenerator reads DungeonService:GetFloor()).
	local dungeon = DungeonGenerator:Generate({
		dungeonId = dungeonId,
		difficulty = difficulty,
		seed = seed,
		originCFrame = originCFrame,
	})
	-- Boss rooms: EVERY floor's buried ExitPortal is the way home since
	-- 2026-12-14 (the extraction run), its prompt off until it has risen
	-- after the boss's rewards (_raiseExitPortal).
	local run = DungeonService:GetRun()
	local deepest = DungeonService:GetFloor() >= self:_deepestFloor(dungeonId)
	for _, room in dungeon.rooms do
		if room.roomType == RoomTypes.Boss then
			self:_prepareExitPortal(room)
			if deepest then
				self:_wallUpExitGate(room)
			end
		end
	end

	DungeonService:SetActiveDungeon(dungeon)

	-- The crossroads resets with the floor; the floor tracker reads these.
	self._crossroadsOpen = false
	self._exitOpen = false
	table.clear(self._descending)
	for _, player in Players:GetPlayers() do
		player:SetAttribute(Attributes.CrossroadsChoice, nil)
	end
	-- A tower run shows its own floor (Attributes.TowerFloor, TowerService),
	-- so the layer card stays down.
	local tower = run ~= nil and run.tower ~= nil
	workspace:SetAttribute(Attributes.RunFloor, if tower then nil elseif run then DungeonService:GetFloor() else 1)
	workspace:SetAttribute(
		Attributes.RunFloorCount,
		if tower then nil elseif run then DungeonService:GetFloorCount() else 1
	)
	workspace:SetAttribute(Attributes.RunNextFloorLevel, nil)

	DungeonService:ResetPlayerCursors()
	GateService:ResetForFloor()

	-- Tear down any active encounter / lobby (e.g. dungeon was regenerated
	-- mid-countdown) so the pad and HUD don't outlive the old run.
	if EncounterService then
		EncounterService:CleanupAll()
	end

	-- Stale marker from the previous run, if any, then place a fresh one on
	-- the first gate (Start room's ExitGate).
	DungeonService:DestroyNextGateMarker()
	DungeonService:UpdateNextGateMarker()

	-- Wait (BOUNDED) for characterless players. Unbounded, a mid-run
	-- regeneration would block forever on someone stuck respawning.
	for _, player in pairs(Players:GetPlayers()) do
		if not player.Character then
			local waited = 0
			while not player.Character and player.Parent and waited < GENERATE_CHARACTER_WAIT_SECONDS do
				waited += task.wait(0.1)
			end
		end
	end

	DungeonService.Signals.OnDungeonGenerated:Fire(dungeon)
	DungeonService.Signals.OnFloorReady:Fire(dungeon)

	return dungeon
end

-- Starts a fresh RUN over `sequence` (dungeon ids, in order) at
-- `difficulty` for every dungeon in it. A normal run is ONE
-- dungeon repeated once per FLOOR (DifficultyData `floors`: Easy 1,
-- Normal 2, Hard / Nightmare 3) -- consecutive equal ids are that
-- dungeon's floors (DungeonService.GetFloor); a chain of different
-- dungeons would be the Keystone Trial. Called by the auto-start below.
function RunFlowService.StartRun(
	self: typeof(RunFlowService),
	sequence: { string },
	difficulty: string,
	originCFrame: CFrame?
): Dungeon
	assert(#sequence > 0, "[RunFlowService] StartRun needs at least one dungeon")
	local run: Run = {
		sequence = table.clone(sequence),
		index = 1,
		difficulty = difficulty,
		exited = {},
		extracted = {},
		originCFrame = originCFrame,
	}
	DungeonService:SetRun(run)
	DungeonService.Signals.OnRunStarted:Fire(run)
	return self:GenerateDungeon(sequence[1], difficulty, nil, originCFrame)
end

-- Starts an ENDLESS TOWER run of `dungeonId` (TowerData, 2026-12-27): its
-- first stage, at the first rung of the tower's ladder. AdvanceRun
-- generates every stage after it; TowerService runs the floors inside one.
function RunFlowService.StartTowerRun(self: typeof(RunFlowService), dungeonId: string, originCFrame: CFrame?): Dungeon
	local step = TowerData.StepFor(1)
	local run: Run = {
		sequence = { dungeonId },
		index = 1,
		difficulty = step.difficulty,
		exited = {},
		extracted = {},
		originCFrame = originCFrame,
		tower = { stage = 1, wave = 0, contentFloor = step.floor },
	}
	DungeonService:SetRun(run)
	DungeonService.Signals.OnRunStarted:Fire(run)
	return self:GenerateDungeon(dungeonId, step.difficulty, nil, originCFrame)
end

-- Destroys everything the current dungeon put in the world so the next one
-- can generate into a clean map. Order matters: encounters / lobbies first
-- (their pads + HUD), mobs + queues (room-id-keyed state MUST go before
-- new rooms take those ids), machines, markers, then the room models --
-- Walls live in a shared, cached folder, so its CHILDREN are cleared and
-- the folder itself kept.
function RunFlowService._teardownDungeon(_self: typeof(RunFlowService)): Dungeon?
	local dungeon = DungeonService:GetActiveDungeon()
	-- The lifecycle edge FIRST, while the world is still intact: every
	-- per-floor system (encounters, chests, the Coffin, fog) resets off it.
	if dungeon then
		DungeonService.Signals.OnFloorTeardown:Fire(dungeon)
	end
	DungeonService:SetActiveDungeon(nil) -- staleness token for every in-flight thread

	DungeonService:DestroyNextGateMarker()
	if MobSpawnService then
		MobSpawnService:ResetForNewDungeon()
	end

	local map = workspace.IgnoreInstances:FindFirstChild("Map")
	local machines = map and map:FindFirstChild("RelicMachines")
	if machines then
		for _, machine in machines:GetChildren() do
			machine:Destroy()
		end
	end
	local markers = workspace.IgnoreInstances:FindFirstChild("MapMarkers")
	if markers then
		for _, marker in markers:GetChildren() do
			marker:Destroy()
		end
	end

	-- The room models, the walls and the relocated chunk buildings.
	DungeonGenerator:DestroyFloor()

	GateService:ResetForFloor()
	DungeonService:ResetPlayerCursors()

	return dungeon
end

-- Vote passed (or nobody left to vote against it): fade everyone to black,
-- swap the map, land everyone alive in the next dungeon. Idempotent while a
-- transition is already running.
function RunFlowService.AdvanceRun(self: typeof(RunFlowService))
	local run = DungeonService:GetRun()
	if not run or self._transitioning then
		return
	end
	-- A tower run always has a next stage: the same dungeon again.
	local tower = run.tower
	if not tower and run.index >= #run.sequence then
		return -- final dungeon: nothing to advance to
	end
	self._transitioning = true

	local fromDungeon = DungeonService:GetActiveDungeon()
	local nextId = if tower then run.sequence[run.index] else run.sequence[run.index + 1]
	DungeonService.Signals.OnRunAdvancing:Fire(fromDungeon, nextId)

	task.spawn(function()
		-- Not to a player who extracted: their summary is up, and they
		-- never land on the next floor.
		for _, player in Players:GetPlayers() do
			if not DungeonService:IsPlayerExtracted(player) then
				DungeonNetwork.RunTransition.Fire(player, { Phase = "in", Duration = RUN_TRANSITION_FADE_SECONDS })
			end
		end
		task.wait(RUN_TRANSITION_FADE_SECONDS + RUN_TRANSITION_BLACK_HOLD_SECONDS)

		-- The floor is about to vanish under everyone: freeze alive players in
		-- place (released when their landing teleports them onto the new start).
		table.clear(self._transitionFrozen)
		for _, player in Players:GetPlayers() do
			local character = player.Character
			local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
			if hrp and not hrp.Anchored then
				hrp.Anchored = true
				self._transitionFrozen[player] = true
			end
		end

		self:_teardownDungeon()
		if tower then
			-- The next stage and its rung (the tier may change with it).
			tower.stage += 1
			tower.wave = 0
			local step = TowerData.StepFor(tower.stage)
			tower.contentFloor = step.floor
			run.difficulty = step.difficulty
		else
			run.index += 1
		end

		local ok, err = pcall(function()
			self:GenerateDungeon(nextId, run.difficulty, nil, run.originCFrame)
		end)
		if not ok then
			warn("[RunFlowService] Next-dungeon generation failed: " .. tostring(err))
			-- The old floor is gone and no new one is coming: without this
			-- every alive player would sit HRP-anchored behind a black screen
			-- with no landing to release them. Let everyone go and lift the
			-- fade, whatever their state.
			for _, player in Players:GetPlayers() do
				self:ReleaseTransitionFreeze(player)
				DungeonNetwork.RunTransition.Fire(player, { Phase = "out", Duration = RUN_TRANSITION_FADE_SECONDS })
			end
			self._transitioning = false
			return
		end
		-- Alive players: the landing sequence (OnDungeonGenerated ->
		-- _runPlayerLanding -> OnLandingStart) fades their screen back in.
		-- Players who WON'T land (dead -> keep spectating; extracted) get an
		-- explicit release, or they'd sit on black forever.
		for _, player in Players:GetPlayers() do
			local character = player.Character
			local humanoid = character and character:FindFirstChildOfClass("Humanoid")
			local dead = not humanoid
				or humanoid.Health <= 0
				or (character and character:GetAttribute(Attributes.Death) == true)
			-- An extracted player stays frozen (their floor is gone and
			-- they are on their way out; in Studio they simply stay put).
			if DungeonService:IsPlayerExtracted(player) and not DungeonService:IsPlayerExited(player) then
				continue
			end
			if dead or DungeonService:IsPlayerExited(player) then
				self:ReleaseTransitionFreeze(player)
				DungeonNetwork.RunTransition.Fire(player, { Phase = "out", Duration = RUN_TRANSITION_FADE_SECONDS })
			end
		end
		self._transitioning = false
	end)
end

-- /tutorial (2026-12-23): throws the run away and starts a fresh one over
-- `sequence` at `difficulty`, the way AdvanceRun swaps a floor: fade,
-- freeze, tear down, then `prepare` (TutorialService:ForceRun) and the new
-- run; the landing puts everyone alive on its start. False while a floor
-- change is already under way.
function RunFlowService.RestartRun(
	self: typeof(RunFlowService),
	sequence: { string },
	difficulty: string,
	prepare: (() -> ())?
): boolean
	if self._transitioning then
		return false
	end
	self._transitioning = true
	task.spawn(function()
		for _, player in Players:GetPlayers() do
			DungeonNetwork.RunTransition.Fire(player, { Phase = "in", Duration = RUN_TRANSITION_FADE_SECONDS })
		end
		task.wait(RUN_TRANSITION_FADE_SECONDS + RUN_TRANSITION_BLACK_HOLD_SECONDS)

		table.clear(self._transitionFrozen)
		for _, player in Players:GetPlayers() do
			local character = player.Character
			local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
			if hrp and not hrp.Anchored then
				hrp.Anchored = true
				self._transitionFrozen[player] = true
			end
		end

		self:_teardownDungeon()
		local ok, err = pcall(function()
			if prepare then
				prepare()
			end
			self:StartRun(sequence, difficulty, workspace.IgnoreInstances.DungeonSpawnPoint.CFrame)
		end)
		if not ok then
			warn("[RunFlowService] Run restart failed: " .. tostring(err))
		end
		-- Players who won't land (dead, or nothing generated) are let go and
		-- their screen faded back in; the landing does it for the rest.
		for _, player in Players:GetPlayers() do
			local character = player.Character
			local humanoid = character and character:FindFirstChildOfClass("Humanoid")
			local dead = not humanoid
				or humanoid.Health <= 0
				or (character and character:GetAttribute(Attributes.Death) == true)
			if not ok or dead then
				self:ReleaseTransitionFreeze(player)
				DungeonNetwork.RunTransition.Fire(player, { Phase = "out", Duration = RUN_TRANSITION_FADE_SECONDS })
			end
		end
		self._transitioning = false
	end)
	return true
end

-- Un-anchors a player frozen for the map swap (see AdvanceRun). Public: the
-- landing releases each player as it teleports them onto the new start.
function RunFlowService.ReleaseTransitionFreeze(self: typeof(RunFlowService), player: Player)
	if not self._transitionFrozen[player] then
		return
	end
	self._transitionFrozen[player] = nil
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if hrp then
		hrp.Anchored = false
	end
end

--[ Exit gate ]--

-- At generation: the Boss room's buried ExitPortal is anchored and its
-- prompt (the custom-renderer one authored on it) is turned off and
-- relabelled. A missing model warns: that floor has no way home.
function RunFlowService._prepareExitPortal(_self: typeof(RunFlowService), room: Room)
	local portal = room.model and room.model:FindFirstChild(EXIT_PORTAL_MODEL_NAME)
	if not portal or not portal:IsA("Model") then
		warn(
			("[RunFlowService] Boss room %s has no '%s' model -- no way home"):format(
				tostring(room.model and room.model.Name),
				EXIT_PORTAL_MODEL_NAME
			)
		)
		return
	end
	for _, part in portal:GetDescendants() do
		if part:IsA("BasePart") then
			part.Anchored = true
		end
	end
	local prompt = portal:FindFirstChildWhichIsA("ProximityPrompt", true)
	if prompt then
		prompt.ObjectText = EXIT_PROMPT_OBJECT_TEXT
		prompt.ActionText = EXIT_PROMPT_ACTION_TEXT
		prompt.KeyboardKeyCode = PROMPT_KEY
		prompt.Enabled = false
	else
		warn(("[RunFlowService] Boss room %s: ExitPortal has no ProximityPrompt"):format(room.model.Name))
	end
end

-- How many floors `dungeonId` has (DungeonData `floors`; 3 when unread):
-- only Hard reaches the last of them.
function RunFlowService._deepestFloor(_self: typeof(RunFlowService), dungeonId: string): number
	local config = DungeonData[dungeonId]
	local floors = config and config.floors
	return if type(floors) == "table" and #floors > 0 then #floors else 3
end

-- The dungeon's deepest floor has no way on: the boss room's ExitGate
-- loses its chained rig (the LockedExitGate tag, DungeonGateController),
-- its textures and its sounds, takes the look of the wall beside it and
-- is renamed, so nothing that dresses or looks up an ExitGate (the wind,
-- the next-gate marker, the gate FX) finds it. It still blocks the doorway.
function RunFlowService._wallUpExitGate(_self: typeof(RunFlowService), room: Room)
	local gate = room.model and room.model:FindFirstChild(EXIT_GATE_NAME)
	if not gate or not gate:IsA("BasePart") then
		return
	end
	CollectionService:RemoveTag(gate, TagList.LockedExitGate)
	for _, child in gate:GetChildren() do
		child:Destroy()
	end
	local wall = room.model:FindFirstChild(WALL_PART_NAME)
	if wall and wall:IsA("BasePart") then
		gate.Color = wall.Color
		gate.Material = wall.Material
	end
	gate.Name = WALLED_GATE_NAME
end

-- A run's last floor that is not the dungeon's deepest: the boss room's
-- onward gate stays chained, with an "Inspect" prompt that tells why
-- (see SEALED_SIGN_NAME). Once per room.
function RunFlowService._signSealedGate(_self: typeof(RunFlowService), room: Room)
	local roomModel = room.model
	local gate = roomModel and roomModel:FindFirstChild(EXIT_GATE_NAME)
	if not roomModel or not gate or not gate:IsA("BasePart") or roomModel:FindFirstChild(SEALED_SIGN_NAME) then
		return
	end
	local anchor = Instance.new("Model")
	anchor.Name = SEALED_SIGN_NAME
	anchor:SetAttribute("DialogueGraph", SEALED_DIALOGUE_GRAPH)
	local part = Instance.new("Part")
	part.Name = "HumanoidRootPart"
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.Transparency = 1
	part.Size = Vector3.new(1, 1, 1)
	part.CFrame = gate.CFrame
	part.Parent = anchor
	anchor.PrimaryPart = part
	local prompt = Instance.new("ProximityPrompt")
	prompt.Style = Enum.ProximityPromptStyle.Custom
	-- The custom renderer's look, the exit portal's (CustomProximityPrompts).
	prompt:SetAttribute("Style", SEALED_PROMPT_STYLE)
	prompt.ActionText = "Inspect"
	prompt.ObjectText = SEALED_SIGN_NAME
	prompt.KeyboardKeyCode = PROMPT_KEY
	prompt.HoldDuration = 0
	-- Measured from the gate's middle: half its width and a step more.
	prompt.MaxActivationDistance = math.max(gate.Size.X, gate.Size.Z) * 0.5 + SEALED_PROMPT_REACH
	prompt.RequiresLineOfSight = false
	prompt.Parent = part
	-- (The NPC component names the prompt after the model, the same.)
	anchor.Parent = roomModel
	CollectionService:AddTag(anchor, TagList.NPC)
end

-- The run's LAST floor boss is down: the ExitPortal rises out of the floor
-- by its own height, the extraction theme starts (MusicService,
-- OnExitPortalRising), and once it is up its prompt turns on. Triggering
-- it (a deliberate interaction, never a touch) fires OnPlayerExtracted and
-- sends that player to the lobby place.
function RunFlowService._raiseExitPortal(self: typeof(RunFlowService), room: Room)
	local portal = room.model and room.model:FindFirstChild(EXIT_PORTAL_MODEL_NAME)
	local prompt = portal and portal:FindFirstChildWhichIsA("ProximityPrompt", true)
	if not portal or not portal:IsA("Model") or not prompt then
		warn("[RunFlowService] _raiseExitPortal: the boss room has no ExitPortal with a prompt")
		return
	end
	local startCFrame = portal:GetPivot()
	local targetCFrame = startCFrame + Vector3.new(0, portal:GetExtentsSize().Y, 0)
	DungeonService.Signals.OnExitPortalRising:Fire(portal)

	local cameraShake = Blitz.OptionalService("CameraShakeService")
	if cameraShake then
		for _, player in Players:GetPlayers() do
			local character = player.Character
			local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
			if hrp and (hrp.Position - targetCFrame.Position).Magnitude <= EXIT_PORTAL_SHAKE_RADIUS then
				cameraShake:Shake(player, CameraShakePresets.MediumLong)
			end
		end
	end

	prompt.Triggered:Connect(function(player: Player)
		self:_extractPlayer(player)
	end)
	self._exitOpen = true
	-- Models can't be tweened: drive the pivot per frame, Sine InOut, then
	-- turn the prompt on.
	task.spawn(function()
		local startedAt = os.clock()
		while portal.Parent do
			local t = math.clamp((os.clock() - startedAt) / EXIT_PORTAL_RISE_SECONDS, 0, 1)
			local alpha = TweenService:GetValue(t, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut)
			portal:PivotTo(startCFrame:Lerp(targetCFrame, alpha))
			if t >= 1 then
				break
			end
			task.wait()
		end
		if prompt.Parent then
			prompt.Enabled = true
		end
	end)
end

--[ The crossroads ]--

local function isAlive(player: Player): boolean
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	return character ~= nil
		and humanoid ~= nil
		and humanoid.Health > 0
		and character:GetAttribute(Attributes.Death) ~= true
end

-- The crossroads' remote (the panel that sent it was removed 2026-12-14;
-- the portal's prompt and the pad are the choice now): Descend (true) counts
-- as standing on the pad; Extract (false) takes the portal now.
function RunFlowService.Choose(self: typeof(RunFlowService), player: Player, descend: boolean)
	if descend then
		if self._crossroadsOpen and not DungeonService:IsPlayerExtracted(player) then
			self._descending[player] = true
		end
	elseif self._exitOpen then
		-- _exitOpen is the LAST floor's portal alone since 2026-12-25: there
		-- is no leaving with the loot before it.
		self._descending[player] = nil
		self:_extractPlayer(player)
	end
end

function RunFlowService.IsDescending(self: typeof(RunFlowService), player: Player): boolean
	return self._descending[player] == true
end

-- Mirrors the party's choices onto their Players (Attributes
-- .CrossroadsChoice) for the panel. `onPad` is who is going down (the pad
-- or the button).
function RunFlowService.SyncCrossroads(_self: typeof(RunFlowService), onPad: { Player })
	local going: { [Player]: boolean } = {}
	for _, player in onPad do
		going[player] = true
	end
	for _, player in Players:GetPlayers() do
		local choice = if DungeonService:IsPlayerExtracted(player)
			then "Extract"
			elseif going[player] then "Descend"
			else nil
		if player:GetAttribute(Attributes.CrossroadsChoice) ~= choice then
			player:SetAttribute(Attributes.CrossroadsChoice, choice)
		end
	end
end

-- The crossroads timer ran out (or everyone still here stood on the pad):
-- everyone alive who has not extracted GOES DOWN, on the pad or not (the
-- user's call, 2026-12-14: undecided = descend with the party; it was
-- extract before). The exit portal's prompt is the only way out.
function RunFlowService.ResolveCrossroads(self: typeof(RunFlowService), onPad: { Player })
	if not self._crossroadsOpen then
		return
	end
	self._crossroadsOpen = false
	local run = DungeonService:GetRun()
	local going: { [Player]: boolean } = {}
	for _, player in onPad do
		going[player] = true
	end
	local descenders = 0
	for _, player in Players:GetPlayers() do
		if DungeonService:IsPlayerExtracted(player) or not isAlive(player) then
			continue
		end
		descenders += 1
		-- The descend share per floor (2026-12-14); the label says whether
		-- they chose it (the pad) or were swept along.
		local analytics = Blitz.OptionalService("AnalyticsService")
		if analytics then
			local chose = going[player] or self._descending[player]
			analytics:Custom(
				player,
				"Descended",
				DungeonService:GetFloor() + 1,
				{ run and run.difficulty or "", if chose then "Pad" else "Timer" }
			)
		end
	end
	table.clear(self._descending)
	if descenders > 0 then
		self:AdvanceRun()
	end
end

function RunFlowService._extractPlayer(_self: typeof(RunFlowService), player: Player)
	local run = DungeonService:GetRun()
	if not run or run.exited[player] then
		return
	end
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not character or not humanoid or humanoid.Health <= 0 or character:GetAttribute(Attributes.Death) == true then
		return
	end
	-- Bank / record hook FIRST, then the teleport (the player is still fully
	-- present with their escrow when listeners run) -- and ONCE: the
	-- prompt can be triggered again during the sweep, or after a teleport
	-- that failed and left the player here (see Run.extracted).
	if not run.extracted[player] then
		run.extracted[player] = true
		DungeonService.Signals.OnPlayerExtracted:Fire(player, DungeonService:GetActiveDungeon())
	end

	-- The end-of-run summary first (2026-11-08): it banks the run and shows
	-- what was earned; its Continue comes back here for the teleport.
	local summaries = Blitz.OptionalService("RunSummaryService")
	if summaries and not summaries:HasClosed(player) then
		if not summaries:IsOpen(player) then
			summaries:Open(player, true, function()
				RunFlowService:_extractPlayer(player)
			end)
		end
		return
	end

	-- Only a player who is ACTUALLY leaving counts as exited. If the teleport
	-- can't be issued (Studio; a place-teleport failure) they're still here --
	-- leaving them flagged would drop them from the vote AND the next
	-- landing, stranding them on the torn-down map.
	-- LifeService is a consumer of DungeonService: resolved at call time.
	local LifeService = Blitz.OptionalService("LifeService")
	local leaving = LifeService ~= nil and LifeService:TeleportPlayerToLobby(player) == true
	if leaving then
		run.exited[player] = true
	else
		warn(
			("[RunFlowService] %s touched the ExitPortal but could not be teleported -- staying in the run"):format(
				player.Name
			)
		)
	end
end

-- Boss rewards have dropped (EncounterService outro done). Final floor:
-- the run is cleared, the hook fires and the ExitGate's prompt home turns
-- on after a beat. Otherwise: the Descend pad after a beat.
function RunFlowService._onBossRewardsDropped(self: typeof(RunFlowService), room: Room?)
	local run = DungeonService:GetRun()
	local dungeon = DungeonService:GetActiveDungeon()
	if not run or not dungeon or not room or not room.model then
		return
	end

	local isFinal = DungeonService:IsFinalDungeon()
	if isFinal then
		-- The run is WON here (design call, 2026-10: no extraction). From
		-- this point a death banks the escrow instead of discarding it
		-- (RunEscrowService); the gate's prompt that follows is the way home.
		DungeonService:MarkRunCleared()
		DungeonService:DestroyNextGateMarker()
		DungeonService.Signals.OnFinalDungeonCompleted:Fire(dungeon, run)
	end

	task.delay(EXIT_PROMPT_DELAY, function()
		if DungeonService:GetActiveDungeon() ~= dungeon then
			return
		end
		-- Only the LAST floor's portal rises, the way home (2026-12-25, the
		-- user's call; every floor's from 2026-12-14). On the others it
		-- stays buried: players stand on the Descend pad.
		if isFinal then
			self:_raiseExitPortal(room)
		end
		-- The last floor of an Easy or Normal run: its gate stays sealed.
		if isFinal and DungeonService:GetFloor() < self:_deepestFloor(dungeon.id) then
			self:_signSealedGate(room)
		end
		if not isFinal and EncounterService then
			-- Not the last floor: the way down (the crossroads until
			-- 2026-12-25, when the portal stopped being a way home here).
			-- Standing on the Descend pad counts; the timer takes everyone
			-- alive. The gate's chains
			-- fade: it is not the way on.
			GateService:MarkBossGatePassed(room)
			local gate = room.model:FindFirstChild(EXIT_GATE_NAME)
			local gateCFrame = (gate and gate:IsA("BasePart") and gate.CFrame) or room.model:GetPivot()
			self._crossroadsOpen = true
			workspace:SetAttribute(Attributes.RunNextFloorLevel, self:_nextFloorLevel(dungeon, run))
			EncounterService:StartNextDungeonVote(room, gateCFrame)
		end
	end)
end

-- The Level the run's NEXT floor is tuned for: the tier's floor ladder
-- (DifficultyData.RecommendedFor) plus this dungeon's level offset (its
-- levelRange over the tier's). The crossroads countdown shows it.
function RunFlowService._nextFloorLevel(_self: typeof(RunFlowService), dungeon: any, run: any): number
	local difficulty = dungeon.difficulty or run.difficulty
	local nextFloor = DungeonService:GetFloor() + 1
	-- A tower stage: the next stage's rung.
	if run.tower then
		local step = TowerData.StepFor(run.tower.stage + 1)
		difficulty = step.difficulty
		nextFloor = step.floor
	end
	local tier = DifficultyData.Tiers[difficulty]
	local config = DungeonData[dungeon.id]
	local difficultyConfig = config and config.difficulties and config.difficulties[difficulty]
	local offset = if tier
			and difficultyConfig
			and difficultyConfig.levelRange
		then difficultyConfig.levelRange.min - tier.levelRange.min
		else 0
	return DifficultyData.RecommendedFor(difficulty, nextFloor, offset).level
end

--[ Run request ]--

-- What the arriving party asked for: the hub queue's teleport data
-- ({ Difficulty, partyLeaderUserId }), read off the FIRST player
-- to arrive (yields until someone does). Returns the request and the
-- leader whose unlocks bound it (the first arrival when the leader is not
-- here yet or none was named).
function RunFlowService._readRunRequest(_self: typeof(RunFlowService)): (string, Player, boolean, boolean)
	local first = Players:GetPlayers()[1] or Players.PlayerAdded:Wait()
	local difficulty = DEFAULT_DIFFICULTY
	local leader = first
	local unclamped = false
	-- The Endless Tower rides the Difficulty field as its own key
	-- (TowerData.KEY).
	local tower = false
	local joinData = first:GetJoinData()
	local data = if type(joinData) == "table" then joinData.TeleportData else nil
	if type(data) == "table" then
		if DifficultyData.IsValid(data.Difficulty) then
			difficulty = data.Difficulty
		elseif TowerData.IsKey(data.Difficulty) then
			tower = true
		end
		if type(data.partyLeaderUserId) == "number" then
			leader = Players:GetPlayerByUserId(data.partyLeaderUserId) or leader
		end
		-- The lobby's /tp asks for its difficulty as-is (see below).
		unclamped = data.Unclamped == true
	end
	return difficulty, leader, unclamped, tower
end

-- Whether this server runs the ENDLESS TOWER (TowerData): the arriving
-- party asked for it and its leader has the Level. TeleportData is
-- client-settable, so the Level is checked again here; a leader whose
-- Level cannot be read in time is let in (the lobby checked it). Studio:
-- the DebugTower workspace attribute alone decides.
function RunFlowService._resolveTower(self: typeof(RunFlowService)): boolean
	if RunService:IsStudio() then
		return workspace:GetAttribute(DEBUG_TOWER_ATTRIBUTE) == true
	end
	local _, leader, _, tower = self:_readRunRequest()
	if not tower then
		return false
	end
	local progressService = Blitz.OptionalService("DungeonProgressService")
	local profile = progressService and progressService:WaitForProfile(leader, LEADER_PROFILE_WAIT_SECONDS)
	local playerLevel = profile and tonumber(profile.Level)
	if playerLevel and playerLevel < TowerData.MIN_PLAYER_LEVEL then
		warn(
			("[RunFlowService] %s asked for the tower at Level %d (needs %d) -- starting a normal run"):format(
				leader.Name,
				playerLevel,
				TowerData.MIN_PLAYER_LEVEL
			)
		)
		return false
	end
	return true
end

-- The difficulty this run plays: the request, clamped DOWN to the highest
-- rank the leader may start in this dungeon: their clears OR their level
-- (dungeonProgress.getPlayableRank, 2026-12-15). The party plays the
-- leader's pick.
-- Studio uses the DebugDifficulty workspace attribute (/difficulty), or
-- else the highest rank the leader may start (2026-12-20, the user's call:
-- a Level 1 tester got Hard, tuned for Level 9).
function RunFlowService._resolveRunDifficulty(self: typeof(RunFlowService), dungeonId: string): string
	local requested, leader, unclamped = self:_readRunRequest()

	if RunService:IsStudio() then
		local debugDifficulty = workspace:GetAttribute(DEBUG_DIFFICULTY_ATTRIBUTE)
		if DifficultyData.IsValid(debugDifficulty) then
			return debugDifficulty
		end
		-- No DebugDifficulty attribute: the top of the leader's ladder, as a
		-- live queue would allow it.
		return self:_clampToLeader(
			dungeonId,
			DifficultyData.Order[#DifficultyData.Order],
			leader,
			DifficultyData.Order[1]
		)
	end

	-- The lobby's /tp: exactly the requested difficulty, no unlock or level
	-- clamp. TeleportData is client-settable, so the flag only counts for a
	-- leader the command gate allows (ChatCommandsService.IsAuthorized);
	-- anyone else is clamped as usual.
	if unclamped then
		local commands = Blitz.OptionalService("ChatCommandsService")
		if commands and commands:IsAuthorized(leader) then
			Log.debug(("[RunFlowService] /tp run: %s unclamped for %s"):format(requested, leader.Name))
			return requested
		end
		warn(("[RunFlowService] Ignoring Unclamped from %s (not authorised)"):format(leader.Name))
	end

	return self:_clampToLeader(dungeonId, requested, leader)
end

-- `requested`, clamped DOWN to the highest rank `leader` may start: their
-- level (`dungeonId` is kept for the callers). When it can't be read in
-- time the run starts `unknown` (default: `requested`, unchecked).
function RunFlowService._clampToLeader(
	_self: typeof(RunFlowService),
	_dungeonId: string,
	requested: string,
	leader: Player,
	unknown: string?
): string
	local rank = DifficultyData.Rank(requested) or 1
	-- THE LEVEL GATE ONLY (2026-12-23, the user's call; the leader's clears
	-- OR level from 2026-12-15, both before). Waits for the leader's
	-- profile like the clears read did (DungeonProgressService).
	local progressService = Blitz.OptionalService("DungeonProgressService")
	local profile = progressService and progressService:WaitForProfile(leader, LEADER_PROFILE_WAIT_SECONDS)
	local playerLevel = profile and tonumber(profile.Level)
	if playerLevel == nil then
		local fallback = unknown or requested
		warn(
			("[RunFlowService] Could not read %s's level in time -- starting %s unchecked"):format(
				leader.Name,
				fallback
			)
		)
		return fallback
	end
	local allowed = DifficultyData.HighestRankForPlayerLevel(playerLevel)
	if rank > allowed then
		Log.debug(
			("[RunFlowService] Requested rank %d clamped to %d: %s is Level %d"):format(
				rank,
				allowed,
				leader.Name,
				playerLevel
			)
		)
		rank = allowed
	end
	return DifficultyData.FromRank(rank)
end

-- Starts the run this server was opened for: the Endless Tower when the
-- party asked for it, otherwise the place's dungeon at their difficulty.
-- Yields (the first arrival, the leader's profile, the generation).
function RunFlowService._autoStart(self: typeof(RunFlowService))
	local dungeonId = getPlaceDungeonId()
	local origin = workspace.IgnoreInstances.DungeonSpawnPoint.CFrame
	-- The Endless Tower (TowerData): its own run, no difficulty.
	if self:_resolveTower() then
		Log.debug(("[RunFlowService] Starting the Endless Tower in %s"):format(dungeonId))
		self:StartTowerRun(dungeonId, origin)
		return
	end
	local difficulty = self:_resolveRunDifficulty(dungeonId)
	local floors = DifficultyData.Resolve(difficulty).floors or 1
	-- The first-run tutorial is one floor: its boss's way on stays
	-- sealed and Extract is the way out (TutorialService).
	local tutorial = Blitz.OptionalService("TutorialService")
	if tutorial and tutorial:ResolveRun() then
		floors = 1
	end
	local sequence = table.create(floors, dungeonId)
	Log.debug(("[RunFlowService] Starting %s on %s, %d floor(s)"):format(dungeonId, difficulty, floors))
	self:StartRun(sequence, difficulty, origin)
end

--[ Initializers ]--

function RunFlowService.Start(self: typeof(RunFlowService))
	-- Run loop: the boss's rewards have dropped -> the exit gate's prompt
	-- (final floor) or the vote.
	EncounterService.OnEncounterOutroFinished:Connect(function(kind: string, room: EncounterRoom?, _mob: Model?)
		if kind == RoomTypes.Boss then
			self:_onBossRewardsDropped(room :: Room?)
		end
	end)

	Players.PlayerRemoving:Connect(function(player: Player)
		self._transitionFrozen[player] = nil
		self._descending[player] = nil
	end)

	DungeonNetwork.CrossroadsChoose.On(function(player: Player, descend: boolean)
		self:Choose(player, descend == true)
	end)

	-- Auto-start the RUN: the dungeon this place hosts, at the difficulty
	-- the party arrived with (which waits for the first arrival). Fail-soft
	-- so a missing prefab folder doesn't crash boot.
	task.delay(AUTO_GENERATE_DELAY, function()
		local ok, err = pcall(function()
			self:_autoStart()
		end)
		if not ok then
			warn("[RunFlowService] Auto-generation failed: " .. tostring(err))
		end
	end)
end

return RunFlowService
