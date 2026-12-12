--!strict
--[[
	Eight Trigrams Rotation, server side (2026-11-29; this module was Sand
	Armor's until then).

	For `spinSeconds` the caster is invulnerable (InvulnerabilityService
	"Combat" window) inside a dome `hitboxSize.X` studs in radius. Each mob
	that touches the dome is hit ONCE per cast through VFXService's shared
	hitbox: the spell's `damage` through the spell-hit path (x Arcane Rank,
	crits and Arcane bonuses), its `knockbackStuds` push away from the
	caster, and a `stunSeconds` stun (MobSimService:Stun). A mob mid-attack
	cannot be stunned, so its stun is tried again on every later sweep of
	the cast. Minibosses and bosses take the damage only.

	The dome then RELEASES: one last sweep out to `releaseRadius` does the
	same to the mobs it had not touched yet, and the TRIGRAM MARK stays on
	the ground where the caster stood (2026-11-29; the caster alone was
	guarded for 4 s before): for `zoneSeconds` every living player within
	`zoneRadius` of it takes `damageReduction` less damage
	(DamageService:AddTimedReduction, re-armed every ZONE_TICK_SECONDS for
	ZONE_GRACE_SECONDS, so it ends a moment after a player steps out).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local isEncounterEnemy = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.isEncounterEnemy)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local IgnoreListService = require(ServerScriptService.Submodules.Core.Source.Services.IgnoreListService)

local SPELL = ArcaneNames["Eight Trigrams Rotation"]
-- After the pulse, a mob still owed its stun (it was mid-attack) is tried
-- again this often, for this long.
local SWEEP_SECONDS = 0.1
local STUN_RETRY_SECONDS = 0.6
-- The mark: how often the players standing in it are found, and how long
-- each finding protects them.
local ZONE_TICK_SECONDS = 0.2
local ZONE_GRACE_SECONDS = 0.45

return function(vfxService: any, player: Player, _cframe: CFrame)
	local data = ArcaneData[SPELL]
	local character = player.Character
	if not character then
		return
	end
	local spinSeconds = data.spinSeconds or 0
	local stunSeconds = data.stunSeconds or 1.5

	local invulnerability = Blitz.OptionalService("InvulnerabilityService")
	if invulnerability then
		-- For the spin and `invulnerableAfterSeconds` past it (2026-11-30):
		-- the caster is free to move again as the pulse lands, with the
		-- mobs it did not reach already swinging.
		invulnerability:ApplyTo(character, spinSeconds + (data.invulnerableAfterSeconds or 0), "Combat")
	end

	-- One hit per mob per cast: the registry is cleared here and never
	-- during the cast, so the shared hitbox skips a mob it already hit.
	local registry = vfxService._playerDetectedPartsRegistry[player.UserId]
	if registry then
		registry[SPELL] = nil
	end

	local mobSim = Blitz.OptionalService("MobSimService")
	-- Hit, and still owed a stun (it was mid-attack when the dome hit it).
	local owedStun: { [Model]: boolean } = {}

	local function sweep(radius: number, quiet: boolean)
		local root = if player.Character == character then getRoot(character) else nil
		if not root then
			return
		end
		local centre = CFrame.new(root.Position)
		vfxService:CreateHitbox(
			SPELL,
			player,
			centre,
			TagList.Zombie,
			IgnoreListService:GetWeaponIgnoreList(),
			function(model: Model)
				vfxService:_spellHit(model, centre, player, SPELL, data)
				if not isEncounterEnemy(model) then
					owedStun[model] = true
				end
			end,
			radius,
			quiet
		)
	end
	local function settleStuns()
		if not mobSim then
			return
		end
		for model in owedStun do
			if not model.Parent or mobSim:Stun(model, stunSeconds) then
				owedStun[model] = nil
			end
		end
	end

	-- ONE PULSE, ON THE CAST since 2026-12-07 (spinSeconds 0: no spin).
	-- AS THE SPIN ENDS (2026-11-30, the user's call; half-way
	-- through it for an hour): everything within the release radius is
	-- hit, pushed and stunned then, once. Before, the dome hit whatever
	-- touched it all through the spin and released at its end, so the push
	-- came at the cast's first moment and again at its last.
	if spinSeconds > 0 then
		GameClock.Wait(spinSeconds)
	end
	sweep(data.releaseRadius or data.hitboxSize.X, false)
	settleStuns()
	-- A mob that was mid-attack is stunned as soon as its attack is over
	-- (on its own thread: the mark below must not wait for it).
	task.spawn(function()
		local settleEnds = GameClock.Now() + STUN_RETRY_SECONDS
		while next(owedStun) ~= nil and GameClock.Now() < settleEnds do
			GameClock.Wait(SWEEP_SECONDS)
			settleStuns()
		end
	end)

	-- The mark: where the caster stood as the dome released.
	local damageService = Blitz.OptionalService("DamageService")
	local casterRoot = if player.Character == character then getRoot(character) else nil
	if not damageService or not casterRoot then
		return
	end
	local centre = casterRoot.Position
	local zoneRadius = data.zoneRadius or data.hitboxSize.X
	local fraction = data.damageReduction or 0.25
	local zoneEnds = GameClock.Now() + (data.zoneSeconds or 5)
	-- On its own thread: the cast itself is over.
	task.spawn(function()
		while GameClock.Now() < zoneEnds do
			for _, other in Players:GetPlayers() do
				local otherCharacter = other.Character
				local humanoid = otherCharacter and otherCharacter:FindFirstChildOfClass("Humanoid")
				local otherRoot = otherCharacter and getRoot(otherCharacter)
				if humanoid and humanoid.Health > 0 and otherRoot then
					local offset = otherRoot.Position - centre
					if Vector3.new(offset.X, 0, offset.Z).Magnitude <= zoneRadius then
						damageService:AddTimedReduction(other, SPELL, fraction, ZONE_GRACE_SECONDS)
					end
				end
			end
			GameClock.Wait(ZONE_TICK_SECONDS)
		end
	end)
end
