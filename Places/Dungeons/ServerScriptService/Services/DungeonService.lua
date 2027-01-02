--!strict
--[[
     Author(s):
     Module: DungeonService.lua
     Description: The dungeon's OWNER and facade. Holds the run + floor data
                  (the Dungeon / Run tables, the player room cursors, the
                  next-gate marker), the Signals every other system listens
                  to, and a forwarding function for every public call
                  consumers make -- so nothing outside this cluster needs to
                  know about the split below.

                  The behaviour lives in four sub-services, each of which
                  requires THIS module (never the other way round):
                    * DungeonGenerator  pure placement: prefab pools, weighted
                                        event picking, geometry / backtracking,
                                        chunk building relocation.
                    * GateService       the Dungeon Gate cycle + the Event room
                                        exit hold; the single owner of gate
                                        state.
                    * LandingService    the join / transition landing cinematic.
                    * RunFlowService    the run loop: StartRun / AdvanceRun,
                                        floor teardown + generation, the exit
                                        portal + extraction, the final-dungeon
                                        hook.
                  Consumers reach this module through Blitz.OptionalService
                  ("DungeonService") at call time or through its Signals; the
                  forwarders below resolve their sub-service the same way, so
                  the service graph stays acyclic.

                  OnRoomEntered is exposed for external systems to consume;
                  SetPlayerRoom fires it when a player's cursor moves.

     Prefab contract -- see DungeonGenerator.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

--[ Exports & Types & Defaults ]--

local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local Planner = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.Planner)
local Difficulty = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Difficulty)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local TowerData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TowerData)

-- A placed room (see _makeRoom). Everything stamped on it later --
-- branch, combatSegmentIndex, exitPortal, buildings -- is optional here.
export type Room = {
	id: number,
	roomType: string,
	segmentId: number,
	chunkIndex: number,
	chunkCount: number,
	isFirstChunk: boolean,
	isLastChunk: boolean,
	model: Model,
	branch: Room?,
	combatSegmentIndex: number?,
	exitPortal: Model?,
	buildings: { Model }?,
}

export type Dungeon = {
	id: string,
	difficulty: string,
	seed: number,
	plan: Planner.RoomPlan,
	startModel: Model,
	rooms: { Room },
	roomsById: { [number]: Room },
}

-- The RUN (see StartRun / AdvanceRun).
export type Run = {
	sequence: { string },
	index: number,
	difficulty: string,
	exited: { [Player]: true },
	-- OnPlayerExtracted has fired for this player: the clear bonus and the
	-- progress record are paid ONCE per run, however many times the
	-- portal prompt is triggered while the sweep plays or after a failed
	-- teleport (QA 2026-10-21, P0 #2). Separate from `exited`, which
	-- only counts a player who actually left.
	extracted: { [Player]: true },
	originCFrame: CFrame?,
	-- Set once the FINAL floor's boss rewards have dropped: the run is
	-- won, and from here a death banks the escrow instead of losing it
	-- (no extraction mechanic -- the portal is just the way home).
	cleared: boolean?,
	-- THE ENDLESS TOWER (TowerData, 2026-12-27): set for a tower run. The
	-- run never ends on its own: `sequence` is the one dungeon id and
	-- `index` stays 1, while `stage` counts the generated floors and
	-- `difficulty` above follows the stage's rung. `contentFloor` is the
	-- rung's floor (what GetFloor returns); `wave` is the tower floor
	-- within the stage (0 before the first lever pull, FLOORS_PER_STAGE
	-- for the boss). RunFlowService writes stage / contentFloor,
	-- TowerService writes wave.
	tower: { stage: number, wave: number, contentFloor: number }?,
}

local DungeonService = {
	Name = "DungeonService",
}

--[ Constants ]--

local EXIT_GATE_NAME = "ExitGate"

local NEXT_GATE_MARKER_NAME = "NextGateMarker"
local OBJECTIVE_MARKER_NAME = "ObjectiveMarker"
local NEXT_GATE_MARKER_IMAGE = "rbxassetid://8239524757" -- urgent / objective icon
local NEXT_GATE_MARKER_COLOR = Color3.fromRGB(255, 170, 0)
local NEXT_GATE_MARKER_SIZE = 0.05

local DUNGEON_DONE_EMIT_STRENGTH = 500

--[ Properties ]--

DungeonService.Signals = {
	OnDungeonGenerated = Signal.new(), -- (dungeon)
	OnDungeonCompleted = Signal.new(), -- (dungeon) — fired when the Boss segment is opened
	OnSegmentCleared = Signal.new(), -- (dungeon, lastChunk) — fired when a non-Boss segment is opened
	OnCombatWaveStarted = Signal.new(), -- (room) — fired when a combat room's mobs spawn via the previous-room gate trigger
	-- (i.e., the player walked into combat and mobs began spawning).
	-- MusicService listens to this to swing the mainTheme volume back
	-- up after the downtime fade from OnSegmentCleared.
	OnRoomEntered = Signal.new(), -- (player, room)

	-- RUN LOOP hooks.
	OnRunStarted = Signal.new(), -- (run) — first dungeon of a run is about to generate
	OnRunAdvancing = Signal.new(), -- (fromDungeon, toDungeonId) — vote passed, transition begins
	OnPlayerExtracted = Signal.new(), -- (player, dungeon) — walked into the ExitPortal (the escrow banks off LifeService.OnPlayerLeavingToLobby)
	OnFinalDungeonCompleted = Signal.new(), -- (dungeon, run) — last dungeon's boss down; nothing else spawns
	OnExitPortalRising = Signal.new(), -- (portal) — extraction portal surfacing (MusicService cues off this)
	-- FLOOR LIFECYCLE. Teardown fires at the START of the floor swap, before any
	-- room model is destroyed, so every per-floor system resets while the world
	-- is still intact; Ready fires once the new floor is fully generated AND
	-- wired (right after OnDungeonGenerated, which stays for its listeners).
	OnFloorTeardown = Signal.new(), -- (dungeon)
	OnFloorReady = Signal.new(), -- (dungeon)
	OnEventHoldEnded = Signal.new(), -- (eventRoom) — an Event room's exit hold ran out: its gate opens, or the
	-- encounter approach beyond it begins. Event rooms never go through OpenSegmentGate, so this is the
	-- only "this room's exit is earned" edge they emit (ExitGateWindService lights the gate off it).
}

DungeonService._activeDungeon = nil :: Dungeon?
-- The RUN: which DungeonSequence entry we're on, the difficulty shared by
-- every dungeon in it, and who has already extracted through a portal (out
-- of the vote's required count, never re-landed).
DungeonService._run = nil :: Run?
DungeonService._playerRoomCursor = {} :: { [Player]: number }
DungeonService._nextGateMarker = nil :: Model?
-- Who is keeping the next-gate marker off the screen, by reason
-- (SetNextGateMarkerHidden), and the marker on an objective that is not a
-- gate (SetObjectiveMarker), which stands in for it while it is up.
DungeonService._nextGateMarkerHidden = {} :: { [string]: boolean }
DungeonService._objectiveMarker = nil :: Model?

--[ Private Functions ]--

-- A sub-service, by name, at CALL time (Blitz.OptionalService). They all
-- mount in this place; a nil here is a boot problem worth a loud error.
local function subService(name: string): any
	local service = Blitz.OptionalService(name)
	assert(service, ("[DungeonService] %s is not mounted"):format(name))
	return service
end

--[ Next-gate marker ]--

function DungeonService._getNextGate(self: typeof(DungeonService)): BasePart?
	local dungeon = self._activeDungeon
	if not dungeon then
		return nil
	end

	-- All players share the cursor mechanically. Read from any one player;
	-- defaults to 0 (Start) if no players are tracked yet.
	local players = Players:GetPlayers()
	local cursor = 0
	if players[1] then
		cursor = self._playerRoomCursor[players[1]] or 0
	end

	if cursor == 0 then
		local startModel = dungeon.startModel
		if startModel then
			local gate = startModel:FindFirstChild(EXIT_GATE_NAME)
			if gate and gate:IsA("BasePart") then
				return gate
			end
		end
		return nil
	end

	-- A tower stage is one arena: past the Start room there is no gate to
	-- point at (the lever and the portal are the way on).
	if self:IsTowerRun() then
		return nil
	end

	local room = dungeon.rooms[cursor]
	if not room or not room.model then
		return nil
	end
	local gate = room.model:FindFirstChild(EXIT_GATE_NAME)
	if gate and gate:IsA("BasePart") then
		return gate
	end
	return nil
end

-- Lazily creates the next-gate marker model (an invisible Part with an
-- "Indicator" Attachment) under workspace.IgnoreInstances.MapMarkers so the
-- LocationMarkerSystem picks it up.
local function newMapMarker(name: string): Model
	local mapMarkers = workspace.IgnoreInstances:FindFirstChild("MapMarkers")
	assert(mapMarkers, "[DungeonService] workspace.IgnoreInstances.MapMarkers is missing")

	local model = Instance.new("Model")
	model.Name = name

	local primary = Instance.new("Part")
	primary.Name = "Marker"
	primary.Size = Vector3.new(1, 1, 1)
	primary.Transparency = 1
	primary.Anchored = true
	primary.CanCollide = false
	primary.CanQuery = false
	primary.CanTouch = false
	primary.Parent = model
	model.PrimaryPart = primary

	local attachment = Instance.new("Attachment")
	attachment.Name = "Indicator"
	attachment:SetAttribute("Image", NEXT_GATE_MARKER_IMAGE)
	attachment:SetAttribute("Color", NEXT_GATE_MARKER_COLOR)
	attachment:SetAttribute("Enabled", true)
	attachment:SetAttribute("IndicatorSize", NEXT_GATE_MARKER_SIZE)
	attachment.Parent = primary

	model.Parent = mapMarkers
	return model
end

function DungeonService._ensureNextGateMarker(self: typeof(DungeonService)): Model
	if self._nextGateMarker and self._nextGateMarker.Parent then
		return self._nextGateMarker
	end
	local model = newMapMarker(NEXT_GATE_MARKER_NAME)
	self._nextGateMarker = model
	return model
end

-- The next-gate marker is drawn only while nobody hides it and no
-- objective marker stands in for it. It keeps its place either way (the
-- tutorial reads it).
function DungeonService._showNextGateMarker(self: typeof(DungeonService))
	local marker = self._nextGateMarker
	local primary = marker and marker.PrimaryPart
	local indicator = primary and primary:FindFirstChild("Indicator")
	if indicator then
		local shown = next(self._nextGateMarkerHidden) == nil and self._objectiveMarker == nil
		indicator:SetAttribute("Enabled", shown)
	end
end

-- Keeps the next-gate marker off the screen for `reason` (the Start
-- barricade's ward, GateService: no marker until the party is in), or
-- lets it back.
function DungeonService.SetNextGateMarkerHidden(self: typeof(DungeonService), reason: string, hidden: boolean)
	if hidden then
		self._nextGateMarkerHidden[reason] = true
	else
		self._nextGateMarkerHidden[reason] = nil
	end
	self:_showNextGateMarker()
end

-- A marker on an objective that is not a gate (the tutorial's vending
-- machine and Arcane Crystal, TutorialService), in the next-gate marker's
-- place while it is up. nil takes it away.
function DungeonService.SetObjectiveMarker(self: typeof(DungeonService), position: Vector3?)
	local marker = self._objectiveMarker
	if not position then
		if marker then
			marker:Destroy()
			self._objectiveMarker = nil
			self:_showNextGateMarker()
		end
		return
	end
	if not (marker and marker.Parent) then
		marker = newMapMarker(OBJECTIVE_MARKER_NAME)
		self._objectiveMarker = marker
		self:_showNextGateMarker()
	end
	local primary = (marker :: Model).PrimaryPart
	if primary and primary.Position ~= position then
		primary.Position = position
	end
end

-- Snaps the marker to the next gate, or destroys it if there is no next gate.
-- Safe to call from anywhere — idempotent and self-creating. Public: the
-- encounter flow hides it for a lobby / intro and re-places it afterwards.
function DungeonService.UpdateNextGateMarker(self: typeof(DungeonService))
	-- A won run has no "next gate": the final boss is down and the way
	-- out is the portal, so the marker never comes back (design call,
	-- 2026-10), whatever re-places it later (chests opening the gate).
	local gate = if self:IsRunCleared() then nil else self:_getNextGate()
	if not gate then
		self:DestroyNextGateMarker()
		return
	end

	local marker = self:_ensureNextGateMarker()

	local primary = marker.PrimaryPart
	if primary then
		primary.Position = (gate.Position + gate.CFrame.LookVector) + Vector3.new(0, -2, 0)
	end
	self:_showNextGateMarker()
end

-- Removes the next-gate marker (a lobby or an arena intro has its own).
function DungeonService.DestroyNextGateMarker(self: typeof(DungeonService))
	if self._nextGateMarker then
		self._nextGateMarker:Destroy()
		self._nextGateMarker = nil
	end
end

-- The segment-clear celebration on a room's ExitGate: its DungeonDone
-- particles (three bursts, optionally tinted `colorOverride`) and its Unlock
-- sound. Public: the encounter lobby fires it on the approach gate in
-- encounter purple, the Coffin event on its own room after a win.
function DungeonService.EmitDungeonDoneEffect(_self: typeof(DungeonService), roomModel: Model?, colorOverride: Color3?)
	if not roomModel then
		return
	end
	local exitGate = roomModel:FindFirstChild(EXIT_GATE_NAME)
	if not exitGate then
		return
	end

	local dungeonDone = exitGate:FindFirstChild("DungeonDone")

	if dungeonDone then
		if colorOverride then
			local sequence = ColorSequence.new(colorOverride)
			for _, particle in dungeonDone:GetChildren() do
				if particle:IsA("ParticleEmitter") then
					particle.Color = sequence
				end
			end
		end
		task.spawn(function()
			for _ = 1, 3, 1 do
				for _, particle in dungeonDone:GetChildren() do
					if particle:IsA("ParticleEmitter") then
						particle:Emit(DUNGEON_DONE_EMIT_STRENGTH)
					end
				end
				task.wait(0.1)
			end
		end)
	else
		warn(
			("[DungeonService] %s has no ExitGate.DungeonDone child — segment-clear particle skipped."):format(
				roomModel.Name
			)
		)
	end

	local unlock = exitGate:FindFirstChild("Unlock")
	if unlock and unlock:IsA("Sound") then
		unlock:Play()
	end
end

--[ Public Functions ]--

-- Floor / run STATE. RunFlowService is the only writer: SetActiveDungeon at
-- the end of a generation (and nil at the start of a teardown, as the
-- staleness token every in-flight thread compares against), SetRun at
-- StartRun. Everything else reads.
function DungeonService.SetActiveDungeon(self: typeof(DungeonService), dungeon: Dungeon?)
	self._activeDungeon = dungeon
end

function DungeonService.SetRun(self: typeof(DungeonService), run: Run?)
	self._run = run
end

function DungeonService.GetRun(self: typeof(DungeonService)): Run?
	return self._run
end

-- The tier the run plays (DifficultyData.Resolve): enemy health and
-- damage, EXP, boss phases. Normal outside a run.
function DungeonService.GetDifficultyScale(self: typeof(DungeonService)): DifficultyData.TierConfig
	local run = self._run
	if not run then
		return DifficultyData.Resolve(Difficulty.Normal)
	end
	return DifficultyData.Resolve(run.difficulty)
end

-- The run's reward multiplier for `field` ("gold" or "crystals"; the tiers no
-- longer carry either, so this is the dungeon's rewardScale alone): the
-- difficulty's ladder (DifficultyData) times the active dungeon's
-- rewardScale (DungeonData, later dungeons pay more). THE one number both
-- the pickups (DropService) and every in-run price (EventService: relic
-- stock, slot rungs, sell-backs) scale by, so a relic always costs the
-- same FRACTION of a run's income whatever tier or dungeon it is bought
-- in. 1 with no run.
function DungeonService.GetRewardScale(self: typeof(DungeonService), field: string): number
	local run = self._run
	if not run then
		return 1
	end
	local scale = DifficultyData.Resolve(run.difficulty)
	local dungeon = self._activeDungeon
	local config = dungeon and DungeonData[dungeon.id]
	-- A tower stage past its ladder pays more (TowerData).
	local depth = if run.tower then TowerData.RewardMultiplier(run.tower.stage) else 1
	return ((scale and scale[field]) or 1) * ((config and config.rewardScale) or 1) * depth
end

function DungeonService.GetRunDungeonIndex(self: typeof(DungeonService)): number
	return self._run and self._run.index or 1
end

function DungeonService.IsFinalDungeon(self: typeof(DungeonService)): boolean
	local run = self._run
	-- A tower run has no last floor.
	return run ~= nil and run.tower == nil and run.index >= #run.sequence
end

-- The Endless Tower (TowerData): whether the run is one, and the tower
-- floor it is on (nil outside a tower run).
function DungeonService.IsTowerRun(self: typeof(DungeonService)): boolean
	local run = self._run
	return run ~= nil and run.tower ~= nil
end

function DungeonService.GetTowerFloor(self: typeof(DungeonService)): number?
	local run = self._run
	local tower = run and run.tower
	if not tower then
		return nil
	end
	return TowerData.FloorNumber(tower.stage, tower.wave)
end

-- The FLOOR of the current dungeon the run is on (1-based): how many
-- consecutive entries of the same dungeon id the sequence has up to and
-- including the current one. 1 outside a run. Valid DURING a generation
-- too -- AdvanceRun bumps the index before it generates.
function DungeonService.GetFloor(self: typeof(DungeonService)): number
	local run = self._run
	if not run then
		return 1
	end
	-- A tower stage plays its rung's floor (TowerData.StepFor).
	if run.tower then
		return run.tower.contentFloor
	end
	local id = run.sequence[run.index]
	local floor = 0
	for index = run.index, 1, -1 do
		if run.sequence[index] ~= id then
			break
		end
		floor += 1
	end
	return math.max(floor, 1)
end

-- How many floors the current dungeon has in this run.
function DungeonService.GetFloorCount(self: typeof(DungeonService)): number
	local run = self._run
	if not run then
		return 1
	end
	if run.tower then
		return TowerData.CONTENT_FLOORS
	end
	local id = run.sequence[run.index]
	local count = 0
	for _, entry in run.sequence do
		if entry == id then
			count += 1
		end
	end
	return math.max(count, 1)
end

-- The per-floor enemy `stat` multiplier (DifficultyData.FloorMultiplier),
-- by the run's difficulty (its FLOOR_RAMP, 2026-12-15).
function DungeonService.GetFloorMultiplier(self: typeof(DungeonService), stat: "health" | "damage"): number
	local run = self._run
	local multiplier = DifficultyData.FloorMultiplier(self:GetFloor(), stat, run and run.difficulty)
	-- A tower stage past its ladder grows on top of the rung (TowerData).
	if run and run.tower then
		multiplier *= TowerData.DepthMultiplier(run.tower.stage, stat)
	end
	return multiplier
end

function DungeonService.IsRunCleared(self: typeof(DungeonService)): boolean
	local run = self._run
	return run ~= nil and run.cleared == true
end

-- Marks the run WON: the final floor's boss is dead. Set at the kill
-- (EncounterService), before the outro, so the gate marker is gone the
-- moment the boss drops; RunFlowService re-asserts it when the rewards
-- land. From here a death banks the escrow instead of losing it.
function DungeonService.MarkRunCleared(self: typeof(DungeonService))
	local run = self._run
	if run then
		run.cleared = true
	end
end

function DungeonService.IsPlayerExited(self: typeof(DungeonService), player: Player): boolean
	local run = self._run
	return run ~= nil and run.exited[player] == true
end

-- True once the player EXTRACTED (took the exit portal, 2026-12-14): their
-- loot is banked and they are out of the run, even while their summary is
-- still open (or, in Studio, where the teleport never happens).
function DungeonService.IsPlayerExtracted(self: typeof(DungeonService), player: Player): boolean
	local run = self._run
	return run ~= nil and (run.extracted[player] == true or run.exited[player] == true)
end

-- The crossroads (RunFlowService owns it; these forward for the consumers
-- that cannot require it).
function DungeonService.IsDescending(_self: typeof(DungeonService), player: Player): boolean
	return subService("RunFlowService"):IsDescending(player)
end

function DungeonService.SyncCrossroads(_self: typeof(DungeonService), onPad: { Player })
	subService("RunFlowService"):SyncCrossroads(onPad)
end

function DungeonService.ResolveCrossroads(_self: typeof(DungeonService), onPad: { Player })
	subService("RunFlowService"):ResolveCrossroads(onPad)
end

function DungeonService.GetActiveDungeon(self: typeof(DungeonService)): Dungeon?
	return self._activeDungeon
end

-- Returns the room the player is currently in, or nil if they're at the Start
-- room / not in any dungeon room yet.
function DungeonService.GetPlayerRoom(self: typeof(DungeonService), player: Player): Room?
	local dungeon = self._activeDungeon

	if not dungeon then
		warn("[DungeonService] GetPlayerRoom called but no active dungeon")
		return nil
	end

	local idx = self._playerRoomCursor[player] or 0
	return dungeon.rooms[idx]
end

-- Directly sets a player's cursor. Fires OnRoomEntered for the new room.
-- Use this for initial placement; prefer
-- AdvancePlayer for normal progression. Index 0 = Start room.
function DungeonService.SetPlayerRoom(self: typeof(DungeonService), player: Player, roomIdx: number)
	local dungeon = self._activeDungeon
	if not dungeon then
		return
	end

	local previousIdx = self._playerRoomCursor[player] or 0
	if previousIdx == roomIdx then
		return
	end

	self._playerRoomCursor[player] = roomIdx

	local newRoom = dungeon.rooms[roomIdx]
	if newRoom then
		self.Signals.OnRoomEntered:Fire(player, newRoom)
	end

	-- Slide the next-gate marker forward as players advance.
	self:UpdateNextGateMarker()
end

function DungeonService.AdvancePlayer(self: typeof(DungeonService), player: Player): Room?
	local dungeon = self._activeDungeon
	if not dungeon then
		return nil
	end

	local previousIdx = self._playerRoomCursor[player] or 0
	local nextIdx = previousIdx + 1
	if nextIdx > #dungeon.rooms then
		return nil
	end

	-- Remove the gate on the room being left so players can walk through.
	-- Idempotent: subsequent advances by other players just find nothing.
	-- EXCEPT Dungeon Gate cycle gates (GateState attribute): those must
	-- SURVIVE the advance — the whole cycle exists to shut them behind the
	-- party (advance fires on the first crossing, mid-cycle).
	local leavingModel: Instance? = if previousIdx == 0
		then dungeon.startModel
		else dungeon.rooms[previousIdx] and dungeon.rooms[previousIdx].model
	if leavingModel then
		local gate = leavingModel:FindFirstChild(EXIT_GATE_NAME)
		-- GateService owns gate state; read it through its getter.
		local GateService = Blitz.OptionalService("GateService")
		if gate and GateService and GateService:GetGateState(gate) == nil then
			gate:Destroy()
		end
	end

	self:SetPlayerRoom(player, nextIdx)
	return dungeon.rooms[nextIdx]
end

-- Resets all player cursors to 0 (Start). Called automatically by
-- GenerateDungeon; call manually if you regenerate without going through it.
function DungeonService.ResetPlayerCursors(self: typeof(DungeonService))
	for player in self._playerRoomCursor do
		self._playerRoomCursor[player] = 0
	end
end

--[ Forwarders ]--

-- Every public entry point that used to live here still answers to the same
-- name; the work happens in the sub-service, resolved at call time.

function DungeonService.GenerateDungeon(
	_self: typeof(DungeonService),
	dungeonId: string,
	difficulty: string,
	seed: number?,
	originCFrame: CFrame?
): Dungeon
	return subService("RunFlowService"):GenerateDungeon(dungeonId, difficulty, seed, originCFrame)
end

function DungeonService.StartRun(_self: typeof(DungeonService), difficulty: string, originCFrame: CFrame?): Dungeon
	return subService("RunFlowService"):StartRun(difficulty, originCFrame)
end

function DungeonService.AdvanceRun(_self: typeof(DungeonService))
	subService("RunFlowService"):AdvanceRun()
end

function DungeonService.OpenSegmentGate(
	_self: typeof(DungeonService),
	segmentId: number,
	skipDungeonDoneEffect: boolean?,
	countdownOverride: any?
)
	subService("GateService"):OpenSegmentGate(segmentId, skipDungeonDoneEffect, countdownOverride)
end

function DungeonService.SuspendEventHold(_self: typeof(DungeonService), roomId: number, text: (string | () -> string)?)
	subService("GateService"):SuspendEventHold(roomId, text)
end

function DungeonService.ReleaseEventHold(_self: typeof(DungeonService), roomId: number)
	subService("GateService"):ReleaseEventHold(roomId)
end

--[ Initializers ]--

function DungeonService.Start(self: typeof(DungeonService))
	-- No random camera corner (2026-11-04; one of four per server before):
	-- every dungeon starts at the same corner as the Lobby, so rooms are
	-- built for one known view. Players cannot rotate it since 2026-12-12
	-- (Q / E and the mobile swipe removed); DungeonGenerator cuts each
	-- room's camera-facing walls down for this corner.
	-- Attributes.CameraCorner is left unset; IsometricCameraController
	-- keeps its default corner without it.

	Players.PlayerRemoving:Connect(function(player: Player)
		self._playerRoomCursor[player] = nil
		if self._run then
			self._run.exited[player] = nil
		end
	end)
end

return DungeonService
