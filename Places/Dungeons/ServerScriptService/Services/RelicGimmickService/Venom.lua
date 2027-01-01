--!strict
--[[
	Module: RelicGimmickService/Venom
	Description:
	Venom's gimmick relics:
	  Korblox Evil Eye  THE 3rd SHOT (2026-11-05; every 2nd Spell cheaper
	                    and Poisoning before): every `everyShots`-th gun
	                    shot is primed (its RelicTrigger glows the shot
	                    before); the next shot hit deals `bonusDamage` of
	                    the hit again on top, on the relic lane, and
	                    Poisons. The prime lapses after PRIME_SECONDS (a
	                    miss).
	  Zombie Bomb       ROT EYE (2026-11-27, third shape: an eye over each
	                    Poisoned enemy that fired lasers, then one that
	                    ripened and burst, before): Venom's payoff, on the
	                    tree's own lane. One eye floats at the owner's
	                    shoulder. A gun shot of theirs that hits a
	                    POISONED enemy makes it fire a laser at that enemy
	                    and at the nearest other Poisoned enemies within
	                    `laserRange` of it, up to `laserTargets` lasers,
	                    each enemy at most once per `laserCooldown`:
	                    damage, `stackBonus` more per Death Venom stack
	                    past the first, and Poison on every enemy within
	                    `splashRadius` of it. RelicData's row has the
	                    numbers.
	                    (Foul Poison Fowl's takedown cloud is in MobDeath.)

	The eye and its laser are drawn by the clients (helpers.fx RotEye, a
	keep-alive once a second, and RotLaser); the server owns the hits.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local helpers = require(script.Parent.Lib.gimmickHelpers)
local WeaponData = require(ReplicatedStorage.Submodules.Core.Shared.Data.WeaponData)
local relicShots = require(script.Parent.Lib.relicShots)
local relicTriggers = require(script.Parent.Lib.relicTriggers)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local ZOMBIE_BOMB = RelicNames["Zombie Bomb"]
local EVIL_EYE = RelicNames["Korblox Evil Eye"]
-- Poison arrows where every 4th ranged shot lands (2026-12-07; every 4th
-- hit, and Poisonous Butterfly's every 5th, earlier the same day).
local SPIDER = RelicNames["Mechatronic Spider"]
-- A burst off a miss (the floor, a wall, the end of the range) sweeps
-- this high, so its arrows meet enemies at their middles.
local SPIDER_MISS_LIFT = 1.5
-- An arrow's flight (studs a second) and how close it must pass an enemy.
-- Its arrows fly the Travelers Bow's own arc (speed, drop and range).
local SPIDER_ARROW_WEAPON = "Travelers Bow"
-- A burst off a wall or the floor starts this far off the face it struck
-- (2026-12-08: on the surface itself every arrow touched it at launch and
-- ended there, so a wall hit sent none out; backing off toward the
-- shooter instead still left a wall struck at a glancing angle touching).
local SPIDER_SURFACE_BACKOFF = 2

-- Rot Eye: about where it floats, in its owner's frame (the client hovers
-- it on an arc around here, RelicGimmickFXController ROT_EYE_HEIGHT), and
-- how long the client keeps it past each once-a-second re-send.
local ROT_EYE_OFFSET = Vector3.new(0, 4.8, 2.6)
local ROT_EYE_KEEPALIVE_SECONDS = 2
-- Evil Eye: how long a primed shot waits for its hit.
local PRIME_SECONDS = 1.5

local Venom = {}

-- Rot Eye: when each owner's eye last fired at each enemy (weak: an
-- enemy's entry goes with it).
local lastLaserAt: { [Player]: { [Model]: number } } = {}
-- Evil Eye: gun shots since the last primed one, and when the primed
-- shot lapses.
local eyeShots: { [Player]: number } = {}
local eyePrimedUntil: { [Player]: number } = {}
-- True when the shot onRangedFire just counted is the Eye's poison shot
-- (2026-11-05): ShotTint reads it right after, for the shot's colour.
local eyeShotIsPoison: { [Player]: boolean } = {}

local function isAlive(model: Model): boolean
	if not model.Parent then
		return false
	end
	local humanoid = model:FindFirstChildOfClass("Humanoid")
	return humanoid ~= nil and humanoid.Health > 0
end

local function isPoisoned(model: Model): boolean
	local statusService = helpers.statusService()
	return statusService:IsStatusActive(model, StatusConditions.Poison)
		or statusService:IsStatusActive(model, StatusConditions.NoxiousVenom)
end

-- True when `player`'s eye may fire at `target` now (each enemy once per
-- laserCooldown).
local function laserReady(player: Player, target: Model): boolean
	local fired = lastLaserAt[player]
	local last = fired and fired[target]
	return last == nil or GameClock.Now() - last >= helpers.data(ZOMBIE_BOMB, "laserCooldown", 1)
end

-- `player`'s eye fires one laser at `target`.
local function fireLaser(player: Player, target: Model)
	local root = getRoot.fromPlayer(player)
	local targetRoot = getRoot(target)
	local humanoid = target:FindFirstChildOfClass("Humanoid")
	if not root or not targetRoot or not humanoid or not isAlive(target) then
		return
	end
	local fired = lastLaserAt[player]
	if not fired then
		fired = setmetatable({}, { __mode = "k" }) :: any
		lastLaserAt[player] = fired
	end
	fired[target] = GameClock.Now()

	local from = (root.CFrame * CFrame.new(ROT_EYE_OFFSET)).Position
	local center = targetRoot.Position
	local radius = helpers.data(ZOMBIE_BOMB, "splashRadius", 6)
	local statusService = helpers.statusService()
	local stacks = statusService:GetStackCount(target, StatusConditions.NoxiousVenom, player)
	local damage = helpers.levelDamage(player, helpers.data(ZOMBIE_BOMB, "damagePerLevel", 35))
		* (1 + helpers.data(ZOMBIE_BOMB, "stackBonus", 0.5) * math.max(stacks - 1, 0))
	helpers.fx("RotLaser", from, center, radius, 0, player, target)
	helpers.hitBreakables(player, center, helpers.POINT_BREAK_RADIUS)
	-- Untyped relic lane, like every relic burst.
	helpers.takeDamage(player, humanoid, damage, false, false, nil, true)
	forEachEnemyInRadius(center, radius, function(model: Model)
		statusService:ApplyStatus(player, model, StatusConditions.Poison)
	end)
end

-- The owner's gun shot hit Poisoned `target`: their eye fires at it and at
-- the nearest other Poisoned enemies within laserRange of it, up to
-- laserTargets lasers in all, skipping any enemy it fired at within
-- laserCooldown.
local function fireLasers(player: Player, target: Model)
	-- The body's pivot when its root is gone (a killing shot).
	local targetRoot = getRoot(target)
	local center = if targetRoot then targetRoot.Position else target:GetPivot().Position
	local picks: { { model: Model, distance: number } } = {}
	if isAlive(target) and laserReady(player, target) then
		table.insert(picks, { model = target, distance = -1 })
	end
	forEachEnemyInRadius(center, helpers.data(ZOMBIE_BOMB, "laserRange", 30), function(model: Model)
		local root = getRoot(model)
		if model ~= target and root and isAlive(model) and isPoisoned(model) and laserReady(player, model) then
			table.insert(picks, { model = model, distance = (root.Position - center).Magnitude })
		end
	end)
	table.sort(picks, function(a, b)
		return a.distance < b.distance
	end)
	for index = 1, math.min(#picks, helpers.data(ZOMBIE_BOMB, "laserTargets", 3)) do
		fireLaser(player, picks[index].model)
	end
end

-- MECHATRONIC SPIDER (2026-12-07): ranged SHOTS since its last burst,
-- and whether the shot just fired is the one that bursts.
local spiderShots: { [Player]: number } = {}
local spiderArmed: { [Player]: boolean } = {}

-- Every gun shot, the moment it is fired (from onRangedFire): the count.
-- The everyShots-th is armed; its RelicTrigger glints once the next shot
-- is that one.
local function spiderFire(player: Player)
	spiderArmed[player] = nil
	if not helpers.owns(player, SPIDER) then
		spiderShots[player] = nil
		relicTriggers.set(player, SPIDER, false)
		return
	end
	local needed = helpers.data(SPIDER, "everyShots", 3)
	local count = (spiderShots[player] or 0) + 1
	if count >= needed then
		count = 0
		spiderArmed[player] = true
	end
	spiderShots[player] = count
	relicTriggers.set(player, SPIDER, count == needed - 1)
end

-- Where the armed shot landed, hit or miss (`model`: the enemy it hit, or
-- nil), it bursts into `darts` poison arrows, evenly round from a random
-- start (8, a spider's legs; 6 until 2026-12-08). Since 2026-12-07 each is a real shot
-- (relicShots, kind SpiderArrowShot): the Travelers Bow's arrow, poison
-- green, flying the bow's own speed and drop, through the enemy it burst
-- from. Since 2026-12-08 it is LOBBED as the bow lobs a shot with no
-- target (ProjectileWeapon's ballisticAim): up at the angle that brings
-- it down on the floor the bow's maxRange out (it left level before and
-- skimmed into the floor). The first OTHER enemy it flies into takes
-- dartDamage of the shot's damage (the relic lane) and is Poisoned.
-- ONE ARROW PER ENEMY (2026-12-08, the user's call): a burst hits each
-- enemy once; a later arrow of the same burst that reaches it does
-- nothing.

-- The floor under `point` (or `point` with none).
local function floorBelow(point: Vector3): Vector3
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local ignore: { Instance } = {}
	local ignoreInstances = workspace:FindFirstChild("IgnoreInstances")
	if ignoreInstances then
		table.insert(ignore, ignoreInstances)
	end
	for _, other in game:GetService("Players"):GetPlayers() do
		if other.Character then
			table.insert(ignore, other.Character)
		end
	end
	params.FilterDescendantsInstances = ignore
	local hit = workspace:Raycast(point + Vector3.new(0, 4, 0), Vector3.new(0, -20, 0), params)
	return if hit then hit.Position else point
end

-- The launch direction that lands a shot of `speed` under `gravity` on
-- `target` (the low arc; ProjectileWeapon's ballisticDirection), or nil.
local function ballisticDirection(origin: Vector3, target: Vector3, speed: number, gravity: number): Vector3?
	local offset = target - origin
	local flat = Vector3.new(offset.X, 0, offset.Z)
	local dx = flat.Magnitude
	if dx < 1e-3 or speed <= 0 or gravity <= 0 then
		return nil
	end
	local speed2 = speed * speed
	local disc = speed2 * speed2 - gravity * (gravity * dx * dx + 2 * offset.Y * speed2)
	if disc < 0 then
		return nil
	end
	local angle = math.atan((speed2 - math.sqrt(disc)) / (gravity * dx))
	return flat.Unit * math.cos(angle) + Vector3.yAxis * math.sin(angle)
end

local function spiderBurst(player: Player, position: Vector3, model: Model?, shotDamage: number, normal: Vector3?)
	if not helpers.owns(player, SPIDER) then
		return
	end
	local root = model and getRoot(model)
	local center = if root then root.Position else position + Vector3.new(0, SPIDER_MISS_LIFT, 0)
	if not root then
		-- Off the face it struck; with none (out of range), back toward the
		-- shooter.
		local away = normal
		if not away or away.Magnitude < 1e-3 then
			local shooter = player.Character and getRoot(player.Character)
			local back = if shooter then shooter.Position - center else Vector3.zero
			back = Vector3.new(back.X, 0, back.Z)
			away = if back.Magnitude > 1e-3 then back else nil
		end
		if away then
			center = position + away.Unit * SPIDER_SURFACE_BACKOFF + Vector3.new(0, SPIDER_MISS_LIFT, 0)
		end
	end
	local bow: any = WeaponData[SPIDER_ARROW_WEAPON]
	local reach = (bow and tonumber(bow.maxRange)) or 35
	local speed = (bow and tonumber(bow.velocity)) or 150
	local drop = (bow and tonumber(bow.drop)) or 80
	local darts = math.max(math.floor(helpers.data(SPIDER, "darts", 8)), 1)
	local damage = shotDamage * helpers.data(SPIDER, "dartDamage", 0.4)
	local startAngle = math.random() * 2 * math.pi
	-- The enemies this burst has hit (one arrow each).
	local struck: { [Model]: boolean } = {}
	helpers.fx("VenomBurst", if root then center else position, nil, nil, nil, player)
	-- The enemy the shot struck takes one arrow's worth at once (2026-12-26:
	-- the arrows start inside it and fly out past it, so a lone enemy or
	-- a boss got nothing from the burst).
	if model then
		local humanoid = model:FindFirstChildOfClass("Humanoid")
		if humanoid and humanoid.Health > 0 then
			struck[model] = true
			helpers.takeDamage(player, humanoid, damage, false, false, nil, true)
			helpers.statusService():ApplyStatus(player, model, StatusConditions.Poison)
		end
	end
	for index = 1, darts do
		local angle = startAngle + (index - 1) * 2 * math.pi / darts
		local look = Vector3.new(math.sin(angle), 0, math.cos(angle))
		local aim = ballisticDirection(center, floorBelow(center + look * reach), speed, drop) or look
		relicShots.fire(
			player,
			"SpiderArrowShot",
			center,
			aim,
			SPIDER_ARROW_WEAPON,
			0,
			function(_at: Vector3, target: Model?)
				if not target or target == model or struck[target] then
					return
				end
				local humanoid = target:FindFirstChildOfClass("Humanoid")
				if not humanoid or humanoid.Health <= 0 then
					return
				end
				struck[target] = true
				helpers.takeDamage(player, humanoid, damage, false, false, nil, true)
				helpers.statusService():ApplyStatus(player, target, StatusConditions.Poison)
			end,
			true,
			0,
			nil,
			if model then { model :: Instance } else nil
		)
	end
end

--[ Handlers ]--

-- Every gun shot, the moment it is fired: Evil Eye's count. The Nth is
-- primed.
function Venom.onRangedFire(player: Player, _origin: Vector3, _direction: Vector3, _weaponName: string)
	spiderFire(player)
	eyeShotIsPoison[player] = nil
	-- A primed shot that missed is over once the NEXT shot leaves (audit
	-- 2026-11-28): its 1.5 s wait outlasted a bow's 0.65 s between shots,
	-- so the plain 4th shot could take the 3rd's bonus and Poison.
	eyePrimedUntil[player] = nil
	if not helpers.owns(player, EVIL_EYE) then
		eyeShots[player] = nil
		relicTriggers.set(player, EVIL_EYE, false)
		return
	end
	local needed = helpers.data(EVIL_EYE, "everyShots", 3)
	local count = (eyeShots[player] or 0) + 1
	if count >= needed then
		count = 0
		eyePrimedUntil[player] = GameClock.Now() + PRIME_SECONDS
		eyeShotIsPoison[player] = true
	end
	eyeShots[player] = count
	relicTriggers.set(player, EVIL_EYE, count == needed - 1)
end

-- The colour of the shot onRangedFire just counted: "Poison" for the Eye's
-- (ProjectileCastService sends it with the shot, so every client paints
-- exactly that arrow green), nil otherwise.
function Venom.shotTint(player: Player): string?
	return if eyeShotIsPoison[player] then "Poison" else nil
end

-- The shot onRangedFire just counted: Mechatronic Spider's armed shot
-- bursts where it lands.
function Venom.shotOnLand(
	player: Player
): ((position: Vector3, target: Model?, damage: number, normal: Vector3?) -> ())?
	if not spiderArmed[player] then
		return nil
	end
	spiderArmed[player] = nil
	return function(position: Vector3, target: Model?, damage: number, normal: Vector3?)
		spiderBurst(player, position, target, damage, normal)
	end
end

-- A gun shot landed: a primed one deals its bonus and Poisons.
local function evilEyeHit(player: Player, model: Model, dealt: number)
	local primedUntil = eyePrimedUntil[player]
	if not primedUntil then
		return
	end
	eyePrimedUntil[player] = nil
	if GameClock.Now() > primedUntil or not helpers.owns(player, EVIL_EYE) then
		return
	end
	local humanoid = model:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 then
		return
	end
	local bonus = dealt * helpers.data(EVIL_EYE, "bonusDamage", 0.5)
	if bonus > 0 then
		-- The RAW path (audit 2026-11-28; the relic lane before): `dealt` is
		-- a finished hit, and the relic lane rolled variance and applied
		-- vulnerability and the shrine multiplier to its share a second
		-- time, so "+50%" came out higher.
		helpers.takeDamage(player, humanoid, bonus, false, true)
	end
	helpers.statusService():ApplyStatus(player, model, StatusConditions.Poison, false)
end

-- A gun shot landed: Evil Eye's primed shot first (its Poison counts for
-- the Rot Eye on the same shot), then the Rot Eye's lasers off a Poisoned
-- enemy.
function Venom.onRangedHit(player: Player, model: Model, dealt: number, _wasCrit: boolean)
	evilEyeHit(player, model, dealt)
	-- A shot that KILLS still calls the lasers, at the other Poisoned
	-- enemies around the body (audit 2026-11-28: a killing shot fired
	-- none; whether the dead enemy was Poisoned can no longer be read).
	if helpers.owns(player, ZOMBIE_BOMB) and (not isAlive(model) or isPoisoned(model)) then
		fireLasers(player, model)
	end
end

-- The gun was put away (a respawn): the count starts over.
function Venom.onWeaponStowed(player: Player, lane: string)
	if lane == "Ranged" then
		spiderShots[player] = nil
		spiderArmed[player] = nil
		eyeShots[player] = nil
		eyePrimedUntil[player] = nil
		eyeShotIsPoison[player] = nil
	end
end

-- Once a second: the owner's eye is kept up at their shoulder.
function Venom.onTick(player: Player)
	local root = getRoot.fromPlayer(player)
	if root and helpers.owns(player, ZOMBIE_BOMB) then
		local position = (root.CFrame * CFrame.new(ROT_EYE_OFFSET)).Position
		helpers.fx("RotEye", position, nil, 0, ROT_EYE_KEEPALIVE_SECONDS, player)
	end
end

function Venom.onPlayerRemoved(player: Player)
	spiderShots[player] = nil
	spiderArmed[player] = nil
	lastLaserAt[player] = nil
	eyeShots[player] = nil
	eyePrimedUntil[player] = nil
	eyeShotIsPoison[player] = nil
end

return Venom
