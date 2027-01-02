--!strict
--[[
	Module: Server/Services/RunEscrowService.lua
	Description:
	The run-scoped ESCROW: the run's gear and the three run currencies.
	What rides it:

	  * GEAR -- RUN-BOUND AGAIN since 2026-12-08 (it banked at pickup from
	    2026-10-31 until then). A picked-up piece goes into the player's
	    RUN BAG, at most the floor's bag size (4 / 5 / 6); a pickup past that is
	    refused ("Run bag full!") and the drop stays on the floor. The bag
	    banks into the profile only on the walk-out through the exit portal
	    (or a leave / death after the clear). A FULL DEATH (the revive bar
	    ran out) SPILLS the whole bag round the body as PUBLIC drops, like
	    Minecraft: a teammate can carry them out, or the player after a
	    paid revive. A downed player keeps the bag until then, and a
	    leaver spills it where they stood. The Run Bag window
	    (RunInventoryInterfaceController) shows it and can drop a piece.

	  * ENCHANTMENT SCROLLS (2026-12-21) ride the bag too, outside its
	    gear slots (no cap): banked into the profile's scrolls with the
	    gear, spilled with it as PUBLIC scroll drops on a full death or a
	    leave (EnchantmentScrollService.DropScroll). Replicated as
	    `scrolls`, a list of { enchantment, tier }.

	  * GEMS -- the run currency. Mobs drop them, the Merchant and the
	    Relic Slot stand spend them, and they are DISCARDED when the run
	    ends: spend or lose. Replicated as `gems` and mirrored onto the
	    RunGems attribute (Pot O' Gold Sword reads it client-side).
	  * COINS -- permanent Gold, from the chests, the pots and gear sales.
	    Banked into the profile's Gold at the end of the run.
	  * ARCANE CRYSTALS -- the spell currency, from the chests and the
	    veins, banked exactly like the Coins.

	How a run ends decides the share (design call, 2026-10-30):
	  * EXTRACTION (any floor's exit portal, :ClaimRewards; or a death
	    after the final boss is down): ALL the Coins and Crystals bank.
	  * FULL DEATH, WIPE or LEAVE otherwise: NOTHING banks
	    (OUT_OF_RUN_KEEP = 0 since 2026-12-14, the extraction run; all of
	    it from 2026-10-31, half before). A leave always loses it. The bank still waits for
	    LifeService.OnPlayerFullyDied for a DOWNED player, so a revive
	    keeps the run intact.
	  * Gems die with the run on every path (and no longer drop: Gems have
	    no sink since the Merchant left, DropService GEMS_ENABLED).

	Beating the boss is not the same as getting out. The escrow stays on
	screen after the boss dies, until the player walks through the exit
	portal; nothing is hooked to OnDungeonCompleted. The claim rides
	LifeService's OnPlayerLeavingToLobby, fired once the lobby teleport
	has gone out.

	Every write goes through _commit, which republishes the mirrors, so
	the table, the EscrowData property and the attribute never disagree.

	Replication: EscrowData is per-player (SetFor) --
	  { items = { EscrowItem }, gems = number, coins = number,
	    arcaneCrystals = number }
	ToolBarInterface's currency readouts and the Run Bag render from it.

	The owned-gear cap still applies at pickup (InventoryCapData): owned
	plus carried, so banking the bag can never overfill the inventory.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local InventoryCapData = require(ReplicatedStorage.Submodules.Core.Shared.Data.InventoryCapData)
local countOwnedGear = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.countOwnedGear)
local CurrencyService =
	require(ServerScriptService.Submodules.Core.Source.Services.DataService.SubServices.CurrencyService)
local LifeService = require(ServerScriptService.Services.LifeService)
local TextIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.TextIndicatorService)
local PlayerNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Player)
local RemoteProperty = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Network.RemoteProperty)
local InventoryType = require(ReplicatedStorage.Submodules.Core.Shared.Enums.InventoryType)
local GearTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.GearTypes)
local CurrencyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CurrencyTypes)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local Log = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Log)
local FriendBonusData = require(ReplicatedStorage.Submodules.Core.Shared.Data.FriendBonusData)
local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local EnchantmentScrollData = require(ReplicatedStorage.Submodules.Core.Shared.Data.EnchantmentScrollData)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)

-- { gearType, armorSlot?, item = <inventory entry> }: GearDrop's pickup.
type EscrowItem = { [string]: any }
-- A carried enchantment scroll.
type EscrowScroll = { enchantment: string, tier: number }

local RunEscrowService = {
	Name = "RunEscrowService",
	Dependencies = { DataService, CurrencyService, LifeService, TextIndicatorService } :: { any },
}

-- Per-player escrow snapshot (SetFor; was a replicated property), see
-- the module header.
RunEscrowService._escrowProperty = RemoteProperty.Server({
	changed = PlayerNetwork.EscrowDataChanged,
	get = PlayerNetwork.GetEscrowData,
}, { items = {}, scrolls = {}, gems = 0, coins = 0, arcaneCrystals = 0 })

--[ Constants ]--

-- The Run Bag's size follows the run's FLOOR since 2026-12-14
-- (DifficultyData.BagSlotsFor: 4 / 5 / 6, the relic cap's numbers; by tier
-- 5 / 6 / 7 / 8 from 2026-12-08, a flat 8 and 5 earlier that day, 15 until
-- 2026-10-31). Sent to the client as the snapshot's `capacity`.
-- The death spill's ring: each item lands in its own wedge round the body,
-- between MIN and MAX studs out, with this much of the wedge as jitter.
local DEATH_SPILL_MIN_RADIUS = 3
local DEATH_SPILL_MAX_RADIUS = 5
local DEATH_SPILL_ANGLE_JITTER = 0.6

--[ Properties ]--

RunEscrowService._escrow = {} :: {
	[number]: {
		items: { EscrowItem },
		scrolls: { EscrowScroll },
		gems: number,
		coins: number,
		arcaneCrystals: number,
	},
}

--[ Private helpers ]--

-- Read CLIENT-side by Pot O' Gold Sword's runtimeDescriptionCallback (see
-- _replicate). Keep in step with RelicData.
local RUN_GEMS_ATTRIBUTE = "RunGems"

-- Whether the run's final boss is down (DungeonService Run.cleared): the
-- escrow is then safe -- a death banks it rather than losing it.
-- DungeonService is a consumer of this module, so it is reached at call time.
-- The share of the Coins and Arcane Crystals a player keeps when they are out
-- of a run they did not extract from: fully dead, wiped, or gone. NONE since
-- 2026-12-14 (the extraction run, Docs/Extraction.md: a death or a
-- disconnect loses everything found in the run; only the exit portal
-- banks it). ALL of it from 2026-10-31, half before that. Kept as a knob.
local OUT_OF_RUN_KEEP = 0

local function runIsCleared(): boolean
	local dungeonService = Blitz.OptionalService("DungeonService")
	return dungeonService ~= nil and dungeonService:IsRunCleared() == true
end

-- The Run Bag's size on the run's current floor (floor 1's outside a run).
local function bagSlots(): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	local run = dungeonService and dungeonService:GetRun()
	-- The Endless Tower: the biggest bag from the start (a stage's rung
	-- can step back to floor 1, and the bag never shrinks).
	if run and run.tower then
		return DifficultyData.MaxBagSlots
	end
	local floor = if run and dungeonService then dungeonService:GetFloor() else 1
	return DifficultyData.BagSlotsFor(run and run.difficulty, floor)
end

function RunEscrowService._getOrCreate(self: typeof(RunEscrowService), player: Player)
	local entry = self._escrow[player.UserId]
	if not entry then
		entry = { items = {}, scrolls = {}, gems = 0, coins = 0, arcaneCrystals = 0 }
		self._escrow[player.UserId] = entry
	end
	return entry
end

-- Nothing to bank: no gear, no scrolls, no Coins and no Crystals (Gems
-- never bank; `withGems` counts them too).
local function isEmpty(entry: any, withGems: boolean?): boolean
	return entry == nil
		or (
			#entry.items == 0
			and #entry.scrolls == 0
			and entry.coins == 0
			and (entry.arcaneCrystals or 0) == 0
			and (not withGems or (entry.gems or 0) == 0)
		)
end

function RunEscrowService._replicate(self: typeof(RunEscrowService), player: Player)
	local entry = self:_getOrCreate(player)
	self._escrowProperty:SetFor(player, {
		items = entry.items,
		scrolls = entry.scrolls,
		capacity = bagSlots(),
		gems = entry.gems or 0,
		coins = entry.coins,
		arcaneCrystals = entry.arcaneCrystals,
	})

	-- Same coin count, mirrored onto an ATTRIBUTE. The Comm property above is
	-- what the run UI reads; this exists because relic
	-- runtimeDescriptionCallbacks run on the CLIENT, where no server service
	-- is reachable, and attributes replicate on their own — the same reason
	-- PlayerStatsService stamps BonusHealthPercent. Pot O' Gold Sword reads it
	-- to show its live damage bonus. Every coin change already funnels through
	-- _replicate, so the number can't go stale.
	player:SetAttribute(RUN_GEMS_ATTRIBUTE, entry.gems or 0)
end

-- The ONLY writers of a player's currency counts. Credit, tax, spend,
-- bank and discard all land here: the escrow table is written, then both
-- mirrors are republished from it (_replicate), so the table, the
-- EscrowData property and the RunGems attribute can never disagree.
function RunEscrowService._commitGems(self: typeof(RunEscrowService), player: Player, value: number)
	local entry = self:_getOrCreate(player)
	entry.gems = math.max(0, math.floor(value))
	self:_replicate(player)
end

function RunEscrowService._commitCoins(self: typeof(RunEscrowService), player: Player, value: number)
	local entry = self:_getOrCreate(player)
	entry.coins = value
	self:_replicate(player)
end

-- Empties the whole escrow (a bank or a discard). A NEW entry replaces
-- the old one; the coin wipe then republishes through _commitCoins like
-- any other coin change.
function RunEscrowService._clearEscrow(self: typeof(RunEscrowService), player: Player)
	self._escrow[player.UserId] = { items = {}, scrolls = {}, gems = 0, coins = 0, arcaneCrystals = 0 }
	self:_commitCoins(player, 0)
end

--[ Public API ]--

-- Floats a short red line over the player's head (a refused pickup).
local function refuse(player: Player, text: string)
	local character = player.Character
	if TextIndicatorService and character then
		TextIndicatorService:ShowIndicator(
			player,
			((character:FindFirstChild("Head") :: BasePart?) or character.PrimaryPart) :: BasePart,
			text,
			Color3.fromRGB(255, 90, 90),
			true
		)
	end
end

-- Puts one carried piece into the profile's inventory table (not saved:
-- the caller writes the table once). False for a malformed entry.
local function routeIntoInventory(player: Player, inventory: { [string]: any }, escrowItem: EscrowItem): boolean
	if escrowItem.gearType == GearTypes.Weapon then
		if not inventory[InventoryType.Weapon] then
			inventory[InventoryType.Weapon] = {}
		end
		table.insert(inventory[InventoryType.Weapon], escrowItem.item)
		return true
	elseif escrowItem.gearType == GearTypes.Armor and escrowItem.armorSlot then
		if not inventory[InventoryType.Gear] then
			inventory[InventoryType.Gear] = {}
		end
		if not inventory[InventoryType.Gear][escrowItem.armorSlot] then
			inventory[InventoryType.Gear][escrowItem.armorSlot] = {}
		end
		table.insert(inventory[InventoryType.Gear][escrowItem.armorSlot], escrowItem.item)
		return true
	end
	warn(
		("[RunEscrowService] Skipping malformed run item for %s (gearType=%s)"):format(
			player.Name,
			tostring(escrowItem.gearType)
		)
	)
	return false
end

-- Puts a picked-up gear entry into the player's RUN BAG (2026-12-08; it
-- banked straight into the profile from 2026-10-31 until then). Returns
-- false, and the drop stays on the floor, when the bag holds
-- the tier's bagSlots already or owned + carried would overfill the inventory
-- (InventoryCapData). `escrowItem` = { gearType, armorSlot?, item } where
-- `item` is the fully-built inventory entry (GearDrop:_buildInventoryEntry
-- shape): banking inserts it verbatim, so the stats the player saw on the
-- floor are exactly what they keep.
function RunEscrowService.AddItem(self: typeof(RunEscrowService), player: Player, escrowItem: EscrowItem): boolean
	local entry = self:_getOrCreate(player)
	if
		escrowItem.gearType ~= GearTypes.Weapon
		and not (escrowItem.gearType == GearTypes.Armor and escrowItem.armorSlot)
	then
		warn(
			("[RunEscrowService] Refusing malformed pickup for %s (gearType=%s)"):format(
				player.Name,
				tostring(escrowItem.gearType)
			)
		)
		return false
	end
	if
		countOwnedGear(DataService and DataService:GetProfileData(player)) + #entry.items >= InventoryCapData.BASE_SLOTS
	then
		refuse(player, "Bag full!")
		return false
	end
	local capacity = bagSlots()
	if #entry.items >= capacity then
		refuse(player, string.format("Run bag full! (%d)", capacity))
		return false
	end

	table.insert(entry.items, escrowItem)
	-- Ticked only on an ACCEPTED pickup, so an item refused by the caps
	-- above never reads as a gain. Monotonic: it answers "something was
	-- just picked up" (SpiritCompanion), not "how much is carried".
	player:SetAttribute(Attributes.GearGained, ((player:GetAttribute(Attributes.GearGained) or 0) :: number) + 1)
	self:_replicate(player)
	return true
end

-- Puts a picked-up enchantment scroll into the Run Bag (2026-12-21; it
-- banked at pickup before). No slot cap: scrolls sit beside the gear.
-- False for a scroll that is not a real one.
function RunEscrowService.AddScroll(
	self: typeof(RunEscrowService),
	player: Player,
	enchantment: string,
	tier: number
): boolean
	if not EnchantmentScrollData.IsScrollEnchantment(enchantment) then
		return false
	end
	local entry = self:_getOrCreate(player)
	table.insert(entry.scrolls, { enchantment = enchantment, tier = tier })
	self:_replicate(player)
	local character = player.Character
	if TextIndicatorService and character then
		TextIndicatorService:ShowIndicator(
			player,
			((character:FindFirstChild("Head") :: BasePart?) or character.PrimaryPart) :: BasePart,
			"+" .. EnchantmentScrollData.DisplayName(enchantment, tier),
			EnchantmentScrollData.Color(enchantment),
			true
		)
	end
	return true
end

-- Banks the carried scrolls into the profile and empties them.
function RunEscrowService.BankScrolls(self: typeof(RunEscrowService), player: Player)
	local entry = self._escrow[player.UserId]
	if not entry or #entry.scrolls == 0 then
		return
	end
	local scrollService = Blitz.OptionalService("EnchantmentScrollService")
	if not scrollService then
		warn(("[RunEscrowService] Scroll bank failed -- no EnchantmentScrollService for %s"):format(player.Name))
		return
	end
	local banked = 0
	for _, scroll in entry.scrolls do
		if scrollService:Grant(player, scroll.enchantment, scroll.tier) then
			banked += 1
		end
	end
	entry.scrolls = {}
	self:_replicate(player)
	Log.debug(("[RunEscrowService] Banked %d scrolls for %s"):format(banked, player.Name))
end

-- How many pieces the player is carrying (the Run Bag).
function RunEscrowService.GetItemCount(self: typeof(RunEscrowService), player: Player): number
	local entry = self._escrow[player.UserId]
	return if entry then #entry.items else 0
end

-- Banks the Run Bag into the profile (one SetProfileValue write) and
-- empties it. The end-of-run summary lists what was banked: gear that
-- spilled on a death was never the player's to keep.
function RunEscrowService.BankItems(self: typeof(RunEscrowService), player: Player)
	local entry = self._escrow[player.UserId]
	if not entry or #entry.items == 0 then
		return
	end
	local profile = DataService and DataService:GetProfileData(player)
	if not profile or not profile.Inventory then
		warn(("[RunEscrowService] Gear bank failed -- no inventory profile for %s"):format(player.Name))
		return
	end
	local summaries = Blitz.OptionalService("RunSummaryService")
	local banked = 0
	for _, escrowItem in entry.items do
		if routeIntoInventory(player, profile.Inventory, escrowItem) then
			banked += 1
			if summaries then
				summaries:NoteGear(player, escrowItem.item)
			end
		end
	end
	entry.items = {}
	DataService:SetProfileValue(player, "Inventory", profile.Inventory)
	self:_replicate(player)
	Log.debug(("[RunEscrowService] Banked %d run items for %s"):format(banked, player.Name))
end

-- Credits Gems (post-multiplier value from DropService's credit path).
function RunEscrowService.AddGems(self: typeof(RunEscrowService), player: Player, amount: number)
	self:_commitGems(player, (self:_getOrCreate(player).gems or 0) + amount)
end

function RunEscrowService.GetGems(self: typeof(RunEscrowService), player: Player): number
	return self:_getOrCreate(player).gems or 0
end

-- Debits Gems if the balance covers it; false (and no change) otherwise.
-- The Merchant and the Relic Slot stand are the spenders.
function RunEscrowService.SpendGems(self: typeof(RunEscrowService), player: Player, amount: number): boolean
	local entry = self:_getOrCreate(player)
	if amount <= 0 or (entry.gems or 0) < amount then
		return false
	end
	self:_commitGems(player, entry.gems - amount)
	return true
end

-- Dragon Lantern's drawback (2026-11-04; a 10% cut of the run's coins
-- before): takes `amount` coins from THIS RUN's coins only, never below 0.
-- Gold banked before the run is never touched (2026-11-08; it spilled
-- into the bank before). Returns what was taken.
function RunEscrowService.LoseCoins(self: typeof(RunEscrowService), player: Player, amount: number): number
	local entry = self:_getOrCreate(player)
	local taken = math.min(entry.coins or 0, math.max(math.floor(amount), 0))
	if taken > 0 then
		self:_commitCoins(player, entry.coins - taken)
	end
	return taken
end

-- Credits Coins (a reward chest's payout, post dungeon scale). Cargo
-- only -- nothing spends these mid-run; they bank into Gold on the walk
-- out.
function RunEscrowService.AddCoins(self: typeof(RunEscrowService), player: Player, amount: number)
	self:_commitCoins(player, self:_getOrCreate(player).coins + amount)
end

-- Arcane Crystals rides the escrow under the same rules as coins: banked to
-- the profile on clear, gone on death. No tax, no multipliers.
function RunEscrowService.AddArcaneCrystals(self: typeof(RunEscrowService), player: Player, amount: number)
	local entry = self:_getOrCreate(player)
	entry.arcaneCrystals = (entry.arcaneCrystals or 0) + math.max(0, math.floor(amount))
	self:_replicate(player)
end

function RunEscrowService.GetArcaneCrystals(self: typeof(RunEscrowService), player: Player): number
	local entry = self._escrow[player.UserId]
	return if entry then (entry.arcaneCrystals or 0) else 0
end

function RunEscrowService.GetCoins(self: typeof(RunEscrowService), player: Player): number
	return self:_getOrCreate(player).coins
end

-- Banks the whole escrow at a CLEAR: the Run Bag and all the Coins and
-- Crystals into the profile, the Gems discarded.
function RunEscrowService.BankAll(self: typeof(RunEscrowService), player: Player)
	local entry = self._escrow[player.UserId]
	if isEmpty(entry) then
		-- Gems alone are nothing to bank: they die with the run.
		self:_clearEscrow(player)
		return
	end
	self:BankItems(player)
	self:BankScrolls(player)
	self:BankCurrencies(player, 1)
	Log.debug(("[RunEscrowService] Banked the run for %s (%d gems discarded)"):format(player.Name, entry.gems or 0))
	self:_clearEscrow(player)
end

-- Banks the Coins and Arcane Crystals (the profile's Gold and Crystals) and
-- zeroes them in the escrow, leaving the Gems where they are.
-- `keepFraction` (default all) is the share that reaches the
-- profile; the rest is lost. A full death, a wipe and a leave keep
-- OUT_OF_RUN_KEEP (design call, 2026-10-30; they kept it all before).
function RunEscrowService.BankCurrencies(self: typeof(RunEscrowService), player: Player, keepFraction: number?)
	local entry = self._escrow[player.UserId]
	if not entry or (entry.coins == 0 and (entry.arcaneCrystals or 0) == 0) then
		return
	end
	if not (DataService and DataService:GetProfileData(player)) then
		warn(("[RunEscrowService] Currency bank failed — no profile for %s"):format(player.Name))
		return
	end
	local keep = math.clamp(keepFraction or 1, 0, 1)
	local coins = math.floor(entry.coins * keep)
	local crystals = math.floor((entry.arcaneCrystals or 0) * keep)
	-- The friend bonus (FriendBonusService, 2026-11-08): each friend in the
	-- run adds its share on top, before the Store boosts multiply the
	-- write (CurrencyService), and the player is told what it added.
	local friendBonus = player:GetAttribute(Attributes.FriendBonus)
	if type(friendBonus) == "number" and friendBonus > 0 then
		local bonusCoins = math.floor(coins * friendBonus + 0.5)
		local bonusCrystals = math.floor(crystals * friendBonus + 0.5)
		coins += bonusCoins
		crystals += bonusCrystals
		if bonusCoins > 0 or bonusCrystals > 0 then
			local parts = {}
			if bonusCoins > 0 then
				table.insert(parts, string.format("+%d Gold", bonusCoins))
			end
			if bonusCrystals > 0 then
				table.insert(parts, string.format("+%d Crystals", bonusCrystals))
			end
			UserNotificationService:RequestUserNotification(player, {
				titleText = "Friend Bonus " .. FriendBonusData.Format(friendBonus),
				titleTextColor3 = NotificationColors.Success,
				text = table.concat(parts, ", ") .. " for playing with friends!",
			})
		end
	end
	if coins > 0 then
		CurrencyService:SetCurrencyValue(
			player,
			CurrencyTypes.Gold,
			CurrencyService:GetCurrencyValue(player, CurrencyTypes.Gold) + coins,
			{ transaction = "Gameplay", sku = "RunLoot" }
		)
	end
	if crystals > 0 then
		CurrencyService:SetCurrencyValue(
			player,
			CurrencyTypes.ArcaneCrystals,
			CurrencyService:GetCurrencyValue(player, CurrencyTypes.ArcaneCrystals) + crystals,
			{ transaction = "Gameplay", sku = "RunLoot" }
		)
	end
	entry.arcaneCrystals = 0
	self:_commitCoins(player, 0)
	Log.debug(
		("[RunEscrowService] Banked %d coins + %d arcane crystals for %s (currencies only)"):format(
			coins,
			crystals,
			player.Name
		)
	)
end

-- THE claim entry point — call this when a player walks through the exit
-- portal. Banks their escrow into the profile and empties it.
--
-- The portal owns the TIMING; this method owns the transaction. It does not
-- verify the boss is dead or that a portal exists, because the portal only
-- spawns post-clear and re-deriving that here would just be a second source
-- of truth to keep in sync.
--
-- Returns true only if something was actually banked, so the caller can gate
-- a reward flourish on it instead of playing one over an empty claim.
-- Refuses for a player in the death state (downed or fully dead): a body
-- on the floor shouldn't be able to claim.
--
-- Until the portal exists, drive it from the command bar:
--   require(game.ServerScriptService.Services.RunEscrowService):ClaimRewards(game.Players.SomeUser)
function RunEscrowService.ClaimRewards(self: typeof(RunEscrowService), player: Player): boolean
	-- A dead player cannot claim -- unless the run is already won (final
	-- boss down): then the lobby teleport after the death banks it.
	if LifeService and LifeService:IsDeathState(player) and not runIsCleared() then
		return false
	end

	local entry = self._escrow[player.UserId]
	if isEmpty(entry) then
		-- Nothing to bank; Gems (if any) die with the run.
		self:_clearEscrow(player)
		return false
	end

	self:BankAll(player)
	return true
end

-- Ends the escrow -- a party WIPE, or disconnect mid-run. The Coins and
-- Arcane Crystals are BANKED first (BankCurrencies: all of them after a
-- clear, OUT_OF_RUN_KEEP before one); the Gems die, and so does any gear
-- still in the bag (a full death spilled it first; after a clear it
-- banks). A single death does NOT land here (see Start): a revive would
-- otherwise bring the player back with nothing to show for the run.
function RunEscrowService.Discard(self: typeof(RunEscrowService), player: Player, reason: string?)
	local entry = self._escrow[player.UserId]
	if isEmpty(entry, true) then
		return
	end

	if runIsCleared() then
		self:BankItems(player)
		self:BankScrolls(player)
	end
	self:BankCurrencies(player, if runIsCleared() then 1 else OUT_OF_RUN_KEEP)

	Log.debug(
		("[RunEscrowService] Discarded %d gems for %s (%s)"):format(
			entry.gems or 0,
			player.Name,
			reason or "unspecified"
		)
	)

	self:_clearEscrow(player)
end

--[ The spills ]--

-- Takes the bag's `index`-th piece out and puts it on the floor as a
-- PUBLIC drop (GearDropService.DropExistingGear, which keeps its rolled
-- stats for whoever picks it up). The bag is written FIRST so a duplicate
-- request cannot drop the same piece twice, and the piece goes back if
-- nothing could spawn.
function RunEscrowService._dropItemAt(
	self: typeof(RunEscrowService),
	player: Player,
	index: number,
	origin: Vector3,
	landing: Vector3?,
	silentPop: boolean?
): boolean
	local gearDropService = Blitz.OptionalService("GearDropService")
	if not gearDropService then
		return false
	end
	local entry = self:_getOrCreate(player)
	local dropped = table.remove(entry.items, index)
	if not dropped then
		return false
	end
	self:_replicate(player)
	if not gearDropService:DropExistingGear(player, origin, dropped, landing, silentPop) then
		table.insert(entry.items, math.min(index, #entry.items + 1), dropped)
		self:_replicate(player)
		return false
	end
	return true
end

-- The Run Bag's drop button (PlayerNetwork.DropRunItem), by uuid: the
-- piece lands by the player. Not while dead or downed.
function RunEscrowService._onDropItem(self: typeof(RunEscrowService), player: Player, uuid: string): boolean
	if typeof(uuid) ~= "string" or uuid == "" or LifeService:IsDeathState(player) then
		return false
	end
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not hrp then
		return false
	end
	local entry = self:_getOrCreate(player)
	for index, escrowItem in entry.items do
		if type(escrowItem.item) == "table" and escrowItem.item.uuid == uuid then
			return self:_dropItemAt(player, index, hrp.Position)
		end
	end
	return false
end

-- Where a spill starts: the body's root, else the recorded death spot.
function RunEscrowService._spillOrigin(_self: typeof(RunEscrowService), player: Player): Vector3?
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if hrp then
		return hrp.Position
	end
	return LifeService:GetDeathPosition(player)
end

-- THE SPILL (a full death or a leave): the whole bag out of `player` in
-- ONE burst, every piece in its own wedge of a ring round the body, as
-- public drops. One pop for the burst: the rest are stamped silent.
function RunEscrowService.SpillAll(self: typeof(RunEscrowService), player: Player, reason: string)
	local entry = self._escrow[player.UserId]
	if not entry or (#entry.items == 0 and #entry.scrolls == 0) then
		return
	end
	local origin = self:_spillOrigin(player)
	if not origin then
		warn(
			("[RunEscrowService] %s %s with %d run items but no body or death spot: nothing spilled"):format(
				player.Name,
				reason,
				#entry.items + #entry.scrolls
			)
		)
		return
	end
	-- The scrolls first, as public drops scattered round the body (the
	-- list is emptied before they spawn, so nothing spills twice).
	local scrollService = Blitz.OptionalService("EnchantmentScrollService")
	if scrollService and #entry.scrolls > 0 then
		local scrolls = entry.scrolls
		entry.scrolls = {}
		self:_replicate(player)
		for _, scroll in scrolls do
			scrollService:DropScroll(player, origin, scroll.enchantment, scroll.tier, true)
		end
	end
	if #entry.items == 0 then
		return
	end
	local wedge = (2 * math.pi) / #entry.items
	local ringStart = math.random() * 2 * math.pi
	local slot = 0
	local dropped = 0
	while self._escrow[player.UserId] == entry and #entry.items > 0 and player.Parent ~= nil do
		local angle = ringStart + slot * wedge + (math.random() - 0.5) * wedge * DEATH_SPILL_ANGLE_JITTER
		local radius = DEATH_SPILL_MIN_RADIUS + math.random() * (DEATH_SPILL_MAX_RADIUS - DEATH_SPILL_MIN_RADIUS)
		local landing = origin + Vector3.new(math.cos(angle) * radius, 0, math.sin(angle) * radius)
		slot += 1
		if self:_dropItemAt(player, 1, origin, landing, dropped > 0) then
			dropped += 1
		else
			-- It went back into the bag: leave it and the rest.
			break
		end
	end
	Log.debug(("[RunEscrowService] %s %s: spilled %d run items"):format(player.Name, reason, dropped))
end

--[ Lifecycle ]--

function RunEscrowService.Start(self: typeof(RunEscrowService))
	PlayerNetwork.DropRunItem.On(function(player: Player, uuid: string): boolean
		return self:_onDropItem(player, uuid)
	end)

	-- The bag's size follows the run's floor: re-send everyone's snapshot
	-- once a floor is up, so the Bag tab shows the new capacity at once.
	local dungeonService = Blitz.OptionalService("DungeonService")
	if dungeonService then
		dungeonService.Signals.OnFloorReady:Connect(function()
			for _, player in Players:GetPlayers() do
				self:_replicate(player)
			end
		end)
	end

	-- Every FULL death (the revive bar ran out) SPILLS the Run Bag round
	-- the body as public drops (2026-12-08) and banks the Coins and
	-- Crystals (OUT_OF_RUN_KEEP). Deliberately NOT OnPlayerDied (= downed):
	-- while the revive window is open a revive bought in time keeps the
	-- bag. The body does not move between the two phases.
	--
	-- A WIPE (every player fully dead, the run over, the lobby teleport
	-- following) spills too, THEN discards every player's escrow. (Death
	-- Defiance charges absorb earlier hits without firing this.)
	LifeService.OnPlayerFullyDied:Connect(function(player: Player, isWipe: boolean?)
		task.spawn(function()
			-- A CLEARED run (final boss down, design call 2026-10: no
			-- extraction) is already won: nothing is lost -- the lobby
			-- teleport that follows banks it.
			if runIsCleared() then
				return
			end
			-- What the death takes, for the DEFEATED summary (2026-12-14).
			local summaries = Blitz.OptionalService("RunSummaryService")
			local entry = self._escrow[player.UserId]
			if summaries and entry then
				summaries:NoteLoss(
					player,
					(entry.coins or 0) * (1 - OUT_OF_RUN_KEEP),
					(entry.arcaneCrystals or 0) * (1 - OUT_OF_RUN_KEEP),
					entry.items
				)
			end
			self:SpillAll(player, "died")
			self:BankCurrencies(player, OUT_OF_RUN_KEEP)
			if isWipe then
				for _, otherPlayer in Players:GetPlayers() do
					self:Discard(otherPlayer, "wipe")
				end
			end
		end)
	end)

	-- A wipe completed by a LEAVER (the last player not fully dead
	-- disconnected) has no full death to hang the discard on, so it lands
	-- here. The death-triggered wipe (lastPlayer set) is already handled
	-- above.
	LifeService.OnPartyWiped:Connect(function(lastPlayer: Player?)
		if lastPlayer or runIsCleared() then
			return
		end
		for _, otherPlayer in Players:GetPlayers() do
			self:Discard(otherPlayer, "wipe")
		end
	end)

	-- NOT hooked to OnDungeonCompleted. Boss defeat used to bank here
	-- immediately, which emptied the escrow the instant the boss died and
	-- blanked the Spire's Bounty panel mid-victory. Claiming happens when the
	-- player actually walks out through the ExitPortal -- the run's winnings
	-- stay on screen, and stay at risk, until then.
	--
	-- And NOT hooked to DungeonService.OnPlayerExtracted either: that fires
	-- when the portal prompt is triggered, BEFORE the lobby teleport is
	-- attempted, and a teleport that never goes out (Studio; a TeleportAsync
	-- failure) left the player standing in the run with an emptied escrow.
	-- LifeService fires OnPlayerLeavingToLobby only once TeleportAsync has
	-- been issued, so the bank is the walk-out itself. The player is still
	-- on this server at that point (the teleport is asynchronous), with
	-- their profile loaded, so the bank lands before PlayerRemoving.
	LifeService.Signals.OnPlayerLeavingToLobby:Connect(function(player: Player)
		self:ClaimRewards(player)
	end)

	-- Disconnect mid-run: the bag spills where the player stood (a
	-- teammate can carry it on; after a clear it banks), the Coins and
	-- Crystals are banked, THEN the entry is dropped. On
	-- PlayerEventService.OnPlayerLeaving, the edge that runs BEFORE the
	-- profile release and the currency registry teardown (both on
	-- OnPlayerRemoved): on raw PlayerRemoving this raced them, and a
	-- leaver carrying Coins or Crystals lost them (QA 2026-10-21, P0 #1).
	-- A DISCONNECT IS A DEATH (2026-12-14, the extraction run): only the
	-- exit portal banks the run, and it empties the escrow before the
	-- teleport's leave lands here, so whatever is left is lost.
	PlayerEventService.OnPlayerLeaving:Connect(function(player: Player)
		self:SpillAll(player, "left")
		self:BankCurrencies(player, OUT_OF_RUN_KEEP)
		self._escrow[player.UserId] = nil
	end)
end

return RunEscrowService
