--!strict
--[[
	Module: RelicGimmickService/Earth
	Description:
	Earth's gimmicks after the 2026-11-01 rework (Orbs and Fracture). Every
	hit here is a relic burst on the untyped lane; every number is the
	relic's RelicData `data`:

	  Golden Steampunk Gloves  every swingsDaggers / swingsSword /
	                        swingsGreatsword melee SWING (4 / 3 / 2) sends a
	                        shockwave out of the enemy the swing struck
	                        (or just ahead when it struck nothing):
	                        Power-scaled damage in `radius` and Fracture on
	                        everything in it.
	  Earth Protection Orb  THE ORB BANK: a Health or Mana Orb collected
	                        while that bar is at storeThreshold (95%) of
	                        its max is stored (up to maxOrbs; DropService
	                        asks OrbBankIntercept before restoring). Every
	                        spendInterval the bank spends one orb if a bar
	                        is below the threshold, Health first, at the
	                        orb's normal value. The stored orbs ride the
	                        character's EarthOrbBank attribute (one letter
	                        per orb, H / M) for EarthOrbBankController.
	  Bundle of TNT         an Orb pickup grants a shieldPercent Shield for
	                        shieldSeconds, tagged; when the owner's last
	                        tagged Shield ends (expired or broken,
	                        ShieldService.OnTaggedShieldEnded) it explodes
	                        for damagePerLevel x level in `radius`,
	                        Fracturing everything hit, once per
	                        cooldownSeconds.
	  Earth Summoning Horn  every Orb pickup grants the owner a
	                        shieldPercent Shield for shieldSeconds
	                        (untagged: never a TNT blast) and gives every
	                        OTHER player within `radius` the same restore
	                        the owner got. (Its damage shockwave left
	                        2026-11-08.)
	  Golem's Hammer        An Orb the owner USES sets off a quake at once
	                        (one per orbQuakeCooldown). While
	                        in combat (a living mob within `radius`, or
	                        damage dealt or taken within COMBAT_LINGER) the
	                        ground quakes every quakeEverySeconds for
	                        damagePerLevel x level in `radius`, x
	                        fracturedMultiplier on enemies already
	                        Fractured, then Fractures everything hit.

	The visuals are helpers.fx packets (RelicGimmickFXController draws
	Boulder and Quake) and the TNT blast's own broadcast
	(RelicNetwork.TntExplosionEffect, drawn by RelicController).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
local DropTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DropTypes)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local combatProximity = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.combatProximity)
local RelicNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Relic)
local helpers = require(script.Parent.Lib.gimmickHelpers)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local GLOVES = RelicNames["Golden Steampunk Gloves"]
-- The Gloves' shockwave bursts this far in front of the swinger.
local GLOVES_FORWARD_STUDS = 5
local ORB_BANK = RelicNames["Earth Protection Orb"]
-- Stamped on the character each time the bank spends an orb: its letter
-- (H / M) and a running count, so every spend is a change.
local ORB_SPENT_ATTRIBUTE = "EarthOrbSpent"
local TNT = RelicNames["Bundle of TNT"]
local HORN = RelicNames["Earth Summoning Horn"]
local GOLEM = RelicNames["Golem's Hammer"]
-- Health and Mana back on Fractured takedowns (2026-12-07; Space
-- Sandwich's until 2026-12-08).
local LELAND = RelicNames["Leland the Lolturtle"]

-- The character attribute carrying the bank: one letter per stored orb
-- (ORB_LETTERS), nil when empty. EarthOrbBankController reads it.
local ORB_BANK_ATTRIBUTE = "EarthOrbBank"
local ORB_LETTERS: { [string]: string } = {
	[DropTypes.Health] = "H",
	[DropTypes.Mana] = "M",
}

-- Bundle of TNT's Shields carry this tag, so only THEY detonate when they
-- end (ShieldService.OnTaggedShieldEnded).
local TNT_SHIELD_TAG = "BundleOfTnt"

-- Golem's Hammer: damage dealt or taken keeps the owner "in combat" this
-- long after the last hit, on top of the living-mob proximity check.
local COMBAT_LINGER_SECONDS = 4
-- The authored quake (GameAssets.VFX.RelicFX.GolemQuake) gathers for this
-- long before the ground breaks: the hit waits for it, where the quake
-- started (2026-11-26; RelicGimmickFXController QUAKE_WINDUP_SECONDS).
local QUAKE_WINDUP_SECONDS = 0.7

local Earth = {}

--[ State ]--

type Bank = { orbs: { string }, lastSpend: number, spends: number? }
local banks: { [Player]: Bank } = {}

local lastTntBlast: { [Player]: number } = {}

type GolemState = {
	lastQuake: number,
	-- The last quake an Orb set off (orbQuakeCooldown).
	lastOrbQuake: number?,
	lastCombat: number,
	-- The character whose Humanoid.HealthChanged is being watched for
	-- damage taken, and that connection.
	character: Model?,
	healthConnection: RBXScriptConnection?,
}
local golems: { [Player]: GolemState } = {}

local function dropService(): any
	return helpers.service("DropService")
end

local function shieldService(): any
	return helpers.service("ShieldService")
end

-- The relic-burst hit every Earth blast lands: damage (when any), then
-- Fracture.
local function fractureHit(player: Player, model: Model, humanoid: Humanoid, damage: number)
	if damage > 0 then
		helpers.takeDamage(player, humanoid, damage, false, false, nil, true)
	end
	helpers.statusService():ApplyStatus(player, model, StatusConditions.Fractured)
end

local function isFractured(model: Model): boolean
	return helpers.statusService():IsStatusActive(model, StatusConditions.Fractured) == true
end

-- True while `player` is downed or dead (LifeService holds a downed body
-- at 1 Health, so Health alone never says so). Audit 2026-11-28: the orb
-- bank kept spending into a downed owner, their Golem kept quaking, and
-- the Horn healed and Shielded downed allies.
local function isDown(player: Player): boolean
	local character = player.Character
	return character ~= nil and character:GetAttribute(Attributes.Death) == true
end

--[ Golden Steampunk Gloves ]--

-- Enemies each owner's CURRENT melee swing has hit so far (onMeleeHit
-- counts them; the swing's own hook, which runs after its hits, reads and
-- clears it).
local glovesHits: { [Player]: number } = {}

-- The shockwave out of `center`: every enemy in `radius` takes the
-- Power-scaled damage and is Fractured. Drawn with the Horn's ring kind,
-- in a short pulse.
local function glovesShockwave(player: Player, center: Vector3)
	local radius = helpers.data(GLOVES, "radius", 10)
	helpers.fx("Shockwave", center - Vector3.new(0, 2.5, 0), nil, radius, 0.4, player)
	helpers.hitBreakables(player, center, radius)
	local damage = helpers.levelDamage(player, helpers.data(GLOVES, "damagePerLevel", 30))
	forEachEnemyInRadius(center, radius, function(other: Model, humanoid: Humanoid)
		fractureHit(player, other, humanoid, damage)
	end)
end

-- A melee swing has resolved: one that hit minEnemies (3) or more enemies
-- bursts the shockwave in front of the player (2026-11-29). This hook runs
-- after the swing's hits, which onMeleeHit counted.
-- (Every 3rd swing, a whiff included, before; "charged when you are hit"
-- and "the first melee hit on each enemy" were tried on 2026-11-28.)
local function resolveGlovesSwing(player: Player)
	local hits = glovesHits[player] or 0
	glovesHits[player] = nil
	if hits < helpers.data(GLOVES, "minEnemies", 3) or not helpers.owns(player, GLOVES) then
		return
	end
	local root = getRoot.fromPlayer(player)
	if root then
		local flat = root.CFrame.LookVector * Vector3.new(1, 0, 1)
		local forward = if flat.Magnitude > 1e-3 then flat.Unit else Vector3.zero
		glovesShockwave(player, root.Position + forward * GLOVES_FORWARD_STUDS)
	end
end

-- An Orb `player` just USED (picked up and spent, or spent from the bank;
-- defined with the handlers, below): the Horn's pulse and the Golem's
-- quake. The bank calls it when a stored orb is spent.
local orbConsumed: (player: Player, dropType: string) -> ()
-- Orbs the bank took this frame, per player: the Horn answers an orb when
-- it is CONSUMED, so a banked pickup does not pulse (2026-11-27).
local bankedNow: { [Player]: number } = {}

--[ Earth Protection Orb ]--
--[ Earth Protection Orb ]--

local function stampBank(player: Player, bank: Bank?)
	local character = player.Character
	if not character then
		return
	end
	local letters = ""
	if bank then
		for _, dropType in bank.orbs do
			letters ..= ORB_LETTERS[dropType] or "H"
		end
	end
	character:SetAttribute(ORB_BANK_ATTRIBUTE, if letters ~= "" then letters else nil)
end

local function clearBank(player: Player)
	if banks[player] then
		banks[player] = nil
		stampBank(player, nil)
	end
end

-- The fraction of its max a bar is at: Health from the Humanoid, Mana
-- from ArcaneService's data. Nil when the bar cannot be read.
local function barFraction(player: Player, dropType: string): number?
	if dropType == DropTypes.Health then
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if not humanoid or humanoid.MaxHealth <= 0 then
			return nil
		end
		return humanoid.Health / humanoid.MaxHealth
	elseif dropType == DropTypes.Mana then
		local arcaneService = helpers.service("ArcaneService")
		local arcaneData = arcaneService:GetPlayerArcaneData(player)
		if not arcaneData or (arcaneData.maxMana or 0) <= 0 then
			return nil
		end
		return arcaneData.mana / arcaneData.maxMana
	end
	return nil
end

-- DropService asks this before restoring a Health or Mana Orb. True
-- means the orb went into the bank and restores nothing now.
local function interceptOrb(player: Player, dropType: string): boolean
	if not ORB_LETTERS[dropType] or not helpers.owns(player, ORB_BANK) then
		return false
	end
	-- Teddy Trap: Health Orbs do not heal its owner. One was banked here and
	-- then healed through the bank's own restore (audit 2026-11-28); it is
	-- left to the pickup path, which applies Teddy's rule.
	if dropType == DropTypes.Health and helpers.owns(player, RelicNames["Teddy Trap"]) then
		return false
	end
	-- Stored only when the bar is at or above storeThreshold (95% since
	-- 2026-11-01: an orb heals 5%, so a bar it could not fill counts as
	-- full; 90% before, which banked orbs the player still needed). A
	-- sliver under still counts so float rounding never blocks it.
	local fraction = barFraction(player, dropType)
	if fraction == nil or fraction < helpers.data(ORB_BANK, "storeThreshold", 1) - 0.001 then
		return false
	end
	local bank = banks[player]
	if not bank then
		bank = { orbs = {}, lastSpend = 0 }
		banks[player] = bank
	end
	if #bank.orbs >= helpers.data(ORB_BANK, "maxOrbs", 5) then
		return false
	end
	table.insert(bank.orbs, dropType)
	stampBank(player, bank)
	bankedNow[player] = (bankedNow[player] or 0) + 1
	return true
end

-- One bank's spend step: the oldest stored orb OF THE KIND a bar needs
-- becomes that bar's restore, Health first (2026-11-01: the oldest orb of
-- any kind used to go, so a Mana orb healed). A low bar with no orb of
-- its kind stored waits; the other bar is checked next.
local function spendFromBank(player: Player, bank: Bank, now: number)
	if #bank.orbs == 0 or now - bank.lastSpend < helpers.data(ORB_BANK, "spendInterval", 1) then
		return
	end
	if isDown(player) then
		return
	end
	-- The same sliver of slack the store uses: a bar it calls full is not
	-- one this calls low (an orb stored at 99.95% was spent at once).
	local threshold = helpers.data(ORB_BANK, "spendThreshold", 1) - 0.001
	for _, dropType in { DropTypes.Health, DropTypes.Mana } do
		local fraction = barFraction(player, dropType)
		if fraction == nil or fraction >= threshold then
			continue
		end
		local index = table.find(bank.orbs, dropType)
		if not index then
			continue
		end
		bank.lastSpend = now
		table.remove(bank.orbs, index)
		stampBank(player, bank)
		local drops = dropService()
		drops:RestoreOrb(player, dropType, drops:OrbRestoreMultiplier(player))
		-- Used like a picked-up orb (2026-11-07): the heal / mana burst for
		-- everyone, and the owner's client plays the pickup sound and
		-- sparkle on ORB_SPENT_ATTRIBUTE (EarthOrbBankController).
		drops:PlayOrbPickupVFX(player, dropType)
		-- The stored orb is consumed now.
		orbConsumed(player, dropType)
		local character = player.Character
		if character then
			bank.spends = (bank.spends or 0) + 1
			character:SetAttribute(ORB_SPENT_ATTRIBUTE, (ORB_LETTERS[dropType] or "H") .. tostring(bank.spends))
		end
		return
	end
end

--[ Bundle of TNT ]--

-- Applier `owner`'s last TNT Shield on `holder` just ended: the blast at
-- the holder, once per cooldownSeconds per owner.
local function detonateTnt(owner: Player, holder: Player)
	if not owner.Parent or not helpers.owns(owner, TNT) then
		return
	end
	local root = getRoot.fromPlayer(holder)
	if not root then
		return
	end
	local now = GameClock.Now()
	if now - (lastTntBlast[owner] or -math.huge) < helpers.data(TNT, "cooldownSeconds", 3) then
		return
	end
	lastTntBlast[owner] = now

	local position = root.Position
	local radius = helpers.data(TNT, "radius", 10)
	local damage = helpers.levelDamage(owner, helpers.data(TNT, "damagePerLevel", 25))
	-- Every client plays GameAssets.VFX.BundleOfTNT.Explosion there
	-- (RelicController's handler).
	RelicNetwork.TntExplosionEffect.FireAll(position)
	helpers.hitBreakables(owner, position, radius)
	forEachEnemyInRadius(position, radius, function(model: Model, humanoid: Humanoid)
		fractureHit(owner, model, humanoid, damage)
	end)
end

--[ Earth Summoning Horn ]--

-- An Orb `player` just CONSUMED (picked up and used, or spent from the
-- Earth Protection Orb's bank; not one that only went into the bank,
-- 2026-11-27): the owner's Shield, a ring out to the radius (the HornPulse
-- visual), and for every other player inside it allyShare of the Orb's
-- restore and the same Shield (2026-11-26: the full restore and no Shield
-- before).
local function hornPulse(player: Player, dropType: string)
	local shieldPercent = helpers.data(HORN, "shieldPercent", 0.05)
	local shieldSeconds = helpers.data(HORN, "shieldSeconds", 5)
	shieldService():GrantShield(player, player, shieldPercent, shieldSeconds)
	local root = getRoot.fromPlayer(player)
	if not root then
		return
	end
	local radius = helpers.data(HORN, "radius", 15)
	helpers.fx("HornPulse", root.Position, nil, radius, nil, player)
	local drops = dropService()
	local multiplier = drops:OrbRestoreMultiplier(player) * helpers.data(HORN, "allyShare", 1)
	for _, other in Players:GetPlayers() do
		if other ~= player and not isDown(other) then
			local otherRoot = getRoot.fromPlayer(other)
			if otherRoot and (otherRoot.Position - root.Position).Magnitude <= radius then
				drops:RestoreOrb(other, dropType, multiplier)
				shieldService():GrantShield(player, other, shieldPercent, shieldSeconds)
			end
		end
	end
end

-- Every Health or Mana Orb a player collects (DropService.OnDropCollected).
-- The TNT's Shield answers every pickup, a banked orb too; the Horn and
-- the Golem only an orb that was used (orbConsumed). Whether this one was
-- banked is known once DropService's own listener has asked the bank, in
-- either order, so they wait for the end of this resumption.
local function onOrbCollected(player: Player, dropType: string, _value: number)
	if not ORB_LETTERS[dropType] then
		return
	end
	if helpers.owns(player, TNT) then
		shieldService():GrantShield(
			player,
			player,
			helpers.data(TNT, "shieldPercent", 0.07),
			helpers.data(TNT, "shieldSeconds", 5),
			TNT_SHIELD_TAG
		)
	end
	task.defer(function()
		local banked = bankedNow[player] or 0
		if banked > 1 then
			bankedNow[player] = banked - 1
			return
		elseif banked == 1 then
			bankedNow[player] = nil
			return
		end
		if player.Parent then
			orbConsumed(player, dropType)
		end
	end)
end

--[ Golem's Hammer ]--

local function dropGolem(player: Player)
	local state = golems[player]
	if not state then
		return
	end
	if state.healthConnection then
		state.healthConnection:Disconnect()
	end
	golems[player] = nil
end

local function markCombat(player: Player)
	local state = golems[player]
	if state then
		state.lastCombat = GameClock.Now()
	end
end

-- Keeps the owner's state on their CURRENT character: the Humanoid's
-- HealthChanged marks damage taken as combat.
local function ensureGolem(player: Player)
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not character or not humanoid then
		return
	end
	local state = golems[player]
	if not state then
		state = { lastQuake = 0, lastCombat = -math.huge, character = nil, healthConnection = nil }
		golems[player] = state
	end
	if state.character == character then
		return
	end
	if state.healthConnection then
		state.healthConnection:Disconnect()
	end
	state.character = character
	local lastHealth = humanoid.Health
	state.healthConnection = humanoid.HealthChanged:Connect(function(health: number)
		if health < lastHealth then
			markCombat(player)
		end
		lastHealth = health
	end)
end

local function inCombat(state: GolemState, root: BasePart, now: number): boolean
	if now - state.lastCombat < COMBAT_LINGER_SECONDS then
		return true
	end
	return combatProximity.isNearLivingMob(root.Position, helpers.data(GOLEM, "radius", 12))
end

local function quake(player: Player, root: BasePart)
	local radius = helpers.data(GOLEM, "radius", 12)
	local damage = helpers.levelDamage(player, helpers.data(GOLEM, "damagePerLevel", 25))
	local fracturedMultiplier = helpers.data(GOLEM, "fracturedMultiplier", 2)
	local center = root.Position
	helpers.fx("Quake", center, nil, radius, nil, player)
	GameClock.Delay(QUAKE_WINDUP_SECONDS, function()
		if not player.Parent then
			return
		end
		helpers.hitBreakables(player, center, radius)
		forEachEnemyInRadius(center, radius, function(model: Model, humanoid: Humanoid)
			local dealt = if isFractured(model) then math.round(damage * fracturedMultiplier) else damage
			fractureHit(player, model, humanoid, dealt)
		end)
	end)
end

function orbConsumed(player: Player, dropType: string)
	if helpers.owns(player, HORN) then
		hornPulse(player, dropType)
	end
	-- Golem's Hammer: a quake at once, apart from the combat rhythm.
	local state = golems[player]
	local root = getRoot.fromPlayer(player)
	local now = GameClock.Now()
	if
		state
		and root
		and helpers.owns(player, GOLEM)
		and now - (state.lastOrbQuake or -math.huge) >= helpers.data(GOLEM, "orbQuakeCooldown", 1)
	then
		state.lastOrbQuake = now
		quake(player, root)
	end
end

--[ Handlers ]--

function Earth.onMeleeSwing(
	player: Player,
	_origin: Vector3,
	_look: Vector3,
	_swingDamage: number,
	_connected: boolean,
	_weaponType: string?,
	_startedAt: number?,
	_comboStep: number?
)
	resolveGlovesSwing(player)
end

-- One enemy hit by the swing in progress, for the Gloves.
function Earth.onMeleeHit(player: Player, _model: Model, _damage: number)
	glovesHits[player] = (glovesHits[player] or 0) + 1
end

-- Every weapon or spell hit: damage dealt keeps a Golem owner in combat.
function Earth.onAttackHit(player: Player, _model: Model, _isMagic: boolean)
	markCombat(player)
end

function Earth.onHeartbeat(now: number)
	for player, bank in banks do
		spendFromBank(player, bank, now)
	end
	for player, state in golems do
		local root = getRoot.fromPlayer(player)
		local humanoid = player.Character and player.Character:FindFirstChildOfClass("Humanoid")
		if not root or not humanoid or humanoid.Health <= 0 or isDown(player) then
			continue
		end
		if now - state.lastQuake >= helpers.data(GOLEM, "quakeEverySeconds", 4) and inCombat(state, root, now) then
			state.lastQuake = now
			quake(player, root)
		end
	end
end

-- Once a second: the relics' state follows ownership (a dropped relic
-- empties the bank and stops the quakes), and the Golem watcher follows
-- the character.
function Earth.onTick(player: Player)
	if not helpers.owns(player, ORB_BANK) then
		clearBank(player)
	else
		-- A new character has no attribute yet: restamp so the ring comes
		-- back after a respawn and nothing stored is lost unspent.
		local bank = banks[player]
		local character = player.Character
		if bank and #bank.orbs > 0 and character and character:GetAttribute(ORB_BANK_ATTRIBUTE) == nil then
			stampBank(player, bank)
		end
	end
	if helpers.owns(player, GOLEM) then
		ensureGolem(player)
	else
		dropGolem(player)
	end
end

-- LELAND THE LOLTURTLE (2026-12-08; Space Sandwich's 2026-12-07): a takedown of a FRACTURED enemy gives back
-- healthFraction of max Health and manaFraction of max Mana. Read before
-- MobDeath spends the Fracture on its orb roll.
function Earth.onTakedown(player: Player, model: Model, position: Vector3, _lastHitKind: string?)
	if not helpers.owns(player, LELAND) then
		return
	end
	if not helpers.statusService():IsStatusActive(model, StatusConditions.Fractured) then
		return
	end
	helpers.restoreHealth(player, helpers.data(LELAND, "healthFraction", 0.01))
	helpers.restoreMana(player, helpers.data(LELAND, "manaFraction", 0.01))
	helpers.fx("SandwichFeast", position, nil, nil, nil, player)
end

function Earth.onPlayerRemoved(player: Player)
	glovesHits[player] = nil
	banks[player] = nil
	lastTntBlast[player] = nil
	dropGolem(player)
end

--[ Wiring ]--

-- Required by RelicGimmickService.Start, once every service has run Init,
-- so the Dungeons services it hooks exist.
do
	local drops = dropService()
	drops.OrbBankIntercept = interceptOrb
	drops.OnDropCollected:Connect(onOrbCollected)
	shieldService().OnTaggedShieldEnded:Connect(function(holder: Player, applier: Player, tag: string)
		if tag == TNT_SHIELD_TAG then
			detonateTnt(applier, holder)
		end
	end)
end

return Earth
