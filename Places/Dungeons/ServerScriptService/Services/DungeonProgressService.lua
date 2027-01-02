--!strict
--[[
	Module: DungeonProgressService.lua
	Description:
	The profile's per-dungeon progress (DataTemplate DungeonProgress, rules
	in Shared/Functions/Dungeon/dungeonProgress):

	  * Records a clear for every player who extracts after the run's
	    final boss falls (DungeonService.Signals.OnPlayerExtracted, 2026-12-14):
	    clear count, highest cleared rank, the Keystone on a Hard-or-
	    above clear, and the tier's Dungeon Mastery XP (MasteryData).
	  * Pays the tier's miniboss / elite Mastery XP to the player credited
	    with the kill or assist (RoundStatisticsService's OnMinibossChanged
	    / OnEliteChanged), 2026-10-30.
	  * Answers what a player has unlocked, which RunFlowService uses to
	    clamp the difficulty a party arrives with.
	  * Keeps the profile's RUN HISTORY (DataTemplate RunHistory,
	    2026-10-31): one row per run a player finishes here, cleared or
	    not, newest first, capped at RUN_HISTORY_LIMIT. The Profile window
	    lists them. A clear is recorded from OnFinalDungeonCompleted; a
	    loss from the full death (LifeService.OnPlayerFullyDied) or the
	    leave (PlayerEventService.OnPlayerLeaving) that ends the run for
	    that player, once per run per player.

	DungeonService is reached at call time (Blitz.OptionalService): this
	service is a consumer of it.
]]

local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local AnalyticsService = require(ServerScriptService.Submodules.Core.Source.Services.AnalyticsService)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local MasteryData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MasteryData)
local dungeonProgress = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.dungeonProgress)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local Log = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Log)
local CurrencyService =
	require(ServerScriptService.Submodules.Core.Source.Services.DataService.SubServices.CurrencyService)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)
local CurrencyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CurrencyTypes)
local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local ExtractionRewardsData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ExtractionRewardsData)

local PROGRESS_KEY = "DungeonProgress"
local HISTORY_KEY = "RunHistory"
-- Rows kept per profile (the Profile window shows this many).
-- 6 since 2026-11-03 (5 before).
local RUN_HISTORY_LIMIT = 6
local PROFILE_POLL_SECONDS = 0.25

local DungeonProgressService = {
	Name = "DungeonProgressService",
	Dependencies = { DataService } :: { any },
}

-- The run clock and who already has a history row for this run.
DungeonProgressService._runStartedAt = nil :: number?
DungeonProgressService._historyRecorded = {} :: { [number]: boolean }

--[ Public ]--

-- The player's profile, waiting up to `timeout` seconds for it to load.
function DungeonProgressService.WaitForProfile(
	_self: typeof(DungeonProgressService),
	player: Player,
	timeout: number
): { [string]: any }?
	-- GetProfileData returns an EMPTY table (never nil) until the profile
	-- loads, so "loaded" is read off the template's Version field.
	local function loaded(): { [string]: any }?
		local profile = DataService:GetProfileData(player)
		return if profile.Version ~= nil then profile else nil
	end
	local waited = 0
	local profile = loaded()
	while not profile and player.Parent and waited < timeout do
		waited += task.wait(PROFILE_POLL_SECONDS)
		profile = loaded()
	end
	return profile
end

-- Highest DifficultyData rank `player` may start `dungeonId` at. Nil when
-- their profile did not load within `timeout`.
function DungeonProgressService.GetHighestUnlockedRank(
	self: typeof(DungeonProgressService),
	player: Player,
	dungeonId: string,
	timeout: number
): number?
	local profile = self:WaitForProfile(player, timeout)
	if not profile then
		return nil
	end
	return dungeonProgress.getHighestUnlockedRank(profile[PROGRESS_KEY], dungeonId)
end

--[ Private ]--

function DungeonProgressService._recordClear(
	_self: typeof(DungeonProgressService),
	player: Player,
	dungeonId: string,
	rank: number,
	difficulty: string
)
	local profile = DataService:GetProfileData(player)
	if not profile then
		return
	end
	local progress = profile[PROGRESS_KEY]
	if type(progress) ~= "table" then
		progress = {}
	end
	local keystone = dungeonProgress.recordClear(progress, dungeonId, rank)
	-- Dungeon Mastery: the clear pays the tier's XP into the same entry.
	-- The level is derived, so a level-up is just the two reads differing.
	local masteryXp = MasteryData.XpForClear(difficulty)
	local masteryBefore, masteryAfter = dungeonProgress.addMasteryXp(progress, dungeonId, masteryXp)
	-- Written back through DataService so the change pushes and saves.
	DataService:SetProfileValue(player, PROGRESS_KEY, progress)
	Log.debug(
		("[DungeonProgressService] %s cleared %s at rank %d%s; +%d Mastery XP (level %d -> %d)"):format(
			player.Name,
			dungeonId,
			rank,
			if keystone then " -- Keystone earned" else "",
			masteryXp,
			masteryBefore,
			masteryAfter
		)
	)
end

-- Appends this run's row to `player`'s RunHistory, once per run: the
-- dungeon, the difficulty, whether it was cleared, how long it took
-- (nil when the run clock never started), when it ended and, for a loss,
-- how (`cause`: "Slain by Pot Head", "Left the run"; 2026-11-03).
function DungeonProgressService._recordRun(
	self: typeof(DungeonProgressService),
	player: Player,
	dungeonId: string,
	difficulty: string,
	cleared: boolean,
	cause: string?,
	extractedFloor: number?
)
	if self._historyRecorded[player.UserId] then
		return
	end
	local profile = DataService:GetProfileData(player)
	if not profile or profile.Version == nil then
		return
	end
	self._historyRecorded[player.UserId] = true
	local history = profile[HISTORY_KEY]
	if type(history) ~= "table" then
		history = {}
	end
	local now = os.time()
	local seconds = if self._runStartedAt then math.max(now - self._runStartedAt, 0) else nil
	AnalyticsService:RunEnded(player, dungeonId, difficulty, cleared, seconds, if cleared then nil else cause)
	table.insert(history, 1, {
		DungeonId = dungeonId,
		Difficulty = difficulty,
		Cleared = cleared,
		Seconds = seconds,
		EndedAt = now,
		Cause = if cleared then nil else cause,
		-- Left through a floor's exit portal before the last (2026-12-14).
		Extracted = if cleared then nil else extractedFloor,
	})
	while #history > RUN_HISTORY_LIMIT do
		table.remove(history)
	end
	DataService:SetProfileValue(player, HISTORY_KEY, history)
end

-- THE FIRST EXTRACTION from `floor` of `dungeonId` on `difficulty`
-- (ExtractionRewardsData, 2026-12-14): every depth past the player's
-- deepest there pays its purse once, and a first extraction from the
-- difficulty's last floor grants its title. Before the summary opens, so its Gold and
-- Crystals deltas include the purse.
function DungeonProgressService._payFirstExtraction(
	_self: typeof(DungeonProgressService),
	player: Player,
	dungeonId: string,
	difficulty: string,
	floor: number
)
	local profile = DataService:GetProfileData(player)
	local purses = ExtractionRewardsData.FirstPurses[difficulty]
	if not profile or next(profile) == nil or not purses then
		return
	end
	local key = ExtractionRewardsData.ProfileKey
	local record = if type(profile[key]) == "table" then profile[key] else {}
	local perDungeon = if type(record[dungeonId]) == "table" then record[dungeonId] else {}
	local deepest = tonumber(perDungeon[difficulty]) or 0
	if floor <= deepest then
		return
	end
	local gold, crystals = 0, 0
	for depth = deepest + 1, math.min(floor, #purses) do
		gold += purses[depth].gold
		crystals += purses[depth].crystals
	end
	perDungeon[difficulty] = floor
	record[dungeonId] = perDungeon
	DataService:SetProfileValue(player, key, record)
	if gold > 0 then
		CurrencyService:SetCurrencyValue(
			player,
			CurrencyTypes.Gold,
			CurrencyService:GetCurrencyValue(player, CurrencyTypes.Gold) + gold
		)
	end
	if crystals > 0 then
		CurrencyService:SetCurrencyValue(
			player,
			CurrencyTypes.ArcaneCrystals,
			CurrencyService:GetCurrencyValue(player, CurrencyTypes.ArcaneCrystals) + crystals
		)
	end
	local title = if floor >= #purses then ExtractionRewardsData.Titles[difficulty] else nil
	local masteryService = Blitz.OptionalService("MasteryService")
	local newTitle = title ~= nil and masteryService ~= nil and masteryService:GrantTitle(player, title)
	local text = string.format("+%d Gold", gold)
	if crystals > 0 then
		text ..= string.format(", +%d Crystals", crystals)
	end
	if newTitle then
		text ..= string.format(', title <font color="#FFAA00">%s</font>', title :: string)
	end
	UserNotificationService:RequestUserNotification(player, {
		titleText = string.format("First Extraction: Layer %d (%s)", floor, DifficultyData.DisplayName(difficulty)),
		titleTextColor3 = NotificationColors.Reward,
		text = text,
		richText = true,
	})
end

-- A full run (an extraction from the last floor) counts on the difficulty's leaderboard
-- (ExtractionRewardsData). Fail-soft: a data store outage only loses
-- the count.
local function countOnLeaderboard(player: Player, difficulty: string)
	local userId = player.UserId
	task.spawn(function()
		local ok, err = pcall(function()
			local store = DataStoreService:GetOrderedDataStore(ExtractionRewardsData.LeaderboardStore(difficulty))
			local options = Instance.new("DataStoreIncrementOptions")
			store:IncrementAsync(ExtractionRewardsData.LeaderboardKey(userId), 1, { userId }, options)
		end)
		if not ok then
			warn("[DungeonProgressService] Leaderboard write failed: " .. tostring(err))
		end
	end)
end

-- The active run's dungeon id and difficulty, or nil outside a run.
local function activeRun(): (string?, string?)
	local dungeonService = Blitz.OptionalService("DungeonService")
	local dungeon = dungeonService and dungeonService:GetActiveDungeon()
	local run = dungeonService and dungeonService:GetRun()
	if not dungeon or not run then
		return nil, nil
	end
	-- An Endless Tower run (TowerData) is not a run of a difficulty: it
	-- writes no history row and no per-tier death (TowerService keeps its
	-- own record, the best floor).
	if run.tower then
		return nil, nil
	end
	return dungeon.id, run.difficulty
end

-- A miniboss or elite kill / assist by `player` pays `xpFor(difficulty)`
-- of Mastery XP into the active dungeon's entry.
function DungeonProgressService._awardKillXp(
	_self: typeof(DungeonProgressService),
	player: Player,
	xpFor: (string) -> number
)
	local dungeonService = Blitz.OptionalService("DungeonService")
	local dungeon = dungeonService and dungeonService:GetActiveDungeon()
	local run = dungeonService and dungeonService:GetRun()
	if not dungeon or not run or player.Parent ~= Players then
		return
	end
	local xp = xpFor(run.difficulty)
	if xp <= 0 then
		return
	end
	local profile = DataService:GetProfileData(player)
	if not profile or profile.Version == nil then
		return
	end
	local progress = profile[PROGRESS_KEY]
	if type(progress) ~= "table" then
		progress = {}
	end
	dungeonProgress.addMasteryXp(progress, dungeon.id, xp)
	DataService:SetProfileValue(player, PROGRESS_KEY, progress)
end

--[ Lifecycle ]--

function DungeonProgressService.Start(self: typeof(DungeonProgressService))
	local roundStatistics = Blitz.OptionalService("RoundStatisticsService")
	if roundStatistics and roundStatistics.Signals then
		roundStatistics.Signals.OnMinibossChanged:Connect(function(player: Player)
			self:_awardKillXp(player, MasteryData.XpForMiniboss)
		end)
		roundStatistics.Signals.OnEliteChanged:Connect(function(player: Player)
			self:_awardKillXp(player, MasteryData.XpForElite)
		end)
	end

	local dungeonService = Blitz.OptionalService("DungeonService")
	if not dungeonService then
		return
	end
	-- THE EXTRACTION RUN (2026-12-14): a run counts once the player WALKS
	-- OUT. Through the final floor's portal it is a clear (the clear count,
	-- the rank, the Keystone, the Mastery XP); through an earlier floor's,
	-- an extraction row in the history. Dying before the portal loses it,
	-- even after the final boss falls.
	dungeonService.Signals.OnPlayerExtracted:Connect(function(player: Player, dungeon)
		local run = dungeonService:GetRun()
		if not dungeon or not run then
			return
		end
		-- The Endless Tower: no clear, no first-extraction prize and no
		-- history row (see activeRun); only the funnel event.
		if run.tower then
			AnalyticsService:Custom(player, "TowerExtracted", dungeonService:GetTowerFloor() or 0, { dungeon.id })
			return
		end
		local floor = dungeonService:GetFloor()
		self:_payFirstExtraction(player, dungeon.id, run.difficulty, floor)
		AnalyticsService:Custom(player, "Extracted", floor, { run.difficulty, dungeon.id })
		if dungeonService:IsRunCleared() then
			local rank = DifficultyData.Rank(run.difficulty)
			if rank then
				self:_recordClear(player, dungeon.id, rank, run.difficulty)
			end
			self:_recordRun(player, dungeon.id, run.difficulty, true)
			countOnLeaderboard(player, run.difficulty)
		else
			self:_recordRun(player, dungeon.id, run.difficulty, false, nil, floor)
		end
	end)

	-- The run clock: the first floor's ready signal of a run starts it
	-- (OnRunStarted where the service fires it, OnFloorReady otherwise), and
	-- the history rows reset with it.
	local function startClock()
		if self._runStartedAt == nil then
			self._runStartedAt = os.time()
			self._historyRecorded = {}
		end
	end
	if dungeonService.Signals.OnRunStarted then
		dungeonService.Signals.OnRunStarted:Connect(startClock)
	end
	if dungeonService.Signals.OnFloorReady then
		dungeonService.Signals.OnFloorReady:Connect(startClock)
	end

	-- A loss: the full death that ends the run for this player, or a leave
	-- before the clear. After the clear both are no-ops (the row exists).
	local lifeService = Blitz.OptionalService("LifeService")
	if lifeService and lifeService.OnPlayerFullyDied then
		lifeService.OnPlayerFullyDied:Connect(function(player: Player)
			local dungeonId, difficulty = activeRun()
			if dungeonId and difficulty then
				-- Deaths per floor (2026-12-14).
				AnalyticsService:Custom(player, "DiedOnFloor", dungeonService:GetFloor(), { difficulty, dungeonId })
			end
			if dungeonId and difficulty and not (dungeonService:IsRunCleared() == true) then
				local damageService = Blitz.OptionalService("DamageService")
				local cause = if damageService then damageService:GetLastHitCause(player, true) else nil
				self:_recordRun(player, dungeonId, difficulty, false, cause)
			end
		end)
	end
	local playerEventService = Blitz.OptionalService("PlayerEventService")
	if playerEventService and playerEventService.OnPlayerLeaving then
		playerEventService.OnPlayerLeaving:Connect(function(player: Player)
			local dungeonId, difficulty = activeRun()
			if dungeonId and difficulty and not (dungeonService:IsRunCleared() == true) then
				self:_recordRun(player, dungeonId, difficulty, false, "Left the run")
			end
			self._historyRecorded[player.UserId] = nil
			local damageService = Blitz.OptionalService("DamageService")
			if damageService then
				damageService:GetLastHitCause(player, true)
			end
		end)
	end
end

return DungeonProgressService
