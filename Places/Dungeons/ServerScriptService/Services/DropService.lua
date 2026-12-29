--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local ServerScriptService = game:GetService("ServerScriptService")

local ArcaneService = require(ServerScriptService.Services.ArcaneService)
local RunEscrowService = require(ServerScriptService.Services.RunEscrowService)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local RelicService = require(ServerScriptService.Services.RelicService)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local ArmorEnchantmentService = require(ServerScriptService.Submodules.Core.Source.Services.ArmorEnchantmentService)
local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local PlayerStatsService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerStatsService)
local Signal = require(ReplicatedStorage.Submodules.Core.Shared.Types.Signal)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local DropTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DropTypes)
local DropData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DropData)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local ItemRarity = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ItemRarity)
local getRelicModelTemplate = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Relic.getRelicModelTemplate)

local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local resolveArcLanding = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Drop.resolveArcLanding)
local privateDropVisibility = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Drop.privateDropVisibility)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

-- Coin landing scatter (studs, each axis) around the dead mob. Picked
-- HERE rather than per client — it used to be, so every player watched
-- the same coin settle somewhere different — and run through the wall
-- ricochet like every other arc.
local COIN_SCATTER_STUDS = 8
local COIN_SCATTER_BOSS_STUDS = 20

local IS_BOSS_COIN_DROP_DELAY = 0.05

-- Relics granting a flat COIN bonus. Their callbacks return the bonus
-- FRACTION and are summed additively at the credit site, so two +% relics
-- add rather than compound. Dragon Lantern is deliberately NOT here: its
-- callback returns a full multiplier and it keeps multiplying on top.
-- Relics whose effect is a bonus FRACTION on Gems pickups.
local COIN_BONUS_RELICS = {
	RelicNames["Pot Of Gold"],
}

-- The run's reward multiplier (DungeonService.GetRewardScale: difficulty
-- ladder x dungeon rewardScale). 1 with no run (lobby, tests).
local function difficultyMultiplier(field: string): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	return if dungeonService then dungeonService:GetRewardScale(field) else 1
end

-- The run tier's multiplier on the grunt rows (DifficultyData.MobCoinScale:
-- the tier's per-run `mobCoins` target over its authored rows). 1 with
-- no run.
local function mobCoinScale(): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	if not dungeonService or not dungeonService:GetRun() then
		return 1
	end
	return DifficultyData.MobCoinScale(dungeonService:GetDifficultyScale())
end

-- `value` x `scale` as a whole number WITHOUT per-pickup rounding bias: the
-- fraction becomes a chance of one more, so many small pickups average to
-- exactly the scaled total (plain rounding would overpay a 6-8 row by ~3%).
local function scaleStochastic(value: number, scale: number): number
	local scaled = value * scale
	local whole = math.floor(scaled)
	return whole + (if math.random() < scaled - whole then 1 else 0)
end

-- Gem drops. Off since 2026-10-31: Gems have no sink (the Merchant left
-- the event pool). While off, every Gem request (the grunt rows, the
-- Miniboss purse, the treasure chests' and the Coffin's Gem bits) spawns
-- as a COIN pickup instead (2026-11-01), its value scaled at spawn by the
-- tier's MobCoinScale so a run's grunts pay DifficultyData `mobCoins`,
-- and room-bound like a Gem was. Flip it back on with the Merchant;
-- the Gem escrow and HUD readout are still wired.
local GEMS_ENABLED = false

-- Orb Potency (both orbs): the armor line plus the Stonebound enchantment
-- (2026-11-01, both weapons adding), together under the line's cap.
local ORB_POTENCY_CAP = 1.0
local function orbPotency(player: Player): number
	return math.min(
		PlayerStatsService:GetGearStat(player, "OrbPotency")
			+ PlayerStatsService:GetEnchantmentStat(player, "OrbPotency"),
		ORB_POTENCY_CAP
	)
end

-- Relic bonuses on currency pickups (Pot Of Gold +50%), summed into one
-- BONUS fraction. Each magnitude comes from its own callback, so the
-- numbers live only in RelicData. Applies to Gems AND chest Coins.
local function getRelicCoinBonus(player: Player): number
	local bonus = 0
	for _, relicName in COIN_BONUS_RELICS do
		if RelicService:GetSpecificRelicRegistry(player, relicName) > 0 then
			bonus += RelicService:GetRelicEffect(player, relicName) or 0
		end
	end
	return bonus
end

-- Dragon Lantern (Cursed): x3 Coins and Gems from all sources, both
-- taxed on hit (DamageService). Callback returns the full multiplier.
local function getDragonLanternMultiplier(player: Player): number
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Dragon Lantern"]) > 0 then
		return RelicService:GetRelicEffect(player, RelicNames["Dragon Lantern"]) or 1
	end
	return 1
end

-- Orb pickup flourish: the GameAssets.Auras.Orb emitters cloned onto the
-- collector's HumanoidRootPart and burst once, tinted to the orb's kind.
-- ONE authored asset serving both orbs — it is built uncoloured and tinted
-- here, the same way StatusFX is tinted per status, so a retune in Studio
-- lands on health and mana together.
--
local ORB_PICKUP_VFX_NAME = "Orb"
local ORB_PICKUP_EMIT_COUNT = 5
-- Grace period past the longest authored Lifetime before the clone is
-- collected. DERIVED rather than a fixed guess: destroying an emitter kills
-- anything still in flight, and the HRP outlives the burst, so a short fixed
-- delay would clip a long authored fade.
local ORB_PICKUP_CLEANUP_MARGIN = 0.5
-- The heal flourish's tint for a Mana restore.
local MANA_VFX_COLOR = Color3.fromRGB(108, 196, 255)
local ORB_PICKUP_COLORS: { [string]: Color3 } = {
	[DropTypes.Health] = Color3.fromRGB(85, 255, 127),
	[DropTypes.Mana] = Color3.fromRGB(85, 255, 255),
}

local function playOrbPickupVFX(player: Player, dropType: string)
	local tintColor = ORB_PICKUP_COLORS[dropType]
	if not tintColor then
		return
	end
	-- A Health Orb plays the authored heal flourish (2026-11-26), and a
	-- Mana Orb the same flourish in Mana's blue (2026-11-28); the tinted
	-- Orb burst below is only for when that asset is missing.
	if dropType == DropTypes.Health and PlayerStatsService:PlayHealVFX(player) then
		return
	end
	if dropType == DropTypes.Mana and PlayerStatsService:PlayHealVFX(player, MANA_VFX_COLOR) then
		return
	end

	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return
	end

	local aurasFolder = ReplicatedStorage.GameAssets:FindFirstChild("Auras")
	local template = aurasFolder and aurasFolder:FindFirstChild(ORB_PICKUP_VFX_NAME)
	if not template then
		warn("[DropService] Missing ReplicatedStorage.GameAssets.Auras." .. ORB_PICKUP_VFX_NAME)
		return
	end

	-- Emitters must sit under a BasePart to render, so they clone straight
	-- onto the HRP rather than keeping the folder's structure — same recipe
	-- as StatusConditionService's aura rigs.
	local tint = ColorSequence.new(tintColor)
	for _, particle in template:GetDescendants() do
		if particle:IsA("ParticleEmitter") then
			local clone = particle:Clone()
			clone.Name = "OrbPickupVFX"
			clone.Color = tint
			-- Enabled false, then Emit: a ONE-SHOT burst. Left enabled it
			-- would also stream at its authored Rate until Debris collects
			-- it, because the HRP it hangs off is not going anywhere.
			clone.Enabled = false
			clone.Parent = hrp
			-- Parent FIRST, burst SECOND -- :Emit on an unparented emitter is
			-- silently discarded.
			clone:Emit(ORB_PICKUP_EMIT_COUNT)
			GameClock.Debris(clone, clone.Lifetime.Max + ORB_PICKUP_CLEANUP_MARGIN)
		end
	end
end

-- Per-drop options carried on OnRelicDropRequested. `public`: anyone's to
-- take, no fan (the tray's Drop button). `originalOwner*`: whose name the
-- floor label shows -- the FIRST player to drop this relic, not whoever is
-- dropping it now.
type RelicDropOptions = {
	public: boolean?,
	originalOwnerId: number?,
	originalOwnerName: string?,
}

local DropService = {
	Name = "DropService",
	Dependencies = {
		ArcaneService,
		RunEscrowService,
		RelicService,
		ArmorEnchantmentService,
		DataService,
		PlayerStatsService,
	} :: { any },

	-- Earth Protection Orb's bank (RelicGimmickService/Earth sets it):
	-- asked before a Health or Mana Orb restores; true means the orb was
	-- stored and restores nothing now.
	OrbBankIntercept = nil :: ((player: Player, dropType: string) -> boolean)?,
}

-- The Health / Mana Orb pickup flourish on `player` (playOrbPickupVFX),
-- for a restore that did not come from walking over an orb: Earth
-- Protection Orb's bank spending a stored one (2026-11-07).
function DropService.PlayOrbPickupVFX(_self: typeof(DropService), player: Player, dropType: string)
	playOrbPickupVFX(player, dropType)
end

-- Orb restores: the base fraction of the bar's max each Orb gives.
local ORB_RESTORE_FRACTIONS: { [string]: number } = {
	-- 0.05 -> 0.10 (2026-11-02): one orb now undoes about half a Hard hit.
	-- Health back to 0.05 (2026-12-26, the user's call: too much sustain);
	-- Mana stays 0.10.
	[DropTypes.Health] = 0.05,
	[DropTypes.Mana] = 0.10,
}

-- What `collector`'s Orbs restore relative to the base: the Orb Potency
-- gear and enchantment lines (orbPotency). (Golem's Hammer's +50% left
-- 2026-11-27.)
function DropService.OrbRestoreMultiplier(_self: typeof(DropService), collector: Player): number
	return 1 + orbPotency(collector)
end

-- Restores ONE Orb of `dropType` to `player` at `multiplier` times the
-- base: Health through ApplyHealing (healing amps apply inside), Mana
-- through ArcaneService. The one home for the math: the collect path
-- below, Earth Protection Orb's bank spending a stored orb and Earth
-- Summoning Horn's share to allies (RelicGimmickService/Earth) all land
-- here. Returns what was restored (0 when the bar cannot be read).
function DropService.RestoreOrb(
	_self: typeof(DropService),
	player: Player,
	dropType: string,
	multiplier: number
): number
	local fraction = ORB_RESTORE_FRACTIONS[dropType]
	if not fraction then
		return 0
	end
	if dropType == DropTypes.Health then
		local humanoid = player.Character and player.Character:FindFirstChildOfClass("Humanoid")
		if not humanoid then
			return 0
		end
		-- Leland the Lolturtle (2026-12-27): its holder's Health Orbs
		-- restore data.healthOrbBonus more, a banked or shared one too.
		local leland = RelicNames["Leland the Lolturtle"]
		if RelicService:GetSpecificRelicRegistry(player, leland) > 0 then
			local row = RelicData[leland]
			multiplier *= 1 + ((row and row.data and row.data.healthOrbBonus) or 1)
		end
		return PlayerStatsService:ApplyHealing(player, humanoid.MaxHealth * fraction * multiplier)
	end
	local arcaneData = ArcaneService:GetPlayerArcaneData(player)
	if not arcaneData then
		return 0 -- no arcane data yet: nothing to restore into
	end
	local maxMana = arcaneData.maxMana
	-- The race-only Mana from Orbs (Undead's Soul Siphon, RaceData), the
	-- receiver's own, on top of the shared multiplier.
	local manaOrbs = 1 + PlayerStatsService:GetGearStat(player, "ManaOrbPotency")
	local restored = maxMana * fraction * multiplier * manaOrbs
	ArcaneService:SetPlayerArcaneData(player, math.clamp(arcaneData.mana + restored, 0, maxMana), maxMana)
	-- Every Mana Orb restore shows, an ally's share from the Earth Summoning
	-- Horn included (a Health restore shows inside ApplyHealing).
	if restored > 0 then
		PlayerStatsService:PlayHealVFX(player, MANA_VFX_COLOR)
	end
	return restored
end

-- `isBoss` is the SCATTER RADIUS (Client/Components/Drop reads it as
-- IsBoss and throws the drop ±20 studs instead of ±8), not a tier flag.
--
-- `ownerId` makes the drop PRIVATE to one player: only they can see it
-- and only they can bank it. Omit it (as the mob death drops do) and the
-- drop stays SHARED — every player collects the full value once, which
-- is the game's normal party-loot behaviour.
--
-- (basePart, dropType, minDropRate, maxDropRate, minValue, maxValue,
-- isBoss, ownerId?, fromChest?)
DropService.OnDropRequested =
	Signal.new() :: Signal.Signal<BasePart, string, number, number, number, number, boolean, number?, boolean?>
-- (player, itemRarity, relicName, originalPosition, targetPosition, options?)
DropService.OnRelicDropRequested =
	Signal.new() :: Signal.Signal<Player, string, string, Vector3, Vector3, RelicDropOptions?>
-- (player, dropType, value)
DropService.OnDropCollected = Signal.new() :: Signal.Signal<Player, string, number>
-- (playerName, coinsValue)
DropService.OnCoinCollected = Signal.new() :: Signal.Signal<string, number>
-- (playerName, manaValue)
DropService.OnManaCollected = Signal.new() :: Signal.Signal<string, number>
-- (player, value?)
DropService.OnChestCoinsRequested = Signal.new() :: Signal.Signal<Player, number?>

-- The relic's sparkle (its RelicParticleAttachment) in its RARITY colour,
-- set on the server drop so every client sees it (2026-11-05): relics
-- moved between rarities kept their old colour in the place file. A
-- rarity not listed (Duo) keeps the model's own.
local RELIC_PARTICLE_COLORS: { [string]: Color3 } = {
	-- Common (2026-12-04): the plain tan of a Common name.
	[ItemRarity.Common] = Color3.fromRGB(212, 174, 136),
	[ItemRarity.Rare] = Color3.fromRGB(55, 98, 255),
	[ItemRarity.Epic] = Color3.fromRGB(81, 0, 255),
	[ItemRarity.Legendary] = Color3.fromRGB(255, 170, 0),
	-- Red (red again 2026-12-08; deep violet 2026-12-04..08).
	[ItemRarity.Cursed] = Color3.fromRGB(255, 0, 0),
}

local function tintRelicParticles(drop: Instance, relicName: string)
	local row = RelicData[relicName]
	local color = row and RELIC_PARTICLE_COLORS[row.rarity]
	local attachment = color and drop:FindFirstChild("RelicParticleAttachment", true)
	if not color or not attachment then
		return
	end
	local sequence = ColorSequence.new(color)
	for _, emitter in attachment:GetDescendants() do
		if emitter:IsA("ParticleEmitter") then
			emitter.Color = sequence
		end
	end
end

function DropService.Start(self: typeof(DropService))
	self.OnRelicDropRequested:Connect(
		function(
			player: Player,
			itemRarity: string,
			relicName: string,
			originalPosition: Vector3,
			targetPosition: Vector3,
			options: RelicDropOptions?
		)
			local character = player.Character

			if not character or not character.PrimaryPart then
				return
			end

			-- The shared resolver (getRelicModelTemplate, 2026-11-01): the
			-- Relics/<Tree>/<Rarity>/<Name> layout, then the old flat layout
			-- (the Skip offer's `Folder` rides in the rarity slot), then a
			-- search by name anywhere under Relics, so a model filed under
			-- an old rarity still drops. The drop needs a Model with a
			-- Handle (ScaleTo, the DropAttachment, the client component).
			local template = getRelicModelTemplate(relicName, itemRarity)
			if not template or not template:IsA("Model") or not template:FindFirstChild("Handle") then
				warn(
					"[DropService] No drop model for relic "
						.. tostring(relicName)
						.. " ("
						.. tostring(itemRarity)
						.. "): needs a Model with a Handle under GameAssets.Relics; found "
						.. (if template then template:GetFullName() .. " (" .. template.ClassName .. ")" else "nothing")
				)
				return
			end
			local drop = template:Clone()
			drop:ScaleTo(1.5)
			tintRelicParticles(drop, relicName)

			-- The pickup bursts are the clients' own CollectRelicVFX clones
			-- (Client/Components/Relic), not an attachment on the drop.

			local dropAttachment = ReplicatedStorage.GameAssets.Particles.DropAttachment:Clone()
			dropAttachment.Parent = drop:FindFirstChild("Handle")
			-- A target past a dungeon wall (a fan slot into a corner, a relic
			-- tossed at a wall) ricochets back into the room; the client flies
			-- the two-segment arc through BouncePosition.
			local landing, bounce = resolveArcLanding(originalPosition, targetPosition)
			drop:SetAttribute("TargetPosition", landing)
			if bounce then
				drop:SetAttribute(Attributes.BouncePosition, bounce)
			end
			local isPublic = options ~= nil and options.public == true
			if isPublic then
				-- No OwnerId at all: the owner lock and the fan-wide claim
				-- (client + server Relic components) both key off it. The
				-- ORIGINAL owner's name rides along instead, purely for the
				-- billboard's UserText — it grants nothing. RelicService supplies
				-- it and carries it across hand-offs, so a relic passed down a
				-- chain of players still reads its first owner. Falls back to the
				-- dropper for any caller that does not say.
				drop:SetAttribute(Attributes.PublicDrop, true)
				drop:SetAttribute(Attributes.DroppedByName, (options and options.originalOwnerName) or player.Name)
				drop:SetAttribute(Attributes.DroppedById, (options and options.originalOwnerId) or player.UserId)
			else
				drop:SetAttribute("OwnerId", player.UserId)
			end
			drop:AddTag(TagList.Relic)
			-- PivotTo, not PrimaryPart.CFrame, so MULTI-handle relics
			-- (e.g. Super Stomp Boots Full with Handle + Handle2) move
			-- as one unit. Setting PrimaryPart.CFrame only moves that
			-- one part — secondary handles stayed at their template
			-- world position, so only one boot appeared at the drop
			-- site and the other one was stranded at 0,0,0.
			drop:PivotTo(CFrame.new(originalPosition))
			if not isPublic then
				-- Owner-locked: spawned invisible, and only the owner's
				-- Relic component reveals it. Everyone else never sees it.
				privateDropVisibility.hide(drop)
			end
			-- Atomic: the client component needs the Handle and its attachments
			-- the moment the tagged Model streams in.
			drop.ModelStreamingMode = Enum.ModelStreamingMode.Atomic
			drop.Parent = workspace.IgnoreInstances.Drops
		end
	)

	self.OnDropRequested:Connect(
		function(
			basePart: BasePart,
			dropType: string,
			minDropRate: number,
			maxDropRate: number,
			minValue: number,
			maxValue: number,
			isBoss: boolean,
			ownerId: number?,
			fromChest: boolean?
		)
			-- Gems have no sink since the Merchant left (2026-10-31): the
			-- rows stay authored and pay Coins (see GEMS_ENABLED).
			local asMobCoins = dropType == DropTypes.Gems and not GEMS_ENABLED
			if asMobCoins then
				dropType = DropTypes.Coins
			end
			for _ = 1, math.random(minDropRate, maxDropRate) do
				GameClock.Wait(IS_BOSS_COIN_DROP_DELAY)

				local value = math.random(minValue or 1, maxValue or 1)
				if asMobCoins then
					-- No floor of 1 (2026-12-13): with the tier's scale under
					-- 1 (Easy 0.22, Normal 0.31, Hard 0.49) a floor paid every
					-- pickup at least 1 and Easy ran about double its
					-- `mobCoins`. A pickup worth 0 is simply not spawned, so
					-- the run averages exactly the target.
					value = scaleStochastic(value, mobCoinScale())
					if value <= 0 then
						continue
					end
				end
				local drop = game.ReplicatedStorage.GameAssets.Drops.Default:Clone()
				drop:SetAttribute(Attributes.IsBoss, isBoss or false)
				if asMobCoins then
					-- Stays until the next combat room, like a Gem did
					-- (Server/Components/Drop ROOM_BOUND_ATTRIBUTE).
					drop:SetAttribute("RoomBound", true)
				end
				if ownerId then
					-- Private drop: spawned invisible (below), revealed only by
					-- the owner's Drop component, and the server refuses anyone
					-- else's collect (Server/Components/Drop).
					drop:SetAttribute(Attributes.OwnerId, ownerId)
				end
				if fromChest then
					-- Chest loot pops out with a blip per coin; mob death loot
					-- stays silent (it would be constant).
					drop:SetAttribute("ChestDrop", true)
				end
				drop:SetAttribute(Attributes.DropValue, value)
				drop:SetAttribute(Attributes.DropType, dropType)
				drop:SetAttribute(Attributes.ImageId, DropData[dropType].image)

				-- Landing picked here (see COIN_SCATTER_STUDS); the client keeps
				-- its own Y offset on top, as before.
				local scatter = if isBoss then COIN_SCATTER_BOSS_STUDS else COIN_SCATTER_STUDS
				local target = basePart.Position
					+ Vector3.new(math.random(-scatter, scatter), 0, math.random(-scatter, scatter))
				local landing, bounce = resolveArcLanding(basePart.Position, target)
				drop:SetAttribute("TargetPosition", landing)
				if bounce then
					drop:SetAttribute(Attributes.BouncePosition, bounce)
				end
				drop.PrimaryPart.Position = basePart.Position
				if ownerId then
					privateDropVisibility.hide(drop)
				end
				-- Atomic: the client component needs the Handle and its attachments
				-- the moment the tagged Model streams in.
				drop.ModelStreamingMode = Enum.ModelStreamingMode.Atomic
				drop.Parent = workspace.IgnoreInstances.Drops
			end
		end
	)

	self.OnDropCollected:Connect(function(player: Player, dropType: string, value: number)
		if dropType == DropTypes.Gems then
			-- GEMS, the run currency (design call, 2026-10). Collector-side
			-- multipliers, at credit time so the bonus belongs to whoever
			-- picks it up and lands on the full instance value:
			--   * Pot Of Gold (+25% coins and Gems -- personal). Callback
			--     returns the BONUS fraction; relic bonuses sum into ONE
			--     multiplier (getRelicCoinBonus).
			--   * Dragon Lantern (Cursed): x3 Gems and Coins, both taxed on
			--     hit (DamageService). Callback returns the multiplier.
			--   * Greater Shrine "Fortune": Gems DROPS only, run-scoped.
			-- Before the bonuses, the TIER's MobCoinScale (DifficultyData):
			-- the rows are authored once, the scale lands the run on its
			-- tier's target. No dungeon scale: Gems are the run currency.
			value = math.round(
				scaleStochastic(value, mobCoinScale())
					* (1 + getRelicCoinBonus(player))
					* getDragonLanternMultiplier(player)
					* (1 + PlayerStatsService:GetGreaterShrineEffect(player, "Coin"))
			)
			RunEscrowService:AddGems(player, value)
			self.OnCoinCollected:Fire(player.Name, value)
		elseif dropType == DropTypes.Coins then
			-- COINS, permanent Gold: the miniboss / boss chests
			-- (EncounterChestService splits DifficultyData `chestCoins`) and,
			-- since 2026-11-01, every grunt (the Gem rows paid as Coins,
			-- already scaled to `mobCoins` at spawn). Bonuses:
			--   * Pot Of Gold (+25% Coins and Gems, getRelicCoinBonus).
			--   * Dragon Lantern (x3 Coins and Gems, taxed on hit).
			--   * Explorer armor enchantments: +3 / 5 / 7% per worn piece.
			--   * The dungeon's rewardScale (DungeonService.GetRewardScale:
			--     +50% per dungeon tier; the difficulty's take is already in
			--     the chest row).
			--   * Fortune gear lines (BonusStatData, 2026-11-02; Gold Find
			--     until 2026-11-01) and Moglin's Scavenger (RaceData, on
			--     the same key): Coins only, never Crystals.
			--   * Greater Shrine "Fortune" (+35% Coins Gain, run-scoped;
			--     2026-12-03, on Gem drops only until then).
			value = math.round(
				value
					* (1 + getRelicCoinBonus(player))
					* (1 + PlayerStatsService:GetGreaterShrineEffect(player, "Coin"))
					* getDragonLanternMultiplier(player)
					* ArmorEnchantmentService:GetCoinMultiplier(player)
					* (1 + PlayerStatsService:GetGearStat(player, "Fortune"))
					* difficultyMultiplier("gold")
			)
			-- Death economy: run coins go to the ESCROW, not the profile --
			-- banked on the walk out, lost on death / disconnect
			-- (RunEscrowService). Multipliers apply here at collect time so
			-- the escrowed number is already final.
			RunEscrowService:AddCoins(player, value)
			self.OnCoinCollected:Fire(player.Name, value)
		elseif dropType == DropTypes.ArcaneCrystals then
			-- Escrowed like coins: banked to the profile on clear
			-- (RunEscrowService.BankAll), half kept on death. Chests and
			-- veins; the dungeon's rewardScale, plus the race-only Crystal
			-- Find (Moglin's Scavenger, 2026-11-09) -- no relic or armor enchantment
			-- touches it, it is the spell currency (Arcane Chests) rather
			-- than an economy stat.
			local crystalFind = 1 + PlayerStatsService:GetGearStat(player, "CrystalFind")
			RunEscrowService:AddArcaneCrystals(
				player,
				math.round(value * difficultyMultiplier("crystals") * crystalFind)
			)
		elseif dropType == DropTypes.Mana then
			-- Earth Protection Orb's bank may take the orb instead: it floats
			-- into its slot, so no pickup flourish (2026-11-01).
			if self.OrbBankIntercept and self.OrbBankIntercept(player, dropType) then
				return
			end
			playOrbPickupVFX(player, dropType)

			-- Mana orbs restore 10% of the player's max mana (RestoreOrb), x
			-- Orb Potency and Golem's Hammer (OrbRestoreMultiplier).
			self:RestoreOrb(player, dropType, self:OrbRestoreMultiplier(player))
		elseif dropType == DropTypes.Health then
			-- Earth Protection Orb's bank may take the orb instead: it floats
			-- into its slot, so no pickup flourish (2026-11-01). Ahead of
			-- Teddy Trap on purpose: a banked orb is not consumed.
			if self.OrbBankIntercept and self.OrbBankIntercept(player, dropType) then
				return
			end

			-- Ahead of the humanoid guard below: you picked the orb up, so the
			-- flourish plays even in the edge case where the heal cannot.
			playOrbPickupVFX(player, dropType)

			-- Teddy Trap (Cursed): HEALTH ORBS no longer heal its owner — the
			-- orb is consumed (VFX played) and restores nothing. This is the
			-- relic's whole heal block; every other heal source works normally.
			if RelicService:GetSpecificRelicRegistry(player, RelicNames["Teddy Trap"]) > 0 then
				return
			end

			-- Health orbs restore 5% of the player's max health (RestoreOrb;
			-- healing amps such as Holiday Ham apply inside ApplyHealing,
			-- any-source, summed additively), x Orb Potency and Golem's
			-- Hammer (OrbRestoreMultiplier).
			--
			-- Regeneration Coil (2026-10-30): the orb heals its multiplier more,
			-- and every ally inside data.shareRadius gets the same heal, at
			-- the collector's multiplier.
			local coil = RelicService:GetRelicEffect(player, RelicNames["Regeneration Coil"]) or 1
			local multiplier = self:OrbRestoreMultiplier(player) * coil
			self:RestoreOrb(player, dropType, multiplier)
			if coil > 1 then
				local row = RelicData[RelicNames["Regeneration Coil"]]
				local radius = (row and row.data and row.data.shareRadius) or 20
				local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
				for _, ally in Players:GetPlayers() do
					local allyCharacter = ally.Character
					local allyRoot = allyCharacter and allyCharacter:FindFirstChild("HumanoidRootPart") :: BasePart?
					local allyHumanoid = allyCharacter and allyCharacter:FindFirstChildOfClass("Humanoid")
					if
						ally ~= player
						and root
						and allyRoot
						and allyHumanoid
						and allyHumanoid.Health > 0
						and (allyRoot.Position - root.Position).Magnitude <= radius
					then
						self:RestoreOrb(ally, dropType, multiplier)
					end
				end
			end
		elseif dropType == DropTypes.Relics then
			-- Relic drops are handled in the RelicService, so we just fire a signal here for any client-side effects
			self.OnDropCollected:Fire(player, dropType, value)
		end
	end)
end

return DropService
