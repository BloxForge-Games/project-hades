--!strict
--[[
	Module: LobbyChatCommandsService.lua
	Description:
	Slash commands for the LOBBY place. Same anatomy as the Dungeons place's
	ChatCommandsService (the registry below is the one home; a new command is
	a new row), kept separate because the two places share no commands: the
	Dungeons set drives run systems that do not exist here.

	EVERY command needs a member of the game's group at
	Constants.COMMAND_MIN_GROUP_RANK (250) or above (2026-10-24), the same
	gate the Dungeons place's commands use -- in Studio too (2026-10-27) --
	except PUBLIC_COMMANDS (empty since 2026-12-12; /wipedata was public
	from 2026-10-28), which anyone may run.
	`_canRun` is the one permission seam.

	    /<command> <arg1> <arg2> ...   -- name + args lowercased; unknown
	                                      commands are ignored silently

	--- /wipedata ---

	Resets YOUR profile to the template (DataService:WipeProfileData) and
	kicks you a beat later so every service that cached state off the load
	rebuilds from the fresh profile on rejoin. Same command as the Dungeons
	place's; the Lobby is where a fresh start is usually wanted.

	--- /scroll <enchantment name | random> [1-3] [count] ---

	Puts enchantment scrolls straight into YOUR scroll storage (the
	profile's EnchantmentScrolls, the same +1 a Dungeons pickup writes;
	there are no drops to pick up here). Any weapon or armor enchantment;
	no tier rolls one per scroll at the scroll odds (60 / 30 / 10).

	--- /level <level> ---

	Sets YOUR level (ExperienceService:SetLevel), with 0 EXP into it.

	--- /gold [amount] ---

	Adds Gold to YOUR profile through CurrencyService (the same write the
	shop and the chests use, so the UI updates at once). Default 1000;
	a negative amount takes Gold away, never below 0.

	--- /gear [kind] [rarity] [level] ---

	Puts ONE random piece of gear in YOUR bag (2026-11-01), built the way a
	dungeon drop is (GearDrop._buildInventoryEntry): a weapon always
	carries an enchantment (rollWeaponEnchantment.pick) and every piece
	rolls its gear lines for its rarity (rollBonusStats). The words come
	in any order: a KIND (weapon, melee, gun / ranged, sword, greatsword,
	daggers, smg / ar / lmg, armor), a RARITY by its start, and a LEVEL
	(1 to MAX_SET_LEVEL); "/gear sword rare 1" is a level-1 Rare sword.
	Defaults: a weapon, at a rarity drawn from Rare to Mythic so
	the lines always roll (ask for "common" to get none), at your level.
	A weapon whose data pins a rarity keeps it, and is skipped when a
	different rarity was asked. A fresh uuid is not in profile.Seen, so
	the piece wears the bag's NEW tag.

	--- /bonusstat <StatKey percent | roll | clear> ---
	--- /enchant <name | roll | clear> ---

	Test edits to YOUR primary weapon's gear lines and enchantment (the
	Dungeons place has the same two). Each saves the inventory and then
	recomputes what reads it (PlayerStatsService) and re-instances the
	held weapon (WeaponLoadoutService), the Blacksmith's commit sequence,
	so the aura and the numbers change at once.

	--- /loadingscreen ---
	Plays a preview of the loading screen on YOUR screen (the
	PreviewLoadingScreen attribute, read by PreloadInterface.Preview).

	--- /guide [npc | off] ---

	Draws the guide path (GuideBeamController) from YOU to a hub NPC
	(2026-11-06), through YOUR GuideTarget attribute. The NPC is matched by
	any part of its name ("/guide yulgar") or by what it does (GUIDE_ALIASES:
	"/guide forge"). "/guide off" clears it; "/guide" alone lists the NPCs.
	The path clears itself when you arrive.
	--- /tp [dungeon] [difficulty] ---

	A TEST stand-in for the hub's queue. Reserves ONE private server of the
	named dungeon's place (DungeonData placeId) and teleports EVERY player in
	this lobby server into it together, carrying the same teleport data the
	queue will send: { partyLeaderUserId, Difficulty }. The
	dungeon server clamps that difficulty to the leader's unlocks.
	Defaults: Runegrove, Normal. The dungeon matches an id or the start of a
	display name ("/tp ember hard"). A second /tp while one is in flight is
	ignored (the first reservation is the party's). ReserveServer / TeleportAsync are unavailable in Studio
	and throw for an unpublished place, so both are pcall'd and the failure
	echoed back instead of killing the Chatted connection.
]]

--[ Roblox Services ]--

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local GroupService = game:GetService("GroupService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TeleportService = game:GetService("TeleportService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local TextIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.TextIndicatorService)
local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local GearChestService = require(ServerScriptService.Submodules.Core.Source.Services.GearChestService)
local PlayerNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Player)
local GearChestData = require(ReplicatedStorage.Submodules.Core.Shared.Data.GearChestData)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local CurrencyService =
	require(ServerScriptService.Submodules.Core.Source.Services.DataService.SubServices.CurrencyService)
local ExperienceService =
	require(ServerScriptService.Submodules.Core.Source.Services.DataService.SubServices.ExperienceService)
local CurrencyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CurrencyTypes)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local CosmeticData = require(ReplicatedStorage.Submodules.Core.Shared.Data.CosmeticData)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local DungeonIds = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DungeonIds)
local dungeonProgress = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.dungeonProgress)
local Difficulty = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Difficulty)
local InventoryType = require(ReplicatedStorage.Submodules.Core.Shared.Enums.InventoryType)
local BonusStatData = require(ReplicatedStorage.Submodules.Core.Shared.Data.BonusStatData)
local rollBonusStats = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.rollBonusStats)
local rollWeaponEnchantment =
	require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.rollWeaponEnchantment)
local rollArmorEnchantment = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.rollArmorEnchantment)
local enchantmentTier = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.enchantmentTier)
local enchantmentDisplayName =
	require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.enchantmentDisplayName)
local ArmorPieceData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArmorPieceData)
local MeleeWeaponData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MeleeWeaponData)
local RangedWeaponData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RangedWeaponData)
local MeleeWeaponTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.MeleeWeaponTypes)
local RangedWeaponTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RangedWeaponTypes)
local EnchantmentNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.EnchantmentNames)
local EnchantmentScrollData = require(ReplicatedStorage.Submodules.Core.Shared.Data.EnchantmentScrollData)
local ItemRarity = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ItemRarity)
local addAllGear = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.addAllGear)
local addAllSpells = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Arcane.addAllSpells)

-- /gear: the rarities it draws from when none is named (Common rolls no
-- gear lines, so it only comes when asked), and the scalar range a drop
-- rolls (GearDrop's SCALAR_MULTIPLIER_MIN / MAX).
local GEAR_RARITIES: { string } = {
	ItemRarity.Rare,
	ItemRarity.Epic,
	ItemRarity.Legendary,
	ItemRarity.Mythic,
}
local GEAR_SCALAR_MIN = 0.5
local GEAR_SCALAR_MAX = 1

-- /gear's weapon kinds: the word a player types, and the weaponType
-- values (MeleeWeaponTypes / RangedWeaponTypes) the catalogue entry must
-- carry; an empty list = any weapon.
local GEAR_KINDS: { [string]: { string } } = {
	weapon = {},
	melee = { MeleeWeaponTypes.Sword, MeleeWeaponTypes.Greatsword, MeleeWeaponTypes.Daggers },
	bow = { RangedWeaponTypes.Bow },
	sword = { MeleeWeaponTypes.Sword },
	greatsword = { MeleeWeaponTypes.Greatsword },
	daggers = { MeleeWeaponTypes.Daggers },
}
GEAR_KINDS.ranged = GEAR_KINDS.bow
GEAR_KINDS.dagger = GEAR_KINDS.daggers

-- /guide: what an NPC does -> a word in its model name (the same words
-- LobbyNPCService wires its dialogue by).
local GUIDE_ALIASES: { [string]: { string } } = {
	shop = { "scavenger", "merchant" },
	merchant = { "scavenger", "merchant" },
	sell = { "scavenger", "merchant" },
	forge = { "blacksmith" },
	blacksmith = { "blacksmith" },
	upgrade = { "blacksmith" },
	chest = { "twig", "salesman" },
	chests = { "twig", "salesman" },
	gear = { "twig", "salesman" },
	arcane = { "warlic", "arcane" },
	spells = { "warlic", "arcane" },
	wizard = { "warlic", "arcane" },
}

local function hubNpcs(): { Instance }
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local folder = ignore and ignore:FindFirstChild("NPCs")
	return if folder then folder:GetChildren() else {}
end

-- The hub NPC `query` names (part of its name, or a GUIDE_ALIASES word).
local function matchNpc(query: string): Instance?
	local npcs = hubNpcs()
	for _, npc in npcs do
		if string.find(string.lower(npc.Name), query, 1, true) then
			return npc
		end
	end
	local keywords: { string } = GUIDE_ALIASES[query] or {}
	for _, keyword in keywords do
		for _, npc in npcs do
			if string.find(string.lower(npc.Name), keyword, 1, true) then
				return npc
			end
		end
	end
	return nil
end

-- A rarity named by its start ("/gear epic", "/gear leg"), among the
-- five that gear rolls.
local function matchRarity(arg: string?): string?
	if not arg or arg == "" then
		return nil
	end
	for _, rarity in { ItemRarity.Common, ItemRarity.Rare, ItemRarity.Epic, ItemRarity.Legendary, ItemRarity.Mythic } do
		if string.lower(rarity):sub(1, #arg) == arg then
			return rarity
		end
	end
	return nil
end

local EnchantmentData = require(ReplicatedStorage.Submodules.Core.Shared.Data.EnchantmentData)
local PlayerStatsService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerStatsService)
local WeaponLoadoutService = require(ServerScriptService.Submodules.Core.Source.Services.WeaponLoadoutService)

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

-- An enchantment's stored key from its key or its shown name, ignoring
-- case ("frostbite" -> Frostburst, "corrosion" -> Blight).
local function matchEnchantment(arg: string): string?
	local lowered = string.lower(arg)
	for key, row in EnchantmentData do
		if string.lower(key) == lowered or string.lower(row.displayName) == lowered then
			return key
		end
	end
	return nil
end

-- The names of the weapons the data authors (both catalogues) and of the
-- armor pieces, sorted so a draw is reproducible to read.
local function catalogueNames(...: { [string]: any }): { string }
	local names = {}
	for _, catalogue in { ... } do
		for name in catalogue do
			table.insert(names, name)
		end
	end
	table.sort(names)
	return names
end

local function enchantmentNames(): string
	local names = {}
	for _, row in EnchantmentData do
		table.insert(names, row.displayName)
	end
	table.sort(names)
	return table.concat(names, ", ")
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

local Constants = require(ReplicatedStorage.Submodules.Core.Shared.Data.Constants)

--[ Constants ]--

local COMMAND_PREFIX = "/"
local FEEDBACK_COLOR = Color3.fromRGB(255, 228, 21)
-- How long a /tp holds the "in flight" latch before another may be issued.
local TELEPORT_RETRY_GRACE_SECONDS = 15
-- /wipedata: the reply gets this long on screen before the kick.
local WIPE_KICK_DELAY_SECONDS = 2
local WIPE_KICK_MESSAGE = "Your data has been wiped. Rejoin to start fresh."
-- /gold with no amount.
local DEFAULT_GOLD_AMOUNT = 1000
-- /crystals with no amount (Arcane Crystals).
local DEFAULT_CRYSTAL_AMOUNT = 1000
-- /level: the highest level it sets.
local MAX_SET_LEVEL = 200

-- /tp defaults when no argument names them.
local DEFAULT_TP_DUNGEON = DungeonIds.Runegrove
local DEFAULT_TP_DIFFICULTY = Difficulty.Normal

-- A dungeon id from an id or the start of a display name, case-insensitive.
local function matchDungeon(arg: string?): string?
	if not arg or arg == "" then
		return DEFAULT_TP_DUNGEON
	end
	local lowered = string.lower(arg)
	for id, config in DungeonData do
		if string.lower(id) == lowered or string.sub(string.lower(config.displayName), 1, #lowered) == lowered then
			return id
		end
	end
	return nil
end

-- A Difficulty value from its name, case-insensitive.
local function matchDifficulty(arg: string?): string?
	if not arg or arg == "" then
		return DEFAULT_TP_DIFFICULTY
	end
	for _, difficulty: string in Difficulty :: { [string]: string } do
		if string.lower(difficulty) == string.lower(arg) then
			return difficulty
		end
	end
	return nil
end

-- True while a party teleport is being reserved / issued.
local teleportInFlight = false

--[ Service ]--

local LobbyChatCommandsService = {
	Name = "LobbyChatCommandsService",
	Dependencies = {
		TextIndicatorService,
		DataService,
		CurrencyService,
		ExperienceService,
		PlayerStatsService,
		WeaponLoadoutService,
	} :: { any },
}

--[ Registry ]--

local COMMANDS: { [string]: { usage: string, description: string, handler: (Player, { string }) -> string? } }
COMMANDS = {
	tp = {
		usage = "/tp [dungeon] [difficulty]",
		description = "Teleport EVERYONE here into one reserved server of a dungeon at EXACTLY that difficulty (no unlock / level clamp; test stand-in for the queue).",
		handler = function(player: Player, args: { string }): string?
			-- Any order: each word is a dungeon or a difficulty (`/tp hard`,
			-- `/tp runegrove hard`). Missing ones take the defaults.
			local dungeonId: string? = nil
			local difficulty: string? = nil
			for _, arg in args do
				local asDifficulty = matchDifficulty(arg)
				local asDungeon = if asDifficulty then nil else matchDungeon(arg)
				if asDifficulty then
					difficulty = asDifficulty
				elseif asDungeon then
					dungeonId = asDungeon
				else
					return ("Unknown dungeon or difficulty %q."):format(arg)
				end
			end
			dungeonId = dungeonId or matchDungeon(nil)
			difficulty = difficulty or matchDifficulty(nil)
			if not dungeonId or not difficulty then
				return "Usage: /tp [dungeon] [difficulty]"
			end
			local placeId = DungeonData[dungeonId].placeId

			if RunService:IsStudio() then
				return "Studio: teleports are unavailable here (TeleportAsync). Publish and test in a live server."
			end
			if teleportInFlight then
				return "A dungeon teleport is already in progress."
			end
			teleportInFlight = true

			-- One reservation for the whole party.
			local reserveOk, accessCode = pcall(function()
				return TeleportService:ReserveServer(placeId)
			end)
			if not reserveOk then
				teleportInFlight = false
				warn(("[LobbyChatCommands] /tp ReserveServer failed: %s"):format(tostring(accessCode)))
				return "Reserve failed: " .. tostring(accessCode)
			end

			local options = Instance.new("TeleportOptions")
			options.ReservedServerAccessCode = accessCode
			options:SetTeleportData({
				partyLeaderUserId = player.UserId,
				Difficulty = difficulty,
				-- Play exactly what was asked: the dungeon skips the unlock and
				-- player-level clamps, but only for a leader its own command
				-- check also allows (RunFlowService._resolveRunDifficulty).
				Unclamped = true,
			})

			local players = Players:GetPlayers()
			local ok, err = pcall(function()
				TeleportService:TeleportAsync(placeId, players, options)
			end)
			if not ok then
				teleportInFlight = false
				warn(("[LobbyChatCommands] /tp teleport failed: %s"):format(tostring(err)))
				return "Teleport failed: " .. tostring(err)
			end

			-- Released after a grace so a failed arrival (players bounced
			-- back) can retry; on success this server is empty anyway.
			task.delay(TELEPORT_RETRY_GRACE_SECONDS, function()
				teleportInFlight = false
			end)
			return ("Teleporting %d player(s) to %s (%s)..."):format(
				#players,
				DungeonData[dungeonId].displayName,
				difficulty
			)
		end,
	},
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
	cosmetics = {
		usage = "/cosmetics grantall | clear",
		description = "Gives you every cosmetic in the catalogue (skins, auras, mounts), or takes them all back and wears nothing.",
		handler = function(player: Player, args: { string }): string?
			local action = string.lower(args[1] or "")
			if action ~= "grantall" and action ~= "clear" then
				return "Usage: /cosmetics grantall | clear"
			end
			local profile = DataService:GetProfileData(player)
			if next(profile) == nil then
				return "Your profile isn't loaded yet -- try again in a moment."
			end
			local unlocks = if type(profile.Unlocks) == "table" then profile.Unlocks else {}
			local count = 0
			for name, item in CosmeticData.Items do
				local unlockKind = CosmeticData.UnlockKindFor(item.kind)
				local owned = if type(unlocks[unlockKind]) == "table" then unlocks[unlockKind] else {}
				unlocks[unlockKind] = owned
				owned[name] = if action == "grantall" then true else nil
				count += 1
			end
			DataService:SetProfileValue(player, "Unlocks", unlocks)
			if action == "clear" then
				local cosmeticService = Blitz.OptionalService("CosmeticService")
				if cosmeticService then
					cosmeticService:Equip(player, CosmeticData.Kinds.Aura, "")
					cosmeticService:Equip(player, CosmeticData.Kinds.ArmorSkin, "")
					cosmeticService:Equip(player, CosmeticData.Kinds.Mount, "")
					for _, weaponType in CosmeticData.WeaponTypes do
						cosmeticService:Equip(player, CosmeticData.WeaponSlotPrefix .. weaponType, "")
					end
				end
				return ("Took back %d cosmetics; wearing none."):format(count)
			end
			return ("Gave you %d cosmetics. Open the Wardrobe."):format(count)
		end,
	},
	loadingscreen = {
		usage = "/loadingscreen",
		description = "Plays a preview of the loading screen on your screen.",
		handler = function(player: Player, _args: { string }): string?
			player:SetAttribute(Attributes.PreviewLoadingScreen, os.clock())
			return "Showing the loading screen."
		end,
	},
	guide = {
		usage = "/guide [npc | off]",
		description = "Draws a path from you to a hub NPC (no name lists them).",
		handler = function(player: Player, args: { string }): string?
			local query = table.concat(args, " ")
			if query == "" then
				local names = {}
				for _, npc in hubNpcs() do
					table.insert(names, npc.Name)
				end
				table.sort(names)
				if #names == 0 then
					return "No hub NPCs here."
				end
				return "Guide to: " .. table.concat(names, ", ") .. " (or /guide off)"
			end
			if query == "off" or query == "clear" or query == "stop" then
				player:SetAttribute(Attributes.GuideTarget, "")
				return "Guide off."
			end
			local npc = matchNpc(query)
			if not npc then
				return ("No NPC matches %q. /guide lists them."):format(query)
			end
			-- The stamp makes the same NPC twice a change, so it redraws.
			player:SetAttribute(Attributes.GuideTarget, npc.Name .. "|" .. tostring(os.clock()))
			return "Guiding you to " .. npc.Name .. "."
		end,
	},
	gold = {
		usage = "/gold [amount]",
		description = "Adds Gold to YOUR profile (default 1000; negative takes it away).",
		handler = function(player: Player, args: { string }): string?
			local amount = if args[1] then tonumber(args[1]) else DEFAULT_GOLD_AMOUNT
			if not amount then
				return "Usage: /gold [amount]"
			end
			amount = math.floor(amount)
			if not DataService:GetProfileData(player) then
				return "Your profile isn't loaded yet -- try again in a moment."
			end
			local total = math.max(CurrencyService:GetCurrencyValue(player, CurrencyTypes.Gold) + amount, 0)
			CurrencyService:SetCurrencyValue(player, CurrencyTypes.Gold, total)
			return ("%+d Gold (now %d)."):format(amount, total)
		end,
	},
	crystals = {
		usage = "/crystals [amount]",
		description = "Adds Arcane Crystals to YOUR profile (default 1000; negative takes them away).",
		handler = function(player: Player, args: { string }): string?
			local amount = if args[1] then tonumber(args[1]) else DEFAULT_CRYSTAL_AMOUNT
			if not amount then
				return "Usage: /crystals [amount]"
			end
			amount = math.floor(amount)
			if not DataService:GetProfileData(player) then
				return "Your profile isn't loaded yet -- try again in a moment."
			end
			local total = math.max(CurrencyService:GetCurrencyValue(player, CurrencyTypes.ArcaneCrystals) + amount, 0)
			CurrencyService:SetCurrencyValue(player, CurrencyTypes.ArcaneCrystals, total)
			return ("%+d Arcane Crystals (now %d)."):format(amount, total)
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
	mastery = {
		usage = "/mastery <dungeon> <xp>",
		description = "Adds Dungeon Mastery XP to YOUR dungeon (e.g. /mastery runegrove 5000); 0 resets it.",
		handler = function(player: Player, args: { string }): string?
			local dungeonId: string? = nil
			for _, id in DungeonIds :: { [string]: string } do
				if string.lower(id) == (args[1] or "") then
					dungeonId = id
				end
			end
			local xp = tonumber(args[2])
			if not dungeonId or not xp then
				return "Usage: /mastery <dungeon> <xp>"
			end
			local profile = DataService:GetProfileData(player)
			if next(profile) == nil then
				return "Your profile isn't loaded yet -- try again in a moment."
			end
			local progress = profile.DungeonProgress
			if type(progress) ~= "table" then
				progress = {}
			end
			if xp <= 0 then
				progress[dungeonId] = nil
				DataService:SetProfileValue(player, "DungeonProgress", progress)
				return ("%s Mastery reset."):format(dungeonId)
			end
			local before, after = dungeonProgress.addMasteryXp(progress, dungeonId, xp)
			DataService:SetProfileValue(player, "DungeonProgress", progress)
			return ("%s: +%d Mastery XP (level %d -> %d)."):format(dungeonId, xp, before, after)
		end,
	},
	gearchest = {
		usage = "/gearchest [dungeon] [rarity]",
		description = "Opens one of Twig's gear chests for free and plays its roulette, the rolled lines on the result card (Runegrove and the chest's odds unless named; pity untouched). Any word order: /gearchest leg.",
		handler = function(player: Player, args: { string }): string?
			local dungeonId = DungeonIds.Runegrove
			local rarity: string? = nil
			for _, arg in args do
				local lowered = string.lower(arg)
				local asRarity = matchRarity(lowered)
				local asDungeon = if asRarity then nil else matchDungeon(arg)
				if asRarity then
					rarity = asRarity
				elseif asDungeon then
					dungeonId = asDungeon
				else
					return ("Unknown word %q. Usage: /gearchest [dungeon] [rarity]"):format(arg)
				end
			end
			local result = GearChestService:Open(player, dungeonId, GearChestData.CHEST_DEBUG, rarity)
			if not result.Accepted then
				return result.Message
			end
			PlayerNetwork.GearChestOpened.Fire(player, { DungeonId = dungeonId, Result = result })
			return nil
		end,
	},
	gear = {
		usage = "/gear [weapon|melee|bow|sword|greatsword|daggers|armor] [rarity] [level]",
		description = "Puts one random piece of gear in YOUR bag, built like a dungeon drop: a weapon always enchanted, gear lines rolled for its rarity (Rare to Mythic unless named), at the level given or yours. Any word order: /gear sword rare 1.",
		handler = function(player: Player, args: { string }): string?
			local profile = DataService:GetProfileData(player)
			if next(profile) == nil then
				return "Your profile isn't loaded yet -- try again in a moment."
			end
			local inventory = profile.Inventory
			if type(inventory) ~= "table" then
				return "Your profile has no inventory."
			end

			-- Any order: each word is a kind, a rarity or a level.
			local wantArmor = false
			local weaponTypes: { string } = {}
			local askedRarity: string? = nil
			local askedLevel: number? = nil
			for _, arg in args do
				local level = tonumber(arg)
				if arg == "armor" or arg == "armour" then
					wantArmor = true
				elseif GEAR_KINDS[arg] then
					wantArmor = false
					weaponTypes = GEAR_KINDS[arg]
				elseif matchRarity(arg) then
					askedRarity = matchRarity(arg)
				elseif level then
					if level ~= math.floor(level) or level < 1 or level > MAX_SET_LEVEL then
						return ("Level must be a whole number from 1 to %d."):format(MAX_SET_LEVEL)
					end
					askedLevel = level
				else
					return ("Unknown word %q. Usage: /gear [kind] [rarity] [level]"):format(arg)
				end
			end

			-- The catalogue, narrowed to the asked weapon kind, and without
			-- the rarity-pinned uniques when a different rarity was asked.
			local names = {}
			local candidates = if wantArmor
				then catalogueNames(ArmorPieceData)
				else catalogueNames(MeleeWeaponData, RangedWeaponData)
			for _, candidate in candidates do
				local entry = if wantArmor
					then ArmorPieceData[candidate]
					else (MeleeWeaponData[candidate] or RangedWeaponData[candidate])
				local pinned = if type(entry) == "table" and type(entry.rarity) == "string" then entry.rarity else nil
				local kindOk = #weaponTypes == 0
					or (type(entry) == "table" and table.find(weaponTypes, entry.weaponType) ~= nil)
				local rarityOk = pinned == nil or askedRarity == nil or pinned == askedRarity
				if kindOk and rarityOk then
					table.insert(names, candidate)
				end
			end
			if #names == 0 then
				return "No gear matches that."
			end
			local name = names[math.random(1, #names)]
			local data = if wantArmor then ArmorPieceData[name] else (MeleeWeaponData[name] or RangedWeaponData[name])

			-- A pinned rarity (a Mythic unique) wins; else the asked one;
			-- else a draw that always carries gear lines.
			local rarity = if type(data) == "table" and type(data.rarity) == "string"
				then data.rarity
				else askedRarity or GEAR_RARITIES[math.random(1, #GEAR_RARITIES)]
			local gearType = if wantArmor then "Armor" else "Weapon"
			local item: { [string]: any } = {
				uuid = HttpService:GenerateGUID(false),
				name = name,
				-- Always enchanted, at a tier rolled 60 / 30 / 10 (2026-11-13).
				enchantment = if wantArmor then rollArmorEnchantment.pick(nil) else rollWeaponEnchantment.pick(nil),
				enchantmentTier = enchantmentTier.Roll(),
				rarity = rarity,
				level = askedLevel or math.max(ExperienceService:GetLevel(player), 1),
				upgrades = 0,
				scalarMultiplier = math.round(
					(GEAR_SCALAR_MIN + math.random() * (GEAR_SCALAR_MAX - GEAR_SCALAR_MIN)) * 100
				) / 100,
				bonusStats = rollBonusStats(gearType, rarity),
				shiny = false,
			}

			if wantArmor then
				local slot = if type(data) == "table" then data.slot else nil
				if type(slot) ~= "string" then
					return ("%s has no armor slot authored."):format(name)
				end
				item.equipped = false
				inventory[InventoryType.Gear] = if type(inventory[InventoryType.Gear]) == "table"
					then inventory[InventoryType.Gear]
					else {}
				local pieces = inventory[InventoryType.Gear][slot]
				if type(pieces) ~= "table" then
					pieces = {}
					inventory[InventoryType.Gear][slot] = pieces
				end
				table.insert(pieces, item)
			else
				item.equipSlot = 0
				local weapons = inventory[InventoryType.Weapon]
				if type(weapons) ~= "table" then
					weapons = {}
					inventory[InventoryType.Weapon] = weapons
				end
				table.insert(weapons, item)
			end
			DataService:SetProfileValue(player, "Inventory", inventory)

			local lines = {}
			for _, line in BonusStatData.Describe(item.bonusStats) do
				table.insert(lines, line.text)
			end
			return ("Gave %s %s%s (Lv %d): %s."):format(
				rarity,
				name,
				if enchantmentTier.IsEnchanted(item.enchantment)
					then " [" .. enchantmentDisplayName(item.enchantment, enchantmentTier.Tier(item)) .. "]"
					else "",
				item.level,
				if #lines > 0 then table.concat(lines, ", ") else "no gear lines"
			)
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
	bonusstat = {
		usage = "/bonusstat <StatKey percent | roll | clear>",
		description = "Studio-only: sets a real gear line on YOUR primary weapon (e.g. /bonusstat CritChance 8), rerolls its lines for its rarity (roll), or clears them. Keys: the BonusStatData rows.",
		handler = function(player: Player, args: { string }): string?
			local target, inventory, reason = findPrimaryWeapon(player)
			if not target or not inventory then
				return reason
			end
			-- Lines are the rolled map { [statKey] = fraction } (2026-10-31,
			-- rollBonusStats); the key is matched ignoring case against
			-- BonusStatData's rows since the parser lowercases tokens.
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
		description = "Puts an enchantment on YOUR primary weapon by name (Enflamed, Frostbite, Stormcharged, Corrosion, Stonebound) at tier 1-3 (default 1), rolls one from the drop pool (random; the tier rolled 60/30/10 unless given), or removes it (clear).",
		handler = function(player: Player, args: { string }): string?
			local target, inventory, reason = findPrimaryWeapon(player)
			if not target or not inventory then
				return reason
			end
			local first = string.lower(args[1] or "")
			if first == "" then
				return "Usage: /enchant <name | random | clear> [1-3]"
			end
			local tier = if args[2] then tonumber(args[2]) else nil
			if args[2] and (tier == nil or tier ~= enchantmentTier.Clamp(tier)) then
				return "The tier must be 1, 2 or 3."
			end
			local enchantment: string
			if first == "clear" then
				enchantment = EnchantmentNames.None
			elseif first == "random" or first == "roll" then
				enchantment = rollWeaponEnchantment.pick(nil)
				tier = tier or enchantmentTier.Roll()
			else
				local matched = matchEnchantment(first)
				if not matched then
					return "Unknown enchantment. Names: " .. enchantmentNames()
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
	scroll = {
		usage = "/scroll <enchantment name | random> [1-3] [count]",
		description = "Adds enchantment scrolls to YOUR storage: any weapon or armor enchantment by name, or random, at tier 1-3 (rolled 60/30/10 each when omitted), count 1-50 (default 1).",
		handler = function(player: Player, args: { string }): string?
			-- Up to two trailing numbers: the tier, then the count. Names can
			-- hold spaces ("Weapon Mastery"), so the rest is the name.
			local words = table.clone(args)
			local numbers: { number } = {}
			while #words > 0 and #numbers < 2 and tonumber(words[#words]) do
				table.insert(numbers, 1, tonumber(table.remove(words)) :: number)
			end
			local query = table.concat(words, " ")
			if query == "" then
				return "Usage: /scroll <enchantment name | random> [1-3] [count]"
			end
			local tier = numbers[1]
			if tier and tier ~= enchantmentTier.Clamp(tier) then
				return "The tier must be 1, 2 or 3."
			end
			local count = math.clamp(math.floor(numbers[2] or 1), 1, 50)
			local random = query == "random" or query == "roll"
			local named: string? = nil
			if not random then
				named = EnchantmentScrollData.Find(query)
				if not named then
					return "Unknown enchantment. Try a weapon or armor enchantment's name, or random."
				end
			end
			local profile = DataService:GetProfileData(player)
			if next(profile) == nil then
				return "Your data has not loaded yet."
			end
			local scrolls = profile[EnchantmentScrollData.ProfileKey]
			if typeof(scrolls) ~= "table" then
				scrolls = {}
			end
			local given: { string } = {}
			for _ = 1, count do
				local rolledEnchantment, rolledTier = EnchantmentScrollData.Roll()
				local enchantment = named or rolledEnchantment
				local scrollTier = tier or (if named then enchantmentTier.Roll() else rolledTier)
				local key = EnchantmentScrollData.Key(enchantment, scrollTier)
				scrolls[key] = math.max(0, math.floor(tonumber(scrolls[key]) or 0)) + 1
				table.insert(given, EnchantmentScrollData.DisplayName(enchantment, scrollTier))
			end
			DataService:SetProfileValue(player, EnchantmentScrollData.ProfileKey, scrolls)
			return "Added " .. table.concat(given, ", ") .. "."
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
	help = {
		usage = "/help",
		description = "List every command.",
		handler = function(_player: Player, _args: { string }): string?
			local lines = {}
			for _, command in COMMANDS do
				table.insert(lines, ("%s -- %s"):format(command.usage, command.description))
			end
			table.sort(lines)
			return table.concat(lines, "\n")
		end,
	},
}
-- Aliases: same handler, different spelling.
COMMANDS.dungeon = COMMANDS.tp
COMMANDS.crystal = COMMANDS.crystals
COMMANDS.dungeons = COMMANDS.tp

-- Commands ANYONE may run, rank or not. Empty since 2026-12-12: /wipedata
-- was public from 2026-10-28 (it only resets the caller's own profile),
-- but one typed word in a live game with Robux purchases is a lost save
-- and a refund dispute, so it is rank-gated like every other command.
local PUBLIC_COMMANDS: { [string]: boolean } = {}

--[ Private ]--

-- Single permission seam: every command but PUBLIC_COMMANDS needs the game's group at
-- Constants.COMMAND_MIN_GROUP_RANK or above (the Dungeons place's gate),
-- in Studio too. The rank is read the way the Dungeons place reads it
-- (GroupService:GetGroupsAsync, a web call): pcall'd, and a failure
-- refuses (never grants).
function LobbyChatCommandsService._canRun(
	_self: typeof(LobbyChatCommandsService),
	player: Player,
	commandName: string
): boolean
	if PUBLIC_COMMANDS[commandName] then
		return true
	end
	-- Studio runs every command for anyone (2026-11-02): a multi-client
	-- playtest's players have test UserIds (-1, -2, ...) in no group.
	if RunService:IsStudio() then
		return true
	end
	local ok, groups = pcall(function()
		return GroupService:GetGroupsAsync(player.UserId)
	end)
	if not ok or typeof(groups) ~= "table" then
		warn(("[LobbyChatCommands] GetGroupsAsync failed for %s: %s"):format(player.Name, tostring(groups)))
		return false
	end
	for _, group in groups :: { any } do
		if group.Id == Constants.GROUP_ID then
			return (tonumber(group.Rank) or 0) >= Constants.COMMAND_MIN_GROUP_RANK
		end
	end
	return false
end

-- Echoes command feedback back to the caller: the floating indicator when
-- there is a live character, the server log always.
function LobbyChatCommandsService._reply(_self: typeof(LobbyChatCommandsService), player: Player, message: string)
	print(("[LobbyChatCommands] %s: %s"):format(player.Name, message))

	local character = player.Character
	local part = character
		and (character:FindFirstChild("Head") or character:FindFirstChild("HumanoidRootPart")) :: BasePart?
	if TextIndicatorService and part then
		TextIndicatorService:ShowIndicator(player, part, message, FEEDBACK_COLOR, true)
	end
end

-- Splits a raw chat message into (commandName, args). Nil when the message
-- isn't a command at all, so ordinary chat falls straight through.
local function parse(message: string): (string?, { string })
	if string.sub(message, 1, #COMMAND_PREFIX) ~= COMMAND_PREFIX then
		return nil, {}
	end

	local tokens = {}
	for token in string.gmatch(string.sub(message, #COMMAND_PREFIX + 1), "%S+") do
		table.insert(tokens, string.lower(token))
	end

	local commandName = table.remove(tokens, 1)
	return commandName, tokens
end

function LobbyChatCommandsService.HandleMessage(self: typeof(LobbyChatCommandsService), player: Player, message: string)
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
		warn(("[LobbyChatCommandsService] /%s errored: %s"):format(commandName, tostring(result)))
		self:_reply(player, ("%s failed."):format(COMMAND_PREFIX .. commandName))
		return
	end

	if type(result) == "string" and result ~= "" then
		self:_reply(player, result)
	end
end

--[ Lifecycle ]--

-- THE ADMIN PANEL (2026-12-03, AdminPanelInterfaceController): the
-- registry, published to the clients as JSON on this ReplicatedStorage
-- attribute, one row per command: { name, usage, description, presets }.
-- `presets` are ready-made arguments, each a button in the panel that
-- runs the command at once (PANEL_PRESETS). The panel only SAYS the
-- command in chat; the gate below still decides who may run it.
local PANEL_CATALOGUE_ATTRIBUTE = "AdminCommandCatalogue"
local PANEL_PRESETS: { [string]: { string } } = {
	pet = { "on", "off" },
	cosmetics = { "grantall", "clear" },
	guide = { "off" },
	gold = { "1000", "10000" },
	crystals = { "100", "1000" },
	level = { "1", "10", "25", "50" },
	gear = { "weapon", "melee", "bow", "sword", "greatsword", "daggers", "armor" },
	allspells = { "all" },
	allgear = { "all" },
	bonusstat = { "roll", "clear" },
	enchant = { "random", "clear" },
	scroll = { "random" },
}

local function publishCatalogue()
	local rows = {}
	for name, command in COMMANDS do
		table.insert(rows, {
			name = name,
			usage = command.usage,
			description = command.description,
			presets = PANEL_PRESETS[name],
		})
	end
	ReplicatedStorage:SetAttribute(PANEL_CATALOGUE_ATTRIBUTE, HttpService:JSONEncode(rows))
end

function LobbyChatCommandsService.Start(self: typeof(LobbyChatCommandsService))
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

return LobbyChatCommandsService
