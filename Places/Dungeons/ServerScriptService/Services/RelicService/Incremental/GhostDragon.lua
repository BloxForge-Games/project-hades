--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

-- DamageService requires this module at load (directly or through its parent),
-- so this side reaches it lazily: required on first use, once both exist.
local damageServiceLazy: any = nil
local function getDamageService(): any
	if damageServiceLazy == nil then
		damageServiceLazy = (require :: any)(ServerScriptService.Services.DamageService)
	end
	return damageServiceLazy
end
-- RelicService requires this module at load (directly or through its parent),
-- so this side reaches it lazily: required on first use, once both exist.
local relicServiceLazy: any = nil
local function getRelicService(): any
	if relicServiceLazy == nil then
		relicServiceLazy = (require :: any)(ServerScriptService.Services.RelicService)
	end
	return relicServiceLazy
end
-- StatusConditionService requires this module at load (directly or through its parent),
-- so this side reaches it lazily: required on first use, once both exist.
local statusConditionServiceLazy: any = nil
local function getStatusConditionService(): any
	if statusConditionServiceLazy == nil then
		statusConditionServiceLazy = (require :: any)(ServerScriptService.Services.StatusConditionService)
	end
	return statusConditionServiceLazy
end
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
local getRelicLevel = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Player.getRelicLevel)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)

local HITBOX_SIZE_MULTIPLIER = 1.25
-- The Phoenix's damage radius (2026-12-08): as far as its aura draws, half
-- the widest any of Relics.Actives.PhoenixParticle's particles grows, at
-- the relic's auraScale (12.5, the Ghost Dragon arcane's hitbox x 1.25,
-- before). Read once.
local AURA_ASSET = "PhoenixParticle"
local auraRadius: number? = nil
local function getAuraRadius(): number
	if auraRadius then
		return auraRadius
	end
	local fallback = ArcaneData[ArcaneNames["Ghost Dragon"]].hitboxSize.X * HITBOX_SIZE_MULTIPLIER
	local entry: any = RelicData[RelicNames.Phoenix]
	local scale = entry and entry.data and entry.data.auraScale
	local relics = ReplicatedStorage:FindFirstChild("GameAssets")
	relics = relics and relics:FindFirstChild("Relics")
	local actives = relics and relics:FindFirstChild("Actives")
	local asset = actives and actives:FindFirstChild(AURA_ASSET)
	if type(scale) ~= "number" or not asset then
		return fallback
	end
	local widest = 0
	for _, descendant in asset:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			for _, keypoint in descendant.Size.Keypoints do
				widest = math.max(widest, keypoint.Value)
			end
		end
	end
	local radius = if widest > 0 then widest * scale / 2 else fallback
	auraRadius = radius
	return radius
end

local GhostDragon = {}
GhostDragon.__index = GhostDragon

type GhostDragonFields = {
	_player: Player,
	_ghostDragonCount: number,
	_relicService: any,
	_vfxService: any,
	_ignoreListService: any,
}

function GhostDragon.new(
	player: Player,
	ghostDragonCount: number,
	relicService: any,
	vfxService: any,
	ignoreListService: any
)
	local self = setmetatable({} :: GhostDragonFields, GhostDragon)

	self._player = player
	self._ghostDragonCount = ghostDragonCount
	self._relicService = relicService
	self._vfxService = vfxService
	self._ignoreListService = ignoreListService

	return self
end

-- Phoenix (Ghost Dragon until 2026-12-08): every second, deal (PHOENIX_DAMAGE_PER_LEVEL in
-- RelicData x PlayerLevel) damage to nearby enemies. RAW damage -- it
-- scales on level and NOTHING else (the bonus-max-health share came off in
-- the 2026-08 pass).
--
-- The raw-damage flag (5th arg) is what enforces that: it takes
-- TakeDamage's bypass branch, so no amplifier in the chain applies, there
-- is no crit roll and no +-10% variance, and the number the mob takes is
-- exactly level x rate. The final arg opts back INTO the normal hit
-- VFX -- the raw path suppresses them by default for multi-tick DoTs,
-- but this fires once per second and should read like any other hit.
--
-- Statuses still apply -- the applier hub is called separately below, so
-- it is unaffected by the damage bypass.
function GhostDragon.InvokeGhostDragon(self: GhostDragonFields)
	local character = self._player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not character or not humanoid then
		return
	end
	-- Skip the tick while the player is dead/spectating. LifeService keeps
	-- humanoid.Health clamped at 1 during death (so Humanoid.Died never
	-- fires across the project), which means the existing "is the player
	-- alive" check above passes even when the character is ragdolled. The
	-- Death attribute is the authoritative signal — gate on it so the
	-- relic stops dealing damage from the corpse.
	if character:GetAttribute(Attributes.Death) == true then
		return
	end

	-- Rate comes from the relic callback (GHOST_DRAGON_DAMAGE_PER_LEVEL in
	-- RelicData). The bonus-max-health amp came off in the 2026-08 pass:
	-- the card is a flat level scale now, matching every other per-level
	-- relic. Rounded because the raw-damage path applies this verbatim.
	local ratePerLevel = getRelicService():GetRelicEffect(self._player, RelicNames.Phoenix) or 3
	local baseDamage = math.round(ratePerLevel * getRelicLevel(self._player))
	local radius = getAuraRadius()

	self._vfxService:CreateHitbox(
		ArcaneNames["Ghost Dragon"],
		self._player,
		(character:FindFirstChild("HumanoidRootPart") :: BasePart).CFrame,
		TagList.Zombie,
		self._ignoreListService:GetWeaponIgnoreList(),
		function(model: Model)
			local mobHumanoid = model:FindFirstChild("Humanoid") :: Humanoid?
			if not mobHumanoid or mobHumanoid.Health <= 0 then
				return
			end

			-- UNTYPED relic lane: amplified by unqualified Damage bonuses
			-- (was the raw path with a arcane flag — neither was right).
			getDamageService():TakeDamage(self._player, mobHumanoid, baseDamage, false, false, false, true, true)

			-- Ghost Dragon damage IS relic arcane damage, so each aura tick
			-- rolls the arcane-hit applier hub per mob (the status Epics'
			-- "+10% on all damage" rows and the arcane-side Rares). Status
			-- DoT ticks never route through the hubs — only real damage
			-- events like this one.
			getStatusConditionService():ApplyArcaneOnHitStatuses(self._player, model)
			-- A Blaze relic since 2026-12-07: every tick Burns.
			getStatusConditionService():ApplyStatus(self._player, model, StatusConditions.Burn)
		end,
		radius
	)
end

return GhostDragon
