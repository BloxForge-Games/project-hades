--[[
	Module: Client/Controllers/RelicController/LightningStrike.lua
	Description:
	Throwing Bolts (Epic) — the Lightning Strike that lands when a Critical
	Hit connects with a Shocked enemy.

	The VFX is a duplicate of the "Lighting Shatter" arcane spell's model
	(GroundImpact / Impact / Lightning / Starter, same child names), scaled
	down and recoloured purple, so this plays it with the SAME emit cadence,
	sounds and cleanup as Client/Controllers/VFXController/LightingShatter —
	keep the two in step if that spell's timing is ever retuned.

	One deliberate difference: no radialGroundFracture call. The spell
	cracks the floor beneath it; the relic's strike is much smaller and the
	debris read as noise at this scale.

	Server fires RelicNetwork.LightningStrikeEffect.FireAll, so
	every client renders the strike — including dead players spectating.

	Grander since 2026-11-28: the bolt is drawn STRIKE_SCALE of its authored
	size, and as it lands (SHAKE_DELAY) the floor under it kicks up
	GameAssets.VFX.GroundDust and the camera of anyone within
	SHAKE_RANGE_STUDS takes a small shake. (A pale wind shockwave rolled
	out with it for a few hours that day; it read as a white circle that
	never finished and was removed.)
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local relicProcColors = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.relicProcColors)
local recolorSaturated = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.recolorSaturated)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local CameraShakePresets = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CameraShakePresets)

local LightningStrike = {}
LightningStrike.__index = LightningStrike

-- Matches LightingShatter's cadence exactly.
local STARTER_EMIT = 15
local BODY_EMIT = 15
local IMPACT_EMIT = 10
local BODY_EMIT_DELAY = 0.1
local CLEANUP_SECONDS = 5
-- The bolt, of the size authored on the asset.
-- 1.35 since 2026-12-25 (1.15 before; the user's call: a bit larger, in
-- step with the hit's radius, DamageService LIGHTNING_STRIKE_RADIUS).
local STRIKE_SCALE = 1.35
-- The small camera shake as the bolt lands, for a local player this
-- close to the strike.
local SHAKE_DELAY = 0.25
local SHAKE_RANGE_STUDS = 45
-- The dust the bolt kicks up, on the floor under the strike.
local DUST_VFX = "GroundDust"
local DUST_GROUND_SNAP_STUDS = 12
-- Of its authored size (2026-11-28: at 1 it read too big under the bolt).
local DUST_SCALE = 0.75
-- The strike's sound (2026-11-28, in place of the two explosions authored
-- on the asset). Quiet on purpose: the Horn's trail lands three strikes
-- 0.12 s apart and they overlap.
local STRIKE_SOUND_ID = "rbxassetid://127532852787880"
-- (0.3 for an hour: still too loud three at a time.)
local STRIKE_SOUND_VOLUME = 0.15

-- `caster`: whose strike (a Deluxe Coil Gun owner's is yellow).
function LightningStrike.new(position: Vector3, caster: Player?)
	local self = setmetatable({}, LightningStrike)
	self.position = position
	self.caster = caster
	return self
end

function LightningStrike:PlayEffect()
	local template = ReplicatedStorage.GameAssets.VFX:FindFirstChild("LightingStrike")
	if not template then
		warn("[LightningStrike] Missing GameAssets.VFX.LightingStrike")
		return
	end

	local strike = template:Clone()
	-- Scale is baked into the asset (0.451); STRIKE_SCALE multiplies it, so
	-- tuning the model in Studio still takes effect.
	strike:ScaleTo(strike:GetScale() * STRIKE_SCALE)
	strike:PivotTo(CFrame.new(self.position))
	-- The asset is Shock's purple; a Coil Shocked caster's goes yellow
	-- (relicProcColors, 2026-11-05).
	local relicController = Blitz.OptionalController("RelicController")
	local relics = self.caster and relicController and relicController:GetRelicsFromUserId(self.caster.UserId)
	if relicProcColors.hasCoilShocked(relics) then
		recolorSaturated(strike, relicProcColors.COIL_SHOCKED)
	end
	strike.Parent = workspace.IgnoreInstances.ArcaneSpells

	-- Starter first, then everything else a beat later — the two-stage burst
	-- is what makes the bolt read as descending rather than popping at once.
	for _, particle in strike.Starter:GetDescendants() do
		if particle:IsA("ParticleEmitter") then
			particle:Emit(STARTER_EMIT)
		end
	end

	GameClock.Delay(BODY_EMIT_DELAY, function()
		if not strike.Parent then
			return
		end
		for _, particle in strike:GetDescendants() do
			if particle:IsA("ParticleEmitter") and particle.Parent.Name ~= "StarterAttachment" then
				particle:Emit(if particle.Parent.Name ~= "ImpactAttachment" then BODY_EMIT else IMPACT_EMIT)
			end
		end
	end)

	local soundPart = strike:FindFirstChild("GroundImpact") or strike.PrimaryPart
	if soundPart then
		local sound = Instance.new("Sound")
		sound.SoundId = STRIKE_SOUND_ID
		sound.Volume = STRIKE_SOUND_VOLUME
		sound.RollOffMode = Enum.RollOffMode.Linear
		sound.RollOffMinDistance = 20
		sound.RollOffMaxDistance = 140
		sound.Parent = soundPart
		sound:Play()
	end

	local position = self.position
	GameClock.Delay(SHAKE_DELAY, function()
		emitVFXPart(DUST_VFX, CFrame.new(position), nil, {
			GroundSnapDistance = DUST_GROUND_SNAP_STUDS,
			Scale = DUST_SCALE,
		})
		local character = Players.LocalPlayer.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		local shaker = Blitz.OptionalController("CameraShakeController")
		if shaker and root and root:IsA("BasePart") and (root.Position - position).Magnitude <= SHAKE_RANGE_STUDS then
			shaker:Shake(CameraShakePresets.Small)
		end
	end)

	GameClock.Debris(strike, CLEANUP_SECONDS)
end

return LightningStrike
