--!strict
--[[
	Module: RelicGimmickService/Blaze
	Description:
	Blaze's gimmick epics (Weapon / Burn):

	  Dragon's Flame Sword  FLAME WAVE: every Nth melee swing (N by weapon
	                        type: Daggers 4, Sword 3, Greatsword 2, so the
	                        faster weapons wait longer) launches a
	                        crescent of fire along the swing's facing. It
	                        deals a share of the swing's damage as MELEE
	                        weapon damage (crits, weapon relics, on-hit
	                        statuses), more to Burning enemies.
	  Phoenix Pet           THE BLAZE PET (2026-12-07, vaulted): a rigged phoenix
	                        follows its owner; a melee hit on an enemy, once
	                        every 3 s, makes it burst into flames around
	                        the owner (onMeleeHit).
	  Phoenix               INFERNO CLEAVE (2026-11-01): a CRITICAL
	                        STRIKE erupts in fire around its target,
	                        dealing the whole hit again to the nearest few
	                        enemies as weapon damage. Once per fan-out.
	  Phoenix Dash          PHOENIX DASH (retired): a dodge leaves a fire trail along
	                        its path; every second it Burns and damages the
	                        enemies on it (a per-level relic burst).

	  Flaming Bo Staff      A TIMED BUFF (2026-11-30; the tree's enabler):
	                        every 3 s the next melee swing, a miss
	                        included, erupts around the swinger: a
	                        guaranteed Critical Strike that Burns. The crit
	                        is DamageService's one-shot forced crit, armed
	                        on the swing before (see countBoStaffSwing).
	  Flame Ronin Katana    DETONATE: a Critical Hit on an enemy you have
	                        Black-Flamed sets the burn off at once, which
	                        ends that Black Flame. (For an hour on
	                        2026-11-28 the crit applied Black Flame itself
	                        and the owner's Burns stayed Burn.)
	  Red Laser Scythe      SWING SPEED (2026-10-30): while Enflamed, the
	                        character's MeleeSwingSpeed attribute (both
	                        MeleeWeapon halves pace swings by it).

	The numbers are each relic's RelicData `data`. Trick Or Trap lives where
	it always did (MobDeath). Every visual is a helpers.fx packet the
	clients draw; only the hits run here.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local AuraNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.AuraNames)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local helpers = require(script.Parent.Lib.gimmickHelpers)
local relicTriggers = require(script.Parent.Lib.relicTriggers)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local FLAME_SWORD = RelicNames["Dragon's Flame Sword"]
local BO_STAFF = RelicNames["Flaming Bo Staff"]
-- Berserker's Claymore (named Phoenix 2026-11-05 to 2026-12-08).
local CLAYMORE = RelicNames["Berserker's Claymore"]
-- The Blaze pet (2026-12-07, vaulted).
local PHOENIX_PET = RelicNames["Phoenix Pet"]
-- The pet is up while held: each tick keeps the clients' bird this long.
local PHOENIX_KEEPALIVE_SECONDS = 2
local PHOENIX = RelicNames["Phoenix Dash"]
local RONIN = RelicNames["Flame Ronin Katana"]
local RED_LASER = RelicNames["Red Laser Scythe"]
-- Ye Olde Fire Breath Potion (2026-12-25, a quiet relic): swing faster
-- while a Burning enemy is within its radius.
local POTION = RelicNames["Ye Olde Fire Breath Potion"]

-- Flame Wave: its travel and its hit width.
-- Slower and further 2026-11-26 (55 studs a second over 28 before), so the
-- authored crescent glides and has room to fade.
local WAVE_SPEED = 44
local WAVE_RANGE = 36
local WAVE_RADIUS = 4.5
-- The wave rides a little below the swinger's root, near the floor.
local WAVE_DROP = 1.5

-- Inferno Cleave's once-per-swing latch.
local CLEAVE_LATCH_SECONDS = 0.15

-- Phoenix Dash: the trail catches mobs within this many studs of the
-- dodge line.
local TRAIL_WIDTH = 3.5

-- Red Laser Scythe's swing speed is re-stamped this often, so Enflamed
-- coming and going shows up within a beat.
local SWING_SPEED_POLL_SECONDS = 0.2

-- Flaming Bo Staff: how long its burst's forced crit stays armed (the
-- burst lands in one frame; this only bounds a burst that hit nothing).
local BURST_CRIT_SECONDS = 0.1

local Blaze = {}

local swingCounts: { [Player]: number } = {}
-- Flaming Bo Staff: when each owner's swing last ERUPTED (GameClock.Now).
-- Nil: not yet, so the next swing does.
local boStaffLastBurst: { [Player]: number } = {}
local lastCleave: { [Player]: number } = {}
-- The Phoenix: when each owner's bird last burst (GameClock.Now).
local phoenixLastBurst: { [Player]: number } = {}
local nextSwingSpeedPoll = 0

--[ Flame Wave ]--

local function launchFlameWave(player: Player, origin: Vector3, look: Vector3, swingDamage: number)
	local damage = swingDamage * helpers.data(FLAME_SWORD, "waveDamage", 0.75)
	local start = origin - Vector3.new(0, WAVE_DROP, 0)

	helpers.fx("FlameWave", start, start + look * WAVE_RANGE, nil, WAVE_RANGE / WAVE_SPEED, player)

	local hit: { [Model]: boolean } = {}
	local hitBreakables: { [Instance]: boolean } = {}
	helpers.sweep(start, look, WAVE_SPEED, WAVE_RANGE, function(position: Vector3)
		helpers.hitBreakables(player, position, WAVE_RADIUS, hitBreakables)
		forEachEnemyInRadius(position, WAVE_RADIUS, function(model: Model, humanoid: Humanoid)
			if hit[model] then
				return
			end
			hit[model] = true
			-- The wave Burns outright (2026-10-31; it paid +50% vs Burning
			-- before) and still rolls the weapon appliers like any hit.
			local statusService = helpers.statusService()
			helpers.takeDamage(player, humanoid, damage, false, false, true)
			statusService:ApplyStatus(player, model, StatusConditions.Burn)
			statusService:ApplyWeaponOnHitStatuses(player, nil, model, false)
		end)
	end)
end

--[ Flaming Bo Staff: the timed eruption ]--

-- The ready swing's burst (2026-11-26): fire erupts AROUND THE SWINGER and
-- every enemy within burstRadius takes the swing's damage as a guaranteed
-- Critical Strike (the owner's live crit multiplier) and Burns. It counts
-- as a crit for the other relics (Phoenix erupts, the Flame Ronin Katana
-- detonates). Before this the Nth swing's own hit was forced to crit and
-- Burned the one enemy it struck (DamageService's forced Melee crit).
local function boStaffBurst(player: Player, swingDamage: number)
	local root = getRoot.fromPlayer(player)
	if not root then
		return
	end
	local center = root.Position
	local radius = helpers.data(BO_STAFF, "burstRadius", 9)
	helpers.fx("BoStaffBurst", center, nil, radius, nil, player)
	helpers.hitBreakables(player, center, radius)
	-- A REAL guaranteed crit (audit 2026-11-28): DamageService's forced
	-- Melee crit, armed for this burst alone (BURST_CRIT_SECONDS, spread
	-- over every enemy it hits), on plain weapon hits. Before, the damage
	-- was multiplied by the crit multiplier by hand and sent as a normal
	-- hit: it could crit again on top (twice the multiplier, OnCrit
	-- twice), and otherwise it was not a crit to anything that asks.
	local damageService = helpers.damageService()
	damageService:ForceNextCrit(player, "Melee", BURST_CRIT_SECONDS, nil, BURST_CRIT_SECONDS)
	forEachEnemyInRadius(center, radius, function(model: Model, humanoid: Humanoid)
		damageService:TakeDamage(player, humanoid, swingDamage, false, false, true)
		helpers.statusService():ApplyStatus(player, model, StatusConditions.Burn, true)
	end)
	damageService:ClearForcedCrit(player, "Melee")
end

-- True when `player`'s next melee swing erupts: everySeconds or more since
-- their last eruption (or none yet).
local function boStaffReady(player: Player): boolean
	local last = boStaffLastBurst[player]
	return last == nil or GameClock.Now() - last >= helpers.data(BO_STAFF, "everySeconds", 3)
end

-- A TIMED BUFF (2026-11-30; a swing after 2 s without one for a day
-- before, every Nth swing before that): everySeconds after the last
-- eruption the next melee swing, a whiff included, bursts around the
-- swinger (boStaffBurst). Swings in between change nothing. The trigger
-- glow comes back when it is ready.
local function countBoStaffSwing(player: Player, swingDamage: number)
	if not helpers.owns(player, BO_STAFF) then
		boStaffLastBurst[player] = nil
		relicTriggers.set(player, BO_STAFF, false)
		return
	end
	if not boStaffReady(player) then
		return
	end
	local now = GameClock.Now()
	boStaffLastBurst[player] = now
	relicTriggers.set(player, BO_STAFF, false)
	boStaffBurst(player, swingDamage)
	GameClock.Delay(helpers.data(BO_STAFF, "everySeconds", 3), function()
		-- Still this eruption's wait, and still owned.
		if boStaffLastBurst[player] == now and player.Parent and helpers.owns(player, BO_STAFF) then
			relicTriggers.set(player, BO_STAFF, true)
		end
	end)
end

function Blaze.onMeleeSwing(
	player: Player,
	origin: Vector3,
	look: Vector3,
	swingDamage: number,
	_connected: boolean,
	weaponType: string?,
	_startedAt: number?,
	comboStep: number?
)
	countBoStaffSwing(player, swingDamage)
	if not helpers.owns(player, FLAME_SWORD) then
		swingCounts[player] = nil
		relicTriggers.set(player, FLAME_SWORD, false)
		return
	end
	local needed = helpers.swingsFor(FLAME_SWORD, weaponType)
	local count = helpers.nextSwingCount(swingCounts[player], comboStep)
	if count >= needed then
		count = 0
		launchFlameWave(player, origin, look, swingDamage)
	end
	swingCounts[player] = count
	relicTriggers.set(player, FLAME_SWORD, count == needed - 1)
end

-- The melee weapon was put away: the Flame Sword's count starts over (the
-- Bo Staff's timer runs on).
function Blaze.onWeaponStowed(player: Player, lane: string)
	if lane ~= "Melee" then
		return
	end
	swingCounts[player] = nil
end

-- Once a second: a Bo Staff that is ready shows its glow (the one just
-- picked up, or after a respawn cleared the glows), and one that was
-- dropped loses it.
function Blaze.onTick(player: Player)
	-- The Phoenix is up for as long as the relic is held.
	if helpers.owns(player, PHOENIX_PET) then
		local petRoot = getRoot.fromPlayer(player)
		if petRoot then
			helpers.fx("PhoenixSummon", petRoot.Position, nil, nil, PHOENIX_KEEPALIVE_SECONDS, player)
		end
	else
		phoenixLastBurst[player] = nil
	end
	if helpers.owns(player, BO_STAFF) then
		if boStaffReady(player) then
			relicTriggers.set(player, BO_STAFF, true)
		end
	elseif boStaffLastBurst[player] ~= nil then
		boStaffLastBurst[player] = nil
		relicTriggers.set(player, BO_STAFF, false)
	end
end

--[ Inferno Cleave ]--

-- One eruption around `model` for a CRITICAL STRIKE that dealt `damage`
-- (2026-11-01; "on a Burning enemy" until the same evening, which made
-- the card dead without a Burn source; every melee hit before that): the
-- nearest maxTargets OTHER enemies within splashRadius take
-- splashFraction of it as weapon damage. No status of its own. Latched
-- per fan-out so a crit that lands on three mobs erupts once.
local function cleave(player: Player, model: Model, damage: number)
	if not helpers.owns(player, CLAYMORE) or damage <= 0 then
		return
	end
	local now = GameClock.Now()
	if lastCleave[player] and now - lastCleave[player] < CLEAVE_LATCH_SECONDS then
		return
	end
	lastCleave[player] = now

	local targetRoot = getRoot(model)
	if not targetRoot then
		return
	end
	local radius = helpers.data(CLAYMORE, "splashRadius", 7)
	local splash = damage * helpers.data(CLAYMORE, "splashFraction", 0.35)
	local maxTargets = helpers.data(CLAYMORE, "maxTargets", 3)
	local hits = math.max(math.floor(helpers.data(CLAYMORE, "hits", 3)), 1)
	local hitInterval = helpers.data(CLAYMORE, "hitInterval", 0.2)
	local center = targetRoot.Position
	helpers.fx("FireBurst", center, nil, radius, nil, player)

	-- The eruption burns where it started for as long as its flames pour
	-- out (2026-11-26: `hits` hits, hitInterval apart, each splashFraction
	-- of the crit; one hit of the whole crit before). Each hit takes the
	-- nearest maxTargets other enemies inside it then, so a packed wave
	-- does not scale past that and an enemy walking in is caught.
	local function hitOnce()
		if not player.Parent then
			return
		end
		helpers.hitBreakables(player, center, radius)
		local victims: { { model: Model, humanoid: Humanoid, distance: number } } = {}
		forEachEnemyInRadius(center, radius, function(other: Model, humanoid: Humanoid)
			if other == model then
				return
			end
			local otherRoot = getRoot(other)
			if otherRoot then
				table.insert(victims, {
					model = other,
					humanoid = humanoid,
					distance = (otherRoot.Position - center).Magnitude,
				})
			end
		end)
		table.sort(victims, function(a, b)
			return a.distance < b.distance
		end)
		for index, victim in victims do
			if index > maxTargets then
				break
			end
			-- On the RELIC lane (audit 2026-11-28; a typed weapon hit before).
			-- As a weapon hit the splash was amplified a second time (it is
			-- already a share of a finished hit) and could crit, and a crit
			-- on the 2nd or 3rd hit, landing after the latch, set off a
			-- whole new eruption.
			helpers.takeDamage(player, victim.humanoid, splash, false, false, nil, true)
		end
	end
	hitOnce()
	for hit = 2, hits do
		GameClock.Delay(hitInterval * (hit - 1), hitOnce)
	end
end

--[ Phoenix: the Blaze pet ]--

-- A MELEE hit on an enemy (MeleeWeapon, once per mob a swing damages),
-- once every everySeconds: the Phoenix bursts into flames. Every enemy
-- within burstRadius of the owner (the bird flies at their shoulder)
-- takes damageFraction of the hit on the relic lane and Burns. The
-- clients draw the burst on the bird itself (PhoenixPetBurst).
function Blaze.onMeleeHit(player: Player, _model: Model, damage: number)
	if damage <= 0 or not helpers.owns(player, PHOENIX_PET) then
		return
	end
	local now = GameClock.Now()
	local last = phoenixLastBurst[player]
	if last and now - last < helpers.data(PHOENIX_PET, "everySeconds", 3) then
		return
	end
	local root = getRoot.fromPlayer(player)
	if not root then
		return
	end
	phoenixLastBurst[player] = now
	local center = root.Position
	local radius = helpers.data(PHOENIX_PET, "burstRadius", 10)
	local burst = damage * helpers.data(PHOENIX_PET, "damageFraction", 0.8)
	helpers.fx("PhoenixPetBurst", center, nil, radius, nil, player)
	helpers.hitBreakables(player, center, radius)
	local statusService = helpers.statusService()
	forEachEnemyInRadius(center, radius, function(model: Model, humanoid: Humanoid)
		helpers.takeDamage(player, humanoid, burst, false, false, nil, true)
		statusService:ApplyStatus(player, model, StatusConditions.Burn)
	end)
end

--[ Flame Ronin Katana: Detonate ]--

-- A Critical Hit on an enemy the owner has Black-Flamed detonates it: the
-- burn's remaining damage at once, and the Black Flame is over
-- (StatusConditionService; each enemy once per detonateCooldown, a crit
-- inside that leaves the burn ticking).
function Blaze.onCrit(player: Player, model: Model, _isMelee: boolean, dealt: number)
	-- The Claymore's eruption rides the crit (the Bo Staff's fifth hit, a
	-- natural crit, the Katana's primed spell), before the Ronin's
	-- detonation so the splash reads off the hit, not the burn.
	cleave(player, model, dealt)
	if helpers.owns(player, RONIN) then
		helpers.statusService():DetonateBlackFlame(player, model)
	end
end

--[ Phoenix Dash ]--

function Blaze.onDodge(player: Player, from: Vector3, to: Vector3)
	if not helpers.owns(player, PHOENIX) then
		return
	end
	local seconds = helpers.data(PHOENIX, "trailSeconds", 3)
	local damage = helpers.levelDamage(player, helpers.data(PHOENIX, "damagePerLevel", 10))

	local flat = Vector3.new(to.X - from.X, 0, to.Z - from.Z)
	local length = flat.Magnitude
	helpers.fx("PhoenixTrail", from, to, nil, seconds)

	-- A tick right away, then once a second until the trail is out.
	local mid = from:Lerp(to, 0.5)
	local reach = length / 2 + TRAIL_WIDTH
	local function burnTick()
		-- Breakables along the trail: a few points down its line.
		local seen: { [Instance]: boolean } = {}
		for step = 0, 4 do
			helpers.hitBreakables(player, from:Lerp(to, step / 4), TRAIL_WIDTH, seen)
		end
		local statusService = helpers.statusService()
		forEachEnemyInRadius(mid, reach, function(model: Model, humanoid: Humanoid)
			local root = getRoot(model)
			if not root or helpers.flatDistanceToSegment(root.Position, from, to) > TRAIL_WIDTH then
				return
			end
			-- Untyped relic lane, like every relic burst.
			helpers.takeDamage(player, humanoid, damage, false, false, nil, true)
			statusService:ApplyStatus(player, model, StatusConditions.Burn)
		end)
	end
	task.spawn(function()
		for _ = 1, math.max(1, math.floor(seconds)) do
			burnTick()
			GameClock.Wait(1)
		end
	end)
end

-- Red Laser Scythe (2026-10-30): the character's MeleeSwingSpeed is its
-- data.enflamedSwingSpeed while Enflamed, and unset otherwise. The one
-- writer of Attributes.MeleeSwingSpeed; both MeleeWeapon halves read it.
-- The relic is retired; since 2026-12-22 the live source is the skill
-- tree's swing speed (Blaze's Quick Strikes and Fervor: the Player's
-- MeleeSwingSpeedBonus from PlayerStatsService), which multiplies in.
-- (Eight Inner Gates' open gate multiplied in until the spell was removed,
-- 2026-11-29.)
function Blaze.onHeartbeat(now: number)
	if now < nextSwingSpeedPoll then
		return
	end
	nextSwingSpeedPoll = now + SWING_SPEED_POLL_SECONDS
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local root = getRoot(character)
		if not character or not root then
			continue
		end
		local speed: number? = nil
		if root:FindFirstChild(AuraNames.Enflamed) and helpers.owns(player, RED_LASER) then
			speed = helpers.data(RED_LASER, "enflamedSwingSpeed", 1.25)
		end
		if helpers.owns(player, POTION) then
			local burningNear = false
			local statusService = helpers.statusService()
			forEachEnemyInRadius(root.Position, helpers.data(POTION, "radius", 15), function(model: Model)
				if not burningNear and statusService:IsBurning(model) then
					burningNear = true
				end
			end)
			if burningNear then
				speed = (speed or 1) * helpers.data(POTION, "swingSpeed", 1.15)
			end
		end
		local treeBonus = tonumber(player:GetAttribute("MeleeSwingSpeedBonus")) or 0
		if treeBonus > 0 then
			speed = (speed or 1) * (1 + treeBonus)
		end
		if character:GetAttribute(Attributes.MeleeSwingSpeed) ~= speed then
			character:SetAttribute(Attributes.MeleeSwingSpeed, speed)
		end
	end
end

function Blaze.onPlayerRemoved(player: Player)
	swingCounts[player] = nil
	boStaffLastBurst[player] = nil
	lastCleave[player] = nil
	phoenixLastBurst[player] = nil
end

return Blaze
