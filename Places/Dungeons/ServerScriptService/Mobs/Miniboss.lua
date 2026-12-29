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
local CombatNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Combat)
local MobFadeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.MobFadeData)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)

local Miniboss = setmetatable({}, MobBase)
Miniboss.__index = Miniboss

-- Breather between attacks (seconds) before re-entering Chase. Replaces
-- MobBase's 2-4s Roaming cooldown so the miniboss attacks more often. The
-- per-attack recoveryDuration in MobData still runs BEFORE this.
local ATTACK_COOLDOWN = 0.75
-- A mob's own breather (MobData `attackBreather`, 2026-12-25: the Runic
-- Executioner's, the user's call: he stood idle too long after every move)
-- is used in its place.
-- His body dissolves this long after he dies (2026-12-22, the user's call:
-- 7 s, then a 2 s dissolve, kept him long after other mobs had gone). His
-- death animation is 4.3 s; this is it and a beat held on its last frame,
-- inside the outro's hold on him. 4.4 since 2026-12-23 (the user's call:
-- he lingered; 5 before), just past the clip's end. 3.7 since 2026-12-25
-- (the user's call: every boss fades a little earlier), as the clip's
-- last half second settles.
local DEATH_DISSOLVE_DELAY = 3.7
-- HE FADES AFTER THE CUTSCENE ENDS (2026-12-24, the user's call): past
-- that delay his body stays, held on its last frame, for as long as the
-- encounter's cutscene is still playing (never longer than
-- DEATH_CUTSCENE_WAIT_MAX), then DEATH_AFTER_CUTSCENE_SECONDS more, and
-- only then dissolves (MobFadeData.EncounterDespawnFadeSeconds).
local DEATH_CUTSCENE_WAIT_MAX = 20
local DEATH_CUTSCENE_POLL_SECONDS = 0.1
-- 0.15 s after its camera leaves him, so during the 2 s pan back
-- (2026-12-25). For a few hours on 2026-12-27 he stayed the whole
-- cutscene and 1 s more: put back the same day (the user's call: held
-- that long, his last frame's bent sword wrist showed).
local DEATH_AFTER_CUTSCENE_SECONDS = 0.15
-- When he died (game time): every client plays his death off it
-- (MobController).
local DEATH_POSE_ATTRIBUTE = "DeathPoseStart"

function Miniboss.new(model: Model)
	local self = MobBase.new(model)
	setmetatable(self, Miniboss)
	return self
end

-- Aggressive post-attack behavior: short breather, then straight back to
-- Chase (re-pick an attack + pursue) instead of MobBase's Roaming wander.
function Miniboss:_afterAttack()
	GameClock.Wait((self._data :: any).attackBreather or ATTACK_COOLDOWN)
	-- Don't resume pursuit if we died, or a boss phase cutscene froze us
	-- (Boss sets self._phasing), during the breather.
	if self._humanoid.Health <= 0 or self._phasing then
		return
	end
	-- The chase roll (2026-12-25, the user's report: the Executioner only
	-- threw dragons at a player who kept away). This override never made
	-- MobBase's roll, so a miniboss's or a boss's chaseChance did nothing:
	-- after a move he now sometimes holds his ranged moves and runs his
	-- target down.
	self:_rollChase()
	self:_enterChase()
end

--[ No-ragdoll death ]--

function Miniboss:_ragdollOnDeath(): boolean
	return false
end

function Miniboss:_onDeathAnimation()
	-- MobData `deathAnimation` (2026-12-16, the bosses' own): played where
	-- he falls and held on its last frame until the fade takes him.
	-- PINNED WHERE HE FALLS at once (2026-12-22): a dead Humanoid no longer
	-- holds his hips up, and he sank into the floor until this ran 7 s in.
	local root = self._model.PrimaryPart
	if root then
		root.AssemblyLinearVelocity = Vector3.zero
		root.Anchored = true
	end
	-- HIS DEATH IS PLAYED BY EVERY CLIENT (2026-12-22, the user's call): the
	-- server played and froze it, and the death's slow motion put each
	-- client a second behind, so the freeze landed mid-clip and he snapped.
	-- MobController plays MobData `deathAnimation` off this stamp (game
	-- time) and holds its last frame.
	if (self._data :: any).deathAnimation then
		self._model:SetAttribute(DEATH_POSE_ATTRIBUTE, GameClock.Now())
	end
	GameClock.Wait(DEATH_DISSOLVE_DELAY)
	local encounters = Blitz.OptionalService("EncounterService")
	local waited = 0
	local held = false
	-- ...while its camera is ON him (IsCutsceneOnBoss), not through the
	-- pan back to the player.
	while
		encounters
		and encounters.IsCutsceneOnBoss
		and encounters:IsCutsceneOnBoss()
		and waited < DEATH_CUTSCENE_WAIT_MAX
	do
		held = true
		waited += task.wait(DEATH_CUTSCENE_POLL_SECONDS)
	end
	if held then
		GameClock.Wait(DEATH_AFTER_CUTSCENE_SECONDS)
	end
	if not self._model or not self._model.Parent then
		return
	end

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

	GameClock.Wait(MobFadeData.EncounterDespawnFadeSeconds)

	if self._model then
		self._model:Destroy()
	end
end

-- Suppress death knockback + killer impulse so the upright (non-ragdolled)
-- body stays in place instead of sliding.
function Miniboss:_applyForwardKnockback() end
function Miniboss:_applyDeathImpulse(_killer: Player) end

return Miniboss
