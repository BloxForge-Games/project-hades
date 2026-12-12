--!strict
--[[
	Module: AfkRunService.lua (Dungeons)
	Description:
	AFK auto-play on the dungeon server (spec: Docs/AfkAutoPlay.md).

	Every AFK run is its own reserved server. When a run ends, this server
	reserves the next one (reserveRunServer, roster mode AfkData.ROSTER_MODE)
	and teleports the player straight there, never through the hub. A new
	server is a new client session, which is what keeps a player whose only
	"input" is the bot clear of Roblox's 20-minute idle disconnect.

	Phase 0 (2026-12-08) builds only the hop and a test of it:

	  /afkhop <minutes>   (debug command) teleports the caller to a fresh
	                      reserved server of this place every <minutes>,
	                      forever, carrying the count in TeleportData. Stand
	                      idle through it on a live server: if the hops keep
	                      going past 20 minutes, a teleport resets the idle
	                      timer and the AFK design holds.
	  /afkhop off         stops it (in the current server; the next arrival
	                      would resume it, so stop it before the next hop).
	  /autoplay [on|off]  turns the bot (AutoPlayController) on for everyone
	                      in this server, to watch whether it can play.

	This service is the only writer of the AfkData.AUTOPLAY_ATTRIBUTE
	workspace attribute.

	The test's TeleportData can be set by a client, so a resumed hop test
	only runs for a player ChatCommandsService authorises.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")
local TeleportService = game:GetService("TeleportService")

local AfkData = require(ReplicatedStorage.Submodules.Core.Shared.Data.AfkData)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local Difficulty = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Difficulty)
local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)
local reserveRunServer = require(ServerScriptService.Submodules.Core.Source.Functions.reserveRunServer)

-- What the hop test carries from server to server.
type HopTest = {
	interval: number,
	hop: number,
	startedAt: number,
}

local AfkRunService = {
	Name = "AfkRunService",
	Dependencies = { UserNotificationService } :: { any },
}

-- Running hop tests in this server, by player: the token of the scheduled
-- hop, so /afkhop off (or a new /afkhop) cancels the old one.
AfkRunService._hopTests = {} :: { [Player]: { token: number, test: HopTest } }
AfkRunService._hopToken = 0

local function notify(player: Player, title: string, text: string, color: Color3?)
	UserNotificationService:RequestUserNotification(player, {
		titleText = title,
		titleTextColor3 = color or NotificationColors.System,
		text = text,
	})
end

--[ Public ]--

-- Teleports `players` together into a fresh reserved server of this place,
-- as an AFK server. `teleportData` rides along (it is only a hint: the
-- roster is the trusted part). Tries AfkData.HOP_ATTEMPTS times; returns
-- whether a teleport went out. Studio cannot reserve or teleport.
function AfkRunService.HopToNextServer(
	_self: typeof(AfkRunService),
	players: { Player },
	leader: Player,
	teleportData: { [string]: any }
): boolean
	if RunService:IsStudio() then
		warn("[AfkRunService] Studio can't reserve servers: no hop")
		return false
	end
	local userIds = {}
	for _, player in players do
		table.insert(userIds, player.UserId)
	end
	for attempt = 1, AfkData.HOP_ATTEMPTS do
		local present = {}
		for _, player in players do
			if player.Parent == Players then
				table.insert(present, player)
			end
		end
		if #present == 0 then
			return false
		end
		local code = reserveRunServer(game.PlaceId, {
			userIds = userIds,
			leaderUserId = leader.UserId,
			difficulty = Difficulty.Easy,
			mode = AfkData.ROSTER_MODE,
		})
		if code then
			local options = Instance.new("TeleportOptions")
			options.ReservedServerAccessCode = code
			options:SetTeleportData(teleportData)
			local ok, err = pcall(function()
				TeleportService:TeleportAsync(game.PlaceId, present, options)
			end)
			if ok then
				return true
			end
			warn(("[AfkRunService] Hop teleport failed (attempt %d): %s"):format(attempt, tostring(err)))
		end
		task.wait(AfkData.HOP_RETRY_SECONDS)
	end
	return false
end

-- Turns the bot on or off for every player in this server.
function AfkRunService.SetAutoPlay(_self: typeof(AfkRunService), enabled: boolean)
	workspace:SetAttribute(AfkData.AUTOPLAY_ATTRIBUTE, enabled)
end

function AfkRunService.IsAutoPlay(_self: typeof(AfkRunService)): boolean
	return workspace:GetAttribute(AfkData.AUTOPLAY_ATTRIBUTE) == true
end

--[ Hop test (Phase 0) ]--

function AfkRunService._scheduleHop(self: typeof(AfkRunService), player: Player, test: HopTest)
	self._hopToken += 1
	local token = self._hopToken
	self._hopTests[player] = { token = token, test = test }
	task.delay(test.interval, function()
		local current = self._hopTests[player]
		if not current or current.token ~= token or player.Parent ~= Players then
			return
		end
		local nextTest: HopTest = {
			interval = test.interval,
			hop = test.hop + 1,
			startedAt = test.startedAt,
		}
		local sent = self:HopToNextServer({ player }, player, {
			Difficulty = Difficulty.Easy,
			partyLeaderUserId = player.UserId,
			AfkHopTest = nextTest,
		})
		if not sent then
			self._hopTests[player] = nil
			notify(player, "Hop Test", "The hop failed three times: test stopped.", NotificationColors.Error)
		end
	end)
end

-- /afkhop <minutes>: starts the test for `player`. Returns feedback.
function AfkRunService.StartHopTest(self: typeof(AfkRunService), player: Player, minutes: number): string
	if RunService:IsStudio() then
		return "Studio can't reserve servers: run /afkhop on a live server."
	end
	local interval = math.max(minutes, AfkData.HOP_TEST_MIN_MINUTES) * 60
	self:_scheduleHop(player, {
		interval = interval,
		hop = 0,
		startedAt = os.time(),
	})
	return ("Hop test on: a new server every %d min. Don't touch anything."):format(interval // 60)
end

-- /afkhop off.
function AfkRunService.StopHopTest(self: typeof(AfkRunService), player: Player): string
	if not self._hopTests[player] then
		return "No hop test running here."
	end
	self._hopTests[player] = nil
	return "Hop test off."
end

-- A player arrived: resume their hop test if one rode in.
function AfkRunService._onPlayerAdded(self: typeof(AfkRunService), player: Player)
	local joinData = player:GetJoinData()
	local data: any = if type(joinData) == "table" then joinData.TeleportData else nil
	local test = if type(data) == "table" then data.AfkHopTest else nil
	if type(test) ~= "table" or type(test.interval) ~= "number" or type(test.hop) ~= "number" then
		return
	end
	if type(test.startedAt) ~= "number" then
		return
	end
	local commands = Blitz.OptionalService("ChatCommandsService")
	if not (commands and commands:IsAuthorized(player)) then
		warn(("[AfkRunService] Ignoring AfkHopTest from %s (not authorised)"):format(player.Name))
		return
	end
	local interval = math.max(test.interval, AfkData.HOP_TEST_MIN_MINUTES * 60)
	local elapsed = (os.time() - test.startedAt) / 60
	notify(
		player,
		"Hop Test",
		("Hop %d arrived, %.1f min since the start. Next hop in %d min."):format(test.hop, elapsed, interval // 60),
		NotificationColors.Success
	)
	self:_scheduleHop(player, {
		interval = interval,
		hop = test.hop,
		startedAt = test.startedAt,
	})
end

--[ Lifecycle ]--

function AfkRunService.Start(self: typeof(AfkRunService))
	Players.PlayerAdded:Connect(function(player)
		self:_onPlayerAdded(player)
	end)
	for _, player in Players:GetPlayers() do
		task.spawn(function()
			self:_onPlayerAdded(player)
		end)
	end
	Players.PlayerRemoving:Connect(function(player)
		self._hopTests[player] = nil
	end)
end

return AfkRunService
