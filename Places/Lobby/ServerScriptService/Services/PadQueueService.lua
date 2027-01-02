--!strict
--[[
	Module: PadQueueService.lua (Lobby)
	Description:
	The queue pads (2026-12-20): the three rock pads in the plaza
	(PAD_PREFIX models under workspace.IgnoreInstances, numbered west to
	east). The server watches who stands inside each pad's ring
	(PAD_RADIUS, the ring LobbyNpcAuraController bakes) and runs it:

	  IDLE      nobody owns it. A free player who steps in becomes its
	            host and has CHOOSE_SECONDS to pick a run on the Play
	            screen (the client opens it; the pad's billboard counts
	            down). Stepping out, or the time running out, frees the pad
	            (time out also nudges the host out of the ring).
	  CHOOSING  only the host may stand in it (no walls yet; anyone else
	            is nudged out).
	  LOBBY     the host picked a run (PadCreateLobby). Others join if
	            they meet its level (the dungeon's and the
	            difficulty's, MinLevel) and there is room; everyone else in
	            the server who could join gets a quick-join card
	            (PadInvite), which moves them onto the pad. Members are held
	            inside the ring until they press Exit (the host's Exit
	            closes the lobby). The host's Start launches the run with
	            whoever is in (MatchmakingService:LaunchGroup); a full
	            lobby launches on its own. The cards come down when the
	            lobby fills, starts or closes.
	            COUNTDOWN (2026-12-23, the user's call): a lobby lives
	            LOBBY_SECONDS at most, so nobody camps on a pad. When it
	            runs out the run starts with whoever is in (the board
	            shows "Starting in: N"). A start refused then (someone
	            busy, the matchmaker's refusal) tries again after
	            RETRY_SECONDS.

	WALLS (2026-12-20, the user's call): each pad has a ring of invisible
	wall segments just outside PAD_RADIUS (a hollow cylinder, PadWalls),
	solid only once the lobby exists (Lobby): while picking, the host can
	still walk off, which frees the pad. In a lobby nobody inside can walk
	out and nobody outside can walk in: it is joined through the
	quick-join card (which moves the player onto the pad), and left
	through Exit. Leaving through Exit, the lobby closing or the pick
	timing out sends the player to one of the town's LobbySpawnPoints
	(the user's call, 2026-12-20), not just outside the ring. The server's pull-back is only a
	fallback for someone who got past a wall anyway.

	"Free": not on another pad, not queued, not trading, and not in a
	party of two or more (a party queues from the Play screen together).

	Every pad's state goes to every client (PadsUpdated) on any change.
	Only players in this server join a pad lobby (the user's call,
	2026-12-20): it does not search other servers.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local TowerData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TowerData)
local MatchmakingData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MatchmakingData)
local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local TradeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TradeData)
local getPlayerLevel = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Player.getPlayerLevel)
local PartyNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Party)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)

local MatchmakingService = require(script.Parent.MatchmakingService)
local PartyService = require(script.Parent.PartyService)

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local PAD_PREFIX = "Heroes_Rock_Platform"
local FIND_TIMEOUT_SECONDS = 30
-- The pad's ring (LobbyNpcAuraController PAD_RING_RADIUS).
local PAD_RADIUS = 8.9
-- Held members are pulled back to this far from the centre.
local HOLD_RADIUS = PAD_RADIUS - 1.5
-- The walls: segments around the ring, their thickness and height
-- (studs). The inner face sits on PAD_RADIUS.
local WALL_SEGMENTS = 28
local WALL_THICKNESS = 1
local WALL_HEIGHT = 14
local WALLS_FOLDER_NAME = "PadWalls"
-- Where Exit sends a player: the town's spawn points (LobbyLandingService's),
-- standing this high over one.
local SPAWN_POINT_NAME = "LobbySpawnPoint"
local SPAWN_LIFT = 3.5
-- Where a nudge puts a player: just outside the ring.
local NUDGE_RADIUS = PAD_RADIUS + 3
-- Quick joiners land within this of the centre.
local ARRIVE_RADIUS = 4
-- Seconds the host has to pick a run.
local CHOOSE_SECONDS = 25
-- Seconds an open lobby waits before it starts on its own, and the wait
-- before trying again when that start is refused.
local LOBBY_SECONDS = 30
local RETRY_SECONDS = 10
-- How often the rings are checked.
local CHECK_SECONDS = 0.2
-- A refused player is told why at most this often (per player).
local REFUSAL_NOTICE_SECONDS = 4

--[ Types ]--

type Phase = "Idle" | "Choosing" | "Lobby"

type Pad = {
	id: number,
	center: Vector3,
	-- The pad's top surface (where a player stands).
	top: number,
	phase: Phase,
	host: Player?,
	endsAt: number,
	dungeonId: string,
	difficulty: string,
	squad: number,
	minLevel: number,
	-- The host first.
	members: { Player },
	-- Who holds an open quick-join card for it.
	invited: { [Player]: boolean },
	-- The run is starting (a refusal re-opens it).
	launching: boolean,
	-- The invisible ring wall, solid while the pad is not Idle, and
	-- whether it was last made solid (2026-12-20: written on change only).
	walls: { BasePart },
	wallsSolid: boolean,
}

--[ Service ]--

local PadQueueService = {
	Name = "PadQueueService",
	Dependencies = { MatchmakingService, PartyService, UserNotificationService } :: { any },
}

PadQueueService._pads = {} :: { Pad }
PadQueueService._padOf = {} :: { [Player]: Pad }
PadQueueService._noticeAt = {} :: { [Player]: number }

--[ Helpers ]--

local function now(): number
	return workspace:GetServerTimeNow()
end

local function notify(player: Player, title: string, text: string, color: Color3?)
	UserNotificationService:RequestUserNotification(player, {
		titleText = title,
		titleTextColor3 = color or NotificationColors.Error,
		text = text,
	})
end

local function rootOf(player: Player): BasePart?
	local character = player.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	return if root and root:IsA("BasePart") then root else nil
end

-- The flat offset from the pad's centre to `position`.
local function flatOffset(pad: Pad, position: Vector3): Vector3
	return Vector3.new(position.X - pad.center.X, 0, position.Z - pad.center.Z)
end

-- Moves `player` to `distance` from the pad's centre along their own
-- direction from it (any direction if they stand on the centre), at
-- their current height, facing the way they faced.
local function moveTo(pad: Pad, player: Player, distance: number)
	local root = rootOf(player)
	local character = player.Character
	if not root or not character then
		return
	end
	local offset = flatOffset(pad, root.Position)
	local direction = if offset.Magnitude > 0.05 then offset.Unit else Vector3.new(1, 0, 0)
	local target = Vector3.new(pad.center.X, root.Position.Y, pad.center.Z) + direction * distance
	local rotation = root.CFrame - root.CFrame.Position
	character:PivotTo(CFrame.new(target) * rotation)
end

-- The ring wall around a pad: WALL_SEGMENTS invisible blocks, the inner
-- face on PAD_RADIUS, from below the pad's top to WALL_HEIGHT above it.
-- Not queryable, so cameras, clicks and hitboxes go through it.
local function buildWalls(center: Vector3, top: number, parent: Instance): { BasePart }
	local walls: { BasePart } = {}
	local radius = PAD_RADIUS + WALL_THICKNESS / 2
	-- Each segment a little wider than its share, so the joins close.
	local width = 2 * math.pi * (PAD_RADIUS + WALL_THICKNESS) / WALL_SEGMENTS * 1.08
	for index = 1, WALL_SEGMENTS do
		local angle = (index - 1) / WALL_SEGMENTS * 2 * math.pi
		local offset = Vector3.new(math.sin(angle), 0, math.cos(angle)) * radius
		local position = Vector3.new(center.X, top - 2 + WALL_HEIGHT / 2, center.Z) + offset
		local wall = Instance.new("Part")
		wall.Name = "PadWall"
		wall.Anchored = true
		wall.CanCollide = false
		wall.CanQuery = false
		wall.CanTouch = false
		wall.CastShadow = false
		wall.Transparency = 1
		wall.Size = Vector3.new(width, WALL_HEIGHT, WALL_THICKNESS)
		wall.CFrame = CFrame.lookAt(position, Vector3.new(center.X, position.Y, center.Z))
		wall.Parent = parent
		table.insert(walls, wall)
	end
	return walls
end

-- Sends `player` to a random LobbySpawnPoint (the town's middle), or
-- just outside the pad if there are none.
local function toSpawn(pad: Pad, player: Player)
	local character = player.Character
	local ignore = workspace:FindFirstChild(IGNORE_INSTANCES_NAME)
	local points: { BasePart } = {}
	if ignore then
		for _, child in ignore:GetChildren() do
			if child.Name == SPAWN_POINT_NAME and child:IsA("BasePart") then
				table.insert(points, child)
			end
		end
	end
	if not character or #points == 0 then
		moveTo(pad, player, NUDGE_RADIUS)
		return
	end
	local point = points[math.random(1, #points)]
	local root = rootOf(player)
	local rotation = if root then root.CFrame - root.CFrame.Position else CFrame.identity
	character:PivotTo(CFrame.new(point.Position + Vector3.new(0, point.Size.Y / 2 + SPAWN_LIFT, 0)) * rotation)
end

local function minLevelOf(dungeonId: string, difficulty: string): number
	local dungeon = DungeonData[dungeonId]
	-- The Endless Tower (TowerData) has its own Level, not a tier's.
	if TowerData.IsKey(difficulty) then
		return math.max(dungeon and dungeon.unlockLevel or 1, TowerData.MIN_PLAYER_LEVEL)
	end
	local tier = DifficultyData.Tiers[difficulty]
	return math.max(dungeon and dungeon.unlockLevel or 1, tier and tier.minPlayerLevel or 1)
end

--[ State ]--

function PadQueueService._stateOf(_self: typeof(PadQueueService), pad: Pad): any
	local members = {}
	for _, member in pad.members do
		table.insert(members, member.UserId)
	end
	return {
		PadId = pad.id,
		Phase = pad.phase,
		HostUserId = if pad.host then pad.host.UserId else 0,
		EndsAt = pad.endsAt,
		DungeonId = pad.dungeonId,
		Difficulty = pad.difficulty,
		Squad = pad.squad,
		MinLevel = math.clamp(pad.minLevel, 0, 255),
		Members = members,
	}
end

function PadQueueService._broadcast(self: typeof(PadQueueService), only: Player?)
	local states = {}
	for _, pad in self._pads do
		table.insert(states, self:_stateOf(pad))
		-- Every change passes here, so the walls follow the phase; only a
		-- change of phase touches them (2026-12-20).
		local solid = pad.phase == "Lobby"
		if pad.wallsSolid ~= solid then
			pad.wallsSolid = solid
			for _, wall in pad.walls do
				wall.CanCollide = solid
			end
		end
	end
	if only then
		PartyNetwork.PadsUpdated.Fire(only, states)
	else
		PartyNetwork.PadsUpdated.FireAll(states)
	end
end

-- Why `player` can't use a pad now, or nil.
function PadQueueService._busy(self: typeof(PadQueueService), player: Player): string?
	if self._padOf[player] then
		return "You're already on a pad."
	end
	if MatchmakingService:IsQueued(player) then
		return "You're in a queue."
	end
	if TradeData.IsTrading(player) then
		return "You're in a trade."
	end
	local party = PartyService:GetParty(player)
	if party and #party.members > 1 then
		return "Your party queues together from the Play menu."
	end
	return nil
end

-- Tells `player` why they were turned away, at most every few seconds.
function PadQueueService._refuse(self: typeof(PadQueueService), player: Player, title: string, text: string)
	local last = self._noticeAt[player]
	if last and os.clock() - last < REFUSAL_NOTICE_SECONDS then
		return
	end
	self._noticeAt[player] = os.clock()
	notify(player, title, text)
end

-- Takes down every quick-join card for `pad`.
function PadQueueService._closeInvites(_self: typeof(PadQueueService), pad: Pad)
	for player in pad.invited do
		if player.Parent == Players then
			PartyNetwork.PadInvite.Fire(player, { PadId = pad.id, Open = false })
		end
	end
	table.clear(pad.invited)
end

-- Sends quick-join cards for `pad` to everyone who could join it.
function PadQueueService._sendInvites(self: typeof(PadQueueService), pad: Pad)
	for _, player in Players:GetPlayers() do
		if
			not pad.invited[player]
			and not table.find(pad.members, player)
			and self:_busy(player) == nil
			and getPlayerLevel(player) >= pad.minLevel
		then
			pad.invited[player] = true
			PartyNetwork.PadInvite.Fire(player, { PadId = pad.id, Open = true })
		end
	end
end

-- Frees `pad`: everyone on it is let go (nudged out when `nudge`).
function PadQueueService._reset(self: typeof(PadQueueService), pad: Pad, nudge: boolean)
	self:_closeInvites(pad)
	local members = table.clone(pad.members)
	if pad.phase == "Choosing" and pad.host and not table.find(members, pad.host) then
		table.insert(members, pad.host)
	end
	for _, member in members do
		if self._padOf[member] == pad then
			self._padOf[member] = nil
		end
		if nudge and member.Parent == Players then
			toSpawn(pad, member)
		end
	end
	pad.phase = "Idle"
	pad.host = nil
	pad.endsAt = 0
	pad.dungeonId = ""
	pad.difficulty = ""
	pad.squad = 0
	pad.minLevel = 0
	pad.members = {}
	pad.launching = false
	self:_broadcast()
end

--[ Phases ]--

function PadQueueService._startChoosing(self: typeof(PadQueueService), pad: Pad, player: Player)
	pad.phase = "Choosing"
	pad.host = player
	pad.endsAt = now() + CHOOSE_SECONDS
	self._padOf[player] = pad
	self:_broadcast()
end

function PadQueueService._join(self: typeof(PadQueueService), pad: Pad, player: Player)
	table.insert(pad.members, player)
	self._padOf[player] = pad
	if pad.invited[player] then
		pad.invited[player] = nil
		PartyNetwork.PadInvite.Fire(player, { PadId = pad.id, Open = false })
	end
	self:_broadcast()
	if #pad.members >= pad.squad then
		self:_launch(pad)
	end
end

function PadQueueService._launch(self: typeof(PadQueueService), pad: Pad)
	if pad.phase ~= "Lobby" or pad.launching or not pad.host then
		return
	end
	pad.launching = true
	self:_closeInvites(pad)
	local members = table.clone(pad.members)
	local started = MatchmakingService:LaunchGroup(pad.host, members, pad.dungeonId, pad.difficulty)
	if not started then
		pad.launching = false
		-- The countdown (if it got here) waits a little before trying again.
		pad.endsAt = math.max(pad.endsAt, now() + RETRY_SECONDS)
		self:_broadcast()
		if #pad.members < pad.squad then
			self:_sendInvites(pad)
		end
		return
	end
	-- The players are on their way (in Studio they stay: let them go).
	self:_reset(pad, RunService:IsStudio())
end

-- `player` leaves their pad (Exit, or leaving the server: `gone`).
function PadQueueService._leave(self: typeof(PadQueueService), player: Player, gone: boolean)
	local pad = self._padOf[player]
	if not pad or pad.launching then
		return
	end
	if pad.host == player then
		if pad.phase == "Lobby" then
			for _, member in pad.members do
				if member ~= player and member.Parent == Players then
					notify(member, "Lobby Closed", "The host closed the lobby.", NotificationColors.System)
				end
			end
		end
		self:_reset(pad, true)
		return
	end
	local index = table.find(pad.members, player)
	if index then
		table.remove(pad.members, index)
	end
	self._padOf[player] = nil
	if not gone then
		toSpawn(pad, player)
	end
	self:_broadcast()
	self:_sendInvites(pad)
end

--[ Requests ]--

function PadQueueService._onCreateLobby(self: typeof(PadQueueService), player: Player, request: any)
	local pad = self._padOf[player]
	if not pad or pad.id ~= request.PadId or pad.phase ~= "Choosing" or pad.host ~= player then
		return
	end
	local dungeon = DungeonData[request.DungeonId]
	-- A tier, or the Endless Tower's key (a mode that queues like one).
	local queueable = DifficultyData.IsValid(request.Difficulty)
		or (TowerData.ENABLED and TowerData.IsKey(request.Difficulty))
	if not dungeon or type(dungeon.placeId) ~= "number" or not queueable then
		return
	end
	local squad = math.floor(request.Squad)
	if squad < MatchmakingData.MIN_SQUAD or squad > MatchmakingData.MAX_SQUAD then
		return
	end
	local refused = MatchmakingService:Refusal({ player }, request.DungeonId, request.Difficulty)
	-- (That yielded: the host may have left or timed out meanwhile.)
	if self._padOf[player] ~= pad or pad.phase ~= "Choosing" then
		return
	end
	if refused then
		notify(player, "Can't Queue", refused)
		return
	end
	pad.phase = "Lobby"
	pad.dungeonId = request.DungeonId
	pad.difficulty = request.Difficulty
	pad.squad = squad
	pad.minLevel = minLevelOf(request.DungeonId, request.Difficulty)
	pad.members = { player }
	pad.endsAt = now() + LOBBY_SECONDS
	self:_broadcast()
	if #pad.members >= pad.squad then
		self:_launch(pad)
	else
		self:_sendInvites(pad)
	end
end

function PadQueueService._onStart(self: typeof(PadQueueService), player: Player)
	local pad = self._padOf[player]
	if pad and pad.host == player then
		self:_launch(pad)
	end
end

function PadQueueService._onQuickJoin(self: typeof(PadQueueService), player: Player, padId: number)
	local pad = self._pads[padId]
	if not pad then
		return
	end
	pad.invited[player] = nil
	if pad.phase ~= "Lobby" or pad.launching then
		notify(player, "Quick Join", "That lobby has closed.")
		return
	end
	if #pad.members >= pad.squad then
		notify(player, "Quick Join", "That lobby is full.")
		return
	end
	local busy = self:_busy(player)
	if busy then
		notify(player, "Quick Join", busy)
		return
	end
	if getPlayerLevel(player) < pad.minLevel then
		notify(player, "Quick Join", ("You need Level %d for this run."):format(pad.minLevel))
		return
	end
	local character = player.Character
	if character then
		local angle = math.random() * math.pi * 2
		local spot = pad.center + Vector3.new(math.cos(angle), 0, math.sin(angle)) * (math.random() * ARRIVE_RADIUS)
		character:PivotTo(CFrame.new(Vector3.new(spot.X, pad.top + 3.5, spot.Z)))
	end
	self:_join(pad, player)
end

--[ The ring check ]--

function PadQueueService._padAt(self: typeof(PadQueueService), position: Vector3): Pad?
	for _, pad in self._pads do
		if flatOffset(pad, position).Magnitude < PAD_RADIUS and math.abs(position.Y - pad.top) < 8 then
			return pad
		end
	end
	return nil
end

function PadQueueService._check(self: typeof(PadQueueService))
	local time = now()
	for _, pad in self._pads do
		if pad.phase == "Choosing" and time >= pad.endsAt then
			local host = pad.host
			if host then
				notify(host, "Time's Up", "Step on a pad again to set up a lobby.", NotificationColors.System)
			end
			self:_reset(pad, true)
		elseif pad.phase == "Lobby" and not pad.launching and pad.endsAt > 0 and time >= pad.endsAt then
			-- (The launch yields; the rings keep being checked meanwhile.)
			task.spawn(function()
				self:_launch(pad)
			end)
		end
	end
	for _, player in Players:GetPlayers() do
		local root = rootOf(player)
		if not root then
			continue
		end
		local mine = self._padOf[player]
		-- No dodging out through the wall while held in a lobby (the
		-- dodge passes through it). Written only on change.
		local character = player.Character
		local locked = mine ~= nil and mine.phase == "Lobby"
		if character and (character:GetAttribute(Attributes.DodgeLocked) == true) ~= locked then
			character:SetAttribute(Attributes.DodgeLocked, if locked then true else nil)
		end
		if mine then
			local distance = flatOffset(mine, root.Position).Magnitude
			if mine.phase == "Choosing" and distance >= PAD_RADIUS then
				-- Walked off before setting up the lobby: the pad is free.
				self:_reset(mine, false)
			elseif mine.phase == "Lobby" and not mine.launching and distance >= PAD_RADIUS + WALL_THICKNESS + 1 then
				-- Past the wall somehow (it normally holds everyone in):
				-- pulled back. Exit is the way out.
				moveTo(mine, player, HOLD_RADIUS)
			end
			continue
		end
		local pad = self:_padAt(root.Position)
		if not pad or pad.launching then
			continue
		end
		if pad.phase == "Idle" then
			local busy = self:_busy(player)
			if busy then
				moveTo(pad, player, NUDGE_RADIUS)
				self:_refuse(player, "Queue Pad", busy)
			else
				self:_startChoosing(pad, player)
			end
		elseif pad.phase == "Choosing" then
			moveTo(pad, player, NUDGE_RADIUS)
			local host = pad.host
			self:_refuse(
				player,
				"Queue Pad",
				("%s is setting up a lobby."):format(if host then host.DisplayName else "Someone")
			)
		else
			local busy = self:_busy(player)
			if #pad.members >= pad.squad then
				moveTo(pad, player, NUDGE_RADIUS)
				self:_refuse(player, "Queue Pad", "That lobby is full.")
			elseif getPlayerLevel(player) < pad.minLevel then
				moveTo(pad, player, NUDGE_RADIUS)
				self:_refuse(player, "Queue Pad", ("You need Level %d for this run."):format(pad.minLevel))
			elseif busy then
				moveTo(pad, player, NUDGE_RADIUS)
				self:_refuse(player, "Queue Pad", busy)
			else
				self:_join(pad, player)
			end
		end
	end
end

--[ Lifecycle ]--

function PadQueueService._findPads(self: typeof(PadQueueService))
	local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, FIND_TIMEOUT_SECONDS)
	if not ignore then
		return
	end
	local found: { Model } = {}
	for _, descendant in ignore:GetDescendants() do
		if descendant:IsA("Model") and string.sub(descendant.Name, 1, #PAD_PREFIX) == PAD_PREFIX then
			table.insert(found, descendant)
		end
	end
	table.sort(found, function(a: Model, b: Model)
		return a:GetPivot().Position.X < b:GetPivot().Position.X
	end)
	local folder = Instance.new("Folder")
	folder.Name = WALLS_FOLDER_NAME
	folder.Parent = ignore
	for index, model in found do
		local box, size = model:GetBoundingBox()
		local top = box.Position.Y + size.Y / 2
		table.insert(self._pads, {
			id = index,
			center = box.Position,
			top = top,
			phase = "Idle",
			host = nil,
			endsAt = 0,
			dungeonId = "",
			difficulty = "",
			squad = 0,
			minLevel = 0,
			members = {},
			invited = {},
			launching = false,
			walls = buildWalls(box.Position, top, folder),
			wallsSolid = false,
		})
	end
end

function PadQueueService.Start(self: typeof(PadQueueService))
	PartyNetwork.PadCreateLobby.On(function(player: Player, request)
		self:_onCreateLobby(player, request)
	end)
	PartyNetwork.PadStart.On(function(player: Player)
		self:_onStart(player)
	end)
	PartyNetwork.PadExit.On(function(player: Player)
		self:_leave(player, false)
	end)
	PartyNetwork.PadQuickJoin.On(function(player: Player, padId: number)
		self:_onQuickJoin(player, padId)
	end)
	Players.PlayerAdded:Connect(function(player: Player)
		self:_broadcast(player)
	end)
	Players.PlayerRemoving:Connect(function(player: Player)
		self:_leave(player, true)
		self._noticeAt[player] = nil
		for _, pad in self._pads do
			pad.invited[player] = nil
		end
	end)
	task.spawn(function()
		self:_findPads()
		for _, player in Players:GetPlayers() do
			self:_broadcast(player)
		end
		while true do
			task.wait(CHECK_SECONDS)
			local ok, err = pcall(function()
				self:_check()
			end)
			if not ok then
				warn("[PadQueueService] " .. tostring(err))
			end
		end
	end)
end

return PadQueueService
