--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local HumanoidProperties = require(ReplicatedStorage.Submodules.Core.Shared.Data.HumanoidProperties)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local RelicService = require(ServerScriptService.Services.RelicService)
local WeldConstraintService = require(ServerScriptService.Submodules.Core.Source.Services.WeldConstraintService)
local TextIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.TextIndicatorService)
local InvulnerabilityService = require(ServerScriptService.Services.InvulnerabilityService)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local Jetpack = {}
Jetpack.__index = Jetpack

type Fields = { _player: Player }
export type Jetpack = typeof(setmetatable({} :: Fields, Jetpack))

function Jetpack.new(player: Player): Jetpack
	local self = setmetatable({} :: Fields, Jetpack)
	self._player = player

	return self
end

local FADING_NAME = "ExperimentalJetpackFading"

function Jetpack.Invoke(self: Jetpack)
	local character = self._player.Character

	if not character or character:FindFirstChild(RelicNames["Experimental Jetpack"]) then
		return
	end

	local humanoid = character:FindFirstChildOfClass("Humanoid")

	if not humanoid or humanoid.Health <= 0 then
		return
	end

	local relicCount = RelicService:GetSpecificRelicRegistry(self._player, RelicNames["Experimental Jetpack"])

	if relicCount == 0 then
		return
	end

	character:SetAttribute(Attributes.JetpackOnCooldown, true)

	local dodgeIndicator = character:FindFirstChild("DodgeIndicator")
	if dodgeIndicator then
		dodgeIndicator:Destroy()
	end

	-- Invulnerability + highlight lifecycle is owned by InvulnerabilityService
	-- (moved out of here in Chunk C so LifeService's death-state i-frames
	-- can reuse the same pattern). Duration matches the jetpack flight
	-- length so the i-frames lift exactly when the jetpack does. "Jetpack":
	-- the white highlight shows for the flight, at once, through any
	-- cutscene and over the dodge flash (CharacterHighlightController).
	InvulnerabilityService:ApplyTo(
		character,
		RelicService:GetRelicEffect(self._player, RelicNames["Experimental Jetpack"]) :: number,
		"Jetpack"
	)

	local jetpackClone = ReplicatedStorage.GameAssets.Relics.Actives[RelicNames["Experimental Jetpack"]]:Clone()

	jetpackClone.Handle.ThrusterAttachment1.Fire.Enabled = true
	jetpackClone.Handle.ThrusterAttachment1.Smoke.Enabled = true
	jetpackClone.Handle.ThrusterAttachment2.Fire.Enabled = true
	jetpackClone.Handle.ThrusterAttachment2.Smoke.Enabled = true

	jetpackClone.Handle.InitialThrust.TimePosition = 0.05
	jetpackClone.Handle.InitialThrust:Play()
	jetpackClone.Handle.Thrusting:Play()

	GameClock.Tween(jetpackClone.Handle.Thrusting, TweenInfo.new(0.5), { Volume = 0.1 }):Play()

	jetpackClone.Handle.Transparency = 1
	-- AvatarAccessoryService strips every accessory put on a character
	-- that is not hair, a face piece or the game's own: this marks it ours.
	jetpackClone:AddTag("GameAccessory")
	jetpackClone.Parent = character

	GameClock.Delay(0.1, function()
		-- The pack can be gone already (2026-12-03: the same "Handle is not a
		-- valid member" as at the end of the flight, thrown here when the
		-- character was removed within a tenth of a second of the jetpack
		-- starting). Nothing left to burst from.
		local burstHandle = jetpackClone:FindFirstChild("Handle")
		local burstFrom = burstHandle and burstHandle:FindFirstChild("ActiveAttachment")
		if not burstFrom then
			return
		end
		for _, p in pairs(burstFrom:GetChildren()) do
			if p:IsA("ParticleEmitter") then
				p.Enabled = false
				p:Emit(10)
			end
		end
	end)

	GameClock.Tween(jetpackClone.Handle, TweenInfo.new(1), { Transparency = 0 }):Play()

	WeldConstraintService:CreateWeldConstraint(jetpackClone.Handle, character:FindFirstChild("Torso") :: BasePart)

	-- Effective base comes from RelicService's server-side helper
	-- (baseline + Speed Coil/Astral Cloak callbacks + the WalkSpeedBonus
	-- stat attribute — Gravity Coil, Speedy Shoes, Jetpack's own +3 passive,
	-- Slateskin's gated −3 — × Adrenaline's 1.25 if active), then the
	-- jetpack multiplier scales it. Worked example, no other relics:
	--   (18 + 3 passive) × 1.5 = 31.5
	humanoid.WalkSpeed = RelicService:GetEffectiveBaseWalkSpeed(self._player)
		* HumanoidProperties.JetpackWalkSpeedMultiplier

	character:SetAttribute(Attributes.OnJetpack, true)

	TextIndicatorService:ShowIndicator(
		self._player,
		character:FindFirstChild("Head") :: BasePart,
		"Experimental Jetpack!"
	)

	GameClock.Delay(RelicService:GetRelicEffect(self._player, RelicNames["Experimental Jetpack"]) :: number, function()
		character:SetAttribute(Attributes.JetpackOnCooldown, false)

		-- Restore to effective base (NOT raw WalkSpeed) — base-walkspeed
		-- relic bonuses stay on after the jetpack ends. Drops the ×1.5
		-- multiplier but keeps the relic bonuses (and Adrenaline's
		-- ×1.25 if that buff is still running). Re-read at end-time
		-- (not captured from the start branch) so a movement-speed
		-- relic picked up MID-flight is reflected on landing.
		humanoid.WalkSpeed = RelicService:GetEffectiveBaseWalkSpeed(self._player)

		character:SetAttribute(Attributes.OnJetpack, false)
		-- Note: Attributes.Invulnerable + highlight are now cleared
		-- automatically by InvulnerabilityService's expiry timer (matched
		-- duration above) — don't double-clear here.

		-- The pack is gone with the character when the player died or
		-- respawned mid-flight (2026-11-19: indexing its Handle threw
		-- "Handle is not a valid member" here). Nothing left to fade.
		local handle = jetpackClone:FindFirstChild("Handle")
		if not handle then
			return
		end

		GameClock.Tween(handle.Thrusting, TweenInfo.new(0.5), { Volume = 0 }):Play()

		handle.ThrusterAttachment1.Fire.Enabled = false
		handle.ThrusterAttachment2.Fire.Enabled = false

		GameClock.Tween(handle, TweenInfo.new(1), { Transparency = 1 }):Play()

		-- Renamed while it fades (audit 2026-11-28): Invoke refuses while a
		-- child of the relic's name is on the character, so a Perfect Dodge
		-- during these 2 s gave no Jetpack.
		jetpackClone.Name = FADING_NAME
		GameClock.Debris(jetpackClone, 2)
	end)
end

return Jetpack
