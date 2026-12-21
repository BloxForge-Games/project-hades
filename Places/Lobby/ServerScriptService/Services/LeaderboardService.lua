--!strict
--[[
	Module: LeaderboardService.lua
	Description:
	The extraction leaderboards (2026-12-14, ExtractionRewardsData): a
	difficulty's top full-run extractors (from its last floor) from its OrderedDataStore (the
	Dungeons' DungeonProgressService counts them), and the asking player's
	own count, for the hub's Leaderboard window (HubNetwork.GetLeaderboard).

	The top pages are cached for PAGE_CACHE_SECONDS per difficulty, names
	for good, so a crowded hub costs a few reads a minute. Fail-soft: a data
	store or name lookup that fails shows an empty board or "Player".
]]

--[ Roblox Services ]--

local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local HubNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Hub)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local ExtractionRewardsData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ExtractionRewardsData)

--[ Service ]--

local LeaderboardService = {
	Name = "LeaderboardService",
}

--[ Constants ]--

local PAGE_CACHE_SECONDS = 60
local MINE_CACHE_SECONDS = 30

type Row = { UserId: number, Name: string, Count: number }

--[ State ]--

local pages: { [string]: { rows: { Row }, at: number } } = {}
local names: { [number]: string } = {}
local mine: { [string]: { count: number, at: number } } = {}

--[ Private ]--

local function nameOf(userId: number): string
	local cached = names[userId]
	if cached then
		return cached
	end
	local online = Players:GetPlayerByUserId(userId)
	local name = if online then online.DisplayName else nil
	if not name then
		local ok, result = pcall(Players.GetNameFromUserIdAsync, Players, userId)
		name = if ok and type(result) == "string" then result else "Player"
	end
	names[userId] = name :: string
	return name :: string
end

local function userIdOf(key: string): number?
	return tonumber(string.match(key, "^User_(%d+)$"))
end

function LeaderboardService._top(_self: typeof(LeaderboardService), difficulty: string): { Row }
	local cached = pages[difficulty]
	if cached and os.clock() - cached.at < PAGE_CACHE_SECONDS then
		return cached.rows
	end
	local rows: { Row } = {}
	local ok, err = pcall(function()
		local store = DataStoreService:GetOrderedDataStore(ExtractionRewardsData.LeaderboardStore(difficulty))
		local page = store:GetSortedAsync(false, ExtractionRewardsData.LeaderboardSize):GetCurrentPage()
		for _, entry in page do
			local userId = userIdOf(entry.key)
			if userId and type(entry.value) == "number" and entry.value > 0 then
				table.insert(rows, { UserId = userId, Name = nameOf(userId), Count = entry.value })
			end
		end
	end)
	if not ok then
		warn("[LeaderboardService] Could not read the " .. difficulty .. " board: " .. tostring(err))
	end
	pages[difficulty] = { rows = rows, at = os.clock() }
	return rows
end

function LeaderboardService._mine(_self: typeof(LeaderboardService), player: Player, difficulty: string): number
	local cacheKey = tostring(player.UserId) .. "|" .. difficulty
	local cached = mine[cacheKey]
	if cached and os.clock() - cached.at < MINE_CACHE_SECONDS then
		return cached.count
	end
	local count = 0
	local ok, value = pcall(function()
		local store = DataStoreService:GetOrderedDataStore(ExtractionRewardsData.LeaderboardStore(difficulty))
		return store:GetAsync(ExtractionRewardsData.LeaderboardKey(player.UserId))
	end)
	if ok and type(value) == "number" then
		count = value
	end
	mine[cacheKey] = { count = count, at = os.clock() }
	return count
end

function LeaderboardService._page(self: typeof(LeaderboardService), player: Player, difficulty: string)
	if not table.find(DifficultyData.Order, difficulty) then
		return { Rows = {}, Mine = 0, Rank = 0 }
	end
	local rows = self:_top(difficulty)
	local rank = 0
	for index, row in rows do
		if row.UserId == player.UserId then
			rank = index
		end
	end
	return { Rows = rows, Mine = self:_mine(player, difficulty), Rank = rank }
end

--[ Lifecycle ]--

function LeaderboardService.Start(self: typeof(LeaderboardService))
	HubNetwork.GetLeaderboard.On(function(player: Player, difficulty: string)
		return self:_page(player, difficulty)
	end)
	Players.PlayerRemoving:Connect(function(player: Player)
		for key in mine do
			if string.sub(key, 1, #tostring(player.UserId) + 1) == tostring(player.UserId) .. "|" then
				mine[key] = nil
			end
		end
	end)
end

return LeaderboardService
