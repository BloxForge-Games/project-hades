--!strict
--[[
	Module: ExtractionIntroService.lua
	Description:
	The one-time explainer for THE EXTRACTION RUN (2026-12-14,
	Docs/Extraction.md). The first time a player is in the hub after it
	shipped (a brand-new player too), two short cards say how a run works
	now: three floors, Extract or Descend after every boss, and a death
	costs what the run found.

	What was shown lives on the profile as ExtractionExplained (true), written
	only here. Optional and server-owned: not in DataTemplate, no migration.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local DataService = require(ServerScriptService.Submodules.Core.Source.Services.DataService)
local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local UserNotificationService = require(ServerScriptService.Submodules.Core.Source.Services.UserNotificationService)
local NotificationColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.NotificationColors)
local TutorialData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TutorialData)

--[ Service ]--

local ExtractionIntroService = {
	Name = "ExtractionIntroService",
	Dependencies = { DataService, PlayerEventService, UserNotificationService } :: { any },
}

--[ Constants ]--

local SEEN_KEY = "ExtractionExplained"
-- After the hub landing and its reveal (the gear chest notice waits 6 s).
local INTRO_DELAY_SECONDS = 9
local CARD_STAGGER_SECONDS = 5
local GOLD = "#FFAA00"
local BLUE = "#6CC4FF"

-- Short: a card shows two lines.
local CARDS = {
	{
		title = "Runs are 3 layers deep",
		text = string.format(
			'After each boss: <font color="%s">Extract</font> to keep your loot, or <font color="%s">Descend</font> for more.',
			GOLD,
			BLUE
		),
	},
	{
		title = "Death costs the run",
		text = "Die before extracting and the run's Gold, Crystals and bag are lost. Equipped gear is always safe.",
	},
}

--[ Private ]--

function ExtractionIntroService._check(_self: typeof(ExtractionIntroService), player: Player)
	local profile = DataService:GetProfileData(player)
	if not profile or next(profile) == nil or profile[SEEN_KEY] == true then
		return
	end
	-- Heading into the first-run tutorial (FirstRunService): the cards
	-- wait for their first time back in the hub.
	if TutorialData.NeedsTutorial(profile) then
		return
	end
	DataService:SetProfileValue(player, SEEN_KEY, true)
	for index, card in CARDS do
		task.delay((index - 1) * CARD_STAGGER_SECONDS, function()
			if player.Parent ~= Players then
				return
			end
			UserNotificationService:RequestUserNotification(player, {
				titleText = card.title,
				titleTextColor3 = NotificationColors.Reward,
				text = card.text,
				richText = true,
			})
		end)
	end
end

--[ Lifecycle ]--

function ExtractionIntroService.Start(self: typeof(ExtractionIntroService))
	PlayerEventService.OnPlayerAdded:Connect(function(player: Player)
		task.delay(INTRO_DELAY_SECONDS, function()
			if player.Parent == Players then
				self:_check(player)
			end
		end)
	end)
end

return ExtractionIntroService
