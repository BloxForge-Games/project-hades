--!strict
--[[
	Module: AutoPlayController.lua (Dungeons)
	Description:
	The AFK bot (spec: Docs/AfkAutoPlay.md). Plays the local player's
	character through the floor by calling the same code a real player's
	input reaches, so every combat rule and server check is unchanged:

	  MOVE    the PlayerModule's controls are disabled and the bot drives
	          Humanoid:Move along a PathfindingService route
	          (EncounterIntroController does the same for its walk-up).
	  ATTACK  AimController's auto-attack session (the mobile weapon stick),
	          with AimController:SetAimOverride on the target so a PC's
	          cursor snaps face the target, not the resting mouse.
	  DODGE   DodgeController:Dodge(), steered by moving away from the
	          telegraph first (a dodge rolls along MoveDirection).
	  SPELLS  ArcaneController:CastArcane(3 | 4) when off cooldown and
	          affordable, a mob is close, and (Mystical Palm) health is low.
	  RELICS  walks to the player's own relic machine, pulls it, and picks
	          the first card of every offer at once.

	Threats come from the telegraph payloads (Combat.MobAttack,
	Mob.MobTelegraph, Combat.MobRangedAttack), not from the drawn parts,
	which a player setting can hide.

	Phase 0 (2026-12-08): a prototype to answer "can a bot dodge well
	enough?". It runs while workspace attribute AfkData.AUTOPLAY_ATTRIBUTE
	is true (/autoplay sets it for the whole server). Choice events, the
	Merchant and bosses are ignored.
]]

local CollectionService = game:GetService("CollectionService")
local PathfindingService = game:GetService("PathfindingService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local AfkData = require(ReplicatedStorage.Submodules.Core.Shared.Data.AfkData)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local CombatNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Combat)
local MobNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Mob)
local RelicNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Relic)
local DungeonNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Dungeon)
local AimController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.AimController)
local DodgeController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.DodgeController)
local ArcaneLoadoutController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.ArcaneLoadoutController)
local ArcaneController = require(ReplicatedStorage.Controllers.ArcaneController)
local PlayerStateController = require(ReplicatedStorage.Controllers.PlayerStateController)

local player = Players.LocalPlayer

--[ Tuning ]--

-- Decisions run this often; movement is re-applied every frame.
local THINK_SECONDS = 0.1
-- Mobs further than this are not hunted (the room's own waves come to us).
local HUNT_RANGE = 60
-- Melee closes to this distance before it stops walking.
local ENGAGE_RANGE = 6
-- A spell is cast when the target is this close.
local SPELL_RANGE = 18
-- Below this share of health the bot backs off (and heals if it can).
local RETREAT_HEALTH = 0.35
local HEAL_HEALTH = 0.5
-- A threat is dodged when it lands within this many seconds.
local DODGE_LEAD_SECONDS = 0.55
-- Extra studs around every telegraph.
local THREAT_PAD = 2.5
-- Radius used when a template hitbox's size is unknown.
local DEFAULT_THREAT_RADIUS = 8
-- A barricade within this range is attacked when no mob is.
local BARRICADE_RANGE = 14
-- Routes are recomputed this often, or when the goal moves this far.
local REPATH_SECONDS = 1.5
local REPATH_GOAL_MOVE = 6
local WAYPOINT_REACHED = 3
-- Stuck: moved less than STUCK_STUDS in STUCK_CHECK_SECONDS while walking.
local STUCK_CHECK_SECONDS = 2
local STUCK_STUDS = 1.5
local UNSTICK_SECONDS = 0.7

local AGENT_PARAMS = {
	AgentRadius = 2.5,
	AgentHeight = 5,
	AgentCanJump = true,
}

--[ Types ]--

type Threat = {
	shape: "Box" | "Circle" | "Cone",
	cframe: CFrame,
	size: Vector3,
	follow: Model?,
	hitsAt: number,
	endsAt: number,
}

local AutoPlayController = {
	Name = "AutoPlayController",
	Dependencies = {
		AimController,
		DodgeController,
		ArcaneLoadoutController,
		ArcaneController,
		PlayerStateController,
	} :: { any },

	_active = false,
	_controls = nil :: any,
	_heartbeat = nil :: RBXScriptConnection?,
	_lastThink = 0,
	_threats = {} :: { Threat },
	-- The world direction walked this frame (nil = stand).
	_moveDirection = nil :: Vector3?,
	-- Pathing.
	_route = nil :: { Vector3 }?,
	_routeIndex = 1,
	_routeGoal = nil :: Vector3?,
	_routeAt = 0,
	-- Stuck detection.
	_stuckSample = nil :: Vector3?,
	_stuckSampleAt = 0,
	_unstickUntil = 0,
	_unstickDirection = Vector3.xAxis,
	-- The relic machine already pulled, so it is not walked to again.
	_pulledMachine = nil :: Instance?,
}

--[ Helpers ]--

local function flat(vector: Vector3): Vector3
	return Vector3.new(vector.X, 0, vector.Z)
end

local function unitOr(vector: Vector3, fallback: Vector3): Vector3
	if vector.Magnitude < 0.001 then
		return fallback
	end
	return vector.Unit
end

local function mobsFolder(): Instance?
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	return ignore and ignore:FindFirstChild("Mobs")
end

-- Living mobs as (model, root) pairs. Client-simulated mobs are an
-- anchored proxy with a dormant Humanoid: its root and health are the
-- truth, the local "Rig" clone is only visual.
local function livingMobs(): { { model: Model, root: BasePart } }
	local result = {}
	local folder = mobsFolder()
	if not folder then
		return result
	end
	for _, mob in folder:GetChildren() do
		if not mob:IsA("Model") then
			continue
		end
		local humanoid = mob:FindFirstChildOfClass("Humanoid")
		local root = getRoot(mob) or mob.PrimaryPart
		if humanoid and humanoid.Health > 0 and root then
			table.insert(result, { model = mob, root = root })
		end
	end
	return result
end

-- Is `position` inside `threat` (padded)?
local function insideThreat(threat: Threat, position: Vector3): boolean
	local cframe = threat.cframe
	if threat.follow then
		local followRoot = getRoot(threat.follow) or threat.follow.PrimaryPart
		if followRoot then
			cframe = CFrame.new(followRoot.Position) * cframe.Rotation
		end
	end
	local offset = cframe:PointToObjectSpace(position)
	local size = threat.size
	if threat.shape == "Box" then
		return math.abs(offset.X) <= size.X / 2 + THREAT_PAD and math.abs(offset.Z) <= size.Z / 2 + THREAT_PAD
	elseif threat.shape == "Circle" then
		local radius = math.max(size.X, size.Z) / 2
		return flat(offset).Magnitude <= radius + THREAT_PAD
	end
	-- Cone: Size = (angle in degrees, _, radius), opening along -Z.
	local radius = size.Z
	local distance = flat(offset).Magnitude
	if distance > radius + THREAT_PAD then
		return false
	end
	if distance < THREAT_PAD then
		return true
	end
	local forward = Vector3.new(0, 0, -1)
	local angle = math.deg(math.acos(math.clamp(flat(offset).Unit:Dot(forward), -1, 1)))
	return angle <= size.X / 2 + 10
end

-- The centre a threat should be fled from.
local function threatCentre(threat: Threat): Vector3
	if threat.follow then
		local followRoot = getRoot(threat.follow) or threat.follow.PrimaryPart
		if followRoot then
			return followRoot.Position
		end
	end
	return threat.cframe.Position
end

--[ Threat intake ]--

function AutoPlayController._addThreat(self: typeof(AutoPlayController), threat: Threat)
	if not self._active then
		return
	end
	table.insert(self._threats, threat)
end

function AutoPlayController._listenForThreats(self: typeof(AutoPlayController))
	MobNetwork.MobTelegraph.On(function(value)
		if value.Safe then
			return
		end
		local hitsAt = value.StartTime + value.WindUpDuration
		self:_addThreat({
			shape = value.Shape,
			cframe = value.CFrame,
			size = value.Size,
			follow = value.Follow,
			hitsAt = hitsAt,
			endsAt = hitsAt + value.HitFrameDuration,
		})
	end)
	CombatNetwork.MobAttack.On(function(value)
		local radius = DEFAULT_THREAT_RADIUS
		local assets = ReplicatedStorage:FindFirstChild("GameAssets")
		local hitboxes = assets and assets:FindFirstChild("Hitboxes")
		local template = hitboxes and hitboxes:FindFirstChild(value.HitboxName)
		if template and template:IsA("BasePart") then
			radius = math.max(template.Size.X, template.Size.Z) / 2
		end
		local now = GameClock.Now()
		local hitsAt = now + value.WindUpDuration
		self:_addThreat({
			shape = "Circle",
			cframe = value.CFrame,
			size = Vector3.new(radius * 2, 0, radius * 2),
			follow = nil,
			hitsAt = hitsAt,
			endsAt = hitsAt + value.HitFrameDuration,
		})
	end)
	CombatNetwork.MobRangedAttack.On(function(value: any)
		local radius = math.max(tonumber(value.HitRadius) or 0, tonumber(value.ExplosionRadius) or 0, 3)
		local speed = math.max(tonumber(value.Speed) or 60, 1)
		local travel = (value.TargetPosition - value.OriginCFrame.Position).Magnitude / speed
		local now = GameClock.Now()
		self:_addThreat({
			shape = "Circle",
			cframe = CFrame.new(value.TargetPosition),
			size = Vector3.new(radius * 2, 0, radius * 2),
			follow = nil,
			hitsAt = now + travel,
			endsAt = now + travel + 0.3,
		})
	end)
end

-- The most urgent live threat the character stands in, or nil. Drops
-- expired ones as it goes.
function AutoPlayController._urgentThreat(self: typeof(AutoPlayController), position: Vector3): Threat?
	local now = GameClock.Now()
	local kept = {}
	local urgent: Threat? = nil
	for _, threat in self._threats do
		if threat.endsAt < now then
			continue
		end
		table.insert(kept, threat)
		if insideThreat(threat, position) and (not urgent or threat.hitsAt < urgent.hitsAt) then
			urgent = threat
		end
	end
	self._threats = kept
	return urgent
end

--[ Actions ]--

local function dodgeReady(): boolean
	local timers = DodgeController._rechargeTimers
	for i = 1, DodgeController._maxStacks do
		if GameClock.Now() - (timers[i] or 0) >= DodgeController._dodgeCooldown then
			return true
		end
	end
	return false
end

local function spellName(slot: number): string?
	local registry = ArcaneLoadoutController:GetArcaneLoadoutRegistry() :: any
	local entry = registry[tostring(slot)]
	return entry and entry.name
end

-- Casts slot 3 or 4 when it is worth it. Returns whether a cast went out.
function AutoPlayController._tryCast(
	_self: typeof(AutoPlayController),
	targetDistance: number?,
	healthShare: number
): boolean
	for _, slot in { 3, 4 } do
		local name = spellName(slot)
		if not name or not ArcaneData[name] then
			continue
		end
		if ArcaneController:IsSlotOnCooldown(slot) or not ArcaneController:CanAffordSlot(slot) then
			continue
		end
		local isHeal = name == ArcaneNames["Mystical Palm"]
		if isHeal then
			if healthShare > HEAL_HEALTH then
				continue
			end
		elseif not targetDistance or targetDistance > SPELL_RANGE then
			continue
		end
		ArcaneController:CastArcane(slot)
		return true
	end
	return false
end

-- The player's own relic machine, if it has not been pulled yet.
function AutoPlayController._unpulledMachine(self: typeof(AutoPlayController)): Model?
	for _, machine in CollectionService:GetTagged("RelicMachine") do
		if
			machine:IsA("Model")
			and machine:GetAttribute("OwnerId") == player.UserId
			and machine:GetAttribute("Pulled") ~= true
			and machine ~= self._pulledMachine
			and machine.PrimaryPart
		then
			return machine
		end
	end
	return nil
end

local function nearestBarricade(position: Vector3): Vector3?
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local map = ignore and ignore:FindFirstChild("Map")
	local rooms = map and map:FindFirstChild("DungeonRooms")
	if not rooms then
		return nil
	end
	local best: Vector3? = nil
	local bestDistance = BARRICADE_RANGE
	for _, child in rooms:GetChildren() do
		if child.Name == "DungeonBarricade" and child:IsA("Model") then
			local pivot = child:GetPivot().Position
			local distance = flat(pivot - position).Magnitude
			if distance < bestDistance then
				best, bestDistance = pivot, distance
			end
		end
	end
	return best
end

local function nextGatePosition(): Vector3?
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local markers = ignore and ignore:FindFirstChild("MapMarkers")
	local marker = markers and markers:FindFirstChild("NextGateMarker")
	if marker and marker:IsA("Model") then
		return marker:GetPivot().Position
	end
	return nil
end

--[ Movement ]--

-- The direction to walk toward `goal` along a route (recomputed now and
-- then), or straight at it when no route is found.
function AutoPlayController._directionTo(self: typeof(AutoPlayController), from: Vector3, goal: Vector3): Vector3
	local now = os.clock()
	local goalMoved = not self._routeGoal or (self._routeGoal - goal).Magnitude > REPATH_GOAL_MOVE
	if goalMoved or now - self._routeAt > REPATH_SECONDS then
		self._routeAt = now
		self._routeGoal = goal
		local path = PathfindingService:CreatePath(AGENT_PARAMS)
		local ok = pcall(function()
			path:ComputeAsync(from, goal)
		end)
		self._route = nil
		if ok and path.Status == Enum.PathStatus.Success then
			local points = {}
			for _, waypoint in path:GetWaypoints() do
				table.insert(points, waypoint.Position)
			end
			self._route = points
			self._routeIndex = math.min(2, #points)
		end
	end
	local route = self._route
	if route then
		while self._routeIndex < #route and flat(route[self._routeIndex] - from).Magnitude < WAYPOINT_REACHED do
			self._routeIndex += 1
		end
		return unitOr(flat(route[self._routeIndex] - from), Vector3.zero)
	end
	return unitOr(flat(goal - from), Vector3.zero)
end

function AutoPlayController._checkStuck(self: typeof(AutoPlayController), position: Vector3, walking: boolean)
	local now = os.clock()
	if not walking or not self._stuckSample then
		self._stuckSample = position
		self._stuckSampleAt = now
		return
	end
	if now - self._stuckSampleAt < STUCK_CHECK_SECONDS then
		return
	end
	if flat(position - self._stuckSample).Magnitude < STUCK_STUDS then
		local angle = math.random() * math.pi * 2
		self._unstickDirection = Vector3.new(math.cos(angle), 0, math.sin(angle))
		self._unstickUntil = now + UNSTICK_SECONDS
		self._route = nil
		local humanoid = player.Character and player.Character:FindFirstChildOfClass("Humanoid")
		if humanoid then
			humanoid.Jump = true
		end
	end
	self._stuckSample = position
	self._stuckSampleAt = now
end

--[ The loop ]--

function AutoPlayController._think(self: typeof(AutoPlayController))
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	local root = getRoot(character)
	if not character or not humanoid or not root or humanoid.Health <= 0 then
		self._moveDirection = nil
		return
	end
	-- Cutscenes, landing, a relic offer, being downed: hands off.
	if PlayerStateController:GeneralActionEnabled() == false then
		self._moveDirection = nil
		AimController:StopAutoAttack()
		return
	end
	-- Keep the player's own controls off (other systems re-enable them).
	if self._controls then
		self._controls:Disable()
	end

	local position = root.Position
	local healthShare = humanoid.Health / math.max(humanoid.MaxHealth, 1)

	-- 1. Threats first.
	local threat = self:_urgentThreat(position)
	if threat then
		local away = unitOr(flat(position - threatCentre(threat)), root.CFrame.RightVector)
		self._moveDirection = away
		local timeLeft = threat.hitsAt - GameClock.Now()
		if timeLeft <= DODGE_LEAD_SECONDS and dodgeReady() and character:GetAttribute(Attributes.IsDodging) ~= true then
			humanoid:Move(away, false)
			DodgeController:Dodge()
		end
		return
	end

	-- 2. Unstick.
	if os.clock() < self._unstickUntil then
		self._moveDirection = self._unstickDirection
		return
	end

	-- 3. Fight the nearest mob.
	local target: BasePart? = nil
	local targetDistance = HUNT_RANGE
	for _, mob in livingMobs() do
		local distance = flat(mob.root.Position - position).Magnitude
		if distance < targetDistance then
			target, targetDistance = mob.root, distance
		end
	end

	if target then
		AimController:SetAimOverride(target.Position)
		self:_tryCast(targetDistance, healthShare)
		if healthShare < RETREAT_HEALTH then
			self._moveDirection = unitOr(flat(position - target.Position), root.CFrame.RightVector)
			AimController:StopAutoAttack()
		elseif targetDistance > ENGAGE_RANGE then
			self._moveDirection = self:_directionTo(position, target.Position)
			AimController:StartAutoAttack()
		else
			self._moveDirection = nil
			AimController:StartAutoAttack()
		end
		self:_checkStuck(position, self._moveDirection ~= nil)
		return
	end

	-- Out of combat: heal up if hurt.
	self:_tryCast(nil, healthShare)

	-- 4. A barricade in the way: break it.
	local barricade = nearestBarricade(position)
	if barricade then
		AimController:SetAimOverride(barricade)
		local distance = flat(barricade - position).Magnitude
		if distance > ENGAGE_RANGE then
			self._moveDirection = self:_directionTo(position, barricade)
			AimController:StopAutoAttack()
		else
			self._moveDirection = nil
			root.CFrame = CFrame.lookAt(position, Vector3.new(barricade.X, position.Y, barricade.Z))
			AimController:StartAutoAttack()
		end
		self:_checkStuck(position, self._moveDirection ~= nil)
		return
	end
	AimController:StopAutoAttack()
	AimController:SetAimOverride(nil)

	-- 5. The relic machine, once per room it appears in.
	local machine = self:_unpulledMachine()
	if machine and machine.PrimaryPart then
		local machinePosition = machine.PrimaryPart.Position
		if flat(machinePosition - position).Magnitude > 6 then
			self._moveDirection = self:_directionTo(position, machinePosition)
		else
			self._moveDirection = nil
			self._pulledMachine = machine
			DungeonNetwork.RelicMachinePromptTriggered.Fire({
				Machine = machine,
				CFrame = machine.PrimaryPart.CFrame,
			})
		end
		self:_checkStuck(position, self._moveDirection ~= nil)
		return
	end

	-- 6. On to the next gate.
	local gate = nextGatePosition()
	if gate then
		self._moveDirection = self:_directionTo(position, gate)
	else
		self._moveDirection = nil
	end
	self:_checkStuck(position, self._moveDirection ~= nil)
end

function AutoPlayController._step(self: typeof(AutoPlayController))
	local now = os.clock()
	if now - self._lastThink >= THINK_SECONDS then
		self._lastThink = now
		self:_think()
	end
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if humanoid and humanoid.Health > 0 and PlayerStateController:GeneralActionEnabled() ~= false then
		humanoid:Move(self._moveDirection or Vector3.zero, false)
	end
end

--[ On / off ]--

function AutoPlayController._getControls(self: typeof(AutoPlayController)): any
	if self._controls then
		return self._controls
	end
	local playerScripts = player:FindFirstChild("PlayerScripts")
	local moduleScript = playerScripts and playerScripts:FindFirstChild("PlayerModule")
	if not moduleScript then
		return nil
	end
	local ok, playerModule = pcall(require, moduleScript)
	if not ok or not playerModule then
		return nil
	end
	self._controls = (playerModule :: any):GetControls()
	return self._controls
end

function AutoPlayController.IsActive(self: typeof(AutoPlayController)): boolean
	return self._active
end

function AutoPlayController._setActive(self: typeof(AutoPlayController), active: boolean)
	if active == self._active then
		return
	end
	self._active = active
	self._threats = {}
	self._route = nil
	local controls = self:_getControls()
	if active then
		if controls then
			controls:Disable()
		end
		self._heartbeat = RunService.Heartbeat:Connect(function()
			self:_step()
		end)
	else
		if self._heartbeat then
			self._heartbeat:Disconnect()
			self._heartbeat = nil
		end
		AimController:StopAutoAttack()
		AimController:SetAimOverride(nil)
		self._moveDirection = nil
		local humanoid = player.Character and player.Character:FindFirstChildOfClass("Humanoid")
		if humanoid then
			humanoid:Move(Vector3.zero, false)
		end
		if controls then
			controls:Enable()
		end
	end
end

--[ Lifecycle ]--

function AutoPlayController.Start(self: typeof(AutoPlayController))
	self:_listenForThreats()

	-- Relic offers: take the first card at once (the server's own timer is
	-- the fallback).
	RelicNetwork.RelicOffered.On(function(value)
		if not self._active then
			return
		end
		local first = value.Relics[1]
		RelicNetwork.RelicOfferChosen.Fire({ OfferId = value.OfferId, RelicName = first })
	end)

	local function sync()
		self:_setActive(workspace:GetAttribute(AfkData.AUTOPLAY_ATTRIBUTE) == true)
	end
	workspace:GetAttributeChangedSignal(AfkData.AUTOPLAY_ATTRIBUTE):Connect(sync)
	sync()
end

return AutoPlayController
