--!strict
--[[
    Author(s):
    Module: RelicService.lua
    Description:
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Exports & Types & Defaults ]--

local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local VFXService = require(ServerScriptService.Services.VFXService)
local IgnoreListService = require(ServerScriptService.Submodules.Core.Source.Services.IgnoreListService)
local DodgeService = require(ServerScriptService.Submodules.Core.Source.Services.DodgeService)
local DamageIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.DamageIndicatorService)
local PlayerStatsService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerStatsService)
local RelicNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Relic)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local RelicRollConfig = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicRollConfig)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local RelicStackData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicStackData)
local ItemRarity = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ItemRarity)

local LootPlan = require(ReplicatedStorage.Submodules.Core.Libraries.LootPlan)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local ElementTrees = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ElementTrees)
local RelicCombo = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicCombo)
local HumanoidProperties = require(ReplicatedStorage.Submodules.Core.Shared.Data.HumanoidProperties)
local findFloorBelow = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.findFloorBelow)

-- Incremental Relics
local Fireworks = require(script.Incremental.Fireworks)
local GhostDragon = require(script.Incremental.GhostDragon)
local SuperStompBoots = require(script.Incremental.SuperStompBoots)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

-- DropService requires this module at load, so this side reaches it
-- lazily: required on first use, once both modules exist.
local dropServiceLazy: any = nil
local function getDropService(): any
	if dropServiceLazy == nil then
		dropServiceLazy = (require :: any)(ServerScriptService.Services.DropService)
	end
	return dropServiceLazy
end

-- EncounterService requires this module at load, so this side reaches it
-- lazily: required on first use, once both modules exist.
local encounterServiceLazy: any = nil
local function getEncounterService(): any
	if encounterServiceLazy == nil then
		encounterServiceLazy = (require :: any)(ServerScriptService.Services.EncounterService)
	end
	return encounterServiceLazy
end

-- DungeonService is never required here: consumers reach it through
-- Blitz.OptionalService at call time or its signals (the service graph runs
-- one way; see Docs/Architecture.md),
-- and only the Dungeons place mounts it, so every use asks Blitz for it
-- by name at call time (Blitz.OptionalService) and skips the work when it
-- is absent.

-- One owned relic as DamageService's hit path reads it (GetRelicSnapshot).
-- `effect` is the callback's value, resolved ONCE when the snapshot is
-- built; `live` entries carry no effect and must be resolved through
-- GetRelicEffect on every read (see LIVE_EFFECT_RELICS).
export type RelicSnapshotEntry = { count: number, effect: any?, live: boolean }
export type RelicSnapshot = { player: Player, relics: { [string]: RelicSnapshotEntry } }

local RelicService = {
	Name = "RelicService",
	Dependencies = {
		PlayerEventService,
		VFXService,
		IgnoreListService,
		DodgeService,
		DamageIndicatorService,
		PlayerStatsService,
	} :: { any },

	_relicLimitRegistry = {},
	-- [userId][relicName] = count held.
	_relicRegistry = {} :: { [number]: { [string]: number } },
	-- [userId][relicName] = { id, name } — who ORIGINALLY put this relic
	-- on the floor, carried forward through every hand-off so the owner
	-- tag never becomes "whoever dropped it last".
	--
	-- Tracked per PLAYER rather than per item because a relic has no
	-- instance identity: the registry is a name and a count, so there is
	-- nothing to hang the origin on the way gear hangs it on its entry.
	-- Recorded when a public relic is picked up (Server/Components/Relic)
	-- and read back when that player drops it again.
	_relicOrigins = {},
	_incrementalCount = 0,
	_incrementalRegistry = {} :: { [number]: number },
	-- [userId] = true while the player owns at least one INCREMENTAL_RELICS
	-- entry. The 1 Hz tick walks this set, not every registry.
	_incrementalOwners = {} :: { [number]: boolean },
	-- [userId] = the owned-relic snapshot the hit path reads. Built lazily
	-- by GetRelicSnapshot and dropped on every registry write, so a hit
	-- costs one table read per relic instead of a registry walk plus a
	-- callback call each.
	_relicSnapshots = {} :: { [number]: RelicSnapshot },
	-- [userId] = an explicit relic cap for this run (SetRelicSlots: the
	-- chat command). Nil = the tier's own (GetRelicSlots). Reset with the
	-- registry, never saved.
	_relicSlots = {} :: { [number]: number },
	_activeRegistry = {},
	_relicsList = {},
}

--[ Imports ]--

--[ Constants ]--

-- Default weighted rarity for relic rolls. Aligned with GDD §10.7 ability
-- chest rates. Callers (shrines, boss rewards, etc.) can pass their own
-- weights table to RollRandomRelic for custom distributions:
--   GDD Greater Shrine: { Rare=65, Epic=30, Legendary=5 }

-- THE RELIC CAP (2026-11-24; none from 2026-11-12): a player may hold
-- as many DISTINCT relics as the run's tier opens (DifficultyData
-- relicSlots: Easy 4, Normal 5, Hard 6, Nightmare 7). GetRelicSlots is
-- the number, CanAcceptRelic the rule; every relic source refuses a
-- capped player until they drop one from the tray. A relic someone else
-- dropped is an ordinary pickup under the same cap (the separate
-- 3-per-run Blessing limit went with this).

-- PURE RANDOM SELECTION -- rarity is rolled from the run-stage table in
-- Shared/Data/RelicRollConfig (tree first since 2026-10-31), then uniformly from that
-- rarity. No build weighting of any kind.

-- Build rarity buckets from RelicData once at module load. Each bucket holds
-- the list of relic names available at that rarity, so RollRandomRelic can
-- do an O(1) random pick after the weighted rarity roll.
local relicsByRarity: { [string]: { string } } = {}
for relicName, data in RelicData do
	local rarity = data.rarity
	if not relicsByRarity[rarity] then
		relicsByRarity[rarity] = {}
	end
	table.insert(relicsByRarity[rarity], relicName)
end

-- The relics the 1 Hz incremental tick exists for. Owning any of them puts
-- a player in _incrementalOwners; owning none keeps the tick idle.
local INCREMENTAL_RELICS: { string } = { RelicNames["Summer Fireworks"], RelicNames.Phoenix }

-- Relics whose callback must NOT be pre-resolved into a snapshot: Ghost
-- Dragon's callback builds its rig as a side effect (the health-reading
-- hyperlasers were here until 2026-10-30). (Every `active`
-- relic is treated the same way — those callbacks are pickup side
-- effects, not values.)
local LIVE_EFFECT_RELICS: { [string]: boolean } = {
	[RelicNames.Phoenix] = true,
}

--[ Properties ]--

RelicService.Signals = {
	OnRelicsUpdated = Signal.new(),
}

--[ Private Functions ]--

-- Destroys the player's Ghost Dragon visual if it exists. The part lives at
-- workspace.IgnoreInstances.ArcaneSpells.GhostDragon_<userId> (parented there
-- — instead of under the character — so Model:PivotTo on the character can't
-- mangle its rotation during encounter teleports). Because it's outside the
-- character tree, it does NOT get destroyed on character respawn the way a
-- character-parented part would; we have to clean it up explicitly on
-- CharacterRemoving (the next relic tick will recreate it bound to the
-- fresh HRP) and on PlayerRemoving.
function RelicService._cleanupGhostDragon(_self: typeof(RelicService), userId: number)
	local ignoreInstances = workspace:FindFirstChild("IgnoreInstances")
	local arcaneSpells = ignoreInstances and ignoreInstances:FindFirstChild("ArcaneSpells")
	if not arcaneSpells then
		return
	end
	local part = arcaneSpells:FindFirstChild("GhostDragon_" .. userId)
	if part then
		part:Destroy()
	end
end

function RelicService._fireworks(self: typeof(RelicService), userId: number)
	local player = Players:GetPlayerByUserId(userId)
	-- A userId still in the books whose Player has gone: an error here
	-- would kill the tick thread for everyone, permanently.
	if not player then
		return
	end
	-- Periodic relics (Fireworks, Ghost Dragon) never fire into a cutscene.
	if
		getEncounterService()
		and getEncounterService().IsCutsceneActive
		and getEncounterService():IsCutsceneActive()
	then
		return
	end

	local fireworkCount = self:GetSpecificRelicRegistry(player, RelicNames["Summer Fireworks"])
	local ghostDragonCount = self:GetSpecificRelicRegistry(player, RelicNames.Phoenix)

	if
		fireworkCount ~= 0 and (self._incrementalRegistry[userId] % RelicData["Summer Fireworks"].data.interval == 0)
	then
		-- The Incremental modules type their instances loosely (a bare
		-- setmetatable), so the method calls go through `any`.
		local fireworks: any = Fireworks.new(
			player,
			self:GetRelicEffect(player, RelicNames["Summer Fireworks"]) :: number,
			self,
			VFXService,
			IgnoreListService
		)
		fireworks:InvokeFireworks()
	end

	if
		ghostDragonCount ~= 0
		and self._incrementalRegistry[userId] % RelicData[RelicNames.Phoenix].data.minInterval == 0
	then
		local ghostDragon: any = GhostDragon.new(
			player,
			self:GetSpecificRelicRegistry(player, RelicNames.Phoenix),
			self,
			VFXService,
			IgnoreListService
		)
		ghostDragon:InvokeGhostDragon()
	end
end

function RelicService._incrementalRelicEffects(self: typeof(RelicService))
	-- Nobody owns an incremental relic: nothing to tick.
	if next(self._incrementalOwners) == nil then
		return
	end

	for userId in self._incrementalOwners do
		self._incrementalRegistry[userId] = (self._incrementalRegistry[userId] or 0) + 1

		self:_fireworks(userId)

		-- 600, not 100 (audit 2026-11-28): 100 is not a multiple of the
		-- Fireworks' 3 s interval, so one gap in every 100 s ran to 4 s.
		-- 600 divides by every interval from 1 to 6.
		if self._incrementalRegistry[userId] >= 600 then
			self._incrementalRegistry[userId] = 0
		end
	end
end

-- Re-derives the player's _incrementalOwners membership from their
-- registry. Called after every registry write.
function RelicService._refreshIncrementalOwner(self: typeof(RelicService), player: Player)
	local registry = self._relicRegistry[player.UserId]
	local owns = false
	if registry then
		for _, relicName in INCREMENTAL_RELICS do
			if (registry[relicName] or 0) > 0 then
				owns = true
				break
			end
		end
	end
	if owns then
		self._incrementalOwners[player.UserId] = true
	else
		self._incrementalOwners[player.UserId] = nil
	end
end

-- Drops the player's cached snapshot; the next GetRelicSnapshot rebuilds
-- it. Called after every registry write.
function RelicService._invalidateRelicSnapshot(self: typeof(RelicService), userId: number)
	self._relicSnapshots[userId] = nil
end

--[ Public Functions ]--

function RelicService.GetRelicLimitRegistry(self: typeof(RelicService), relicName: string)
	return self._relicLimitRegistry[relicName]
end

function RelicService.SetRelicLimitRegistry(self: typeof(RelicService), relicName: string, limit: number)
	self._relicLimitRegistry[relicName] = limit
end

function RelicService.GetRelicActiveModule(self: typeof(RelicService), player: Player, moduleName: string)
	if self._activeRegistry[moduleName] == nil then
		return
	end

	self._activeRegistry[moduleName].new(player):Invoke()
end

-- Single fan-out for "player perfect-dodged something". Used to be
-- inlined at every perfect-dodge call site (melee mob swing dodge,
-- projectile dodge) which made it hard to add new relic effects that
-- needed the same trigger. Now each perfect-dodge site calls this
-- one method and any new relic just adds another branch here.
--
-- Currently triggers:
--   * Experimental Jetpack — 2s invulnerable jetpack
--   * the gimmick trees (RelicGimmickService.OnPerfectDodge): the Katana's
--     prime (2026-11-01)
--
-- Jetpack is gated internally via its own active-module ownership
-- check, so calling this on every perfect dodge is always safe.
--
-- Attack Doge USED to flag DamageService for a forced crit on the
-- next non-arcane hit, and later became a target-HP damage module.
-- Both designs were scrapped — it is now a crit-chance relic whose
-- Adrenaline proc rides DamageService:_postDamage's `wasCrit`, so it
-- needs no perfect-dodge hook either way.
-- The perfect-dodge burst (GameAssets.VFX.DodgeVFXPart), for everyone: a
-- BROADCAST (RelicNetwork.PerfectDodgeBurst) naming the dodger the moment
-- the perfect dodge registers. Each client places it on the dodger's root
-- as IT sees it and emits on the same frame (RelicController). The server
-- sends no CFrame: mid-roll its copy of the root trails the client's, and
-- a server-read position landed the burst back where the roll began.
local function playPerfectDodgeVFX(player: Player)
	RelicNetwork.PerfectDodgeBurst.FireAll(player)
end

function RelicService.OnPlayerPerfectDodged(self: typeof(RelicService), player: Player)
	-- The burst first: this is the one server-side fan-out every perfect
	-- dodge path (melee, projectile, hitbox) runs through.
	playPerfectDodgeVFX(player)

	-- The Experimental Jetpack's unlock feat (2026-11-06).
	local unlocks = Blitz.OptionalService("RelicUnlockService")
	if unlocks then
		unlocks:AddFeat(player, "PerfectDodges")
	end

	-- Jetpack proc — existing behavior, kept identical. GetRelicActiveModule
	-- internally checks ownership before invoking.
	self:GetRelicActiveModule(player, "Jetpack")

	-- The gimmick trees (2026-11-01): the Katana primes its owner here.
	local gimmicks = Blitz.OptionalService("RelicGimmickService")
	if gimmicks then
		gimmicks:OnPerfectDodge(player)
	end

	-- The element rework removed the other perfect-dodge relics (Speedy
	-- Shoes' Adrenaline died with that aura; Robloxian Battle Shield now
	-- procs on ARCANE USE via VFXService -> ShieldService).
end

-- Server-side effective BASE walkspeed — the authoritative mirror of
-- the client helper Shared/Functions/Movement/getEffectiveBaseWalkSpeed
-- (keep the two in sync):
--   baseline + flat base-walkspeed relic callbacks (Speed Coil) + the
--   WalkSpeedBonus stat attribute (PlayerStatsService —
--   Astral Cloak's +5).
-- Jetpack flight multiplies its own ×1.5 on top at its call sites.
local BASE_WALKSPEED_RELICS = {
	RelicNames["Speed Coil"],
}
-- Slateskin Potion no longer slows (2026-10-27): its drawback is a single
-- dodge stack (DodgeService). Keep in sync with the client mirror,
-- getEffectiveBaseWalkSpeed.

function RelicService.GetEffectiveBaseWalkSpeed(self: typeof(RelicService), player: Player): number
	local total = HumanoidProperties.WalkSpeed
	for _, relicName in BASE_WALKSPEED_RELICS do
		if self:GetSpecificRelicRegistry(player, relicName) > 0 then
			total += self:GetRelicEffect(player, relicName) or 0
		end
	end
	total += player:GetAttribute("WalkSpeedBonus") or 0

	return total
end

--[ Replication ]--

-- ONE player's relics to every client (Relic.blink RelicsReplicated): the
-- typed delta, keyed by UserId, which every client merges into its own
-- cache. A joining client is seeded with the whole table once
-- (_sendRelicRegistrySnapshot). Before this every change pushed ALL players'
-- registries to ALL clients as two untyped tables.
function RelicService._replicateRelics(self: typeof(RelicService), player: Player)
	RelicNetwork.RelicsReplicated.FireAll({
		UserId = player.UserId,
		Registry = self._relicRegistry[player.UserId] or {},
		List = self._relicsList[player.UserId] or {},
	})
end

-- A player left: every client drops their entry.
function RelicService._replicateRelicsRemoved(_self: typeof(RelicService), player: Player)
	RelicNetwork.RelicsReplicated.FireAll({
		UserId = player.UserId,
		Registry = {},
		List = {},
		Removed = true,
	})
end

-- The whole table, to ONE joining client (Relic.blink RelicsSnapshot). The
-- deltas that follow keep it current; nothing is ever replayed.
function RelicService._sendRelicRegistrySnapshot(self: typeof(RelicService), player: Player)
	local snapshot: { [number]: { Registry: { [string]: number }, List: { string } } } = {}
	for userId, registry in self._relicRegistry do
		snapshot[userId] = { Registry = registry, List = self._relicsList[userId] or {} }
	end
	RelicNetwork.RelicsSnapshot.Fire(player, snapshot)
end

function RelicService.GetRelicsRegistry(self: typeof(RelicService), player: Player)
	return table.clone(self._relicRegistry[player.UserId] or {})
end

function RelicService.GetSpecificRelicRegistry(self: typeof(RelicService), player: Player, relic: string)
	return self._relicRegistry[player.UserId] and self._relicRegistry[player.UserId][relic] or 0
end

-- The player's owned relics with each callback's value already resolved,
-- for the per-hit readers in DamageService. Cached per player; rebuilt on
-- the first read after any registry write. Only owned relics (count > 0)
-- appear, so "not in the snapshot" reads as "not owned". Entries in
-- LIVE_EFFECT_RELICS (or `active` relics) are listed with `live = true`
-- and NO effect: readers resolve those through GetRelicEffect per hit.
function RelicService.GetRelicSnapshot(self: typeof(RelicService), player: Player): RelicSnapshot
	local userId = player.UserId
	local snapshot = self._relicSnapshots[userId]
	-- Same Player object, or the entry belongs to a previous session under
	-- this userId and must be rebuilt.
	if snapshot and snapshot.player == player then
		return snapshot
	end

	local relics: { [string]: RelicSnapshotEntry } = {}
	local registry = self._relicRegistry[userId]
	if registry then
		for relicName, count in registry do
			if count <= 0 then
				continue
			end
			local data = RelicData[relicName]
			local live = LIVE_EFFECT_RELICS[relicName] == true or (data ~= nil and data.active == true)
			relics[relicName] = {
				count = count,
				effect = if live or data == nil then nil else data.callback(player, count),
				live = live,
			}
		end
	end

	local built: RelicSnapshot = { player = player, relics = relics }
	self._relicSnapshots[userId] = built
	return built
end

-- Grants a relic to the player. Per the single-stack design rule,
-- this is a HARD NO-OP if the player already owns the relic at the
-- per-rarity cap (which is 1 for every rarity — see RelicStackData).
--
-- The earlier implementation relied on math.clamp to enforce the cap,
-- which kept the count correct but ran the relic's active callback on
-- EVERY pickup attempt regardless. That meant a second Cheeseburger
-- pickup re-applied the +20% MaxHealth bonus, and any future active
-- relic would silently double-dip its side effect on duplicate pickup.
-- The early return below makes the cap enforce side effects too, not
-- just the registry number.
--
-- We also skip firing OnReplicateRelics / OnRelicsUpdated when nothing
-- changed. Listeners (DodgeService for Gravity Coil, UI controllers
-- for the relic tray, …) subscribe to those signals; a no-op pickup
-- shouldn't wake them up.
function RelicService.AddRelicsRegistry(
	self: typeof(RelicService),
	player: Player,
	relic: string,
	count: number
): boolean
	local registry = self._relicRegistry[player.UserId]

	if not registry then
		self._relicRegistry[player.UserId] = {}
		registry = self._relicRegistry[player.UserId]
	end

	-- Single-stack guard. Return BEFORE adding to the visible relics
	-- list / firing replication so a redundant pickup is silent.
	local cap = RelicStackData[RelicData[relic].rarity] or 1
	local currentCount = registry[relic] or 0
	if currentCount >= cap then
		return false
	end

	-- Relic cap backstop. Pickup paths check CanAcceptRelic FIRST and
	-- show the refusal without consuming anything; this guard only
	-- catches grant paths that skipped it.
	if not self:CanAcceptRelic(player, relic) then
		return false
	end

	if table.find(self._relicsList[player.UserId], relic) == nil then
		table.insert(self._relicsList[player.UserId], relic)
	end

	registry[relic] = math.clamp(currentCount + count, 0, cap)
	self:_invalidateRelicSnapshot(player.UserId)
	self:_refreshIncrementalOwner(player)

	if RelicData[relic].active then
		RelicData[relic].callback(player, registry[relic])
	end

	self:_replicateRelics(player)

	RelicService.Signals.OnRelicsUpdated:Fire(player, relic, registry[relic], self._relicsList)
	self:_publishOwnedRelicCount(player)
	-- Ticks on EVERY successful pickup, including one that only deepens a
	-- stack. OwnedRelicCount cannot serve this: it is the number of
	-- DISTINCT relics held, so a stacking
	-- pickup leaves it unchanged and a listener watching it for "I gained
	-- something" silently misses those.
	player:SetAttribute(Attributes.RelicsGained, ((player:GetAttribute(Attributes.RelicsGained) :: number?) or 0) + 1)
	return true
end

-- The "a relic just left this player" flourish, visible to EVERYONE:
-- the RemoveRelicShockwave VFX part cloned to the character's HRP and
-- burst once (server-side clone — it replicates on its own). Called
-- by the tray's Destroy and the Merchant's sell (EventService).
-- Same one-shot recipe as AuraService's aura shockwaves.
function RelicService.PlayRelicRemovedFX(_self: typeof(RelicService), player: Player)
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not hrp then
		return
	end
	local vfxFolder = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	local template = vfxFolder and vfxFolder:FindFirstChild("RemoveRelicShockwave")
	if not template then
		warn("[RelicService] Missing GameAssets.VFX.RemoveRelicShockwave")
		return
	end
	-- Cloned as a WHOLE PART and left where it spawned — a ground
	-- shockwave, not a rider. Parenting the template's attachment into
	-- the HRP instead was tried and reverted (same call as the aura
	-- shockwaves): riding the character made the burst read wrong, since
	-- an attachment inherits the HRP's orientation and drags the ground
	-- plane around with the player.
	local shockwave = template:Clone()
	if shockwave:IsA("BasePart") then
		shockwave.Anchored = true
		shockwave.CanCollide = false
		shockwave.CanQuery = false
	end
	shockwave:PivotTo(hrp.CFrame)
	shockwave.Parent = workspace.IgnoreInstances.ArcaneSpells
	-- Parent FIRST, burst SECOND — :Emit on an unparented emitter is
	-- silently discarded.
	for _, descendant in shockwave:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			descendant:Emit(2)
		end
	end
	GameClock.Debris(shockwave, 3)
end

-- Tray DROP: the ring around the player the relic lands in (a random
-- bearing at a random distance between the two), and where the toss
-- starts (chest height, so the arc reads as thrown, not spawned).
-- Scattered rather than always straight ahead: dropping several relics
-- in a row used to pile them on one spot, and the top one hid the rest.
local DROP_RELIC_MIN_RADIUS_STUDS = 4
local DROP_RELIC_MAX_RADIUS_STUDS = 8
local DROP_RELIC_ORIGIN_UP_STUDS = 2
-- Floor find under the player for the landing height (relic drops sit a
-- fixed offset above TargetPosition, client-side). Fallback when no
-- Floor is under them: an R15 root sits about this far above the ground.
local DROP_RELIC_FLOOR_CAST_UP = 5
local DROP_RELIC_FLOOR_CAST_DEPTH = 50
local DROP_RELIC_ROOT_ABOVE_FLOOR = 3

-- Remembers who ORIGINALLY dropped a relic this player has just picked
-- up off the floor, so dropping it again re-stamps THEIR name rather
-- than this player's. Called by the Relic component on an accepted
-- pickup; a nil origin (a machine offer, an event reward, mob loot)
-- clears any stale note, making the next drop the item's first.
function RelicService.SetRelicOrigin(
	self: typeof(RelicService),
	player: Player,
	relicName: string,
	originId: number?,
	originName: string?
)
	local origins = self._relicOrigins[player.UserId]
	if not origins then
		origins = {}
		self._relicOrigins[player.UserId] = origins
	end
	if type(originId) == "number" and type(originName) == "string" then
		origins[relicName] = { id = originId, name = originName }
	else
		origins[relicName] = nil
	end
end

-- Player-initiated DROP from the relic tray: the relic leaves the
-- registry and lands on the floor ahead of the player as a PUBLIC drop
-- (DropService, Attributes.PublicDrop) that anyone can pick back up, the
-- dropper included. Nothing is paid (that is the Merchant's SELL in
-- EventService) and nothing is lost. Cursed relics are refused: their
-- drawback is the price of their payoff, and dropping one would make
-- the trade-off free. Validated server-side; the tray button is only a
-- request, and it greys Cursed out on its own. Replaced DestroyRelic.
-- RelicNetwork.DropRelic handler (was a client-callable method).
function RelicService._onDropRelic(_self: typeof(RelicService), player: Player, relicName: string): boolean
	if typeof(relicName) ~= "string" or not RelicData[relicName] then
		return false
	end
	if RelicData[relicName].rarity == ItemRarity.Cursed then
		return false
	end
	if RelicService:GetSpecificRelicRegistry(player, relicName) <= 0 then
		return false
	end
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not hrp or not getDropService() then
		return false
	end

	RelicService:RemoveRelicsRegistry(player, relicName, 1)
	RelicService:PlayRelicRemovedFX(player)

	-- Tossed to a random spot in the ring around the player, at floor
	-- height. A wall in the way is DropService's problem: the arc
	-- ricochets back into the room.
	local rootPosition = hrp.Position
	local floorY = rootPosition.Y - DROP_RELIC_ROOT_ABOVE_FLOOR
	local floor = findFloorBelow(
		rootPosition.X,
		rootPosition.Z,
		rootPosition.Y + DROP_RELIC_FLOOR_CAST_UP,
		DROP_RELIC_FLOOR_CAST_DEPTH
	)
	if floor then
		floorY = floor.Y
	end
	local origin = rootPosition + Vector3.new(0, DROP_RELIC_ORIGIN_UP_STUDS, 0)
	local bearing = math.random() * math.pi * 2
	local radius = DROP_RELIC_MIN_RADIUS_STUDS
		+ math.random() * (DROP_RELIC_MAX_RADIUS_STUDS - DROP_RELIC_MIN_RADIUS_STUDS)
	local target =
		Vector3.new(rootPosition.X + math.cos(bearing) * radius, floorY, rootPosition.Z + math.sin(bearing) * radius)
	-- The ORIGINAL owner if this relic came off the floor, otherwise this
	-- player is the original. Cleared afterwards: the relic is no longer
	-- theirs, and whoever picks it up records the origin for themselves.
	local origins = RelicService._relicOrigins[player.UserId]
	local recorded = origins and origins[relicName]
	if origins then
		origins[relicName] = nil
	end

	getDropService().OnRelicDropRequested:Fire(player, RelicData[relicName].rarity, relicName, origin, target, {
		public = true,
		originalOwnerId = (recorded and recorded.id) or player.UserId,
		originalOwnerName = (recorded and recorded.name) or player.Name,
	})
	return true
end

function RelicService.RemoveRelicsRegistry(self: typeof(RelicService), player: Player, relic: string, count: number)
	local registry = self._relicRegistry[player.UserId]

	if not registry then
		self._relicRegistry[player.UserId] = {}
		registry = self._relicRegistry[player.UserId]
	end

	registry[relic] = math.clamp((registry[relic] or 0) - count, 0, RelicStackData[RelicData[relic].rarity])
	self:_invalidateRelicSnapshot(player.UserId)

	if registry[relic] == 0 then
		registry[relic] = nil

		local index = table.find(self._relicsList[player.UserId], relic)

		if index then
			table.remove(self._relicsList[player.UserId], index)
		end

		-- Ghost Dragon's rig lives outside the character (see
		-- _cleanupGhostDragon) and was only torn down on respawn / leave,
		-- so losing the relic silenced the damage but left the dragon
		-- circling. Gone with the last stack.
		if relic == RelicNames.Phoenix then
			self:_cleanupGhostDragon(player.UserId)
		end
	end
	self:_refreshIncrementalOwner(player)

	self:_replicateRelics(player)

	RelicService.Signals.OnRelicsUpdated:Fire(player, relic, registry[relic], self._relicsList)
	self:_publishOwnedRelicCount(player)
end

function RelicService.GetRelicEffect(self: typeof(RelicService), player: Player, relicName: string): any?
	if
		self._relicRegistry[player.UserId]
		and self._relicRegistry[player.UserId][relicName]
		and self._relicRegistry[player.UserId][relicName] > 0
	then
		return RelicData[relicName].callback(player, self._relicRegistry[player.UserId][relicName])
	end

	return false
end

function RelicService.GetPlayerAvailableRelics(self: typeof(RelicService), player: Player): { string }
	local unstacked = {}

	for relicName, relicInfo in RelicData do
		-- Retired relics (RelicData `retired`) are never offered again.
		if relicInfo.retired then
			continue
		end
		local maxStack = RelicStackData[relicInfo.rarity]
		if (self._relicRegistry[player.UserId] and self._relicRegistry[player.UserId][relicName] or 0) < maxStack then
			table.insert(unstacked, relicName)
		end
	end

	return unstacked
end

-- Same weighted-rarity roll as RollRandomRelic, but restricted to a
-- caller-supplied pool of relic names (e.g. "the relics this player hasn't
-- fully stacked yet"). Buckets the pool by rarity using RelicData, builds a
-- LootPlan from only the rarities that have at least one entry in the pool,
-- rolls a rarity, then picks a uniformly-random relic from that bucket.
-- Returns (relicName, rarity), or (nil, nil) if the pool is empty.
--
-- This is what RelicMachine (vending machines) uses so per-player exclusions
-- (fully-stacked relics) still respect the global rarity weights instead of
-- flat-rolling and accidentally biasing toward whichever rarity happens to
-- have the most available relics in the pool.
-- "This player has made their relic choice" -- fired by the SKIP offer,
-- which grants nothing but must still satisfy everything keyed off a choice
-- (chiefly DungeonService's gate cycle, which ends its countdown early once
-- every alive player has chosen).
--
-- Reuses OnRelicsUpdated deliberately: that signal already IS the
-- "this player's relics changed / they interacted with a machine" broadcast,
-- and all three listeners (DungeonService, DodgeService, PlayerStatsService)
-- read only the `player` argument. The trailing nils are therefore safe, and
-- the recomputes they trigger are idempotent.
function RelicService.MarkRelicChoiceMade(self: typeof(RelicService), player: Player)
	RelicService.Signals.OnRelicsUpdated:Fire(player, nil, nil, self._relicsList)
end

-- Number of DISTINCT relics the player owns (what the open slots hold).
-- Publishes the owned-relic count onto the PLAYER, where anything
-- cosmetic can watch it without a remote. The attribute has existed in
-- the enum since before anything wrote it; the Spirit Companion's
-- celebrate reaction is the first reader, and it needs a replicated
-- signal that a relic was gained which every client can see for every
-- player, not just their own.
--
-- On the PLAYER rather than the character so it survives a respawn.
function RelicService._publishOwnedRelicCount(self: typeof(RelicService), player: Player)
	player:SetAttribute(Attributes.OwnedRelicCount, self:GetOwnedRelicCount(player))
end

function RelicService.GetOwnedRelicCount(self: typeof(RelicService), player: Player): number
	return #(self._relicsList[player.UserId] or {})
end

-- Mirrors the relic cap onto the Player so every client can draw the
-- tray's locked boxes, and refuse a capped pull, without a remote. On the
-- PLAYER rather than the character so it survives a respawn.
function RelicService._publishRelicSlots(self: typeof(RelicService), player: Player)
	player:SetAttribute(Attributes.RelicSlots, self:GetRelicSlots(player))
end

-- The cap the run's FLOOR grants (DifficultyData.RelicSlotsFor: 4 / 5 / 6
-- since 2026-12-14). DungeonService is reached at call time, never
-- required (see the top of this file).
function RelicService._difficultySlots(_self: typeof(RelicService)): number
	local dungeonService = Blitz.OptionalService("DungeonService")
	local run = dungeonService and dungeonService:GetRun()
	local floor = if run and dungeonService then dungeonService:GetFloor() else 1
	return DifficultyData.RelicSlotsFor(run and run.difficulty, floor)
end

-- The relic cap for this player this run: how many DISTINCT relics they
-- may hold. The tier's count unless something set an explicit one
-- (SetRelicSlots: the chat command).
function RelicService.GetRelicSlots(self: typeof(RelicService), player: Player): number
	return self._relicSlots[player.UserId] or self:_difficultySlots()
end

-- Sets the cap for this run, clamped to [the tier's count,
-- DifficultyData.MaxRelicSlots]: a run can never fall below its tier nor
-- open a box the tray does not draw. The chat command's lever. Per run
-- only; nothing here touches the profile.
function RelicService.SetRelicSlots(self: typeof(RelicService), player: Player, count: number): number
	local floor = self:_difficultySlots()
	local clamped = math.clamp(math.floor(count), floor, math.max(floor, DifficultyData.MaxRelicSlots))
	self._relicSlots[player.UserId] = clamped
	self:_publishRelicSlots(player)
	return clamped
end

-- True once the player holds as many DISTINCT relics as the cap. The
-- vending machine refuses a capped owner outright (red pop, machine kept
-- whole, choice marked made for the gate).
function RelicService.IsAtRelicCap(self: typeof(RelicService), player: Player): boolean
	return self:GetOwnedRelicCount(player) >= self:GetRelicSlots(player)
end

-- False when granting `relic` would exceed the cap: every slot is filled
-- and they do not already own this one (an owned relic meets the
-- per-relic stack guard instead). Pickup paths check this BEFORE
-- consuming anything so a refused grab wastes nothing.
function RelicService.CanAcceptRelic(self: typeof(RelicService), player: Player, relic: string): boolean
	local registry = self._relicRegistry[player.UserId]
	if registry and (registry[relic] or 0) > 0 then
		return true
	end
	return self:GetOwnedRelicCount(player) < self:GetRelicSlots(player)
end

-- Mechanics the player can currently PRODUCE: the union of every owned
-- relic's `grants`. This is what relic prerequisites are checked against --
-- never `tags`, since a relic can SCALE off Burn while applying none of it
-- (Dragon's Breath Potion).
--
-- Conditional granters (Flaming Mace applies Burn only while Frenzied) count
-- unconditionally, and under STRICT gating that is correct: Flaming Mace is
-- itself gated behind Frenzy, so owning it already implies owning a Frenzy
-- source. The dependency resolves itself.
function RelicService.GetGrantedMechanics(self: typeof(RelicService), player: Player): { [string]: boolean }
	local granted = {}
	local registry = self._relicRegistry[player.UserId]
	if not registry then
		return granted
	end

	for relicName, count in registry do
		if typeof(count) ~= "number" or count <= 0 then
			continue
		end
		local data = RelicData[relicName]
		if data and data.grants then
			for _, mechanic in data.grants do
				granted[mechanic] = true
			end
		end
	end
	return granted
end

--[ Element affinity ]--

-- How many relics of `tree` the player already owns. Drives the affinity
-- weight below; Neutral is never counted because it is exempt.
function RelicService.GetOwnedTreeCount(self: typeof(RelicService), player: Player, tree: string): number
	local registry = self._relicRegistry[player.UserId]
	if not registry or not tree or tree == ElementTrees.Neutral then
		return 0
	end
	local count = 0
	for relicName, owned in registry do
		if typeof(owned) == "number" and owned > 0 then
			local data = RelicData[relicName]
			if data and data.tree == tree then
				count += 1
			end
		end
	end
	return count
end

-- How many ELEMENTAL relics the player owns, across every tree. Both
-- dampeners key off this rather than off distinct-tree count: a
-- distinct-tree gate never fires for a mono-element build, and that is
-- precisely the build the drift hurts most.
function RelicService.GetOwnedElementalCount(self: typeof(RelicService), player: Player): number
	local registry = self._relicRegistry[player.UserId]
	if not registry then
		return 0
	end
	local count = 0
	for relicName, owned in registry do
		if typeof(owned) == "number" and owned > 0 then
			local data = RelicData[relicName]
			if data and data.tree and data.tree ~= ElementTrees.Neutral then
				count += 1
			end
		end
	end
	return count
end

-- The UNOWNED, ungated (NC) relics of one tree. The starter machine uses
-- this to guarantee a foothold in each of the run's two elements.
function RelicService.GetUnownedNCRelicsForTree(self: typeof(RelicService), player: Player, tree: string): { string }
	local registry = self._relicRegistry[player.UserId] or {}
	local found = {}
	for relicName, data in RelicData do
		if data.tree == tree and (data.combo == nil or data.combo == RelicCombo.NC) then
			if (registry[relicName] or 0) == 0 and self:IsRelicUnlocked(player, relicName) then
				table.insert(found, relicName)
			end
		end
	end
	return found
end

-- Unlocked for this player (2026-11-06, RelicUnlockService)? Every offer
-- path asks this: a locked relic is never rolled, sold or dealt. True when
-- the unlock service is absent.
function RelicService.IsRelicUnlocked(_self: typeof(RelicService), player: Player, relicName: string): boolean
	local unlocks = Blitz.OptionalService("RelicUnlockService")
	return unlocks == nil or unlocks:IsUnlocked(player, relicName)
end

-- May this relic be OFFERED to this player? (2026-10-31, GDD.md "Relics")
--   Locked (RelicUnlockService) never, whatever its combo.
--   NC  always offerable.
--   C   offerable once the player HOLDS any relic of the same tree.
-- A retired (shelved) relic never is. `granted` is kept for the callers'
-- signature; the tag machinery it fed is gone.
function RelicService.IsRelicRollEligible(
	self: typeof(RelicService),
	relicName: string,
	_granted: { [string]: boolean }?,
	ownerPlayer: Player?
): boolean
	local data = RelicData[relicName]
	if not data or data.retired then
		return false
	end
	if ownerPlayer and not self:IsRelicUnlocked(ownerPlayer, relicName) then
		return false
	end
	if data.combo == nil or data.combo == RelicCombo.NC then
		return true
	end
	if not ownerPlayer or not data.tree or data.tree == ElementTrees.Neutral then
		return false
	end
	return self:GetOwnedTreeCount(ownerPlayer, data.tree) > 0
end

-- Run stage, used ONLY to pick the rarity table (RelicRollConfig). A run is
-- one dungeon floor now, and every roll uses ONE flat table for the whole
-- run (2026-09-25 design call): the Mid odds. The Early / Late tables stay
-- in RelicRollConfig so per-room staging is a one-function change here.
local RUN_STAGE = "Mid"

function RelicService.GetRunStage(_self: typeof(RelicService)): string
	return RUN_STAGE
end

-- Rarity for one offer. Rolled INDEPENDENTLY of relic selection and of how
-- many relics each rarity holds (41 Epics vs 40 Rares must not skew the
-- odds), from the run-stage table in RelicRollConfig. Rarities with no
-- candidate are simply absent from the plan, which IS the graceful fallback.
-- Cursed never appears -- it has no entry in any stage table. No pity, no
-- per-relic weight: the table is the whole roll (2026-10-31).
function RelicService.RollRelicRarity(
	_self: typeof(RelicService),
	poolByRarity: { [string]: { string } },
	stage: string,
	luck: number?
): string?
	local weights = RelicRollConfig.RarityWeights[stage] or RelicRollConfig.RarityWeights.Early
	local plan = LootPlan.new("single")
	local any = false
	for rarity, weight in weights do
		if weight > 0 and poolByRarity[rarity] and #poolByRarity[rarity] > 0 then
			plan:AddLoot(rarity, weight)
			any = true
		end
	end
	if not any then
		return nil
	end
	return plan:GetRandomLoot(luck or 1)
end

-- Fortune (2026-11-13): the worn Fortune armor enchantments move relic
-- rarity weight from Rare to Epic and Legendary for the rolling player
-- (ArmorEnchantmentService.GetRelicFortune: percentage points of the
-- table's total, per piece +4 / 7 / 10 Epic and +1 / 2 / 3 Legendary).
-- Only into a rarity the table already offers, and never more than Rare
-- holds (scaled down together), so no weight goes negative. A table with
-- no Rare (a forced rarity) is returned unchanged. Applied ONCE, inside
-- RollRandomRelicFromPool, so every relic source gets it; a source that
-- rolls its own rarity first (the Merchant's shelf) calls this on its
-- table instead.
function RelicService.ApplyRelicFortune(
	_self: typeof(RelicService),
	weights: { [string]: number },
	player: Player?
): { [string]: number }
	if not player then
		return weights
	end
	local armorEnchantments = Blitz.OptionalService("ArmorEnchantmentService")
	if not armorEnchantments then
		return weights
	end
	local epicPoints, legendaryPoints = armorEnchantments:GetRelicFortune(player)
	-- What the points are taken from: Common first, then Rare (2026-12-04,
	-- with the Common relic tier; Rare alone before). `rare` is the two
	-- together.
	local common = weights[ItemRarity.Common] or 0
	local rare = common + (weights[ItemRarity.Rare] or 0)
	if rare <= 0 or (epicPoints <= 0 and legendaryPoints <= 0) then
		return weights
	end
	local total = 0
	for _, weight in weights do
		total += weight
	end
	local epicAdd = if (weights[ItemRarity.Epic] or 0) > 0 then total * epicPoints / 100 else 0
	local legendaryAdd = if (weights[ItemRarity.Legendary] or 0) > 0 then total * legendaryPoints / 100 else 0
	local wanted = epicAdd + legendaryAdd
	if wanted <= 0 then
		return weights
	end
	if wanted > rare then
		local scale = rare / wanted
		epicAdd *= scale
		legendaryAdd *= scale
	end
	local shifted = table.clone(weights)
	local taken = epicAdd + legendaryAdd
	local fromCommon = math.min(common, taken)
	if common > 0 then
		shifted[ItemRarity.Common] = common - fromCommon
	end
	if weights[ItemRarity.Rare] then
		shifted[ItemRarity.Rare] = math.max(weights[ItemRarity.Rare] - (taken - fromCommon), 0)
	end
	shifted[ItemRarity.Epic] = (shifted[ItemRarity.Epic] or 0) + epicAdd
	shifted[ItemRarity.Legendary] = (shifted[ItemRarity.Legendary] or 0) + legendaryAdd
	return shifted
end

-- Rolls ONE relic for an offer slot (GDD.md "Relics"):
--   1. Drop candidates the player cannot be offered (IsRelicRollEligible:
--      retired, or a C relic of a tree they hold nothing of).
--   2. Roll a RARITY from the run-stage table, shifted by the owner's
--      Fortune armor (ApplyRelicFortune), over the rarities that still
--      have a candidate.
--   3. Pick UNIFORMLY among EVERY offerable card of that rarity.
-- NO TREE IS DRAWN (2026-12-04, the user's call: "relics should be random
-- at ALL times"). From 2026-10-31 a tree was drawn first, one ticket
-- each, and the rarity rolled inside it: that made a card in a small tree
-- far likelier than one in a large tree (Neutral's seventeen shared one
-- ticket; an element tree's five had a ticket to themselves). Now a
-- card's chance depends on its rarity alone. No pity, keystone, combo or
-- tree weighting of any kind.
--
--   `availableRelics`  caller's candidate list (already ownership- and
--                      duplicate-filtered -- RelicMachine owns those rules).
--   `weights`          per-rarity override; nil uses the run-stage table.
--                      The Forge forces one rarity through it.
--   `luck`             LootPlan luck passthrough.
--
-- Returns (relicName, rarity), or (nil, nil) when nothing is offerable.
function RelicService.RollRandomRelicFromPool(
	self: typeof(RelicService),
	availableRelics: { string },
	weights: { [string]: number }?,
	luck: number?,
	ownerPlayer: Player?
): (string?, string?)
	if not availableRelics or #availableRelics == 0 then
		return nil, nil
	end

	-- Bucket the offerable pool by rarity. Filtering BEFORE the draw
	-- matters: a rarity whose every candidate is gated must not stay in the
	-- plan.
	local poolByRarity: { [string]: { string } } = {}
	local offerable = 0
	for _, relicName in availableRelics do
		local data = RelicData[relicName]
		if not data or not self:IsRelicRollEligible(relicName, nil, ownerPlayer) then
			continue
		end
		if weights and not (weights[data.rarity] and weights[data.rarity] > 0) then
			continue
		end
		poolByRarity[data.rarity] = poolByRarity[data.rarity] or {}
		table.insert(poolByRarity[data.rarity], relicName)
		offerable += 1
	end
	if offerable == 0 then
		return nil, nil
	end

	-- The rarity: the caller's table or the run-stage one
	-- (RelicRollConfig), shifted by the owner's Fortune armor.
	local stageWeights = RelicRollConfig.RarityWeights[self:GetRunStage()] or RelicRollConfig.RarityWeights.Early
	local rollWeights = self:ApplyRelicFortune(weights or stageWeights, ownerPlayer)
	local plan = LootPlan.new("single")
	local any = false
	for rarity, weight in rollWeights do
		if weight > 0 and poolByRarity[rarity] and #poolByRarity[rarity] > 0 then
			plan:AddLoot(rarity, weight)
			any = true
		end
	end
	local rolledRarity = if any then plan:GetRandomLoot(luck or 1) else nil
	if not rolledRarity then
		return nil, nil
	end

	local bucket = poolByRarity[rolledRarity]
	if not bucket or #bucket == 0 then
		return nil, nil
	end
	return bucket[math.random(1, #bucket)], rolledRarity
end

--[ Initializers ]--

-- Holiday Ham: "increase your character size by +20%". Model:ScaleTo sets
-- an ABSOLUTE scale factor relative to the model's authored size, so this
-- is idempotent -- calling it twice does not compound to 1.44 -- and it
-- scales everything parented under the character with it (accessories,
-- welded weapons, the hitbox).
--
-- Re-applied on respawn because a fresh character always starts at 1.
local HOLIDAY_HAM_CHARACTER_SCALE = 1.20

-- Applies (or clears) the Ham size. Runs on pickup AND respawn, and
-- deliberately handles the NOT-owned case too: without the reset branch a
-- player who somehow loses the relic would keep the scale for the rest of
-- the run, since nothing else ever writes it back.
function RelicService._applyHolidayHamScale(self: typeof(RelicService), player: Player)
	local character = player.Character
	if not character or not character.PrimaryPart then
		return
	end

	local owned = self:GetSpecificRelicRegistry(player, RelicNames["Holiday Ham"]) > 0
	local targetScale = if owned then HOLIDAY_HAM_CHARACTER_SCALE else 1
	if character:GetScale() == targetScale then
		return -- already there; skip the rescale and its joint churn
	end
	character:ScaleTo(targetScale)
end

-- Sword of the Epicredness: a permanent crimson aura while owned --
-- GameAssets.Auras.Crimson's emitters cloned into every body part
-- (Frenzy-style), re-applied on respawn. Server-side clones, so every
-- client sees it. Idempotent via the marker name.
local CRIMSON_CLONE_NAME = "CrimsonRelicAura"
local CRIMSON_BODY_PARTS = { "HumanoidRootPart", "Head", "Left Arm", "Right Arm", "Left Leg", "Right Leg" }

function RelicService._applyCrimsonAura(self: typeof(RelicService), player: Player)
	if self:GetSpecificRelicRegistry(player, RelicNames["Sword of the Epicredness"]) <= 0 then
		return
	end
	local character = player.Character
	if not character then
		return
	end
	local hrp = character:FindFirstChild("HumanoidRootPart")
	if not hrp or hrp:FindFirstChild(CRIMSON_CLONE_NAME) then
		return
	end
	local auraTemplate = ReplicatedStorage.GameAssets.Auras:FindFirstChild("Crimson")
	if not auraTemplate then
		warn("[RelicService] Missing ReplicatedStorage.GameAssets.Auras.Crimson")
		return
	end
	for _, partName in CRIMSON_BODY_PARTS do
		local bodyPart = character:FindFirstChild(partName)
		if not bodyPart then
			continue
		end
		for _, particle in auraTemplate:GetDescendants() do
			if particle:IsA("ParticleEmitter") then
				local clone = particle:Clone()
				clone.Name = CRIMSON_CLONE_NAME
				clone.Enabled = true
				clone.Parent = bodyPart
			end
		end
	end
end

function RelicService.Start(self: typeof(RelicService))
	RelicNetwork.DropRelic.On(function(player: Player, relicName: string): boolean
		return self:_onDropRelic(player, relicName)
	end)

	-- The relic cap follows the run's tier: re-stamp everyone's once a
	-- floor is up, for a player who joined before the run existed.
	local dungeonService = Blitz.OptionalService("DungeonService")
	if dungeonService then
		dungeonService.Signals.OnFloorReady:Connect(function()
			for _, player in Players:GetPlayers() do
				self:_publishRelicSlots(player)
			end
		end)
	end

	-- Super Stomp Boots — constructed per dodge-land event for owners.
	-- Mirrors the Fireworks pattern (`SuperStompBoots.new(...):InvokeStomp()`)
	-- rather than the old singleton .Start() style; one short-lived
	-- instance per stomp, garbage-collected after :InvokeStomp returns.
	-- Ownership gate lives here so the class itself stays focused on
	-- "do the AOE", not "decide whether to fire".

	DodgeService.Signals.OnDodgeLanded:Connect(function(player: Player, landingPosition: Vector3)
		-- Callback now returns the per-level base damage (25), not a
		-- MaxHP fraction. SuperStompBoots multiplies by the player's
		-- profile.Level and routes through TakeDamage.
		local damagePerLevel = self:GetRelicEffect(player, RelicNames["Super Stomp Boots"])

		if not damagePerLevel then
			return
		end

		local stomp: any = SuperStompBoots.new(
			player,
			damagePerLevel,
			landingPosition,
			self,
			IgnoreListService,
			DamageIndicatorService
		)
		stomp:InvokeStomp()
	end)

	for _, module in script.Active:GetChildren() do
		if module:IsA("ModuleScript") then
			self._activeRegistry[module.Name] = (require :: any)(module)
		end
	end

	task.spawn(function()
		while GameClock.Wait(1) do
			self:_incrementalRelicEffects()
		end
	end)

	-- Crimson aura + Holiday Ham size re-application: on pickup and on
	-- every respawn. Both are character-level relic effects that a fresh
	-- character does not inherit.
	self.Signals.OnRelicsUpdated:Connect(function(player: Player)
		self:_applyCrimsonAura(player)
		self:_applyHolidayHamScale(player)
	end)
	PlayerEventService.OnCharacterAdded:Connect(function(player: Player)
		self:_applyCrimsonAura(player)
		self:_applyHolidayHamScale(player)
	end)

	PlayerEventService.OnPlayerAdded:Connect(function(player: Player)
		self._relicRegistry[player.UserId] = {}
		self._incrementalRegistry[player.UserId] = 0
		self._incrementalOwners[player.UserId] = nil
		self:_invalidateRelicSnapshot(player.UserId)
		self._relicsList[player.UserId] = {}
		-- The cap starts over with the registry: it is a per-run number.
		-- Nil = the tier's count (GetRelicSlots).
		self._relicSlots[player.UserId] = nil
		self:_publishRelicSlots(player)

		-- The joiner gets everyone's relics once; everyone else learns the
		-- joiner's (empty) entry as an ordinary delta.
		self:_sendRelicRegistrySnapshot(player)
		self:_replicateRelics(player)

		-- OnPlayerAdded fires from the client's SetupCharacter request, once
		-- its character exists; this indexed it directly before as well.
		local character = player.Character :: Model
		character:SetAttribute(Attributes.OnJetpack, false)

		-- Ghost Dragon visual lives outside the character tree (see
		-- _cleanupGhostDragon comment), so the engine doesn't auto-destroy
		-- it on respawn. Tear it down on CharacterRemoving — the next
		-- relic tick rebuilds it against the freshly-spawned HRP, which
		-- otherwise wouldn't have the GhostDragonTargetAttachment the
		-- AlignPosition needs. The connection is owned by the Player
		-- instance, so it auto-disconnects when they leave; no manual
		-- tracking needed.
		player.CharacterRemoving:Connect(function()
			self:_cleanupGhostDragon(player.UserId)
		end)
	end)

	PlayerEventService.OnPlayerRemoved:Connect(function(player: Player)
		self._relicRegistry[player.UserId] = nil
		self._incrementalRegistry[player.UserId] = nil
		self._incrementalOwners[player.UserId] = nil
		self:_invalidateRelicSnapshot(player.UserId)
		self._relicsList[player.UserId] = nil
		self._relicOrigins[player.UserId] = nil
		self._relicSlots[player.UserId] = nil

		self:_replicateRelicsRemoved(player)

		-- Final cleanup of the workspace-parented Ghost Dragon visual —
		-- CharacterRemoving handles respawns; this catches the disconnect.
		self:_cleanupGhostDragon(player.UserId)
	end)
end

return RelicService
