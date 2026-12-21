--[[
	Module: Miniboss.lua
	Description: Miniboss mob — MobBase with two behavioral changes, nothing
	more. Everything else (target selection, pathfinding, the whole attack
	pipeline) is inherited.

	  1. Aggressive cadence. After an attack it re-enters Chase (after a
	     short breather) instead of MobBase's 2-4s Roaming cooldown, so it
	     keeps pressuring the player rather than wandering off. Implemented
	     by overriding the _afterAttack seam.

	  2. No-ragdoll death. Minibosses don't collapse on death — they stay
	     upright, play their death animation (MobData deathAnimation, when
	     they have one), and the existing _scheduleDespawn fade removes the body on
	     the spot. The death knockback + killer-directed impulse are
	     suppressed so the upright body doesn't slide.

	Per-attack behavior still lives entirely in MobData[name].genericAttacks
	/ uniqueAttacks — this class only changes lifecycle cadence + death style.

	Bosses extend THIS class (see Boss.lua) and add HP-threshold phase changes.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local MobBase = require(script.Parent.MobBase)
local MobService = require(ServerScriptService.Services.MobService)
local CombatNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Combat)
local MobFadeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobFadeData)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local Miniboss = setmetatable({}, MobBase)
Miniboss.__index = Miniboss

-- Breather between attacks (seconds) before re-entering Chase. Replaces
-- MobBase's 2-4s Roaming cooldown so the miniboss attacks more often. The
-- per-attack recoveryDuration in MobData still runs BEFORE this.
local ATTACK_COOLDOWN = 0.75

function Miniboss.new(model: Model)
	local self = MobBase.new(model)
	setmetatable(self, Miniboss)
	return self
end

-- Aggressive post-attack behavior: short breather, then straight back to
-- Chase (re-pick an attack + pursue) instead of MobBase's Roaming wander.
function Miniboss:_afterAttack()
	GameClock.Wait(ATTACK_COOLDOWN)
	-- Don't resume pursuit if we died, or a boss phase cutscene froze us
	-- (Boss sets self._phasing), during the breather.
	if self._humanoid.Health <= 0 or self._phasing then
		return
	end
	self:_enterChase()
end

--[ No-ragdoll death ]--

function Miniboss:_ragdollOnDeath(): boolean
	return false
end

function Miniboss:_onDeathAnimation()
	-- MobData `deathAnimation` (2026-12-16, the bosses' own): played where
	-- he falls and held on its last frame until the fade takes him.
	local death = (self._data :: any).deathAnimation
	if death then
		local track = MobService:PlayMobMove(self._model, { animation = death })
		if track then
			local seconds = if track.Length > 0 then track.Length else 3
			GameClock.Delay(math.max(seconds - 0.05, 0), function()
				if track.IsPlaying then
					track:AdjustSpeed(0)
				end
			end)
		end
	end
	GameClock.Wait(7)

	self._model.PrimaryPart.Anchored = true

	for _, descendant in self._model:GetDescendants() do
		if descendant:IsA("ParticleEmitter") or descendant:IsA("Beam") then
			descendant.Enabled = false
		end
	end

	-- The dissolve runs on every client off one cue (Combat.MobFade ->
	-- MobController) rather than a server tween per part; the server
	-- only waits it out, then destroys the body.
	CombatNetwork.MobFade.FireAll({
		Mob = self._model,
		Phase = "Out",
		Duration = MobFadeData.EncounterDespawnFadeSeconds,
	})

	GameClock.Wait(5)

	if self._model then
		self._model:Destroy()
	end
end

-- Suppress death knockback + killer impulse so the upright (non-ragdolled)
-- body stays in place instead of sliding.
function Miniboss:_applyForwardKnockback() end
function Miniboss:_applyDeathImpulse(_killer: Player) end

return Miniboss
