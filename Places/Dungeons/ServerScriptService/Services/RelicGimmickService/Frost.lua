--!strict
--[[
	Module: RelicGimmickService/Frost
	Description:
	Frost's gimmick epics (Magic / Chill). Their hits are ARCANE damage, so
	every Arcane relic amplifies them, they can crit, and each one calls
	Icy Arctic Fowl's shard. The wyrm's orbs always Chill.

	  Ice Dragon Slayer   FROST WYRM: a frost wyrm hovers above your shoulder
	                      for as long as you hold the relic. Every
	                      `breathInterval` it fires a frost orb that HOMES on
	                      the nearest enemy in range (2026-11-05: its blast on
	                      each Spell left). It bursts (`orbRadius`) and
	                      Chills; the same damage to every enemy (its bonus
	                      on a Chilled one left on 2026-12-03).
	  Icy Arctic Fowl     BLIZZARD (2026-11-05; a Spell's hits only before):
	                      every ARCANE hit of yours -- a spell, the wyrm, a
	                      Frost Zone, an Ice Arrow, a Paintball -- sends a
	                      homing ice shard at the enemy it hit, bursting
	                      (`burstRadius`); a Chilled enemy takes
	                      `chilledMultiplier` x. The shards deal REGULAR
	                      (relic-lane) damage, so they never call more.
	  Frozen Blue Ice     ICE ARROW: every `everyHits`-th ranged shot fires
	  Crossbow            one after the shot (relicShots follow); it deals
	                      Arcane Damage (2026-11-05) and Chills.
	  Staff of Azure      FROST ZONE (2026-10-30; the Mage Staff's field
	  Ever Ice            until then): a Spell's first hit leaves a zone of
	                      ice there for `zoneSeconds`; zones from earlier
	                      casts stay. Each Chills an enemy inside at most
	                      once every `chillEvery` seconds and deals its
	                      per-level Arcane damage every second. (Its +35%
	                      Chill slow is a StatusConditionData row.)
	  Korblox Mage Staff  ICE GLYPH (2026-10-30): worn while Frostburst
	                      (Lib/azureGlyph). Its +30% Arcane Damage and +35%
	                      Chill chance on Spells while Frostburst live in
	                      DamageService/AuraDamage and StatusConditionService.
	  Frozen Blue Ice     ICE ARROW (2026-11-01, the tree's enabler): every
	  Crossbow            `everyHits`-th gun SHOT (2026-11-04; landed hits
	                      before) fires an arrow WITH the shot, straight
	                      along its aim (Lib/relicShots, no homing): the
	                      first mob it flies into takes per-level relic
	                      damage and a Chill; a wall stops it for nothing.
	                      (It restored 5% Mana a hit, 2026-11-05 to
	                      2026-12-08.)

	The clients draw everything (helpers.fx); the server only aims, waits
	out each flight and lands the hits where the packet said they land.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local AuraNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.AuraNames)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local snapToGround = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.snapToGround)
local helpers = require(script.Parent.Lib.gimmickHelpers)
local relicTriggers = require(script.Parent.Lib.relicTriggers)
local relicShots = require(script.Parent.Lib.relicShots)
local azureGlyph = require(script.Parent.Lib.azureGlyph)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)

local WYRM = RelicNames["Ice Dragon Slayer"]
local FOWL = RelicNames["Icy Arctic Fowl"]
local CROSSBOW = RelicNames["Frozen Blue Ice Crossbow"]
-- The Ice Arrow's beat, the Magenta Paintball's: the arrow leaves
-- ICE_ARROW_DELAY after the shot that sets it off, with no draw animation
-- of its own (2026-11-11; 0.5 s, with a second draw timed to it, from
-- 2026-11-08).
local ICE_ARROW_DELAY = 0.1
-- Off a bow it flies this share of the bow's speed, along the bow's arc
-- (as far, slower; 2026-11-11).
local ICE_ARROW_SPEED_SCALE = 0.6
local STAFF = RelicNames["Korblox Mage Staff"]
local AZURE = RelicNames["Staff of Azure Ever Ice"]
-- Ice Nova on Arcane takedowns (2026-12-07).
local SPELL_BOOK = RelicNames["Korblox Spell Book"]
-- The quiet Frost relics (2026-12-25). Blizzard Wand: a Spell that hits a
-- Chilled enemy refunds data.manaRefund of what the cast cost, once a
-- cast. Ice Cream: a takedown of a Chilled enemy cuts the owner's
-- remaining Spell cooldowns by data.cooldownCut. (A Spell hitting a
-- Chilled Miniboss or Boss did too for a few hours on 2026-12-25; the
-- user's call: too complicated, takedowns only.)
local WAND = RelicNames["Blizzard Wand"]
local ICE_CREAM = RelicNames["Ice Cream"]

-- Frost Wyrm: where its orbs start in its caster's frame (about where
-- the client's wyrm floats) and its reach.
local WYRM_OFFSET = CFrame.new(-3.5, 6, 3)
local WYRM_RANGE = 25
-- The periodic orb bursts once it is this close to its target's root, and
-- gives up (bursting where it is) after ORB_MAX_SECONDS.
local ORB_CONTACT_STUDS = 2.5
local ORB_MAX_SECONDS = 1.5

-- The wyrm is permanent while held: the client keeps it this long past
-- each once-a-second re-send.
local WYRM_KEEPALIVE_SECONDS = 2

-- Blizzard: the shards' flight is the Fowl's data (shardSpeed ...).
-- Where a player's shards come up out of the floor, in turn, in the
-- caster's frame: right, left, behind.
local SHARD_SPAWN_OFFSETS = {
	Vector3.new(2.5, 0, 0.5),
	Vector3.new(-2.5, 0, 0.5),
	Vector3.new(0, 0, 2.5),
}
-- The floor under a character's root.
local SHARD_GROUND_DROP = 2.8

-- Frost Zone: how often it looks for enemies inside.
local FIELD_SCAN_SECONDS = 0.25
-- The authored zone (GameAssets.VFX.RelicFX.FrostField) builds for this
-- long before it bursts: the zone's seconds and its first tick start then
-- (2026-11-26; RelicGimmickFXController FROST_FIELD_WINDUP_SECONDS).
local FIELD_WINDUP_SECONDS = 0.55

-- Ice Arrow (2026-11-04): its studs a game second.
local ARROW_SPEED = 90

local Frost = {}

-- Ice Cream: takes its cut off what is left of the owner's Spell cooldowns.
local function cutCooldowns(player: Player)
	local arcane: any = Blitz.OptionalService("ArcaneService")
	if arcane then
		arcane:CutCooldowns(player, helpers.data(ICE_CREAM, "cooldownCut", 0.15))
	end
end

-- Gives `player` back `points` of Mana (Blizzard Wand), up to their max.
local function restoreManaPoints(player: Player, points: number)
	local arcane: any = Blitz.OptionalService("ArcaneService")
	local data = arcane and arcane:GetPlayerArcaneData(player)
	if not data or not data.maxMana or points <= 0 then
		return
	end
	local after = math.min(data.mana + points, data.maxMana)
	if after > data.mana then
		arcane:SetPlayerArcaneData(player, after, data.maxMana)
	end
end

type Wyrm = { expiresAt: number, nextBreath: number }
local wyrms: { [Player]: Wyrm } = {}
-- Frozen Blue Ice Crossbow: gun shots since the last arrow.
local crossbowHits: { [Player]: number } = {}
-- Mage Staff: [player][spell] = a field is still owed by that cast.
local pendingFields: { [Player]: { [string]: boolean } } = {}
-- Blizzard Wand: [player][spell] = the Mana that cast cost, until its
-- refund is paid (or the spell is cast again).
local wandCastCosts: { [Player]: { [string]: number } } = {}
-- Icy Arctic Fowl: how many shards each player has sent (picks the next
-- spawn offset, and names the shard to the clients).
local fowlShardsSent: { [Player]: number } = {}
-- Icy Arctic Fowl: [player][enemy] = when that enemy may call that player's
-- next shard (shardCooldown; weak on the enemy).
local fowlShardReadyAt: { [Player]: { [Model]: number } } = {}
-- Icy Arctic Fowl: when each of the player's last shardsPerSecond shards
-- was sent, oldest first (the cap on shards in any one second).
local fowlRecentShards: { [Player]: { number } } = {}
-- One arcane hit from a Frost gimmick: damage, a guaranteed Chill when
-- `chills`, and the arcane on-hit appliers (not a cast, so the spell-only
-- rows stay out).
local function frostHit(player: Player, model: Model, humanoid: Humanoid, damage: number, chills: boolean)
	helpers.takeDamage(player, humanoid, damage, true, false, false)
	local statusService = helpers.statusService()
	if chills then
		statusService:ApplyStatus(player, model, StatusConditions.Chill)
	end
	statusService:ApplyArcaneOnHitStatuses(player, model, false)
end

-- A frost burst of `radius` at `position`, now.
-- `chilledMultiplier` (Icy Arctic Fowl, 2026-10-31): an enemy already
-- Chilled takes the burst that many times over.
local function burstAt(
	player: Player,
	position: Vector3,
	radius: number,
	damage: number,
	chills: boolean,
	chilledMultiplier: number?,
	regular: boolean?
)
	helpers.hitBreakables(player, position, radius)
	local statusService = if chilledMultiplier then helpers.statusService() else nil
	forEachEnemyInRadius(position, radius, function(model: Model, humanoid: Humanoid)
		local amount = damage
		if statusService and chilledMultiplier and statusService:IsStatusActive(model, StatusConditions.Chill) then
			amount = damage * chilledMultiplier
		end
		if regular then
			-- Regular (relic-lane) damage, not Arcane: an Icy Arctic Fowl shard,
			-- so it never calls another shard (2026-11-05).
			helpers.takeDamage(player, humanoid, amount, false, false, false, true)
		else
			frostHit(player, model, humanoid, amount, chills)
		end
	end)
end

--[ Frost Wyrm ]--

-- The periodic orb: homes on the nearest enemy in WYRM_RANGE and bursts on
-- it, or where it last was if it dies first.
local function fireOrb(player: Player, root: BasePart)
	local from = (root.CFrame * WYRM_OFFSET).Position
	local nearest: BasePart? = nil
	local nearestModel: Model? = nil
	local nearestDistance = math.huge
	forEachEnemyInRadius(root.Position, WYRM_RANGE, function(model: Model)
		local targetRoot = getRoot(model)
		local distance = if targetRoot then (targetRoot.Position - root.Position).Magnitude else math.huge
		if targetRoot and distance < nearestDistance then
			nearest, nearestModel, nearestDistance = targetRoot, model, distance
		end
	end)
	if not nearest then
		return
	end
	local targetRoot: BasePart = nearest
	local speed = helpers.data(WYRM, "orbSpeed", 55)
	local radius = helpers.data(WYRM, "orbRadius", 5)
	local damage = helpers.levelDamage(player, helpers.data(WYRM, "damagePerLevel", 15))
	-- Duration is only the client's estimate; both sides home the same way.
	helpers.fx(
		"FrostOrb",
		from,
		targetRoot.Position,
		radius,
		(targetRoot.Position - from).Magnitude / speed,
		player,
		nearestModel
	)
	task.spawn(function()
		local position = from
		local aim = targetRoot.Position
		local launched = GameClock.Now()
		while player.Parent do
			local deltaTime = GameClock.Dt(RunService.Heartbeat:Wait())
			local humanoid = nearestModel and nearestModel:FindFirstChildOfClass("Humanoid")
			if targetRoot.Parent and humanoid and humanoid.Health > 0 then
				aim = targetRoot.Position
			end
			local gap = aim - position
			local step = speed * deltaTime
			if gap.Magnitude <= step + ORB_CONTACT_STUDS then
				burstAt(player, aim, radius, damage, true)
				return
			end
			position += gap.Unit * step
			if GameClock.Now() - launched >= ORB_MAX_SECONDS then
				burstAt(player, position, radius, damage, true)
				return
			end
		end
	end)
end

--[ Frost Field ]--

local function spawnField(player: Player, position: Vector3)
	local ground = snapToGround(position, { mapOnly = true }) or position
	local radius = helpers.data(AZURE, "zoneRadius", 14.4)
	local seconds = helpers.data(AZURE, "zoneSeconds", 5)
	local chillEvery = helpers.data(AZURE, "chillEvery", 2)
	local damage = helpers.levelDamage(player, helpers.data(AZURE, "damagePerLevel", 15))
	helpers.fx("FrostField", ground, nil, radius, seconds)

	local lastChill: { [Model]: number } = {}
	task.spawn(function()
		GameClock.Wait(FIELD_WINDUP_SECONDS)
		local endsAt = GameClock.Now() + seconds
		-- First tick as the zone lands, so a 5 s zone deals 5 ticks (it
		-- dealt 4 when the first waited a second; audit 2026-10-30).
		local nextDamageAt = GameClock.Now()
		while GameClock.Now() < endsAt and player.Parent do
			local now = GameClock.Now()
			local statusService = helpers.statusService()
			local damageTick = now >= nextDamageAt
			if damageTick then
				nextDamageAt += 1
				helpers.hitBreakables(player, ground, radius)
			end
			forEachEnemyInRadius(ground, radius, function(model: Model, humanoid: Humanoid)
				if damageTick and damage > 0 then
					helpers.takeDamage(player, humanoid, damage, true, false, false)
				end
				if lastChill[model] and now - lastChill[model] < chillEvery then
					return
				end
				lastChill[model] = now
				statusService:ApplyStatus(player, model, StatusConditions.Chill)
			end)
			GameClock.Wait(FIELD_SCAN_SECONDS)
		end
	end)
end

--[ Blizzard ]--

-- One shard's flight (the Fowl's data; the clients fly the same curve,
-- RelicGimmickFXController iceShard): it rises out of the floor to
-- shardHoverHeight over shardRiseSeconds, hangs for shardAimSeconds while
-- it turns its nose to `target`, then flies at it, gathering speed
-- (shardAcceleration up to shardSpeed). It bursts on the FIRST enemy
-- within shardContact of it, its target or one in the way, or where it is
-- once its time is up. "IceShardEnd" tells the clients where (Duration is
-- the shard's `id`).
local function flyShard(player: Player, id: number, from: Vector3, target: BasePart, radius: number, damage: number)
	local speed = helpers.data(FOWL, "shardSpeed", 70)
	local acceleration = helpers.data(FOWL, "shardAcceleration", 220)
	local contact = helpers.data(FOWL, "shardContact", 2.5)
	local maxSeconds = helpers.data(FOWL, "shardMaxSeconds", 2)
	local chilledMultiplier = helpers.data(FOWL, "chilledMultiplier", 2)
	local hover = helpers.data(FOWL, "shardHoverHeight", 4.5)
	local holdSeconds = helpers.data(FOWL, "shardRiseSeconds", 0.4) + helpers.data(FOWL, "shardAimSeconds", 0.25)
	local aim = target.Position
	task.spawn(function()
		GameClock.Wait(holdSeconds)
		local position = from + Vector3.new(0, hover, 0)
		local flown = 0
		while player.Parent do
			local deltaTime = GameClock.Dt(RunService.Heartbeat:Wait())
			flown += deltaTime
			local model = target.Parent
			local humanoid = model and model:FindFirstChildOfClass("Humanoid")
			if model and humanoid and humanoid.Health > 0 then
				aim = target.Position
			end
			local gap = aim - position
			local struck = gap.Magnitude <= contact
			if not struck then
				forEachEnemyInRadius(position, contact, function()
					struck = true
				end)
			end
			if struck or flown >= maxSeconds then
				helpers.fx("IceShardEnd", position, nil, radius, id, player)
				burstAt(player, position, radius, damage, false, chilledMultiplier, true)
				return
			end
			local step = math.min(speed, acceleration * flown) * deltaTime
			position += gap.Unit * math.min(step, gap.Magnitude)
		end
	end)
end

--[ Ice Arrow ]--

-- The arrow landed on `target` (nil: a wall, or the end of its range):
-- damagePerLevel x the Power factor on the relic lane (2026-11-02; a share
-- of the hit on the gun lane before), then a Chill outright.
local function iceArrowHit(player: Player, target: Model?)
	local humanoid = target and target:FindFirstChildOfClass("Humanoid")
	if not target or not humanoid or humanoid.Health <= 0 then
		return
	end
	local damage = helpers.levelDamage(player, helpers.data(CROSSBOW, "damagePerLevel", 10))
	-- Arcane Damage (2026-11-05; the relic lane before): Frostburst and
	-- Forbidden Box raise it, and it calls Icy Arctic Fowl's shard.
	helpers.takeDamage(player, humanoid, damage, true, false, false)
	helpers.statusService():ApplyStatus(player, target, StatusConditions.Chill, true)
end

--[ Handlers ]--

-- Every gun shot, the moment it is fired: the crossbow's count. The Nth
-- fires the arrow with it.
function Frost.onRangedFire(player: Player, origin: Vector3, direction: Vector3, weaponName: string)
	if not helpers.owns(player, CROSSBOW) then
		crossbowHits[player] = nil
		relicTriggers.set(player, CROSSBOW, false)
		return
	end
	local needed = helpers.data(CROSSBOW, "everyHits", 3)
	local count = (crossbowHits[player] or 0) + 1
	if count >= needed then
		count = 0
		-- The arrow ICE_ARROW_DELAY later, on the bow's own arc off a bow
		-- (relicShots follow).
		relicShots.fire(player, "IceArrowShot", origin, direction, weaponName, ARROW_SPEED, function(_, target)
			iceArrowHit(player, target)
		end, true, ICE_ARROW_DELAY, ICE_ARROW_SPEED_SCALE)
	end
	crossbowHits[player] = count
	relicTriggers.set(player, CROSSBOW, count == needed - 1)
end

-- The gun was put away: the crossbow's count starts over.
function Frost.onWeaponStowed(player: Player, lane: string)
	if lane == "Ranged" then
		crossbowHits[player] = nil
	end
end

function Frost.onSpellCast(player: Player, vfxName: string, _castCFrame: CFrame?, manaPaid: number?)
	if helpers.owns(player, WAND) then
		local costs = wandCastCosts[player] or {}
		wandCastCosts[player] = costs
		costs[vfxName] = if manaPaid and manaPaid > 0 then manaPaid else nil
	end
	if helpers.owns(player, AZURE) then
		local pending = pendingFields[player] or {}
		pendingFields[player] = pending
		pending[vfxName] = true
	end
	-- (Ice Dragon Slayer's blast with each Spell left 2026-11-05: it blasts
	-- every 1.5s only. Icy Arctic Fowl answers every Arcane hit now,
	-- onAttackHit.)
end

-- Icy Arctic Fowl (2026-11-05; a Spell's hits only before): every ARCANE
-- hit sends a homing shard at the enemy it hit -- a spell, the Frost Dragon,
-- the Frost Zone, an Ice Arrow, a Paintball. The shards deal regular damage,
-- so they never call more shards. One enemy calls at most one shard per
-- shardCooldown from each player (2026-11-27: a multi-hit spell poured
-- them out).
function Frost.onAttackHit(player: Player, model: Model, isMagic: boolean)
	if not isMagic or not helpers.owns(player, FOWL) then
		return
	end
	local targetRoot = getRoot(model)
	local liveRoot = getRoot.fromPlayer(player)
	if not targetRoot or not liveRoot then
		return
	end
	local readyAt = fowlShardReadyAt[player]
	if not readyAt then
		readyAt = setmetatable({}, { __mode = "k" }) :: any
		fowlShardReadyAt[player] = readyAt
	end
	local now = GameClock.Now()
	if now < (readyAt[model] or 0) then
		return
	end
	-- At most shardsPerSecond in any second (2026-11-28): a hit over the
	-- cap calls nothing and leaves its enemy free to call the next one.
	local recent = fowlRecentShards[player]
	if not recent then
		recent = {}
		fowlRecentShards[player] = recent
	end
	local cap = helpers.data(FOWL, "shardsPerSecond", 4)
	if #recent >= cap then
		if now - recent[1] < 1 then
			return
		end
		table.remove(recent, 1)
	end
	table.insert(recent, now)
	readyAt[model] = now + helpers.data(FOWL, "shardCooldown", 1)

	local sent = (fowlShardsSent[player] or 0) + 1
	fowlShardsSent[player] = sent
	local radius = helpers.data(FOWL, "burstRadius", 6)
	local damage = helpers.levelDamage(player, helpers.data(FOWL, "damagePerLevel", 8))
	local offset = SHARD_SPAWN_OFFSETS[(sent - 1) % #SHARD_SPAWN_OFFSETS + 1]
	local from = (liveRoot.CFrame * CFrame.new(offset)).Position - Vector3.new(0, SHARD_GROUND_DROP, 0)
	helpers.fx("IceShard", from, targetRoot.Position, radius, sent, player, model)
	flyShard(player, sent, from, targetRoot, radius, damage)
end

-- THE FROST ZONE LANDS WHERE THE SPELL LANDED (2026-12-04, the user's
-- call): on the spell's impact (`impactAt`: a blast's centre, the point
-- its projectile struck, a vortex's heart, the Water Dragon's explosion),
-- not on the enemy it hit. Still only once a cast and only when the cast
-- hit something. Until then it went on the first enemy hit (on `hitAt`
-- since 2026-11-28, where it stood, so a killing hit still left one).
function Frost.onSpellHit(player: Player, vfxName: string, model: Model, hitAt: Vector3?, impactAt: (Vector3 | false)?)
	-- Blizzard Wand: this cast's first hit on a Chilled enemy pays the
	-- refund; the cast owes nothing after it, however many it hits.
	local costs = wandCastCosts[player]
	local paid = costs and costs[vfxName]
	if costs and paid then
		if not helpers.owns(player, WAND) then
			wandCastCosts[player] = nil
		elseif helpers.statusService():IsStatusActive(model, StatusConditions.Chill) then
			costs[vfxName] = nil
			restoreManaPoints(player, paid * helpers.data(WAND, "manaRefund", 0.25))
		end
	end

	local pending = pendingFields[player]
	if not pending or not pending[vfxName] then
		return
	end
	-- The Staff left since the cast (a cast that hit nothing keeps its
	-- zone owed): nothing is owed any more.
	if not helpers.owns(player, AZURE) then
		pendingFields[player] = nil
		return
	end
	-- A hit on the way to the impact (impactAt false) keeps the zone owed.
	if impactAt == false then
		return
	end
	local root = getRoot(model)
	local position = impactAt or (if root then root.Position else hitAt)
	if position then
		pending[vfxName] = nil
		spawnField(player, position)
	end
end

-- Every frame: the wyrms' periodic orbs and lifetimes.
function Frost.onHeartbeat(now: number)
	for player, wyrm in wyrms do
		local root = getRoot.fromPlayer(player)
		if now >= wyrm.expiresAt or not root then
			wyrms[player] = nil
		elseif now >= wyrm.nextBreath then
			wyrm.nextBreath = now + helpers.data(WYRM, "breathInterval", 1.5)
			-- It holds its breath while its owner is down or dead, or a
			-- cutscene plays (2026-12-24, the user's call).
			if not helpers.held(player) then
				fireOrb(player, root)
			end
		end
	end
end

-- Once a second per player: Korblox Mage Staff's Ice Glyph kept in step
-- with Frostburst (worn while it is up), then the wyrm.
function Frost.onTick(player: Player)
	local character = player.Character
	local glyphRoot = getRoot.fromPlayer(player)
	if character and glyphRoot then
		local glyph = azureGlyph.find(character)
		local owns = helpers.owns(player, STAFF) and glyphRoot:FindFirstChild(AuraNames.Frostburst) ~= nil
		if owns and not glyph then
			azureGlyph.spawn(character, glyphRoot)
		elseif glyph and not owns then
			azureGlyph.dismiss(glyph)
		end
	end

	-- Ice Dragon Slayer: the wyrm is up for as long as the relic is held.
	if glyphRoot and helpers.owns(player, WYRM) then
		local wyrm = wyrms[player]
		if not wyrm then
			wyrm = { expiresAt = 0, nextBreath = GameClock.Now() + 0.5 }
			wyrms[player] = wyrm
		end
		wyrm.expiresAt = GameClock.Now() + WYRM_KEEPALIVE_SECONDS
		helpers.fx("WyrmSummon", glyphRoot.Position, nil, nil, WYRM_KEEPALIVE_SECONDS, player)
	end
end

-- KORBLOX SPELL BOOK (2026-12-07): a takedown whose last hit was Arcane
-- Damage bursts into an Ice Nova where the enemy fell: every enemy within
-- novaRadius takes damagePerLevel x level (since 2026-12-08; relic-lane
-- damage, not Arcane, so a Nova's kills never set off more Novas through
-- it) and is Chilled, and the owner gets manaFraction of max Mana back.
function Frost.onTakedown(player: Player, fallen: Model, position: Vector3, lastHitKind: string?)
	-- Ice Cream: any takedown of a Chilled enemy, whatever dealt it.
	if helpers.owns(player, ICE_CREAM) and helpers.statusService():IsStatusActive(fallen, StatusConditions.Chill) then
		cutCooldowns(player)
	end
	if lastHitKind ~= "Arcane" or not helpers.owns(player, SPELL_BOOK) then
		return
	end
	local radius = helpers.data(SPELL_BOOK, "novaRadius", 15)
	helpers.fx("IceNova", position, nil, radius, nil, player)
	local damage = helpers.levelDamage(player, helpers.data(SPELL_BOOK, "damagePerLevel", 15))
	local statusService = helpers.statusService()
	helpers.hitBreakables(player, position, radius)
	forEachEnemyInRadius(position, radius, function(model: Model, humanoid: Humanoid)
		helpers.takeDamage(player, humanoid, damage, false, false, false, true)
		statusService:ApplyStatus(player, model, StatusConditions.Chill)
	end)
	helpers.restoreMana(player, helpers.data(SPELL_BOOK, "manaFraction", 0.05))
end

function Frost.onPlayerRemoved(player: Player)
	wyrms[player] = nil
	fowlShardsSent[player] = nil
	fowlShardReadyAt[player] = nil
	fowlRecentShards[player] = nil
	pendingFields[player] = nil
	wandCastCosts[player] = nil
	crossbowHits[player] = nil
end

return Frost
