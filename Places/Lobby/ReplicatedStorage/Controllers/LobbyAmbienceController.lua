--!strict
--[[
	Module: LobbyAmbienceController.lua
	Description:
	The town's background ambience (2026-12-19), on this client only.
	Ported from the new lobby design's AmbienceClient script.

	Every Sound in SoundService.Ambience (a SoundGroup in the Lobby place
	file, not in git) loops for the whole session, fading in over
	FADE_IN_SECONDS once the loading screen goes
	(LobbyLandingController.OnRevealed). Each sound's level is its
	TargetVolume attribute (its authored Volume when it has none); a sound
	added to the group later starts the same way.

	The group's volume follows the Settings window's SFX slider
	(SfxVolume), so the ambience turns down with the other effects.
	The sounds are preloaded in Start so they are ready by the reveal.

	WIND (2026-12-21): a general wind loop (WIND_SOUND) is added to the
	group from code. Its recording is very quiet, so its level
	(WIND_VOLUME) is above the place file's ambience.

	HAZE: the hub's Lighting.Atmosphere.Density range is lighter than the
	dungeons' (2026-12-19): the camera's zoom->haze defaults (0.55 out,
	0.65 in, 0.75 paused) each less HAZE_REDUCTION (0.4 out, 0.5 in,
	0.6 paused since 2026-12-28; 0.375 out from 2026-12-21, 0.4 out
	before that), set once at Start through
	IsometricCameraController.SetAtmosphereDensityRange.
]]

--[ Roblox Services ]--

local ContentProvider = game:GetService("ContentProvider")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")
local TweenService = game:GetService("TweenService")

--[ Imports ]--

local ClientSettingsController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.ClientSettingsController)
local IsometricCameraController =
	require(ReplicatedStorage.Submodules.Core.Source.Controllers.IsometricCameraController)
local LobbyLandingController = require(script.Parent.LobbyLandingController)

--[ Constants ]--

-- The wind loop added to the group, and its level.
local WIND_SOUND = "rbxassetid://90516600303189"
local WIND_VOLUME = 3

local GROUP_NAME = "Ambience"
local TARGET_VOLUME_ATTRIBUTE = "TargetVolume"
local SFX_SETTING = "SfxVolume"
-- How long to wait for the group to replicate before giving up (seconds).
local GROUP_WAIT_SECONDS = 15
local FADE_IN_SECONDS = 4
-- Taken off every level of the camera's default haze range in the hub.
local HAZE_REDUCTION = 0.15

--[ Controller ]--

local LobbyAmbienceController = {
	Name = "LobbyAmbienceController",
	Dependencies = { ClientSettingsController, IsometricCameraController, LobbyLandingController } :: { any },
}

LobbyAmbienceController._group = nil :: SoundGroup?
LobbyAmbienceController._started = false

--[ Private ]--

function LobbyAmbienceController._play(_self: typeof(LobbyAmbienceController), sound: Instance)
	if not sound:IsA("Sound") then
		return
	end
	local authored = sound:GetAttribute(TARGET_VOLUME_ATTRIBUTE)
	local target = if type(authored) == "number" then authored else sound.Volume
	sound.Looped = true
	sound.Volume = 0
	sound:Play()
	TweenService:Create(sound, TweenInfo.new(FADE_IN_SECONDS, Enum.EasingStyle.Sine), { Volume = target }):Play()
end

-- The loading screen is going: start every sound from silence.
function LobbyAmbienceController._begin(self: typeof(LobbyAmbienceController))
	if self._started then
		return
	end
	self._started = true
	local group = self._group
	if not group then
		return
	end
	for _, sound in group:GetChildren() do
		self:_play(sound)
	end
	group.ChildAdded:Connect(function(sound: Instance)
		self:_play(sound)
	end)
end

--[ Lifecycle ]--

function LobbyAmbienceController.Start(self: typeof(LobbyAmbienceController))
	local haze = IsometricCameraController:GetDefaultAtmosphereDensityRange()
	IsometricCameraController:SetAtmosphereDensityRange({
		zoomedOut = haze.zoomedOut - HAZE_REDUCTION,
		zoomedIn = haze.zoomedIn - HAZE_REDUCTION,
		paused = haze.paused - HAZE_REDUCTION,
	})

	task.spawn(function()
		local group = SoundService:WaitForChild(GROUP_NAME, GROUP_WAIT_SECONDS)
		if not group or not group:IsA("SoundGroup") then
			warn("[LobbyAmbienceController] SoundService." .. GROUP_NAME .. " missing -- no ambience")
			return
		end
		self._group = group
		group.Volume = ClientSettingsController:Get(SFX_SETTING)
		ClientSettingsController.Changed:Connect(function(key: string, value: any)
			if key == SFX_SETTING and type(value) == "number" then
				group.Volume = value
			end
		end)
		local wind = Instance.new("Sound")
		wind.Name = "Wind"
		wind.SoundId = WIND_SOUND
		wind:SetAttribute(TARGET_VOLUME_ATTRIBUTE, WIND_VOLUME)
		wind.Parent = group
		ContentProvider:PreloadAsync(group:GetChildren())

		if LobbyLandingController:IsRevealed() then
			self:_begin()
		else
			LobbyLandingController.OnRevealed:Connect(function()
				self:_begin()
			end)
		end
	end)
end

return LobbyAmbienceController
