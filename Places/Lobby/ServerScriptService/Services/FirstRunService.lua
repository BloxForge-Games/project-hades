--!strict
--[[
	Module: FirstRunService.lua
	Description:
	Sends a brand-new player straight into their first run, the tutorial
	(TutorialData, 2026-12-22): a SOLO Runegrove run on Easy whose roster
	carries TutorialData.ROSTER_MODE, so the dungeon server plays it as
	the tutorial.

	Who goes: TutorialData.NeedsTutorial (not done, fewer than
	MAX_ATTEMPTS tries, not a veteran). Each send counts a try on the
	profile (TutorialAttempts), so a player who quits mid-run is sent in
	again next time, and after the last try is left in the hub.

	Studio can't teleport: there it only runs with the workspace attribute
	TutorialData.DEBUG_ATTRIBUTE set, and counts no try.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)
local MatchmakingService = require(script.Parent.MatchmakingService)
local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local TutorialData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TutorialData)
local DungeonIds = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DungeonIds)
local Difficulty = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Difficulty)

--[ Service ]--

local FirstRunService = {
	Name = "FirstRunService",
	Dependencies = { DataService, PlayerEventService, UserNotificationService, MatchmakingService } :: { any },
}

--[ Constants ]--

-- A beat after the profile and preload are in, so the notice is read.
local SEND_DELAY_SECONDS = 1.5

--[ Private ]--

function FirstRunService._check(_self: typeof(FirstRunService), player: Player)
	local profile = DataService:GetProfileData(player)
	if not profile or next(profile) == nil or not TutorialData.NeedsTutorial(profile) then
		return
	end
	local studio = RunService:IsStudio()
	if studio and workspace:GetAttribute(TutorialData.DEBUG_ATTRIBUTE) ~= true then
		return
	end
	if not studio then
		local attempts = profile[TutorialData.ATTEMPTS_KEY]
		DataService:SetProfileValue(
			player,
			TutorialData.ATTEMPTS_KEY,
			(if type(attempts) == "number" then attempts else 0) + 1
		)
	end
	UserNotificationService:RequestUserNotification(player, {
		titleText = "Your first adventure",
		titleTextColor3 = NotificationColors.Reward,
		text = "Heading into Runegrove Forest...",
	})
	MatchmakingService:LaunchGroup(player, { player }, DungeonIds.Runegrove, Difficulty.Easy, TutorialData.ROSTER_MODE)
end

--[ Lifecycle ]--

function FirstRunService.Start(self: typeof(FirstRunService))
	PlayerEventService.OnPlayerAdded:Connect(function(player: Player)
		task.delay(SEND_DELAY_SECONDS, function()
			if player.Parent == Players then
				self:_check(player)
			end
		end)
	end)
end

return FirstRunService
