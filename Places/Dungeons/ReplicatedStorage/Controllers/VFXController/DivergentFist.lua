--!strict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local DodgeController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.DodgeController)
local Arcane = require(ReplicatedStorage.Submodules.Core.Source.Network.Arcane)

local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local restoreWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.restoreWalkSpeed)
local claimWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.claimWalkSpeed)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local emitAttributeVFX = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitAttributeVFX)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local vfxBudget = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.vfxBudget)
local loadOneShotAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.loadOneShotAnimation)

local CASTING_HUMANOID_WALK_SPEED = 2

-- The Roblox type definitions no longer allow indexing the root part off
-- the character; the cast keeps a missing one erroring where the old index did.
local function getRootPart(character: Model): BasePart
	return character:FindFirstChild("HumanoidRootPart") :: BasePart
end

return function(player: Player, preload: boolean, _: CFrame)
	local character = player.Character :: Model

	-- Claimed, so only THIS cast's restore below can undo it (see claimWalkSpeed).
	local walkSpeedClaim = claimWalkSpeed(character, CASTING_HUMANOID_WALK_SPEED)

	local divergentFistAnimation = loadOneShotAnimation(
		character:WaitForChild("Humanoid"):FindFirstChildOfClass("Animator") :: Animator,
		ReplicatedStorage.GameAssets.Animations:FindFirstChild("DivergentFistAnimation")
	)

	local animationConnection

	divergentFistAnimation:Play(0.25)
	GameClock.SetAnimationSpeed(divergentFistAnimation, 1.35)

	if not preload and character then
		animationConnection = divergentFistAnimation:GetMarkerReachedSignal("MagicRelease"):Connect(function()
			animationConnection:Disconnect()

			if player == Players.LocalPlayer then
				DodgeController:SetDodgeCFrame(17, 0.4, true)
			end
		end)
	end

	local divergentFistRight = ReplicatedStorage.GameAssets.VFX[ArcaneNames["Divergent Fist"]].Fists:Clone()
	divergentFistRight.Parent = character:FindFirstChild("Right Arm")

	local divergentFistLeft = ReplicatedStorage.GameAssets.VFX[ArcaneNames["Divergent Fist"]].Fists:Clone()
	divergentFistLeft.Parent = character:FindFirstChild("Left Arm")

	if not preload then
		local divergentFistSound = ReplicatedStorage.GameAssets.Sounds.DivergentFistCast:Clone()
		divergentFistSound.Parent = getRootPart(character)
		divergentFistSound:Play()
		GameClock.Debris(divergentFistSound, 5)
	end

	-- Where the punch LANDS: the hitbox CFrame, taken on every viewer at the
	-- request beat (the caster's client sends it; the others compute the
	-- same point from the replicated root) so the ground dust below falls
	-- where the damage did, not where the explosion mesh is drawn.
	local impactCFrame: CFrame? = nil

	GameClock.Delay(0.9, function()
		local hitboxCFrame = getRootPart(character).CFrame
			+ getRootPart(character).CFrame.LookVector * ArcaneData[ArcaneNames["Divergent Fist"]].range
		impactCFrame = hitboxCFrame
		if player == Players.LocalPlayer and not preload then
			Arcane.HitboxRequested.Fire({ ArcaneName = ArcaneNames["Divergent Fist"], CFrame = hitboxCFrame })
		end
	end)

	GameClock.Delay(1, function()
		local divergentFistExplosion =
			ReplicatedStorage.GameAssets.VFX[ArcaneNames["Divergent Fist"]].ExplosionFX:Clone()
		divergentFistExplosion.Parent = workspace.IgnoreInstances.ArcaneSpells
		-- ON the hitbox (2026-11-30). It re-read the root here, 0.1 s after
		-- the hit and a stud further out: 1 to 5 studs off the damage.
		divergentFistExplosion:PivotTo(
			impactCFrame or (getRootPart(character).CFrame + getRootPart(character).CFrame.LookVector * 5)
		)

		if not preload then
			divergentFistExplosion.PrimaryPart.Explosion:Play()
		end

		GameClock.Delay(0.05, function()
			-- Attachment2's emitters are ATTRIBUTE-driven (EmitCount / EmitDelay
			-- authored on each in Studio) and play on this same beat; the rest of
			-- the explosion keeps its hand-tuned burst, so those are skipped in
			-- the fixed loop below.
			local attributeAttachment = divergentFistExplosion:FindFirstChild("Attachment2", true)

			for _, particle in pairs(divergentFistExplosion:GetDescendants()) do
				if
					particle:IsA("ParticleEmitter")
					and not (attributeAttachment and particle:IsDescendantOf(attributeAttachment))
				then
					vfxBudget.emit(particle, 15)
				end
			end

			if attributeAttachment then
				emitAttributeVFX(attributeAttachment)
			end
		end)

		GameClock.Debris(divergentFistExplosion, 5)

		-- The combat pack's dust at the landing point, on the explosion beat.
		emitVFXPart(
			"GroundDust",
			impactCFrame or divergentFistExplosion:GetPivot(),
			nil,
			{ GroundSnapDistance = 10, GroundLift = 5 }
		)

		for _, particle in pairs(divergentFistRight:GetDescendants()) do
			if particle:IsA("ParticleEmitter") then
				particle.Enabled = false
			end
		end

		for _, particle in pairs(divergentFistLeft:GetDescendants()) do
			if particle:IsA("ParticleEmitter") then
				particle.Enabled = false
			end
		end

		GameClock.Debris(divergentFistRight, 1)

		for _, particle in pairs(divergentFistLeft:GetDescendants()) do
			if particle:IsA("ParticleEmitter") then
				particle.Enabled = false
			end
		end

		GameClock.Debris(divergentFistLeft, 1)

		GameClock.Wait(0.2)

		-- Only if this cast still OWNS the slow: weaving a swing (or
		-- another spell) in takes the slow over, and that owner restores
		-- it on its own timer. See Shared/Functions/Movement/
		-- restoreWalkSpeed.
		restoreWalkSpeed(character, CASTING_HUMANOID_WALK_SPEED, walkSpeedClaim)
	end)
end
