--!strict
--[[
	Module: Services/RelicUnlockService.lua
	Description:
	The one writer of the Codex and the relic counters (2026-11-06; rules
	in Shared/Data/RelicUnlockData, reads in Shared/Functions/Relic/
	relicUnlocks). Relics unlock by player LEVEL (RelicUnlockData.ByLevel,
	read straight off profile.Level) or, since 2026-12-25, by an
	ACHIEVEMENT (RelicUnlockData.Achievements): a feat counted here
	reaching its target unlocks its relic (AddFeat / AddRunFeat ->
	_checkAchievements). It keeps three profile keys:
	  RelicUnlocks   relics earned by an achievement or by /unlockrelics
	  RelicProgress  Found (relics picked up), Seen (relics shown: offer
	                 cards, merchant shelves, floor fans), Feats (lifetime
	                 counts, kept as stats), CursedBargains
	  Codex          Monsters: lifetime takedowns per mob

	What feeds it, each through Blitz.OptionalService at call time:
	  * a relic picked up (RelicService.OnRelicsUpdated): Found;
	  * a takedown (MobDeath.RunTakedownRewards, killer and assisters):
	    the Codex count and the Ranged / Arcane / boss takedown counts;
	  * a monster hit for the first time (DamageService): met;
	  * a Perfect Dodge (RelicService), a fresh Status (StatusCondition
	    Service), a committed spell (VFXService): their counts;
	  * a Cursed Shrine bargain (EventService): the bargain count;
	  * a spell's hit on a Chilled enemy and a Critical Hit on a Shocked
	    one (DamageService), a fresh Shock (StatusConditionService), an
	    Orb picked up (DropService.OnDropCollected), the last floor
	    cleared (DungeonService.OnFinalDungeonCompleted): achievements.
	A `Run...` feat is the best count of any one run: counted in memory
	(_runFeats, cleared when a run starts) and kept as the highest.

	Counter writes are pushed to the client every FLUSH_SECONDS at most
	(the profile is sent whole). The client announces level unlocks by
	diffing profile.Level (RelicUnlockController).
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local DamageService = require(ServerScriptService.Services.DamageService)
local RelicService = require(ServerScriptService.Services.RelicService)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local DropTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DropTypes)
local ItemRarity = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ItemRarity)
local EnemyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.EnemyTypes)
local MobData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobData)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local RelicUnlockData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicUnlockData)
local Log = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Log)
local relicUnlocks = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Relic.relicUnlocks)

--[ Constants ]--

-- The longest a counter write waits before the profile is pushed.
local FLUSH_SECONDS = 3
-- A takedown counts as Ranged / Arcane when the player's last weapon or
-- spell hit on the mob was that kind, this recently (the assist window).
local TAKEDOWN_HIT_WINDOW = 5

--[ Module ]--

local RelicUnlockService = {
	Name = "RelicUnlockService",
	Dependencies = { DataService, RelicService } :: { any },
	_flushScheduled = {} :: { [Player]: boolean },
	-- This run's counts of the `Run...` feats.
	_runFeats = {} :: { [Player]: { [string]: number } },
}

--[ Profile access ]--

-- The loaded profile, or nil while it loads (no write lands on it then).
local function profileOf(player: Player): any?
	local data = DataService:GetProfileData(player)
	if next(data) == nil then
		return nil
	end
	return data
end

-- The profile's RelicProgress, its tables made sure of.
local function progressOf(data: any): any
	local progress = data.RelicProgress
	if type(progress) ~= "table" then
		progress = {}
		data.RelicProgress = progress
	end
	if type(progress.Found) ~= "table" then
		progress.Found = {}
	end
	if type(progress.Seen) ~= "table" then
		progress.Seen = {}
	end
	if type(progress.Feats) ~= "table" then
		progress.Feats = {}
	end
	if type(progress.CursedBargains) ~= "number" then
		progress.CursedBargains = 0
	end
	return progress
end

local function earnedOf(data: any): { [string]: boolean }
	if type(data.RelicUnlocks) ~= "table" then
		data.RelicUnlocks = {}
	end
	return data.RelicUnlocks
end

local function monstersOf(data: any): { [string]: number }
	if type(data.Codex) ~= "table" then
		data.Codex = {}
	end
	if type(data.Codex.Monsters) ~= "table" then
		data.Codex.Monsters = {}
	end
	return data.Codex.Monsters
end

--[ Private ]--

-- Pushes the profile now (an unlock) or within FLUSH_SECONDS (a counter).
function RelicUnlockService._push(self: typeof(RelicUnlockService), player: Player, now: boolean?)
	local function flush()
		self._flushScheduled[player] = nil
		local data = profileOf(player)
		if data and player:IsDescendantOf(Players) then
			DataService:SetProfileValue(player, "RelicProgress", data.RelicProgress)
		end
	end
	if now then
		flush()
		return
	end
	if self._flushScheduled[player] then
		return
	end
	self._flushScheduled[player] = true
	task.delay(FLUSH_SECONDS, flush)
end

--[ Public API ]--

function RelicUnlockService.IsUnlocked(_self: typeof(RelicUnlockService), player: Player, relicName: string): boolean
	return relicUnlocks.isUnlocked(DataService:GetProfileData(player), relicName)
end

-- Unlocks `relicName` for good. True when it was locked until now.
function RelicUnlockService.Unlock(_self: typeof(RelicUnlockService), player: Player, relicName: string): boolean
	local data = profileOf(player)
	if not data or not RelicData[relicName] or relicUnlocks.isUnlocked(data, relicName) then
		return false
	end
	local earned = earnedOf(data)
	earned[relicName] = true
	Log.debug("[RelicUnlockService] " .. player.Name .. " unlocked " .. relicName)
	-- Pushed at once: the client toasts the unlock off the snapshot.
	DataService:SetProfileValue(player, "RelicUnlocks", earned)
	return true
end

-- Unlocks every relic whose achievement reads `featId` and is now met.
function RelicUnlockService._checkAchievements(self: typeof(RelicUnlockService), player: Player, featId: string)
	local relics = RelicUnlockData.ByFeat[featId]
	local data = relics and profileOf(player)
	if not relics or not data then
		return
	end
	local count = tonumber(progressOf(data).Feats[featId]) or 0
	for _, relicName in relics do
		if count >= RelicUnlockData.Achievements[relicName].target then
			self:Unlock(player, relicName)
		end
	end
end

-- How many Cursed relics `player` holds in this run.
local function cursedHeld(player: Player): number
	local held = 0
	for relicName, count in RelicService:GetRelicsRegistry(player) do
		local relic = RelicData[relicName]
		if relic and relic.rarity == ItemRarity.Cursed and (tonumber(count) or 0) > 0 then
			held += 1
		end
	end
	return held
end

-- A relic picked up, in any run: Found (the Codex's discovered list).
function RelicUnlockService.RecordRelicFound(self: typeof(RelicUnlockService), player: Player, relicName: string)
	local data = profileOf(player)
	local relic = RelicData[relicName]
	if not data or not relic or relic.retired then
		return
	end
	local found = progressOf(data).Found
	if found[relicName] then
		return
	end
	found[relicName] = true
	-- Pushed at once: the client toasts the discovery off the snapshot.
	self:_push(player, true)
end

-- Relics shown to the player (an offer's cards, a merchant's shelf, an
-- event's floor fan). Batched: the cards dealt now already chose their
-- badges from the snapshot they arrived with.
function RelicUnlockService.RecordSeen(self: typeof(RelicUnlockService), player: Player, relicNames: { string })
	local data = profileOf(player)
	if not data then
		return
	end
	local seen = progressOf(data).Seen
	local changed = false
	for _, relicName in relicNames do
		if type(relicName) == "string" and RelicData[relicName] and not seen[relicName] then
			seen[relicName] = true
			changed = true
		end
	end
	if changed then
		self:_push(player)
	end
end

-- Adds to a lifetime count (Perfect Dodges, Spells cast, ...), and unlocks
-- the relic whose achievement it completes (2026-12-25).
function RelicUnlockService.AddFeat(self: typeof(RelicUnlockService), player: Player, featId: string, amount: number?)
	local data = profileOf(player)
	if not data or type(featId) ~= "string" then
		return
	end
	local feats = progressOf(data).Feats
	feats[featId] = (tonumber(feats[featId]) or 0) + (amount or 1)
	self:_push(player)
	self:_checkAchievements(player, featId)
	-- Ice Cream's achievement: the spells of ONE run.
	if featId == "SpellsCast" then
		self:AddRunFeat(player, "RunSpellsCast")
	end
end

-- Adds to a count of THIS RUN; the profile keeps the best run's.
function RelicUnlockService.AddRunFeat(self: typeof(RelicUnlockService), player: Player, featId: string)
	local data = profileOf(player)
	if not data then
		return
	end
	local run = self._runFeats[player] or {}
	self._runFeats[player] = run
	run[featId] = (run[featId] or 0) + 1
	local feats = progressOf(data).Feats
	if run[featId] > (tonumber(feats[featId]) or 0) then
		feats[featId] = run[featId]
		self:_push(player)
		self:_checkAchievements(player, featId)
	end
end

-- A takedown (the killing blow or a live assist) on `model`.
function RelicUnlockService.OnTakedown(self: typeof(RelicUnlockService), player: Player, model: Model)
	local data = profileOf(player)
	if not data then
		return
	end
	-- The Codex lists a monster once it is DEFEATED (2026-12-26, the
	-- user's call; the first hit listed it as "met" before). The first
	-- takedown is pushed at once: the client toasts the discovery off
	-- the snapshot.
	local mobName = model.Name
	local firstTakedown = false
	if MobData[mobName] then
		local monsters = monstersOf(data)
		firstTakedown = (tonumber(monsters[mobName]) or 0) <= 0
		monsters[mobName] = (tonumber(monsters[mobName]) or 0) + 1
	end

	local kind = DamageService:LastHitKind(model, player.Name, TAKEDOWN_HIT_WINDOW)
	if kind == "Ranged" then
		self:AddFeat(player, "RangedTakedowns")
	elseif kind == "Arcane" then
		self:AddFeat(player, "ArcaneTakedowns")
	end

	-- The achievements' takedown counts (2026-12-25).
	local statuses: any = Blitz.OptionalService("StatusConditionService")
	local burning = statuses ~= nil and statuses:IsBurning(model)
	local poisoned = statuses ~= nil and statuses:IsPoisoned(model)
	if burning then
		self:AddFeat(player, "BurningTakedowns")
		if kind == "Melee" or kind == "Ranged" then
			self:AddRunFeat(player, "RunBurningWeaponTakedowns")
		end
	end
	if poisoned then
		self:AddFeat(player, "PoisonedTakedowns")
	end
	if model:GetAttribute(Attributes.Corrupted) == true then
		self:AddFeat(player, "CorruptedTakedowns")
	end

	-- Bosses AND Minibosses (Bosses alone until 2026-12-25).
	local enemyType = model:GetAttribute(Attributes.EnemyType)
	if enemyType == EnemyTypes.Boss or enemyType == EnemyTypes.Miniboss then
		self:AddFeat(player, "BossesDefeated")
		if poisoned then
			self:AddFeat(player, "PoisonedBossTakedowns")
		end
		if DamageService:GetStandingDefense(player) >= RelicUnlockData.ARMORED_DEFENSE then
			self:AddFeat(player, "ArmoredBossTakedowns")
		end
		if cursedHeld(player) >= 3 then
			self:AddFeat(player, "ThreeCurseBossTakedowns")
		end
	end
	self:_push(player, firstTakedown)
end

-- A Cursed Shrine bargain accepted: the count (a stat since 2026-11-08;
-- the Cursed relics unlock by level).
function RelicUnlockService.OnCursedBargain(self: typeof(RelicUnlockService), player: Player)
	local data = profileOf(player)
	if not data then
		return
	end
	progressOf(data).CursedBargains += 1
	-- Pinata's achievement. Before the hand is dealt (EventService), so
	-- the fresh curse can already be in it.
	self:AddFeat(player, "CursedBargainsStruck")
end

-- /unlockrelics: every relic unlocked (`all`), or back to the starting
-- pool with every counter cleared (`reset`).
function RelicUnlockService.DebugSet(_self: typeof(RelicUnlockService), player: Player, all: boolean): boolean
	local data = profileOf(player)
	if not data then
		return false
	end
	local earned = {}
	if all then
		for relicName, relic in RelicData do
			if not relic.retired and not RelicUnlockData.Start[relicName] then
				earned[relicName] = true
			end
		end
	else
		data.RelicProgress = nil
		progressOf(data)
		monstersOf(data)
		table.clear(data.Codex.Monsters)
	end
	data.RelicUnlocks = earned
	DataService:SetProfileValue(player, "RelicUnlocks", earned)
	return true
end

--[ Lifecycle ]--

function RelicUnlockService.Start(self: typeof(RelicUnlockService))
	RelicService.Signals.OnRelicsUpdated:Connect(function(player: Player, relicName: string?, count: number?)
		if type(relicName) == "string" and type(count) == "number" and count > 0 then
			self:RecordRelicFound(player, relicName)
		end
	end)
	Players.PlayerRemoving:Connect(function(player: Player)
		self._flushScheduled[player] = nil
		self._runFeats[player] = nil
	end)

	-- Earth Summoning Horn's achievement: every Orb picked up.
	local drops: any = Blitz.OptionalService("DropService")
	if drops then
		drops.OnDropCollected:Connect(function(player: Player, dropType: string)
			if dropType == DropTypes.Health or dropType == DropTypes.Mana then
				self:AddFeat(player, "OrbsCollected")
			end
		end)
	end

	-- DungeonService requires its consumers: looked up, never required.
	local dungeons: any = Blitz.OptionalService("DungeonService")
	if dungeons then
		dungeons.Signals.OnRunStarted:Connect(function()
			table.clear(self._runFeats)
		end)
		-- Sword of Eternal Abyss's achievement: the run cleared holding
		-- two curses.
		dungeons.Signals.OnFinalDungeonCompleted:Connect(function()
			for _, player in Players:GetPlayers() do
				if cursedHeld(player) >= 2 then
					self:AddFeat(player, "RunsClearedTwoCurses")
				end
			end
		end)
	end
end

return RelicUnlockService
