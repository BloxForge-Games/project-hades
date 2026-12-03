--!strict
--[[
	Module: DamageService/AuraDamage.lua
	Description:
	The AURA-driven additive damage bonuses, folded into one module so the
	orchestrator's sum stays flat:

	  Enflamed      +50% Weapon Damage while up (AuraData owns it).
	  Faux          +15% MORE Weapon Damage while Enflamed (relic callback).
	  Firebrand
	  Frostburst    +50% Magic Damage while up (AuraData).
	  Blizzard      +15% MORE Magic Damage while Frostburst (relic callback).
	  Wand
	  Stonebound    +damage payload from the marker attributes (base 25% +
	                the owner's Leland and Spartan riders), weapon AND arcane.
	  Granite       +25% on MELEE hits while Stonebound (relic callback,
	  Gauntlet      2026-10-30).

	Returns BONUS damage (damage x summed fractions + flats) for the
	orchestrator's additive pool.

	REMOVED 2026-11-27, two riders whose relics were reworked but whose
	callbacks were still summed here as fractions:
	  Golden Steampunk Gloves  "+20% while any Barrier is up". Its callback
	                 is the shockwave's damage per level (30) now, so a
	                 Shield meant +3000% damage on every hit.
	  Korblox Mage Staff  "Ice Glyph, Arcane while Frostburst". Its callback
	                 is its casts per free cast (3) now, so Frostburst meant
	                 +300% Arcane damage.
	A relic's callback is only a fraction here if its card says so.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local AuraService = require(ServerScriptService.Services.AuraService)
local DamageService = require(script.Parent)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local AuraNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.AuraNames)
local AuraData = require(ReplicatedStorage.Submodules.Core.Shared.Data.AuraData)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)

type RelicSnapshot = DamageService.RelicSnapshot

return function(player: Player, snapshot: RelicSnapshot, damage: number, isMagic: boolean, isMelee: boolean?)
	local character: Model? = player.Character

	local hrp = getRoot(character)
	if not character or not hrp then
		return 0
	end

	local fraction = 0

	if not isMagic and hrp:FindFirstChild(AuraNames.Enflamed) then
		fraction += (AuraData[AuraNames.Enflamed].weaponDamagePercent or 0) * DamageService.AuraScale(snapshot)

		-- Faux Firebrand rides the same window. Raw fraction, not a
		-- multiplier: its callback returns 0.20, not 1.20.
		if DamageService.RelicCount(snapshot, RelicNames["Faux Firebrand"]) > 0 then
			fraction += DamageService.RelicEffect(snapshot, RelicNames["Faux Firebrand"]) or 0
		end
	end

	if isMagic and hrp:FindFirstChild(AuraNames.Frostburst) then
		fraction += (AuraData[AuraNames.Frostburst].magicDamagePercent or 0) * DamageService.AuraScale(snapshot)

		-- Frostbrand rides the same window. Raw fraction like Faux
		-- Firebrand, its Frost-side counterpart.
		if DamageService.RelicCount(snapshot, RelicNames["Frostbrand"]) > 0 then
			fraction += DamageService.RelicEffect(snapshot, RelicNames["Frostbrand"]) or 0
		end
	end

	-- Stonebound: damage payload straight off the marker (owner riders
	-- already folded in by AuraService).
	if AuraService then
		local stoneboundDamage = AuraService:GetStoneboundPayload(character)
		fraction += stoneboundDamage
	end

	if
		isMelee
		and hrp:FindFirstChild(AuraNames.Stonebound)
		and DamageService.RelicCount(snapshot, RelicNames["Rolling Pin"]) > 0
	then
		fraction += DamageService.RelicEffect(snapshot, RelicNames["Rolling Pin"]) or 0
	end

	-- Stonefist Gauntlet (2026-10-31): while Stonebound, the owner's live
	-- damage REDUCTION (the payload's second value, riders included) joins
	-- the sum as damage, weapon and arcane alike.
	if AuraService and DamageService.RelicCount(snapshot, RelicNames["Stonefist Gauntlet"]) > 0 then
		local _, stoneboundReduction = AuraService:GetStoneboundPayload(character)
		fraction += stoneboundReduction
	end

	return math.round(damage * fraction)
end
