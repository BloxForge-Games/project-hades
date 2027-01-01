--!strict
--[[
	Module: TutorialService.lua (Dungeons)
	Description:
	The first-run tutorial's server half (TutorialData, 2026-12-22). A run
	is a tutorial when the hub's roster says so (DungeonRosterService
	mode TutorialData.ROSTER_MODE), or in Studio when the workspace
	attribute TutorialData.DEBUG_ATTRIBUTE is set. ResolveRun decides it
	once, before the run generates (RunFlowService asks), and writes the
	workspace attribute TutorialData.RUN_ATTRIBUTE that the layout
	(Planner: the Healing Fountain right before the boss), the gentler boss
	(EnemyScalingService, DamageService) and the longer relic offers
	(RelicOfferService) read. RunFlowService makes it one floor.

	For each player in a tutorial run:
	  * The objective: what to do next, worked out from the world every
	    OBJECTIVE_TICK and written as Player attributes (the id, a live
	    detail line) plus the ObjectValue TutorialData.TARGET_VALUE the
	    guide trail follows. TutorialController pins it to the quest
	    tracker. A change must hold for STABLE_TICKS so a passing state
	    (a beat between a clear and the machine's drop) never flashes.
	  * The combat room they are fighting in (COMBAT_ROOM_ATTRIBUTE): the
	    client times its lessons off it.
	  * Undying (LifeService:SetUndying): a lethal hit restores them, and
	    SAVED_ATTRIBUTE counts it so the client explains it.
	  * The lessons' freeze: TutorialFreeze asks for it, server-wide through
	    TimeScaleService (a tutorial run is solo), at most MAX_FREEZES, and
	    never longer than FREEZE_MAX_SECONDS.
	  * Done when they extract, or when they skip it (TutorialSkip):
	    TutorialData.DONE_KEY on the profile.
	The boss room's onward gate's "sealed" sign is the run flow's since
	2026-12-23 (RunFlowService._signSealedGate): every Easy and Normal run.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local AnalyticsService = require(ServerScriptService.Submodules.Core.Source.Services.AnalyticsService)
local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local TimeScaleService = require(ServerScriptService.Submodules.Core.Source.Services.TimeScaleService)
local TutorialNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Tutorial)
local Breakable = require(ServerScriptService.Components.Breakable)
local DungeonRosterService = require(ServerScriptService.Services.DungeonRosterService)
local DungeonService = require(ServerScriptService.Services.DungeonService)
local LandingService = require(ServerScriptService.Services.LandingService)
local LifeService = require(ServerScriptService.Services.LifeService)
local MobSpawnService = require(ServerScriptService.Services.MobSpawnService)
local RelicOfferService = require(ServerScriptService.Services.RelicOfferService)
local RelicService = require(ServerScriptService.Services.RelicService)
local RoomTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RoomTypes)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local ElementTrees = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ElementTrees)
local TutorialData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TutorialData)

--[ Constants ]--

local OBJECTIVE_TICK = 0.4
local STABLE_TICKS = 3
-- The first objective waits for the starter machine to land
-- (LandingService drops it STARTER_MACHINE_DELAY_SECONDS after landing).
local FIRST_OBJECTIVE_DELAY = 4
local BARRICADE_NAME = "DungeonBarricade"
-- A barricade this close to the next gate is the one in the way (they sit
-- 2.5 studs in front of a gate, GateService). Any other is not on the
-- path (2026-12-23: the nearest within 120 studs before, which named one
-- for rooms that had none).
local BARRICADE_GATE_STUDS = 10
-- (The next room's own objective showed from 40 studs off its door from
-- 2026-12-23 until 2026-12-25: standing near a door, the objective cycled
-- between that and "Head to the next room", each change a "Complete!".)
local MACHINE_OWNER_ATTRIBUTE = "OwnerId"
local MACHINE_PULLED_ATTRIBUTE = "Pulled"
local NEXT_GATE_MARKER_NAME = "NextGateMarker"

--[ Types ]--

type PlayerState = {
	objective: string,
	pending: string,
	pendingTicks: number,
	seen: { [string]: boolean },
	target: ObjectValue,
	done: boolean,
	-- The combat room being cleared, and the most enemies it has had left
	-- (its total), for the objective's bar.
	combatRoomId: number?,
	combatMost: number,
	-- The furthest room this player has ENTERED on this floor (reached),
	-- and the floor it counts for. See _reachedRoom.
	reachedId: number,
	reachedDungeon: any,
	-- A crystal vein has been broken this tutorial ("Break a crystal").
	crystalDone: boolean,
}

--[ Service ]--

local TutorialService = {
	Name = "TutorialService",
	Dependencies = {
		DataService,
		PlayerEventService,
		TimeScaleService,
		DungeonRosterService,
		DungeonService,
		LandingService,
		LifeService,
		MobSpawnService,
		RelicOfferService,
	} :: { any },

	_resolved = nil :: boolean?,
	_resolving = false,
	_states = {} :: { [Player]: PlayerState },
	_brokenBarricades = (setmetatable({}, { __mode = "k" }) :: any) :: { [Instance]: boolean },
	_portal = nil :: Model?,
	_freezes = 0,
	_frozen = false,
	_freezeSerial = 0,
	_begun = false,
	-- "Break a crystal" gates the first Combat room's way on
	-- (HoldSegmentForCrystal): a vein has been broken this run, and the
	-- gate-open waiting on that.
	_crystalBroken = false,
	-- The tutorial's boss is dead (EncounterService.OnEncounterDefeated).
	_bossDefeated = false,
	_crystalRelease = nil :: (() -> ())?,
	-- The element this tutorial run leans toward (_begin picks it).
	_favoredTree = nil :: string?,
}

--[ Run ]--

-- Whether this server's run is the tutorial. Decided once (yields for the
-- roster); writes TutorialData.RUN_ATTRIBUTE.
function TutorialService.ResolveRun(self: typeof(TutorialService)): boolean
	while self._resolving do
		task.wait(0.1)
	end
	if self._resolved ~= nil then
		return self._resolved
	end
	self._resolving = true
	local tutorial
	if RunService:IsStudio() then
		tutorial = workspace:GetAttribute(TutorialData.DEBUG_ATTRIBUTE) == true
	else
		tutorial = DungeonRosterService:GetMode() == TutorialData.ROSTER_MODE
	end
	self._resolved = tutorial
	self._resolving = false
	workspace:SetAttribute(TutorialData.RUN_ATTRIBUTE, if tutorial then true else nil)
	return tutorial
end

-- THE CRYSTAL GATES THE WAY ON (2026-12-26, the user's call: a player
-- could walk past the lesson). GateService asks this as the tutorial's
-- first Combat room is cleared: true means "not yet", and `release` runs
-- once a vein is broken (or the tutorial is skipped or over), which is
-- when the room's rewards and its way on open. Never holds when no vein
-- stands in that room's pieces, so a missing vein cannot lock the run.
function TutorialService.HoldSegmentForCrystal(
	self: typeof(TutorialService),
	segmentId: number,
	release: () -> ()
): boolean
	if self._resolved ~= true or self._crystalBroken or self._crystalRelease then
		return false
	end
	local learning = false
	for _, state in self._states do
		if not state.done then
			learning = true
			break
		end
	end
	local dungeon = DungeonService:GetActiveDungeon()
	local loot = Blitz.OptionalService("BreakableLootService")
	if not learning or not dungeon or not loot then
		return false
	end
	local pieces: { [Model]: boolean } = {}
	local at: Vector3? = nil
	for _, room in dungeon.rooms :: { any } do
		if room.segmentId == segmentId and room.model then
			if room.roomType ~= RoomTypes.Combat or (room.combatSegmentIndex or 1) ~= 1 then
				return false
			end
			pieces[room.model] = true
			at = room.model:GetPivot().Position
		end
	end
	if not at or not loot:NearestVein(at, math.huge, pieces) then
		return false
	end
	self._crystalRelease = release
	return true
end

function TutorialService._releaseCrystalHold(self: typeof(TutorialService))
	local release = self._crystalRelease
	self._crystalRelease = nil
	if release then
		task.spawn(release)
	end
end

-- True once `player`'s tutorial is over (finished or skipped). False for
-- a player it has not met yet.
function TutorialService.IsDone(self: typeof(TutorialService), player: Player): boolean
	local state = self._states[player]
	return state ~= nil and state.done
end

function TutorialService.IsTutorialPlayer(self: typeof(TutorialService), player: Player): boolean
	local state = self._states[player]
	return state ~= nil and not state.done
end

-- THE TUTORIAL'S ELEMENT (2026-12-23, the user's call): one of the six,
-- picked at random when the run begins, that the relic machines lean
-- toward (RelicMachine, TutorialData.FAVORED_TREE_CHANCE a card), so the
-- relics read as one build coming together. nil for anyone not in it.
function TutorialService.GetFavoredTree(self: typeof(TutorialService), player: Player): string?
	return if self:IsTutorialPlayer(player) then self._favoredTree else nil
end

--[ Objective ]--

local function positionOf(instance: Instance): Vector3?
	if instance:IsA("Model") then
		return instance:GetPivot().Position
	elseif instance:IsA("BasePart") then
		return instance.Position
	end
	return nil
end

local function mapFolder(name: string): Instance?
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local map = ignore and ignore:FindFirstChild("Map")
	return map and map:FindFirstChild(name)
end

-- The machine objective's line past the first relic (2026-12-23, the
-- user's call: it said "your first relic" for the second one too). Nil
-- for the first: TutorialData's own description says it.
local RELIC_ORDINALS = { "first", "second", "third", "fourth", "fifth", "sixth" }
local function relicOrdinalLine(player: Player): string?
	local owned = 0
	for _ in RelicService:GetRelicsRegistry(player) do
		owned += 1
	end
	if owned == 0 then
		return nil
	end
	local ordinal = RELIC_ORDINALS[owned + 1]
	return if ordinal then "It holds your " .. ordinal .. " relic." else "It holds another relic."
end

-- The player's own starter / clear machine they have not pulled yet.
local function unpulledMachine(player: Player): Model?
	local folder = mapFolder("RelicMachines")
	if not folder then
		return nil
	end
	for _, machine in folder:GetChildren() do
		if
			machine:IsA("Model")
			and machine:GetAttribute(MACHINE_OWNER_ATTRIBUTE) == player.UserId
			and machine:GetAttribute(MACHINE_PULLED_ATTRIBUTE) ~= true
		then
			return machine
		end
	end
	return nil
end

-- Living mobs plus those still queued in the room.
local function enemiesLeft(room: any): number
	local alive = 0
	for _, mob in MobSpawnService:GetMobsInRoom(room) do
		local humanoid = mob:FindFirstChildOfClass("Humanoid")
		if mob.Parent and humanoid and humanoid.Health > 0 then
			alive += 1
		end
	end
	if MobSpawnService:WasRoomSpawned(room) then
		alive += MobSpawnService:GetRoomQueueRemaining(room)
	end
	return alive
end

-- The unbroken barricade in front of the gate at `at`, if there is one.
function TutorialService._barricadeAt(self: typeof(TutorialService), at: Vector3): Model?
	local folder = mapFolder("DungeonRooms")
	if not folder then
		return nil
	end
	local best, bestDistance = nil, BARRICADE_GATE_STUDS
	for _, child in folder:GetChildren() do
		if child.Name == BARRICADE_NAME and child:IsA("Model") and not self._brokenBarricades[child] then
			local distance = (child:GetPivot().Position - at).Magnitude
			if distance < bestDistance then
				best, bestDistance = child, distance
			end
		end
	end
	return best
end

-- The room the objectives are about: the furthest one `player` has truly
-- ENTERED on this floor (2026-12-25, the user's report: standing by a
-- door, "Head to the next room" and the next room's objective completed
-- themselves over and over). GetPlayerRoom goes by where the player
-- stands, which flips at a doorway; a combat room only counts once its
-- gate was crossed (MobSpawnService:WasRoomSpawned, the same trigger that
-- wakes its enemies), and a room once reached is never un-reached.
function TutorialService._reachedRoom(_self: typeof(TutorialService), player: Player, state: PlayerState): any
	local dungeon = DungeonService:GetActiveDungeon()
	if not dungeon then
		return DungeonService:GetPlayerRoom(player)
	end
	if state.reachedDungeon ~= dungeon then
		state.reachedDungeon = dungeon
		state.reachedId = 0
	end
	local room = DungeonService:GetPlayerRoom(player)
	if room and type(room.id) == "number" and room.id > state.reachedId then
		local entered = room.roomType ~= RoomTypes.Combat or MobSpawnService:WasRoomSpawned(room)
		if entered then
			state.reachedId = room.id
		end
	end
	return dungeon.rooms[state.reachedId] or room
end

-- What `player` should do now: (objective id, target, detail line).
function TutorialService._objectiveFor(
	self: typeof(TutorialService),
	player: Player,
	state: PlayerState
): (string, Instance?, string?, number?)
	local run = DungeonService:GetRun()
	if run and run.extracted[player] then
		return "", nil, nil
	end
	if self._portal and self._portal.Parent then
		return "extract", self._portal, nil
	end
	if RelicOfferService:HasOpenOffer(player) then
		return "relic", nil, nil
	end
	local machine = unpulledMachine(player)
	if machine then
		return "machine", machine, relicOrdinalLine(player)
	end
	local room = self:_reachedRoom(player, state)
	if room then
		if room.roomType == RoomTypes.Boss then
			-- Nothing once he is down (2026-12-26, the user's report: his
			-- reward's relic step gave way to "Defeat the boss" again,
			-- which then completed a second time before the way out).
			if self._bossDefeated then
				return "", nil, nil
			end
			return "boss", nil, nil
		end
		-- Until the event is used ("<Kind>|done", EventGuideService), then
		-- on (2026-12-23: it held until the room was left, so the boss
		-- objective came late).
		local eventState = player:GetAttribute(Attributes.EventRoomState)
		local eventDone = type(eventState) == "string" and string.sub(eventState, -5) == "|done"
		if room.roomType == RoomTypes.Event and not eventDone then
			-- EventGuideService draws the event room's trail.
			return "event", nil, nil
		end
		if room.roomType == RoomTypes.Combat then
			-- Every enemy still up in the rooms reached so far, not only this
			-- one (2026-12-23: one left behind in the last room dropped out,
			-- so 1 + 3 read as 3).
			local left = enemiesLeft(room)
			local dungeon = DungeonService:GetActiveDungeon()
			if dungeon and left > 0 then
				for id = 1, room.id - 1 do
					local earlier = dungeon.rooms[id]
					if earlier and earlier.roomType == RoomTypes.Combat then
						left += enemiesLeft(earlier)
					end
				end
			end
			if left > 0 then
				return "combat", nil, if left == 1 then "1 enemy left" else string.format("%d enemies left", left), left
			end
		end
	end
	-- "Break a crystal" (2026-12-25, the user's call: Arcane Crystals are
	-- the spell progression and nothing pointed at them). PINNED since
	-- 2026-12-26 (the user's call): from the first cleared fight it is
	-- the objective whenever nothing above is going on, in every room,
	-- until a vein is broken, however and whenever; nothing else
	-- completes it. Its trail leads to the nearest standing vein in the
	-- rooms REACHED so far (the first Combat room's last piece always
	-- has one, BreakableLootService; an earlier piece may), never one
	-- behind a door not yet crossed, so the step waits for a vein to be
	-- in reach:
	-- it led into the next room, whose fight then "completed" it.
	if not state.crystalDone and room and type(room.id) == "number" then
		local loot = Blitz.OptionalService("BreakableLootService")
		local character = player.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		local vein: Model? = nil
		if loot and root and root:IsA("BasePart") then
			local pieces: { [Model]: boolean } = {}
			local dungeon = DungeonService:GetActiveDungeon()
			for _, other in (if dungeon then dungeon.rooms else {}) :: { any } do
				if other.model and type(other.id) == "number" and other.id <= room.id then
					pieces[other.model] = true
				end
			end
			vein = loot:NearestVein(root.Position, math.huge, pieces)
		end
		if vein then
			return "crystal", vein, nil
		end
	end
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local markers = ignore and ignore:FindFirstChild("MapMarkers")
	local marker = markers and markers:FindFirstChild(NEXT_GATE_MARKER_NAME)
	local at = marker and positionOf(marker)
	local barricade = at and self:_barricadeAt(at)
	if barricade then
		return "barricade", barricade, nil
	end
	local dungeon = DungeonService:GetActiveDungeon()
	local nextRoom = if dungeon then dungeon.rooms[(if room then room.id else 0) + 1] else nil
	-- The boss as soon as the room before it is done, from anywhere
	-- (2026-12-23, the user's call); the others near their door.
	if nextRoom and (nextRoom.roomType == RoomTypes.Boss or nextRoom.roomType == RoomTypes.Miniboss) then
		return "boss", marker, "It's waiting beyond the next door."
	end
	-- "Head to the next room" holds until that room is entered (its gate
	-- crossed), wherever the player stands.
	return "gate", marker, nil
end

-- The tutorial's funnel on the Analytics dashboard (AnalyticsService).
local FUNNEL_NAME = "Tutorial"

function TutorialService._combatRoomOf(_self: typeof(TutorialService), player: Player): number
	local room = DungeonService:GetPlayerRoom(player)
	if not room then
		return 0
	end
	if room.roomType == RoomTypes.Combat and enemiesLeft(room) > 0 then
		return room.combatSegmentIndex or 0
	end
	return 0
end

function TutorialService._step(self: typeof(TutorialService), player: Player, state: PlayerState)
	if state.done then
		return
	end
	local id, target, detail, left = self:_objectiveFor(player, state)
	if id ~= state.objective then
		if id == state.pending then
			state.pendingTicks += 1
		else
			state.pending = id
			state.pendingTicks = 1
		end
		if state.pendingTicks >= STABLE_TICKS then
			state.objective = id
			player:SetAttribute(TutorialData.OBJECTIVE_ATTRIBUTE, id)
			if id ~= "" and not state.seen[id] then
				state.seen[id] = true
				local order = table.find(TutorialData.STEP_ORDER, id) or 0
				AnalyticsService:Custom(player, "TutorialStep", order, { id })
				-- Step 1 is Started (_addPlayer), so an objective is its
				-- place in the order plus one.
				if order > 0 then
					AnalyticsService:Funnel(player, FUNNEL_NAME, tostring(player.UserId), order + 1, id)
				end
			end
		end
	else
		state.pending = id
		state.pendingTicks = 0
	end
	if id == state.objective then
		state.target.Value = target
		-- THE MARKER IS ON THE OBJECTIVE ITSELF (2026-12-27, the user's
		-- call: players follow the marker, and it sat on the next gate):
		-- the vending machine to claim from and the crystal to break wear
		-- it, in the next-gate marker's place.
		local marked = if (id == "machine" or id == "crystal") and target then positionOf(target) else nil
		DungeonService:SetObjectiveMarker(marked)
		player:SetAttribute(TutorialData.OBJECTIVE_DETAIL_ATTRIBUTE, detail or "")
		-- The bar (2026-12-23): enemies defeated out of the room's total
		-- (the most it has had left), -1 for no bar.
		local fraction = -1
		if left then
			local room = DungeonService:GetPlayerRoom(player)
			local roomId = room and room.id
			if roomId ~= state.combatRoomId then
				state.combatRoomId = roomId
				state.combatMost = 0
			end
			state.combatMost = math.max(state.combatMost, left)
			fraction = (state.combatMost - left) / state.combatMost
		end
		player:SetAttribute(TutorialData.OBJECTIVE_PROGRESS_ATTRIBUTE, fraction)
		-- Shown early, from the next room's door (the look-ahead in
		-- _objectiveFor points at the next gate), not from inside it.
		local ahead = id ~= "gate" and target ~= nil and target.Name == NEXT_GATE_MARKER_NAME
		player:SetAttribute(TutorialData.OBJECTIVE_AHEAD_ATTRIBUTE, ahead)
	end
	player:SetAttribute(TutorialData.COMBAT_ROOM_ATTRIBUTE, self:_combatRoomOf(player))
end

--[ Players ]--

function TutorialService._finish(self: typeof(TutorialService), player: Player, how: string)
	local state = self._states[player]
	if not state or state.done then
		return
	end
	state.done = true
	state.objective = ""
	state.target.Value = nil
	DungeonService:SetObjectiveMarker(nil)
	player:SetAttribute(TutorialData.OBJECTIVE_ATTRIBUTE, "")
	player:SetAttribute(TutorialData.COMBAT_ROOM_ATTRIBUTE, 0)
	DataService:SetProfileValue(player, TutorialData.DONE_KEY, true)
	AnalyticsService:Custom(player, "TutorialStep", #TutorialData.STEP_ORDER, { how })
	-- The funnel's last step is the extraction; a skip logs none, so the
	-- funnel shows where the player gave up.
	if how == "extracted" then
		AnalyticsService:Funnel(
			player,
			FUNNEL_NAME,
			tostring(player.UserId),
			#TutorialData.STEP_ORDER + 1,
			TutorialData.STEP_ORDER[#TutorialData.STEP_ORDER]
		)
	end
	if self._frozen then
		self:_setFrozen(false)
	end
	-- Nobody left learning (a skip): the crystal no longer holds the gate.
	local learning = false
	for _, other in self._states do
		if not other.done then
			learning = true
			break
		end
	end
	if not learning then
		self:_releaseCrystalHold()
	end
end

function TutorialService._addPlayer(self: typeof(TutorialService), player: Player)
	if self._states[player] then
		return
	end
	local target = Instance.new("ObjectValue")
	target.Name = TutorialData.TARGET_VALUE
	target.Parent = player
	local state: PlayerState = {
		objective = "",
		pending = "",
		pendingTicks = 0,
		seen = {},
		target = target,
		done = false,
		combatMost = 0,
		reachedId = 0,
		reachedDungeon = nil,
		crystalDone = false,
	}
	self._states[player] = state
	AnalyticsService:Funnel(player, FUNNEL_NAME, tostring(player.UserId), 1, "Started")
	player:SetAttribute(TutorialData.SAVED_ATTRIBUTE, 0)
	player:SetAttribute(TutorialData.CRYSTAL_DONE_ATTRIBUTE, false)
	-- Room for every relic the tutorial hands out (TutorialData.RELIC_SLOTS).
	-- Deferred: RelicService resets a joining player's cap in its own
	-- OnPlayerAdded handler, which may run in this same step.
	task.defer(function()
		if player.Parent and self._states[player] then
			RelicService:SetRelicSlots(player, TutorialData.RELIC_SLOTS)
		end
	end)
	LifeService:SetUndying(player, true)
end

--[ Freeze ]--

-- The boss room's lobby countdown waits out a pause (EncounterService
-- requires DungeonService's consumers, so it is looked up, not required).
local function setLobbyHeld(held: boolean)
	local encounters = Blitz.OptionalService("EncounterService")
	if encounters then
		encounters:SetLobbyHeld(held)
	end
end

function TutorialService._setFrozen(self: typeof(TutorialService), frozen: boolean)
	self._freezeSerial += 1
	if frozen then
		self._frozen = true
		self._freezes += 1
		TimeScaleService:Slow(
			TutorialData.FREEZE_SCALE,
			TutorialData.FREEZE_MAX_SECONDS,
			nil,
			TutorialData.FREEZE_IN_SECONDS
		)
		setLobbyHeld(true)
		-- The relic pick's clock stops too, for as long as the lesson is up
		-- (2026-12-23; not lifted by the FREEZE_MAX_SECONDS cap).
		RelicOfferService:PauseOffers()
		local serial = self._freezeSerial
		task.delay(TutorialData.FREEZE_MAX_SECONDS, function()
			if self._freezeSerial == serial then
				self._frozen = false
				setLobbyHeld(false)
			end
		end)
	else
		self._frozen = false
		TimeScaleService:Reset()
		setLobbyHeld(false)
		RelicOfferService:ResumeOffers()
	end
end

function TutorialService._onFreezeRequest(self: typeof(TutorialService), player: Player, frozen: boolean)
	if not self:IsTutorialPlayer(player) then
		return
	end
	if frozen then
		if not self._frozen and self._freezes < TutorialData.MAX_FREEZES then
			self:_setFrozen(true)
		end
		-- Even with the world's freezes used up, the relic clock stops.
		RelicOfferService:PauseOffers()
	elseif self._frozen then
		self:_setFrozen(false)
	else
		-- The world's freeze ran out (FREEZE_MAX_SECONDS) while the lesson
		-- stayed up: its relic clock is still stopped.
		RelicOfferService:ResumeOffers()
	end
end

--[ Lifecycle ]--

function TutorialService.Start(self: typeof(TutorialService))
	TutorialNetwork.TutorialFreeze.On(function(player: Player, frozen: boolean)
		self:_onFreezeRequest(player, frozen == true)
	end)
	TutorialNetwork.TutorialSkip.On(function(player: Player, _skip: boolean)
		if self:IsTutorialPlayer(player) then
			self:_finish(player, "skipped")
		end
	end)

	local loot = Blitz.OptionalService("BreakableLootService")
	if loot then
		loot.Signals.VeinBroken:Connect(function()
			self._crystalBroken = true
			self:_releaseCrystalHold()
			for player, state in self._states do
				state.crystalDone = true
				player:SetAttribute(TutorialData.CRYSTAL_DONE_ATTRIBUTE, true)
			end
		end)
	end

	task.spawn(function()
		if self:ResolveRun() then
			self:_begin()
		end
	end)
end

-- /tutorial (2026-12-23): makes THIS server's run the tutorial from now on,
-- for a test without the Lobby's first-run send (a profile that has done
-- it, or a veteran's, is never sent). Called by RunFlowService:RestartRun
-- between the old floor's teardown and the new one's generation, so the
-- new floor is built as the tutorial's.
function TutorialService.ForceRun(self: typeof(TutorialService))
	while self._resolving do
		task.wait(0.1)
	end
	self._resolved = true
	workspace:SetAttribute(TutorialData.RUN_ATTRIBUTE, true)
	self:_begin()
end

-- The tutorial's hooks, once per server.
function TutorialService._begin(self: typeof(TutorialService))
	if self._begun then
		return
	end
	self._begun = true
	local trees: { string } = {}
	for _, tree in ElementTrees :: { [string]: string } do
		table.insert(trees, tree)
	end
	table.sort(trees)
	self._favoredTree = trees[math.random(1, #trees)]
	do
		Breakable.Signals.Broken:Connect(function(model: Instance, _player: Player?)
			if model.Name == BARRICADE_NAME then
				self._brokenBarricades[model] = true
			end
		end)
		local encounters = Blitz.OptionalService("EncounterService")
		if encounters then
			encounters.OnEncounterDefeated:Connect(function(_kind: any, room: any)
				if room and room.roomType == RoomTypes.Boss then
					self._bossDefeated = true
				end
			end)
		end
		LifeService.OnUndyingSaved:Connect(function(player: Player)
			local saved = player:GetAttribute(TutorialData.SAVED_ATTRIBUTE)
			player:SetAttribute(TutorialData.SAVED_ATTRIBUTE, (if type(saved) == "number" then saved else 0) + 1)
		end)
		DungeonService.Signals.OnExitPortalRising:Connect(function(portal: Model)
			self._portal = portal
		end)
		DungeonService.Signals.OnPlayerExtracted:Connect(function(player: Player, _dungeon: any)
			self:_finish(player, "extracted")
		end)

		PlayerEventService.OnPlayerAdded:Connect(function(player: Player)
			self:_addPlayer(player)
		end)
		for _, player in Players:GetPlayers() do
			self:_addPlayer(player)
		end
		Players.PlayerRemoving:Connect(function(player: Player)
			local state = self._states[player]
			self._states[player] = nil
			LifeService:SetUndying(player, false)
			if state and self._frozen then
				self:_setFrozen(false)
			end
		end)

		-- The objective loop starts once each player has landed.
		local started: { [Player]: boolean } = {}
		LandingService.OnPlayerLanded:Connect(function(player: Player)
			if started[player] then
				return
			end
			started[player] = true
			task.delay(FIRST_OBJECTIVE_DELAY, function()
				while player.Parent == Players do
					local state = self._states[player]
					if not state or state.done then
						break
					end
					self:_step(player, state)
					task.wait(OBJECTIVE_TICK)
				end
				started[player] = nil
			end)
		end)
	end
end

return TutorialService
