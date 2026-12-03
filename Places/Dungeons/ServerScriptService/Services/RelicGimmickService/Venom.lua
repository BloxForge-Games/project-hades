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
local relicTriggers = require(script.Parent.Lib.relicTriggers)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local ZOMBIE_BOMB = RelicNames["Zombie Bomb"]
local EVIL_EYE = RelicNames["Korblox Evil Eye"]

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

--[ Handlers ]--

-- Every gun shot, the moment it is fired: Evil Eye's count. The Nth is
-- primed.
function Venom.onRangedFire(player: Player, _origin: Vector3, _direction: Vector3, _weaponName: string)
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
	lastLaserAt[player] = nil
	eyeShots[player] = nil
	eyePrimedUntil[player] = nil
	eyeShotIsPoison[player] = nil
end

return Venom
