--!strict
--[[
	Module: RelicGimmickService/Ranged
	Description:
	The ranged relics' gimmicks (2026-10-30), one per element; each is
	driven by onRangedHit (every gun shot that lands) and counts its own
	shots per player:

	  (War Rocks moved to RelicGimmickService/Earth on 2026-11-01: a
	  chance per Weapon hit, melee or ranged, that Fractures.)
	  Rubber Chicken Launcher  (Storm) a ranged Critical Hit sticks a charge
	                          on the enemy; after `fuseSeconds` it detonates
	                          for the callback's share of that hit in
	                          `radius`, Shocking everything there.
	  Witches Brew            (Venom) A TIMED BUFF (2026-11-30; every
	                          `everyShots` gun shot before): `everySeconds`
	                          after the last bottle the next gun shot
	                          throws one WITH
	                          the shot, in a high tumbling lob (2026-11-27;
	                          a shallow shot along the aim before) onto the
	                          enemy the shot was aimed at, or `throwDistance`
	                          down the aim with none; it bursts where it
	                          lands: per-level damage in
	                          `radius`, Poison, and a puddle that Poisons
	                          whatever stands in it for `puddleSeconds`.

	Every hit here is a relic burst (the untyped lane: no crits, no weapon
	relics). The Hyperlaser guns (Blaze's red, Frost's blue) have no
	gimmick: they are a status row and DamageService/RangedRelics.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local snapToGround = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.snapToGround)
local helpers = require(script.Parent.Lib.gimmickHelpers)
local relicTriggers = require(script.Parent.Lib.relicTriggers)
local relicShots = require(script.Parent.Lib.relicShots)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local CHARGE = RelicNames["Rubber Chicken Launcher"]
local MORTAR = RelicNames["Witches Brew"]

-- How often a puddle looks for enemies standing in it.
local PUDDLE_SCAN_SECONDS = 0.5

local Ranged = {}

-- Witches Brew: when each owner last threw a bottle (GameClock.Now). Nil:
-- not yet, so the next shot throws one.
local mortarLastThrow: { [Player]: number } = {}
-- [player][model] = a charge is already ticking there (one at a time).
local charges: { [Player]: { [Model]: boolean } } = {}

-- A relic-burst splash at `position`: damage, and `status` when given.
local function splash(player: Player, position: Vector3, radius: number, damage: number, status: string?)
	helpers.hitBreakables(player, position, radius)
	local statusService = helpers.statusService()
	forEachEnemyInRadius(position, radius, function(model: Model, humanoid: Humanoid)
		if damage > 0 then
			helpers.takeDamage(player, humanoid, damage, false, false, nil, true)
		end
		if status then
			statusService:ApplyStatus(player, model, status)
		end
	end)
end

--[ Rubber Chicken Launcher ]--

local function stickCharge(player: Player, model: Model, dealt: number)
	local mine = charges[player] or {}
	charges[player] = mine
	if mine[model] then
		return
	end
	local root = getRoot(model)
	if not root then
		return
	end
	mine[model] = true
	local fuse = helpers.data(CHARGE, "fuseSeconds", 1.5)
	local radius = helpers.data(CHARGE, "radius", 8)
	local share = helpers.relicService():GetRelicEffect(player, CHARGE) or 1
	helpers.fx("StaticCharge", root.Position, root.Position, radius, fuse, player, model)
	local lastPosition = root.Position
	GameClock.Delay(fuse, function()
		mine[model] = nil
		if not player.Parent then
			return
		end
		local liveRoot = getRoot(model)
		if liveRoot then
			lastPosition = liveRoot.Position
		end
		helpers.fx("ShockBurst", lastPosition, nil, radius, nil, player)
		splash(player, lastPosition, radius, math.round(dealt * share), StatusConditions.Shock)
	end)
end

--[ Witches Brew ]--

-- The potion burst at `position`: damage and Poison in `radius`, then a
-- puddle that Poisons whatever stands in it for `puddleSeconds`.
local function burstPotion(player: Player, position: Vector3)
	local radius = helpers.data(MORTAR, "radius", 7)
	local ground = snapToGround(position, { mapOnly = true }) or position
	helpers.fx("ToxicBurst", position, nil, radius, nil, player)
	splash(
		player,
		ground,
		radius,
		helpers.levelDamage(player, helpers.data(MORTAR, "damagePerLevel", 15)),
		StatusConditions.Poison
	)
	local seconds = helpers.data(MORTAR, "puddleSeconds", 3)
	helpers.fx("ToxicPuddle", ground, nil, radius, seconds, player)
	task.spawn(function()
		local endsAt = GameClock.Now() + seconds
		while GameClock.Now() < endsAt and player.Parent do
			GameClock.Wait(PUDDLE_SCAN_SECONDS)
			splash(player, ground, radius, 0, StatusConditions.Poison)
		end
	end)
end

-- The Brew's throw: a lob (no sweep: it flies over whatever is between)
-- onto the enemy the shot was aimed at, where that enemy stands now, or
-- `throwDistance` down the aim with none. The flight takes the distance at
-- `throwSpeed`, held between throwMinSeconds and throwMaxSeconds; the
-- clients draw the arc (RelicShotVFXController.Throw, the relic's data).
local function throwPotion(player: Player, origin: Vector3, direction: Vector3)
	local target = relicShots.aimTarget(origin, direction, helpers.data(MORTAR, "throwRange", 45))
	local landing: Vector3
	if target then
		landing = target.Position
	else
		local aim = Vector3.new(direction.X, 0, direction.Z)
		aim = if aim.Magnitude > 0.05 then aim.Unit else direction.Unit
		landing = origin + aim * helpers.data(MORTAR, "throwDistance", 24)
	end
	landing = snapToGround(landing, { mapOnly = true }) or landing
	local seconds = math.clamp(
		(landing - origin).Magnitude / helpers.data(MORTAR, "throwSpeed", 40),
		helpers.data(MORTAR, "throwMinSeconds", 0.6),
		helpers.data(MORTAR, "throwMaxSeconds", 1.1)
	)
	helpers.fx("BrewShot", origin, landing, 0, seconds, player)
	GameClock.Delay(seconds, function()
		if player.Parent then
			burstPotion(player, landing)
		end
	end)
end

--[ Handlers ]--

function Ranged.onRangedHit(player: Player, model: Model, dealt: number, wasCrit: boolean)
	local root = getRoot(model)
	if not root then
		return
	end
	if wasCrit and dealt > 0 and helpers.owns(player, CHARGE) then
		stickCharge(player, model, dealt)
	end
end

-- True when `player`'s next gun shot throws a bottle: everySeconds or more
-- since their last (or none yet).
local function brewReady(player: Player): boolean
	local last = mortarLastThrow[player]
	return last == nil or GameClock.Now() - last >= helpers.data(MORTAR, "everySeconds", 5)
end

-- Every gun shot, the moment it is fired. A TIMED BUFF (2026-11-30; every
-- Nth shot before): everySeconds after the last bottle the next shot, hit
-- or miss, throws one with it. Shots in between change nothing; the timer
-- runs on with the gun put away. The trigger glow comes back when ready.
function Ranged.onRangedFire(player: Player, origin: Vector3, direction: Vector3, _weaponName: string)
	if not helpers.owns(player, MORTAR) then
		mortarLastThrow[player] = nil
		relicTriggers.set(player, MORTAR, false)
		return
	end
	if not brewReady(player) then
		return
	end
	local now = GameClock.Now()
	mortarLastThrow[player] = now
	relicTriggers.set(player, MORTAR, false)
	throwPotion(player, origin, direction)
	GameClock.Delay(helpers.data(MORTAR, "everySeconds", 5), function()
		-- Still this bottle's wait, and still owned.
		if mortarLastThrow[player] == now and player.Parent and helpers.owns(player, MORTAR) then
			relicTriggers.set(player, MORTAR, true)
		end
	end)
end

-- Once a second: a Brew that is ready shows its glow (the one just picked
-- up, or after a respawn cleared the glows), and one that was dropped
-- loses it.
function Ranged.onTick(player: Player)
	if helpers.owns(player, MORTAR) then
		if brewReady(player) then
			relicTriggers.set(player, MORTAR, true)
		end
	elseif mortarLastThrow[player] ~= nil then
		mortarLastThrow[player] = nil
		relicTriggers.set(player, MORTAR, false)
	end
end

function Ranged.onPlayerRemoved(player: Player)
	mortarLastThrow[player] = nil
	charges[player] = nil
end

return Ranged
