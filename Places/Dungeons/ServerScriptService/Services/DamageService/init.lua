--!strict
--[[
	Module: DamageService.lua
	Description:
	The damage pipeline, both directions.

	OUTGOING (TakeDamage) — the element-rework formula:

	    final = base
	            x (1 + Σ relic damage bonuses)      <- additive: modules +
	                                                   target-conditionals
	            x (1 + Σ target vulnerabilities)    <- Shock / Coil Shocked /
	                                                   Throwing Bolts / Paint
	            x crit multiplier (rolled)

	  Every relic bonus is ADDITIVE inside its sum; the three groups compose
	  multiplicatively. DoT ticks bypass all of it (isStatusConditionDamage)
	  and can never crit or roll appliers.

	INCOMING (PlayerTakeDamage): variance -> Susanoo -> Teddy Trap ->
	armor set -> poison weaken -> Slateskin -> Stonebound (the weapon
	enchantment, then the aura's) DR -> Flaming Orb
	-> shield absorb -> Space Sandwich proc -> ragdoll/lethal-clamp.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Exports & Types & Defaults ]--

local RelicService = require(ServerScriptService.Services.RelicService)
local Breakable = require(ServerScriptService.Components.Breakable)
local PlayerStatsService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerStatsService)
local ShieldService = require(ServerScriptService.Services.ShieldService)
local DamageIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.DamageIndicatorService)
local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local RagdollService = require(ServerScriptService.Services.RagdollService)
local RunEscrowService = require(ServerScriptService.Services.RunEscrowService)
local TextIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.TextIndicatorService)
local LifeService = require(ServerScriptService.Services.LifeService)
local ArmorEnchantmentService = require(ServerScriptService.Submodules.Core.Source.Services.ArmorEnchantmentService)
local AuraService = require(ServerScriptService.Services.AuraService)
local RelicNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Relic)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local BonusStatData = require(ReplicatedStorage.Submodules.Core.Shared.Data.BonusStatData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local EnemyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.EnemyTypes)
local TutorialData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TutorialData)
local AuraNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.AuraNames)
local AuraData = require(ReplicatedStorage.Submodules.Core.Shared.Data.AuraData)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
-- Attunement's elements (an Elemental's race perk).
local RACE_ELEMENTS = { StatusConditions.Burn, StatusConditions.Chill, StatusConditions.Shock }
local getRelicLevel = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Player.getRelicLevel)
local getGunProcCoefficient = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.getGunProcCoefficient)
local isEncounterEnemy = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.isEncounterEnemy)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local safeShoveDistance = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.safeShoveDistance)
local getEquippedMeleeType = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Player.getEquippedMeleeType)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local snapToGround = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.snapToGround)
local MobData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobData)
local StatusConditionData = require(ReplicatedStorage.Submodules.Core.Shared.Data.StatusConditionData)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local SkillTreeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.SkillTreeData)
local DropTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DropTypes)

-- Second-value reader. Relics whose card reads "base X, increased to Y"
-- keep X in the callback and Y in RelicData's `data` table, because a
-- callback returns exactly one number. Reading Y here rather than
-- redeclaring it as a local is what keeps the card and the code from
-- drifting -- four such constants used to live in this file.
local function relicData(relicName: string, field: string, fallback: number): number
	local entry = RelicData[relicName]
	local data = entry and entry.data
	return (data and data[field]) or fallback
end
local DamageIndicatorColors = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DamageIndicatorColors)
local rollDamageVariance = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Damage.rollDamageVariance)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

-- Knockback on regular mobs (MobSimService.ApplyKnockback), studs per
-- hit by what landed it. DoT / aura ticks never push (they return
-- before it); minibosses and bosses never move. Arcane covers every
-- hitbox burst (onHitboxDamage hands its centre over), relic bombs
-- included; "relic" is the rest of the relic procs.
-- 2026-10-27: melee 2 -> 2.5, arcane 3 -> 4, relic 1 -> 2.
-- 2026-10-30: melee 2.5 -> 1.5, arcane 4 -> 3, relic 2 -> 1.
-- Melee pushes by the weapon's weight (2026-11-01; one 1.5 for all before):
-- light / medium / heavy = Daggers / Sword / Greatsword.
-- 2026-11-19: 1.5 / 2 / 2.5 -> 2.5 / 3 / 4 (and the swing's own lunge 4 ->
-- 2 studs, meleeSwingFeel), so a hit pushes the mob further than the
-- swing carries the player.
local KNOCKBACK_MELEE_STUDS_BY_TYPE: { [string]: number } = {
	Daggers = 2.5,
	Sword = 3,
	Greatsword = 4,
}
local KNOCKBACK_MELEE_STUDS = 3
-- Arrows push a little (2026-11-19: 1.5, under the lightest melee's 2.5,
-- so a bow hit lands without shoving a pack out of range). 0 from
-- 2026-10-25, when bullets did not push.
local KNOCKBACK_BULLET_STUDS = 1.5
local KNOCKBACK_ARCANE_STUDS = 3
-- 1 -> 0 (2026-11-01): relic bursts and gimmick hits no longer push.
local KNOCKBACK_RELIC_STUDS = 0

-- The run's difficulty damage multiplier on mob hits; 1 outside a run.
-- DungeonService is reached at call time (this service is a consumer).
local function difficultyDamageMultiplier(): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	if not dungeonService then
		return 1
	end
	-- The tier's bump x the floor's level curve (DifficultyData's enemy
	-- curve, which carries the skill tree's share since 2026-12-16).
	local scale = dungeonService:GetDifficultyScale()
	return scale.enemyDamage * dungeonService:GetFloorMultiplier("damage")
end

-- The attacker's owned relics for ONE hit, from RelicService (re-exported
-- so the on-hit modules can name it without their own RelicService import).
export type RelicSnapshot = RelicService.RelicSnapshot

-- The target's status picture for ONE hit, resolved once in TakeDamage and
-- handed to the conditional-bonus and crit resolvers, which used to each
-- re-derive it (three family lookups plus the distinct-status count).
export type TargetStatuses = {
	isBurning: boolean,
	isPoisoned: boolean,
	isShocked: boolean,
	isChilled: boolean,
	statusCount: number,
}

-- A one-shot guaranteed crit a relic armed (ForceNextCrit): when it lapses
-- unspent, what to do to the target as it is spent, and (`spreadSeconds`)
-- how long after the first hit spends it the SAME spell's other targets
-- still crit: `spentAt` / `hitTargets` track that spread.
type ForcedCrit = {
	-- The hits this arm takes deal this much more damage (0.5 = +50%; nil:
	-- none), and with `noCrit` they roll their crit as usual instead of
	-- critting for certain (the Katana, 2026-11-28).
	damageBonus: number?,
	noCrit: boolean?,
	-- An "Any" arm a spell's hit does not spend (the Katana since
	-- 2026-12-25: weapon attacks only).
	weaponOnly: boolean?,
	expiresAt: number?,
	onHit: ((targetModel: Model) -> ())?,
	spreadSeconds: number?,
	spentAt: number?,
	hitTargets: { [Model]: boolean }?,
}

local DamageService = {
	Name = "DamageService",
	Dependencies = {
		PlayerEventService,
		DamageIndicatorService,
		TextIndicatorService,
		RagdollService,
		ArmorEnchantmentService,
	} :: { any },

	_onDamageModules = {} :: { [string]: any },
	-- Timed incoming damage reduction by key per player (AddTimedReduction,
	-- 2026-11-07: Sand Armor). Weak-keyed on the player.
	_timedReductions = (
			setmetatable({}, { __mode = "k" }) :: any
		) :: { [Player]: { [string]: { fraction: number, untilAt: number, taken: number } } },
	-- What last hurt each player (2026-11-03): "Slain by Pot Head" /
	-- "Killed by Spike Trap", read by DungeonProgressService for the run
	-- history's cause of death (GetLastHitCause).
	_lastHitCause = {} :: { [Player]: string },
	-- Shuriken fan-out latch: [userId] = os.clock() of the last proc.
	-- Lightning Horn's crit Stormcharged extension latch: [userId] = os.clock().
	_stormExtendLast = {} :: { [number]: number },
	-- Rolling per-player log of damage that actually reached HEALTH (post
	-- shield / post-mitigation) — Astral Cloak's dodge heal consumes it.
	_recentDamageTaken = {} :: { [number]: { { t: number, amount: number } } },
	-- The run's totals per player, for the end-of-run summary
	-- (RunSummaryService, 2026-11-08): damage dealt to mobs (Shadow Clone
	-- hits included) and damage taken.
	_runDamageDealt = {} :: { [number]: number },
	_runDamageTaken = {} :: { [number]: number },
	-- Forced crits (2026-11-01): [userId][lane] = the one-shot a relic armed
	-- (ForceNextCrit). "Melee" is spent by the next melee weapon hit,
	-- "Arcane" by the next spell / arcane hit; TakeDamage consumes them.
	_forcedCrits = {} :: { [number]: { [string]: ForcedCrit } },
	-- The Last Stand crown (SkillTreeData, 2026-12-16): [userId] = true once
	-- it has saved them this floor. Cleared on every OnFloorReady.
	_lastStandSpent = {} :: { [number]: boolean },
	-- [userId] = GameClock time of the last hit they dealt or took, for
	-- the skill tree's Second Wind (out of combat regen).
	_lastCombatAt = {} :: { [number]: number },
}

-- StatusConditionService requires this module at load (its DoT ticks land
-- through TakeDamage), so this side reaches it lazily: required on first
-- use, once both modules exist.
local statusConditionService: any = nil
local function getStatusConditionService(): any
	if statusConditionService == nil then
		-- A require inside a function is opaque to the analyzer, so the
		-- table is `any` here.
		statusConditionService = (require :: any)(ServerScriptService.Services.StatusConditionService)
	end
	return statusConditionService
end

--[ Constants ]--

-- Baseline crit chance every hit has before any relic or aura.
-- 5 -> 10 (2026-11-01), back to 5 after the 2026-11-02 play-test.
-- BonusStatData.Base owns both (2026-11-03); chance in points here.
local DEFAULT_CRITICAL_CHANCE = BonusStatData.Base.CritChance * 100
-- x1.5 -> x1.75 (2026-10-28) so crit chance is worth taking.
local DEFAULT_CRITICAL_MULTIPLIER = BonusStatData.Base.CritDamage
local RESISTED_COLOR3 = DamageIndicatorColors.Resisted
local MAGIC_COLOR3 = DamageIndicatorColors.Arcane
local WEAPON_COLOR3 = DamageIndicatorColors.Weapon
local RAGDOLL_VELOCITY = 25
-- The knockback's shove lasts this long; sideways it pushes with this
-- much acceleration at most, so a wall stops it (unlimited before
-- 2026-12-22, and it forced players through).
local RAGDOLL_PUSH_SECONDS = 0.15
local RAGDOLL_SIDEWAYS_ACCELERATION = 1500

-- Status attributes stamped on mob models by getStatusConditionService().
-- Direct reads are fine for single statuses; the FAMILY questions ("is it
-- burning / poisoned / shocked") must go through getStatusConditionService()'s
-- IsBurning / IsPoisoned / IsShocked — the upgraded variants (Black Flame,
-- Death Venom, Coil Shocked) stamp their own attributes.
local STATUS_ATTRIBUTE_PREFIX = "Status"

-- Ceiling on Greater Shrine "Bulwark": nothing stacks it today (one
-- blessing per run), but a per-floor exclusion rule later would, and
-- damage immunity should never be reachable from a free pickup.
local GREATER_SHRINE_MAX_REDUCTION = 0.60
-- The most ALL reductions together may take off a mob hit (2026-10-31):
-- Slateskin, Stonebound, the gear lines, the armor enchantments and the shrine
-- multiply freely up to here, never to immunity.
local MAX_TOTAL_DAMAGE_REDUCTION = 0.75
-- The skill tree's conditional nodes (SkillTreeData, 2026-12-25): the
-- shares of Health and Mana their lines name, and Second Wind's wait.
local LOW_TARGET_SHARE = 0.5
local HEALTHY_TARGET_SHARE = 0.75
local HIGH_MANA_SHARE = 0.5
local LOW_PLAYER_HEALTH_SHARE = 0.3
local OUT_OF_COMBAT_SECONDS = 5

-- Flaming Orb of Divine Pain (Cursed): +50% damage TAKEN while any of
-- these auras is up -- the price of doubling their base effects. The
-- numbers are the relic's `data` (auraScale, damageTakenBonus).
local FLAMING_ORB_AURA_MARKERS = {
	AuraNames.Enflamed,
	AuraNames.Frostburst,
	AuraNames.Blighted,
	AuraNames.Stormcharged,
	AuraNames.Stonebound,
}

-- Each player's LAST weapon or spell hit on each enemy (relic bursts and
-- DoT ticks never count): whether it was a melee weapon hit, and when.
-- Recorded before the damage lands, so the death handlers already see the
-- killing blow (Trick Or Trap's weapon takedowns, MobDeath; 2026-11-05).
-- Weak-keyed: a despawned enemy drops out.
-- `magic`: the hit dealt Arcane Damage (a spell, or a converted weapon
-- hit), for the Codex's Arcane takedowns (2026-11-06).
type WeaponHit = { melee: boolean, weapon: boolean, magic: boolean, at: number }
local lastWeaponHit: { [Model]: { [string]: WeaponHit } } = setmetatable({}, { __mode = "k" }) :: any

-- When each attacker was last told an enemy is invulnerable (TakeDamage).
local INVULNERABLE_NOTICE_SECONDS = 0.8
local invulnerableNoticeAt: { [Model]: { [string]: number } } = setmetatable({}, { __mode = "k" }) :: any

-- Dragon Lantern (Cursed): every hit that reaches HEALTH costs the owner
-- its data.coinLossShare of the run's average coins (DifficultyData
-- RunCoins), from the run's coins first, then banked Gold
-- (RunEscrowService.LoseCoins; 10% of the run's coins until 2026-11-04).

-- Storm tree crit riders (percentage points on the 0-100 roll / fractions
-- on the multiplier). Chances/fractions that live in relic callbacks are
-- read at the use site; these are the hardcoded halves.

-- Lightning Horn of the Heavens: each Lightning Strike of its thunder
-- trail (damage per level from the relic callback) lands in this radius
-- (see LightningHornStrike).
-- 13 since 2026-12-25 (11 before; the user's call: its shockwave a bit
-- larger, and the hit with it).
local LIGHTNING_STRIKE_RADIUS = 13

-- Katana's crit-DAMAGE half (its callback carries the crit-chance half).
-- Keep in sync with the relic's card.

-- 0.25 -> 0.5 (2026-10-30): guns kept a quarter against the Sentinel,
-- the one Elite, which read as a dead weapon class on floors 2+.
local PROJECTILE_RESISTANCE_SCALAR = 0.5

-- Ceiling on the target-vulnerability factor (Shock, Coil Shocked and
-- Painted together), 2026-10-27.
local VULNERABILITY_CAP = 1.5

-- Every on-hit module name the hit path indexes by string. Checked once
-- at boot (Start) so a renamed or missing module file fails there rather
-- than on the first hit.
local REQUIRED_DAMAGE_MODULES = {
	"TeddyTrap",
	"Jail",
	"FluffyUnicorn",
	"MoreDamage",
	"FlatDamageRelics",
	"MysticalSigil",
	"LaserScythes",
	"AuraDamage",
	"RangedRelics",
}

--[ Relic snapshot readers ]--

-- The hit path used to make ~80-100 RelicService calls per hit across the
-- on-hit modules and the two resolvers, each GetRelicEffect invoking the
-- relic callback again. One GetRelicSnapshot per hit replaces them; these
-- two readers are what the modules and resolvers use instead.
-- `live` entries (the hyperlasers — their callbacks read the owner's
-- current health) still resolve through RelicService on every read.

function DamageService.RelicCount(snapshot: RelicSnapshot, relicName: string): number
	local entry = snapshot.relics[relicName]
	return if entry then entry.count else 0
end

-- Same contract as RelicService:GetRelicEffect: the callback's value when
-- owned, `false` otherwise (callers `or` their default).
-- Flaming Orb of Divine Pain: how many times over the player's auras pay
-- their AuraData base (1 without the relic).
function DamageService.AuraScale(snapshot: RelicSnapshot): number
	if DamageService.RelicCount(snapshot, RelicNames["Flaming Orb of Divine Pain"]) <= 0 then
		return 1
	end
	return relicData(RelicNames["Flaming Orb of Divine Pain"], "auraScale", 2)
end

function DamageService.RelicEffect(snapshot: RelicSnapshot, relicName: string): any?
	local entry = snapshot.relics[relicName]
	if not entry then
		return false
	end
	if entry.live then
		return RelicService:GetRelicEffect(snapshot.player, relicName)
	end
	return entry.effect
end

-- The target's statuses as the hit path reads them (see TargetStatuses).
-- A nil target reads as "no statuses" so the crit resolver keeps its
-- optional-target contract.
function DamageService.GetTargetStatuses(_self: typeof(DamageService), targetModel: Model?): TargetStatuses
	local statuses: TargetStatuses = {
		isBurning = false,
		isPoisoned = false,
		isShocked = false,
		isChilled = false,
		statusCount = 0,
	}
	if not targetModel then
		return statuses
	end

	local statusService = getStatusConditionService()
	if statusService then
		statuses.isBurning = statusService:IsBurning(targetModel)
		statuses.isPoisoned = statusService:IsPoisoned(targetModel)
		statuses.isShocked = statusService:IsShocked(targetModel)
	end
	statuses.isChilled = targetModel:GetAttribute(STATUS_ATTRIBUTE_PREFIX .. StatusConditions.Chill) == true

	-- Distinct-status count, shared by the per-status payoffs. The
	-- attribute is "at least one instance", so a mob burned by three
	-- players still counts Burn once; every upgraded variant (Black Flame,
	-- Death Venom, Coil Shocked) stamps its own attribute and therefore
	-- counts as its own status.
	for _, status in StatusConditions do
		if
			status ~= StatusConditions.None
			and targetModel:GetAttribute(STATUS_ATTRIBUTE_PREFIX .. (status :: string)) == true
		then
			statuses.statusCount += 1
		end
	end

	return statuses
end

-- "Slain by Pot Head" for a mob (its MobData name, spaced), "Killed by
-- Spike Trap" for a hazard (a Trap-tagged instance).
local function describeHitSource(source: Instance): string
	local name = source.Name:gsub("%d+$", ""):gsub("(%l)(%u)", "%1 %2"):gsub("_", " ")
	if source:HasTag("Trap") then
		return "Killed by " .. name
	end
	return "Slain by " .. name
end

--[ Public Functions ]--

-- What last hurt `player` ("Slain by Pot Head"), or nil; `clear` forgets it.
function DamageService.GetLastHitCause(self: typeof(DamageService), player: Player, clear: boolean?): string?
	local cause = self._lastHitCause[player]
	if clear then
		self._lastHitCause[player] = nil
	end
	return cause
end

-- `fixedDamage` means the caller has already decided the exact number
-- and nothing may scale it: no variance, no relic reduction, no set
-- bonus, no aura. For hazards whose whole design is a KNOWN fraction of
-- the victim (the spike trap's 20% of max health, where five steps must
-- kill anyone), a mitigated hit would quietly turn that into six or ten
-- depending on their build.
--
-- The shield pool still spends against it. A shield is a resource being
-- consumed, not a modifier scaling the hit, so it stays in play.
function DamageService.PlayerTakeDamage(
	self: typeof(DamageService),
	player: Player,
	model: Model,
	damage: number,
	canRagdoll: boolean,
	fixedDamage: boolean?
)
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")

	if not character or not humanoid then
		warn("[DamageService] Player or humanoid not found for player:", player.Name)
		return
	end

	-- Already in the 10s revive window (or fully dead and spectating) —
	-- absorb the hit silently.
	if character:GetAttribute(Attributes.Death) == true then
		return
	end

	-- The run history's cause of death: whatever this hit came from.
	if model then
		self._lastHitCause[player] = describeHitSource(model)
	end

	if character:GetAttribute(Attributes.Invulnerable) == true then
		local head = character:FindFirstChild("Head")
		if head and head:IsA("BasePart") then
			TextIndicatorService:ShowIndicator(player, head, "Invulnerable!")
		end
		return
	end

	-- Held so the modifier block below can be UNDONE in one line for a
	-- fixedDamage hit. Restoring afterwards rather than wrapping fifty
	-- lines of relic and aura maths in a conditional: every one of those
	-- reads state and none of them writes any, so letting them compute a
	-- number that is then discarded costs nothing and leaves the block
	-- readable as one continuous mitigation pipeline.
	local fixedAmount = if fixedDamage then damage else nil

	-- Difficulty (DifficultyData): every mob hit scales with the run's tier.
	damage *= difficultyDamageMultiplier()
	-- The first-run tutorial's boss hits softer (TutorialData, 2026-12-22).
	if
		model:GetAttribute(Attributes.EnemyType) == EnemyTypes.Boss
		and workspace:GetAttribute(TutorialData.RUN_ATTRIBUTE) == true
	then
		damage *= TutorialData.BOSS_DAMAGE
	end

	-- ±10% variance on every mob → player hit. Keep intermediate values as
	-- floats; the final humanoid:TakeDamage below rounds once.
	damage = rollDamageVariance(damage)
	-- What the reductions below work from, for the total cap after them.
	local mitigationBase = damage

	-- Susanoo Armor: its damageReduction (ArcaneData, shown on the card).
	if character:GetAttribute(Attributes.SusanooEnabled) == true then
		local susanoo = ArcaneData[ArcaneNames["Susanoo Armor"]]
		damage = damage * (1 - (susanoo and susanoo.damageReduction or 0))
	end

	-- Timed reductions (AddTimedReduction: Sand Armor): each live one takes
	-- its fraction off and tallies what the hit would have dealt.
	local timed = self._timedReductions[player]
	if timed then
		local now = GameClock.Now()
		for key, entry in timed do
			if now >= entry.untilAt then
				timed[key] = nil
			else
				entry.taken += damage
				damage = damage * (1 - entry.fraction)
			end
		end
	end

	-- Teddy Trap (incoming side): +100% damage taken if owned. Callback
	-- returns 2.0; nil → 1 (no-op when not owned). Its lifesteal half is
	-- TeddyTrap.lua; its heal block is DropService's health-orb branch.
	damage = damage * (RelicService:GetRelicEffect(player, RelicNames["Teddy Trap"]) or 1)

	-- Protection armor enchantments: -3 / 5 / 7% damage taken per worn
	-- piece, stacking (ArmorEnchantmentService). Inside the total cap below.
	damage = damage * ArmorEnchantmentService:GetDamageTakenMultiplier(player)

	-- Poison weaken: additive per poison/noxious STACK on the attacking mob,
	-- capped — per-player state the attribute can't express, so this reads
	-- the service (1 when unpoisoned).
	if model then
		damage = damage * getStatusConditionService():GetPoisonWeakenMultiplier(model)
	end

	-- Slateskin Potion (Cursed): +35% Damage Reduction, unconditional (the
	-- callback owns the 0.65 multiplier).
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Slateskin Potion"]) > 0 then
		damage = damage * (RelicService:GetRelicEffect(player, RelicNames["Slateskin Potion"]) or 1)
	end

	-- Gear lines (BonusStatData "DamageReduction"): the worn gear's summed
	-- fraction, one multiplier; the Stonebound enchantment's reduction
	-- (EnchantmentData, 2026-11-02; both slots add) is another.
	damage = damage * (1 - PlayerStatsService:GetGearStat(player, "DamageReduction"))
	damage = damage * (1 - PlayerStatsService:GetEnchantmentStat(player, "DamageReduction"))

	-- Stonebound: its damage reduction (plus the owner's Leland rider), read
	-- straight off the marker's replicated payload.
	local stoneboundReduction = 0
	if AuraService then
		local _, payloadReduction = AuraService:GetStoneboundPayload(character)
		stoneboundReduction = payloadReduction
	end

	-- Flaming Orb of Divine Pain (Cursed): while ANY aura is up, +50% damage
	-- taken, SUBTRACTED from the Stonebound reduction (one sum, not two
	-- multipliers); its doubled Stonebound adds the aura's base once more.
	-- So 30% -> 60% reduction - 50% = 10% less damage while Stonebound.
	local orbPenalty = 0
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Flaming Orb of Divine Pain"]) > 0 then
		local auraHrp = getRoot(character)
		if auraHrp then
			for _, markerName in FLAMING_ORB_AURA_MARKERS do
				if auraHrp:FindFirstChild(markerName) then
					orbPenalty = relicData(RelicNames["Flaming Orb of Divine Pain"], "damageTakenBonus", 0.50)
					break
				end
			end
		end
		if stoneboundReduction > 0 then
			local scale = relicData(RelicNames["Flaming Orb of Divine Pain"], "auraScale", 2)
			stoneboundReduction += (AuraData[AuraNames.Stonebound].damageReduction or 0) * (scale - 1)
		end
	end
	if stoneboundReduction > 0 or orbPenalty > 0 then
		damage = damage * math.max(1 - stoneboundReduction + orbPenalty, 0)
	end

	-- Greater Shrine "Bulwark". Deliberately ABOVE the fixedDamage
	-- override, so a trap's flat percentage still ignores it exactly as
	-- it ignores every other mitigation. Capped so a future stack can
	-- never reach immunity.
	local bulwark = PlayerStatsService:GetGreaterShrineEffect(player, "DamageReduction")
	if bulwark > 0 then
		damage = damage * (1 - math.min(bulwark, GREATER_SHRINE_MAX_REDUCTION))
	end

	-- The skill tree (2026-12-25): Unbreakable takes its share off while
	-- the player is under LOW_PLAYER_HEALTH_SHARE of their Health.
	local unbreakable = PlayerStatsService:GetGearStat(player, "LowHealthDefense")
	if
		unbreakable > 0
		and humanoid.MaxHealth > 0
		and humanoid.Health / humanoid.MaxHealth < LOW_PLAYER_HEALTH_SHARE
	then
		damage = damage * (1 - unbreakable)
	end
	self._lastCombatAt[player.UserId] = GameClock.Now()

	-- The total cap (MAX_TOTAL_DAMAGE_REDUCTION): whatever the chain above
	-- multiplied down to, at least this share of the hit lands.
	damage = math.max(damage, mitigationBase * (1 - MAX_TOTAL_DAMAGE_REDUCTION))

	-- Everything above is discarded for a fixedDamage hit (see the top of
	-- this function): the caller's number is the number.
	if fixedAmount then
		damage = fixedAmount
	end

	-- Shield pool spends LAST, against the fully mitigated number.
	damage = ShieldService:AbsorbShieldDamage(player, damage)
	-- Space Sandwich: a hit taken while Stonebound grants a Barrier (after
	-- the absorb, so it guards the NEXT hit, not this one).
	ShieldService:TrySpaceSandwichBarrier(player)
	-- (Cheezburger's old Barrier: a no-op; the relic is +20% Maximum Health
	-- since 2026-11-30.)
	ShieldService:TryPebblePouchBarrier(player)
	-- Golem's Hammer (2026-10-31): any hit taken grants its Barrier, on its
	-- own cooldown.
	ShieldService:TryGolemBarrier(player)

	local rootPart = getRoot(character)
	if rootPart then
		local mobHit: Sound = (rootPart:FindFirstChild("ZombieHit") :: Sound?)
			or ReplicatedStorage.GameAssets.Sounds.ZombieHit:Clone()
		if mobHit.Parent ~= rootPart then
			mobHit.Parent = rootPart
		end
		mobHit.TimePosition = 0.2
		mobHit:Play()

		local hitVFX: Instance = rootPart:FindFirstChild("HitFXNew")
			or ReplicatedStorage.GameAssets.VFX.SwordSlash.HitFXNew:Clone()
		if hitVFX.Parent ~= rootPart then
			hitVFX.Parent = rootPart
		end

		for _, particle in hitVFX:GetChildren() do
			if not particle:IsA("ParticleEmitter") then
				continue
			end

			particle:Emit(2)
		end
	end

	-- Fully absorbed: the hit feedback above still plays, but a shielded
	-- player neither ragdolls nor loses health.
	if damage <= 0 then
		return
	end

	-- Dragon Lantern's coin loss — health damage only.
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Dragon Lantern"]) > 0 then
		local dungeonService = Blitz.OptionalService("DungeonService")
		if dungeonService then
			local share = relicData(RelicNames["Dragon Lantern"], "coinLossShare", 0.05)
			local loss = math.max(math.round(DifficultyData.RunCoins(dungeonService:GetDifficultyScale()) * share), 1)
			RunEscrowService:LoseCoins(player, loss)
		end
	end

	local ragdollTrigger = character:FindFirstChild("RagdollTrigger")
	local characterRoot = getRoot(character)
	local attackerRoot = getRoot(model)
	if
		canRagdoll
		and ragdollTrigger
		and ragdollTrigger:IsA("BoolValue")
		and ragdollTrigger.Value == false
		and characterRoot
		and attackerRoot
		-- A downed or dead body lies anchored (LifeService._layBodyDown):
		-- a ragdoll would hang its limbs off the anchored root.
		and character:GetAttribute(Attributes.Death) ~= true
	then
		if character:GetAttribute(Attributes.SuperArmor) == false then
			RagdollService:Ragdoll(character)

			local direction = (attackerRoot.Position - characterRoot.Position).Unit

			-- NEVER THROUGH A WALL OR OFF THE FLOOR (2026-12-22: the knockback
			-- threw players out the side of the map). Its sideways speed is
			-- cut to what fits before a wall or an edge, counting the flight
			-- after the shove, and its sideways grip gives way to a wall.
			local flight = RAGDOLL_PUSH_SECONDS + 2 * RAGDOLL_VELOCITY / math.max(workspace.Gravity, 1)
			local reach = RAGDOLL_VELOCITY * flight
			local allowed = safeShoveDistance(characterRoot, -direction, reach)
			local sideways = RAGDOLL_VELOCITY * math.clamp(allowed / reach, 0, 1)
			local flat = Vector3.new(-direction.X, 0, -direction.Z)
			flat = if flat.Magnitude > 0.01 then flat.Unit else Vector3.zero

			local bodyVelocity = Instance.new("BodyVelocity")
			local grip = characterRoot.AssemblyMass * RAGDOLL_SIDEWAYS_ACCELERATION
			bodyVelocity.MaxForce = Vector3.new(grip, math.huge, grip)
			bodyVelocity.Velocity = (flat * sideways + Vector3.new(0, RAGDOLL_VELOCITY, 0)) * GameClock.Scale()
			bodyVelocity.Parent = characterRoot

			GameClock.Debris(bodyVelocity, RAGDOLL_PUSH_SECONDS)

			GameClock.Delay(1.5, function()
				-- A downed or dead body is LifeService's from the
				-- downing until a revive (it has already undone this).
				if character:GetAttribute(Attributes.Death) ~= true then
					RagdollService:Unragdoll(character)
				end
			end)
		end
	end

	-- Lethal-damage clamp: never let Humanoid.Health hit 0. Round DAMAGE
	-- first, then compare and apply using the same value; `< 1`, NOT
	-- `<= 0`, because health can be fractional while applied damage is
	-- rounded — the design promise is you always END at exactly 1.
	local appliedDamage = math.round(damage)
	-- Log for Astral Cloak's dodge heal BEFORE the lethal branch.
	self:_recordDamageTaken(player, appliedDamage)
	if LifeService and humanoid.Health - appliedDamage < 1 then
		if self:_tryLastStand(player, character, humanoid) then
			return
		end
		humanoid.Health = 1
		LifeService:LoseLife(player, if attackerRoot then attackerRoot.Position else nil)
		return
	end

	humanoid:TakeDamage(appliedDamage)
end

-- The Last Stand crown (SkillTreeData, 2026-12-16): once per floor, the
-- killing blow leaves `player` standing instead. They heal a share of their
-- Max Health and are invulnerable for the crown's seconds. True when it
-- saved them (the caller drops the hit).
function DamageService._tryLastStand(
	self: typeof(DamageService),
	player: Player,
	character: Model,
	humanoid: Humanoid
): boolean
	if self._lastStandSpent[player.UserId] then
		return false
	end
	local seconds = PlayerStatsService:GetCrownValue(player, "LastStand")
	if seconds <= 0 then
		return false
	end
	self._lastStandSpent[player.UserId] = true
	humanoid.Health = math.min(1 + humanoid.MaxHealth * SkillTreeData.LastStandHeal, humanoid.MaxHealth)
	local invulnerability = Blitz.OptionalService("InvulnerabilityService")
	if invulnerability then
		invulnerability:ApplyTo(character, seconds, "Combat")
	end
	local head = character:FindFirstChild("Head")
	if head and head:IsA("BasePart") then
		TextIndicatorService:ShowIndicator(player, head, "Last Stand!")
	end
	return true
end

-- A hit `player` landed on a mob, for the run's damage-dealt total.
function DamageService._tallyDealt(self: typeof(DamageService), player: Player?, amount: number)
	if player and amount > 0 then
		self._runDamageDealt[player.UserId] = (self._runDamageDealt[player.UserId] or 0) + amount
		self._lastCombatAt[player.UserId] = GameClock.Now()
	end
end

-- How far `player`'s melee weapon pushes a mob, studs (its type's, or the
-- default): the revive landing's push is a multiple of it.
function DamageService.GetMeleeKnockbackStuds(_self: typeof(DamageService), player: Player): number
	return KNOCKBACK_MELEE_STUDS_BY_TYPE[getEquippedMeleeType(player) or ""] or KNOCKBACK_MELEE_STUDS
end

-- Pushes a regular sim mob `studs` away from `player` (Golden Steampunk
-- Gloves' shockwave, 2026-12-25). Encounter enemies are never pushed, and
-- MobSimService refuses a mob with super armor, as for any knockback.
function DamageService.PushMob(_self: typeof(DamageService), player: Player, targetModel: Model, studs: number)
	if studs <= 0 or isEncounterEnemy(targetModel) then
		return
	end
	local mobSimService = Blitz.OptionalService("MobSimService")
	local character = player.Character
	local attackerRoot = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if mobSimService and attackerRoot then
		mobSimService:ApplyKnockback(targetModel, attackerRoot.Position, studs, attackerRoot.Position)
	end
end

-- The run's damage dealt and taken by `player` (RunSummaryService).
function DamageService.GetRunDamage(self: typeof(DamageService), player: Player): (number, number)
	return self._runDamageDealt[player.UserId] or 0, self._runDamageTaken[player.UserId] or 0
end

-- Astral Cloak's heal source. Every hit that reaches health appends here;
-- ConsumeRecentDamageTaken sums the trailing window THEN CLEARS the log.
local RECENT_DAMAGE_KEEP_SECONDS = 5 -- write-time prune ceiling

function DamageService._recordDamageTaken(self: typeof(DamageService), player: Player, amount: number)
	if amount <= 0 then
		return
	end
	self._runDamageTaken[player.UserId] = (self._runDamageTaken[player.UserId] or 0) + amount

	local log = self._recentDamageTaken[player.UserId]
	if not log then
		log = {}
		self._recentDamageTaken[player.UserId] = log
	end

	local now = GameClock.Now()
	for i = #log, 1, -1 do
		if now - log[i].t > RECENT_DAMAGE_KEEP_SECONDS then
			table.remove(log, i)
		end
	end

	table.insert(log, { t = now, amount = amount })
end

-- Sum of damage taken in the trailing `windowSeconds`, then the whole log
-- is cleared (consume-on-use).
function DamageService.ConsumeRecentDamageTaken(
	self: typeof(DamageService),
	player: Player,
	windowSeconds: number
): number
	local log = self._recentDamageTaken[player.UserId]
	if not log then
		return 0
	end

	local now = GameClock.Now()
	local total = 0
	for _, entry in log do
		if now - entry.t <= windowSeconds then
			total += entry.amount
		end
	end

	self._recentDamageTaken[player.UserId] = nil
	return total
end

-- Ban Hammer (Legendary, 2026-10-30): an ATTACK hit that leaves an enemy
-- at/below its execute line (data.executeThreshold; data.encounterThreshold
-- on Minibosses and Bosses) brings the Ban Hammer down on it: every client
-- drops the hammer model (GimmickEffect "BanHammer"), and when it lands
-- the target dies and everything within data.slamRadius takes per-level
-- damage (its stun and "Banned!" text left 2026-10-30). Bursts and DoT
-- ticks (relic-sourced) never execute.
-- PUBLIC: bypass damage paths (Volleyball's delayed spike) call it too.
function DamageService.TryExecute(
	self: typeof(DamageService),
	player: Player,
	humanoid: Humanoid,
	isRelicSourced: boolean?
)
	if isRelicSourced then
		return
	end
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Ban Hammer"]) <= 0 then
		return
	end

	local model = humanoid.Parent
	if not model or not model:IsA("Model") or model:GetAttribute("BanHammerExecuted") then
		return
	end
	if humanoid.Health <= 0 or humanoid.MaxHealth <= 0 then
		return
	end
	local threshold = if isEncounterEnemy(model)
		then relicData(RelicNames["Ban Hammer"], "encounterThreshold", 0.05)
		else relicData(RelicNames["Ban Hammer"], "executeThreshold", 0.2)
	if (humanoid.Health / humanoid.MaxHealth) > threshold then
		return
	end
	local root = getRoot(model)
	if not root then
		return
	end

	-- Guard against a same-frame second damage path executing it twice.
	model:SetAttribute("BanHammerExecuted", true)
	local fallSeconds = relicData(RelicNames["Ban Hammer"], "fallSeconds", 0.35)
	local radius = relicData(RelicNames["Ban Hammer"], "slamRadius", 10)
	local slamPosition = snapToGround(root.Position) or root.Position
	RelicNetwork.GimmickEffect.FireAll({
		Kind = "BanHammer",
		Caster = player,
		From = slamPosition,
		To = slamPosition,
		Radius = radius,
		Duration = fallSeconds,
		StartTime = GameClock.Now(),
	})

	GameClock.Delay(fallSeconds, function()
		-- An enemy that turned invulnerable during the fall is spared
		-- (audit 2026-11-28: the raw kill ignored it).
		if humanoid.Parent and humanoid.Health > 0 and model:GetAttribute(Attributes.Invulnerable) ~= true then
			humanoid:TakeDamage(humanoid.Health)
		end
		local slamDamage =
			math.round((RelicService:GetRelicEffect(player, RelicNames["Ban Hammer"]) or 0) * getRelicLevel(player))
		Breakable.HitInRadius(slamPosition, radius, player)
		forEachEnemyInRadius(slamPosition, radius, function(other: Model, otherHumanoid: Humanoid)
			if other == model then
				return
			end
			if slamDamage > 0 then
				self:WithRelicKnockback(function()
					self:TakeDamage(player, otherHumanoid, slamDamage, false, false, nil, true)
				end)
			end
		end)
	end)
end

-- Runs `fn` with a spell's crit damage bonus (ArcaneData `critDamageBonus`,
-- 2026-11-07: Chidori): a spell hit inside it that crits adds `bonus` to
-- the crit multiplier. onHitboxDamage wraps a spell's hit in it.
DamageService._spellCritBonus = 0
function DamageService.WithSpellCritBonus(_self: typeof(DamageService), bonus: number, fn: () -> ())
	local previous = DamageService._spellCritBonus
	DamageService._spellCritBonus = bonus
	local ok, err: any = pcall(fn :: any)
	DamageService._spellCritBonus = previous
	if not ok then
		error(err, 0)
	end
end

-- Timed incoming damage reduction (2026-11-07: Sand Armor), by key per
-- player: `fraction` off every hit until it lapses. The entry also tallies
-- `taken`, what the hits would have dealt before it, for a payoff on end.
function DamageService.AddTimedReduction(
	self: typeof(DamageService),
	player: Player,
	key: string,
	fraction: number,
	seconds: number
): { fraction: number, untilAt: number, taken: number }
	local entries = self._timedReductions[player] or {}
	self._timedReductions[player] = entries
	local entry = { fraction = math.clamp(fraction, 0, 0.95), untilAt = GameClock.Now() + seconds, taken = 0 }
	entries[key] = entry
	return entry
end

-- Whether `player` has a live timed reduction under `key` (2026-12-01:
-- MobService asks whether a player stands in the Rotation's mark).
function DamageService.HasTimedReduction(self: typeof(DamageService), player: Player, key: string): boolean
	local entries = self._timedReductions[player]
	local entry = entries and entries[key]
	return entry ~= nil and entry.untilAt > GameClock.Now()
end

-- Runs `fn` with relic procs off (2026-11-07, Shadow Clone Barrage's
-- clones): TakeDamage calls inside it deal their damage (crits and the
-- damage bonuses included) but skip _postDamage, where every on-hit,
-- on-crit and every-damage proc rolls.
DamageService._noProcDepth = 0
function DamageService.WithoutProcs(_self: typeof(DamageService), fn: () -> ())
	DamageService._noProcDepth += 1
	local ok, err: any = pcall(fn :: any)
	DamageService._noProcDepth -= 1
	if not ok then
		error(err, 0)
	end
end

-- Runs `fn` with a spell's own knockback (ArcaneData `knockbackStuds`,
-- 2026-11-07): spell hits inside it push `studs` instead of
-- KNOCKBACK_ARCANE_STUDS. onHitboxDamage wraps a spell's hit in it.
-- `slideSpeed` (ArcaneData `knockbackSlideSpeed`, 2026-11-08: Wind Bomb):
-- the push SLIDES the mob there at that many studs/s (MobSimService:Carry,
-- Water Dragon's smooth leg) instead of the usual one-step knockback. Only
-- spells that set it; every other push is untouched.
DamageService._arcaneKnockbackStuds = nil :: number?
DamageService._arcaneKnockbackSlideSpeed = nil :: number?
function DamageService.WithArcaneKnockback(
	_self: typeof(DamageService),
	studs: number,
	fn: () -> (),
	slideSpeed: number?
)
	local previous = DamageService._arcaneKnockbackStuds
	local previousSlide = DamageService._arcaneKnockbackSlideSpeed
	DamageService._arcaneKnockbackStuds = studs
	DamageService._arcaneKnockbackSlideSpeed = slideSpeed
	local ok, err: any = pcall(fn :: any)
	DamageService._arcaneKnockbackStuds = previous
	DamageService._arcaneKnockbackSlideSpeed = previousSlide
	if not ok then
		error(err, 0)
	end
end

-- Runs `fn` with relic knockback: TakeDamage calls inside it push only
-- KNOCKBACK_RELIC_STUDS. The relic gimmicks' typed hits (melee waves,
-- arcane orbs) go through here, since their lanes would otherwise carry
-- weapon / spell knockback.
DamageService._relicPushDepth = 0
-- True only while StatusConditionService deals a DoT tick that crit
-- (Flaming Mace), so the tick's number shows as a Critical Hit.
DamageService._statusTickCrit = false
function DamageService.WithRelicKnockback(_self: typeof(DamageService), fn: () -> ())
	DamageService._relicPushDepth += 1
	local ok, err: any = pcall(fn :: any)
	DamageService._relicPushDepth -= 1
	if not ok then
		error(err, 0)
	end
end

--[ Forced crits ]--

-- Arms a one-shot guaranteed Critical Strike for `player` (2026-11-01):
-- the next damage instance on `lane` -- "Melee" (a melee weapon hit,
-- isMelee) or "Arcane" (a spell or other arcane hit, isMagic) -- rolls its
-- crit at 100, and the arm is spent. Relic bursts (the untyped lane) and
-- the gimmicks' own typed hits (made under WithRelicKnockback: Flame Wave,
-- the frost orbs) never consume it, so the Flaming Bo Staff's Nth weapon
-- hit and the Katana's next spell hit are exactly the hits that crit.
-- `seconds` lapses an unspent arm (nil = until spent); `onHit` runs with
-- the target as the arm is spent, before the damage lands, for the status
-- the relic rides on the crit. Re-arming a lane replaces its arm.
-- `spreadSeconds` (2026-11-01, the Katana): once the first hit spends the
-- arm, every OTHER target the lane hits within that window crits too and
-- gets `onHit`, so one spell's whole burst or sweep crits, not one mob;
-- a target never takes it twice.
-- Lane "Any" (2026-11-28, the Katana): the next weapon OR spell hit, a gun
-- shot included; a Melee or Arcane arm on the same hit is spent first.
-- Lane "Weapon" (2026-12-22, the Lightning Bolt Sword): the next melee or
-- bow hit, never a spell. It is spent BEFORE a Melee arm, so the Sword's
-- crit lands on the same hit that spends its chain.
-- `damageBonus` makes the hits the arm takes deal that much more damage,
-- and `noCrit` leaves their crit to its usual roll: the Katana's "next
-- attack deals more damage" is an arm with both.
function DamageService.ForceNextCrit(
	self: typeof(DamageService),
	player: Player,
	lane: "Melee" | "Arcane" | "Any" | "Weapon",
	seconds: number?,
	onHit: ((targetModel: Model) -> ())?,
	spreadSeconds: number?,
	damageBonus: number?,
	noCrit: boolean?,
	weaponOnly: boolean?
)
	local lanes = self._forcedCrits[player.UserId] or {}
	self._forcedCrits[player.UserId] = lanes
	lanes[lane] = {
		damageBonus = damageBonus,
		noCrit = noCrit,
		weaponOnly = weaponOnly,
		expiresAt = if seconds then GameClock.Now() + seconds else nil,
		onHit = onHit,
		spreadSeconds = spreadSeconds,
	}
end

-- Drops an unspent arm on `lane`.
function DamageService.ClearForcedCrit(
	self: typeof(DamageService),
	player: Player,
	lane: "Melee" | "Arcane" | "Any" | "Weapon"
)
	local lanes = self._forcedCrits[player.UserId]
	if lanes then
		lanes[lane] = nil
	end
end

-- The live arm on `lane`, if any (a lapsed one is dropped here). A spent
-- arm still inside its spread window counts as live.
function DamageService._liveForcedCrit(self: typeof(DamageService), player: Player, lane: string): ForcedCrit?
	local lanes = self._forcedCrits[player.UserId]
	local arm = if lanes then lanes[lane] else nil
	if not arm then
		return nil
	end
	local now = GameClock.Now()
	if arm.spentAt then
		if now - arm.spentAt > (arm.spreadSeconds or 0) then
			lanes[lane] = nil
			return nil
		end
		return arm
	end
	if arm.expiresAt and now >= arm.expiresAt then
		lanes[lane] = nil
		return nil
	end
	return arm
end

-- True while `player` has an unspent arm on `lane` (a spent arm in its
-- spread window does not count: the prime is gone).
function DamageService.HasForcedCrit(
	self: typeof(DamageService),
	player: Player,
	lane: "Melee" | "Arcane" | "Any" | "Weapon"
): boolean
	local arm = self:_liveForcedCrit(player, lane)
	return arm ~= nil and arm.spentAt == nil
end

-- Spends the arm this hit matches -- Melee for a melee hit, else Arcane for
-- an arcane one -- and returns it, or nil when none is up. With a spread,
-- the first hit marks the arm spent and later hits on OTHER targets inside
-- the window return it again; the same target never twice.
function DamageService._consumeForcedCrit(
	self: typeof(DamageService),
	player: Player,
	isMelee: boolean,
	isMagic: boolean,
	targetModel: Model
): ForcedCrit?
	local lanes = self._forcedCrits[player.UserId]
	if not lanes then
		return nil
	end
	local any = self:_liveForcedCrit(player, "Any")
	local lane: string? = if not isMagic and self:_liveForcedCrit(player, "Weapon")
		then "Weapon"
		elseif isMelee and self:_liveForcedCrit(player, "Melee") then "Melee"
		elseif isMagic and self:_liveForcedCrit(player, "Arcane") then "Arcane"
		elseif any and not (isMagic and any.weaponOnly) then "Any"
		else nil
	if not lane then
		return nil
	end
	local arm = lanes[lane]
	if not arm.spreadSeconds then
		lanes[lane] = nil
		return arm
	end
	local hitTargets = arm.hitTargets or {}
	arm.hitTargets = hitTargets
	if hitTargets[targetModel] then
		return nil
	end
	hitTargets[targetModel] = true
	if not arm.spentAt then
		arm.spentAt = GameClock.Now()
	end
	return arm
end

-- Pushes a regular sim mob away from the hit (see KNOCKBACK_*). Called
-- once per landed hit, before the damage branches split, with the hit's
-- kind read BEFORE any conversion flips it.
function DamageService._knockback(
	_self: typeof(DamageService),
	player: Player,
	targetModel: Model,
	isMelee: boolean,
	isGunShot: boolean,
	isArcane: boolean,
	hitOrigin: Vector3?
)
	-- Relic hits push only KNOCKBACK_RELIC_STUDS (2026-10-30), typed gimmick
	-- hits included (RelicGimmickService routes them through
	-- WithRelicKnockback, which would otherwise carry a weapon / spell push).
	local relicPush = DamageService._relicPushDepth > 0
	if isEncounterEnemy(targetModel) then
		return
	end
	local mobSimService = Blitz.OptionalService("MobSimService")
	if not mobSimService then
		return
	end
	local character = player.Character
	local attackerRoot = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	local attackerAt = attackerRoot and attackerRoot.Position
	local origin = hitOrigin or attackerAt
	if not origin then
		return
	end
	local distance = if relicPush
		then KNOCKBACK_RELIC_STUDS
		elseif isMelee then (KNOCKBACK_MELEE_STUDS_BY_TYPE[getEquippedMeleeType(player) or ""] or KNOCKBACK_MELEE_STUDS)
		elseif isArcane then (DamageService._arcaneKnockbackStuds or KNOCKBACK_ARCANE_STUDS)
		elseif isGunShot then KNOCKBACK_BULLET_STUDS
		else KNOCKBACK_RELIC_STUDS
	-- A zero distance is no push at all: skip the call so the mob is not
	-- put into its knockback state for nothing (relic hits since 2026-11-01).
	if distance <= 0 then
		return
	end
	-- A spell that slides its push (knockbackSlideSpeed): a smooth carry
	-- away from the hit, as Water Dragon moves mobs.
	local slideSpeed = DamageService._arcaneKnockbackSlideSpeed
	if isArcane and not relicPush and not isMelee and slideSpeed and slideSpeed > 0 then
		local targetRoot = targetModel:FindFirstChild("HumanoidRootPart")
		if targetRoot and targetRoot:IsA("BasePart") then
			local away = targetRoot.Position - origin
			away = Vector3.new(away.X, 0, away.Z)
			if away.Magnitude < 0.05 and attackerAt then
				away = targetRoot.Position - attackerAt
				away = Vector3.new(away.X, 0, away.Z)
			end
			-- A mob mid-attack is not carried (magic never cancels an
			-- attack): it takes the usual knockback instead.
			if away.Magnitude >= 0.05 and mobSimService:Carry(targetModel, away, distance, slideSpeed) then
				return
			end
		end
	end
	mobSimService:ApplyKnockback(targetModel, origin, distance, attackerAt)
end

-- Post-damage hub — runs after EVERY damage application inside TakeDamage:
-- weapon, arcane, relic bursts and DoT ticks.
function DamageService._postDamage(
	self: typeof(DamageService),
	player: Player,
	humanoid: Humanoid,
	wasCrit: boolean?,
	isRelicSourced: boolean?,
	isGunShot: boolean?,
	isMelee: boolean?,
	isMagic: boolean?,
	-- What the hit dealt (after crit and resistance), for the gimmicks
	-- that pay a share of it.
	dealt: number?
)
	if DamageService._noProcDepth > 0 then
		return
	end
	-- A hit that dealt nothing sets nothing off (audit 2026-11-28): a
	-- Double-Bladed Scythe owner's spells deal 0 and still executed with
	-- the Ban Hammer, rolled Jail and fired the on-hit gimmicks.
	if dealt ~= nil and dealt <= 0 then
		return
	end
	self:TryExecute(player, humanoid, isRelicSourced)

	-- Attunement (an Elemental's race perk, 2026-11-08): a weapon hit may
	-- apply a random element.
	if not isRelicSourced and isMagic ~= true then
		local raceService = Blitz.OptionalService("RaceService")
		local attunement = if raceService then raceService:ElementalChance(player) else 0
		local target = humanoid.Parent
		if attunement > 0 and math.random() < attunement and target and target:IsA("Model") then
			local statusService = getStatusConditionService()
			if statusService then
				local element = RACE_ELEMENTS[math.random(#RACE_ELEMENTS)]
				statusService:ApplyStatus(player, target, element, true)
			end
		end
	end

	-- A bullet rolls the chance relics below at its gun's proc
	-- coefficient; everything else at 1.
	local procCoefficient = if isGunShot then getGunProcCoefficient(player) else 1

	-- Portable Justice: Weapon Damage only (2026-12-03). Arcane, relic
	-- bursts and DoT ticks rolled it too until then.
	if not isRelicSourced and isMagic ~= true then
		self._onDamageModules["Jail"](player, humanoid, procCoefficient)
	end
	-- (Lightning Horn's strike rolled here until 2026-11-28: a chance per
	-- hit by source, and every Critical Strike. It is a dodge relic now,
	-- RelicGimmickService/Storm's thunder trail.)

	if wasCrit then
		self:_tryPinataBurst(player, humanoid)
		self:_tryLightningWandShock(player, humanoid)
		self:_tryNinjaWhipShock(player, humanoid)
		local targetModel = humanoid.Parent
		local gimmicks = Blitz.OptionalService("RelicGimmickService")
		if gimmicks and targetModel and targetModel:IsA("Model") then
			gimmicks:OnCrit(player, targetModel, isMelee, dealt or 0, isGunShot == true)
		end
	end

	-- Every ATTACK hit -- weapon or spell, not a relic burst or a DoT tick
	-- (both relic-sourced) -- for the on-hit gimmicks (Katana's Chain
	-- Lightning). Relic bolts are relic-sourced, so they never re-trigger.
	if not isRelicSourced then
		local targetModel = humanoid.Parent
		local gimmicks = Blitz.OptionalService("RelicGimmickService")
		if gimmicks and targetModel and targetModel:IsA("Model") then
			-- The 4th argument: this typed hit was a GIMMICK's own (made under
			-- WithRelicKnockback: the Flame Wave, the frost orbs), not the
			-- player's weapon or spell.
			gimmicks:OnAttackHit(player, targetModel, isMagic == true, DamageService._relicPushDepth > 0)
			-- The ranged relics (2026-10-30): every gun shot that lands.
			if isGunShot then
				gimmicks:OnRangedHit(player, targetModel, dealt or 0, wasCrit == true)
			end
		end
	end
end

-- Lightning Wand (2026-12-25, a quiet Storm relic): its owner's Critical
-- Hits Shock their target (Deluxe Coil Gun's redirect included, through
-- ApplyStatus). Relic bursts and DoT ticks never crit, so only weapon and
-- spell hits reach this.
function DamageService._tryLightningWandShock(_self: typeof(DamageService), player: Player, humanoid: Humanoid)
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Lightning Wand"]) <= 0 then
		return
	end
	local targetModel = humanoid.Parent
	local statusService = getStatusConditionService()
	if targetModel and targetModel:IsA("Model") and statusService then
		statusService:ApplyStatus(player, targetModel, StatusConditions.Shock)
	end
end

-- Ninja Whip (Storm bridge Rare): while its owner is Stormcharged, a
-- Critical Hit Shocks its target (Deluxe Coil Gun's redirect included,
-- through ApplyStatus). Relic bursts and DoT ticks never crit, so only
-- weapon and spell hits reach this.
function DamageService._tryNinjaWhipShock(_self: typeof(DamageService), player: Player, humanoid: Humanoid)
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Ninja Whip"]) <= 0 then
		return
	end
	local hrp = getRoot.fromPlayer(player)
	if not hrp or not hrp:FindFirstChild(AuraNames.Stormcharged) then
		return
	end
	local targetModel = humanoid.Parent
	if targetModel and targetModel:IsA("Model") and getStatusConditionService() then
		getStatusConditionService():ApplyStatus(player, targetModel, StatusConditions.Shock)
	end
end

-- Lightning Horn of the Heavens (Legendary): one Lightning Strike of
-- `player`'s at `position` (RelicGimmickService/Storm calls it along a
-- dodge, 2026-11-28; _postDamage rolled it per hit before) -- per-level
-- damage from the relic callback, in a radius, every enemy inside, each
-- Shocked. The strike rolls its OWN crit (it rides the untyped lane, which
-- never crits).
function DamageService.LightningHornStrike(self: typeof(DamageService), player: Player, position: Vector3)
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Lightning Horn of the Heavens"]) <= 0 then
		return
	end

	local damagePerLevel = RelicService:GetRelicEffect(player, RelicNames["Lightning Horn of the Heavens"]) or 0
	local strikeDamage = math.round(damagePerLevel * getRelicLevel(player))
	if strikeDamage <= 0 then
		return
	end
	local critChance, critMultiplier = self:GetCritParameters(player, false, false, nil)
	if math.random() * 100 <= critChance then
		strikeDamage = math.round(strikeDamage * critMultiplier)
	end

	-- Grounded, so the bolt lands on the floor.
	local strikePosition = snapToGround(position) or position

	RelicNetwork.LightningStrikeEffect.FireAll({ Position = strikePosition, Caster = player })

	-- Relic damage breaks breakables too.
	Breakable.HitInRadius(strikePosition, LIGHTNING_STRIKE_RADIUS, player)
	forEachEnemyInRadius(strikePosition, LIGHTNING_STRIKE_RADIUS, function(model, targetHumanoid)
		-- Full pipeline, relic-sourced: the amp chain applies, and the
		-- appliers roll per target like any relic arcane.
		-- isMagic = false: the strike rides the untyped relic lane; a
		-- arcane flag would wrongly pick up Painted's arcane vulnerability.
		self:TakeDamage(player, targetHumanoid, strikeDamage, false, false, nil, true)
		if getStatusConditionService() then
			getStatusConditionService():ApplyStatus(player, model, StatusConditions.Shock)
			getStatusConditionService():ApplyArcaneOnHitStatuses(player, model)
		end
	end)
end

-- Pinata (Cursed, 2026-11-04): a Critical Hit has data.burstChance to
-- burst data.burstCoinShare of the run's average coins out of the enemy,
-- as data.burstPickups Coin pickups only `player` sees and can collect
-- (DropService's owner lock). The pickups take the usual coin multipliers
-- on collect.
function DamageService._tryPinataBurst(_self: typeof(DamageService), player: Player, humanoid: Humanoid)
	if RelicService:GetSpecificRelicRegistry(player, RelicNames.Pinata) <= 0 then
		return
	end
	if math.random() >= relicData(RelicNames.Pinata, "burstChance", 0.35) then
		return
	end
	local model = humanoid.Parent
	local root = if model and model:IsA("Model") then getRoot(model) else nil
	local dropService = Blitz.OptionalService("DropService")
	local dungeonService = Blitz.OptionalService("DungeonService")
	if not root or not dropService or not dungeonService then
		return
	end
	local tier = dungeonService:GetDifficultyScale()
	local total =
		math.max(math.round(DifficultyData.RunCoins(tier) * relicData(RelicNames.Pinata, "burstCoinShare", 0.03)), 1)
	local pickups = math.min(relicData(RelicNames.Pinata, "burstPickups", 3), total)
	local each = total // pickups
	local extra = total - each * pickups
	if extra > 0 then
		dropService.OnDropRequested:Fire(
			root,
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
	dropService.OnDropRequested:Fire(
		root,
		DropTypes.Coins,
		pickups - extra,
		pickups - extra,
		each,
		each,
		false,
		player.UserId,
		true
	)
end

-- The player's crit CHANCE (0-100) and crit MULTIPLIER for one hit.
-- Composition:
--   chance = 5 + gear + Stormcharged + the relics below
--   multiplier = 1.75 + gear + Shuriken of the Crescent Moon (vs Shocked)
-- `targetModel` is optional — target-conditional rows skip without one.
-- `snapshot` / `statuses` are the per-hit tables TakeDamage already holds;
-- a caller without them gets them resolved here.
function DamageService.GetCritParameters(
	self: typeof(DamageService),
	player: Player,
	_isMagic: boolean?,
	_isMelee: boolean?,
	targetModel: Model?,
	snapshot: RelicSnapshot?,
	statuses: TargetStatuses?
): (number, number)
	local relics: RelicSnapshot = snapshot or RelicService:GetRelicSnapshot(player)
	local targetStatuses: TargetStatuses = statuses or self:GetTargetStatuses(targetModel)

	local critChance = DEFAULT_CRITICAL_CHANCE

	-- Greater Shrine "Precision". Pooled as a fraction like every other
	-- blessing; crit CHANCE is in points here, so x100.
	critChance += PlayerStatsService:GetGreaterShrineEffect(player, "CritChance") * 100
	-- Gear lines (BonusStatData "CritChance"): a fraction, so x100 too.
	critChance += PlayerStatsService:GetGearStat(player, "CritChance") * 100

	-- Silver Ninja Star: flat points, no gate (callback = points). Its
	-- Stormcharged Critical Damage half left when it came back, 2026-11-30.
	if DamageService.RelicCount(relics, RelicNames["Silver Ninja Star"]) > 0 then
		critChance += DamageService.RelicEffect(relics, RelicNames["Silver Ninja Star"]) or 0
	end

	-- Stormcharged, the weapon enchantment (2026-11-01 rules): points on
	-- every hit, both equipped weapons adding (PlayerStatsService).
	critChance += PlayerStatsService:GetEnchantmentStat(player, "CritChance")

	local casterHrp = getRoot.fromPlayer(player)
	local isStormcharged = casterHrp ~= nil and casterHrp:FindFirstChild(AuraNames.Stormcharged) ~= nil

	-- Stormcharged: crit chance while up (AuraData owns the number).
	if isStormcharged then
		critChance += (AuraData[AuraNames.Stormcharged].critChanceBonus or 0) * DamageService.AuraScale(relics)
	end

	local targetShocked = targetStatuses.isShocked

	-- Throwing Bolts vs Shocked targets (callback = percentage points).
	-- This slot used to be Ninja Whip's; the 2026-08 pass turned Ninja Whip
	-- into a takedown proc and moved the crit-chance role here.
	if targetShocked and DamageService.RelicCount(relics, RelicNames["Throwing Bolts"]) > 0 then
		critChance += DamageService.RelicEffect(relics, RelicNames["Throwing Bolts"]) or 0
	end

	-- Deluxe Coil Gun (2026-12-22): its OWNER crits more often against any
	-- Coil Shocked enemy (points, from `data`).
	if
		targetModel
		and DamageService.RelicCount(relics, RelicNames["Deluxe Coil Gun"]) > 0
		and targetModel:GetAttribute(STATUS_ATTRIBUTE_PREFIX .. StatusConditions.CoilShocked) == true
	then
		critChance += relicData(RelicNames["Deluxe Coil Gun"], "critChanceBonus", 20)
	end

	local critMultiplier = DEFAULT_CRITICAL_MULTIPLIER

	-- Greater Shrine "Ferocity". Crit DAMAGE is already a fraction, so
	-- the pooled value adds as-is.
	critMultiplier += PlayerStatsService:GetGreaterShrineEffect(player, "CritDamage")
	-- Gear lines (BonusStatData "CritDamage"): the same additive fraction.
	critMultiplier += PlayerStatsService:GetGearStat(player, "CritDamage")

	-- Shuriken of the Crescent Moon (2026-12-25, a quiet Storm relic):
	-- Critical Hits on a Shocked enemy deal more Critical Damage.
	if targetShocked and DamageService.RelicCount(relics, RelicNames["Shuriken of the Crescent Moon"]) > 0 then
		critMultiplier += relicData(RelicNames["Shuriken of the Crescent Moon"], "critDamageBonus", 0.50)
	end

	-- Killer Instinct (skill tree, Storm): more Critical Damage against an
	-- enemy above HEALTHY_TARGET_SHARE of its Health.
	local healthyCrit = PlayerStatsService:GetGearStat(player, "HealthyCritDamage")
	if healthyCrit > 0 and targetModel then
		local targetHumanoid = targetModel:FindFirstChildOfClass("Humanoid")
		if
			targetHumanoid
			and targetHumanoid.MaxHealth > 0
			and targetHumanoid.Health / targetHumanoid.MaxHealth > HEALTHY_TARGET_SHARE
		then
			critMultiplier += healthyCrit
		end
	end

	-- Crit chance past 100% is not wasted (2026-10-27): every point over
	-- becomes +1% Critical Damage, so a full crit build keeps scaling.
	if critChance > 100 then
		critMultiplier += (critChance - 100) / 100
		critChance = 100
	end

	-- Pinata (Cursed): keeps only critBonusKept of the multiplier's bonus
	-- over x1 (x1.75 -> x1.375), last so it halves every source.
	if DamageService.RelicCount(relics, RelicNames.Pinata) > 0 then
		critMultiplier = 1 + (critMultiplier - 1) * relicData(RelicNames.Pinata, "critBonusKept", 0.5)
	end

	return critChance, critMultiplier
end

-- The additive TARGET-CONDITIONAL relic bonuses for one hit, as a summed
-- FRACTION (joins the same additive pool as the damage modules).
-- `skipTyped` = the untyped relic lane: rows whose card names Weapon
-- or Magic damage are excluded (arcane-gated rows are already out via
-- isMagic = false; weapon-gated rows need the explicit skip).
function DamageService._sumTargetConditionalBonuses(
	_self: typeof(DamageService),
	player: Player,
	snapshot: RelicSnapshot,
	_targetModel: Model,
	statuses: TargetStatuses,
	isMagic: boolean?,
	skipTyped: boolean?,
	isMelee: boolean?
): number
	local bonus = 0

	local isBurning = statuses.isBurning
	local isChilled = statuses.isChilled

	-- Blaze payoffs (burning family — Black Flame counts).
	-- Fire Breathing Dragon Friend is MELEE-only per its card (2026-12-25;
	-- any weapon hit before).
	if
		isBurning
		and isMelee
		and not isMagic
		and not skipTyped
		and DamageService.RelicCount(snapshot, RelicNames["Fire Breathing Dragon Friend"]) > 0
	then
		bonus += (DamageService.RelicEffect(snapshot, RelicNames["Fire Breathing Dragon Friend"]) or 1) - 1
	end

	-- (Poisonous Butterfly's +25% to Poisoned enemies left 2026-12-07: the
	-- name is a Venom Dart relic now, RelicGimmickService/Venom.)

	-- Frost payoffs. Frozen Flail is ARCANE-only per its card.
	if isChilled and isMagic and DamageService.RelicCount(snapshot, RelicNames["Frozen Flail"]) > 0 then
		bonus += (DamageService.RelicEffect(snapshot, RelicNames["Frozen Flail"]) or 1) - 1
	end

	-- Distinct-status count, shared by the two per-status payoffs (resolved
	-- once per hit in GetTargetStatuses).
	local statusCount = statuses.statusCount

	-- BLIGHTED: +15% damage, and +15% more per unique status on the target
	-- (AuraData owns both numbers; the flat half arrived 2026-10-31).
	-- Overseer's Battleaxe (2026-10-29) adds its own per-status rate below,
	-- always on.
	--
	-- Gated on the ATTACKER's aura, not on the target being Poisoned: the
	-- aura is what the card names. Damage-type agnostic.
	--
	-- WHAT COUNTS:
	--   * EVERY unique status, INCLUDING Poison — Venom's own status must
	--     not be the one thing that fails to feed its aura.
	--   * Every UPGRADED variant counts as its own status ON TOP of the
	--     base one, because each stamps a separate attribute: Burn +
	--     Black Flame is 2, Shock + Coil Shocked is 2.
	--   * Death Venom counts ONCE however many stacks are on the target
	--     — the attribute is "at least one instance", not a tally.
	local attackerHrp = getRoot.fromPlayer(player)
	if attackerHrp and attackerHrp:FindFirstChild(AuraNames.Blighted) then
		local blighted = AuraData[AuraNames.Blighted]
		local auraScale = DamageService.AuraScale(snapshot)
		bonus += (blighted.damagePercent or 0) * auraScale
		bonus += (blighted.damagePerUniqueStatus or 0) * auraScale * statusCount
	end
	-- Overseer's Battleaxe: +data.damagePerStatus per distinct status,
	-- no aura gate.
	if statusCount > 0 and DamageService.RelicCount(snapshot, RelicNames["Overseer's Battleaxe"]) > 0 then
		bonus += relicData(RelicNames["Overseer's Battleaxe"], "damagePerStatus", 0.10) * statusCount
	end

	local _ = isMagic -- damage-type-agnostic today; kept for future gates

	return bonus
end

-- The additive bonuses that read the ATTACKER's own state (2026-12-25, the
-- quiet Earth relics), as a summed FRACTION for the same pool. Unqualified
-- "damage" on their cards, so they count on every lane, relic bursts too.
function DamageService._sumOwnerConditionalBonuses(
	self: typeof(DamageService),
	player: Player,
	snapshot: RelicSnapshot
): number
	local bonus = 0

	-- Rolling Pin: while the owner holds any Shield.
	if
		DamageService.RelicCount(snapshot, RelicNames["Rolling Pin"]) > 0
		and ShieldService:GetShieldValue(player) > 0
	then
		bonus += DamageService.RelicEffect(snapshot, RelicNames["Rolling Pin"]) or 0
	end

	-- War Rocks: a share of the owner's standing Defense.
	if DamageService.RelicCount(snapshot, RelicNames["War Rocks"]) > 0 then
		bonus += self:GetStandingDefense(player) * relicData(RelicNames["War Rocks"], "damagePerDefense", 0.5)
	end

	return bonus
end

-- The player's standing DEFENSE: the share of a hit their always-on
-- reductions take off (Protection armor, Slateskin Potion, the Damage
-- Reduction traits and skill tree, the Stonebound enchantment, the
-- shrine's Bulwark), composed and capped exactly as PlayerTakeDamage
-- does. War Rocks reads it; RelicGimmickService/Earth stamps it on the
-- Player (StandingDefense) for the card's live bracket. Auras and
-- Shields are not in it: they come and go.
function DamageService.GetStandingDefense(_self: typeof(DamageService), player: Player): number
	local taken = ArmorEnchantmentService:GetDamageTakenMultiplier(player)
	if RelicService:GetSpecificRelicRegistry(player, RelicNames["Slateskin Potion"]) > 0 then
		taken *= RelicService:GetRelicEffect(player, RelicNames["Slateskin Potion"]) or 1
	end
	taken *= 1 - PlayerStatsService:GetGearStat(player, "DamageReduction")
	taken *= 1 - PlayerStatsService:GetEnchantmentStat(player, "DamageReduction")
	local bulwark = PlayerStatsService:GetGreaterShrineEffect(player, "DamageReduction")
	if bulwark > 0 then
		taken *= 1 - math.min(bulwark, GREATER_SHRINE_MAX_REDUCTION)
	end
	return math.clamp(1 - taken, 0, MAX_TOTAL_DAMAGE_REDUCTION)
end

-- The multiplicative TARGET-VULNERABILITY factor: what the mob's statuses
-- make it take extra, additively composed (+10% Shock +10% Coil Shocked
-- +5% Throwing Bolts = x1.25, never compounding), with Painted on top,
-- capped at VULNERABILITY_CAP so stacked debuffs cannot run away.
function DamageService._targetVulnerabilityMultiplier(
	_self: typeof(DamageService),
	player: Player,
	targetModel: Model,
	isMagic: boolean?,
	_statuses: TargetStatuses?
): number
	local vulnerability = 0

	local shockConfig = StatusConditionData[StatusConditions.Shock]
	local coilConfig = StatusConditionData[StatusConditions.CoilShocked]
	local shocked = targetModel:GetAttribute(STATUS_ATTRIBUTE_PREFIX .. StatusConditions.Shock) == true
	local coilShocked = targetModel:GetAttribute(STATUS_ATTRIBUTE_PREFIX .. StatusConditions.CoilShocked) == true

	if shocked then
		vulnerability += (shockConfig.incomingDamageMultiplier or 1) - 1
	end
	if coilShocked then
		vulnerability += (coilConfig.incomingDamageMultiplier or 1) - 1
	end

	-- Lightning Orb (2026-12-25, a quiet Storm relic): "Your Shock makes
	-- enemies take 20% more damage". When the player who Shocked this
	-- enemy owns it, its data.shockBonus adds once, for everyone hitting it.
	if shocked or coilShocked then
		local statusService = getStatusConditionService()
		local source: Player? = nil
		if statusService then
			source = statusService:GetStatusSourcePlayer(targetModel, StatusConditions.Shock)
				or statusService:GetStatusSourcePlayer(targetModel, StatusConditions.CoilShocked)
		end
		if source and RelicService:GetSpecificRelicRegistry(source, RelicNames["Lightning Orb"]) > 0 then
			vulnerability += relicData(RelicNames["Lightning Orb"], "shockBonus", 0.10)
		end
	end

	-- Throwing Bolts used to ride the TARGET here as "+5% from all
	-- sources". The 2026-08 pass made it the attacker's crit-chance bonus
	-- vs Shocked enemies, which lives in the crit resolver instead.

	local multiplier = 1 + vulnerability

	-- Painted: +20% ARCANE damage from everyone (2026-10-31; the applier
	-- only before -- StatusConditionData's `applierOnly` keeps the seam).
	if isMagic and targetModel:GetAttribute(STATUS_ATTRIBUTE_PREFIX .. StatusConditions.Paint) == true then
		local paintConfig = StatusConditionData[StatusConditions.Paint]
		if
			not paintConfig.applierOnly
			or (
				getStatusConditionService()
				and getStatusConditionService():GetStatusSourcePlayer(targetModel, StatusConditions.Paint) == player
			)
		then
			multiplier *= paintConfig.incomingMagicDamageMultiplier or 1
		end
	end

	multiplier = math.min(multiplier, VULNERABILITY_CAP)

	-- Petrified (Medusa Head, 2026-10-30): its row's incoming multiplier,
	-- outside the cap like Melted.
	if targetModel:GetAttribute(STATUS_ATTRIBUTE_PREFIX .. StatusConditions.Petrified) == true then
		multiplier *= StatusConditionData[StatusConditions.Petrified].incomingDamageMultiplier or 1
	end

	-- Melted (Fire Breathing Friend, 2026-10-30): Burning and Poisoned with one
	-- of them from a Fire Breathing Friend owner. Outside the cap: it is the
	-- duo's whole payoff.
	if targetModel:GetAttribute(Attributes.Melted) == true then
		multiplier *= 1 + relicData(RelicNames["Fire Breathing Friend"], "meltedBonus", 0.40)
	end

	-- Blight, the weapon enchantment (2026-10-31): +15% to a target carrying
	-- ANY Status, every lane, outside the Shock cap like Petrified.
	return multiplier
end

-- GEAR in the ADDITIVE pool (2026-10-31), beside the relic modules: the
-- weapon enchantments and the gear lines (BonusStatData).
--   Weapon lane: Enflamed and the Weapon Damage lines on any worn piece
--   (one pool since 2026-11-02; they used to belong to the hitting weapon).
--   Arcane lane: Frostburst and the Arcane Damage lines while equipped.
--   Armor enchantments (2026-11-13): Weapon Mastery joins the weapon
--   lane, Arcane Mastery the arcane lane (ArmorEnchantmentService).
-- A spell Sword of the Epicredness made Weapon Damage is neither weapon's
-- hit; a shot Orinthian made Arcane reads as a spell here (isMagic already
-- flipped). Returns BONUS damage, like the modules.
function DamageService._gearDamageBonus(
	_self: typeof(DamageService),
	player: Player,
	damage: number,
	isMagic: boolean,
	isConvertedSpell: boolean,
	isMelee: boolean
): number
	-- Enchantment stats (2026-11-01 rules): always on from both equipped
	-- weapons, adding, whichever weapon is drawn (PlayerStatsService).
	local fraction = 0
	if isMagic then
		fraction += PlayerStatsService:GetEnchantmentStat(player, "ArcaneDamage")
		fraction += PlayerStatsService:GetGearStat(player, "ArcaneDamage")
		fraction += ArmorEnchantmentService:GetDamageBonus(player, true)
	elseif not isConvertedSpell then
		fraction += PlayerStatsService:GetEnchantmentStat(player, "WeaponDamage")
		fraction += PlayerStatsService:GetGearStat(player, "WeaponDamage")
		fraction += ArmorEnchantmentService:GetDamageBonus(player, false)
		-- A race's melee / ranged weapon bonus (RaceData: Dwarf, Elf).
		fraction += PlayerStatsService:GetGearStat(player, if isMelee then "MeleeDamage" else "RangedDamage")
	end
	return damage * fraction
end

-- The skill tree's conditional damage nodes (SkillTreeData, 2026-12-25),
-- in the same additive pool. Returns BONUS damage, like the modules.
--   Coup de Grace (Blaze)   melee, the target below LOW_TARGET_SHARE Health
--   Headhunter (Venom)      a ranged weapon hit on a CORRUPTED enemy
--                           (2026-12-25: "an Elite" at first; there are
--                           no Elites, the user's catch)
--   Clear Focus (Frost)     Arcane, the caster above HIGH_MANA_SHARE Mana
function DamageService._skillTreeConditionalBonus(
	_self: typeof(DamageService),
	player: Player,
	damage: number,
	humanoid: Humanoid,
	isMagic: boolean,
	isConvertedSpell: boolean,
	isMelee: boolean
): number
	local fraction = 0
	if isMagic then
		local focus = PlayerStatsService:GetGearStat(player, "HighManaArcaneDamage")
		if focus > 0 then
			local arcaneService = Blitz.OptionalService("ArcaneService")
			local arcane = arcaneService and arcaneService:GetPlayerArcaneData(player)
			if arcane and arcane.maxMana > 0 and arcane.mana / arcane.maxMana > HIGH_MANA_SHARE then
				fraction += focus
			end
		end
	elseif isConvertedSpell then
		return 0
	elseif isMelee then
		local coup = PlayerStatsService:GetGearStat(player, "LowHealthMeleeDamage")
		if coup > 0 and humanoid.MaxHealth > 0 and humanoid.Health / humanoid.MaxHealth < LOW_TARGET_SHARE then
			fraction += coup
		end
	else
		local headhunter = PlayerStatsService:GetGearStat(player, "EliteRangedDamage")
		local model = humanoid.Parent
		if headhunter > 0 and model and model:GetAttribute(Attributes.Corrupted) == true then
			fraction += headhunter
		end
	end
	return damage * fraction
end

-- Boss Damage lines (BonusStatData, 2026-11-02): against the mob spawned
-- as the floor's miniboss or boss (the spawn-side IsBoss / IsMiniboss
-- flags, like the reward chest), in the same additive pool. Returns BONUS
-- damage, like the modules.
function DamageService._bossDamageBonus(
	_self: typeof(DamageService),
	player: Player,
	damage: number,
	targetModel: Instance?
): number
	if typeof(targetModel) ~= "Instance" then
		return 0
	end
	local isBoss = targetModel:GetAttribute(Attributes.IsBoss) == true
		or targetModel:GetAttribute(Attributes.IsMiniBoss) == true
	if not isBoss then
		return 0
	end
	return damage * PlayerStatsService:GetGearStat(player, "BossDamage")
end

-- A DEAD PLAYER DEALS NOTHING, AND NOBODY DOES IN A CUTSCENE (2026-12-24,
-- the user's call: relics, the ones that find their own targets included,
-- kept hitting for a player who was down or watching a boss's entrance).
-- False while `player` is down or dead (LifeService's death state) and
-- while an encounter's cinematic holds the players (EncounterService
-- IsCutsceneActive). TakeDamage refuses every hit then, whatever dealt it
-- (a relic, a zone left behind, a status still ticking), and
-- RelicGimmickService holds its relics' own triggers on the same answer.
function DamageService.CanDealDamage(_self: typeof(DamageService), player: Player?): boolean
	if not player then
		return true
	end
	if LifeService:IsDeathState(player) then
		return false
	end
	local encounters = Blitz.OptionalService("EncounterService")
	if encounters and encounters.IsCutsceneActive and encounters:IsCutsceneActive() then
		return false
	end
	return true
end

function DamageService.TakeDamage(
	self: typeof(DamageService),
	player: Player,
	humanoid: Humanoid,
	damage: number,
	isMagic: boolean?,
	isStatusConditionDamage: boolean?,
	isMelee: boolean?,
	isRelicSourced: boolean?,
	-- Raw-damage callers (isStatusConditionDamage) normally suppress the
	-- on-hit particles; a caller that ticks slowly enough to want the
	-- normal impact feedback (Ghost Dragon, 1/sec) opts back in.
	showHitVFX: boolean?,
	-- Floating-number colour override for the raw-damage path.
	indicatorColor: Color3?,
	-- Sword of the Epicredness marker (set ONLY by onHitboxDamage): this
	-- weapon-flagged hit is a CONVERTED SPELL, so Orinthian's ranged
	-- conversion below must not touch it.
	isConvertedSpell: boolean?,
	-- Where the hit came from, for the knockback (a hitbox burst's
	-- centre, from onHitboxDamage). Nil = the attacker's position.
	hitOrigin: Vector3?
)
	if humanoid.Health <= 0 then
		return
	end
	local targetModel = humanoid.Parent
	if not targetModel or not targetModel:IsA("Model") then
		return
	end
	if not self:CanDealDamage(player) then
		return
	end
	-- Cutscene / scripted invulnerability: NO damage of any kind lands.
	-- THE ATTACKER IS TOLD (2026-12-03): "Invulnerable!" over the enemy, the
	-- line a player gets over their own head when a hit is refused on them.
	-- For every invulnerable enemy (a boss in its Spirit Orb, a miniboss
	-- mid-ambush, anything in a cutscene window), at most once per
	-- INVULNERABLE_NOTICE_SECONDS per attacker and enemy, so a fast weapon
	-- or a burn ticking on it is one line and not a stream of them.
	if targetModel:GetAttribute(Attributes.Invulnerable) == true then
		local now = GameClock.Now()
		local noticed = invulnerableNoticeAt[targetModel] or {}
		invulnerableNoticeAt[targetModel] = noticed
		if now - (noticed[player.Name] or 0) >= INVULNERABLE_NOTICE_SECONDS then
			noticed[player.Name] = now
			local anchor = targetModel:FindFirstChild("Head") or targetModel.PrimaryPart
			if anchor and anchor:IsA("BasePart") then
				TextIndicatorService:ShowIndicator(player, anchor, "Invulnerable!")
			end
		end
		return
	end

	-- Kill credit. Written only when it CHANGES: MobBase credits assists off
	-- HealthChanged by reading the attribute, so a same-value rewrite on
	-- every DoT tick was pure replication churn.
	if targetModel:GetAttribute(Attributes.SlainBy) ~= player.Name then
		targetModel:SetAttribute(Attributes.SlainBy, player.Name)
	end

	-- The player's last weapon / spell hit on this enemy (see lastWeaponHit).
	if not isStatusConditionDamage and not isRelicSourced then
		local hits = lastWeaponHit[targetModel] or {}
		lastWeaponHit[targetModel] = hits
		hits[player.Name] = {
			melee = isMelee == true and isMagic ~= true,
			weapon = isMagic ~= true,
			magic = isMagic == true,
			at = GameClock.Now(),
		}
	end

	-- Status condition damage (DoT) bypasses the whole pipeline: no
	-- amplifiers, no crit, no appliers, no hit sparks.
	if isStatusConditionDamage then
		-- The target's guard (Attributes.DamageTakenScale) holds for DoTs too.
		local tickScale = targetModel:GetAttribute(Attributes.DamageTakenScale)
		if type(tickScale) == "number" then
			damage *= tickScale
		end
		-- A tick that crit (Flaming Mace: StatusConditionService sets
		-- _statusTickCrit round its own call) shows as a Critical Hit.
		local tickCrit = DamageService._statusTickCrit == true
		if showHitVFX then
			DamageIndicatorService:ShowIndicator(player, targetModel, damage, tickCrit, indicatorColor, nil, nil, true)
		else
			DamageIndicatorService:ShowIndicatorNoHitVFX(
				player,
				targetModel,
				damage,
				tickCrit,
				indicatorColor,
				nil,
				nil,
				true
			)
		end
		self:_tallyDealt(player, damage)
		humanoid:TakeDamage(damage)
		-- Teddy Trap: "on ALL damage" -- a DoT tick is damage you dealt.
		self._onDamageModules["TeddyTrap"](player, damage)
		self:_postDamage(player, humanoid, false, true)
		return
	end

	-- ±10% per-hit variance, centralized so every caller gets it and the
	-- relic modules read the post-variance damage.
	damage = rollDamageVariance(damage)
	local relicSourced: boolean = isRelicSourced == true

	-- ONE relic snapshot and ONE target-status read for the whole hit; the
	-- modules and resolvers below read these instead of RelicService and
	-- the status attributes each.
	local snapshot = RelicService:GetRelicSnapshot(player)
	local statuses = self:GetTargetStatuses(targetModel)

	isMelee = isMelee or false

	-- Exactly "a gun shot": not arcane, not melee, not a relic burst, not a
	-- status tick (those returned above), and not a spell already converted
	-- the OTHER way by Sword of the Epicredness. Read once, BEFORE the
	-- Orinthian conversion flips isMagic, because a converted shot is still
	-- a bullet for everything below that cares about bullets.
	local isGunShot = not isMagic and not isMelee and not isRelicSourced and not isConvertedSpell

	self:_knockback(player, targetModel, isMelee == true, isGunShot, isMagic == true or hitOrigin ~= nil, hitOrigin)

	-- Orinthian Blaster 3777: ranged weapon hits are CONVERTED to Arcane
	-- Damage. Orinthian Blaster 3777: the shot deals Arcane; `isGunShot`
	-- stays true, so the ranged-conditional procs (Volleyball, Paint, the
	-- gun relics) keep seeing a shot.
	if isGunShot and DamageService.RelicCount(snapshot, RelicNames["Orinthian Blaster 3777"]) > 0 then
		isMagic = true
	end

	-- Blue Laser Scythe (2026-10-30): while Frostburst, a MELEE weapon hit
	-- becomes Arcane Damage (isMelee stays set, so LaserScythes can pay
	-- its +30% on exactly these hits).
	if
		isMelee
		and not isMagic
		and not isRelicSourced
		and DamageService.RelicCount(snapshot, RelicNames["Blue Laser Scythe"]) > 0
	then
		local casterRoot = getRoot.fromPlayer(player)
		if casterRoot and casterRoot:FindFirstChild(AuraNames.Frostburst) then
			isMagic = true
		end
	end

	-- UNTYPED-ONLY LANE (design call 2026-08-31): every relic-sourced
	-- burst — pumpkins, Fuse Bomb, Summer Fireworks, Ghost Dragon,
	-- Super Stomp Boots, Golem's Hammer tremors + barrier blast, Bundle
	-- of TNT, Lightning Horn, Zombie Bomb, Ice Breaker — scales with
	-- UNQUALIFIED "Damage" bonuses only (
	-- the hyperlasers, Abyss, target
	-- vulnerability). Weapon Damage / Magic Damage relics, the armor
	-- set's weapon amp, and CRITS never touch relic bursts.
	local untypedOnly = isRelicSourced == true

	-- ADDITIVE RELIC SUM. Each module internally gates itself and returns
	-- `damage x its fraction`, so the sum realizes base x (1 + Σ bonuses).
	local totalDamage = damage
		+ self._onDamageModules["FluffyUnicorn"](player, snapshot, humanoid, damage)
		-- The TYPED modules below zero out on the untyped lane.
		+ (if untypedOnly then 0 else self._onDamageModules["FlatDamageRelics"](player, snapshot, damage, isMagic))
		+ (if untypedOnly then 0 else self._onDamageModules["MysticalSigil"](player, snapshot, damage, isMagic))
		+ (if untypedOnly then 0 else self._onDamageModules["LaserScythes"](player, snapshot, damage, isMagic, isMelee))
		+ (if untypedOnly then 0 else self._onDamageModules["AuraDamage"](player, snapshot, damage, isMagic, isMelee))
		+ (
			if untypedOnly
				then 0
				else self._onDamageModules["RangedRelics"](
					player,
					snapshot,
					damage,
					isGunShot,
					statuses,
					targetModel
				)
		)

	-- Gear: the weapon enchantments (Enflamed / Frostburst), the Weapon /
	-- Arcane Mastery armor enchantments and the damage lines, additive
	-- with the relic sum. Typed: skipped on the untyped lane.
	if not untypedOnly then
		totalDamage += self:_gearDamageBonus(player, damage, isMagic == true, isConvertedSpell == true, isMelee == true)
		totalDamage += self:_bossDamageBonus(player, damage, targetModel)
		totalDamage += self:_skillTreeConditionalBonus(
			player,
			damage,
			humanoid,
			isMagic == true,
			isConvertedSpell == true,
			isMelee == true
		)
	end

	do
		-- Target-conditional relic bonuses join the SAME additive pool.
		totalDamage += damage * self:_sumTargetConditionalBonuses(
			player,
			snapshot,
			targetModel,
			statuses,
			isMagic,
			untypedOnly,
			isMelee
		)
		-- And the bonuses that read the ATTACKER's own state, on every lane.
		totalDamage += damage * self:_sumOwnerConditionalBonuses(player, snapshot)

		-- Then the mob's own vulnerability factor multiplies the total.
		totalDamage *= self:_targetVulnerabilityMultiplier(player, targetModel, isMagic, statuses)
		-- And its guard, if it has one (the Runic Puppeteer's Puppet Guard).
		local guardScale = targetModel:GetAttribute(Attributes.DamageTakenScale)
		if type(guardScale) == "number" then
			totalDamage *= guardScale
		end
	end

	-- TRUE "more" multipliers: Legendary and Cursed damage relics multiply
	-- the amplified total instead of joining the additive pool, so they are
	-- worth what their card says on any floor (MoreDamage.lua has the list).
	totalDamage *= self._onDamageModules["MoreDamage"](player, snapshot, isMagic == true, untypedOnly, isMelee == true)

	-- Greater Shrine "Power": one multiplier over the whole number, on
	-- EVERY lane -- weapon, arcane and relic bursts alike (it sits after
	-- the untyped-lane branches above on purpose). Run-scoped, stacks.
	totalDamage *= 1 + PlayerStatsService:GetGreaterShrineEffect(player, "Damage")

	-- The relic achievements' hit counts (2026-12-25): a spell's own hit
	-- on a Chilled enemy now, a Critical Hit on a Shocked one below.
	local unlocks: any = if statuses.isChilled or statuses.isShocked
		then Blitz.OptionalService("RelicUnlockService")
		else nil
	if unlocks and isMagic and not relicSourced and statuses.isChilled then
		unlocks:AddFeat(player, "ChilledSpellHits")
	end

	local critChance, critMultiplier = self:GetCritParameters(player, isMagic, isMelee, targetModel, snapshot, statuses)
	if untypedOnly then
		critChance = -1 -- relic bursts never crit on the untyped lane
	elseif DamageService._relicPushDepth == 0 then
		-- A forced crit (ForceNextCrit): a weapon's or a spell's own hit
		-- spends the arm its lane matches and crits for certain. The
		-- gimmicks' typed hits run under WithRelicKnockback and pass it by.
		local forced = self:_consumeForcedCrit(player, isMelee == true, isMagic == true, targetModel)
		if forced then
			if not forced.noCrit then
				critChance = 100
			end
			totalDamage *= 1 + (forced.damageBonus or 0)
			if forced.onHit then
				forced.onHit(targetModel)
			end
		end
		-- A spell's own crit damage bonus (WithSpellCritBonus: Chidori).
		if isMagic and DamageService._spellCritBonus > 0 then
			critMultiplier += DamageService._spellCritBonus
		end
	end

	local mobName = targetModel.Name
	local isProjectileResistant = MobData[mobName] and MobData[mobName].isProjectileResistant or false
	local isMagicResistant = MobData[mobName] and MobData[mobName].isMagicResistant or false

	-- Damage-type resistances (MobData flags): x0.5 vs the resisted
	-- type, grey number, matching resist sound on the client. RELIC-SOURCED
	-- damage bypasses both: a relic's listed number is what it deals —
	-- previously TNT / tremor / Ghost Dragon (neither melee nor arcane) were
	-- silently halved by projectile-resistant mobs via the not-melee-not-
	-- arcane bucket below. Projectile resistance is against BULLETS: a spell
	-- Sword of the Epicredness turned into weapon damage is not one, and it
	-- landed in the not-melee-not-arcane bucket the same way until it was
	-- excluded here.
	local isMagicResistedHit = isMagicResistant and isMagic and not isRelicSourced
	local isResistedHit = (
		isProjectileResistant
		and not isMelee
		and not isMagic
		and not isRelicSourced
		and not isConvertedSpell
	) or isMagicResistedHit

	-- A GUARDED hit (2026-12-20, the user's call): a mob taking less than
	-- full damage (Attributes.DamageTakenScale under 1, the Runic
	-- Puppeteer's Puppet Guard) shows every hit as resisted -- the grey
	-- number and the resist sound -- whatever its kind. Already scaled
	-- above: no further cut here.
	local takenScale = targetModel:GetAttribute(Attributes.DamageTakenScale)
	local isGuardedHit = type(takenScale) == "number" and takenScale < 1

	-- Number colour by damage kind: resisted grey > arcane purple > weapon
	-- orange (melee and ranged both — anything that isn't relic-sourced)
	-- > relic white. Crit gold overrides all of these on the client.
	local hitColor: Color3? = if isResistedHit or isGuardedHit
		then RESISTED_COLOR3
		elseif isMagic then MAGIC_COLOR3
		elseif not isRelicSourced then WEAPON_COLOR3
		else nil
	local resistKind: ("Magic" | "Projectile")? = if isMagicResistedHit
		then "Magic"
		elseif isResistedHit or isGuardedHit then "Projectile"
		else nil

	-- A gun shot draws its own BulletImpact where the bullet landed, so the
	-- generic HitFX sparks are dropped for it: two bursts on one hit read
	-- as a double impact. Melee and arcane keep the sparks.
	--
	-- Done with a trailing `sparks = false` on the normal ShowIndicator,
	-- NOT via ShowIndicatorNoHitVFX: that one never fires the VFX signal
	-- at all, and the client does its damage highlight FLASH inside that
	-- same signal's handler -- so bullets lost the flash along with the
	-- sparks. Explicit parameters rather than varargs, so the flag lands
	-- in its slot even when a caller omits resistKind.
	local function showIndicator(
		indicatorPlayer: Player,
		model: Model,
		shownDamage: number,
		critical: boolean,
		color: Color3?,
		melee: boolean?,
		resist: ("Magic" | "Projectile")?
	)
		local sparks = if isGunShot then false else nil
		DamageIndicatorService:ShowIndicator(
			indicatorPlayer,
			model,
			shownDamage,
			critical,
			color,
			melee,
			resist,
			nil,
			sparks
		)
	end

	if isResistedHit then
		if math.random() * 100 <= critChance then
			local combinedDamage = math.round(totalDamage * critMultiplier)
			if unlocks and statuses.isShocked then
				unlocks:AddFeat(player, "ShockedCrits")
			end
			showIndicator(
				player,
				targetModel,
				math.round(combinedDamage * PROJECTILE_RESISTANCE_SCALAR),
				true,
				hitColor,
				isMelee,
				resistKind
			)

			self:_tallyDealt(player, math.round(combinedDamage * PROJECTILE_RESISTANCE_SCALAR))
			humanoid:TakeDamage(math.round(combinedDamage * PROJECTILE_RESISTANCE_SCALAR))
			-- Teddy Trap lifesteal reads the amount that actually landed.
			self._onDamageModules["TeddyTrap"](player, math.round(combinedDamage * PROJECTILE_RESISTANCE_SCALAR))
			self:_postDamage(
				player,
				humanoid,
				true,
				relicSourced,
				isGunShot,
				isMelee,
				isMagic,
				math.round(combinedDamage * PROJECTILE_RESISTANCE_SCALAR)
			)
			return
		end

		showIndicator(
			player,
			targetModel,
			math.round(totalDamage * PROJECTILE_RESISTANCE_SCALAR),
			false,
			hitColor,
			isMelee,
			resistKind
		)
		self:_tallyDealt(player, math.round(totalDamage * PROJECTILE_RESISTANCE_SCALAR))
		humanoid:TakeDamage(math.round(totalDamage * PROJECTILE_RESISTANCE_SCALAR))
		self._onDamageModules["TeddyTrap"](player, math.round(totalDamage * PROJECTILE_RESISTANCE_SCALAR))
		self:_postDamage(
			player,
			humanoid,
			false,
			relicSourced,
			isGunShot,
			isMelee,
			isMagic,
			math.round(totalDamage * PROJECTILE_RESISTANCE_SCALAR)
		)
	else
		if math.random() * 100 <= critChance then
			local combinedDamage = math.round(totalDamage * critMultiplier)
			if unlocks and statuses.isShocked then
				unlocks:AddFeat(player, "ShockedCrits")
			end

			showIndicator(player, targetModel, combinedDamage, true, hitColor, isMelee, resistKind)
			self:_tallyDealt(player, combinedDamage)
			humanoid:TakeDamage(combinedDamage)
			self._onDamageModules["TeddyTrap"](player, combinedDamage)
			self:_postDamage(player, humanoid, true, relicSourced, isGunShot, isMelee, isMagic, combinedDamage)
			return
		end

		showIndicator(player, targetModel, math.round(totalDamage), false, hitColor, isMelee, resistKind)

		self:_tallyDealt(player, math.round(totalDamage))
		humanoid:TakeDamage(math.round(totalDamage))
		self._onDamageModules["TeddyTrap"](player, math.round(totalDamage))
		self:_postDamage(player, humanoid, false, relicSourced, isGunShot, isMelee, isMagic, math.round(totalDamage))
	end
end

-- True when `playerName`'s last weapon or spell hit on `model` was a melee
-- weapon hit, no more than `window` seconds ago.
function DamageService.LastHitWasMelee(
	_self: typeof(DamageService),
	model: Model,
	playerName: string,
	window: number
): boolean
	local hits = lastWeaponHit[model]
	local hit = hits and hits[playerName]
	return hit ~= nil and hit.melee and GameClock.Now() - hit.at <= window
end

-- True when `playerName`'s last weapon or spell hit on `model` was a
-- WEAPON hit, melee or ranged (not a spell), no more than `window` seconds
-- ago (Trick Or Trap's Weapon Takedowns, 2026-11-05).
function DamageService.LastHitWasWeapon(
	_self: typeof(DamageService),
	model: Model,
	playerName: string,
	window: number
): boolean
	local hits = lastWeaponHit[model]
	local hit = hits and hits[playerName]
	return hit ~= nil and hit.weapon == true and GameClock.Now() - hit.at <= window
end

-- What `playerName`'s last weapon or spell hit on `model` was, no more
-- than `window` seconds ago: "Melee", "Ranged" (a ranged weapon), "Arcane"
-- (Arcane Damage), or nil (2026-11-06, the Codex's takedown feats).
function DamageService.LastHitKind(
	_self: typeof(DamageService),
	model: Model,
	playerName: string,
	window: number
): string?
	local hits = lastWeaponHit[model]
	local hit = hits and hits[playerName]
	if hit == nil or GameClock.Now() - hit.at > window then
		return nil
	end
	if hit.magic then
		return "Arcane"
	end
	return if hit.melee then "Melee" else "Ranged"
end

--[ Initializers ]--

function DamageService.Start(self: typeof(DamageService))
	for _, damageModule in (script:GetChildren()) do
		self._onDamageModules[damageModule.Name] = (require :: any)(damageModule)
	end
	for _, moduleName in REQUIRED_DAMAGE_MODULES do
		assert(
			self._onDamageModules[moduleName] ~= nil,
			`[DamageService] on-hit module "{moduleName}" is missing under DamageService`
		)
	end

	PlayerEventService.OnPlayerRemoved:Connect(function(player: Player)
		self._stormExtendLast[player.UserId] = nil
		self._recentDamageTaken[player.UserId] = nil
		self._forcedCrits[player.UserId] = nil
		self._runDamageDealt[player.UserId] = nil
		self._runDamageTaken[player.UserId] = nil
		self._lastStandSpent[player.UserId] = nil
		self._lastCombatAt[player.UserId] = nil
	end)

	-- Second Wind (skill tree, Earth): once a second, a living player who
	-- has neither dealt nor taken a hit for OUT_OF_COMBAT_SECONDS regains
	-- their node's share of Max Health.
	task.spawn(function()
		while true do
			GameClock.Wait(1)
			local now = GameClock.Now()
			for _, player in Players:GetPlayers() do
				local share = PlayerStatsService:GetGearStat(player, "OutOfCombatRegen")
				local character = player.Character
				local humanoid = character and character:FindFirstChildOfClass("Humanoid")
				if
					share > 0
					and character
					and humanoid
					and humanoid.Health > 0
					and humanoid.Health < humanoid.MaxHealth
					and character:GetAttribute(Attributes.Death) ~= true
					and now - (self._lastCombatAt[player.UserId] or 0) >= OUT_OF_COMBAT_SECONDS
				then
					-- Quiet (the lifesteal flag): no heal flourish every second.
					PlayerStatsService:ApplyHealing(player, humanoid.MaxHealth * share, nil, true)
				end
			end
		end
	end)

	-- Last Stand comes back with every floor.
	local dungeonService = Blitz.OptionalService("DungeonService")
	if dungeonService then
		dungeonService.Signals.OnFloorReady:Connect(function()
			table.clear(self._lastStandSpent)
		end)
	end
end

return DamageService
