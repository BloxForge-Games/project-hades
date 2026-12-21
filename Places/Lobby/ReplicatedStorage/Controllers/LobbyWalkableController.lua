--!strict
--[[
	Module: LobbyWalkableController.lua
	Description:
	Keeps the hub flat to walk (2026-12-19), on this client only: the town
	is seen from a fixed isometric camera, so players should stay on the
	ground and never walk up a rock face or onto a table.

	The dungeons let a character walk up any slope short of a wall
	(HumanoidProperties.MaxSlopeAngle, 89 degrees), which in the town's
	rocks and props meant climbing almost anything. Here the local
	character's slope limit is MAX_SLOPE_ANGLE instead
	(HumanoidStateController.SetMaxSlopeAngle, kept across respawns).
	Props that could still be stepped onto are walled off in the place
	file by invisible ClimbBlocker parts (Map.Buildings.Town.Map.ClimbBlockers).
]]

--[ Roblox Services ]--

local ReplicatedStorage = game:GetService("ReplicatedStorage")

--[ Imports ]--

local HumanoidStateController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.HumanoidStateController)

--[ Constants ]--

-- The steepest ground the character walks up in the hub (degrees).
local MAX_SLOPE_ANGLE = 40

--[ Controller ]--

local LobbyWalkableController = {
	Name = "LobbyWalkableController",
	Dependencies = { HumanoidStateController } :: { any },
}

--[ Lifecycle ]--

function LobbyWalkableController.Start(_self: typeof(LobbyWalkableController))
	HumanoidStateController:SetMaxSlopeAngle(MAX_SLOPE_ANGLE)
end

return LobbyWalkableController
