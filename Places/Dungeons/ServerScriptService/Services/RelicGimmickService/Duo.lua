--!strict
--[[
	Module: RelicGimmickService/Duo
	Description:
	The DUO relics (2026-10-30): Legendary, offered once the player can
	produce a tag from each of two elements (RelicData requiredTags).

	  HEX Spitter            (Blaze + Storm) while Enflamed AND Stormcharged,
	                         a Critical Hit bursts in a nova: the callback's
	                         share of the hit to every other enemy in
	                         `radius` (a relic burst), Burning and Shocking
	                         all of them.
	  (Blizzard Wand's hailstorm left 2026-12-25: the name is a quiet
	  Frost relic now, RelicGimmickService/Frost.)
	  Korblox Ice Claws      (Frost + Earth) the ice shell is drawn here (a
	                         keepalive while the owner holds a Barrier); its
	                         shatter is ShieldService._shatterIceShell.
	  Fire Breathing Friend  (Venom + Blaze) no gimmick here: Melted is
	                         StatusConditionService's attribute and
	                         DamageService's vulnerability step; the clients
	                         draw the green fire.
	  Medusa Head           (Earth + Venom) no gimmick here: the Petrified
	                         status (StatusConditionService applies it with
	                         the owner's Poison while Stonebound).
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local AuraNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.AuraNames)
local StatusConditions = require(ReplicatedStorage.Submodules.Core.Shared.Enums.StatusConditions)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local forEachEnemyInRadius = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.forEachEnemyInRadius)
local helpers = require(script.Parent.Lib.gimmickHelpers)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local PLASMA = RelicNames["HEX Spitter"]
local SHELL = RelicNames["Korblox Ice Claws"]

-- One nova per player per this window: an AoE crit is many crits.
local PLASMA_LATCH_SECONDS = 0.1
-- The shell's keepalive: the client keeps it this long past each
-- once-a-second re-send.
local SHELL_KEEPALIVE_SECONDS = 2

local Duo = {}

local lastNova: { [Player]: number } = {}

--[ HEX Spitter ]--

function Duo.onCrit(player: Player, model: Model, _isMelee: boolean, dealt: number, _isRanged: boolean)
	if dealt <= 0 or not helpers.owns(player, PLASMA) then
		return
	end
	local casterRoot = getRoot.fromPlayer(player)
	if
		not casterRoot
		or not casterRoot:FindFirstChild(AuraNames.Enflamed)
		or not casterRoot:FindFirstChild(AuraNames.Stormcharged)
	then
		return
	end
	local now = GameClock.Now()
	if now - (lastNova[player] or -math.huge) < PLASMA_LATCH_SECONDS then
		return
	end
	lastNova[player] = now
	local root = getRoot(model)
	if not root then
		return
	end
	local radius = helpers.data(PLASMA, "radius", 8)
	local share = helpers.relicService():GetRelicEffect(player, PLASMA) or 0.6
	local damage = math.round(dealt * share)
	helpers.fx("PlasmaNova", root.Position, nil, radius)
	helpers.hitBreakables(player, root.Position, radius)
	local statusService = helpers.statusService()
	forEachEnemyInRadius(root.Position, radius, function(other: Model, humanoid: Humanoid)
		if other ~= model and damage > 0 then
			helpers.takeDamage(player, humanoid, damage, false, false, nil, true)
		end
		statusService:ApplyStatus(player, other, StatusConditions.Burn)
		statusService:ApplyStatus(player, other, StatusConditions.Shock)
	end)
end

--[ Korblox Ice Claws ]--

-- Once a second: the shell is up while its owner holds any Barrier.
function Duo.onTick(player: Player)
	if not helpers.owns(player, SHELL) then
		return
	end
	local character = player.Character
	local root = getRoot(character)
	if character and root and ((character:GetAttribute("ShieldValue") or 0) :: number) > 0 then
		helpers.fx("IceShell", root.Position, nil, nil, SHELL_KEEPALIVE_SECONDS, player)
	end
end

function Duo.onPlayerRemoved(player: Player)
	lastNova[player] = nil
end

return Duo
