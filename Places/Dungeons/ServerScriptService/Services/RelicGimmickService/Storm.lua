--!strict
--[[
	Module: RelicGimmickService/Storm
	Description:
	Storm's gimmick relics (Shock). Their bolts roll a crit of their own
	(gimmickHelpers.rollCrit) and land on the untyped relic lane, so
	crit-chance gear makes them crit while their crits never re-trigger
	the crit gimmicks.

	THE MOBILITY TREE (2026-11-28; a mix of dodge, melee and any-hit
	triggers before). Every relic here answers a DODGE: the dodge itself
	(the Hoverboard, the Horn) or the next hit after it (the Katana, the
	Sword).

	  Katana                 PRIMED (the tree's enabler): after ANY dodge the
	                         owner's next attack, weapon or spell, deals
	                         `damageBonus` more damage to everything it hits
	                         (every hit within `spreadSeconds` of the first)
	                         and Shocks them (DamageService's one-shot arm,
	                         lane "Any", no forced crit). The prime NEVER
	                         lapses: it waits for the attack. (A Perfect
	                         Dodge's guaranteed spell crit, for 5 s, before
	                         2026-11-28.)
	  Sparkle Time           LIGHTNING DASH: a dodge damages and Shocks every
	  Hoverboard             enemy along its line. (Its length, invisibility
	                         and sound live in DodgeController / DodgeService /
	                         LightningDashController.)
	  Lightning Bolt Sword   CHAIN LIGHTNING: ANY dodge (a Perfect Dodge only
	                         for an hour on 2026-11-28) primes the
	                         owner, with no time limit (6 s until
	                         2026-11-28: a relic trigger never times out);
	                         their next WEAPON
	                         hit, melee or gun, arcs lightning from its
	                         target through `jumps` more enemies within
	                         `jumpRange`, each bolt dealing damage and
	                         Shocking, and the prime is spent. While primed
	                         its RelicTrigger glints on both weapons
	                         (RelicTriggerData lane "Both"). (A `chainChance`
	                         per melee hit, at any time, before 2026-11-28.)
	  Lightning Horn of      THUNDER TRAIL: a dodge made in combat (a living
	  the Heavens            mob within `combatRadius` of it) leaves
	                         `strikes` Lightning Strikes along its line,
	                         `strikeGap` apart, start to landing. The strike
	                         itself is DamageService.LightningHornStrike. (A
	                         chance per hit, and every Critical Strike,
	                         before 2026-11-28.)

	The clients draw the bolts (helpers.fx). The Katana's Overcharged aura
	on its owner is a StormPrime packet: re-sent once a second while the
	prime waits (onTick), ended when the attack spends it.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local helpers = require(script.Parent.Lib.gimmickHelpers)
local relicTriggers = require(script.Parent.Lib.relicTriggers)
local combatProximity = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.combatProximity)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local BOLT_SWORD = RelicNames["Lightning Bolt Sword"]
local HOVERBOARD = RelicNames["Sparkle Time Hoverboard"]
local KATANA = RelicNames.Katana
local HORN = RelicNames["Lightning Horn of the Heavens"]
-- A Perfect Dodge sets off a damaging Shock blast (2026-12-07).
local SHEEP = RelicNames["Static Shock Sheep"]

-- Chain Lightning: the beat between jumps (so the chain reads as
-- travelling, enemy to enemy). Its reach is data.jumpRange.
-- 0.07 -> 0.14 (2026-11-01): the hop was too quick to follow with the eye.
local CHAIN_JUMP_SECONDS = 0.14
-- Lightning Dash: how close to the dash line an enemy must be.
local DASH_WIDTH = 3.5
-- Katana: how long the client keeps the aura past each once-a-second
-- re-send while the prime waits.
local PRIME_KEEPALIVE_SECONDS = 2.5

local Storm = {}

-- Lightning Bolt Sword: until when the owner's next weapon hit chains.
local swordPrimed: { [Player]: boolean } = {}
-- Katana: owners whose prime is waiting for its attack, so a second dodge
-- before it does not pop the shockwave again.
local katanaPrimed: { [Player]: boolean } = setmetatable({}, { __mode = "k" }) :: any
-- The shockwave a fresh Katana prime pops around its owner: the Storm
-- aura's own (AuraService plays the same one when Stormcharged is gained).
local KATANA_SHOCKWAVE = "StormchargedShockwave"
local KATANA_SHOCKWAVE_EMIT_COUNT = 2
-- GameAssets.Sounds: the cue every aura plays when it is gained.
local KATANA_PRIME_SOUND = "GainAura"
-- The Hoverboard's take-off dust: the combat pack's GroundDust, small (the
-- Black Flame detonation plays it at 1.15 and 1.6 times the particles).
local HOVERBOARD_DUST = "GroundDust"
local HOVERBOARD_DUST_SCALE = 0.55
local HOVERBOARD_DUST_EMIT_SCALE = 0.6
local HOVERBOARD_DUST_GROUND_SNAP_STUDS = 10
-- The Katana's Overcharged aura on `player`: up for `seconds` more, or
-- ended (0 dismisses the client's copy).
local function showCharge(player: Player, seconds: number)
	local root = getRoot.fromPlayer(player)
	if root then
		helpers.fx("StormPrime", root.Position, nil, nil, seconds, player)
	end
end

-- Primes the Katana: `player`'s next WEAPON attack (2026-12-25, the
-- user's call; a spell spent it too before) deals
-- damageBonus more damage to everything it hits, Shocking them. It waits
-- for that attack, never lapsing.
local function primeKatana(player: Player)
	showCharge(player, PRIME_KEEPALIVE_SECONDS)
	-- A fresh prime pops the Storm shockwave around the owner (2026-11-29).
	if not katanaPrimed[player] then
		katanaPrimed[player] = true
		-- At once, where the roll begins (2026-12-01). The prime used to
		-- wait for the dodge to LAND and the shockwave 0.15 to 0.25 s more.
		local root = getRoot.fromPlayer(player)
		if root then
			emitVFXPart(KATANA_SHOCKWAVE, root.CFrame, nil, { DefaultEmitCount = KATANA_SHOCKWAVE_EMIT_COUNT })
			-- And the aura-gained sound, as AuraService plays it for a
			-- real aura (back 2026-12-26, the user's call; the prime has
			-- been silent since its charge loop left on 2026-12-01).
			local sounds = ReplicatedStorage.GameAssets:FindFirstChild("Sounds")
			local template = sounds and sounds:FindFirstChild(KATANA_PRIME_SOUND)
			if template and template:IsA("Sound") then
				local sound = template:Clone()
				sound.Parent = root
				sound:Play()
				GameClock.Debris(sound, 2)
			end
		end
	end
	local spent = false
	local function onHit(target: Model)
		helpers.statusService():ApplyStatus(player, target, StatusConditions.Shock, false)
		if not spent then
			spent = true
			katanaPrimed[player] = nil
			showCharge(player, 0)
		end
	end
	local spread = helpers.data(KATANA, "spreadSeconds", 0.6)
	local bonus = helpers.data(KATANA, "damageBonus", 0.5)
	helpers.damageService():ForceNextCrit(player, "Any", nil, onHit, spread, bonus, true, true)
end

-- One Storm bolt on one enemy: its own crit roll, damage, and a Shock.
local function boltHit(player: Player, model: Model, humanoid: Humanoid, baseDamage: number)
	local root = getRoot(model)
	if root then
		helpers.hitBreakables(player, root.Position, helpers.POINT_BREAK_RADIUS)
	end
	local multiplier = helpers.rollCrit(player, model)
	helpers.takeDamage(player, humanoid, baseDamage * multiplier, false, false, nil, true)
	helpers.statusService():ApplyStatus(player, model, StatusConditions.Shock)
end

--[ Chain Lightning ]--

local function chainLightning(player: Player, origin: Model)
	local originRoot = getRoot(origin)
	if not originRoot then
		return
	end
	local damage = helpers.levelDamage(player, helpers.data(BOLT_SWORD, "damagePerLevel", 30))
	local hit: { [Model]: boolean } = { [origin] = true }
	local from = originRoot.Position
	for jump = 1, helpers.data(BOLT_SWORD, "jumps", 6) do
		if jump > 1 then
			GameClock.Wait(CHAIN_JUMP_SECONDS)
		end
		local nextModel: Model? = nil
		local nextHumanoid: Humanoid? = nil
		local nearest = math.huge
		forEachEnemyInRadius(from, helpers.data(BOLT_SWORD, "jumpRange", 19), function(model: Model, humanoid: Humanoid)
			if hit[model] then
				return
			end
			local root = getRoot(model)
			local distance = if root then (root.Position - from).Magnitude else math.huge
			if distance < nearest then
				nearest, nextModel, nextHumanoid = distance, model, humanoid
			end
		end)
		local nextRoot = nextModel and getRoot(nextModel)
		if not nextModel or not nextHumanoid or not nextRoot then
			return
		end
		hit[nextModel] = true
		-- The enemy rides along so every client can put the shock on the
		-- body it draws (ChainLightningVFXController).
		helpers.fx("Bolt", from, nextRoot.Position, nil, nil, player, nextModel)
		boltHit(player, nextModel, nextHumanoid, damage)
		from = nextRoot.Position
	end
end

-- The Sword's prime is over (spent, or its relic is gone): its glint goes,
-- and so does its guaranteed crit if the hit has not taken it.
local function endSwordPrime(player: Player)
	swordPrimed[player] = nil
	relicTriggers.set(player, BOLT_SWORD, false)
	helpers.damageService():ClearForcedCrit(player, "Weapon")
end

-- A weapon or spell hit by `player` landed on `model` (never a relic
-- burst or a DoT tick): the Sword's primed chain off a WEAPON hit.
-- Only the player's OWN weapon hit spends it (`fromGimmick`, audit
-- 2026-11-28: the Flame Wave's hits are typed weapon hits too and used to
-- spend the prime).
function Storm.onAttackHit(player: Player, model: Model, isMagic: boolean, fromGimmick: boolean)
	if isMagic or fromGimmick or not swordPrimed[player] then
		return
	end
	endSwordPrime(player)
	if not helpers.owns(player, BOLT_SWORD) then
		return
	end
	-- Spawned: the jumps wait between them, and the damage path must not
	-- yield.
	task.spawn(chainLightning, player, model)
end

--[ The dodge ]--

-- The Horn's thunder trail along a dodge from `from` to `to`.
local function thunderTrail(player: Player, from: Vector3, to: Vector3)
	local strikes = math.max(math.floor(helpers.data(HORN, "strikes", 4)), 1)
	local gap = helpers.data(HORN, "strikeGap", 0.12)
	for index = 1, strikes do
		local alpha = if strikes > 1 then (index - 1) / (strikes - 1) else 1
		local position = from:Lerp(to, alpha)
		GameClock.Delay((index - 1) * gap, function()
			if player.Parent and helpers.owns(player, HORN) then
				helpers.damageService():LightningHornStrike(player, position)
			end
		end)
	end
end

-- STATIC SHOCK SHEEP (2026-12-07; its fourth pass the same day): a
-- Perfect Dodge sets off a blast on the dodger: every enemy within
-- shockRadius takes a Storm bolt (damagePerLevel x level, its own crit
-- roll, and a Shock), and the breakables there break. No Mana and no
-- dodge refund. The clients draw it on the dodger (SheepBlast).
local function sheepPerfectDodge(player: Player)
	if not helpers.owns(player, SHEEP) then
		return
	end
	local root = getRoot.fromPlayer(player)
	if not root then
		return
	end
	local radius = helpers.data(SHEEP, "shockRadius", 8)
	local damage = helpers.levelDamage(player, helpers.data(SHEEP, "damagePerLevel", 40))
	helpers.hitBreakables(player, root.Position, radius)
	forEachEnemyInRadius(root.Position, radius, function(model: Model, humanoid: Humanoid)
		boltHit(player, model, humanoid, damage)
	end)
	-- Drawn at its own size: the hit reaches past it (2026-12-08).
	helpers.fx("SheepBlast", root.Position, nil, helpers.data(SHEEP, "vfxRadius", 6), nil, player)
end

-- A PERFECT Dodge: the Sword primes (its glint shows on both weapons until
-- the next weapon hit chains; it never lapses). Any dodge primed it for
-- part of 2026-11-28. Since 2026-12-22 that hit is also a guaranteed crit:
-- a "Weapon" arm, which DamageService spends on the same melee or bow hit
-- before onAttackHit chains.
function Storm.onPerfectDodge(player: Player)
	sheepPerfectDodge(player)
	if helpers.owns(player, BOLT_SWORD) then
		swordPrimed[player] = true
		relicTriggers.set(player, BOLT_SWORD, true)
		helpers.damageService():ForceNextCrit(player, "Weapon")
	end
end

-- A dodge BEGINS: the Katana primes, the moment the roll is pressed
-- (2026-12-01; it primed as the dodge landed before).
function Storm.onDodgeStart(player: Player)
	if helpers.owns(player, KATANA) then
		primeKatana(player)
	end
	-- The Hoverboard kicks a small puff of dust off the floor where the
	-- dash sets off (2026-12-01), before its strike at the landing.
	if helpers.owns(player, HOVERBOARD) then
		local root = getRoot.fromPlayer(player)
		if root then
			emitVFXPart(HOVERBOARD_DUST, root.CFrame, nil, {
				GroundSnapDistance = HOVERBOARD_DUST_GROUND_SNAP_STUDS,
				Scale = HOVERBOARD_DUST_SCALE,
				EmitScale = HOVERBOARD_DUST_EMIT_SCALE,
			})
		end
	end
end

-- A dodge landed: the Horn leaves its trail when in combat, and the
-- Hoverboard's dash strikes.
function Storm.onDodge(player: Player, from: Vector3, to: Vector3)
	if
		helpers.owns(player, HORN)
		and combatProximity.isNearLivingMob(from:Lerp(to, 0.5), helpers.data(HORN, "combatRadius", 40))
	then
		thunderTrail(player, from, to)
	end

	if not helpers.owns(player, HOVERBOARD) then
		return
	end
	local mid = from:Lerp(to, 0.5)
	local seen: { [Instance]: boolean } = {}
	for step = 0, 4 do
		helpers.hitBreakables(player, from:Lerp(to, step / 4), DASH_WIDTH, seen)
	end
	local damage = helpers.levelDamage(player, helpers.data(HOVERBOARD, "damagePerLevel", 15))
	forEachEnemyInRadius(mid, (to - from).Magnitude / 2 + DASH_WIDTH, function(model: Model, humanoid: Humanoid)
		local root = getRoot(model)
		if root and helpers.flatDistanceToSegment(root.Position, from, to) <= DASH_WIDTH then
			boltHit(player, model, humanoid, damage)
		end
	end)
end

-- Once a second: a waiting Katana prime keeps its aura up; one whose relic
-- is gone is dropped, and so is a Sword prime whose relic is gone.
function Storm.onTick(player: Player)
	if swordPrimed[player] and not helpers.owns(player, BOLT_SWORD) then
		endSwordPrime(player)
	end
	local damageService = helpers.damageService()
	if not damageService:HasForcedCrit(player, "Any") then
		return
	end
	if helpers.owns(player, KATANA) then
		showCharge(player, PRIME_KEEPALIVE_SECONDS)
	else
		damageService:ClearForcedCrit(player, "Any")
		showCharge(player, 0)
	end
end

-- A fresh character (a respawn): the Sword's prime goes with its glint
-- (audit 2026-11-28: the glint was cleared and the prime was not, so the
-- next hit chained with nothing shown).
function Storm.onWeaponStowed(player: Player, _lane: string)
	swordPrimed[player] = nil
	helpers.damageService():ClearForcedCrit(player, "Weapon")
end

function Storm.onPlayerRemoved(player: Player)
	swordPrimed[player] = nil
end

return Storm
