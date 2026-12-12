--!strict
--[[
     Author(s):
     Module: CutsceneController.lua
     Description:
]]

--[ Roblox Services ]--

local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Exports & Types & Defaults ]--

local CinematicInterfaceController =
	require(ReplicatedStorage.Submodules.Core.Source.Interfaces.CinematicInterfaceController)
local IsometricCameraController =
	require(ReplicatedStorage.Submodules.Core.Source.Controllers.IsometricCameraController)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local AmbientGradientInterfaceController = require(ReplicatedStorage.Interfaces.AmbientGradientInterfaceController)
local MobController = require(ReplicatedStorage.Controllers.MobController)
local CutsceneIsolationController = require(ReplicatedStorage.Controllers.CutsceneIsolationController)
local EncounterMistController = require(ReplicatedStorage.Controllers.EncounterMistController)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local CutsceneController = {
	Name = "CutsceneController",
	Dependencies = {
		CinematicInterfaceController,
		IsometricCameraController,
		AmbientGradientInterfaceController,
		MobController,
	} :: { any },
	-- Arcane-cutscene exposure drop: nesting depth and the value to restore.
	_arcaneExposureDepth = 0 :: number,
	_arcaneExposureBase = 0 :: number,
}

--[ Constants ]--

local BOB_OFFSET_STRENGTH = 0.25
local BOB_ROLL_STRENGTH = 1.5
local BOB_SPEED = 0.5

-- A arcane entry that opts in (ArcaneData.cutscene.enabled) without giving
-- a duration gets this.
-- How long past a arcane cutscene's own length a repeat request for the
-- SAME arcane is treated as the same cast (see PlayArcaneCutscene).
local ARCANE_CUTSCENE_GUARD_EXTRA_SECONDS = 1

local DEFAULT_ARCANE_CUTSCENE_SECONDS = 2

-- Animation names belonging to cutscene abilities (Susanoo, Domain Expansion,
-- etc.). CancelActiveAbility stops any of these currently playing on the
-- local character's Animator so the wind-up pose doesn't continue past the
-- cutscene cancel. Whitelisted by Name so non-cutscene ability animations
-- (FireBlast, LightingShatter, idle/walk, etc.) are left alone.
--
-- Add new cutscene-ability animation names here as more land — this is the
-- ONE source of truth (LifeController + EncounterIntroController + any
-- future caller all go through CancelActiveAbility, which reads this list).
local ABILITY_CUTSCENE_ANIMATION_NAMES = {
	["SusanooArmorAnimation"] = true,
	["DomainExpansionAnimation"] = true,
}

--[ Properties ]--

CutsceneController._cutscenes = {} :: { [string]: any }
CutsceneController._cinematicBobConnection = nil
CutsceneController._cinematicBobEnabled = false
CutsceneController._bobTime = 0

-- The cutscene module currently inside PlayCutscene's yield. Set just before
-- :Play() is called, cleared just after. CancelActive uses this to know which
-- cutscene to :Stop. nil when no cutscene is running.
CutsceneController._activeCutscene = nil :: any

-- PlayArcaneCutscene's per-arcane guard: [arcaneName] = os.clock() deadline
-- until which a repeat request for the same arcane is the same cast.
CutsceneController._arcaneCutsceneGuard = nil :: { [string]: number }?

-- Set by CancelActive(preserveLock=true). When true, PlayCutscene's cleanup
-- skips releasing CutscenePlaying / firing OnCinematicEnd, so the entity that
-- cancelled us (e.g. EncounterIntroController) can keep the player locked
-- through the rest of its own cinematic. One-shot — cleared after each
-- PlayCutscene cleanup.
CutsceneController._suppressUnlockOnEnd = false

--[ Private Functions ]--

function CutsceneController._startCinematicBob(self: typeof(CutsceneController))
	if self._cinematicBobConnection then
		return
	end

	self._cinematicBobEnabled = true
	self._bobTime = 0

	-- RenderStepped on purpose: CameraShakeController's overlay is a
	-- RenderStepped connection made at boot, and connections fire
	-- most-recent-first, so this bob (connected now) writes BEFORE the
	-- shake multiplies on top of it. Move this to BindToRenderStep and a
	-- shake fired mid-cutscene stops showing.
	self._cinematicBobConnection = RunService.RenderStepped:Connect(function(dt)
		if not self._cinematicBobEnabled then
			return
		end

		self._bobTime += dt

		local camera = workspace.CurrentCamera
		local baseCFrame = camera.CFrame

		local t = self._bobTime * BOB_SPEED

		local offsetX = math.noise(t, 0, 0) * BOB_OFFSET_STRENGTH
		local offsetY = math.noise(0, t, 0) * BOB_OFFSET_STRENGTH
		local roll = math.noise(0, 0, t) * BOB_ROLL_STRENGTH

		local offset = CFrame.new(offsetX, offsetY, 0) * CFrame.Angles(0, 0, math.rad(roll))

		camera.CFrame = baseCFrame * offset
	end)
end

function CutsceneController._stopCinematicBob(self: typeof(CutsceneController))
	self._cinematicBobEnabled = false

	if self._cinematicBobConnection then
		self._cinematicBobConnection:Disconnect()
		self._cinematicBobConnection = nil
	end
end

--[ Public Functions ]--

function CutsceneController.PlayCutscene(self: typeof(CutsceneController), cutsceneName: string)
	local cutscene = self._cutscenes[cutsceneName]
	if not cutscene then
		warn("[CutsceneController] Cutscene not found:", cutsceneName)
		return
	end

	local character = Players.LocalPlayer.Character
	if not character then
		return
	end

	-- If something else (e.g. EncounterIntroController) already holds the
	-- cutscene lock when we get here — possible because Susanoo / Domain
	-- Expansion launch PlayCutscene via task.defer, so the encounter
	-- cinematic can have already taken the lock by the time we run — leave
	-- the lock alone for the whole call. We won't take it on entry, we
	-- won't release it on exit. Same reasoning for OnCinematicStart /
	-- OnCinematicEnd: the owner fires the matched pair, we stay silent.
	local externallyOwned = character:GetAttribute(Attributes.CutscenePlaying) == true

	IsometricCameraController:Pause()

	if not externallyOwned then
		CinematicInterfaceController.Signals.OnCinematicStart:Fire()
		character:SetAttribute(Attributes.CutscenePlaying, true)
	end

	self:_startCinematicBob()

	-- Wall occlusion stays ON for the whole cutscene. It used to be
	-- switched off here, which is why a camera path that clipped into a
	-- wall filled the frame with stone: the fade follows the CAMERA, so it
	-- is exactly the thing a moving cutscene camera needs.

	-- Expose the active module so CancelActive can :Stop it.
	self._activeCutscene = cutscene
	cutscene:Play()
	self._activeCutscene = nil

	-- One-shot flag set by CancelActive(true) — used by an external system
	-- that wants the player to STAY locked after we exit (the encounter
	-- intro takes ownership of the lock at that point).
	local suppressUnlock = self._suppressUnlockOnEnd
	self._suppressUnlockOnEnd = false

	self:_stopCinematicBob()

	if not externallyOwned and not suppressUnlock then
		character:SetAttribute(Attributes.CutscenePlaying, false)
		CinematicInterfaceController.Signals.OnCinematicEnd:Fire()
	end

	-- SNAP back to the isometric view: the camera path ends a few studs
	-- from the character, and gliding out from there was a whip-zoom.
	IsometricCameraController:Resume(true)
end

-- A BEAT cutscene: no camera move at all. Implements the same Play / Stop
-- surface the Cutscenes modules do (Play yields for the duration, Stop
-- makes it return early), so CancelActive / CancelActiveAbility cut it
-- short exactly as they would a camera path.
local function newCinematicBeat(duration: number)
	local beat = { _cancelled = false }
	function beat:Play()
		local startedAt = GameClock.Now()
		while not self._cancelled and GameClock.Now() - startedAt < duration do
			task.wait()
		end
	end
	function beat:Stop()
		self._cancelled = true
	end
	return beat
end

-- The cast cutscene for a arcane that opts in through ArcaneData.cutscene
-- ({ enabled, duration, path }) — the ONE entry point for both kinds, so
-- a caster's invulnerability window (VFXService reads the same index)
-- cannot disagree with what actually plays.
--
--   * `path` set: hand off to PlayCutscene, which plays that camera-path
--     module with its own bars, camera pause, bob and wall hide.
--   * no `path`: cinematic bars up, the CutscenePlaying lock taken, the
--     ambient vignette pulled strong, held for the duration, then all
--     three released — no camera pause, bob or wall hiding, the frame
--     stays where the player left it.
--
-- Ownership and unlock rules are PlayCutscene's, verbatim — an external
-- owner of the lock (an encounter intro) keeps it, and CancelActive(true)
-- leaves it held on exit. No-op for arcane without the index.
--
-- Either branch also raises Attributes.ArcaneCutscenePlaying for its whole
-- length: that is what empties the world of billboards
-- (CutsceneBillboardController) and swallows damage / text indicators, and
-- it is deliberately NOT CutscenePlaying, which every other cinematic
-- takes and which dresses the screen differently. Over the same window
-- every mob is held semi-transparent on this client
-- (MobController.SetCutsceneDim), bracketed here rather than keyed off
-- the attribute so the dim is reference-counted across an overlap.
-- Arcane cutscenes darken the frame a touch: Lighting.ExposureCompensation
-- drops by this much for the cutscene's length (client-local, so only the
-- caster sees it). Reference-counted like the mob dim, so overlapping casts
-- apply it once and the LAST one to end restores the value that was there.
local ARCANE_CUTSCENE_EXPOSURE_DROP = 0.1

function CutsceneController._setArcaneExposure(self: typeof(CutsceneController), active: boolean)
	if active then
		self._arcaneExposureDepth += 1
		if self._arcaneExposureDepth == 1 then
			self._arcaneExposureBase = Lighting.ExposureCompensation
			Lighting.ExposureCompensation = self._arcaneExposureBase - ARCANE_CUTSCENE_EXPOSURE_DROP
		end
		return
	end
	if self._arcaneExposureDepth == 0 then
		return
	end
	self._arcaneExposureDepth -= 1
	if self._arcaneExposureDepth == 0 then
		Lighting.ExposureCompensation = self._arcaneExposureBase
	end
end

function CutsceneController.PlayArcaneCutscene(self: typeof(CutsceneController), arcaneName: string)
	local data = ArcaneData[arcaneName]
	local config = data and data.cutscene
	if not config or config.enabled ~= true then
		return
	end

	-- ONE cutscene per cast. The caster starts this LOCALLY the moment they
	-- cast (ArcaneController, so the cinematic is not held for a server
	-- round trip), and the effect module asks again when the cast
	-- replicates back -- the second ask must no-op. The guard window is the
	-- cutscene's own length plus a beat, far below any cutscene arcane's
	-- cooldown, so a legitimate re-cast is never swallowed.
	local now = os.clock()
	local guardUntil = self._arcaneCutsceneGuard and self._arcaneCutsceneGuard[arcaneName]
	local guardWindow = (
		if typeof(config.duration) == "number" then config.duration else DEFAULT_ARCANE_CUTSCENE_SECONDS
	) + ARCANE_CUTSCENE_GUARD_EXTRA_SECONDS
	if guardUntil and now < guardUntil then
		return
	end
	local guard = self._arcaneCutsceneGuard or {}
	self._arcaneCutsceneGuard = guard
	guard[arcaneName] = now + guardWindow

	local character = Players.LocalPlayer.Character
	if not character then
		return
	end

	character:SetAttribute(Attributes.ArcaneCutscenePlaying, true)
	MobController:SetCutsceneDim(true)
	-- `naturalLighting` (2026-11-09, Susanoo): the frame keeps gameplay's
	-- look -- no exposure drop -- and Lighting.Atmosphere.Density is SET
	-- ONCE to `atmosphereDensity` (gameplay's zoomed-in haze by default)
	-- and left alone: the camera stops easing it for the cutscene, so it
	-- can be tuned live in Studio. The camera takes it back after.
	local naturalLighting = config.naturalLighting == true
	if naturalLighting then
		IsometricCameraController:SetAtmosphereHeld(true)
		local atmosphere = Lighting:FindFirstChildOfClass("Atmosphere")
		if atmosphere then
			local density = config.atmosphereDensity
			-- In a boss fight's mist, its own value (`bossAtmosphereDensity`,
			-- 2026-11-09): the plain one thinned the mist out up close and
			-- its colour dropped away.
			if EncounterMistController:IsOn() and typeof(config.bossAtmosphereDensity) == "number" then
				density = config.bossAtmosphereDensity
			end
			if typeof(density) ~= "number" then
				local range = (IsometricCameraController :: any)._atmosphereDensityRange
					or IsometricCameraController:GetDefaultAtmosphereDensityRange()
				density = range.zoomedIn
			end
			atmosphere.Density = density
		end
	else
		self:_setArcaneExposure(true)
	end
	-- `colorCorrection` (2026-11-09, Susanoo): Lighting.ColorCorrection's
	-- Brightness / Contrast / Saturation for the cutscene, put back to what
	-- they were after it.
	local gradeBefore: { [string]: number }? = nil
	local grade = Lighting:FindFirstChild("ColorCorrection")
	if typeof(config.colorCorrection) == "table" and grade and grade:IsA("ColorCorrectionEffect") then
		local before: { [string]: number } = {}
		for property, value in config.colorCorrection do
			local target = grade :: any
			before[property] = target[property]
			target[property] = value
		end
		gradeBefore = before
	end
	local function restoreLighting()
		if naturalLighting then
			IsometricCameraController:SetAtmosphereHeld(false)
		else
			self:_setArcaneExposure(false)
		end
		local function restoreGrade()
			if gradeBefore and grade and grade.Parent then
				-- Only what still holds the cutscene's value: one moved since
				-- by someone else is theirs. Near, not equal: the property is
				-- a 32-bit float, so -0.1 never reads back as exactly -0.1.
				for property, value in gradeBefore do
					local target = grade :: any
					if math.abs(target[property] - config.colorCorrection[property]) < 1e-4 then
						target[property] = value
					end
				end
			end
		end
		-- `gradeHoldSeconds` (2026-11-09, Susanoo): the grade stays on
		-- this long after the camera hands back.
		local hold = config.gradeHoldSeconds
		if typeof(hold) == "number" and hold > 0 then
			GameClock.Delay(hold, restoreGrade)
		else
			restoreGrade()
		end
	end
	-- `isolate` (2026-11-09, Susanoo): only the caster on screen, the
	-- world's sounds muted. Every arcane cutscene since 2026-11-10 (Domain
	-- Expansion's too); `isolate = false` opts one out.
	local isolate = config.isolate ~= false
	if isolate then
		CutsceneIsolationController:SetActive(true)
	end
	if typeof(config.path) == "string" then
		-- PlayCutscene yields for the whole camera path. UNDER PCALL
		-- (2026-12-03): if it throws, everything below still runs. The
		-- isolation hides every other player and mob on this screen, and a
		-- cutscene that died here left them hidden for the rest of the run
		-- (a teammate seen as a name over nothing after a Susanoo cast).
		local played, problem = pcall(function()
			self:PlayCutscene(config.path)
		end)
		if not played then
			warn("[CutsceneController] arcane cutscene failed: " .. tostring(problem))
		end
		if isolate then
			CutsceneIsolationController:SetActive(false)
		end
		MobController:SetCutsceneDim(false)
		restoreLighting()
		character:SetAttribute(Attributes.ArcaneCutscenePlaying, false)
		return
	end
	local duration = if typeof(config.duration) == "number" then config.duration else DEFAULT_ARCANE_CUTSCENE_SECONDS

	local externallyOwned = character:GetAttribute(Attributes.CutscenePlaying) == true
	if not externallyOwned then
		CinematicInterfaceController.Signals.OnCinematicStart:Fire()
		character:SetAttribute(Attributes.CutscenePlaying, true)
	end
	AmbientGradientInterfaceController:SetStrong(true)

	local beat = newCinematicBeat(duration)
	self._activeCutscene = beat
	-- Under pcall, like the camera path above: the cleanup below must run.
	local played, problem = pcall(function()
		beat:Play()
	end)
	if not played then
		warn("[CutsceneController] arcane cutscene failed: " .. tostring(problem))
	end
	self._activeCutscene = nil

	AmbientGradientInterfaceController:SetStrong(false)
	local suppressUnlock = self._suppressUnlockOnEnd
	self._suppressUnlockOnEnd = false
	if not externallyOwned and not suppressUnlock then
		character:SetAttribute(Attributes.CutscenePlaying, false)
		CinematicInterfaceController.Signals.OnCinematicEnd:Fire()
	end
	if isolate then
		CutsceneIsolationController:SetActive(false)
	end
	MobController:SetCutsceneDim(false)
	restoreLighting()
	character:SetAttribute(Attributes.ArcaneCutscenePlaying, false)
end

-- Cancels whatever cutscene is currently inside PlayCutscene's yield. No-op
-- when no cutscene is active. preserveLock=true tells PlayCutscene's cleanup
-- to skip releasing CutscenePlaying / OnCinematicEnd, so the caller can keep
-- the player locked through its own cinematic. The underlying cutscene
-- module's :Stop cancels the active TweenService tween, which lets its :Play
-- loop see Enabled=false and return — at which point PlayCutscene resumes
-- and runs cleanup.
--
-- This method ONLY cancels the camera tween. To also stop the ability's
-- wind-up animation pose, call CancelActiveAbility — it bundles both
-- operations into one call for the common "kill a cutscene ability
-- cleanly" use case.
function CutsceneController.CancelActive(self: typeof(CutsceneController), preserveLock: boolean?)
	local active = self._activeCutscene
	if not active then
		return
	end
	if preserveLock then
		self._suppressUnlockOnEnd = true
	end
	active:Stop(active.CutsceneHashmap)
end

-- Stops any cutscene-ability animation tracks currently playing on the
-- local character's Animator. Whitelisted by Name via
-- ABILITY_CUTSCENE_ANIMATION_NAMES so non-cutscene animations (idle, walk,
-- Fire Blast, etc.) are left alone. Idempotent — no-op when nothing
-- matches. Private; the public surface is CancelActiveAbility.
function CutsceneController._stopAbilityCutsceneAnimations(_self: typeof(CutsceneController))
	local character = Players.LocalPlayer.Character
	if not character then
		return
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		return
	end
	local animator = humanoid:FindFirstChildOfClass("Animator")
	if not animator then
		return
	end
	for _, track in animator:GetPlayingAnimationTracks() do
		local animation = track.Animation
		if animation and ABILITY_CUTSCENE_ANIMATION_NAMES[animation.Name] then
			track:Stop(0)
		end
	end
end

-- One-call helper for the common "kill a cutscene ability cleanly" pattern:
-- cancel the camera cutscene AND stop the wind-up animation pose. Used by:
--   * EncounterIntroController._lockControls   (preserveLock=true; encounter
--                                               takes over the CutscenePlaying lock)
--   * LifeController death sequence            (preserveLock=false; death
--                                               cleans up everything)
--
-- Adding a new caller? Just call this — no need to maintain a local copy
-- of the animation whitelist or duplicate the Animator-iteration boilerplate.
function CutsceneController.CancelActiveAbility(self: typeof(CutsceneController), preserveLock: boolean?)
	self:CancelActive(preserveLock)
	self:_stopAbilityCutsceneAnimations()
end

--[ Initializers ]--

function CutsceneController.Start(self: typeof(CutsceneController))
	for _, cutsceneModule in pairs(script.Cutscenes:GetChildren()) do
		if cutsceneModule:IsA("ModuleScript") then
			local cutscene = (require :: any)(cutsceneModule)
			self._cutscenes[cutsceneModule.Name] = cutscene
		end
	end

	Players.LocalPlayer.Character:SetAttribute(Attributes.CutscenePlaying, false)
	-- The world UI comes back with it: a hard clear must not leave the
	-- screen stripped of billboards and swallowing indicators.
	Players.LocalPlayer.Character:SetAttribute(Attributes.ArcaneCutscenePlaying, false)
end

return CutsceneController
