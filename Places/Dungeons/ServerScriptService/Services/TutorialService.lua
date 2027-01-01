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
	The boss room's onward gate gets a "sealed" sign when the portal rises.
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
local RoomTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RoomTypes)
local TutorialData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TutorialData)

--[ Constants ]--

local OBJECTIVE_TICK = 0.4
local STABLE_TICKS = 3
-- The first objective waits for the starter machine to land
-- (LandingService drops it STARTER_MACHINE_DELAY_SECONDS after landing).
local FIRST_OBJECTIVE_DELAY = 4
local BARRICADE_NAME = "DungeonBarricade"
-- The nearest barricade this close is the one to break.
local BARRICADE_STUDS = 120
local MACHINE_OWNER_ATTRIBUTE = "OwnerId"
local MACHINE_PULLED_ATTRIBUTE = "Pulled"
local NEXT_GATE_MARKER_NAME = "NextGateMarker"
local EXIT_GATE_NAME = "ExitGate"
local SEALED_SIGN_NAME = "TutorialSealedSign"

--[ Types ]--

type PlayerState = {
	objective: string,
	pending: string,
	pendingTicks: number,
	seen: { [string]: boolean },
	target: ObjectValue,
	done: boolean,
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

function TutorialService.IsTutorialPlayer(self: typeof(TutorialService), player: Player): boolean
	local state = self._states[player]
	return state ~= nil and not state.done
end

--[ Objective ]--

local function rootOf(player: Player): BasePart?
	local character = player.Character
	return character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
end

local function mapFolder(name: string): Instance?
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local map = ignore and ignore:FindFirstChild("Map")
	return map and map:FindFirstChild(name)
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

function TutorialService._nearestBarricade(self: typeof(TutorialService), root: BasePart): Model?
	local folder = mapFolder("DungeonRooms")
	if not folder then
		return nil
	end
	local best, bestDistance = nil, BARRICADE_STUDS
	for _, child in folder:GetChildren() do
		if child.Name == BARRICADE_NAME and child:IsA("Model") and not self._brokenBarricades[child] then
			local distance = (child:GetPivot().Position - root.Position).Magnitude
			if distance < bestDistance then
				best, bestDistance = child, distance
			end
		end
	end
	return best
end

-- What `player` should do now: (objective id, target, detail line).
function TutorialService._objectiveFor(self: typeof(TutorialService), player: Player): (string, Instance?, string?)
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
		return "machine", machine, nil
	end
	local room = DungeonService:GetPlayerRoom(player)
	if room then
		if room.roomType == RoomTypes.Boss then
			return "boss", nil, nil
		end
		if room.roomType == RoomTypes.Event then
			-- EventGuideService draws the event room's trail.
			return "event", nil, nil
		end
		if room.roomType == RoomTypes.Combat then
			local left = enemiesLeft(room)
			if left > 0 then
				return "combat", nil, if left == 1 then "1 enemy left" else string.format("%d enemies left", left)
			end
		end
	end
	local root = rootOf(player)
	local barricade = root and self:_nearestBarricade(root)
	if barricade then
		return "barricade", barricade, nil
	end
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local markers = ignore and ignore:FindFirstChild("MapMarkers")
	return "gate", markers and markers:FindFirstChild(NEXT_GATE_MARKER_NAME), nil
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
	local id, target, detail = self:_objectiveFor(player)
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
		player:SetAttribute(TutorialData.OBJECTIVE_DETAIL_ATTRIBUTE, detail or "")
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
	}
	self._states[player] = state
	AnalyticsService:Funnel(player, FUNNEL_NAME, tostring(player.UserId), 1, "Started")
	player:SetAttribute(TutorialData.SAVED_ATTRIBUTE, 0)
	LifeService:SetUndying(player, true)
end

--[ Freeze ]--

function TutorialService._setFrozen(self: typeof(TutorialService), frozen: boolean)
	self._freezeSerial += 1
	if frozen then
		self._frozen = true
		self._freezes += 1
		TimeScaleService:Slow(TutorialData.FREEZE_SCALE, TutorialData.FREEZE_MAX_SECONDS)
		local serial = self._freezeSerial
		task.delay(TutorialData.FREEZE_MAX_SECONDS, function()
			if self._freezeSerial == serial then
				self._frozen = false
			end
		end)
	else
		self._frozen = false
		TimeScaleService:Reset()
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
	elseif self._frozen then
		self:_setFrozen(false)
	end
end

--[ Sealed gate ]--

-- The boss room's onward gate stays chained on a one-floor run; say why.
function TutorialService._signSealedGate(_self: typeof(TutorialService), portal: Model)
	local roomModel = portal.Parent
	local gate = roomModel and roomModel:FindFirstChild(EXIT_GATE_NAME)
	if not gate or not gate:IsA("BasePart") or gate:FindFirstChild(SEALED_SIGN_NAME) then
		return
	end
	local sign = Instance.new("BillboardGui")
	sign.Name = SEALED_SIGN_NAME
	sign.AlwaysOnTop = false
	sign.LightInfluence = 0
	sign.MaxDistance = 80
	sign.Size = UDim2.fromScale(9, 1.6)
	sign.StudsOffset = Vector3.new(0, gate.Size.Y * 0.5 + 1.5, 0)
	local label = Instance.new("TextLabel")
	label.BackgroundTransparency = 1
	label.Font = Enum.Font.GothamBold
	label.Size = UDim2.fromScale(1, 1)
	label.Text = TutorialData.SEALED_TEXT
	label.TextColor3 = Color3.fromRGB(255, 225, 170)
	label.TextScaled = true
	label.TextStrokeTransparency = 0.3
	label.Parent = sign
	sign.Parent = gate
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

	task.spawn(function()
		if not self:ResolveRun() then
			return
		end

		Breakable.Signals.Broken:Connect(function(model: Instance, _player: Player?)
			if model.Name == BARRICADE_NAME then
				self._brokenBarricades[model] = true
			end
		end)
		LifeService.OnUndyingSaved:Connect(function(player: Player)
			local saved = player:GetAttribute(TutorialData.SAVED_ATTRIBUTE)
			player:SetAttribute(TutorialData.SAVED_ATTRIBUTE, (if type(saved) == "number" then saved else 0) + 1)
		end)
		DungeonService.Signals.OnExitPortalRising:Connect(function(portal: Model)
			self._portal = portal
			self:_signSealedGate(portal)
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
	end)
end

return TutorialService
