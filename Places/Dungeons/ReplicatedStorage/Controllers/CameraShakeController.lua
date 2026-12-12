--!strict
--[[
	Module: Controllers/CameraShakeController.lua
	Description:
	Custom camera shake — replaces the old CameraShaker-library wrapper.
	Listens to the Combat.CameraShake Blink event and exposes :Shake(preset)
	for client-side callers. Presets (Small / Medium / Large) are tuned in
	Shared/Data/CameraShakeData.lua.

	Why custom, and why it's built this way:

	* ONE shake at a time. A new shake replaces the active one only when its
	  rank is >= the active rank — bigger interrupts, smaller is dropped.
	  This kills the old library's unlimited stacking (shakes layering into
	  unreadable chaos).

	* Overlay, never state. The offset is multiplied onto the camera every
	  frame from a RenderStepped connection — AFTER the IsometricCamera's
	  own write (that runs on Stepped) — and the IsometricCamera smooths
	  from its INTERNAL CFrame (see its _smoothedCFrame), so the shake can
	  never leak into the camera's base position.

	* Same slot as the cutscene's cinematic bob, ON TOP of it. The bob
	  (CutsceneController) is a RenderStepped connection too; connections
	  fire most-recent-first, the bob is connected when a cutscene starts
	  (long after this controller's Start), so the bob writes, then this
	  multiplies the shake onto the bobbed camera. Both are offsets, so
	  both survive.

	* Platform parity. Motion is view-space POSITION (studs) plus a small
	  roll, sampled from time-based sine blends — no frame-rate or FOV
	  dependence, so PC and mobile read the same. Phases are randomized per
	  shake so repeats don't look stamped.

	It also answers the local player's own weapon takedowns with a small
	jolt (2026-11-19, see Start).

	Off entirely while the Settings window's Camera Shake is off
	(ClientSettingsController, 2026-11-06): Shake drops every request, and
	turning it off mid-shake stops the shake at once.

	A Blitz module with no dependencies.
]]

--[ Roblox Services ]--

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Imports ]--

local Lighting = game:GetService("Lighting")

local ClientSettingsController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.ClientSettingsController)
local Combat = require(ReplicatedStorage.Submodules.Core.Source.Network.Combat)
local CameraShakeData = require(ReplicatedStorage.Submodules.Core.Shared.Data.CameraShakeData)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)

--[ Types ]--

type ShakeConfig = {
	rank: number,
	duration: number,
	fadeIn: number,
	fadeOut: number,
	frequency: number,
	magnitude: number,
	roll: number,
}

type ActiveShake = {
	config: ShakeConfig,
	startClock: number,
	endClock: number,
	phaseX: number,
	phaseY: number,
	phaseRoll: number,
}

--[ Constants ]--

local TAU = math.pi * 2

-- THE SPIRIT ORB'S CHARGE (2026-12-03, the Nine Tailed Beast). While
-- workspace carries SpiritOrbChargeStart and SpiritOrbChargeEnd, numbers
-- on the game clock (MobService.RunSpiritOrb), the world's CONTRAST is turned inside
-- out: from 0 to CHARGE_CONTRAST, slowly at first and fastest at the end
-- (the alpha is raised to CHARGE_EASE_POWER), with the colour drained a
-- little as it goes; a low rumble (the DomainAmbient preset, re-armed so
-- it holds) runs under it. When the charge ends the picture SNAPS back
-- over CHARGE_RELEASE_SECONDS behind a white flash; cut short, it eases
-- back without the flash. Its own ColorCorrectionEffect, so nothing
-- else's is touched. Since 2026-12-04 the camera also pulls back through
-- the charge and the rumble builds (CHARGE_PULLBACK_*, CHARGE_RUMBLE_PEAK);
-- the short freeze on the blast is the server's (MobService, TimeScaleService).
local CHARGE_START_ATTRIBUTE = "SpiritOrbChargeStart"
local CHARGE_END_ATTRIBUTE = "SpiritOrbChargeEnd"
local CHARGE_EFFECT_NAME = "SpiritOrbCharge"
local CHARGE_CONTRAST = -2
local CHARGE_SATURATION = -0.35
-- QUICKER (2026-12-03; over the whole 5 s charge at a power of 2.2 at
-- first, so most of it came in the last two seconds): it is fully turned
-- by this share of the charge, and held there until the release.
local CHARGE_FULL_SHARE = 0.5
local CHARGE_EASE_POWER = 1.5
-- (A flash of 0.6 over 0.45 s at first: it hid the blast it was for.)
local CHARGE_RELEASE_SECONDS = 0.3
local CHARGE_FLASH_BRIGHTNESS = 0.15
local CHARGE_RUMBLE_PRESET = "DomainAmbient"
-- THE RUMBLE BUILDS (2026-12-04): the preset at its own strength as the
-- charge starts, this many times it as the charge ends (0.32 studs to
-- about 1.1, still under half the blast's own 2.4), rising faster toward
-- the end (the alpha is raised to CHARGE_RUMBLE_EASE_POWER).
local CHARGE_RUMBLE_PEAK = 3.5
local CHARGE_RUMBLE_EASE_POWER = 1.6
-- THE CAMERA PULLS BACK (2026-12-04): out to this much further away over
-- this share of the charge, so the room, the safe zones and the orb are
-- all in the picture; back in over CHARGE_PULLBACK_RETURN_SECONDS when it
-- ends, a punch in on the blast (or an easy return when it is cut short).
local CHARGE_PULLBACK_SCALE = 1.22
local CHARGE_PULLBACK_SHARE = 0.7
local CHARGE_PULLBACK_RETURN_SECONDS = 0.5
local CHARGE_RUMBLE_REARM_SECONDS = 0.4
-- A charge whose end is this far past still counts as having run out
-- (the attribute is cleared a moment after its end, not before).
local CHARGE_END_SLOP_SECONDS = 0.25

--[ Module ]--

local CameraShakeController = {
	Name = "CameraShakeController",

	-- The single active shake, or nil.
	_active = nil :: ActiveShake?,

	-- The Spirit Orb's charge (see CHARGE_END_ATTRIBUTE): its window, when its
	-- rumble was last re-armed, and the snap back (when it began, what it
	-- began from, whether it flashes).
	_chargeStart = nil :: number?,
	_chargeEnd = nil :: number?,
	_chargeRumbleAt = 0,
	-- What the charge multiplies its rumble by this frame (1 = as authored).
	_chargeRumbleGain = 1,
	-- Whether this charge has the camera pulled back.
	_chargePulledBack = false,
	_chargeEffect = nil :: ColorCorrectionEffect?,
	_releaseStart = nil :: number?,
	_releaseContrast = 0,
	_releaseSaturation = 0,
	_releaseFlash = false,
}

--[ Private ]--

-- Smooth deterministic "noise": a primary sine plus a LIGHT off-harmonic
-- detail sine, normalized to [-1, 1]. Time-based, so the waveform is
-- identical at any frame rate. The detail weight is kept low (0.25) on
-- purpose — it breaks up the sine's regularity without reading as
-- high-frequency jitter; raise it for grittier, buzzier shakes.
local function sampleAxis(t: number, frequency: number, phase: number): number
	local angle = t * frequency * TAU + phase
	return (math.sin(angle) + 0.25 * math.sin(angle * 2.63 + 1.7)) / 1.25
end

--[ Public API ]--

-- Play a shake by preset name (CameraShakePresets.Small/Medium/Large).
-- Rank-gated: ignored while a HIGHER-rank shake is still playing;
-- equal-or-higher rank replaces the active shake and restarts.
function CameraShakeController.Shake(self: typeof(CameraShakeController), preset: string)
	if ClientSettingsController:Get("CameraShake") == false then
		return
	end
	local config: ShakeConfig? = CameraShakeData[preset]
	if not config then
		warn(("[CameraShakeController] Unknown shake preset %q"):format(tostring(preset)))
		return
	end

	local now = GameClock.Now()
	local active = self._active
	if active and now < active.endClock then
		if active.config.rank > config.rank then
			return
		end
		if active.config == config then
			-- Same preset re-triggered mid-play: EXTEND instead of
			-- restarting. A restart resets the fade-in envelope, so rapid
			-- re-triggers (e.g. a piercing beam damaging several enemies
			-- back-to-back) strangled the shake to near-zero amplitude
			-- until the spam stopped — it looked "delayed". Extending
			-- keeps the oscillation + envelope continuous and just pushes
			-- the end (and its fade-out) later.
			active.endClock = now + config.duration
			return
		end
	end

	self._active = {
		config = config,
		startClock = now,
		endClock = now + config.duration,
		phaseX = math.random() * TAU,
		phaseY = math.random() * TAU,
		phaseRoll = math.random() * TAU,
	}
end

--[ Private ]--

function CameraShakeController._update(self: typeof(CameraShakeController))
	local active = self._active
	if not active then
		return
	end

	local now = GameClock.Now()
	local config = active.config
	local elapsed = now - active.startClock
	if now >= active.endClock or ClientSettingsController:Get("CameraShake") == false then
		self._active = nil
		return
	end

	-- Amplitude envelope: ramp in, hold, ramp out — the camera always
	-- settles cleanly instead of hard-cutting mid-oscillation. The linear
	-- ramps are smoothstepped below so the shake eases in and bleeds off
	-- with no perceptible corner at either end.
	local envelope = 1
	if config.fadeIn > 0 and elapsed < config.fadeIn then
		envelope = elapsed / config.fadeIn
	end
	local remaining = active.endClock - now
	if config.fadeOut > 0 and remaining < config.fadeOut then
		envelope = math.min(envelope, remaining / config.fadeOut)
	end
	envelope = envelope * envelope * (3 - 2 * envelope)

	-- Per-axis frequency detuning (×1.31 / ×0.87) keeps X, Y and roll out
	-- of phase so the motion reads as jitter, not a circular orbit.
	-- The Spirit Orb's rumble builds through its charge (_chargeRumbleGain);
	-- every other shake is as authored.
	if config == (CameraShakeData :: any)[CHARGE_RUMBLE_PRESET] then
		envelope *= self._chargeRumbleGain
	end
	local x = sampleAxis(elapsed, config.frequency, active.phaseX) * config.magnitude * envelope
	local y = sampleAxis(elapsed, config.frequency * 1.31, active.phaseY) * config.magnitude * envelope
	local roll = sampleAxis(elapsed, config.frequency * 0.87, active.phaseRoll) * config.roll * envelope

	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	camera.CFrame = camera.CFrame * CFrame.new(x, y, 0) * CFrame.Angles(0, 0, math.rad(roll))
end

-- The Spirit Orb's charge, each frame (see CHARGE_END_ATTRIBUTE).
function CameraShakeController._updateCharge(self: typeof(CameraShakeController))
	local now = GameClock.Now()
	local chargeStart, chargeEnd = self._chargeStart, self._chargeEnd
	if chargeStart and chargeEnd then
		local effect: ColorCorrectionEffect = self._chargeEffect or Instance.new("ColorCorrectionEffect")
		if not self._chargeEffect then
			effect.Name = CHARGE_EFFECT_NAME
			effect.Parent = Lighting
			self._chargeEffect = effect
		end
		local turnSeconds = math.max((chargeEnd - chargeStart) * CHARGE_FULL_SHARE, 0.01)
		local alpha = math.clamp((now - chargeStart) / turnSeconds, 0, 1)
		local eased = alpha ^ CHARGE_EASE_POWER
		effect.Contrast = CHARGE_CONTRAST * eased
		effect.Saturation = CHARGE_SATURATION * eased
		effect.Brightness = 0
		local through = math.clamp((now - chargeStart) / math.max(chargeEnd - chargeStart, 0.01), 0, 1)
		self._chargeRumbleGain = 1 + (CHARGE_RUMBLE_PEAK - 1) * through ^ CHARGE_RUMBLE_EASE_POWER
		if now - self._chargeRumbleAt >= CHARGE_RUMBLE_REARM_SECONDS then
			self._chargeRumbleAt = now
			self:Shake(CHARGE_RUMBLE_PRESET)
		end
		return
	end
	self._chargeRumbleGain = 1
	local releaseStart = self._releaseStart
	local effect = self._chargeEffect
	if not releaseStart or not effect then
		return
	end
	local alpha = math.clamp((now - releaseStart) / CHARGE_RELEASE_SECONDS, 0, 1)
	-- Fast at first, settling: the snap.
	local left = (1 - alpha) ^ 4
	effect.Contrast = self._releaseContrast * left
	effect.Saturation = self._releaseSaturation * left
	effect.Brightness = if self._releaseFlash then CHARGE_FLASH_BRIGHTNESS * left else 0
	if alpha >= 1 then
		self._releaseStart = nil
		self._chargeEffect = nil
		effect:Destroy()
	end
end

-- The charge's attribute changed: a charge starts, or the one running is
-- over (run out: the snap with its flash; cut short: the snap alone).
function CameraShakeController._onChargeChanged(self: typeof(CameraShakeController))
	local startAt = workspace:GetAttribute(CHARGE_START_ATTRIBUTE)
	local endAt = workspace:GetAttribute(CHARGE_END_ATTRIBUTE)
	local now = GameClock.Now()
	local isometricCamera = Blitz.OptionalController("IsometricCameraController") :: any
	if typeof(startAt) == "number" and typeof(endAt) == "number" and endAt > now then
		self._chargeStart = startAt
		self._chargeEnd = endAt
		self._releaseStart = nil
		if isometricCamera and not self._chargePulledBack then
			self._chargePulledBack = true
			isometricCamera:SetFocusZoom(CHARGE_PULLBACK_SCALE, (endAt - now) * CHARGE_PULLBACK_SHARE, "InOut")
		end
		return
	end
	if self._chargePulledBack then
		self._chargePulledBack = false
		if isometricCamera then
			isometricCamera:SetFocusZoom(1, CHARGE_PULLBACK_RETURN_SECONDS, "Out")
		end
	end
	local chargeEnd = self._chargeEnd
	self._chargeStart = nil
	self._chargeEnd = nil
	local effect = self._chargeEffect
	if chargeEnd and effect then
		self._releaseStart = now
		self._releaseContrast = effect.Contrast
		self._releaseSaturation = effect.Saturation
		self._releaseFlash = now >= chargeEnd - CHARGE_END_SLOP_SECONDS
	end
end

--[ Lifecycle ]--

function CameraShakeController.Start(self: typeof(CameraShakeController))
	-- RenderStepped, not BindToRenderStep: see the header's "same slot as
	-- the cinematic bob" note.
	RunService.RenderStepped:Connect(function()
		self:_updateCharge()
		self:_update()
	end)
	workspace:GetAttributeChangedSignal(CHARGE_END_ATTRIBUTE):Connect(function()
		self:_onChargeChanged()
	end)
	self:_onChargeChanged()

	Combat.CameraShake.On(function(preset: string)
		self:Shake(preset)
	end)

	-- (The kill jolt, a camera punch on the local player's own weapon
	-- takedown since 2026-11-19, was REMOVED 2026-12-02, the user's call.
	-- Its presets, KillPunch and KillPunchBig, are left in CameraShakeData.)
end

return CameraShakeController
