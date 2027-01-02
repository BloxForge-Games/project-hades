--!strict
--[[
	Module: MatchmakingService.lua (Lobby)
	Description:
	The cross-server dungeon queue (2026-10-28). A party (or a solo
	player) queues for a dungeon, a difficulty and a squad size; players
	queued for the same three across every hub server are grouped until the
	squad is full, then sent together into a reserved server only they can
	enter (DungeonRosterService in the Dungeons place enforces that).

	  TICKET   one per queued party, in MemoryStore (MatchmakingData
	           QUEUE_MAP_PREFIX): its size, its user ids, its server and
	           when it queued. Its server refreshes it every TICKET_REFRESH
	           seconds; a dead server's tickets lapse on their own.
	  MATCHER  every MATCH_INTERVAL seconds, for each queue its players are
	           in, a server tries to take that queue's lock (LOCK_MAP). The
	           holder reads the queue oldest first and forms squads that
	           fill exactly: the oldest ticket, then the next ones that fit.
	           It claims each ticket (an UpdateAsync that fails if the
	           ticket was cancelled or claimed), reserves a server, writes
	           its roster (ROSTER_MAP), stamps the match on the tickets and
	           announces it (MessagingService MATCH_TOPIC).
	  LAUNCH   the server owning a ticket teleports its players with the
	           access code, from the announcement or, if that is lost, from
	           the stamp its next refresh finds.

	A party whose size equals the squad skips the queue and launches at
	once. A queue waits until it fills; the X on the pill leaves it. A
	party that changes while queued leaves the queue.

	START NOW (2026-12-13, the user's call: a run can always start short).
	The leader's Start Now flags the ticket (startNow, in MemoryStore too).
	The matcher, after its exact squads, builds one more squad around each
	flagged ticket from the oldest open tickets that fit (see SHORT SQUAD
	OFFERS), and launches it however full it is. The dungeon already scales enemies and waves to
	its active players (EnemyScalingService, MobSpawnService). A short
	squad does not feed the wait estimate (it did not fill).

	SHORT SQUAD OFFERS (2026-12-13, the user's call: nobody is pulled into
	a short run without saying yes). A ticket queued with "Allow short
	squads" off (allowShort false) is never part of a Start Now squad. One
	with it on is OFFERED the seat first: the matcher stamps an offer on
	it (anchor = the Start Now ticket, OFFER_SECONDS to answer) and
	announces it (OFFER_TOPIC; the owner's refresh finds the stamp if the
	message is lost). The leader's Join stamps `accepted`; Decline or
	silence stamps `declined` for that anchor and the ticket stays queued.
	The Start Now squad launches once none of its offers is open, with
	everyone who said yes. Another Start Now ticket joins without asking.

	WAIT (2026-12-12): every formed match folds its tickets' average wait
	into the queue's rolling estimate (MatchmakingData WAIT_MAP), which a
	new ticket reads and the pill shows. A ticket still searching after
	SLOW_QUEUE_SECONDS gets one notification suggesting Solo or friends.

	Closed testing (2026-10-30): every player in the party must hold
	Constants.QUEUE_MIN_GROUP_RANK in the game's group to queue.

	QUEUE PADS (2026-12-20): a pad lobby (PadQueueService) launches its
	players at once through LaunchGroup: the same checks as StartQueue,
	then the full-squad path, whatever the count.

	Studio cannot teleport: a match there is announced and the queue
	cleared instead.
]]

local GroupService = game:GetService("GroupService")
local HttpService = game:GetService("HttpService")
local MemoryStoreService = game:GetService("MemoryStoreService")
local MessagingService = game:GetService("MessagingService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")
local TeleportService = game:GetService("TeleportService")

local Constants = require(ReplicatedStorage.Submodules.Core.Shared.Data.Constants)
local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local TradeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TradeData)
local PartyNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Party)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)
local AnalyticsService = require(ServerScriptService.Submodules.Core.Source.Services.AnalyticsService)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local TowerData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TowerData)
local MatchmakingData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MatchmakingData)
local getPlayerLevel = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Player.getPlayerLevel)
local dungeonProgress = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.dungeonProgress)
local arcaneIndex = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Arcane.arcaneIndex)

local PartyService = require(script.Parent.PartyService)
local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local reserveRunServer = require(ServerScriptService.Submodules.Core.Source.Functions.reserveRunServer)

-- Seconds the "Match found" pill shows before the teleport.
local LAUNCH_DELAY = 1.5

type Ticket = {
	id: string,
	queueKey: string,
	dungeonId: string,
	difficulty: string,
	squad: number,
	players: { Player },
	leader: Player,
	startedAt: number,
	-- Set once a match was found for it: it no longer refreshes or cancels.
	launched: boolean,
	-- The match it is launching into.
	launchedMatch: string?,
	-- The queue's recent fill time (WAIT_MAP), nil while unknown.
	estimatedWait: number?,
	-- The slow-queue notice was sent.
	slowNotified: boolean,
	-- The leader pressed Start Now: launch with whoever is matched.
	startNow: boolean,
	-- Queued with "Allow short squads" on: may be offered a Start Now seat.
	allowShort: boolean,
	-- The open short-squad offer, nil when none.
	offer: LocalOffer?,
	-- Anchors whose offers this ticket declined or let lapse.
	declined: { [string]: boolean },
	-- The roster's mode for the run server (TutorialData.ROSTER_MODE).
	mode: string?,
}

-- What a ticket holds in MemoryStore.
type StoredTicket = {
	size: number,
	userIds: { number },
	leaderUserId: number,
	jobId: string,
	createdAt: number,
	claim: string?,
	claimedAt: number?,
	match: Match?,
	startNow: boolean?,
	allowShort: boolean?,
	-- A seat offered in a Start Now squad (SHORT SQUAD OFFERS).
	offer: StoredOffer?,
	-- The anchor whose offer the leader accepted.
	accepted: string?,
	-- Anchors whose offers it declined or let lapse.
	declined: { [string]: boolean }?,
}

-- A short-squad offer as the matcher stamps it: the Start Now ticket it
-- is for, the players the squad would have, and when it lapses.
type StoredOffer = { anchor: string, filled: number, expiresAt: number }
-- ...and as the ticket's own server holds it.
type LocalOffer = { anchor: string, filled: number, expiresAt: number, accepted: boolean }

type Entry = { key: string, value: StoredTicket }

type Match = {
	matchId: string,
	placeId: number,
	accessCode: string,
	dungeonId: string,
	difficulty: string,
	leaderUserId: number,
	tickets: { string },
	-- Players in the match (below the squad after a Start Now).
	size: number,
}

local MatchmakingService = {
	Name = "MatchmakingService",
	Dependencies = { PartyService, UserNotificationService } :: { any },
}

-- Tickets this server owns, by id.
MatchmakingService._tickets = {} :: { [string]: Ticket }
MatchmakingService._ticketOf = {} :: { [Player]: Ticket }

--[ Helpers ]--

local function notify(player: Player, title: string, text: string, color: Color3?)
	UserNotificationService:RequestUserNotification(player, {
		titleText = title,
		titleTextColor3 = color or NotificationColors.Error,
		text = text,
	})
end

-- What a queue's `difficulty` may be: a DifficultyData tier, or the
-- Endless Tower's key (TowerData.KEY, 2026-12-27), a game mode that
-- queues, matches and teleports exactly like one.
local function isQueueable(difficulty: any): boolean
	return DifficultyData.IsValid(difficulty) or (TowerData.ENABLED and TowerData.IsKey(difficulty))
end

local function queueKey(dungeonId: string, difficulty: string, squad: number): string
	return ("%s|%s|%d"):format(dungeonId, difficulty, squad)
end

local function queueMap(key: string): MemoryStoreSortedMap
	return MemoryStoreService:GetSortedMap(MatchmakingData.QUEUE_MAP_PREFIX .. key)
end

local function now(): number
	return workspace:GetServerTimeNow()
end

local SQUAD_NAMES = { [2] = "Duo", [3] = "Trio", [4] = "Quad" }

-- The queue's recent fill time in seconds, or nil (none, or unreadable).
local function readWait(key: string): number?
	local ok, stored = pcall(function()
		return MemoryStoreService:GetSortedMap(MatchmakingData.WAIT_MAP):GetAsync(key)
	end)
	if ok and type(stored) == "number" then
		return stored
	end
	return nil
end

-- Folds one match's average wait into the queue's estimate.
local function recordWait(key: string, seconds: number)
	pcall(function()
		MemoryStoreService:GetSortedMap(MatchmakingData.WAIT_MAP):UpdateAsync(key, function(old: number?)
			if type(old) ~= "number" then
				return seconds
			end
			return old + (seconds - old) * MatchmakingData.WAIT_SMOOTHING
		end, MatchmakingData.WAIT_SECONDS)
	end)
end

--[ Queue state to clients ]--

function MatchmakingService._sendState(
	_self: typeof(MatchmakingService),
	ticket: Ticket,
	status: string,
	matched: number
)
	local state = {
		DungeonId = ticket.dungeonId,
		Difficulty = ticket.difficulty,
		Squad = ticket.squad,
		StartedAt = ticket.startedAt,
		Matched = matched,
		Status = status :: any,
		EstimatedWait = ticket.estimatedWait,
		StartingNow = ticket.startNow,
		Offer = if ticket.offer
			then {
				Filled = ticket.offer.filled,
				ExpiresAt = ticket.offer.expiresAt,
				Accepted = ticket.offer.accepted,
			}
			else nil,
	}
	for _, player in ticket.players do
		if player.Parent == Players then
			PartyNetwork.QueueUpdated.Fire(player, state)
		end
	end
end

-- Forgets a ticket locally and tells its players they are out of queue.
function MatchmakingService._drop(self: typeof(MatchmakingService), ticket: Ticket)
	if self._tickets[ticket.id] ~= ticket then
		return
	end
	self._tickets[ticket.id] = nil
	for _, player in ticket.players do
		if self._ticketOf[player] == ticket then
			self._ticketOf[player] = nil
		end
		if player.Parent == Players then
			PartyNetwork.QueueUpdated.Fire(player, nil)
		end
	end
end

--[ Starting and leaving ]--

-- Whether `player` holds the group rank to queue (Constants
-- QUEUE_MIN_GROUP_RANK), read the way the chat commands read it
-- (GroupService:GetGroupsAsync, a web call). Nil when it could not be
-- read; the caller refuses then (never grants).
local function canQueue(player: Player): boolean?
	-- 0 = open to everyone: no web call, so a failed read cannot refuse.
	if Constants.QUEUE_MIN_GROUP_RANK <= 0 then
		return true
	end
	local ok, groups = pcall(function()
		return GroupService:GetGroupsAsync(player.UserId)
	end)
	if not ok or typeof(groups) ~= "table" then
		warn(("[MatchmakingService] GetGroupsAsync failed for %s: %s"):format(player.Name, tostring(groups)))
		return nil
	end
	for _, group in groups :: { any } do
		if group.Id == Constants.GROUP_ID then
			return (tonumber(group.Rank) or 0) >= Constants.QUEUE_MIN_GROUP_RANK
		end
	end
	return false
end

-- Why `players` may not queue this run, or nil. Yields (the group rank).
-- THE DIFFICULTY IS THE LEADER'S (2026-12-15, the user's call): `leader`
-- may queue a difficulty their Level OR their clears open
-- (dungeonProgress.getPlayableRank), and the party plays it; each member
-- needed the tier's Level before.
local function refusal(players: { Player }, leader: Player, dungeonId: string, difficulty: string): string?
	local dungeon = DungeonData[dungeonId]
	local tier = DifficultyData.Tiers[difficulty]
	-- An unshipped dungeon is closed to everyone (2026-12-12).
	if not arcaneIndex.isDungeonReleased(dungeonId) then
		return ("%s is coming soon."):format(dungeon.displayName)
	end
	for _, player in players do
		local allowed = canQueue(player)
		if allowed == nil then
			return ("Couldn't check %s's group rank. Try again."):format(player.DisplayName)
		end
		if not allowed then
			return if #players == 1
				then "Dungeons are only open to the dev team right now."
				else ("%s can't queue: dungeons are only open to the dev team right now."):format(
					player.DisplayName
				)
		end
		local level = getPlayerLevel(player)
		if level < (dungeon.unlockLevel or 1) then
			return ("%s needs Level %d for %s."):format(player.DisplayName, dungeon.unlockLevel, dungeon.displayName)
		end
	end
	-- The Endless Tower opens at a Level, the leader's (TowerData).
	if TowerData.IsKey(difficulty) then
		if getPlayerLevel(leader) < TowerData.MIN_PLAYER_LEVEL then
			return ("%s needs Level %d for the %s."):format(
				leader.DisplayName,
				TowerData.MIN_PLAYER_LEVEL,
				TowerData.DISPLAY_NAME
			)
		end
		return nil
	end
	local profile = DataService:GetProfileData(leader)
	local progress = if profile and type(profile.DungeonProgress) == "table" then profile.DungeonProgress else nil
	local playable = dungeonProgress.getPlayableRank(progress, dungeonId, getPlayerLevel(leader))
	if (DifficultyData.Rank(difficulty) or 1) > playable then
		local below = DifficultyData.FromRank((DifficultyData.Rank(difficulty) or 1) - 1)
		return ("%s needs Level %d or a full %s clear for %s."):format(
			leader.DisplayName,
			tier.minPlayerLevel or 1,
			DifficultyData.DisplayName(below),
			DifficultyData.DisplayName(difficulty)
		)
	end
	return nil
end

function MatchmakingService.StartQueue(
	self: typeof(MatchmakingService),
	player: Player,
	dungeonId: string,
	difficulty: string,
	squad: number,
	allowShort: boolean
)
	local dungeon = DungeonData[dungeonId]
	if not dungeon or type(dungeon.placeId) ~= "number" or not isQueueable(difficulty) then
		return
	end
	if squad < MatchmakingData.MIN_SQUAD or squad > MatchmakingData.MAX_SQUAD then
		return
	end
	if not PartyService:IsLeader(player) then
		notify(player, "Party", "Only your party leader can start the queue.")
		return
	end
	local players = PartyService:GetGroup(player)
	-- Nobody queues mid-trade (the teleport would strand the trade).
	for _, member in players do
		if TradeData.IsTrading(member) then
			notify(player, "Can't Queue", ("%s is in a trade."):format(member.DisplayName))
			return
		end
	end
	if #players > squad then
		notify(player, "Squad Too Small", ("Your party has %d players: pick a bigger squad."):format(#players))
		return
	end
	local refused = refusal(players, player, dungeonId, difficulty)
	if refused then
		notify(player, "Can't Queue", refused)
		return
	end

	-- Play Again (2026-12-14): the leader's last accepted queue, which
	-- the Play screen offers back in one click. Optional, server-owned.
	DataService:SetProfileValue(player, "LastQueue", {
		DungeonId = dungeonId,
		Difficulty = difficulty,
		Squad = squad,
	})

	-- A new queue replaces the party's old one.
	local old = self._ticketOf[player]
	if old then
		self:CancelQueue(player)
	end

	local ticket: Ticket = {
		id = HttpService:GenerateGUID(false),
		queueKey = queueKey(dungeonId, difficulty, squad),
		dungeonId = dungeonId,
		difficulty = difficulty,
		squad = squad,
		players = players,
		leader = player,
		startedAt = now(),
		launched = false,
		launchedMatch = nil,
		estimatedWait = nil,
		slowNotified = false,
		startNow = false,
		allowShort = allowShort,
		offer = nil,
		declined = {},
	}
	self._tickets[ticket.id] = ticket
	for _, member in players do
		self._ticketOf[member] = ticket
		AnalyticsService:Queued(member)
	end

	-- Already a full squad: no one else to wait for.
	if #players == squad then
		self:_launchNow(ticket)
		return
	end

	self:_sendState(ticket, "Searching", #players)
	task.spawn(function()
		self:_writeTicket(ticket)
	end)
	task.spawn(function()
		local estimate = readWait(ticket.queueKey)
		if estimate and self._tickets[ticket.id] == ticket and not ticket.launched then
			ticket.estimatedWait = estimate
			self:_sendState(ticket, "Searching", #players)
		end
	end)
end

-- Reserves a server for `ticket` and sends its players now (a full
-- squad, or a queue pad's lobby).
function MatchmakingService._launchNow(self: typeof(MatchmakingService), ticket: Ticket)
	ticket.launched = true
	self:_sendState(ticket, "Found", ticket.squad)
	task.spawn(function()
		local match = self:_reserve(
			ticket.dungeonId,
			ticket.difficulty,
			ticket.leader.UserId,
			{ ticket.id },
			self:_userIds(ticket.players),
			nil,
			ticket.mode
		)
		if match then
			self:_launch(ticket, match)
		else
			for _, member in ticket.players do
				notify(member, "Queue Failed", "Couldn't open a dungeon server. Try again.")
			end
			self:_drop(ticket)
		end
	end)
end

-- Whether `player` is in a queue (searching or launching).
function MatchmakingService.IsQueued(self: typeof(MatchmakingService), player: Player): boolean
	return self._ticketOf[player] ~= nil
end

-- Why `players` could not run `dungeonId` on `difficulty`, or nil (the
-- release, rank and level checks; yields).
function MatchmakingService.Refusal(
	_self: typeof(MatchmakingService),
	players: { Player },
	dungeonId: string,
	difficulty: string
): string?
	local leader = players[1]
	if not leader or not DungeonData[dungeonId] or not isQueueable(difficulty) then
		return "That dungeon can't be played."
	end
	-- The first player leads (the difficulty is the leader's, see refusal).
	return refusal(players, leader, dungeonId, difficulty)
end

-- A queue pad's lobby (PadQueueService): `players` (this server, `leader`
-- among them) launch into `dungeonId` on `difficulty` now, however many.
-- Returns whether the launch began; on a refusal everyone is told why.
function MatchmakingService.LaunchGroup(
	self: typeof(MatchmakingService),
	leader: Player,
	players: { Player },
	dungeonId: string,
	difficulty: string,
	mode: string?
): boolean
	local dungeon = DungeonData[dungeonId]
	if not dungeon or type(dungeon.placeId) ~= "number" or not isQueueable(difficulty) then
		return false
	end
	for _, member in players do
		if TradeData.IsTrading(member) or self._ticketOf[member] then
			notify(leader, "Can't Start", ("%s is busy (trading or queued)."):format(member.DisplayName))
			return false
		end
	end
	local refused = refusal(players, leader, dungeonId, difficulty)
	if refused then
		for _, member in players do
			notify(member, "Can't Start", refused)
		end
		return false
	end
	local ticket: Ticket = {
		id = HttpService:GenerateGUID(false),
		queueKey = queueKey(dungeonId, difficulty, #players),
		dungeonId = dungeonId,
		difficulty = difficulty,
		squad = #players,
		players = players,
		leader = leader,
		startedAt = now(),
		launched = false,
		launchedMatch = nil,
		estimatedWait = nil,
		slowNotified = false,
		startNow = false,
		allowShort = false,
		offer = nil,
		declined = {},
		mode = mode,
	}
	self._tickets[ticket.id] = ticket
	for _, member in players do
		self._ticketOf[member] = ticket
		AnalyticsService:Queued(member)
	end
	self:_launchNow(ticket)
	return true
end

-- Tells a ticket's players once that their queue is slow.
function MatchmakingService._checkSlow(_self: typeof(MatchmakingService), ticket: Ticket)
	if ticket.slowNotified or ticket.launched then
		return
	end
	if now() - ticket.startedAt < MatchmakingData.SLOW_QUEUE_SECONDS then
		return
	end
	ticket.slowNotified = true
	local text = ("Few players are queuing for %s right now. Press Start Now to go with who you have: the dungeon scales to your squad."):format(
		SQUAD_NAMES[ticket.squad] or "this squad"
	)
	for _, player in ticket.players do
		if player.Parent == Players then
			notify(player, "Still Searching", text, NotificationColors.System)
		end
	end
end

-- Leaves the queue for `player`'s whole party.
function MatchmakingService.CancelQueue(self: typeof(MatchmakingService), player: Player)
	local ticket = self._ticketOf[player]
	if not ticket or ticket.launched then
		return
	end
	self:_drop(ticket)
	task.spawn(function()
		pcall(function()
			queueMap(ticket.queueKey):RemoveAsync(ticket.id)
		end)
	end)
	for _, member in ticket.players do
		if member ~= player and member.Parent == Players then
			notify(member, "Queue", ("%s left the queue."):format(player.DisplayName), NotificationColors.System)
		end
	end
end

-- Start Now: the leader launches the queued run with whoever is matched.
function MatchmakingService.StartNow(self: typeof(MatchmakingService), player: Player)
	local ticket = self._ticketOf[player]
	if not ticket or ticket.launched or ticket.startNow then
		return
	end
	if ticket.leader ~= player then
		notify(player, "Party", "Only your party leader can start the run.")
		return
	end
	ticket.startNow = true
	-- Now the anchor of its own squad: any seat it was offered is moot.
	ticket.offer = nil
	self:_sendState(ticket, "Searching", #ticket.players)
	task.spawn(function()
		-- A failed write is healed by the next refresh, which stamps the
		-- flag too; a claimed ticket is being matched already.
		pcall(function()
			queueMap(ticket.queueKey):UpdateAsync(ticket.id, function(stored: StoredTicket?, sortKey)
				if stored == nil or stored.claim or stored.match then
					return nil
				end
				stored.startNow = true
				return stored, sortKey
			end, MatchmakingData.TICKET_SECONDS)
		end)
		if self._tickets[ticket.id] == ticket and not ticket.launched then
			self:_matchQueue(ticket.queueKey)
		end
	end)
end

-- The leader's answer to a short-squad offer: Join (true) or Decline.
function MatchmakingService.AnswerOffer(self: typeof(MatchmakingService), player: Player, accept: boolean)
	local ticket = self._ticketOf[player]
	local offer = if ticket then ticket.offer else nil
	if not ticket or not offer or ticket.launched or offer.accepted then
		return
	end
	if ticket.leader ~= player then
		notify(player, "Party", "Only your party leader can answer.")
		return
	end
	if accept then
		offer.accepted = true
	else
		ticket.offer = nil
		ticket.declined[offer.anchor] = true
	end
	self:_sendState(ticket, "Searching", #ticket.players)
	task.spawn(function()
		local stamped, claimed = false, false
		pcall(function()
			queueMap(ticket.queueKey):UpdateAsync(ticket.id, function(stored: StoredTicket?, sortKey)
				stamped, claimed = false, false
				if stored == nil then
					return nil
				end
				if stored.claim or stored.match then
					claimed = true
					return nil
				end
				local storedOffer = stored.offer
				if not storedOffer or storedOffer.anchor ~= offer.anchor then
					return nil
				end
				if accept then
					stored.accepted = offer.anchor
				else
					local declined = stored.declined or {}
					declined[offer.anchor] = true
					stored.declined = declined
					stored.offer = nil
				end
				stamped = true
				return stored, sortKey
			end, MatchmakingData.TICKET_SECONDS)
		end)
		if not accept or self._tickets[ticket.id] ~= ticket or ticket.launched then
			return
		end
		if stamped then
			self:_matchQueue(ticket.queueKey)
		elseif not claimed and ticket.offer == offer then
			-- Too late: the offer lapsed or its squad already left.
			ticket.offer = nil
			ticket.declined[offer.anchor] = true
			self:_sendState(ticket, "Searching", #ticket.players)
			notify(player, "Squad", "That squad already left. You're still in the queue.", NotificationColors.System)
		end
	end)
end

-- Brings a ticket's offer in line with its stamp (or the announcement):
-- takes a new offer, and drops one that lapsed (an accepted one a little
-- later, in case its squad never launched).
function MatchmakingService._syncOffer(self: typeof(MatchmakingService), ticket: Ticket, offer: StoredOffer?)
	if ticket.launched or ticket.startNow or not ticket.allowShort then
		return
	end
	local current = ticket.offer
	local time = now()
	if
		offer
		and offer.expiresAt > time
		and not ticket.declined[offer.anchor]
		and (current == nil or current.anchor ~= offer.anchor)
	then
		ticket.offer = {
			anchor = offer.anchor,
			filled = offer.filled,
			expiresAt = offer.expiresAt,
			accepted = false,
		}
		self:_sendState(ticket, "Searching", #ticket.players)
		if ticket.leader.Parent == Players then
			notify(
				ticket.leader,
				"Squad Starting",
				("A %d/%d squad is starting now. Join it from the queue bar."):format(offer.filled, ticket.squad),
				NotificationColors.System
			)
		end
	elseif current and time > current.expiresAt + (if current.accepted then MatchmakingData.OFFER_SECONDS else 0) then
		ticket.offer = nil
		ticket.declined[current.anchor] = true
		self:_sendState(ticket, "Searching", #ticket.players)
	end
end

--[ MemoryStore tickets ]--

function MatchmakingService._userIds(_self: typeof(MatchmakingService), players: { Player }): { number }
	local ids = {}
	for _, player in players do
		table.insert(ids, player.UserId)
	end
	return ids
end

function MatchmakingService._writeTicket(self: typeof(MatchmakingService), ticket: Ticket)
	local stored: StoredTicket = {
		size = #ticket.players,
		userIds = self:_userIds(ticket.players),
		leaderUserId = ticket.leader.UserId,
		jobId = game.JobId,
		createdAt = ticket.startedAt,
		startNow = ticket.startNow,
		allowShort = ticket.allowShort,
	}
	local ok, err = pcall(function()
		queueMap(ticket.queueKey):SetAsync(ticket.id, stored, MatchmakingData.TICKET_SECONDS, ticket.startedAt)
	end)
	if not ok then
		warn(("[MatchmakingService] Ticket write failed: %s"):format(tostring(err)))
	end
end

-- Refreshes a ticket's lifetime, picks up a match stamped on it, and frees
-- a claim whose matcher died. Recreates a ticket that lapsed.
function MatchmakingService._refreshTicket(self: typeof(MatchmakingService), ticket: Ticket)
	local found: Match? = nil
	local offer: StoredOffer? = nil
	local ok, err = pcall(function()
		queueMap(ticket.queueKey):UpdateAsync(ticket.id, function(stored: StoredTicket?, sortKey)
			if self._tickets[ticket.id] ~= ticket or ticket.launched then
				return nil
			end
			if stored == nil then
				return {
					size = #ticket.players,
					userIds = self:_userIds(ticket.players),
					leaderUserId = ticket.leader.UserId,
					jobId = game.JobId,
					createdAt = ticket.startedAt,
					startNow = ticket.startNow,
					allowShort = ticket.allowShort,
				},
					ticket.startedAt
			end
			if stored.match then
				found = stored.match
				return nil
			end
			if stored.claim and (stored.claimedAt or 0) + MatchmakingData.CLAIM_SECONDS < now() then
				stored.claim = nil
				stored.claimedAt = nil
			end
			if ticket.startNow then
				stored.startNow = true
			end
			stored.allowShort = ticket.allowShort
			offer = stored.offer
			return stored, sortKey
		end, MatchmakingData.TICKET_SECONDS)
	end)
	if not ok then
		warn(("[MatchmakingService] Ticket refresh failed: %s"):format(tostring(err)))
	end
	if found then
		self:_launch(ticket, found)
	elseif ok then
		self:_syncOffer(ticket, offer)
	end
end

--[ Matching ]--

-- Takes (or keeps) the queue's lock for this server. True when held.
local function takeLock(key: string): boolean
	local held = false
	local ok = pcall(function()
		MemoryStoreService:GetSortedMap(MatchmakingData.LOCK_MAP):UpdateAsync(key, function(owner: string?)
			if owner == nil or owner == game.JobId then
				held = true
				return game.JobId
			end
			held = false
			return nil
		end, MatchmakingData.LOCK_SECONDS)
	end)
	return ok and held
end

-- Squads that fill exactly, oldest tickets first. Also returns the open
-- tickets and which of them those squads used (for _startNowSquads).
local function formSquads(entries: { Entry }, squad: number): ({ { string } }, { Entry }, { [string]: boolean })
	local open = {}
	for _, entry in entries do
		local stored = entry.value
		if type(stored) == "table" and not stored.claim and not stored.match and (stored.size or 0) <= squad then
			table.insert(open, entry)
		end
	end
	local used: { [string]: boolean } = {}
	local squads = {}
	for anchorIndex, anchor in open do
		if used[anchor.key] then
			continue
		end
		local picked = { anchor.key }
		local filled = anchor.value.size
		for index = anchorIndex + 1, #open do
			if filled == squad then
				break
			end
			local entry = open[index]
			if not used[entry.key] and filled + entry.value.size <= squad then
				table.insert(picked, entry.key)
				filled += entry.value.size
			end
		end
		if filled == squad then
			for _, key in picked do
				used[key] = true
			end
			table.insert(squads, picked)
		end
	end
	return squads, open, used
end

-- Marks an unanswered offer lapsed: declined for that anchor.
local function lapseOffer(map: MemoryStoreSortedMap, id: string, anchorKey: string)
	pcall(function()
		map:UpdateAsync(id, function(stored: StoredTicket?, sortKey)
			local offer = if stored then stored.offer else nil
			if stored == nil or offer == nil or offer.anchor ~= anchorKey or stored.accepted == anchorKey then
				return nil
			end
			local declined = stored.declined or {}
			declined[anchorKey] = true
			stored.declined = declined
			stored.offer = nil
			return stored, sortKey
		end, MatchmakingData.TICKET_SECONDS)
	end)
end

-- Claims every ticket of a squad, or none of them. Returns the claimed
-- tickets' stored values in order, or nil.
local function claimSquad(map: MemoryStoreSortedMap, ids: { string }, claim: string): { StoredTicket }?
	local claimed: { string } = {}
	local values: { StoredTicket } = {}
	for _, id in ids do
		local value: StoredTicket? = nil
		pcall(function()
			map:UpdateAsync(id, function(stored: StoredTicket?, sortKey)
				if stored == nil or stored.claim or stored.match then
					value = nil
					return nil
				end
				stored.claim = claim
				stored.claimedAt = now()
				value = stored
				return stored, sortKey
			end, MatchmakingData.TICKET_SECONDS)
		end)
		if not value then
			-- Release the ones taken so far.
			for _, takenId in claimed do
				pcall(function()
					map:UpdateAsync(takenId, function(stored: StoredTicket?, sortKey)
						if stored and stored.claim == claim then
							stored.claim = nil
							stored.claimedAt = nil
							return stored, sortKey
						end
						return nil
					end, MatchmakingData.TICKET_SECONDS)
				end)
			end
			return nil
		end
		table.insert(claimed, id)
		table.insert(values, value :: StoredTicket)
	end
	return values
end

function MatchmakingService._matchQueue(self: typeof(MatchmakingService), key: string)
	if not takeLock(key) then
		return
	end
	local dungeonId, difficulty, squadText = string.match(key, "^(.-)|(.-)|(%d+)$")
	local squad = tonumber(squadText)
	if not dungeonId or not difficulty or not squad then
		return
	end
	local map = queueMap(key)
	local ok, entries = pcall(function()
		return map:GetRangeAsync(Enum.SortDirection.Ascending, MatchmakingData.QUEUE_READ_COUNT)
	end)
	if not ok or type(entries) ~= "table" then
		return
	end
	local squads, open, used = formSquads(entries, squad)
	for _, ids in squads do
		self:_formMatch(map, key, dungeonId, difficulty, squad, ids)
	end
	self:_startNowSquads(map, key, dungeonId, difficulty, squad, open, used)
end

-- One squad around each Start Now ticket the exact squads left: another
-- Start Now ticket joins at once, a ticket that allows short squads is
-- offered the seat first, and the squad launches once none of its offers
-- is open, however full it is.
function MatchmakingService._startNowSquads(
	self: typeof(MatchmakingService),
	map: MemoryStoreSortedMap,
	key: string,
	dungeonId: string,
	difficulty: string,
	squad: number,
	open: { Entry },
	used: { [string]: boolean }
)
	local time = now()
	for anchorIndex, anchor in open do
		if used[anchor.key] or not anchor.value.startNow then
			continue
		end
		used[anchor.key] = true
		local members = { anchor.key }
		local filled = anchor.value.size
		local toOffer = {}
		local waiting = false
		for index, entry in open do
			if filled >= squad then
				break
			end
			local value = entry.value
			if index == anchorIndex or used[entry.key] or filled + value.size > squad then
				continue
			end
			local offer = value.offer
			if value.startNow or value.accepted == anchor.key then
				table.insert(members, entry.key)
			elseif value.allowShort ~= true or (value.declined and value.declined[anchor.key]) then
				continue
			elseif offer and offer.anchor == anchor.key and offer.expiresAt > time then
				-- Still deciding: the seat is held.
				waiting = true
			elseif offer and offer.anchor == anchor.key then
				task.spawn(lapseOffer, map, entry.key, anchor.key)
				continue
			elseif offer and offer.expiresAt > time then
				-- Deciding on another squad's seat.
				continue
			else
				table.insert(toOffer, entry.key)
				waiting = true
			end
			used[entry.key] = true
			filled += value.size
		end
		if #toOffer > 0 then
			task.spawn(self._offerSeats, self, map, anchor.key, toOffer, filled)
		end
		if not waiting then
			self:_formMatch(map, key, dungeonId, difficulty, squad, members)
		end
	end
end

-- Stamps a seat offer on each ticket (one with no open offer of its own)
-- and announces the ones stamped.
function MatchmakingService._offerSeats(
	self: typeof(MatchmakingService),
	map: MemoryStoreSortedMap,
	anchorKey: string,
	ids: { string },
	filled: number
)
	local offer: StoredOffer = {
		anchor = anchorKey,
		filled = filled,
		expiresAt = now() + MatchmakingData.OFFER_SECONDS,
	}
	local offered = {}
	for _, id in ids do
		local stamped = false
		pcall(function()
			map:UpdateAsync(id, function(stored: StoredTicket?, sortKey)
				stamped = false
				if stored == nil or stored.claim or stored.match or stored.startNow then
					return nil
				end
				local current = stored.offer
				if current and current.expiresAt > now() then
					return nil
				end
				stored.offer = offer
				stored.accepted = nil
				stamped = true
				return stored, sortKey
			end, MatchmakingData.TICKET_SECONDS)
		end)
		if stamped then
			table.insert(offered, id)
		end
	end
	if #offered == 0 then
		return
	end
	local message = {
		anchor = offer.anchor,
		filled = offer.filled,
		expiresAt = offer.expiresAt,
		tickets = offered,
	}
	pcall(function()
		MessagingService:PublishAsync(MatchmakingData.OFFER_TOPIC, message)
	end)
	self:_onOffer(message)
end

-- An offer was announced: show it on the tickets this server owns.
function MatchmakingService._onOffer(self: typeof(MatchmakingService), message: any)
	if type(message) ~= "table" or type(message.tickets) ~= "table" or type(message.anchor) ~= "string" then
		return
	end
	local offer: StoredOffer = {
		anchor = message.anchor,
		filled = tonumber(message.filled) or 0,
		expiresAt = tonumber(message.expiresAt) or 0,
	}
	for _, id in message.tickets do
		local ticket = self._tickets[id]
		if ticket then
			self:_syncOffer(ticket, offer)
		end
	end
end

-- Claims a squad's tickets, reserves its server, stamps the match on the
-- tickets and announces it.
function MatchmakingService._formMatch(
	self: typeof(MatchmakingService),
	map: MemoryStoreSortedMap,
	key: string,
	dungeonId: string,
	difficulty: string,
	squad: number,
	ids: { string }
)
	local matchId = HttpService:GenerateGUID(false)
	local values = claimSquad(map, ids, matchId)
	if not values then
		return
	end
	local userIds = {}
	for _, value in values do
		for _, userId in value.userIds do
			table.insert(userIds, userId)
		end
	end
	-- The oldest ticket's leader leads the run (its unlocks bound it).
	local match = self:_reserve(dungeonId, difficulty, values[1].leaderUserId, ids, userIds, matchId)
	if not match then
		return
	end
	-- Only a squad that filled says how long filling takes.
	if #userIds == squad then
		local waited = 0
		for _, value in values do
			waited += math.max(now() - (value.createdAt or now()), 0)
		end
		task.spawn(recordWait, key, waited / #values)
	end
	for _, id in ids do
		pcall(function()
			map:UpdateAsync(id, function(stored: StoredTicket?, sortKey)
				if stored and stored.claim == matchId then
					stored.match = match
					return stored, sortKey
				end
				return nil
			end, MatchmakingData.TICKET_SECONDS)
		end)
	end
	pcall(function()
		MessagingService:PublishAsync(MatchmakingData.MATCH_TOPIC, match)
	end)
	self:_onMatch(match)
end

-- Reserves a dungeon server and writes its roster. Returns the match, or
-- nil when reserving failed. In Studio nothing is reserved.
function MatchmakingService._reserve(
	_self: typeof(MatchmakingService),
	dungeonId: string,
	difficulty: string,
	leaderUserId: number,
	ticketIds: { string },
	userIds: { number },
	matchId: string?,
	mode: string?
): Match?
	local placeId = DungeonData[dungeonId].placeId
	local accessCode = ""
	if not RunService:IsStudio() then
		local code = reserveRunServer(placeId, {
			userIds = userIds,
			leaderUserId = leaderUserId,
			difficulty = difficulty,
			mode = mode,
		})
		if not code then
			return nil
		end
		accessCode = code
	end
	return {
		matchId = matchId or HttpService:GenerateGUID(false),
		placeId = placeId,
		accessCode = accessCode,
		dungeonId = dungeonId,
		difficulty = difficulty,
		leaderUserId = leaderUserId,
		tickets = ticketIds,
		size = #userIds,
	}
end

--[ Launching ]--

-- A match was announced: launch the tickets this server owns.
function MatchmakingService._onMatch(self: typeof(MatchmakingService), match: Match)
	if type(match) ~= "table" or type(match.tickets) ~= "table" then
		return
	end
	for _, id in match.tickets do
		local ticket = self._tickets[id]
		if ticket then
			self:_launch(ticket, match)
		end
	end
end

function MatchmakingService._launch(self: typeof(MatchmakingService), ticket: Ticket, match: Match)
	-- Gone, or already launching (the announcement and the refresh can
	-- both deliver the match).
	if self._tickets[ticket.id] ~= ticket or ticket.launchedMatch ~= nil then
		return
	end
	ticket.launched = true
	ticket.launchedMatch = match.matchId
	self:_sendState(ticket, "Found", match.size or ticket.squad)

	task.delay(LAUNCH_DELAY, function()
		task.spawn(function()
			pcall(function()
				queueMap(ticket.queueKey):RemoveAsync(ticket.id)
			end)
		end)
		local players = {}
		for _, player in ticket.players do
			if player.Parent == Players then
				table.insert(players, player)
			end
		end
		if #players == 0 then
			self:_drop(ticket)
			return
		end
		if RunService:IsStudio() then
			for _, player in players do
				notify(
					player,
					"Match Found",
					("%s (%s): Studio can't teleport."):format(
						DungeonData[match.dungeonId].displayName,
						match.difficulty
					),
					NotificationColors.Success
				)
			end
			self:_drop(ticket)
			return
		end
		local options = Instance.new("TeleportOptions")
		options.ReservedServerAccessCode = match.accessCode
		options:SetTeleportData({
			partyLeaderUserId = match.leaderUserId,
			Difficulty = match.difficulty,
			MatchId = match.matchId,
		})
		local ok, err = pcall(function()
			TeleportService:TeleportAsync(match.placeId, players, options)
		end)
		if not ok then
			warn(("[MatchmakingService] Teleport failed: %s"):format(tostring(err)))
			for _, player in players do
				notify(player, "Teleport Failed", "Couldn't reach the dungeon. Queue again.")
			end
		end
		self:_drop(ticket)
	end)
end

--[ Lifecycle ]--

function MatchmakingService.Start(self: typeof(MatchmakingService))
	PartyNetwork.StartQueue.On(function(player: Player, request)
		self:StartQueue(player, request.DungeonId, request.Difficulty, request.Squad, request.AllowShort)
	end)
	PartyNetwork.StartNow.On(function(player: Player)
		self:StartNow(player)
	end)
	PartyNetwork.AnswerOffer.On(function(player: Player, accept: boolean)
		self:AnswerOffer(player, accept)
	end)
	PartyNetwork.CancelQueue.On(function(player: Player)
		self:CancelQueue(player)
	end)
	-- The onboarding funnel's "Opened Play" step (2026-12-12).
	PartyNetwork.PlayScreenOpened.On(function(player: Player)
		AnalyticsService:OnboardingStep(player, AnalyticsService.Onboarding.OpenedPlay)
	end)

	-- A party that changes while queued leaves the queue.
	PartyService.OnPartyChanged:Connect(function(_party, previous: { Player })
		for _, player in previous do
			local ticket = self._ticketOf[player]
			if ticket and not ticket.launched then
				self:_drop(ticket)
				task.spawn(function()
					pcall(function()
						queueMap(ticket.queueKey):RemoveAsync(ticket.id)
					end)
				end)
				for _, member in ticket.players do
					if member.Parent == Players then
						notify(member, "Queue", "Your party changed, so it left the queue.", NotificationColors.System)
					end
				end
			end
		end
	end)
	Players.PlayerRemoving:Connect(function(player: Player)
		local ticket = self._ticketOf[player]
		if ticket and not ticket.launched then
			self:CancelQueue(player)
		end
	end)
	-- A teleport can fail after TeleportAsync returned (the dungeon server
	-- never came up, the player's client refused): tell the player, who is
	-- still here with no queue.
	TeleportService.TeleportInitFailed:Connect(function(player: Player, result: Enum.TeleportResult, message: string)
		warn(("[MatchmakingService] Teleport of %s failed: %s %s"):format(player.Name, tostring(result), message))
		notify(player, "Teleport Failed", "Couldn't reach the dungeon. Queue again.")
	end)

	task.spawn(function()
		local ok, err = pcall(function()
			MessagingService:SubscribeAsync(MatchmakingData.MATCH_TOPIC, function(message)
				self:_onMatch(message.Data)
			end)
			MessagingService:SubscribeAsync(MatchmakingData.OFFER_TOPIC, function(message)
				self:_onOffer(message.Data)
			end)
		end)
		if not ok then
			warn(("[MatchmakingService] Subscribe failed (polling only): %s"):format(tostring(err)))
		end
	end)

	-- Refresh this server's tickets.
	task.spawn(function()
		while true do
			task.wait(MatchmakingData.TICKET_REFRESH)
			for _, ticket in table.clone(self._tickets) do
				if not ticket.launched then
					task.spawn(self._refreshTicket, self, ticket)
					self:_checkSlow(ticket)
				end
			end
		end
	end)

	-- Form matches for the queues this server's players are in.
	task.spawn(function()
		while true do
			task.wait(MatchmakingData.MATCH_INTERVAL)
			local keys: { [string]: boolean } = {}
			for _, ticket in self._tickets do
				if not ticket.launched then
					keys[ticket.queueKey] = true
				end
			end
			for key in keys do
				task.spawn(self._matchQueue, self, key)
			end
		end
	end)
end

return MatchmakingService
