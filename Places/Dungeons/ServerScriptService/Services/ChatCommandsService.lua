--!strict
--[[
	Module: ChatCommandsService.lua
	Description:
	The ONE home for slash commands. Every command lives in the COMMANDS
	registry below -- adding one is a new row, never a new listener and never
	a new `if` in some other service.

	Only members of the game's group at Constants.COMMAND_MIN_GROUP_RANK
	(250) or above may run them, in Studio too (2026-10-27) -- except
	PUBLIC_COMMANDS (empty since 2026-12-12; /wipedata was public from
	2026-10-28), which anyone may run. The one
	gate is `_canRun` below.

	--- ANATOMY ---

	A chat message is parsed as:
	    /<command> <arg1> <arg2> ...
	The command name and its arguments are lowercased; unknown commands are
	ignored silently so ordinary chat containing a slash never spams anyone.

	COMMANDS[name] = {
	    usage       -- shown by /help
	    description
	    handler(player, args) -> string?   -- returned string is echoed back
	                                          to the caller as feedback
	}

	--- /drop ---

	`/drop <thing> [count]` runs a DROP_TARGETS entry `count` times across
	EVERY player in the server. `count` defaults to 1 and is clamped to
	MAX_DROP_COUNT so a typo ("/drop vendingmachine 9999") can't wedge the
	server.

	Adding a future drop target is one row in DROP_TARGETS -- give it any
	number of aliases and a `drop()` that performs a SINGLE wave. The command
	handles repetition, staggering, clamping, aliasing and feedback for you.

	--- /level <level> ---

	Sets YOUR level (ExperienceService:SetLevel), with 0 EXP into it.

	--- /difficulty <normal|hard|nightmare> ---

	Takes the names players see (DifficultyData.DisplayName).

	Switches the RUN's difficulty in place (DungeonService run + the active
	floor's descriptor), re-stamps the relic level cap, rescales every
	living mob to the new tier's health (EnemyScalingService) and, in
	Studio, writes the DebugDifficulty workspace attribute so a restart
	keeps it. Mob damage, EXP, gear level range and rarity, chest payouts
	and the next floor's generation all read the live tier. The CURRENT
	floor's layout (its miniboss, floor count) is already built and stays.
	No argument reports the current tier.

	--- /bonusstat <StatKey percent | roll | clear> ---
	--- /enchant <name | roll | clear> ---

	Test edits to YOUR primary weapon's gear lines and enchantment (the
	Lobby has the same two). Each saves the inventory and then recomputes
	what reads it (PlayerStatsService) and re-instances the held weapon
	(WeaponLoadoutService), the Blacksmith's commit sequence, so the aura
	and the numbers change at once.

	--- /scroll <enchantment name | random> [1-3] ---

	Drops that enchantment scroll at YOUR feet, as a chest would
	(EnchantmentScrollService:DropScroll), so the drop, the pickup and the
	storage can be tested end to end. Any of the ten enchantments, weapon
	or armor; no tier rolls one at the scroll odds (60 / 30 / 10).

	--- /artcards [1-3] and /arttray [clear] ---

	For showing the UI to an ARTIST with no real relic on screen
	(2026-12-23). They use the seven "Placeholder Relic" rows at the end of
	RelicData: the default icon, filler text, one per tree across the tiers.
	/artcards deals three of them as a relic offer that stays up for
	ART_OFFER_SECONDS (a number picks another hand). /arttray swaps YOUR
	relics for all seven (every tray box open) and fills the free Run Bag
	slots with ordinary gear; "clear" takes the placeholders back out.

	--- /tutorial ---

	Restarts THIS run as the first-run tutorial (2026-12-23), whatever the
	caller's profile says: the floor fades out and is torn down, and a fresh
	one-floor Easy run of this dungeon is built as the tutorial's
	(TutorialService:ForceRun, RunFlowService:RestartRun), everyone landing
	on its start. Works in Studio, with no Lobby.

	--- /wipedata ---

	Resets the CALLER's own profile to the DataTemplate defaults
	(DataService:WipeProfileData) and then kicks them after a short delay,
	so every service rebuilds from the fresh profile on rejoin instead of
	needing its own wipe path. Only ever touches the player who typed it.
]]

--[ Roblox Services ]--

local GroupService = game:GetService("GroupService")
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local RelicMachineService = require(ServerScriptService.Services.RelicMachineService)
local EncounterChestService = require(ServerScriptService.Services.EncounterChestService)
local TextIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.TextIndicatorService)
local LifeService = require(ServerScriptService.Services.LifeService)
local RunEscrowService = require(ServerScriptService.Services.RunEscrowService)
local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local CurrencyService =
	require(ServerScriptService.Submodules.Core.Source.Services.DataService.SubServices.CurrencyService)
local ExperienceService =
	require(ServerScriptService.Submodules.Core.Source.Services.DataService.SubServices.ExperienceService)
local CurrencyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CurrencyTypes)
local InventoryType = require(ReplicatedStorage.Submodules.Core.Shared.Enums.InventoryType)
local CoffinEventService = require(ServerScriptService.Services.CoffinEventService)
local EnemyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.EnemyTypes)
local MobData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobData)
local Constants = require(ReplicatedStorage.Submodules.Core.Shared.Data.Constants)
local RoomTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RoomTypes)
local MobNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.MobNames)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local ElementTrees = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ElementTrees)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local TutorialData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TutorialData)
local Difficulty = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Difficulty)
local BonusStatData = require(ReplicatedStorage.Submodules.Core.Shared.Data.BonusStatData)
local rollBonusStats = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.rollBonusStats)
local EnchantmentData = require(ReplicatedStorage.Submodules.Core.Shared.Data.EnchantmentData)
local EnchantmentNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.EnchantmentNames)
local ItemRarity = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ItemRarity)
local addAllGear = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.addAllGear)
local addAllSpells = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Arcane.addAllSpells)
local WeaponNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.WeaponNames)
local MeleeWeaponData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MeleeWeaponData)
local RangedWeaponData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RangedWeaponData)
local rollWeaponEnchantment =
	require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.rollWeaponEnchantment)
local rollArmorEnchantment = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.rollArmorEnchantment)
local enchantmentTier = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.enchantmentTier)
local enchantmentDisplayName =
	require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.enchantmentDisplayName)
local ArmorEnchantmentData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArmorEnchantmentData)
local EnchantmentScrollData = require(ReplicatedStorage.Submodules.Core.Shared.Data.EnchantmentScrollData)
local EnchantmentScrollService = require(ServerScriptService.Services.EnchantmentScrollService)
local PlayerStatsService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerStatsService)
local WeaponLoadoutService = require(ServerScriptService.Submodules.Core.Source.Services.WeaponLoadoutService)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local arcaneIndex = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Arcane.arcaneIndex)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local FriendBonusData = require(ReplicatedStorage.Submodules.Core.Shared.Data.FriendBonusData)
local ArmorPieceData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArmorPieceData)
local GearTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.GearTypes)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local rollGearEntry = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.rollGearEntry)

-- /spell: the prototype spells it hands out, by alias, with the slot each
-- goes to when none is given.
local SPELL_GRANTS: { [string]: { name: string, slot: number } } = {
	clones = { name = ArcaneNames["Shadow Clone Barrage"], slot = 3 },
	clone = { name = ArcaneNames["Shadow Clone Barrage"], slot = 3 },
	chidori = { name = ArcaneNames.Chidori, slot = 3 },
	rotation = { name = ArcaneNames["Eight Trigrams Rotation"], slot = 4 },
	rotate = { name = ArcaneNames["Eight Trigrams Rotation"], slot = 4 },
	trigrams = { name = ArcaneNames["Eight Trigrams Rotation"], slot = 4 },
	water = { name = ArcaneNames["Water Dragon"], slot = 4 },
	dragon = { name = ArcaneNames["Water Dragon"], slot = 4 },
	rasen = { name = ArcaneNames.Rasenshuriken, slot = 4 },
	rasenshuriken = { name = ArcaneNames.Rasenshuriken, slot = 4 },
	susanoo = { name = ArcaneNames["Susanoo Armor"], slot = 3 },
	domain = { name = ArcaneNames["Domain Expansion"], slot = 3 },
	domainexpansion = { name = ArcaneNames["Domain Expansion"], slot = 3 },
	heal = { name = ArcaneNames["Mystical Palm"], slot = 4 },
	healing = { name = ArcaneNames["Mystical Palm"], slot = 4 },
	palm = { name = ArcaneNames["Mystical Palm"], slot = 4 },
}

-- RunFlowService's Studio-only difficulty pick; /difficulty writes it so a
-- Studio restart replays the chosen tier.
local DEBUG_DIFFICULTY_ATTRIBUTE = "DebugDifficulty"
-- /noattacks: mobs only chase (MobBase._runAttack, same name there).
local DEBUG_NO_ATTACKS_ATTRIBUTE = "DebugMobsNoAttacks"

-- A Difficulty id from the name PLAYERS see (Normal / Hard / Nightmare,
-- DifficultyData.DisplayName), case-insensitive. The ids (Easy / Normal /
-- Hard) are not accepted since 2026-12-20, the user's call: "normal"
-- meant the id Normal, which players see as Hard.
local function matchDifficulty(arg: string?): string?
	if not arg then
		return nil
	end
	for _, difficulty in DifficultyData.Order do
		if string.lower(DifficultyData.DisplayName(difficulty)) == string.lower(arg) then
			return difficulty
		end
	end
	return nil
end

local function difficultyNames(): string
	local names = {}
	for _, difficulty in DifficultyData.Order do
		table.insert(names, string.lower(DifficultyData.DisplayName(difficulty)))
	end
	return table.concat(names, "|")
end

-- RelicService requires half the place at load; reached on first use.
local function getRelicService(): any
	return (require :: any)(ServerScriptService.Services.RelicService)
end

-- /allcards: the gallery each player is watching ([player] = its token;
-- a new /allcards or "/allcards stop" replaces it, ending the old one).
local galleries: { [Player]: {} } = {}
local GALLERY_TREE_ORDER = { "Blaze", "Frost", "Storm", "Venom", "Earth", "Balance" }
local GALLERY_RARITY_ORDER = { "Common", "Rare", "Epic", "Legendary", "Mythic", "Duo", "Cursed" }

local function getRelicOfferService(): any
	return (require :: any)(ServerScriptService.Services.RelicOfferService)
end

-- /artcards and /arttray: the dummy relics (RelicData, at the end), in
-- tray order, and the hands /artcards deals from them (indices).
local ART_RELICS: { string } = {
	RelicNames["Placeholder Relic 1"],
	RelicNames["Placeholder Relic 2"],
	RelicNames["Placeholder Relic 3"],
	RelicNames["Placeholder Relic 4"],
	RelicNames["Placeholder Relic 5"],
	RelicNames["Placeholder Relic 6"],
	RelicNames["Placeholder Relic 7"],
}
-- Rare / Epic / Legendary; Common / Rare / Epic; Epic / Legendary / Cursed.
local ART_HANDS: { { number } } = { { 2, 3, 4 }, { 1, 5, 6 }, { 3, 4, 7 } }
-- How long an /artcards hand stays up before the auto-pick.
local ART_OFFER_SECONDS = 600
-- The ordinary gear /arttray puts in the Run Bag, cycled through these
-- tiers (a weapon pinned to a rarity keeps its own).
local ART_BAG_RARITIES = { ItemRarity.Common, ItemRarity.Rare, ItemRarity.Epic, ItemRarity.Legendary }

-- Every weapon with a model and every armor piece, alternating, by name:
-- what /arttray fills the bag from.
local function artBagCatalogue(): { { name: string, gearType: string, armorSlot: string?, rarity: string? } }
	local weapons, armor = {}, {}
	local models = ReplicatedStorage.GameAssets:FindFirstChild("Weapons")
	for _, catalogue in { MeleeWeaponData :: { [string]: any }, RangedWeaponData :: { [string]: any } } do
		for name, data in catalogue do
			if models and models:FindFirstChild(name) then
				table.insert(weapons, {
					name = name,
					gearType = GearTypes.Weapon,
					rarity = if type(data) == "table" and type(data.rarity) == "string" then data.rarity else nil,
				})
			end
		end
	end
	for name, data in ArmorPieceData :: { [string]: any } do
		if type(data) == "table" and type(data.slot) == "string" then
			table.insert(armor, { name = name, gearType = GearTypes.Armor, armorSlot = data.slot })
		end
	end
	local function byName(a: { name: string }, b: { name: string }): boolean
		return a.name < b.name
	end
	table.sort(weapons, byName)
	table.sort(armor, byName)
	local list = {}
	for index = 1, math.max(#weapons, #armor) do
		if weapons[index] then
			table.insert(list, weapons[index])
		end
		if armor[index] then
			table.insert(list, armor[index])
		end
	end
	return list
end

-- A relic name squashed for matching typed input: lower case, letters and
-- digits only ("Dragon's Flame Sword" -> "dragonsflamesword").
local function relicKey(name: string): string
	return (string.gsub(string.lower(name), "[^%w]", ""))
end

-- The relic `query` names: an exact squashed match, else the ONE relic
-- whose squashed name starts with or contains it. Returns the name, or nil
-- and the candidates when it is ambiguous / unknown.
local function findRelic(query: string): (string?, { string })
	local wanted = relicKey(query)
	local starts, contains = {}, {}
	for name in RelicData do
		local key = relicKey(name)
		if key == wanted then
			return name, {}
		elseif string.sub(key, 1, #wanted) == wanted then
			table.insert(starts, name)
		elseif string.find(key, wanted, 1, true) then
			table.insert(contains, name)
		end
	end
	local pool = if #starts > 0 then starts else contains
	if #pool == 1 then
		return pool[1], {}
	end
	table.sort(pool)
	return nil, pool
end

-- The spells the profile now has equipped, for the /wipedata reply. It
-- reads the WIPED profile, so it shows what this server's template holds:
-- an unexpected spell here means this server runs an older build.
local function describeEquippedArcane(player: Player): string
	local inventory = DataService:GetProfileData(player).Inventory
	local arcane = if type(inventory) == "table" then inventory[InventoryType.Arcane] else nil
	local equipped = {}
	if type(arcane) == "table" then
		for _, entry in arcane do
			if type(entry) == "table" and type(entry.equipSlot) == "number" and entry.equipSlot >= 3 then
				table.insert(equipped, ("%d: %s"):format(entry.equipSlot, tostring(entry.name)))
			end
		end
	end
	table.sort(equipped)
	return if #equipped > 0 then table.concat(equipped, ", ") else "none"
end

-- The caller's PRIMARY weapon (equipSlot 1, else their first) and the
-- Inventory table it sits in, for /enchant and /bonusstat; nil and the
-- reply to give when there is none.
local function findPrimaryWeapon(player: Player): ({ [string]: any }?, { [string]: any }?, string?)
	local profile = DataService:GetProfileData(player)
	if next(profile) == nil then
		return nil, nil, "Your profile isn't loaded yet -- try again in a moment."
	end
	local inventory = profile.Inventory
	local weapons = if type(inventory) == "table" then inventory[InventoryType.Weapon] else nil
	if type(weapons) ~= "table" then
		return nil, nil, "You have no weapons."
	end
	local target = nil
	for _, item in weapons do
		if type(item) == "table" and item.equipSlot == 1 then
			target = item
		end
	end
	target = target or weapons[1]
	if type(target) ~= "table" then
		return nil, nil, "You have no weapons."
	end
	return target, inventory, nil
end

-- Saves an edited weapon and brings the live state in line with it: the
-- enchantment and gear-line sums, the stat attributes, then the held
-- model (its Enchantment attribute rides along to the hit paths).
local function commitWeaponEdit(player: Player, inventory: { [string]: any })
	DataService:SetProfileValue(player, "Inventory", inventory)
	PlayerStatsService:RecomputeGearStats(player)
	PlayerStatsService:RecomputeStatAttributes(player)
	WeaponLoadoutService:SetWeaponLoadout(player)
end

-- Lowercase with the spaces taken out, so "Weapon Mastery" and
-- "weaponmastery" match.
local function squash(text: string): string
	return string.lower((string.gsub(text, "%s", "")))
end

-- The weapon catalogue, or the armor one.
local function enchantmentRows(armor: boolean): { [string]: any }
	return if armor then ArmorEnchantmentData.Rows else EnchantmentData
end

-- An enchantment's stored key from its key or its shown name, ignoring
-- case and spaces ("frostbite" -> Frostburst, "corrosion" -> Blight,
-- "weapon mastery" -> WeaponMastery), in one catalogue only.
local function matchEnchantment(arg: string, armor: boolean): string?
	local wanted = squash(arg)
	for key, row in enchantmentRows(armor) do
		if squash(key) == wanted or squash(row.displayName) == wanted then
			return key
		end
	end
	return nil
end

local function enchantmentNames(armor: boolean): string
	local names = {}
	for _, row in enchantmentRows(armor) do
		table.insert(names, row.displayName)
	end
	table.sort(names)
	return table.concat(names, ", ")
end

-- /enchant and /armorenchant arguments: the name (it may hold spaces)
-- and an optional trailing tier 1-3. Returns the name, the tier or nil,
-- and the reply to give when the tier is bad.
local function parseEnchantArgs(args: { string }): (string, number?, string?)
	local words = table.clone(args)
	local tier = nil
	local last = words[#words]
	local number = if last then tonumber(last) else nil
	if number then
		if number ~= math.floor(number) or number < 1 or number > enchantmentTier.MaxTier then
			return "", nil, "The tier must be 1, 2 or 3."
		end
		tier = number
		table.remove(words)
	end
	return table.concat(words, " "), tier, nil
end

-- [player] = their group rank, looked up ONCE per session (GetRankInGroup
-- is a web call). Weak keys: a leaver takes their entry with it.
local groupRankCache: { [Player]: number } = setmetatable({}, { __mode = "k" }) :: any

--[ Constants ]--

local COMMAND_PREFIX = "/"
-- /level: the highest level it sets.
local MAX_SET_LEVEL = 200
-- /give gold: one command can hand out at most this much.
local MAX_GIVE_GOLD = 1_000_000

-- Upper bound on any /drop repetition. Purely a footgun guard: the command
-- is open to everyone, and spawning hundreds of models in one frame would
-- stall the server for the whole party.
local MAX_DROP_COUNT = 25

-- Pause between individual drops so a multi-drop wave spreads over a few
-- frames instead of spiking in one. Matches the cadence RelicMachineService
-- already uses when it drops a machine per player on segment clear.
local DROP_STAGGER_SECONDS = 0.25

local FEEDBACK_COLOR = Color3.fromRGB(120, 200, 255)

-- /wipedata: the wipe lands immediately; the kick waits this long so the
-- feedback indicator is readable before the player is dropped. Leaving
-- releases the profile, which is what persists the wiped data.
local WIPE_KICK_DELAY_SECONDS = 2
local WIPE_KICK_MESSAGE = "Your data has been wiped. Rejoin to start fresh."

--[ Service ]--

local ChatCommandsService = {
	Name = "ChatCommandsService",
	Dependencies = {
		RelicMachineService,
		EncounterChestService,
		TextIndicatorService,
		LifeService,
		DataService,
		ExperienceService,
		CoffinEventService,
		PlayerStatsService,
		WeaponLoadoutService,
		EnchantmentScrollService,
	} :: { any },
}

--[ Drop targets ]--

-- Each entry performs ONE wave of its thing across every player. Repetition,
-- staggering and clamping are the /drop handler's job, not the target's.
type DropTarget = {
	aliases: { string },
	label: string,
	drop: () -> (),
	name: string?,
}

local DROP_TARGETS: { [string]: DropTarget } = {
	VendingMachine = {
		aliases = { "vendingmachine", "vending", "machine", "relicmachine" },
		label = "vending machine",
		drop = function()
			for _, target in Players:GetPlayers() do
				if RelicMachineService then
					RelicMachineService:DropMachineOnPlayer(target)
				end
				task.wait(DROP_STAGGER_SECONDS)
			end
		end,
	},
	-- Encounter reward chests, minus the encounter. The mob-name string
	-- feeds the coin row (MobData); Dungeon1's pair is used as the
	-- debug stand-in since there is no corpse to read — gear still
	-- rolls off the ACTIVE dungeon's own dungeonDrops table either way.
	MinibossChest = {
		aliases = { "minibosschest", "minichest", "mchest" },
		label = "miniboss chest",
		drop = function()
			if EncounterChestService then
				EncounterChestService:DropChestsForEncounter(EnemyTypes.Miniboss, "Runic Executioner")
			end
		end,
	},
	-- The Coffin's reward chest, minus the challenge. Coins come from the
	-- active difficulty's coffinEvent row (none outside a dungeon).
	EventChest = {
		aliases = { "eventchest", "echest", "coffinchest" },
		label = "event chest",
		drop = function()
			if CoffinEventService then
				CoffinEventService:DropRewardChests()
			end
		end,
	},
	BossChest = {
		aliases = { "bosschest", "bchest" },
		label = "boss chest",
		drop = function()
			if EncounterChestService then
				EncounterChestService:DropChestsForEncounter(EnemyTypes.Boss, "Nine Tailed Beast")
			end
		end,
	},
}

-- alias -> target, built once at load so lookup is O(1) and aliases can't
-- silently collide (a duplicate is a hard error at startup, not a mystery
-- later).
local dropAliases: { [string]: any } = {}
for name, target in DROP_TARGETS do
	for _, alias in target.aliases do
		assert(dropAliases[alias] == nil, ("[ChatCommandsService] duplicate drop alias '%s'"):format(alias))
		dropAliases[alias] = target
	end
	target.name = name
end

local function dropTargetNames(): string
	local names = {}
	for _, target in DROP_TARGETS do
		table.insert(names, target.aliases[1])
	end
	table.sort(names)
	return table.concat(names, ", ")
end

--[ Commands ]--

type Command = {
	usage: string,
	description: string,
	handler: (player: Player, args: { string }) -> string?,
}

-- /blaze, /frost, /venom, /storm, /earth (2026-11-26): the tree's live
-- relics (every row of that tree not retired), replacing whatever the
-- player holds, with the slots opened to fit them.
local function grantTree(player: Player, tree: string): string
	local relicService = getRelicService()
	local names: { string } = {}
	for name, row in RelicData :: { [string]: any } do
		if row.tree == tree and row.retired ~= true then
			table.insert(names, name)
		end
	end
	table.sort(names)
	if #names == 0 then
		return ("No live %s relics."):format(tree)
	end
	for name, count in relicService:GetRelicsRegistry(player) do
		if count > 0 then
			relicService:RemoveRelicsRegistry(player, name, count)
		end
	end
	if relicService:GetRelicSlots(player) < #names then
		-- Past the 8-slot cap: a tree is nine relics, and the command
		-- always gives all of them (its Legendary sorted last and was
		-- refused at the cap, 2026-12-25).
		relicService:SetRelicSlots(player, #names, true)
	end
	local granted: { string } = {}
	for _, name in names do
		if relicService:AddRelicsRegistry(player, name, 1) then
			table.insert(granted, name)
		end
	end
	return ("%s: granted %d of %d (%s)."):format(tree, #granted, #names, table.concat(granted, ", "))
end

local function treeCommand(tree: string): Command
	return {
		usage = "/" .. string.lower(tree),
		description = ("Replaces your relics with the %s tree's live relics."):format(tree),
		handler = function(player: Player, _args: { string }): string?
			return grantTree(player, tree)
		end,
	}
end

-- /mob: the REGULAR mobs (MobData rows that are not a miniboss or a boss),
-- by the name typed for them: lowercased, spaces dropped.
local MAX_MOB_SPAWN_COUNT = 20
-- Spawned mobs stand in a ring this far from the caller.
local MOB_SPAWN_RING_STUDS = 8

local function regularMobNames(): { string }
	local names = {}
	for mobName, data in MobData :: { [string]: any } do
		if
			type(data) == "table"
			and data.enemyType ~= EnemyTypes.Miniboss
			and data.enemyType ~= EnemyTypes.Boss
			and data.genericAttacks ~= nil
		then
			table.insert(names, mobName)
		end
	end
	table.sort(names)
	return names
end

local function mobKey(name: string): string
	return (string.lower(name):gsub("%s+", ""))
end

-- The room of the active floor `position` is in (its model's bounding box,
-- flat), else the nearest one.
local function roomAt(dungeon: any, position: Vector3): any?
	local nearest, nearestDistance = nil, math.huge
	for _, room in dungeon.rooms do
		local model = room.model
		if model then
			local boxCFrame, boxSize = model:GetBoundingBox()
			local offset = boxCFrame:PointToObjectSpace(position)
			if math.abs(offset.X) <= boxSize.X / 2 and math.abs(offset.Z) <= boxSize.Z / 2 then
				return room
			end
			local distance = (boxCFrame.Position - position).Magnitude
			if distance < nearestDistance then
				nearest, nearestDistance = room, distance
			end
		end
	end
	return nearest
end

local COMMANDS: { [string]: Command }
COMMANDS = {
	mob = {
		usage = "/mob [name|all] [count]",
		description = "Spawns regular dungeon mobs around you (no minibosses or bosses): one kind by name, or one of each with all. No name lists them.",
		handler = function(player: Player, args: { string }): string?
			local names = regularMobNames()
			local query = args[1]
			if not query then
				local keys = {}
				for _, name in names do
					table.insert(keys, mobKey(name))
				end
				return "Mobs: " .. table.concat(keys, ", ") .. ", all"
			end
			-- An exact name first, then the start of one, then any part.
			local wanted: { string } = {}
			if query == "all" then
				wanted = names
			else
				local match: string? = nil
				for _, name in names do
					if mobKey(name) == query then
						match = name
						break
					end
				end
				for _, plain in { true, false } do
					if match then
						break
					end
					for _, name in names do
						local found = string.find(mobKey(name), query, 1, true)
						if found and (found == 1 or not plain) then
							match = name
							break
						end
					end
				end
				if not match then
					return ("No mob called %s. /mob lists them."):format(query)
				end
				wanted = { match }
			end
			local count = math.clamp(math.floor(tonumber(args[2]) or 1), 1, MAX_MOB_SPAWN_COUNT)

			local character = player.Character
			local root = character and character:FindFirstChild("HumanoidRootPart")
			local dungeonService = Blitz.OptionalService("DungeonService")
			local dungeon = dungeonService and dungeonService:GetActiveDungeon()
			if not root or not root:IsA("BasePart") or not dungeon then
				return "No active dungeon, or no character."
			end
			local room = roomAt(dungeon, root.Position)
			if not room then
				return "No room found around you."
			end
			-- Required at call time: MobSpawnService sits in the dungeon cluster,
			-- and this debug path is its only use here. Its own spawn (sim or
			-- cloned, registered to the room) is used, so the mobs behave as the
			-- room's do.
			local MobSpawnService = require(ServerScriptService.Services.MobSpawnService) :: any
			local total = #wanted * count
			local spawned, missing = 0, {}
			local slot = 0
			for _, mobName in wanted do
				local template = MobSpawnService:_mobTemplate(mobName)
				if not template then
					table.insert(missing, mobKey(mobName))
					slot += count
					continue
				end
				for _ = 1, count do
					slot += 1
					local angle = (slot / math.max(total, 1)) * math.pi * 2
					local attachment = Instance.new("Attachment")
					attachment.Name = "DebugMobSpawnPoint"
					attachment.WorldPosition = root.Position
						+ Vector3.new(math.cos(angle) * MOB_SPAWN_RING_STUDS, 0, math.sin(angle) * MOB_SPAWN_RING_STUDS)
					attachment.Parent = workspace.Terrain
					if MobSpawnService:_spawnMobAt(room, mobName, template, attachment) then
						spawned += 1
					end
					task.delay(2, function()
						attachment:Destroy()
					end)
				end
			end
			local report = ("Spawned %d mob(s)."):format(spawned)
			if #missing > 0 then
				report ..= " Not in this dungeon: " .. table.concat(missing, ", ") .. "."
			end
			return report
		end,
	},
	blaze = treeCommand(ElementTrees.Blaze),
	frost = treeCommand(ElementTrees.Frost),
	venom = treeCommand(ElementTrees.Venom),
	storm = treeCommand(ElementTrees.Storm),
	earth = treeCommand(ElementTrees.Earth),
	pet = {
		usage = "/pet on | off",
		description = "The ground pet prototype: a ball that follows you on the floor (this session only).",
		handler = function(player: Player, args: { string }): string?
			local action = string.lower(args[1] or "")
			if action ~= "on" and action ~= "off" then
				return "Usage: /pet on | off"
			end
			local groundPets = Blitz.OptionalService("GroundPetService")
			if not groundPets then
				return "GroundPetService is unavailable."
			end
			groundPets:SetEnabled(player, action == "on")
			return if action == "on" then "Ground pet on." else "Ground pet off."
		end,
	},
	fight = {
		usage = "/fight [miniboss|boss]",
		description = "Teleports everyone into this floor's miniboss (default) or boss fight and starts it.",
		handler = function(_player: Player, args: { string }): string?
			local which = args[1] or "miniboss"
			local kind = if which == "boss"
				then RoomTypes.Boss
				elseif which == "miniboss" or which == "mini" then RoomTypes.Miniboss
				else nil
			if not kind then
				return ("Usage: %s"):format(COMMANDS.fight.usage)
			end
			-- Required at call time: EncounterService sits deep in the
			-- dungeon cluster, and this debug path is its only use here.
			local EncounterService = require(ServerScriptService.Services.EncounterService) :: any
			return EncounterService:DebugStartEncounter(kind)
		end,
	},
	fightboss = {
		usage = "/fightboss executioner | redexecutioner | ninetails | puppeteer",
		description = "Starts a fight against that layer boss in this floor's boss arena (this floor's scaling and music): 1 executioner, 2 redexecutioner (Layer 2's red one, red attacks), 3 ninetails. puppeteer is the unfinished old Layer 2 boss. Pair with /difficulty to test its harder moves.",
		handler = function(_player: Player, args: { string }): string?
			local bosses: { [string]: string } = {
				executioner = MobNames["Runic Executioner"],
				zabuza = MobNames["Runic Executioner"],
				["1"] = MobNames["Runic Executioner"],
				-- Layer 2's boss since 2026-12-25: the red-leaved Executioner
				-- (the Puppeteer, unfinished, is by name only).
				redexecutioner = MobNames["Runic Executioner"],
				red = MobNames["Runic Executioner"],
				["2"] = MobNames["Runic Executioner"],
				puppeteer = MobNames["Runic Puppeteer"],
				puppet = MobNames["Runic Puppeteer"],
				ninetails = MobNames["Nine Tailed Beast"],
				beast = MobNames["Nine Tailed Beast"],
				["3"] = MobNames["Nine Tailed Beast"],
			}
			local which = string.lower(args[1] or "")
			local mobName = bosses[which]
			if not mobName then
				return ("Usage: %s"):format(COMMANDS.fightboss.usage)
			end
			-- The Executioner's look: Layer 2's red one or Layer 1's own,
			-- whatever floor this is (MobSpawnService:SetDebugLook).
			local MobSpawnService = require(ServerScriptService.Services.MobSpawnService) :: any
			local redLook = which == "redexecutioner" or which == "red" or which == "2"
			if mobName == MobNames["Runic Executioner"] then
				MobSpawnService:SetDebugLook(mobName, if redLook then 2 else 1)
			end
			-- Required at call time, like /fight.
			local EncounterService = require(ServerScriptService.Services.EncounterService) :: any
			return EncounterService:DebugStartEncounter(RoomTypes.Boss, mobName)
		end,
	},
	beatboss = {
		usage = "/beatboss",
		description = "Starts this floor's boss fight and kills the boss once it can be hit, through the real damage path (every player gets a hit, so all get the rewards). For testing the exit portal and the crossroads.",
		handler = function(player: Player, _args: { string }): string?
			-- Both required at call time, like /fight.
			local EncounterService = require(ServerScriptService.Services.EncounterService) :: any
			local DamageService = require(ServerScriptService.Services.DamageService) :: any
			local started = EncounterService:DebugStartEncounter(RoomTypes.Boss)
			task.spawn(function()
				-- The boss spawns partway through the intro and is
				-- invulnerable until it ends; wait for both (bounded).
				local deadline = os.clock() + 45
				local humanoid: Humanoid? = nil
				while os.clock() < deadline do
					local encounter = EncounterService._activeEncounter
					local mob = encounter and encounter.mob
					local found = mob and mob.Parent and mob:FindFirstChildOfClass("Humanoid")
					if found and found.Health > 0 and mob:GetAttribute(Attributes.Invulnerable) ~= true then
						humanoid = found
						break
					end
					task.wait(0.25)
				end
				if not humanoid then
					warn("[ChatCommands] /beatboss: the boss never became hittable")
					return
				end
				-- One hit from everyone (assist credit for the gear), then
				-- keep hitting until it is down (phases, shields).
				for _, each in Players:GetPlayers() do
					if humanoid.Health > 0 then
						DamageService:TakeDamage(each, humanoid, 1, false, false, true)
					end
				end
				local hits = 0
				while humanoid.Parent and humanoid.Health > 0 and hits < 60 do
					DamageService:TakeDamage(player, humanoid, humanoid.MaxHealth, false, false, true)
					hits += 1
					task.wait(0.25)
				end
			end)
			return started .. " The boss dies once it can be hit."
		end,
	},
	event = {
		usage = "/event [name]",
		description = "Builds a fresh copy of the event room [name] (wheel, memory, merchant, shrine, greater, coffin, forge, fountain, sword) in open air above the floor and teleports you into it; no name lists the events.",
		handler = function(player: Player, args: { string }): string?
			local dungeonService = Blitz.OptionalService("DungeonService")
			local dungeon = dungeonService and dungeonService:GetActiveDungeon()
			local generator = Blitz.OptionalService("DungeonGenerator")
			local eventService = Blitz.OptionalService("EventService")
			if not dungeon or not generator or not eventService then
				return "No active dungeon."
			end
			local names = generator:GetEventPrefabNames()
			local query = args[1]
			if not query then
				return "Events: " .. table.concat(names, ", ")
			end
			-- Short names for the prefabs whose names do not contain them.
			local aliases = {
				wheel = "wheeloffortune",
				merchant = "merchantshop",
				broker = "merchantshop",
				shrine = "cursedshrine",
				cursed = "cursedshrine",
				greater = "greatershrine",
				blessing = "greatershrine",
				coffin = "coffinevent",
				fountain = "healingfountain",
				sword = "swordstone",
			}
			local wanted = aliases[query] or query
			local prefabName
			for _, name in names do
				if string.find(string.lower(name), wanted, 1, true) then
					prefabName = name
					break
				end
			end
			if not prefabName then
				return ("No '%s' event. Events: %s"):format(query, table.concat(names, ", "))
			end
			local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
			if not root or not root:IsA("BasePart") then
				return "You have no character."
			end
			local room, reason = generator:SpawnDebugEventRoom(dungeon, prefabName)
			if not room then
				return reason or "The room could not be placed."
			end
			-- Wired and revealed like a generated event room, then as if
			-- walked in: the Merchant's stock unlocks on entry, and the
			-- exit door's hold normally starts on the first crossing.
			eventService:WireEventRoom(room)
			local fog = Blitz.OptionalService("FogOfWarService")
			if fog then
				fog:RevealRoom(room)
			end
			eventService:_unlockMerchantRoom(player, room)
			local gateService = Blitz.OptionalService("GateService")
			if gateService then
				task.spawn(function()
					gateService:_startEventGateHold(room)
				end)
			end
			root.AssemblyLinearVelocity = Vector3.zero
			root.CFrame = CFrame.new(room.model:GetPivot().Position + Vector3.new(0, 5, 0))
			-- The guide path and the companion's line, as if walked in.
			local eventGuide = Blitz.OptionalService("EventGuideService")
			if eventGuide then
				eventGuide:SetDebugRoom(player, room)
			end
			return ("Built a %s room and teleported you there."):format(prefabName)
		end,
	},
	drop = {
		usage = "/drop <thing> [count]",
		description = "Drops <thing> on every player, [count] times (default 1).",
		handler = function(_player: Player, args: { string }): string?
			local targetName = args[1]
			if not targetName then
				return ("Usage: %s -- available: %s"):format(COMMANDS.drop.usage, dropTargetNames())
			end

			local target = dropAliases[targetName]
			if not target then
				return ("Unknown drop '%s' -- available: %s"):format(targetName, dropTargetNames())
			end

			-- Absent / unparseable count means one wave. math.floor keeps
			-- "/drop machine 2.7" sane rather than erroring.
			local count = math.clamp(math.floor(tonumber(args[2]) or 1), 1, MAX_DROP_COUNT)

			-- Spawned: the waves yield (DROP_STAGGER_SECONDS per player), and
			-- a chat handler must never block the chat pipeline.
			task.spawn(function()
				for _ = 1, count do
					target.drop()
				end
			end)

			return ("Dropping %d %s%s on all players."):format(count, target.label, if count == 1 then "" else "s")
		end,
	},

	give = {
		usage = "/give <gems|gold|ore> <amount>",
		description = "gems: the run currency (escrow). gold / ore: straight into YOUR profile, for the Blacksmith.",
		handler = function(player: Player, args: { string }): string?
			local what = args[1] and string.lower(args[1])
			local amount = math.floor(tonumber(args[2]) or 0)
			if amount <= 0 then
				return ("Usage: %s -- amount must be a positive number"):format(COMMANDS.give.usage)
			end
			amount = math.min(amount, MAX_GIVE_GOLD)
			if what == "gems" then
				if not RunEscrowService then
					return "RunEscrowService is unavailable."
				end
				-- The run currency: what the shop and the Relic Slot stand
				-- spend; gone when the run ends.
				RunEscrowService:AddGems(player, amount)
				return ("Gave you %d Gems (now %d)."):format(amount, RunEscrowService:GetGems(player))
			elseif what == "gold" or what == "crystals" or what == "ore" then
				-- PROFILE currencies: Gold (the Blacksmith's) and Arcane
				-- Crystals (the Arcane Trainer's; "ore" is the old name).
				if not CurrencyService then
					return "CurrencyService is unavailable."
				end
				local currency = if what == "gold" then CurrencyTypes.Gold else CurrencyTypes.ArcaneCrystals
				CurrencyService:SetCurrencyValue(
					player,
					currency,
					CurrencyService:GetCurrencyValue(player, currency) + amount
				)
				return ("Gave you %d %s (profile now %d)."):format(
					amount,
					currency,
					CurrencyService:GetCurrencyValue(player, currency)
				)
			end
			return ("Usage: %s"):format(COMMANDS.give.usage)
		end,
	},

	slowmo = {
		usage = "/slowmo <scale 0.05-0.95> [hold seconds] | /slowmo off",
		description = "Slows the whole server (TimeScaleService): animations, mobs, projectiles, statuses, everything on the game clock.",
		handler = function(_player: Player, args: { string }): string?
			local timeScale = Blitz.OptionalService("TimeScaleService")
			if not timeScale then
				return "TimeScaleService is not loaded."
			end
			if args[1] == "off" then
				timeScale:Reset()
				return "Time scale released."
			end
			local scale = tonumber(args[1])
			if not scale or scale <= 0 or scale >= 1 then
				return ("Usage: %s"):format(COMMANDS.slowmo.usage)
			end
			local hold = tonumber(args[2]) or 1
			timeScale:Slow(scale, hold)
			return ("Time scale %.2f for %.1fs."):format(scale, hold)
		end,
	},
	relic = {
		usage = "/relic <name> | /relic clear",
		description = "Grants yourself a relic by (partial) name, opening a slot if you are full; 'clear' removes all of yours.",
		handler = function(player: Player, args: { string }): string?
			local relicService = getRelicService()
			local query = table.concat(args, " ")
			if query == "" then
				return ("Usage: %s"):format(COMMANDS.relic.usage)
			end
			if query == "clear" then
				local removed = 0
				for name, count in relicService:GetRelicsRegistry(player) do
					if count > 0 then
						relicService:RemoveRelicsRegistry(player, name, count)
						removed += 1
					end
				end
				return ("Removed %d relic(s)."):format(removed)
			end
			local name, candidates = findRelic(query)
			if not name then
				if #candidates == 0 then
					return ("No relic matches '%s'."):format(query)
				end
				return ("'%s' matches %d relics: %s"):format(
					query,
					#candidates,
					table.concat(candidates, ", ", 1, math.min(#candidates, 6))
				)
			end
			-- A debug grant opens a slot for itself at the cap (up to the
			-- tray's seven boxes).
			if relicService:IsAtRelicCap(player) then
				relicService:SetRelicSlots(player, relicService:GetRelicSlots(player) + 1)
			end
			if relicService:AddRelicsRegistry(player, name, 1) then
				return ("Granted %s."):format(name)
			end
			return ("Could not grant %s (already owned, or no slot left)."):format(name)
		end,
	},

	unlockrelics = {
		usage = "/unlockrelics all | /unlockrelics reset",
		description = "Relic unlocks (RelicUnlockService): 'all' unlocks every relic; 'reset' goes back to the 38 starting relics and clears every counter and the Codex's monsters.",
		handler = function(player: Player, args: { string }): string?
			local unlocks = Blitz.OptionalService("RelicUnlockService")
			if not unlocks then
				return "RelicUnlockService is not loaded."
			end
			local mode = args[1]
			if mode ~= "all" and mode ~= "reset" then
				return ("Usage: %s"):format(COMMANDS.unlockrelics.usage)
			end
			if not unlocks:DebugSet(player, mode == "all") then
				return "Your profile has not loaded yet."
			end
			return if mode == "all" then "Every relic unlocked." else "Relic unlocks reset to the starting pool."
		end,
	},

	card = {
		usage = "/card <name>[, name, name]",
		description = "Deals up to 3 relics (by partial name, comma-separated) as relic cards on your screen, as a vending machine would; taking one grants it.",
		handler = function(player: Player, args: { string }): string?
			local query = table.concat(args, " ")
			if query == "" then
				return ("Usage: %s"):format(COMMANDS.card.usage)
			end
			local names: { string } = {}
			for part in string.gmatch(query, "[^,]+") do
				local trimmed = string.match(part, "^%s*(.-)%s*$") or part
				if trimmed ~= "" then
					local name, candidates = findRelic(trimmed)
					if not name then
						if #candidates == 0 then
							return ("No relic matches '%s'."):format(trimmed)
						end
						return ("'%s' matches %d relics: %s"):format(
							trimmed,
							#candidates,
							table.concat(candidates, ", ", 1, math.min(#candidates, 6))
						)
					end
					if not table.find(names, name) then
						table.insert(names, name)
					end
				end
			end
			if #names > 3 then
				return "At most 3 cards at once."
			end
			local offers = getRelicOfferService()
			local queued = offers:HasOpenOffer(player)
			if not offers:Offer(player, names, "ChatCommand") then
				return "Could not deal the cards."
			end
			return ("%s: %s."):format(
				if queued then "Queued behind the open offer" else "Dealt",
				table.concat(names, ", ")
			)
		end,
	},

	allcards = {
		usage = "/allcards [seconds | stop]",
		description = "Shows every active relic as relic cards, 3 at a time, switching every few seconds (default 5) -- an icon pass. Sorted by tree, rarity and name. Taking a card grants it. '/allcards stop' ends it.",
		handler = function(player: Player, args: { string }): string?
			local offers = getRelicOfferService()
			if args[1] and string.lower(args[1]) == "stop" then
				galleries[player] = nil
				offers:Dismiss(player)
				return "Card gallery stopped."
			end
			local seconds = math.clamp(tonumber(args[1]) or 5, 1, 60)
			local names: { string } = {}
			for name, row in RelicData do
				if type(row) == "table" and row.retired ~= true and row.rarity ~= nil then
					table.insert(names, name)
				end
			end
			local function rank(list: { string }, value: string?): number
				return table.find(list, value or "") or #list + 1
			end
			table.sort(names, function(a: string, b: string): boolean
				local rowA, rowB = (RelicData :: any)[a], (RelicData :: any)[b]
				local treeA, treeB = rank(GALLERY_TREE_ORDER, rowA.tree), rank(GALLERY_TREE_ORDER, rowB.tree)
				if treeA ~= treeB then
					return treeA < treeB
				end
				local rarityA, rarityB =
					rank(GALLERY_RARITY_ORDER, rowA.rarity), rank(GALLERY_RARITY_ORDER, rowB.rarity)
				if rarityA ~= rarityB then
					return rarityA < rarityB
				end
				return a < b
			end)
			local token = {}
			galleries[player] = token
			local pages = math.ceil(#names / 3)
			task.spawn(function()
				for page = 1, pages do
					if galleries[player] ~= token or not player.Parent then
						return
					end
					offers:Dismiss(player)
					local batch = {}
					for index = (page - 1) * 3 + 1, math.min(page * 3, #names) do
						table.insert(batch, names[index])
					end
					offers:Offer(player, batch, "ChatCommand")
					task.wait(seconds)
				end
				if galleries[player] == token then
					galleries[player] = nil
					offers:Dismiss(player)
				end
			end)
			return ("Showing %d relics, 3 at a time every %ds (%d hands). '/allcards stop' ends it."):format(
				#names,
				seconds,
				pages
			)
		end,
	},

	artcards = {
		usage = "/artcards [1-3]",
		description = "For showing the UI to an artist: deals three PLACEHOLDER relic cards (default icon, filler text, no real relic), up for 10 minutes. A number picks another hand of tiers: 1 Rare / Epic / Legendary, 2 Common / Rare / Epic, 3 Epic / Legendary / Cursed. Taking a card puts that placeholder in your tray.",
		handler = function(player: Player, args: { string }): string?
			local hand = ART_HANDS[tonumber(args[1]) or 1]
			if not hand then
				return ("Usage: %s"):format(COMMANDS.artcards.usage)
			end
			local names: { string } = {}
			for _, index in hand do
				table.insert(names, ART_RELICS[index])
			end
			local offers = getRelicOfferService()
			-- A showcase replaces whatever hand is up.
			galleries[player] = nil
			offers:Dismiss(player)
			if not offers:Offer(player, names, "ChatCommand", ART_OFFER_SECONDS) then
				return "Could not deal the cards."
			end
			return "Dealt three placeholder cards."
		end,
	},

	arttray = {
		usage = "/arttray | /arttray clear",
		description = "For showing the UI to an artist: REPLACES your relics with the seven PLACEHOLDER relics (every tray box open) and fills the free Run Bag slots with ordinary gear. 'clear' removes the placeholders; drop the gear from the bag.",
		handler = function(player: Player, args: { string }): string?
			local relicService = getRelicService()
			if args[1] == "clear" then
				local removed = 0
				for _, name in ART_RELICS do
					local count = relicService:GetRelicsRegistry(player)[name] or 0
					if count > 0 then
						relicService:RemoveRelicsRegistry(player, name, count)
						removed += 1
					end
				end
				return ("Removed %d placeholder relic(s)."):format(removed)
			end
			if args[1] then
				return ("Usage: %s"):format(COMMANDS.arttray.usage)
			end

			-- No real relic stays in the tray beside them.
			-- (GetRelicsRegistry hands back a copy, safe to remove under.)
			for name, count in relicService:GetRelicsRegistry(player) do
				if count > 0 and not table.find(ART_RELICS, name) then
					relicService:RemoveRelicsRegistry(player, name, count)
				end
			end
			relicService:SetRelicSlots(player, #ART_RELICS)
			local relics = 0
			for _, name in ART_RELICS do
				if
					(relicService:GetRelicsRegistry(player)[name] or 0) > 0
					or relicService:AddRelicsRegistry(player, name, 1)
				then
					relics += 1
				end
			end

			-- Ordinary gear in what is free of the Run Bag (its size is the
			-- floor's: DifficultyData.BagSlotsFor).
			local dungeonService = Blitz.OptionalService("DungeonService")
			local run = dungeonService and dungeonService:GetRun()
			local floor = if run and dungeonService then dungeonService:GetFloor() else 1
			local free = DifficultyData.BagSlotsFor(run and run.difficulty, floor)
				- RunEscrowService:GetItemCount(player)
			local items = 0
			for index, piece in artBagCatalogue() do
				if items >= free then
					break
				end
				local rarity = piece.rarity or ART_BAG_RARITIES[(index - 1) % #ART_BAG_RARITIES + 1]
				local added = RunEscrowService:AddItem(player, {
					gearType = piece.gearType,
					armorSlot = piece.armorSlot,
					item = rollGearEntry(piece.name, piece.gearType, 1, rarity),
				})
				if not added then
					break
				end
				items += 1
			end
			return ("Tray: %d placeholder relics. Bag: %d item(s) added."):format(relics, items)
		end,
	},

	bow = {
		usage = "/bow",
		description = "Adds a Travelers Bow to your inventory. Equip it from the inventory like any weapon.",
		handler = function(player: Player, _args: { string }): string?
			local profile = DataService:GetProfileData(player)
			local weapons = profile and profile.Inventory and profile.Inventory[InventoryType.Weapon]
			if not weapons then
				return "No profile inventory."
			end
			table.insert(weapons, {
				uuid = HttpService:GenerateGUID(false),
				name = WeaponNames["Travelers Bow"],
				enchantment = EnchantmentNames.None,
				rarity = ItemRarity.Common,
				level = 1,
				upgrades = 0,
				equipSlot = 0,
				scalarMultiplier = 1,
				bonusStats = {},
				shiny = false,
			})
			DataService:SetProfileValue(player, "Inventory", profile.Inventory)
			return "Added a Travelers Bow to your inventory."
		end,
	},

	allspells = {
		usage = "/allspells [player | all]",
		description = "Puts every castable spell a player does not own yet in their spell collection at Rank 1, unequipped: yours, a named player's (the start of their name is enough) or everyone's (all). Owned spells and their Ranks are untouched.",
		handler = function(player: Player, args: { string }): string?
			local targets: { Player } = {}
			for _, arg in args do
				local word = string.lower(arg)
				if word == "all" then
					targets = Players:GetPlayers()
				else
					-- A player, by the start of their name or display name.
					local found: Player? = nil
					for _, other in Players:GetPlayers() do
						if
							string.sub(string.lower(other.Name), 1, #word) == word
							or string.sub(string.lower(other.DisplayName), 1, #word) == word
						then
							found = other
							break
						end
					end
					if not found then
						return ("No player matches %q."):format(arg)
					end
					table.insert(targets, found)
				end
			end
			if #targets == 0 then
				targets = { player }
			end

			local replies: { string } = {}
			for _, target in targets do
				local profile = DataService:GetProfileData(target)
				if next(profile) == nil or type(profile.Inventory) ~= "table" then
					table.insert(replies, ("%s: profile not loaded"):format(target.Name))
					continue
				end
				local added = addAllSpells(profile)
				if #added > 0 then
					DataService:SetProfileValue(target, "Arcane", profile.Arcane)
					DataService:SetProfileValue(target, "Inventory", profile.Inventory)
				end
				table.insert(
					replies,
					if #added > 0
						then ("%s: +%d (%s)"):format(target.Name, #added, table.concat(added, ", "))
						else ("%s: already owns them all"):format(target.Name)
				)
			end
			return "Gave all spells. " .. table.concat(replies, "; ")
		end,
	},

	allgear = {
		usage = "/allgear [player | all] [rarity] [level]",
		description = "Puts ONE of every weapon and armor piece in a bag: yours, a named player's (the start of their name is enough) or everyone's (all). Epic at Level 1 unless a rarity and a level are named; a Legendary unique stays Legendary. Any word order: /allgear bob rare 10.",
		handler = function(player: Player, args: { string }): string?
			local rarity: string = ItemRarity.Epic
			local level = 1
			local targets: { Player } = {}
			for _, arg in args do
				local word = string.lower(arg)
				local asLevel = tonumber(word)
				local asRarity: string? = nil
				for _, candidate in
					{ ItemRarity.Common, ItemRarity.Rare, ItemRarity.Epic, ItemRarity.Legendary, ItemRarity.Mythic }
				do
					if string.lower(candidate) == word then
						asRarity = candidate
					end
				end
				if asLevel then
					if asLevel ~= math.floor(asLevel) or asLevel < 1 or asLevel > MAX_SET_LEVEL then
						return ("Level must be a whole number from 1 to %d."):format(MAX_SET_LEVEL)
					end
					level = asLevel
				elseif asRarity then
					rarity = asRarity
				elseif word == "all" then
					targets = Players:GetPlayers()
				else
					-- A player, by the start of their name or display name.
					local found: Player? = nil
					for _, other in Players:GetPlayers() do
						if
							string.sub(string.lower(other.Name), 1, #word) == word
							or string.sub(string.lower(other.DisplayName), 1, #word) == word
						then
							found = other
							break
						end
					end
					if not found then
						return ("No player, rarity or level matches %q."):format(arg)
					end
					table.insert(targets, found)
				end
			end
			if #targets == 0 then
				targets = { player }
			end

			local replies: { string } = {}
			for _, target in targets do
				local profile = DataService:GetProfileData(target)
				local inventory = if next(profile) ~= nil then profile.Inventory else nil
				if type(inventory) ~= "table" then
					table.insert(replies, ("%s: profile not loaded"):format(target.Name))
					continue
				end
				local added, skipped = addAllGear(inventory, level, rarity)
				DataService:SetProfileValue(target, "Inventory", inventory)
				table.insert(
					replies,
					("%s: %d pieces%s"):format(
						target.Name,
						added,
						if #skipped > 0 then " (no model: " .. table.concat(skipped, ", ") .. ")" else ""
					)
				)
			end
			return ("Gave all gear (%s, Lv %d). %s"):format(rarity, level, table.concat(replies, "; "))
		end,
	},

	weapon = {
		usage = "/weapon <name | list>",
		description = "Adds any weapon to your inventory by name (spaces and case ignored, a part of the name is enough): '/weapon runestorm'. A unique arrives Legendary, the rest Common. '/weapon list' names them all.",
		handler = function(player: Player, args: { string }): string?
			local names: { string } = {}
			for name in MeleeWeaponData do
				table.insert(names, name)
			end
			for name in RangedWeaponData do
				table.insert(names, name)
			end
			table.sort(names)
			local wanted = string.gsub(string.lower(table.concat(args, "")), "[^%w]", "")
			if wanted == "" or wanted == "list" then
				return "Weapons: " .. table.concat(names, ", ")
			end
			local found: string? = nil
			for _, name in names do
				local plain = string.gsub(string.lower(name), "[^%w]", "")
				if plain == wanted then
					found = name
					break
				end
				if not found and string.find(plain, wanted, 1, true) then
					found = name
				end
			end
			if not found then
				return "No weapon matches that. '/weapon list' names them all."
			end
			local profile = DataService:GetProfileData(player)
			local weapons = profile and profile.Inventory and profile.Inventory[InventoryType.Weapon]
			if not weapons then
				return "No profile inventory."
			end
			local data = MeleeWeaponData[found] or RangedWeaponData[found]
			table.insert(weapons, {
				uuid = HttpService:GenerateGUID(false),
				name = found,
				enchantment = EnchantmentNames.None,
				rarity = (data and data.rarity) or ItemRarity.Common,
				level = 1,
				upgrades = 0,
				equipSlot = 0,
				scalarMultiplier = 1,
				bonusStats = {},
				shiny = false,
			})
			DataService:SetProfileValue(player, "Inventory", profile.Inventory)
			return ("Added %s to your inventory."):format(found)
		end,
	},

	spell = {
		usage = "/spell <chidori|rasen|clones|rotation|water|susanoo|palm|domain> [slot 3-4]",
		description = "Gives you a prototype spell and equips it (in its default slot unless you name one).",
		handler = function(player: Player, args: { string }): string?
			local grant = SPELL_GRANTS[string.lower(args[1] or "")]
			if not grant then
				return ("Usage: %s"):format(COMMANDS.spell.usage)
			end
			local slot = math.floor(tonumber(args[2]) or grant.slot)
			if not arcaneIndex.isArcaneSlot(slot) then
				return "Slot must be 3 or 4."
			end
			local profile = DataService:GetProfileData(player)
			if not profile or not profile.Inventory then
				return "Your profile isn't loaded yet -- try again in a moment."
			end
			local entry = arcaneIndex.findOwned(profile, grant.name)
			if not entry then
				profile.Inventory[InventoryType.Arcane] = arcaneIndex.getOwnedArray(profile)
				local created = {
					uuid = HttpService:GenerateGUID(false),
					name = grant.name,
					enchantment = EnchantmentNames.None,
					rarity = (ArcaneData[grant.name] and ArcaneData[grant.name].rarity) or ItemRarity.Rare,
					upgrades = 0,
					level = 1,
					equipSlot = 0,
					scalarMultiplier = 1,
					bonusStats = {},
					shiny = false,
				}
				table.insert(profile.Inventory[InventoryType.Arcane], created)
				entry = created
				profile.Arcane = if type(profile.Arcane) == "table" then profile.Arcane else {}
				profile.Arcane[grant.name] = profile.Arcane[grant.name] or { Rank = 1, Xp = 0 }
				DataService:SetProfileValue(player, "Arcane", profile.Arcane)
			end
			local inventoryService = Blitz.OptionalService("ArcaneInventoryService")
			if not inventoryService then
				DataService:SetProfileValue(player, "Inventory", profile.Inventory)
				return ("Added %s, but ArcaneInventoryService is unavailable to equip it."):format(grant.name)
			end
			if not inventoryService:EquipArcane(player, (entry :: any).uuid, slot) then
				return ("Added %s, but equipping it failed (see the output)."):format(grant.name)
			end
			return ("Equipped %s in slot %d."):format(grant.name, slot)
		end,
	},

	summary = {
		usage = "/summary [win|lose] [party size 1-4]",
		description = "Shows you the end-of-run summary (CLEARED, or DEFEATED with 'lose') without ending the run; a party size of 2-4 adds mock teammates to preview the co-op strip.",
		handler = function(player: Player, args: { string }): string?
			local summaries = Blitz.OptionalService("RunSummaryService")
			if not summaries then
				return "RunSummaryService is unavailable."
			end
			local cleared = string.lower(args[1] or "win") ~= "lose"
			-- A preview: no banking, no teleport, and the real one can still
			-- open later (the record is reset after).
			local partySize = math.clamp(math.floor(tonumber(args[2]) or 1), 1, 4)
			summaries:Preview(player, cleared, partySize)
			return ("Showing the %s summary (party of %d)."):format(
				if cleared then "CLEARED" else "DEFEATED",
				partySize
			)
		end,
	},

	friendbonus = {
		usage = "/friendbonus [friends 0-3 | off]",
		description = "Forces your friend count so the friend bonus HUD chip shows (a flat +15% with any friend); 'off' goes back to your real friends. The bonus is real while forced.",
		handler = function(player: Player, args: { string }): string?
			local friendBonus = Blitz.OptionalService("FriendBonusService")
			if not friendBonus then
				return "FriendBonusService is unavailable."
			end
			local arg = string.lower(args[1] or "3")
			if arg == "off" then
				friendBonus:SetPreview(player, nil)
				return "Friend bonus back to your real friends."
			end
			local friends = math.clamp(math.floor(tonumber(arg) or 3), 0, 3)
			friendBonus:SetPreview(player, friends)
			return ("Friend bonus forced to %d friend(s): %s."):format(
				friends,
				FriendBonusData.Format(FriendBonusData.BonusFor(friends))
			)
		end,
	},

	revive = {
		usage = "/revive",
		description = "Revives every player currently in the death state.",
		handler = function(_player: Player, _args: { string }): string?
			if not LifeService then
				return "LifeService is unavailable."
			end

			-- Collected up front purely so the feedback line can say something
			-- truthful. LifeService:Revive already no-ops on anyone who is not
			-- in the death state, so filtering is not what keeps this safe.
			local down = {}
			for _, player in Players:GetPlayers() do
				if LifeService:IsDeathState(player) then
					table.insert(down, player)
				end
			end

			if #down == 0 then
				return "Nobody is down."
			end

			-- One thread EACH, not one thread for the loop: Revive yields for
			-- the whole fade -> teleport -> cutscene sequence, so a shared
			-- thread would make the last player wait out everyone else's
			-- cutscene before their own started. Spawning also keeps the chat
			-- pipeline unblocked, same as /drop.
			--
			-- Reviving the LAST downed player is what un-wipes the party:
			-- Revive clears the pending lobby teleport and the Game Over
			-- screen, so this works on a full party wipe, not just a partial.
			for _, player in down do
				task.spawn(function()
					LifeService:Revive(player)
				end)
			end

			return ("Reviving %d player%s."):format(#down, if #down == 1 then "" else "s")
		end,
	},

	level = {
		usage = "/level <level>",
		description = "Sets YOUR level (1 to 200), with 0 EXP into it.",
		handler = function(player: Player, args: { string }): string?
			local wanted = tonumber(args[1])
			if not wanted then
				return "Usage: /level <level>"
			end
			local level = ExperienceService:SetLevel(player, math.clamp(math.floor(wanted), 1, MAX_SET_LEVEL))
			if not level then
				return "Your profile isn't loaded yet -- try again in a moment."
			end
			return ("Level set to %d."):format(level)
		end,
	},

	difficulty = {
		usage = "/difficulty [normal|hard|nightmare]",
		description = "Switches the run's difficulty in place (mobs rescale; the current floor's layout stays).",
		handler = function(_player: Player, args: { string }): string?
			local dungeonService = Blitz.OptionalService("DungeonService")
			if not dungeonService then
				return "DungeonService is unavailable."
			end
			local run = dungeonService:GetRun()
			if not run then
				return "No run is active."
			end
			if not args[1] then
				return ("Difficulty is %s."):format(DifficultyData.DisplayName(run.difficulty))
			end
			local wanted = matchDifficulty(args[1])
			if not wanted then
				return ("Usage: /difficulty <%s>"):format(difficultyNames())
			end
			if wanted == run.difficulty then
				return ("Difficulty is already %s."):format(DifficultyData.DisplayName(wanted))
			end

			local previous = run.difficulty
			run.difficulty = wanted
			local active = dungeonService:GetActiveDungeon()
			if active then
				active.difficulty = wanted
			end
			-- SetRun re-stamps the relic level cap off the new tier.
			dungeonService:SetRun(run)
			if RunService:IsStudio() then
				workspace:SetAttribute(DEBUG_DIFFICULTY_ATTRIBUTE, wanted)
			end
			local scaling = Blitz.OptionalService("EnemyScalingService")
			if scaling then
				scaling:RescaleAll()
			end
			local tier = DifficultyData.Resolve(wanted)
			-- The totals on this floor: the tier's bump x the level curve.
			local floorHealth = dungeonService:GetFloorMultiplier("health")
			local floorDamage = dungeonService:GetFloorMultiplier("damage")
			return ("Difficulty %s -> %s on floor %d (boss health x%.2f, grunt / elite / tank x%.2f / %.2f / %.2f, damage x%.2f, gear L%d-%d). Living mobs rescaled; the floor's layout stays."):format(
				DifficultyData.DisplayName(previous),
				DifficultyData.DisplayName(wanted),
				dungeonService:GetFloor(),
				tier.enemyHealth * floorHealth,
				tier.healthByArchetype.grunt * floorHealth,
				tier.healthByArchetype.elite * floorHealth,
				tier.healthByArchetype.tank * floorHealth,
				tier.enemyDamage * floorDamage,
				tier.levelRange.min,
				tier.levelRange.max
			)
		end,
	},

	noattacks = {
		usage = "/noattacks",
		description = "Toggles every mob's attacks off (they only chase you), to watch a run animation.",
		handler = function(_player: Player, _args: { string }): string?
			-- MobBase._runAttack reads it (2026-12-22, the Runebark
			-- Executioner's run).
			local off = workspace:GetAttribute(DEBUG_NO_ATTACKS_ATTRIBUTE) ~= true
			workspace:SetAttribute(DEBUG_NO_ATTACKS_ATTRIBUTE, off)
			return if off then "Mob attacks OFF: they only chase." else "Mob attacks back ON."
		end,
	},

	wipedata = {
		usage = "/wipedata",
		description = "Wipes YOUR player data back to defaults and kicks you so it reloads.",
		handler = function(player: Player, _args: { string }): string?
			if not DataService then
				return "DataService is unavailable."
			end
			if not DataService:WipeProfileData(player) then
				return "Your profile isn't loaded yet -- try again in a moment."
			end

			-- Delayed so the reply below is visible; the kick's PlayerRemoved
			-- releases the profile and saves the wiped state.
			task.delay(WIPE_KICK_DELAY_SECONDS, function()
				if player:IsDescendantOf(Players) then
					player:Kick(WIPE_KICK_MESSAGE)
				end
			end)

			local equipped = describeEquippedArcane(player)
			return ("Data wiped (arcane %s). Kicking you so it reloads..."):format(equipped)
		end,
	},

	-- The Lobby's /bonusstat, here too (2026-11-01) so a line can be tried
	-- against live mobs. Lines are the rolled map { [statKey] = fraction }
	-- (rollBonusStats); the key is matched ignoring case against
	-- BonusStatData's rows since the parser lowercases tokens.
	bonusstat = {
		usage = "/bonusstat <StatKey percent | roll | clear>",
		description = "Studio-only: sets a real gear line on YOUR primary weapon (e.g. /bonusstat CritChance 8), rerolls its lines for its rarity (roll), or clears them. Keys: the BonusStatData rows.",
		handler = function(player: Player, args: { string }): string?
			local target, inventory, reason = findPrimaryWeapon(player)
			if not target or not inventory then
				return reason
			end
			local first = string.lower(args[1] or "")
			if first == "" then
				return "Usage: /bonusstat <StatKey percent | roll | clear>"
			end
			if first == "clear" then
				target.bonusStats = {}
				commitWeaponEdit(player, inventory)
				return ("%s: gear lines cleared."):format(tostring(target.name))
			end
			if first == "roll" then
				target.bonusStats = rollBonusStats("Weapon", target.rarity)
				commitWeaponEdit(player, inventory)
				local texts = {}
				for _, line in BonusStatData.Describe(target.bonusStats) do
					table.insert(texts, line.text)
				end
				return ("%s: rolled %s."):format(
					tostring(target.name),
					if #texts > 0 then table.concat(texts, ", ") else "no lines"
				)
			end
			local key = nil
			for _, row in BonusStatData.Order do
				if string.lower(row.key) == first then
					key = row.key
				end
			end
			if not key then
				return "Unknown line. Keys: " .. table.concat(BonusStatData.Pool, ", ")
			end
			local percent = tonumber(args[2])
			if not percent then
				return ("Usage: /bonusstat %s <percent>"):format(key)
			end
			local stats = if type(target.bonusStats) == "table" then target.bonusStats else {}
			stats[key] = math.round(percent) / 100
			target.bonusStats = stats
			commitWeaponEdit(player, inventory)
			return ("%s: %s."):format(tostring(target.name), BonusStatData.Format(key, stats[key]))
		end,
	},

	enchant = {
		usage = "/enchant <name | random | clear> [1-3]",
		description = "Puts a weapon enchantment on YOUR primary weapon by name (Enflamed, Frostbite, Stormcharged, Corrosion, Stonebound) at tier 1-3 (default 1), rolls one from the drop pool (random; the tier rolled 60/30/10 unless given), or removes it (clear).",
		handler = function(player: Player, args: { string }): string?
			local target, inventory, reason = findPrimaryWeapon(player)
			if not target or not inventory then
				return reason
			end
			local query, tier, tierError = parseEnchantArgs(args)
			if tierError then
				return tierError
			end
			local lowered = string.lower(query)
			if lowered == "" then
				return "Usage: /enchant <name | random | clear> [1-3]"
			end
			local enchantment: string
			if lowered == "clear" then
				enchantment = EnchantmentNames.None
			elseif lowered == "random" or lowered == "roll" then
				enchantment = rollWeaponEnchantment.pick(nil)
				tier = tier or enchantmentTier.Roll()
			else
				local matched = matchEnchantment(query, false)
				if not matched then
					return "Unknown weapon enchantment. Names: " .. enchantmentNames(false)
				end
				enchantment = matched
			end
			-- The same fields the drop roll writes; the commit re-instances
			-- the held weapon so its Enchantment attribute follows.
			enchantmentTier.Stamp(target, enchantment, tier or 1)
			commitWeaponEdit(player, inventory)
			if enchantment == EnchantmentNames.None then
				return ("%s: enchantment cleared."):format(tostring(target.name))
			end
			return ("%s: now %s."):format(
				tostring(target.name),
				enchantmentDisplayName(enchantment, enchantmentTier.Tier(target))
			)
		end,
	},

	armorenchant = {
		usage = "/armorenchant <name | random | clear> [1-3]",
		description = "Puts an armor enchantment on EVERY armor piece you wear by name (Explorer, Protection, Weapon Mastery, Arcane Mastery, Fortune) at tier 1-3 (default 1), rolls one per piece (random; each tier rolled 60/30/10 unless given), or removes them (clear).",
		handler = function(player: Player, args: { string }): string?
			local profile = DataService:GetProfileData(player)
			if next(profile) == nil then
				return "Your profile isn't loaded yet -- try again in a moment."
			end
			local query, tier, tierError = parseEnchantArgs(args)
			if tierError then
				return tierError
			end
			local lowered = string.lower(query)
			if lowered == "" then
				return "Usage: /armorenchant <name | random | clear> [1-3]"
			end
			local chosen: string? = nil
			if lowered == "clear" then
				chosen = EnchantmentNames.None
			elseif lowered ~= "random" and lowered ~= "roll" then
				chosen = matchEnchantment(query, true)
				if not chosen then
					return "Unknown armor enchantment. Names: " .. enchantmentNames(true)
				end
			end
			local inventory = profile.Inventory
			local gear = if type(inventory) == "table" then inventory[InventoryType.Gear] else nil
			local results = {}
			if type(gear) == "table" then
				for _, slot in { InventoryType.Helmet, InventoryType.Chestplate, InventoryType.Greaves } do
					for _, piece in gear[slot] or {} do
						if type(piece) == "table" and piece.equipped then
							local enchantment = chosen or rollArmorEnchantment.pick(nil)
							local pieceTier = tier or (if chosen then 1 else enchantmentTier.Roll())
							enchantmentTier.Stamp(piece, enchantment, pieceTier)
							table.insert(
								results,
								("%s: %s"):format(
									slot,
									if enchantmentTier.IsEnchanted(enchantment)
										then enchantmentDisplayName(enchantment, enchantmentTier.Tier(piece))
										else "none"
								)
							)
						end
					end
				end
			end
			if #results == 0 then
				return "You wear no armor."
			end
			-- ArmorEnchantmentService reads the worn pieces live, so saving
			-- is the whole refresh; the stat recompute keeps the rest fresh.
			DataService:SetProfileValue(player, "Inventory", inventory)
			PlayerStatsService:RecomputeGearStats(player)
			PlayerStatsService:RecomputeStatAttributes(player)
			return table.concat(results, ", ")
		end,
	},

	scroll = {
		usage = "/scroll <enchantment name | random> [1-3]",
		description = "Drops an enchantment scroll at YOUR feet: any weapon or armor enchantment by name, or a random one, at tier 1-3 (rolled 60/30/10 when omitted). Pick it up to store it.",
		handler = function(player: Player, args: { string }): string?
			local query, tier, tierError = parseEnchantArgs(args)
			if tierError then
				return tierError
			end
			local lowered = string.lower(query)
			if lowered == "" then
				return "Usage: /scroll <enchantment name | random> [1-3]"
			end
			local enchantment: string
			if lowered == "random" or lowered == "roll" then
				enchantment = (EnchantmentScrollData.Roll())
			else
				local matched = EnchantmentScrollData.Find(query)
				if not matched then
					return "Unknown enchantment. Names: " .. enchantmentNames(false) .. ", " .. enchantmentNames(true)
				end
				enchantment = matched
			end
			local character = player.Character
			local root = character and character:FindFirstChild("HumanoidRootPart")
			if not root or not root:IsA("BasePart") then
				return "You need a character to drop a scroll at."
			end
			local scrollTier = tier or enchantmentTier.Roll()
			if not EnchantmentScrollService:DropScroll(player, root.Position, enchantment, scrollTier) then
				return "The scroll could not be dropped."
			end
			return ("Dropped %s."):format(EnchantmentScrollData.DisplayName(enchantment, scrollTier))
		end,
	},

	autoplay = {
		usage = "/autoplay [on|off]",
		description = "AFK Phase 0 test: turns the AFK bot on or off for everyone in this server. No argument flips it.",
		handler = function(_player: Player, args: { string }): string?
			local afk = Blitz.OptionalService("AfkRunService")
			if not afk then
				return "AfkRunService isn't running in this place."
			end
			local enabled = not afk:IsAutoPlay()
			if args[1] == "on" then
				enabled = true
			elseif args[1] == "off" then
				enabled = false
			end
			afk:SetAutoPlay(enabled)
			return if enabled then "Auto-play on." else "Auto-play off."
		end,
	},

	afkhop = {
		usage = "/afkhop <minutes|off>",
		description = "AFK Phase 0 test: hops you to a fresh reserved server of this place every <minutes>, so you can check that a teleport resets the 20-minute idle disconnect. Live servers only.",
		handler = function(player: Player, args: { string }): string?
			local afk = Blitz.OptionalService("AfkRunService")
			if not afk then
				return "AfkRunService isn't running in this place."
			end
			if args[1] == "off" then
				return afk:StopHopTest(player)
			end
			local minutes = tonumber(args[1])
			if not minutes then
				return "Usage: /afkhop <minutes|off>"
			end
			return afk:StartHopTest(player, minutes)
		end,
	},
	tutorial = {
		usage = "/tutorial",
		description = "Restarts this run as the first-run tutorial (one Easy floor of this dungeon), whatever your profile says.",
		handler = function(_player: Player, _args: { string }): string?
			local tutorial = Blitz.OptionalService("TutorialService")
			local runFlow = Blitz.OptionalService("RunFlowService")
			local dungeonService = Blitz.OptionalService("DungeonService")
			if not tutorial or not runFlow or not dungeonService then
				return "The tutorial isn't available here."
			end
			if workspace:GetAttribute(TutorialData.RUN_ATTRIBUTE) == true then
				return "This run is already the tutorial."
			end
			local run = dungeonService:GetRun()
			if not run then
				return "No run has started yet."
			end
			local restarted = runFlow:RestartRun({ run.sequence[1] }, Difficulty.Easy, function()
				tutorial:ForceRun()
			end)
			return if restarted
				then "Restarting this run as the tutorial..."
				else "A floor change is under way; try again in a moment."
		end,
	},

	help = {
		usage = "/help",
		description = "Lists every command.",
		handler = function(): string?
			local lines = {}
			for _name, command in COMMANDS do
				table.insert(lines, ("%s -- %s"):format(command.usage, command.description))
			end
			table.sort(lines)
			return table.concat(lines, "\n")
		end,
	},
}

-- Commands ANYONE may run, rank or not. Empty since 2026-12-12: /wipedata
-- was public from 2026-10-28 (it only resets the caller's own profile),
-- but one typed word in a live game with Robux purchases is a lost save
-- and a refund dispute, so it is rank-gated like every other command.
local PUBLIC_COMMANDS: { [string]: boolean } = {}

--[ Private ]--

-- Single permission seam, so no individual command has to care: anyone
-- for PUBLIC_COMMANDS, else members
-- of the game's group at
-- Constants.COMMAND_MIN_GROUP_RANK or above. The rank is fetched once per
-- player and cached (GroupService:GetGroupsAsync is a web call); a failed lookup (no group id yet, web error) reads
-- as rank 0, so commands fail CLOSED.
function ChatCommandsService._canRun(_self: typeof(ChatCommandsService), player: Player, commandName: string): boolean
	if PUBLIC_COMMANDS[commandName] then
		return true
	end
	-- Studio runs every command for anyone (2026-11-02): a multi-client
	-- playtest's players have test UserIds (-1, -2, ...) in no group.
	if RunService:IsStudio() then
		return true
	end
	local rank = groupRankCache[player]
	if rank == nil then
		local ok, groups = pcall(function()
			return GroupService:GetGroupsAsync(player.UserId)
		end)
		rank = 0
		if ok and typeof(groups) == "table" then
			for _, group in groups :: { any } do
				if group.Id == Constants.GROUP_ID then
					rank = tonumber(group.Rank) or 0
					break
				end
			end
		end
		groupRankCache[player] = rank
	end
	return rank >= Constants.COMMAND_MIN_GROUP_RANK
end

-- Public form of the command gate: may `player` run debug commands (the
-- group rank). RunFlowService asks it before honouring a /tp
-- teleport's Unclamped flag, which arrives in client-settable TeleportData.
function ChatCommandsService.IsAuthorized(self: typeof(ChatCommandsService), player: Player): boolean
	return self:_canRun(player, "")
end

-- Echoes command feedback back to the caller. Uses the same floating
-- indicator the rest of the game uses, so it needs a live character; the
-- server log always gets it regardless.
function ChatCommandsService._reply(_self: typeof(ChatCommandsService), player: Player, message: string)
	print(("[ChatCommands] %s: %s"):format(player.Name, message))

	local character = player.Character
	local part = character
		and (character:FindFirstChild("Head") or character:FindFirstChild("HumanoidRootPart")) :: BasePart?
	if TextIndicatorService and part then
		TextIndicatorService:ShowIndicator(player, part, message, FEEDBACK_COLOR, true)
	end
end

-- Splits a raw chat message into (commandName, args). Returns nil when the
-- message isn't a command at all, so ordinary chat falls straight through.
local function parse(message: string): (string?, { string })
	if string.sub(message, 1, #COMMAND_PREFIX) ~= COMMAND_PREFIX then
		return nil, {}
	end

	local tokens = {}
	-- %S+ rather than a plain split so runs of spaces collapse instead of
	-- producing empty arguments.
	for token in string.gmatch(string.sub(message, #COMMAND_PREFIX + 1), "%S+") do
		table.insert(tokens, string.lower(token))
	end

	local commandName = table.remove(tokens, 1)
	return commandName, tokens
end

function ChatCommandsService.HandleMessage(self: typeof(ChatCommandsService), player: Player, message: string)
	local commandName, args = parse(message)
	if not commandName then
		return
	end

	local command = COMMANDS[commandName]
	if not command then
		return -- unknown command: stay silent, it may just be normal chat
	end

	if not self:_canRun(player, commandName) then
		self:_reply(player, ("You can't use %s."):format(COMMAND_PREFIX .. commandName))
		return
	end

	-- pcall'd: a broken command must never kill the Chatted connection for
	-- the rest of the session.
	local ok, result = pcall(command.handler, player, args)
	if not ok then
		warn(("[ChatCommandsService] /%s errored: %s"):format(commandName, tostring(result)))
		self:_reply(player, ("%s failed."):format(COMMAND_PREFIX .. commandName))
		return
	end

	if type(result) == "string" and result ~= "" then
		self:_reply(player, result)
	end
end

-- THE ADMIN PANEL (2026-12-03, AdminPanelInterfaceController): the
-- registry, published to the clients as JSON on this ReplicatedStorage
-- attribute, one row per command: { name, usage, description, presets }.
-- `presets` are ready-made arguments, each a button in the panel that
-- runs the command at once (PANEL_PRESETS). The panel only SAYS the
-- command in chat; the gate below still decides who may run it.
local PANEL_CATALOGUE_ATTRIBUTE = "AdminCommandCatalogue"
local PANEL_PRESETS: { [string]: { string } } = {
	fight = { "miniboss", "boss" },
	fightboss = { "executioner", "redexecutioner", "ninetails", "puppeteer" },
	difficulty = { "easy", "normal", "hard" },
	event = { "wheel", "memory", "merchant", "shrine", "greater", "coffin", "forge", "fountain", "sword" },
	give = { "gold 1000", "gems 100", "ore 50" },
	slowmo = { "0.3", "0.3 5", "off" },
	spell = { "chidori", "rasen", "clones", "rotation", "water", "susanoo", "palm", "domain" },
	summary = { "win", "lose" },
	friendbonus = { "0", "1", "2", "3", "off" },
	level = { "1", "10", "25", "50" },
	pet = { "on", "off" },
	relic = { "clear" },
	unlockrelics = { "all", "reset" },
	allcards = { "stop" },
	artcards = { "1", "2", "3" },
	arttray = { "clear" },
	allspells = { "all" },
	allgear = { "all" },
	weapon = { "list" },
	bonusstat = { "roll", "clear" },
	enchant = { "random", "clear" },
	armorenchant = { "random", "clear" },
	scroll = { "random" },
}

local function publishCatalogue()
	local rows = {}
	for name, command in COMMANDS do
		local presets: { string }? = PANEL_PRESETS[name]
		if name == "mob" then
			-- Every regular mob there is today, then all of them.
			local mobs = {}
			for _, mobName in regularMobNames() do
				table.insert(mobs, mobKey(mobName))
			end
			table.insert(mobs, "all")
			presets = mobs
		elseif name == "drop" then
			local targets = {}
			for _, target in DROP_TARGETS do
				table.insert(targets, target.aliases[1])
			end
			table.sort(targets)
			presets = targets
		end
		table.insert(rows, {
			name = name,
			usage = command.usage,
			description = command.description,
			presets = presets,
		})
	end
	ReplicatedStorage:SetAttribute(PANEL_CATALOGUE_ATTRIBUTE, HttpService:JSONEncode(rows))
end

--[ Lifecycle ]--

function ChatCommandsService.Start(self: typeof(ChatCommandsService))
	publishCatalogue()
	local function bind(player: Player)
		player.Chatted:Connect(function(message: string)
			self:HandleMessage(player, message)
		end)
	end

	Players.PlayerAdded:Connect(bind)
	for _, player in Players:GetPlayers() do
		bind(player)
	end
end

return ChatCommandsService
