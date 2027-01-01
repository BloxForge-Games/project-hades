--!strict
--[[
	Module: EventService.lua
	Description:
	Server authority for Event-room outcomes: the Sword in the Stone's
	pull rolls, the Cursed Shrine's bargain, and the Merchant's buy / sell
	economy. Dialogue itself runs entirely on the client (the same
	DialogueRegistry graphs NPCs use); the graphs call back into here for
	anything that costs health, moves coins, or grants relics — never
	trust the client with an outcome, only with a request.

	--- WIRING ---
	Rooms arrive from DungeonService.Signals.OnFloorReady (reached by name
	through Blitz.OptionalService; this module is never allowed to require
	DungeonService). Every Event room is recognised by its PREFAB NAME
	(SwordStone, MerchantShop, CursedShrine — the clone keeps it), and its
	interactables are wired here at runtime: NPC tag + DialogueGraph
	attribute, plus a server-side registry entry so a client can never hand
	us a model we didn't bless. The per-floor state is dropped on
	OnFloorTeardown, before the old room models are destroyed.

	--- PER-PLAYER, EVERYTHING ---
	Success state, merchant stock, and drops are all keyed per player.
	One player pulling the sword changes nothing for anyone else; drops
	spawn owner-locked (OwnerId), and the Relic component's claim-one rule
	(collect one -> all your offers despawn) applies unchanged.

	--- HEALTH COSTS ---
	Costs are RAW: no damage variance, no armor, no Slateskin, no Barrier
	absorption — a bargain's price cannot be mitigated away, or Earth
	builds would tank the Shrine for free. They CAN kill, through the same
	lethal clamp DamageService uses (health never hits 0 server-side;
	LifeService:LoseLife owns what death means).
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local RelicService = require(ServerScriptService.Services.RelicService)
local RelicOfferService = require(ServerScriptService.Services.RelicOfferService)
local DropService = require(ServerScriptService.Services.DropService)
local LifeService = require(ServerScriptService.Services.LifeService)
local TextIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.TextIndicatorService)
local RunEscrowService = require(ServerScriptService.Services.RunEscrowService)
local PlayerStatsService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerStatsService)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)
local DungeonNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Dungeon)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local RoomTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RoomTypes)
local ItemRarity = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ItemRarity)
local UnbindingData = require(ReplicatedStorage.Submodules.Core.Shared.Data.UnbindingData)
local RelicRollConfig = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicRollConfig)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local RelicSlotShopData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicSlotShopData)
local DropTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DropTypes)
local GreaterShrineData = require(ReplicatedStorage.Submodules.Core.Shared.Data.GreaterShrineData)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local rollItemRarity = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Rarity.rollItemRarity)
local Log = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Log)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)

-- DungeonService is never required here: consumers reach it through
-- Blitz.OptionalService at call time or its signals (the service graph runs
-- one way; see Docs/Architecture.md),
-- and only the Dungeons place mounts it, so every use asks Blitz for it
-- by name at call time (Blitz.OptionalService) and skips the work when it
-- is absent.

-- CoffinEventService requires this module at load, so this side reaches it
-- lazily: required on first use, once both modules exist.
local coffinEventServiceLazy: any = nil
local function getCoffinEventService(): any
	if coffinEventServiceLazy == nil then
		coffinEventServiceLazy = (require :: any)(ServerScriptService.Services.CoffinEventService)
	end
	return coffinEventServiceLazy
end

-- MemoryShrineService requires this module too: reached the same lazy way.
local memoryShrineServiceLazy: any = nil
local function getMemoryShrineService(): any
	if memoryShrineServiceLazy == nil then
		memoryShrineServiceLazy = (require :: any)(ServerScriptService.Services.MemoryShrineService)
	end
	return memoryShrineServiceLazy
end

-- WheelOfFortuneService requires this module too: reached the same lazy way.
local wheelOfFortuneServiceLazy: any = nil
local function getWheelOfFortuneService(): any
	if wheelOfFortuneServiceLazy == nil then
		wheelOfFortuneServiceLazy = (require :: any)(ServerScriptService.Services.WheelOfFortuneService)
	end
	return wheelOfFortuneServiceLazy
end

--[ Constants ]--

-- Sword in the Stone.
-- 0.20 -> 0.25 (2026-10-27).
local SWORD_PULL_SUCCESS_CHANCE = 0.25
-- A won pull deals this many Legendary cards; the player keeps one.
local SWORD_OFFER_COUNT = 3
local SWORD_PULL_HEALTH_FRACTION = 0.10

-- Cursed Shrine.
local SHRINE_HEALTH_FRACTION = 0.50
local SHRINE_CURSE_COUNT = 3

-- The green the Greater Blessing notification paints the blessing name in
-- (the reward green the rest of the HUD uses).
local GREATER_BLESSING_HIGHLIGHT_R = 126
local GREATER_BLESSING_HIGHLIGHT_G = 251
local GREATER_BLESSING_HIGHLIGHT_B = 69

-- Greater Shrine. An EVENT ROOM in the pool since 2026-11-13 (the
-- GreaterShrine prefab, its "Blessing Shrine" statue under
-- Interactables; it lived in the later floors' Start chunks while runs had
-- floors): pick ONE Greater Blessing per player, free, granted on the spot
-- and lasting the rest of the run. Spirit joins the fountain's Max-HP
-- pool; Power and Fortune have their own run-scoped pools in
-- PlayerStatsService. All three stack across floors.
--
-- No Healing or Mana Orbs (2026-11-13; they used to land when the
-- conversation ended): the blessing is the whole reward.

-- Healing Fountain. The benign event: both options are FREE, pick ONE per
-- player per fountain (Leave preserves the choice for a return visit).
-- Both options grow with the layer (2026-12-16, the user's call): enemy
-- damage and count rise each layer, so the heal and the coins do too.
-- Drink routes through PlayerStatsService:ApplyHealing, so Holiday Ham's
-- +50% healing applies — deliberate ("healing from any source"), unlike
-- event COSTS which are raw. Pray (2026-11-04; "Attune", +20% Max HP,
-- before it) pays FOUNTAIN_PRAY_COIN_SHARE_BY_LAYER of the coins a run of this
-- difficulty pays on average (DifficultyData.RunCoins), as Coin pickups
-- burst from the fountain that ONLY the player who prayed sees and can
-- collect (DropService's owner lock, as the pots' coins). The pickup
-- applies the dungeon's gold rewardScale and the coin bonuses on collect;
-- the amount shown on the option (FOUNTAIN_PRAY_COINS_ATTRIBUTE, stamped
-- on the fountain when the floor is wired) includes that scale.
-- Share of Maximum Health Drink restores, by layer (floor) 1 / 2 / 3.
local FOUNTAIN_HEAL_BY_LAYER = { 0.40, 0.50, 0.60 }
-- THE BLESSING SHRINE (2026-12-15, the user's call): the statue in the
-- Start room of floors 2 and 3 (the same "Blessing Shrine" model as the
-- Greater Shrine event's, which keeps its blessings). Pray once per player
-- per floor to restore this share of Maximum Health, OR to take the
-- fountain's Pray coins; no buff. It rides the fountain's calls
-- (IsFountainSpent / DrinkFromFountain / PrayAtFountain accept its kind).
local BLESSING_SHRINE_NAME = "Blessing Shrine"
local BLESSING_SHRINE_KIND = "BlessingShrine"
-- Its heal by layer; layer 1 has no shrine (the first entry is a
-- fallback). Above the fountain's: it is the rest stop after a boss.
local BLESSING_SHRINE_HEAL_BY_LAYER = { 0.50, 0.60, 0.75 }
-- The heal events: the kinds the fountain's two calls accept, and the
-- share of Maximum Health each restores per layer.
local HEAL_BY_KIND: { [string]: { number } } = {
	HealingFountain = FOUNTAIN_HEAL_BY_LAYER,
	[BLESSING_SHRINE_KIND] = BLESSING_SHRINE_HEAL_BY_LAYER,
}
-- Share of the difficulty's average run coins one Pray pays, by layer.
local FOUNTAIN_PRAY_COIN_SHARE_BY_LAYER = { 0.20, 0.30, 0.40 }
-- How many pickups the prayer's coins split into (fewer for a small sum).
local FOUNTAIN_PRAY_PICKUPS = 5
local FOUNTAIN_PRAY_COINS_ATTRIBUTE = "PrayCoins"
-- THE BLESSING SHRINE'S THIRD GIFT (2026-12-25, the user's call):
-- Meditate pays this share of the Arcane Crystals a run of this difficulty
-- pays from its chests (DifficultyData chestCrystals), by layer, as
-- Crystal pickups only the player who took it sees. The shrine alone; the
-- Healing Fountain keeps its two.
local SHRINE_CRYSTAL_SHARE_BY_LAYER = { 0.20, 0.30, 0.40 }
local SHRINE_CRYSTAL_PICKUPS = 4
local SHRINE_CRYSTALS_ATTRIBUTE = "PrayCrystals"
-- The heal's percent (a whole number), stamped beside PrayCoins for the
-- option text.
local FOUNTAIN_HEAL_PERCENT_ATTRIBUTE = "HealPercent"

-- This floor's entry of a per-layer table (clamped to its ends).
local function byLayer(values: { number }): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	local floor = if dungeonService then dungeonService:GetFloor() else 1
	return values[math.clamp(math.floor(floor or 1), 1, #values)]
end

-- Forge. How many offers the anvil fans out for one sacrificed relic.
-- Three, not one: a single random swap was a lateral trade with no
-- upside — the average outcome was a wash and every bit of the variance
-- was downside, because the relic being fed in was one the player chose.
-- A fan of three makes it a CHOICE, and claim-one keeps the price honest.
local FORGE_OFFER_COUNT = 3
-- The Forge's rarity ladder: a reforge never rolls below the sacrificed
-- relic's rung (_onReforgeRelic).
local FORGE_RARITY_RANK: { [string]: number } = {
	[ItemRarity.Common] = 0, -- 2026-12-04, with the Common relic tier
	[ItemRarity.Rare] = 1,
	[ItemRarity.Epic] = 2,
	[ItemRarity.Legendary] = 3,
}

-- Merchant.
local MERCHANT_STOCK_SIZE = 5
-- Each stock slot's rarity roll, independent per slot, no cap (design
-- call, 2026-10-30; before: 10% Legendary per slot capped at one, the
-- rest off the vending table with Legendary removed). ~23% of shops
-- carry a Legendary, ~23% a Duo, ~2% both. Only rarities with stock
-- left are weighed (see _stockForRoom).
-- 2026-12-04: Rare's 75 is 30 Common and 45 Rare (the Common relic tier).
local MERCHANT_RARITY_WEIGHTS: { [string]: number } = {
	[ItemRarity.Common] = 30,
	[ItemRarity.Rare] = 45,
	[ItemRarity.Epic] = 15,
	[ItemRarity.Legendary] = 5,
	[ItemRarity.Duo] = 5,
}
-- RELICS COST MAX HP OR MAX MANA (design call, 2026-11-13; Gems before,
-- retired with them): a share of the buyer's Max HP or Max Mana for the
-- rest of the run, by rarity, fixed so the stand reads the same
-- everywhere. Each stand rolls its stat (MERCHANT_CURRENCY_WEIGHTS: HP
-- more often). PlayerStatsService owns the pools (PayMaxStat) and never
-- lets a run pay past three quarters of either, so a buy that would is
-- refused.
local BUY_PRICES = {
	[ItemRarity.Common] = 0.10, -- 2026-12-04, with the Common relic tier
	[ItemRarity.Rare] = 0.15,
	[ItemRarity.Epic] = 0.20,
	[ItemRarity.Legendary] = 0.25,
	[ItemRarity.Duo] = 0.25,
	-- No Cursed row: the shop never stocks or buys them.
}
local TOO_WEAK_COLOR = Color3.fromRGB(255, 92, 92)
-- Which max stat a stand's relic costs, rolled per stand.
local MERCHANT_CURRENCY_WEIGHTS: { { stat: string, weight: number } } = {
	{ stat = "Health", weight = 70 },
	{ stat = "Mana", weight = 30 },
}
-- The refusal when a price would take the stat past the cap.
local CANNOT_PAY_TEXT: { [string]: string } = {
	Health = "Too weak to pay!",
	Mana = "Not enough Mana to pay!",
}
-- The stat's name on receipts.
local STAT_LABEL: { [string]: string } = {
	Health = "Max HP",
	Mana = "Max Mana",
}

local function rollMerchantCurrency(): string
	local total = 0
	for _, entry in MERCHANT_CURRENCY_WEIGHTS do
		total += entry.weight
	end
	local roll = math.random() * total
	for _, entry in MERCHANT_CURRENCY_WEIGHTS do
		roll -= entry.weight
		if roll <= 0 then
			return entry.stat
		end
	end
	return "Health"
end

-- A relic's price, as a share of Max HP.
local function relicBuyPrice(rarity: string): number?
	return BUY_PRICES[rarity]
end

-- "15%" for 0.15.
local function percentText(fraction: number): string
	return string.format("%d%%", math.round(fraction * 100))
end

-- How far from the event model a client request is still honoured. Loose
-- on purpose — the dialogue leash already keeps players close; this only
-- has to stop cross-map exploitation.
local INTERACT_RANGE = 30

-- Drop fan for the sword / shrine payouts, in the model's local space:
-- left flank, center, right flank.
local DROP_OFFSETS = {
	Vector3.new(-5, 0, 6),
	Vector3.new(0, 0, 8),
	Vector3.new(5, 0, 6),
}
-- Which DROP_OFFSETS slots a fan of N drops uses, so ANY count stays
-- centered on the model: one relic lands dead-center (the sword's single
-- Legendary used to take slot 1 and pop out on the LEFT), two flank, three
-- fill the whole fan. Counts past 3 wrap through the full fan like before.
local DROP_SLOT_ORDER: { [number]: { number } } = {
	[1] = { 2 },
	[2] = { 1, 3 },
	[3] = { 1, 2, 3 },
}
-- Fan targets are snapped to the floor with a downward ray (see
-- _spawnRelicFan): cast from this far above each offset point, this
-- far down. Generous on both ends — the sword's PrimaryPart rides
-- high on its stone.
local DROP_GROUND_RAY_UP = 8
local DROP_GROUND_RAY_DOWN = 100
-- The pick-one hands (RelicOfferService) dealt as cards on the player's
-- screen: the source label under the cards' title.
local OFFER_SOURCE_FORGE = "Forge"
local OFFER_SOURCE_SHRINE = "Shrine"
local OFFER_SOURCE_SWORD = "Sword"

-- The vending machine's dispense sting. It is authored as a child of the
-- machine's PrimaryPart (Server/Components/RelicMachine plays it once per
-- relic it spits out), so an event fan — which has no machine — borrows
-- it from the template. Everything ELSE about the two presentations is
-- already identical: both go through DropService.OnRelicDropRequested,
-- so the bezier arc, the DropAttachment trail and the landing burst all
-- come from the same client Relic component. This sound was the only
-- piece that lived on the machine itself.
local DROP_POP_SOUND_PATH = { "VendingMachines", "Default" }
local DROP_POP_SOUND_NAME = "Pop"

local NOT_ENOUGH_COINS_COLOR = Color3.fromRGB(255, 92, 92)
-- A refusal pop (the stone with nothing to give), the vending red.
local REFUSAL_COLOR = Color3.fromRGB(250, 70, 70)

--[ Service ]--

local EventService = {
	Name = "EventService",
	Dependencies = {
		RelicService,
		RelicOfferService,
		DropService,
		LifeService,
		TextIndicatorService,
		RunEscrowService,
		PlayerStatsService,
		UserNotificationService,
	} :: { any },

	-- [model] = { kind = "SwordStone" | "CursedShrine" | "MerchantShop", room = room }
	-- Only models wired at generation are honoured by any client call.
	_eventModels = {},

	-- [userId] = { [model] = true } — per-player completion latches.
	_swordDone = {},
	_shrineDone = {},
	_fountainDone = {},
	-- [userId][statueModel] = true once that player took a blessing.
	_greaterShrineDone = {},
	-- [userId][blessingId] = true once taken. RUN-scoped: deliberately
	-- NOT cleared with the per-floor state below, because exclusion is
	-- what stops a run seeing the same blessing twice.
	_greaterShrineTaken = {},
	-- [userId][statueModel] = { blessingId, ... } rolled once and kept,
	-- so walking away and returning cannot re-roll for a better offer.
	_greaterShrineOffers = {} :: { [number]: { [Instance]: { string } } },
	-- [userId][statueModel] = true while this player's Healing Orbs are
	-- owed, until the close path drops them (DropGreaterShrineOrbs).
	-- Separate from _greaterShrineDone so the orbs land exactly once.
	_greaterShrinePending = {},
	_forgeDone = {},
	-- [userId][shrine model] = true once that player unbound a relic there.
	_unbindDone = {},

	-- [userId] = { model = Model, relics = { string }, offer = boolean?,
	--              source = string? } — a WON sword pull, an accepted
	-- shrine bargain or a reforge, whose reward is DEFERRED until the
	-- conversation ends; the close-path MarkEventInteracted releases it.
	-- Costs always land immediately — only the REWARD waits for the bars
	-- to come down. `offer` = a pick-one hand dealt as cards on the
	-- player's screen (RelicOfferService); otherwise a physical fan.
	_pendingRelicFans = {},

	-- [userId] = { [roomId] = { { relicName, price, sold } } }
	_merchantStock = {},

	-- [roomId] = { merchant = Model?, room = room, slotCFrames = { [index] = CFrame },
	--              slotUpgradeCFrame = CFrame? }
	-- Captured AT GENERATION, server-side — the server sees the whole
	-- floor, so pedestal positions never depend on what has streamed to
	-- any client. GetMerchantStalls serves these with the stock so a
	-- client can render every stand the moment generation lands.
	-- slotUpgradeCFrame is the Relic Slot stand (Interactables.RelicSlot,
	-- RelicSlotShopData), nil when the prefab has none.
	_merchantRooms = {},

	-- [roomId] = true once the room BEFORE the shop has STARTED (its
	-- combat wave spawned, or its encounter began). Stock is neither
	-- ROLLED nor SERVED before this — rolling late keeps the unowned
	-- filter honest: everything claimed on the approach is registered
	-- before the shelves exist.
	-- [userId] = { [roomId] = true }: which shops each player has walked
	-- into (and so may see / buy from). Per player — see _unlockMerchantRoom.
	_merchantUnlocked = {},

	-- [roomId] = { [userId] = true } — who has interacted with each
	-- Event room. Drives the event exit door's early-open (DungeonService
	-- polls it during the hold). "Interacted" per event: SwordStone /
	-- CursedShrine = finished a conversation; MerchantShop = chose
	-- "I'm ready to continue".
	_interactions = {},

	-- (player, roomId): `player` has just been counted as done with the
	-- Event room `roomId` (2026-11-19; EventGuideService turns their guide
	-- path from the event to the exit gate on it).
	OnInteracted = Signal.new(),
}

--[ Private ]--

-- The vending machine's Pop, cloned onto `part` and played once. Server-
-- side clone so it is spatial and replicates on its own, exactly as the
-- machine's own does.
local function playDropPop(part: BasePart?)
	if not part then
		return
	end
	local node: Instance? = ReplicatedStorage.GameAssets
	for _, childName in DROP_POP_SOUND_PATH do
		node = node and node:FindFirstChild(childName)
	end
	local machinePrimary = if node and node:IsA("Model") then node.PrimaryPart else nil
	local template = machinePrimary and machinePrimary:FindFirstChild(DROP_POP_SOUND_NAME)
	if not template or not template:IsA("Sound") then
		warn("[EventService] Missing the vending machine's " .. DROP_POP_SOUND_NAME .. " sound")
		return
	end
	local clone = template:Clone()
	clone.Parent = part
	clone:Play()
	GameClock.Debris(clone, 3)
end

-- One-shot UI-feedback sound at a character's HRP (server-side clone
-- — spatial, replicates on its own). GameAssets.Sounds.<soundName>.
-- Where a shop stand's display floats: the authored attachment if there
-- is one, else 3 studs above the part / pivot.
local function standCFrame(pedestal: Instance): CFrame
	local attachment = pedestal:FindFirstChildWhichIsA("Attachment", true)
	if attachment then
		return attachment.WorldCFrame
	elseif pedestal:IsA("BasePart") then
		return pedestal.CFrame * CFrame.new(0, 3, 0)
	end
	return (pedestal :: Model):GetPivot() * CFrame.new(0, 3, 0)
end

local function playFeedbackSound(hrp: BasePart?, soundName: string)
	if not hrp then
		return
	end
	local sounds = ReplicatedStorage.GameAssets:FindFirstChild("Sounds")
	local template = sounds and sounds:FindFirstChild(soundName)
	if not template then
		warn("[EventService] Missing GameAssets.Sounds." .. soundName)
		return
	end
	local clone = template:Clone()
	clone.Parent = hrp
	clone:Play()
	GameClock.Debris(clone, 3)
end

-- Raw, unmitigable health cost with DamageService's lethal clamp: health
-- never reaches 0 directly — LifeService:LoseLife decides whether the
-- player has a life to burn or enters the death state. Returns "dead"
-- when the cost was lethal, "ok" otherwise.
-- The relic-cap refusal (2026-11-24, as before 2026-11-12) for an event
-- that would hand over a relic: the vending machine's red pop and Error
-- sound. The client already refuses to open these conversations (graph
-- CanStart); this is the server's backstop, so a capped player never
-- pays a cost for nothing.
local function atRelicCap(player: Player): boolean
	return RelicService:IsAtRelicCap(player)
end

local function refuseAtRelicCap(player: Player)
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	if TextIndicatorService and hrp and hrp:IsA("BasePart") then
		TextIndicatorService:ShowIndicator(
			player,
			hrp,
			("Relics full (%d): free a slot at a Shrine of Unbinding"):format(RelicService:GetRelicSlots(player)),
			REFUSAL_COLOR,
			true
		)
	end
	playFeedbackSound(if hrp and hrp:IsA("BasePart") then hrp else nil, "Error")
end

-- The Sword with no Legendary to give this player (none unlocked and
-- unheld, 2026-11-06): nothing paid, the stone stays for later.
local function refuseNoLegendary(player: Player)
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	if TextIndicatorService and hrp and hrp:IsA("BasePart") then
		TextIndicatorService:ShowIndicator(player, hrp, "The stone holds nothing for you yet", REFUSAL_COLOR, true)
	end
	playFeedbackSound(if hrp and hrp:IsA("BasePart") then hrp else nil, "Error")
end

function EventService._applyHealthCost(_self: typeof(EventService), player: Player, fraction: number): string
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 then
		return "dead"
	end

	local cost = math.round(humanoid.MaxHealth * fraction)
	if humanoid.Health - cost < 1 then
		humanoid.Health = 1
		if LifeService then
			LifeService:LoseLife(player)
		end
		return "dead"
	end

	humanoid.Health -= cost
	return "ok"
end

-- Validates one client request against the wiring registry: the model
-- must be one we blessed, of the expected kind, and the player must be
-- physically near it.
function EventService._validate(self: typeof(EventService), player: Player, model: Instance?, kind: string): boolean
	if typeof(model) ~= "Instance" then
		return false
	end
	local entry = self._eventModels[model]
	if not entry or entry.kind ~= kind then
		return false
	end

	local hrp = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
	local anchor = model:IsA("Model") and model.PrimaryPart or model:FindFirstChildWhichIsA("BasePart", true)
	if not hrp or not anchor then
		return false
	end
	return (hrp.Position - anchor.Position).Magnitude <= INTERACT_RANGE
end

-- Uniformly random unowned relic names of `rarity` (no weights).
-- `ignoreGates` skips the C/C2 usability filter — the Cursed Shrine
-- deals whatever fate it likes (all Cursed are NC today, so this is
-- future-proofing more than behavior); the Sword's payout stays
-- usable-only.
function EventService._rollUsableRelics(
	_self: typeof(EventService),
	player: Player,
	rarity: string,
	count: number,
	ignoreGates: boolean?
): { string }
	local granted = if ignoreGates then nil else RelicService:GetGrantedMechanics(player)
	local candidates = {}
	for relicName, data in RelicData do
		if
			data.rarity == rarity
			and not data.retired
			and RelicService:GetSpecificRelicRegistry(player, relicName) == 0
			-- Locked relics never deal, gates ignored or not (2026-11-06).
			and RelicService:IsRelicUnlocked(player, relicName)
			and (ignoreGates or RelicService:IsRelicRollEligible(relicName, granted :: any, player))
		then
			table.insert(candidates, relicName)
		end
	end
	for index = #candidates, 2, -1 do
		local swap = math.random(1, index)
		candidates[index], candidates[swap] = candidates[swap], candidates[index]
	end
	local picked = {}
	for index = 1, math.min(count, #candidates) do
		picked[index] = candidates[index]
	end
	return picked
end

-- Spawns `relicNames` as owner-locked physical drops fanned in front of
-- `sourceModel`. Claim-one comes free: collecting any of a player's
-- offers despawns the rest (Relic component rule).
-- `inFront` mirrors the fan onto the model's LOOKVECTOR side. DROP_OFFSETS
-- are authored on +Z, and Roblox faces —Z, so the default fan lands
-- BEHIND the source — which is invisible on the Sword and the Shrine
-- (static props whose facing is arbitrary) but wrong on the Forge, whose
-- Mechaforger is a character the player is standing in front of.
-- `staggerSeconds` pops the fan one relic at a time, RIGHT TO LEFT,
-- instead of all at once — a three-relic payout reads as the source
-- dealing them out rather than one pile appearing. Nil / 0 keeps the
-- simultaneous fan.
function EventService._spawnRelicFan(
	_self: typeof(EventService),
	player: Player,
	sourceModel: Model,
	relicNames: { string },
	inFront: boolean?,
	staggerSeconds: number?
)
	local primary = sourceModel.PrimaryPart or sourceModel:FindFirstChildWhichIsA("BasePart", true)
	if not primary or not DropService then
		return
	end
	local origin = primary.Position

	-- Shown to the player: the relic cards' NEW / UNCOLLECTED badges and the
	-- Codex read it (RelicUnlockService, 2026-11-06).
	local unlocks = Blitz.OptionalService("RelicUnlockService")
	if unlocks then
		unlocks:RecordSeen(player, relicNames)
	end

	-- TargetPosition is a FLOOR-LEVEL contract (the vending machine
	-- drops at its base; the client bob adds the hover). The offsets
	-- above are relative to the interactable's PrimaryPart, which sits
	-- well OFF the floor — the sword atop its stone, the shrine on its
	-- mound — so each target is rayed down to the actual ground.
	-- Characters and the drop/spell folders are excluded so a player
	-- standing in the fan doesn't catch a relic on their head.
	local rayParams = RaycastParams.new()
	rayParams.FilterType = Enum.RaycastFilterType.Exclude
	local excluded: { Instance } = { sourceModel }
	local ignoreFolder = workspace:FindFirstChild("IgnoreInstances")
	if ignoreFolder then
		table.insert(excluded, ignoreFolder)
	end
	for _, other in game:GetService("Players"):GetPlayers() do
		if other.Character then
			table.insert(excluded, other.Character)
		end
	end
	rayParams.FilterDescendantsInstances = excluded

	-- Resolve every landing spot BEFORE anything is fired. A staggered fan
	-- yields between drops, and resolving inside that loop would let the
	-- world move (a gate opening, a player walking through) between one
	-- relic's ray and the next — the fan's shape has to be decided in a
	-- single frame even when it is dealt out over several.
	local slotOrder = DROP_SLOT_ORDER[#relicNames]
	local drops = {}
	for index, relicName in relicNames do
		local slot = if slotOrder then slotOrder[index] else ((index - 1) % #DROP_OFFSETS) + 1
		local offset = DROP_OFFSETS[slot]
		if inFront then
			offset = Vector3.new(offset.X, offset.Y, -offset.Z)
		end
		local target = (primary.CFrame * CFrame.new(offset)).Position
		local hit = workspace:Raycast(
			target + Vector3.new(0, DROP_GROUND_RAY_UP, 0),
			Vector3.new(0, -DROP_GROUND_RAY_DOWN, 0),
			rayParams
		)
		if hit then
			target = hit.Position
		end
		table.insert(drops, { relicName = relicName, target = target, slot = slot })
	end

	local function fire(drop)
		-- One Pop PER RELIC, matching the machine's cadence: it plays the
		-- same sting once for every relic it dispenses, so a staggered fan
		-- of three pops three times rather than once.
		playDropPop(primary)
		DropService.OnRelicDropRequested:Fire(
			player,
			RelicData[drop.relicName].rarity,
			drop.relicName,
			origin,
			drop.target
		)
	end

	if not staggerSeconds or staggerSeconds <= 0 then
		for _, drop in drops do
			fire(drop)
		end
		return
	end

	-- RIGHT TO LEFT. DROP_OFFSETS run left (slot 1) → centre (2) →
	-- right (3), so descending slot order deals from the right of the fan
	-- inward. Spawned so the caller (a dialogue-close handler) is not held
	-- for the length of the deal.
	table.sort(drops, function(a, b)
		return a.slot > b.slot
	end)
	task.spawn(function()
		for index, drop in drops do
			if index > 1 then
				task.wait(staggerSeconds)
			end
			fire(drop)
		end
	end)
end

-- Wires ONE Event room: its interactable gets its NPC tag + DialogueGraph
-- and lands in the validation registry; the rooms with their own service
-- register there. Prefab NAME is the event identity. Returns how many
-- interactables it wired (0 for a room that is not an Event). Public for
-- the /event debug command, which wires a room it places mid-floor.
function EventService.WireEventRoom(self: typeof(EventService), room: any): number
	if room.roomType ~= RoomTypes.Event or not room.model then
		return 0
	end
	local wired = 0

	-- Placed rooms are RENAMED (Room_<id>_Event), so the prefab
	-- identity rides the PrefabName attribute DungeonService stamps at
	-- placement. The raw name is only a fallback for hand-placed rooms.
	local eventKind = room.model:GetAttribute("PrefabName") or room.model.Name
	local interactablesFolder = room.model:FindFirstChild("Interactables")

	if eventKind == "SwordStone" then
		local sword = interactablesFolder and interactablesFolder:FindFirstChildWhichIsA("Model")
		if sword then
			sword:SetAttribute("DialogueGraph", "SwordStone")
			CollectionService:AddTag(sword, TagList.NPC)
			self._eventModels[sword] = { kind = "SwordStone", room = room }
			wired += 1
		else
			warn("[EventService] SwordStone room has no Interactables model — event not wired")
		end
	elseif eventKind == "CursedShrine" then
		local shrine = interactablesFolder and interactablesFolder:FindFirstChildWhichIsA("Model")
		if shrine then
			shrine:SetAttribute("DialogueGraph", "CursedShrine")
			CollectionService:AddTag(shrine, TagList.NPC)
			self._eventModels[shrine] = { kind = "CursedShrine", room = room }
			wired += 1
		else
			warn("[EventService] CursedShrine room has no Interactables model — event not wired")
		end
	elseif eventKind == "ShrineOfUnbinding" then
		-- The Shrine of Unbinding (2026-12-14): a prop under Interactables,
		-- like the Cursed Shrine.
		local shrine = interactablesFolder and interactablesFolder:FindFirstChildWhichIsA("Model")
		if shrine then
			shrine:SetAttribute("DialogueGraph", "ShrineOfUnbinding")
			CollectionService:AddTag(shrine, TagList.NPC)
			self._eventModels[shrine] = { kind = "ShrineOfUnbinding", room = room }
			wired += 1
		else
			warn("[EventService] ShrineOfUnbinding room has no Interactables model — shrine not wired")
		end
	elseif eventKind == "HealingFountain" then
		-- Accepts the singular folder name too — the fountain prefab
		-- was authored with "Interactable" before the convention
		-- settled on "Interactables".
		local folder = interactablesFolder or room.model:FindFirstChild("Interactable")
		local fountain = folder and folder:FindFirstChildWhichIsA("Model")
		if fountain then
			fountain:SetAttribute("DialogueGraph", "HealingFountain")
			local dungeonService = Blitz.OptionalService("DungeonService")
			local goldScale = if dungeonService then dungeonService:GetRewardScale("gold") else 1
			fountain:SetAttribute(FOUNTAIN_PRAY_COINS_ATTRIBUTE, math.round(self:_fountainPrayCoins() * goldScale))
			fountain:SetAttribute(FOUNTAIN_HEAL_PERCENT_ATTRIBUTE, math.round(byLayer(FOUNTAIN_HEAL_BY_LAYER) * 100))
			CollectionService:AddTag(fountain, TagList.NPC)
			self._eventModels[fountain] = { kind = "HealingFountain", room = room }
			wired += 1
		else
			warn("[EventService] HealingFountain room has no Interactables model — event not wired")
		end
	elseif eventKind == "GreaterShrine" then
		-- The Greater Shrine's statue, a prop under Interactables like the
		-- Cursed Shrine's. The dialogue billboard adorns its PrimaryPart.
		local statue = interactablesFolder and interactablesFolder:FindFirstChildWhichIsA("Model")
		if statue then
			if not statue.PrimaryPart then
				warn("[EventService] Greater Shrine statue has no PrimaryPart; the dialogue box will not sit on it")
			end
			statue:SetAttribute("DialogueGraph", "GreaterShrine")
			CollectionService:AddTag(statue, TagList.NPC)
			self._eventModels[statue] = { kind = "GreaterShrine", room = room }
			wired += 1
		else
			warn("[EventService] GreaterShrine room has no Interactables model — event not wired")
		end
	elseif eventKind == "MemoryShrine" then
		-- A board of pairs each: MemoryShrineService runs the room.
		if getMemoryShrineService() then
			getMemoryShrineService():RegisterRoom(room)
			wired += 1
		end
	elseif eventKind == "WheelOfFortune" then
		-- One spin for the whole party: WheelOfFortuneService runs the room.
		if getWheelOfFortuneService() then
			getWheelOfFortuneService():RegisterRoom(room)
			wired += 1
		end
	elseif eventKind == "CoffinEvent" then
		-- The Laughing Coffin: a prop under Interactables, like the
		-- shrine. CoffinEventService runs the challenge itself; this only
		-- makes the coffin a dialogue target and a validated event model.
		local coffin = interactablesFolder and interactablesFolder:FindFirstChildWhichIsA("Model")
		if coffin then
			coffin:SetAttribute("DialogueGraph", "CoffinEvent")
			CollectionService:AddTag(coffin, TagList.NPC)
			self._eventModels[coffin] = { kind = "CoffinEvent", room = room }
			if getCoffinEventService() then
				getCoffinEventService():RegisterRoom(room, coffin)
			end
			wired += 1
		else
			warn("[EventService] CoffinEvent room has no Interactables model — coffin not wired")
		end
	elseif eventKind == "Forge" then
		-- The Mechaforger lives under NPCs (merchant-shaped prefab), not
		-- Interactables — it is a character, not a prop.
		local npcFolder = room.model:FindFirstChild("NPCs")
		local forge = npcFolder and npcFolder:FindFirstChildWhichIsA("Model")
		if forge then
			forge:SetAttribute("DialogueGraph", "Forge")
			CollectionService:AddTag(forge, TagList.NPC)
			self._eventModels[forge] = { kind = "Forge", room = room }
			wired += 1
		else
			warn("[EventService] Forge room has no NPCs model — blacksmith not wired")
		end
	elseif eventKind == "MerchantShop" then
		local npcFolder = room.model:FindFirstChild("NPCs")
		local merchant = npcFolder and npcFolder:FindFirstChildWhichIsA("Model")
		if merchant then
			merchant:SetAttribute("DialogueGraph", "SpiresMerchant")
			CollectionService:AddTag(merchant, TagList.NPC)
			self._eventModels[merchant] = { kind = "MerchantShop", room = room }
			wired += 1
		else
			warn("[EventService] MerchantShop room has no NPCs model — merchant not wired")
		end
		-- Stalls are a GENERATION product: capture each pedestal's world
		-- CFrame (attachment if authored, else above the part) HERE, on
		-- the server, where streaming can't hide anything. The tag still
		-- goes on for the client's PROMPT wiring; the display no longer
		-- waits on it. Stock itself stays lazy per player (cached roll).
		-- The un-numbered RelicSlot pedestal is the Relic SLOT stand
		-- (RelicSlotShopData): its own tag, its own CFrame, no stock.
		local slotCFrames = {}
		local slotUpgradeCFrame: CFrame? = nil
		if interactablesFolder then
			for _, pedestal in interactablesFolder:GetChildren() do
				if not (pedestal:IsA("Model") or pedestal:IsA("BasePart")) then
					continue
				end
				local slotIndex = tonumber(string.match(pedestal.Name, "%d+$"))
				if slotIndex then
					CollectionService:AddTag(pedestal, TagList.MerchantPedestal)
					slotCFrames[slotIndex] = standCFrame(pedestal)
				elseif pedestal.Name == RelicSlotShopData.PedestalName then
					-- The Relic Slot stand retired (2026-10-31; the
					-- relic cap comes from the tier), so the stand is
					-- removed from the room rather than tagged.
					pedestal:Destroy()
				end
			end
		end
		self._merchantRooms[room.id] = {
			merchant = merchant,
			room = room,
			slotCFrames = slotCFrames,
			slotUpgradeCFrame = slotUpgradeCFrame,
		}
	end
	return wired
end

-- Runtime wiring for one generated dungeon: every Event room
-- (WireEventRoom).
function EventService._wireDungeon(self: typeof(EventService), dungeon)
	local wired = 0
	for _, room in dungeon.roomsById do
		wired += self:WireEventRoom(room)
	end
	-- The Start room's Blessing Shrine (floors 2 and 3 carry one).
	local startModel = dungeon.startModel
	local interactables = startModel and startModel:FindFirstChild("Interactables")
	local shrine = interactables and interactables:FindFirstChild(BLESSING_SHRINE_NAME)
	if shrine and shrine:IsA("Model") then
		shrine:SetAttribute("DialogueGraph", BLESSING_SHRINE_KIND)
		-- Its coins option pays what the fountain's Pray does (2026-12-15).
		local dungeonService = Blitz.OptionalService("DungeonService")
		local goldScale = if dungeonService then dungeonService:GetRewardScale("gold") else 1
		local prayCoins: number = math.round(EventService:_fountainPrayCoins() * goldScale)
		shrine:SetAttribute(FOUNTAIN_PRAY_COINS_ATTRIBUTE, prayCoins)
		local crystalScale = if dungeonService then dungeonService:GetRewardScale("crystals") else 1
		shrine:SetAttribute(SHRINE_CRYSTALS_ATTRIBUTE, math.round(EventService:_shrineCrystals() * crystalScale))
		shrine:SetAttribute(FOUNTAIN_HEAL_PERCENT_ATTRIBUTE, math.round(byLayer(BLESSING_SHRINE_HEAL_BY_LAYER) * 100))
		CollectionService:AddTag(shrine, TagList.NPC)
		-- No room of its own: the Start room is not an Event room, so it
		-- counts for no event's interactions (_onMarkEventInteracted).
		self._eventModels[shrine] = { kind = BLESSING_SHRINE_KIND, room = { id = 0, model = startModel } }
		wired += 1
	end
	-- Loud on purpose: if this reads 0 on a floor that placed Event
	-- rooms, the wiring is what broke — check the prefab structure
	-- (Interactables / NPCs folders) against the warns above.
	Log.debug(("[EventService] Wired %d event interactable(s) this floor"):format(wired))
end

-- Registers a model a room's own service wires (the Wheel of Fortune's
-- clown, 2026-11-13) as an event model of `kind`, so its dialogue's
-- MarkEventInteracted counts for the room like any event's.
function EventService.RegisterEventModel(self: typeof(EventService), model: Instance, kind: string, room: any)
	self._eventModels[model] = { kind = kind, room = room }
end

-- The model a player walks up to in Event room `roomId` (the shrine, the
-- NPC, the clown) and the event's kind, or nil for a room with none
-- wired. EventGuideService points the guide path at it.
function EventService.GetEventModel(self: typeof(EventService), roomId: number): (Instance?, string?)
	for model, entry in self._eventModels do
		if entry.room and entry.room.id == roomId and model.Parent then
			return model, entry.kind
		end
	end
	return nil, nil
end

-- DungeonService polls this during the event exit-door hold.
function EventService.GetEventInteractions(self: typeof(EventService), roomId: number): { [number]: boolean }
	return self._interactions[roomId] or {}
end

-- Server-side mark (CoffinEventService's decline): the same registry the
-- client method writes, without the proximity check — the caller has
-- already validated the request against its own model.
function EventService.MarkInteracted(self: typeof(EventService), player: Player, roomId: number)
	self._interactions[roomId] = self._interactions[roomId] or {}
	self._interactions[roomId][player.UserId] = true
	self.OnInteracted:Fire(player, roomId)
end

-- "<Name> wishes to continue." to the whole party — the Merchant's leave
-- option and the Coffin's decline both announce it, so nobody waits on
-- a teammate who has already voted with their feet.
function EventService.NotifyWishesToContinue(_self: typeof(EventService), player: Player)
	if not UserNotificationService then
		return
	end
	UserNotificationService:RequestAllNotification({
		titleText = "Skip Event Requested",
		titleTextFont = Enum.Font.SourceSansBold,
		titleTextColor3 = NotificationColors.Event,
		titleTextTransparency = 0,

		text = ("%s voted to skip."):format(player.Name),
		textFont = Enum.Font.SourceSansBold,
		textColor3 = Color3.fromRGB(255, 255, 255),
		textTransparency = 0,
	})
end

--[ Client API ]--

-- The client reports "this player is done with this event" — a
-- finished Sword/Shrine conversation, or the Merchant's ready option.
-- Registry + proximity validated; the worst a spoof achieves is
-- removing the SPOOFER's own contribution to the party's wait.
-- DungeonNetwork.MarkEventInteracted handler (was a client-callable method).
function EventService._onMarkEventInteracted(_self: typeof(EventService), player: Player, model: Instance?)
	if typeof(model) ~= "Instance" then
		return
	end
	local entry = EventService._eventModels[model]
	if not entry or not EventService:_validate(player, model, entry.kind) then
		return
	end
	-- The Start room's Blessing Shrine is no event room's.
	if entry.kind == BLESSING_SHRINE_KIND then
		return
	end
	local roomId = entry.room.id
	EventService._interactions[roomId] = EventService._interactions[roomId] or {}
	EventService._interactions[roomId][player.UserId] = true
	EventService.OnInteracted:Fire(player, roomId)

	-- The Merchant's "I want to leave" is an explicit vote — tell the party.
	if entry.kind == "MerchantShop" then
		EventService:NotifyWishesToContinue(player)
	end

	-- A WON sword pull, an accepted shrine bargain or a reforge queued
	-- its reward for this moment — the conversation is over, pay out.
	-- The pick-one hands (Sword, Shrine, Forge) are dealt as cards on the
	-- player's screen.
	local pending = EventService._pendingRelicFans[player.UserId]
	if pending and pending.model == model then
		EventService._pendingRelicFans[player.UserId] = nil
		if pending.offer then
			RelicOfferService:Offer(player, pending.relics, pending.source)
		else
			EventService:_spawnRelicFan(player, pending.model, pending.relics, pending.inFront, pending.stagger)
		end
	end
end

-- One pull attempt. Pays the health cost FIRST (it can kill — the stone
-- takes its price either way), then rolls. Returns:
--   "success" — a hand of Legendary cards QUEUED (dealt when the
--               conversation ends),
--               event done for this player
--   "fail"    — cost paid, sword didn't budge
--   "dead"    — the cost was lethal
--   "done"    — this player already pulled it out
--   "invalid" — bad model / too far / unknown
-- DungeonNetwork.AttemptSwordPull handler (was a client-callable method).
function EventService._onAttemptSwordPull(_self: typeof(EventService), player: Player, swordModel: Instance?): string
	if not EventService:_validate(player, swordModel, "SwordStone") then
		return "invalid"
	end

	local done = EventService._swordDone[player.UserId]
	if done and done[swordModel] then
		return "done"
	end

	-- No pull at the relic cap: nothing paid, nothing rolled, the stone
	-- stays available for after a drop.
	if atRelicCap(player) then
		refuseAtRelicCap(player)
		return "full"
	end

	-- The hand scales with the player's unlocks (2026-11-06): only
	-- Legendaries they have unlocked and do not hold, up to
	-- SWORD_OFFER_COUNT -- never Epics, never locked ones. With none,
	-- nothing is paid and the stone stays.
	if #EventService:_rollUsableRelics(player, ItemRarity.Legendary, 1) == 0 then
		refuseNoLegendary(player)
		return "full"
	end

	if EventService:_applyHealthCost(player, SWORD_PULL_HEALTH_FRACTION) == "dead" then
		return "dead"
	end

	if math.random() > SWORD_PULL_SUCCESS_CHANCE then
		return "fail"
	end

	EventService._swordDone[player.UserId] = EventService._swordDone[player.UserId] or {}
	EventService._swordDone[player.UserId][swordModel] = true

	-- SWORD_OFFER_COUNT distinct usable Legendaries dealt as cards, keep one
	-- (design call 2026-10-25; was one Legendary popping out of the
	-- stone). Usability-gated, so a C2 tree Legendary only appears for a
	-- player who can actually use it (the Balance Legendaries are always
	-- eligible while unowned).
	local rewards = EventService:_rollUsableRelics(player, ItemRarity.Legendary, SWORD_OFFER_COUNT)
	-- Deferred to dialogue close — MarkEventInteracted releases it. The
	-- roll and the health cost stay HERE because the dialogue branches
	-- on this function's return value mid-conversation.
	EventService._pendingRelicFans[player.UserId] =
		{ model = swordModel :: Model, relics = rewards, offer = true, source = OFFER_SOURCE_SWORD }
	return "success"
end

-- The Shrine's bargain. The cost is NEVER lethal — 50% of MaxHealth,
-- floored at 1 HP, no life lost — then SHRINE_CURSE_COUNT distinct
-- unowned Cursed relics fan out, claim-one. Called mid-dialogue from
-- the "Bargain is struck" node: the COST lands under the billboard;
-- the FAN is queued and released by MarkEventInteracted at close.
-- Returns "struck" | "done" | "invalid" | "full" (at the relic cap).
-- DungeonNetwork.AcceptCurse handler (was a client-callable method).
function EventService._onAcceptCurse(_self: typeof(EventService), player: Player, shrineModel: Instance?): string
	if not EventService:_validate(player, shrineModel, "CursedShrine") then
		return "invalid"
	end

	local done = EventService._shrineDone[player.UserId]
	if done and done[shrineModel] then
		return "done"
	end
	-- No bargain at the relic cap: no cost, no curses, the shrine is not
	-- spent for this player.
	if atRelicCap(player) then
		refuseAtRelicCap(player)
		return "full"
	end
	EventService._shrineDone[player.UserId] = EventService._shrineDone[player.UserId] or {}
	EventService._shrineDone[player.UserId][shrineModel] = true

	-- Non-lethal by contract ("only deal 50% hp"): raw like every event
	-- cost, but clamped to leave 1 HP and never routed through
	-- LifeService. _applyHealthCost stays the Sword's lethal variant.
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if humanoid and humanoid.Health > 0 then
		local cost = math.round(humanoid.MaxHealth * SHRINE_HEALTH_FRACTION)
		humanoid.Health = math.max(humanoid.Health - cost, 1)
	end

	-- The bargain unlocks the next Cursed relic (2026-11-06), before the
	-- hand is dealt, so a fresh curse can already be in it.
	local unlocks = Blitz.OptionalService("RelicUnlockService")
	if unlocks then
		unlocks:OnCursedBargain(player)
	end

	-- Completely random among unowned, UNLOCKED Cursed relics — no
	-- usability gate, matching the merchant's anything-goes rule.
	local curses = EventService:_rollUsableRelics(player, ItemRarity.Cursed, SHRINE_CURSE_COUNT, true)
	-- DEFERRED: the cost just landed; the hand is dealt at conversation end.
	EventService._pendingRelicFans[player.UserId] =
		{ model = shrineModel :: Model, relics = curses, offer = true, source = OFFER_SOURCE_SHRINE }

	return "struck"
end

-- Whether this player has already taken the fountain's gift. The graph's
-- first node fetches it (yielding PreAction, same beat the sword's pull
-- lands on) so the conversation can route to the "waters lie still" line
-- instead of re-offering a spent choice.
-- DungeonNetwork.IsFountainSpent handler (was a client-callable method).
function EventService._onIsFountainSpent(_self: typeof(EventService), player: Player, fountainModel: Instance?): boolean
	if typeof(fountainModel) ~= "Instance" then
		return true
	end
	local entry = EventService._eventModels[fountainModel]
	if not entry or HEAL_BY_KIND[entry.kind] == nil then
		return true
	end
	local done = EventService._fountainDone[player.UserId]
	return done ~= nil and done[fountainModel] == true
end

-- Drink: restore this layer's HEAL_BY_KIND share of Maximum Health through the
-- central heal path (Holiday Ham applies). Spends the fountain for this
-- player. Returns "ok" | "done" | "invalid".
-- DungeonNetwork.DrinkFromFountain handler (was a client-callable method).
function EventService._onDrinkFromFountain(
	_self: typeof(EventService),
	player: Player,
	fountainModel: Instance?
): string
	local entry = fountainModel and EventService._eventModels[fountainModel]
	local healTable = entry and HEAL_BY_KIND[entry.kind]
	local healFraction = healTable and byLayer(healTable)
	if not entry or not healFraction or not EventService:_validate(player, fountainModel, entry.kind) then
		return "invalid"
	end

	local done = EventService._fountainDone[player.UserId]
	if done and done[fountainModel] then
		return "done"
	end
	EventService._fountainDone[player.UserId] = EventService._fountainDone[player.UserId] or {}
	EventService._fountainDone[player.UserId][fountainModel] = true

	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if humanoid and humanoid.Health > 0 then
		local healed = PlayerStatsService:ApplyHealing(player, humanoid.MaxHealth * healFraction)
		-- The heal flourish even at full Health (2026-12-25, the user's
		-- call: a drink that restored nothing showed nothing; an orb picked
		-- up at full shows it too). ApplyHealing has played it otherwise.
		if healed <= 0 then
			PlayerStatsService:PlayHealVFX(player)
		end
	end
	return "ok"
end

-- The coins a fountain's Pray drops this run, before the pickup's own
-- multipliers: this layer's FOUNTAIN_PRAY_COIN_SHARE_BY_LAYER of the
-- difficulty's average run coins. At least 1.
function EventService._fountainPrayCoins(_self: typeof(EventService)): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	local tier = if dungeonService then dungeonService:GetDifficultyScale() else nil
	local runCoins = if tier then DifficultyData.RunCoins(tier) else 0
	return math.max(math.round(runCoins * byLayer(FOUNTAIN_PRAY_COIN_SHARE_BY_LAYER)), 1)
end

-- Pray: the fountain's coins (see _fountainPrayCoins) burst out as
-- pickups owned by `player` alone. Spends the fountain for this player.
-- Returns "ok" | "done" | "invalid". DungeonNetwork.PrayAtFountain
-- handler.
function EventService._onPrayAtFountain(self: typeof(EventService), player: Player, fountainModel: Instance?): string
	-- The Blessing Shrine's coins option too (2026-12-15).
	local entry = fountainModel and EventService._eventModels[fountainModel]
	if not entry or HEAL_BY_KIND[entry.kind] == nil then
		return "invalid"
	end
	if not EventService:_validate(player, fountainModel, entry.kind) then
		return "invalid"
	end

	local done = EventService._fountainDone[player.UserId]
	if done and done[fountainModel] then
		return "done"
	end
	EventService._fountainDone[player.UserId] = EventService._fountainDone[player.UserId] or {}
	EventService._fountainDone[player.UserId][fountainModel] = true

	local model = fountainModel :: Instance
	local origin = if model:IsA("Model")
		then model.PrimaryPart or model:FindFirstChildWhichIsA("BasePart", true)
		else model:FindFirstChildWhichIsA("BasePart", true)
	local total = self:_fountainPrayCoins()
	if origin then
		-- Split into whole pickups that add up to `total` exactly.
		local pickups = math.min(FOUNTAIN_PRAY_PICKUPS, total)
		local each = total // pickups
		local extra = total - each * pickups
		if extra > 0 then
			DropService.OnDropRequested:Fire(
				origin,
				DropTypes.Coins,
				extra,
				extra,
				each + 1,
				each + 1,
				false,
				player.UserId,
				true
			)
		end
		DropService.OnDropRequested:Fire(
			origin,
			DropTypes.Coins,
			pickups - extra,
			pickups - extra,
			each,
			each,
			false,
			player.UserId,
			true
		)
	else
		RunEscrowService:AddCoins(player, total)
	end
	return "ok"
end

-- The Arcane Crystals the Blessing Shrine's Meditate drops this run,
-- before the pickup's own multipliers. At least 1.
function EventService._shrineCrystals(_self: typeof(EventService)): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	local tier = if dungeonService then dungeonService:GetDifficultyScale() else nil
	local runCrystals = if tier then tier.chestCrystals or 0 else 0
	return math.max(math.round(runCrystals * byLayer(SHRINE_CRYSTAL_SHARE_BY_LAYER)), 1)
end

-- Meditate (the Blessing Shrine alone): its Crystals burst out as pickups
-- owned by `player`. Spends the shrine for this player, as its heal and
-- its coins do. Returns "ok" | "done" | "invalid".
-- DungeonNetwork.MeditateAtFountain handler.
function EventService._onMeditateAtFountain(self: typeof(EventService), player: Player, shrineModel: Instance?): string
	local entry = shrineModel and EventService._eventModels[shrineModel]
	if not entry or entry.kind ~= BLESSING_SHRINE_KIND then
		return "invalid"
	end
	if not EventService:_validate(player, shrineModel, entry.kind) then
		return "invalid"
	end
	local done = EventService._fountainDone[player.UserId]
	if done and done[shrineModel] then
		return "done"
	end
	EventService._fountainDone[player.UserId] = EventService._fountainDone[player.UserId] or {}
	EventService._fountainDone[player.UserId][shrineModel] = true

	local model = shrineModel :: Instance
	local origin = if model:IsA("Model")
		then model.PrimaryPart or model:FindFirstChildWhichIsA("BasePart", true)
		else model:FindFirstChildWhichIsA("BasePart", true)
	local total = self:_shrineCrystals()
	if origin then
		-- Split into whole pickups that add up to `total` exactly.
		local pickups = math.min(SHRINE_CRYSTAL_PICKUPS, total)
		local each = total // pickups
		local extra = total - each * pickups
		if extra > 0 then
			DropService.OnDropRequested:Fire(
				origin,
				DropTypes.ArcaneCrystals,
				extra,
				extra,
				each + 1,
				each + 1,
				false,
				player.UserId,
				true
			)
		end
		DropService.OnDropRequested:Fire(
			origin,
			DropTypes.ArcaneCrystals,
			pickups - extra,
			pickups - extra,
			each,
			each,
			false,
			player.UserId,
			true
		)
	else
		RunEscrowService:AddArcaneCrystals(player, total)
	end
	return "ok"
end

-- Whether this player already took a Greater Blessing from this statue.
-- Fetched by the graph's opening node (yielding PreAction) so the
-- conversation can route to the spent line instead of re-offering.
-- DungeonNetwork.IsGreaterShrineSpent handler (was a client-callable method).
function EventService._onIsGreaterShrineSpent(
	_self: typeof(EventService),
	player: Player,
	statueModel: Instance?
): boolean
	if typeof(statueModel) ~= "Instance" then
		return true
	end
	local entry = EventService._eventModels[statueModel]
	if not entry or entry.kind ~= "GreaterShrine" then
		return true
	end
	local done = EventService._greaterShrineDone[player.UserId]
	return done ~= nil and done[statueModel] == true
end

-- The blessings this player can still be offered: the pool minus what
-- they have already taken this RUN.
local function availableBlessings(taken: { [string]: boolean }?): { any }
	local available = {}
	for _, blessing in GreaterShrineData.Blessings do
		if not (taken and taken[blessing.id]) then
			table.insert(available, blessing)
		end
	end
	return available
end

-- This player's offer at this statue: OfferCount blessings drawn from
-- what is left. Rolled ONCE and remembered -- a player who walks out
-- and comes back gets the same three, so the shrine cannot be
-- re-rolled by leaving. Returns ids in pool order (the dialogue's rows
-- are authored in that order too, so the menu reads consistently).
-- DungeonNetwork.GetGreaterShrineOffer handler (was a client-callable method).
function EventService._onGetGreaterShrineOffer(
	_self: typeof(EventService),
	player: Player,
	statueModel: Instance?
): { string }
	if typeof(statueModel) ~= "Instance" then
		return {}
	end
	local entry = EventService._eventModels[statueModel]
	if not entry or entry.kind ~= "GreaterShrine" then
		return {}
	end

	local offers = EventService._greaterShrineOffers[player.UserId]
	if offers and offers[statueModel] then
		return offers[statueModel]
	end

	local available = availableBlessings(EventService._greaterShrineTaken[player.UserId])
	-- Fisher-Yates over indices, then take the first OfferCount and put
	-- them back into pool order.
	local picked = {}
	for index = #available, 2, -1 do
		local j = math.random(1, index)
		available[index], available[j] = available[j], available[index]
	end
	for index = 1, math.min(GreaterShrineData.OfferCount, #available) do
		picked[available[index].id] = true
	end

	local offer = {}
	for _, blessing in GreaterShrineData.Blessings do
		if picked[blessing.id] then
			table.insert(offer, blessing.id)
		end
	end

	EventService._greaterShrineOffers[player.UserId] = EventService._greaterShrineOffers[player.UserId] or {}
	EventService._greaterShrineOffers[player.UserId][statueModel] = offer
	return offer
end

-- Take a blessing: spends the statue for this player, grants the stat
-- immediately, and marks their Healing Orbs owed (the close path drops
-- them once the bars are down). Returns "ok" | "done" | "invalid".
-- DungeonNetwork.ChooseGreaterBlessing handler (was a client-callable method).
function EventService._onChooseGreaterBlessing(
	_self: typeof(EventService),
	player: Player,
	statueModel: Instance?,
	blessing: string
): string
	if not EventService:_validate(player, statueModel, "GreaterShrine") then
		return "invalid"
	end
	local config = GreaterShrineData.ByID[blessing]
	if not config then
		return "invalid"
	end

	-- Must be one of the three THIS player was offered here. The client
	-- picks a row, but the row it picked is not evidence -- without this
	-- any blessing could be claimed at any statue.
	local offers = EventService._greaterShrineOffers[player.UserId]
	local offer = if offers and statueModel then offers[statueModel] else nil
	local offered = false
	for _, id in (offer or {}) :: { string } do
		if id == blessing then
			offered = true
			break
		end
	end
	if not offered then
		return "invalid"
	end

	-- Already taken this run: the pool should have excluded it, so this
	-- only fires on a stale offer or a forged call.
	local taken = EventService._greaterShrineTaken[player.UserId]
	if taken and taken[blessing] then
		return "done"
	end

	local done = EventService._greaterShrineDone[player.UserId]
	if done and done[statueModel] then
		return "done"
	end
	EventService._greaterShrineDone[player.UserId] = EventService._greaterShrineDone[player.UserId] or {}
	EventService._greaterShrineDone[player.UserId][statueModel] = true

	EventService._greaterShrineTaken[player.UserId] = EventService._greaterShrineTaken[player.UserId] or {}
	EventService._greaterShrineTaken[player.UserId][blessing] = true

	PlayerStatsService:AddGreaterShrineEffect(player, config.effect, config.amount)

	-- Tell EVERYONE what was taken: a blessing is a party-wide moment, and
	-- the same line lands on every screen ("X has been strengthened by the
	-- Power Greater Blessing!"). White body, with the blessing's full name
	-- in green (rich text; the body label renders the markup only when
	-- asked to).
	if UserNotificationService then
		local line = ('%s has been strengthened by the <font color="rgb(%d,%d,%d)">%s Greater Blessing</font>!'):format(
			player.Name,
			GREATER_BLESSING_HIGHLIGHT_R,
			GREATER_BLESSING_HIGHLIGHT_G,
			GREATER_BLESSING_HIGHLIGHT_B,
			blessing
		)
		UserNotificationService:RequestAllNotification({
			titleText = "Greater Blessing",
			titleTextFont = Enum.Font.SourceSansBold,
			titleTextColor3 = NotificationColors.Event,
			titleTextTransparency = 0,

			text = line,
			textFont = Enum.Font.SourceSansBold,
			textColor3 = Color3.fromRGB(255, 255, 255),
			textTransparency = 0,
			richText = true,
		})
	end
	return "ok"
end

-- This player's share of the Healing Orbs, dropped by the close path
-- once the conversation has fully ended. Free-for-all (no owner), at
-- the statue's base, through the ordinary Health drop -- 5% each via
-- DropService. Once: the pending entry is consumed.
-- Returns "ok" | "none" | "invalid".
-- DungeonNetwork.DropGreaterShrineOrbs handler (was a client-callable method).
function EventService._onDropGreaterShrineOrbs(
	_self: typeof(EventService),
	_player: Player,
	_statueModel: Instance?
): string
	-- The Greater Shrine drops no Healing or Mana Orbs any more
	-- (2026-11-13): a blessing is its whole reward.
	return "none"
end

-- THE FORGE. Sacrifice one owned relic and the anvil fans out
-- FORGE_OFFER_COUNT distinct relics, each a FRESH rarity roll with the
-- sacrificed relic's rarity as the FLOOR (2026-12-01: a Rare can come
-- back Rare, Epic or Legendary, an Epic as Epic or Legendary, a Legendary
-- only as a Legendary; the run-stage weights, cut to those rarities. The
-- fan was all the SAME rarity before, which read as weak). Claim-one (the
-- Relic component's rule — taking any one despawns the rest).
--
-- Every offer rolls through the ordinary vending pipeline
-- (RollRandomRelicFromPool with the rarity forced), so each inherits
-- every rule an offer already obeys: combo gates are respected (the
-- Forge can never hand back something unusable), ELEMENT AFFINITY
-- applies, and deeper C / C2 relics weigh more. The fan therefore leans
-- toward the trees the player is actually building rather than the whole
-- pool — which, with three of them to choose between, is what turns
-- the anvil from a slot machine into a decision.
--
-- ORDER MATTERS: the old relic is removed BEFORE the roll, so a relic
-- whose `grants` were the player's only source of a status stops
-- unlocking that tree's gated relics for this roll — you cannot forge
-- away your Burn enabler and be handed a Burn-gated payoff. The
-- sacrificed relic is then excluded explicitly, since being unowned
-- would otherwise make it a legal result (reforging into itself).
--
-- One reforge per player per Forge, and the REWARD is deferred: the
-- fan pops from the blacksmith when the conversation ends, the same
-- beat the Sword's payout lands on (_pendingRelicFans).
-- Returns "reforged" | "none" | "done" | "invalid".
-- DungeonNetwork.ReforgeRelic handler (was a client-callable method).
function EventService._onReforgeRelic(
	_self: typeof(EventService),
	player: Player,
	forgeModel: Instance?,
	relicName: string
): string
	if not EventService:_validate(player, forgeModel, "Forge") then
		return "invalid"
	end
	if typeof(relicName) ~= "string" or not RelicData[relicName] then
		return "invalid"
	end
	if RelicService:GetSpecificRelicRegistry(player, relicName) <= 0 then
		return "invalid"
	end

	local done = EventService._forgeDone[player.UserId]
	if done and done[forgeModel] then
		return "done"
	end

	local rarity = RelicData[relicName].rarity

	-- Sacrifice first (see the ordering note above), with the same
	-- everyone-visible shockwave a Destroy or a sale plays.
	RelicService:RemoveRelicsRegistry(player, relicName, 1)
	RelicService:PlayRelicRemovedFX(player)

	-- The rarities the fan may roll, at their run-stage weights: the
	-- sacrificed relic's and every one above it. One outside the ladder
	-- (a Duo) rolls its own rarity only.
	local forgeWeights: { [string]: number } = {}
	local floorRank = FORGE_RARITY_RANK[rarity]
	if floorRank then
		local stageWeights = RelicRollConfig.RarityWeights[RelicService:GetRunStage()]
			or RelicRollConfig.RarityWeights.Early
		for stageRarity, weight in stageWeights do
			local rank = FORGE_RARITY_RANK[stageRarity]
			if rank and rank >= floorRank and weight > 0 then
				forgeWeights[stageRarity] = weight
			end
		end
	end
	if next(forgeWeights) == nil then
		forgeWeights[rarity] = 1
	end

	local candidates = {}
	for candidateName, data in RelicData do
		if
			forgeWeights[data.rarity] ~= nil
			and not data.retired
			and candidateName ~= relicName
			and RelicService:GetSpecificRelicRegistry(player, candidateName) == 0
		then
			table.insert(candidates, candidateName)
		end
	end

	-- Weights cut to the allowed rarities: RollRandomRelicFromPool's
	-- explicit-weights path skips its own rarity roll but keeps the
	-- eligibility filter and the combo / affinity weighting.
	--
	-- Rolled one at a time, dropping each winner from the pool, so the fan
	-- is DISTINCT relics and every draw re-weights against what is left. A
	-- thin bucket simply yields fewer than FORGE_OFFER_COUNT rather than
	-- failing — one offer is still a reforge.
	local offers = {}
	for _ = 1, FORGE_OFFER_COUNT do
		local rolled = RelicService:RollRandomRelicFromPool(candidates, forgeWeights, nil, player)
		if not rolled then
			break
		end
		table.insert(offers, rolled)
		local index = table.find(candidates, rolled)
		if index then
			table.remove(candidates, index)
		end
	end

	if #offers == 0 then
		-- Nothing usable left at that rarity. The relic is still spent —
		-- the graph's own line covers it, and latching keeps the player
		-- from grinding the anvil for a bucket that cannot fill.
		EventService._forgeDone[player.UserId] = EventService._forgeDone[player.UserId] or {}
		EventService._forgeDone[player.UserId][forgeModel] = true
		return "none"
	end

	EventService._forgeDone[player.UserId] = EventService._forgeDone[player.UserId] or {}
	EventService._forgeDone[player.UserId][forgeModel] = true

	-- DEFERRED: dealt as cards once the dialogue closes.
	EventService._pendingRelicFans[player.UserId] =
		{ model = forgeModel :: Model, relics = offers, offer = true, source = OFFER_SOURCE_FORGE }
	return "reforged"
end

-- The Shrine of Unbinding (2026-12-14, UnbindingData): breaks the bond of
-- `relicName` (every stack) for its price in Max `stat`, once per shrine
-- per player. Returns "unbound", or why not: "invalid", "done", "cursed",
-- "weak" (the run cannot pay that much more of the stat).
function EventService._onUnbindRelic(
	_self: typeof(EventService),
	player: Player,
	shrineModel: Instance?,
	relicName: string,
	stat: string
): string
	if not EventService:_validate(player, shrineModel, "ShrineOfUnbinding") then
		return "invalid"
	end
	local price = UnbindingData.Prices[stat]
	if not price or typeof(relicName) ~= "string" or not RelicData[relicName] then
		return "invalid"
	end
	local count = RelicService:GetSpecificRelicRegistry(player, relicName)
	if count <= 0 then
		return "invalid"
	end
	local done = EventService._unbindDone[player.UserId]
	if done and done[shrineModel] then
		return "done"
	end
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	local anchor = if hrp and hrp:IsA("BasePart") then hrp else nil
	if RelicData[relicName].rarity == ItemRarity.Cursed then
		if TextIndicatorService and anchor then
			TextIndicatorService:ShowIndicator(player, anchor, "A curse cannot be unbound", REFUSAL_COLOR, true)
		end
		return "cursed"
	end
	if not PlayerStatsService:PayMaxStat(player, stat, price) then
		if TextIndicatorService and anchor then
			TextIndicatorService:ShowIndicator(player, anchor, "You have too little left to give", REFUSAL_COLOR, true)
		end
		return "weak"
	end
	RelicService:RemoveRelicsRegistry(player, relicName, count)
	RelicService:PlayRelicRemovedFX(player)
	EventService._unbindDone[player.UserId] = EventService._unbindDone[player.UserId] or {}
	EventService._unbindDone[player.UserId][shrineModel :: Instance] = true
	return "unbound"
end

-- This player's stock for one merchant ROOM: { { relicName, price, sold } }.
-- Rolled once on first request and cached. The first request only
-- happens after the room UNLOCKS for THIS player (they entered it), so the
-- unowned filter sees FINAL ownership — every pick from the fight
-- before the shop has already landed by then.
-- Keyed by roomId, not the merchant Instance:
-- rooms are the stable identity; models come and go with streaming.
function EventService._stockForRoom(self: typeof(EventService), player: Player, roomId: number): { any }
	local byPlayer = self._merchantStock[player.UserId]
	if not byPlayer then
		byPlayer = {}
		self._merchantStock[player.UserId] = byPlayer
	end
	if byPlayer[roomId] then
		return byPlayer[roomId]
	end

	-- Distinct and unowned, NO combo gating: the merchant sells C relics
	-- the player cannot use YET (design call -- a shop can sell you
	-- ambition; vending machines are where usability is enforced). Shelved
	-- relics never stock. Bucketed by rarity with each bucket shuffled, so
	-- a slot "rolls a rarity, then takes the next unowned relic of it".
	local byRarity: { [string]: { string } } = {}
	for relicName, data in RelicData do
		if
			BUY_PRICES[data.rarity]
			and not data.retired
			and RelicService:GetSpecificRelicRegistry(player, relicName) == 0
			and RelicService:IsRelicUnlocked(player, relicName)
		then
			local bucket = byRarity[data.rarity]
			if not bucket then
				bucket = {}
				byRarity[data.rarity] = bucket
			end
			table.insert(bucket, relicName)
		end
	end
	for _, bucket in byRarity do
		for index = #bucket, 2, -1 do
			local swap = math.random(1, index)
			bucket[index], bucket[swap] = bucket[swap], bucket[index]
		end
	end

	local stock = {}
	local function stockOne(rarity: string): boolean
		local bucket = byRarity[rarity]
		local relicName = bucket and table.remove(bucket)
		if not relicName then
			return false
		end
		-- `price` is the share in whole percent (the stand's label);
		-- `currency` the max stat it costs.
		table.insert(stock, {
			relicName = relicName,
			price = math.round((relicBuyPrice(rarity) or 0) * 100),
			currency = rollMerchantCurrency(),
			sold = false,
		})
		return true
	end

	-- Every slot rolls MERCHANT_RARITY_WEIGHTS (75 / 15 / 5 / 5; design
	-- call, 2026-10-30; slot 1 was a guaranteed Legendary once, then a
	-- capped 10% roll). Only rarities with stock left are weighed: an
	-- exhausted bucket hands its slots to the others instead of leaving a
	-- hole.
	while #stock < MERCHANT_STOCK_SIZE do
		local available = {}
		local anyLeft = false
		for rarity, weight in MERCHANT_RARITY_WEIGHTS do
			if byRarity[rarity] and #byRarity[rarity] > 0 then
				available[rarity] = weight
				anyLeft = true
			end
		end
		-- The buyer's Fortune armor shifts the shelf's odds like any relic
		-- roll (RelicService.ApplyRelicFortune).
		available = RelicService:ApplyRelicFortune(available, player)
		if not anyLeft or not stockOne(rollItemRarity(available, ItemRarity.Rare)) then
			break
		end
	end

	-- Shuffled so the stock order says nothing about the rolls.
	for index = #stock, 2, -1 do
		local swap = math.random(1, index)
		stock[index], stock[swap] = stock[swap], stock[index]
	end
	byPlayer[roomId] = stock

	local shelf = {}
	for _, slot in stock do
		table.insert(shelf, slot.relicName)
	end
	-- Shown to the player: the relic cards' NEW / UNCOLLECTED badges and the
	-- Codex read it (RelicUnlockService, 2026-11-06).
	local unlocks = Blitz.OptionalService("RelicUnlockService")
	if unlocks then
		unlocks:RecordSeen(player, shelf)
	end
	return stock
end

-- A room STARTED (combat wave spawned / encounter intro began): every
-- merchant room in the NEXT segment unlocks — its stock becomes
-- rollable + servable, and clients are told to fetch.
-- Unlocks a shop the moment a player first ENTERS it. That is the latest
-- possible point, and the only one that closes the duplicate window:
-- the shelves roll lazily on the client's first request, which comes
-- the instant the unlock fires. Unlocking when the fight BEFORE the
-- shop started (the old rule) rolled the shelves before anyone had
-- picked from that fight's vending machine, so the relic you then
-- chose could already be on sale. Unlocking on the segment CLEAR would
-- not fix it either — the machines drop on that very signal and the
-- pick happens during the gate wait after it. Entry is past the gate,
-- which only opens once every alive player has picked (or the wait
-- expires), so ownership is final by the time the roll happens.
--
-- PER PLAYER, not per room. A room-wide unlock rolled a teammate's
-- shelves the moment the FIRST player walked in — while that teammate
-- could still be at the vending machine, so their own pick could land
-- after their roll and show up for sale. Each player unlocks a shop by
-- entering it THEMSELVES, and only their client is told.
function EventService._isMerchantUnlockedFor(self: typeof(EventService), player: Player, roomId: number): boolean
	local byPlayer = self._merchantUnlocked[player.UserId]
	return byPlayer ~= nil and byPlayer[roomId] == true
end

function EventService._unlockMerchantRoom(self: typeof(EventService), player: Player, room)
	if not player or not room or room.id == nil then
		return
	end
	if not self._merchantRooms[room.id] or self:_isMerchantUnlockedFor(player, room.id) then
		return
	end
	local byPlayer = self._merchantUnlocked[player.UserId]
	if not byPlayer then
		byPlayer = {}
		self._merchantUnlocked[player.UserId] = byPlayer
	end
	byPlayer[room.id] = true
	DungeonNetwork.MerchantStockUnlocked.Fire(player, room.id)
end

-- Everything a client needs to dress every SERVABLE merchant room, in
-- one call: per-room slots with relic, price, sold flag and the WORLD
-- CFrame captured at generation. No range gate and no streaming
-- dependence — but rooms THIS player has not entered yet are withheld
-- entirely; OnMerchantStockUnlocked tells their client when to come back.
-- DungeonNetwork.GetMerchantStalls handler (was a client-callable method).
function EventService._onGetMerchantStalls(_self: typeof(EventService), player: Player): { any }
	local stalls = {}
	for roomId, entry in EventService._merchantRooms do
		if not EventService:_isMerchantUnlockedFor(player, roomId) then
			continue
		end
		local stock = EventService:_stockForRoom(player, roomId)
		local slots = {}
		for index, slot in stock do
			slots[index] = {
				relicName = slot.relicName,
				price = slot.price,
				currency = slot.currency,
				sold = slot.sold,
				cframe = entry.slotCFrames[index],
			}
		end
		-- roomModel rides along so the client can gate rendering on the
		-- room's FogRevealed attribute — floating relics inside an
		-- unrevealed shop would announce the shop through its doorway.
		-- No Relic Slot stand: the relic cap comes from the tier.
		table.insert(stalls, { roomId = roomId, slots = slots, roomModel = entry.room.model })
	end
	return stalls
end

-- Buys stock slot `index` of merchant room `roomId`. Grants the relic
-- DIRECTLY (no physical drop) and empties the pedestal for this player
-- only. Returns "bought" | "poor" | "full" | "sold" | "invalid".
-- DungeonNetwork.BuyMerchantRelic handler (was a client-callable method).
function EventService._onBuyMerchantRelic(
	_self: typeof(EventService),
	player: Player,
	roomId: number,
	index: number
): string
	if typeof(roomId) ~= "number" or typeof(index) ~= "number" then
		return "invalid"
	end
	local entry = EventService._merchantRooms[roomId]
	if not entry or not EventService:_isMerchantUnlockedFor(player, roomId) then
		return "invalid"
	end
	-- Range-gated against the PEDESTAL being bought from — stalls serve
	-- floor-wide at generation, so the buy is where physical presence
	-- gets enforced.
	local slotCFrame = entry.slotCFrames[index]
	local hrp = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not slotCFrame or not hrp or (hrp.Position - slotCFrame.Position).Magnitude > INTERACT_RANGE then
		return "invalid"
	end
	local slot = EventService:_stockForRoom(player, roomId)[index]
	if not slot then
		return "invalid"
	end
	if slot.sold then
		return "sold"
	end
	if RelicService:GetSpecificRelicRegistry(player, slot.relicName) > 0 then
		-- Acquired elsewhere AFTER the shelves rolled (the shop room's
		-- own window — e.g. a vending pull moments earlier). The stand
		-- empties unpaid, WITH feedback instead of a silent vanish.
		slot.sold = true
		if TextIndicatorService and hrp then
			TextIndicatorService:ShowIndicator(player, hrp, "Already owned", NOT_ENOUGH_COINS_COLOR, true)
		end
		return "sold"
	end
	-- Every relic slot filled: refused before anything is paid, the stand
	-- kept (the buy used to take the price and hand over nothing,
	-- 2026-11-28).
	if not RelicService:CanAcceptRelic(player, slot.relicName) then
		refuseAtRelicCap(player)
		return "full"
	end

	-- Paid in Max HP or Max Mana (2026-11-13). Refused, nothing paid, when
	-- it would take the stat past the floor (PlayerStatsService
	-- MAX_STAT_PAID_CAP); server-side feedback so the pop can't be
	-- suppressed client-side.
	local fraction = slot.price / 100
	local stat = slot.currency or "Health"
	if not PlayerStatsService:PayMaxStat(player, stat, fraction) then
		if TextIndicatorService and hrp then
			TextIndicatorService:ShowIndicator(player, hrp, CANNOT_PAY_TEXT[stat], TOO_WEAK_COLOR, true)
		end
		playFeedbackSound(hrp, "Error")
		return "poor"
	end

	slot.sold = true
	RelicService:AddRelicsRegistry(player, slot.relicName, 1)
	-- Same voice as the vending pickup's "Picked up X!" — white, over
	-- the buyer's head, server-issued.
	if TextIndicatorService then
		TextIndicatorService:ShowIndicator(
			player,
			hrp,
			("You bought %s! (-%s %s)"):format(slot.relicName, percentText(fraction), STAT_LABEL[stat]),
			Color3.fromRGB(255, 255, 255),
			true
		)
	end
	return "bought"
end

-- Sells one owned relic at the flat rarity price. The relic and its
-- effects leave immediately (RemoveRelicsRegistry replicates; stats
-- recompute off the registry). Returns the coins paid, or 0.
-- True when the player stands within INTERACT_RANGE of the merchant NPC
-- of a shop room that has unlocked for them: the same physical-presence
-- gate the buy paths enforce, for the sell path.
function EventService._isAtUnlockedMerchant(self: typeof(EventService), player: Player): boolean
	local hrp = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
	if not hrp or not hrp:IsA("BasePart") then
		return false
	end
	for roomId, entry in self._merchantRooms do
		local merchant = entry.merchant
		if merchant and merchant.Parent and self:_isMerchantUnlockedFor(player, roomId) then
			if (hrp.Position - merchant:GetPivot().Position).Magnitude <= INTERACT_RANGE then
				return true
			end
		end
	end
	return false
end

-- Drops everything keyed on this floor's rooms and models: the old room
-- models are destroyed with the floor, so a wholesale reset both drops
-- the dead Instance keys and re-arms the per-player latches for the next
-- floor's events. Runs on OnFloorTeardown, BEFORE the models go.
function EventService._resetFloorState(self: typeof(EventService))
	self._eventModels = {}
	self._swordDone = {}
	self._pendingRelicFans = {}
	self._shrineDone = {}
	self._fountainDone = {}
	self._greaterShrineDone = {}
	self._greaterShrinePending = {}
	-- Offers are keyed on statue models, which die with the floor.
	-- _greaterShrineTaken is NOT reset here: exclusion is run-scoped.
	self._greaterShrineOffers = {}
	self._forgeDone = {}
	self._unbindDone = {}
	self._merchantStock = {}
	self._merchantRooms = {}
	self._merchantUnlocked = {}
	self._interactions = {}
	-- The coffin's per-floor state goes with ours, so the next floor's
	-- wiring registers its coffin into a clean slate.
	if getCoffinEventService() then
		getCoffinEventService():ResetForFloor()
	end
end

--[ Lifecycle ]--

function EventService.Start(self: typeof(EventService))
	DungeonNetwork.MarkEventInteracted.On(function(player: Player, model: Instance?)
		self:_onMarkEventInteracted(player, model)
	end)
	DungeonNetwork.AttemptSwordPull.On(function(player: Player, swordModel: Instance?)
		return self:_onAttemptSwordPull(player, swordModel)
	end)
	DungeonNetwork.AcceptCurse.On(function(player: Player, shrineModel: Instance?)
		return self:_onAcceptCurse(player, shrineModel)
	end)
	DungeonNetwork.IsFountainSpent.On(function(player: Player, fountainModel: Instance?)
		return self:_onIsFountainSpent(player, fountainModel)
	end)
	DungeonNetwork.DrinkFromFountain.On(function(player: Player, fountainModel: Instance?)
		return self:_onDrinkFromFountain(player, fountainModel)
	end)
	DungeonNetwork.PrayAtFountain.On(function(player: Player, fountainModel: Instance?)
		return self:_onPrayAtFountain(player, fountainModel)
	end)
	DungeonNetwork.MeditateAtFountain.On(function(player: Player, shrineModel: Instance?)
		return self:_onMeditateAtFountain(player, shrineModel)
	end)
	DungeonNetwork.IsGreaterShrineSpent.On(function(player: Player, statueModel: Instance?)
		return self:_onIsGreaterShrineSpent(player, statueModel)
	end)
	DungeonNetwork.GetGreaterShrineOffer.On(function(player: Player, statueModel: Instance?)
		return self:_onGetGreaterShrineOffer(player, statueModel)
	end)
	DungeonNetwork.DropGreaterShrineOrbs.On(function(player: Player, statueModel: Instance?)
		return self:_onDropGreaterShrineOrbs(player, statueModel)
	end)
	DungeonNetwork.ChooseGreaterBlessing.On(function(player: Player, payload)
		return self:_onChooseGreaterBlessing(player, payload.Statue, payload.Blessing)
	end)
	DungeonNetwork.ReforgeRelic.On(function(player: Player, payload)
		return self:_onReforgeRelic(player, payload.Forge, payload.RelicName)
	end)
	DungeonNetwork.UnbindRelic.On(function(player: Player, payload)
		return self:_onUnbindRelic(player, payload.Shrine, payload.RelicName, payload.Stat)
	end)
	DungeonNetwork.GetMerchantStalls.On(function(player: Player)
		return self:_onGetMerchantStalls(player)
	end)
	DungeonNetwork.BuyMerchantRelic.On(function(player: Player, payload)
		return self:_onBuyMerchantRelic(player, payload.RoomId, payload.Index)
	end)
	-- The Relic Slot stand is retired (the relic cap comes from the
	-- tier): nothing is on sale, so every request is refused.
	DungeonNetwork.BuyRelicSlot.On(function(_player: Player, _roomId: number)
		return "invalid"
	end)
	-- Relics are never sold (2026-11-13): players drop them instead, and
	-- the Soul Broker only sells. Every request is refused.
	DungeonNetwork.SellRelic.On(function(_player: Player, _relicName: string)
		return 0
	end)

	-- Floor lifecycle. Every generation after the first is preceded by a
	-- teardown, so the two hooks pair up: TEARDOWN drops the per-floor
	-- state while the old room models still exist (no dead Instance key
	-- ever lingers), READY wires the new floor's rooms.
	local dungeonService = Blitz.OptionalService("DungeonService")
	if dungeonService then
		dungeonService.Signals.OnFloorTeardown:Connect(function(_dungeon)
			self:_resetFloorState()
		end)

		dungeonService.Signals.OnFloorReady:Connect(function(dungeon)
			self:_wireDungeon(dungeon)

			-- (A first-room shop used to be pre-unlocked here because it had
			-- no fight to unlock it. Entry-time unlock covers it: walking out
			-- of the Start area into it fires OnRoomEntered like any room.)
		end)

		-- Merchant stock unlocks when a player first ENTERS the shop — see
		-- _unlockMerchantRoom for why nothing earlier is safe. Per player:
		-- each party member unlocks it by walking in themselves.
		dungeonService.Signals.OnRoomEntered:Connect(function(player: Player, room)
			self:_unlockMerchantRoom(player, room)
		end)
	end

	game:GetService("Players").PlayerRemoving:Connect(function(player)
		self._swordDone[player.UserId] = nil
		self._pendingRelicFans[player.UserId] = nil
		self._shrineDone[player.UserId] = nil
		self._forgeDone[player.UserId] = nil
		self._unbindDone[player.UserId] = nil
		self._fountainDone[player.UserId] = nil
		self._greaterShrineDone[player.UserId] = nil
		self._greaterShrinePending[player.UserId] = nil
		self._greaterShrineTaken[player.UserId] = nil
		self._greaterShrineOffers[player.UserId] = nil
		self._merchantStock[player.UserId] = nil
		self._merchantUnlocked[player.UserId] = nil
	end)
end

return EventService
