--!strict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Lighting = game:GetService("Lighting")

local Arcane = require(ReplicatedStorage.Submodules.Core.Source.Network.Arcane)

local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local restoreWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.restoreWalkSpeed)
local claimWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.claimWalkSpeed)
local groundFracture = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.groundFracture)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local vfxBudget = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.vfxBudget)
local loadOneShotAnimation = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.loadOneShotAnimation)

local CASTING_HUMANOID_WALK_SPEED = 2

-- The Roblox type definitions no longer allow indexing the root part off
-- the character; the cast keeps a missing one erroring where the old index did.
local function getRootPart(character: Model): BasePart
	return character:FindFirstChild("HumanoidRootPart") :: BasePart
end

return function(player: Player, preload: boolean, cframe: CFrame)
	local character = player.Character :: Model

	-- Claimed, so only THIS cast's restore below can undo it (see claimWalkSpeed).
	local walkSpeedClaim = claimWalkSpeed(character, CASTING_HUMANOID_WALK_SPEED)

	local fireBlastAnimation = loadOneShotAnimation(
		character:WaitForChild("Humanoid"):FindFirstChildOfClass("Animator") :: Animator,
		ReplicatedStorage.GameAssets.Animations:FindFirstChild("HollowPurpleAnimation")
	)

	fireBlastAnimation:Play(0.25)

	local castFX = ReplicatedStorage.GameAssets.VFX[ArcaneNames["Hollow Purple"]].CastFX.Model:Clone()
	castFX:PivotTo(cframe + Vector3.new(0, 4, 0))
	castFX.Parent = workspace.IgnoreInstances.ArcaneSpells

	GameClock.Tween(
		castFX.Blue,
		TweenInfo.new(0.25, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{ CFrame = castFX.Merged.CFrame }
	):Play()

	GameClock.Tween(
		castFX.Red,
		TweenInfo.new(0.25, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{ CFrame = castFX.Merged.CFrame }
	):Play()

	GameClock.Delay(0.25, function()
		for _, v in pairs(castFX:GetDescendants()) do
			if v:IsA("ParticleEmitter") or v:IsA("Trail") then
				v.Enabled = false
			end
		end

		-- Silent on the preload pass: the sound sits on the HRP, so it is
		-- heard no matter where the off-screen preload cast is placed.
		if not preload then
			local hollowPurpleMergeSound = ReplicatedStorage.GameAssets.Sounds.HollowPurpleMerge:Clone()
			hollowPurpleMergeSound.Parent = getRootPart(character)
			hollowPurpleMergeSound.TimePosition = 0.1
			hollowPurpleMergeSound:Play()
			GameClock.Debris(hollowPurpleMergeSound, 5)
		end

		for _, v in pairs(castFX.Merged:GetDescendants()) do
			if v:IsA("ParticleEmitter") then
				vfxBudget.emit(v, 20)
			end
		end

		GameClock.Delay(0.5, function()
			local chargedFX = ReplicatedStorage.GameAssets.VFX[ArcaneNames["Hollow Purple"]].ChargeFX.Attachment:Clone()
			chargedFX.Parent = character:FindFirstChild("Right Arm")

			GameClock.Delay(0.5, function()
				for _, v in pairs(chargedFX:GetDescendants()) do
					if v:IsA("ParticleEmitter") then
						v.Enabled = false
					end
				end

				GameClock.Debris(chargedFX, 1)
			end)
		end)

		GameClock.Debris(castFX, 1)
	end)

	local animationConnection

	animationConnection = fireBlastAnimation:GetMarkerReachedSignal("MagicRelease"):Connect(function()
		animationConnection:Disconnect()

		local projectile = ReplicatedStorage.GameAssets.VFX[ArcaneNames["Hollow Purple"]].Projectile.Part:Clone()
		projectile.CFrame = cframe + Vector3.new(0, 1, 0)
		projectile.Parent = workspace.IgnoreInstances.ArcaneSpells

		local origin = cframe
		local direction = origin.LookVector

		local STEP_LENGTH = ArcaneData[ArcaneNames["Hollow Purple"]].stepDistance
		local TRAVEL_DISTANCE = ArcaneData[ArcaneNames["Hollow Purple"]].travelDistance

		-- SERVER HIT VALIDATION
		if player == Players.LocalPlayer and not preload then
			Arcane.SweepHitboxRequested.Fire({ ArcaneName = ArcaneNames["Hollow Purple"], CFrame = origin })
		end

		GameClock.Delay(0.1, function()
			-- The combat pack's burst, 2 studs ahead of the caster and facing
			-- the shot, on the same beat as the white flash. Every viewer runs
			-- this module, so it needs no replication of its own.
			-- Yawed a quarter turn: the pack part is authored with its burst
			-- along its side axis, so placed on the cast CFrame as-is it stood
			-- perpendicular to the caster.
			emitVFXPart("HollowPurpleBurst", (cframe + cframe.LookVector * 2) * CFrame.Angles(0, math.rad(90), 0))

			local colorCorrection = Instance.new("ColorCorrectionEffect")
			colorCorrection.Parent = Lighting
			colorCorrection.TintColor = Color3.fromRGB(255, 255, 255)
			colorCorrection.Brightness = 0.5
			GameClock.Tween(
				colorCorrection,
				TweenInfo.new(0.5, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
				{ Brightness = 0 }
			)
				:Play()

			GameClock.Debris(colorCorrection, 0.5)

			-- Silent on the preload pass, same reason as the merge sound above.
			if not preload then
				local hollowPurpleBlast1Sound = ReplicatedStorage.GameAssets.Sounds.HollowPurpleBlast1:Clone()
				hollowPurpleBlast1Sound.Parent = getRootPart(character)
				hollowPurpleBlast1Sound:Play()
				GameClock.Debris(hollowPurpleBlast1Sound, 5)

				local hollowPurpleBlast2Sound = ReplicatedStorage.GameAssets.Sounds.HollowPurpleBlast2:Clone()
				hollowPurpleBlast2Sound.Parent = getRootPart(character)
				hollowPurpleBlast2Sound:Play()
				GameClock.Debris(hollowPurpleBlast2Sound, 5)
			end

			-- The orb's particles run for its WHOLE flight (2026-11-30; they
			-- stopped at a flat 1 s, about 60 of its 100 studs, while the
			-- damage went on to the end).
			local flightSeconds = TRAVEL_DISTANCE / (STEP_LENGTH * 60)
			GameClock.Delay(flightSeconds, function()
				for _, particleEmitter in projectile:GetDescendants() do
					if particleEmitter:IsA("ParticleEmitter") then
						particleEmitter.Enabled = false
					end
				end

				GameClock.Debris(projectile, 1)
			end)

			-- BY THE CLOCK (2026-11-30): the orb is STEP_LENGTH * 60 studs a
			-- second of game time down the line, whatever the frame rate, and
			-- the server's damage front runs on the same clock (VFXService
			-- _onSweepHitboxRequested). It took a whole number of steps per
			-- frame before, which came to 45 to 90 studs/s by frame rate, so
			-- the damage ran well ahead of or behind the orb.
			-- A fracture every FRACTURE_EVERY_STEPS steps.
			local FRACTURE_EVERY_STEPS = 3
			local flightStarted = GameClock.Now()
			local distance = 0
			local nextFracture = 0
			while distance < TRAVEL_DISTANCE do
				GameClock.Wait(0.01)
				distance = math.min((GameClock.Now() - flightStarted) * STEP_LENGTH * 60, TRAVEL_DISTANCE)

				local position = origin.Position + direction * distance

				local hitboxCFrame = CFrame.lookAt(position, position + direction)

				projectile.CFrame = hitboxCFrame

				if distance >= nextFracture then
					nextFracture += STEP_LENGTH * FRACTURE_EVERY_STEPS
					groundFracture:Spawn(
						projectile.Position,
						direction,
						ArcaneData[ArcaneNames["Hollow Purple"]].hitboxSize.Z
					)
				end
			end
		end)
	end)

	GameClock.Delay(1.5, function()
		-- Only if this cast still OWNS the slow: weaving a swing (or
		-- another spell) in takes the slow over, and that owner restores
		-- it on its own timer. See Shared/Functions/Movement/
		-- restoreWalkSpeed.
		restoreWalkSpeed(character, CASTING_HUMANOID_WALK_SPEED, walkSpeedClaim)
	end)
end
