--!strict
--[[
	Module: LobbyLampShadowController.lua
	Description:
	Lamp shadows near the player only (2026-12-20, the lobby performance
	pass), on this client. The town has some 33 lamps whose lights cast
	shadows (range 60); every one re-renders the scene's shadows from its
	own view, which was the lobby's biggest single cost (about 5 ms a frame
	in a Studio A/B test). The lamps still glow and light the ground; only
	the NEAREST few (MAX_SHADOW_LIGHTS, within SHADOW_RADIUS of the
	character) keep their shadows, where the player can see them. Checked
	every CHECK_SECONDS; a light is only written when its state changes.

	Lights authored without shadows are never touched.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")

--[ Constants ]--

local MAX_SHADOW_LIGHTS = 4
local SHADOW_RADIUS = 70
local CHECK_SECONDS = 0.5
local MAP_WAIT_SECONDS = 30

--[ Controller ]--

local LobbyLampShadowController = {
	Name = "LobbyLampShadowController",
}

type Lamp = { light: Light, position: () -> Vector3, on: boolean }

local lamps: { Lamp } = {}

local function positionOf(light: Light): () -> Vector3
	local parent = light.Parent
	if parent and parent:IsA("Attachment") then
		return function()
			return parent.WorldPosition
		end
	elseif parent and parent:IsA("BasePart") then
		return function()
			return parent.Position
		end
	end
	return function()
		return Vector3.new(math.huge, math.huge, math.huge)
	end
end

local function collect(root: Instance)
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("Light") and descendant.Shadows then
			table.insert(lamps, { light = descendant, position = positionOf(descendant), on = true })
		end
	end
end

local function update()
	local character = Players.LocalPlayer.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	local focus = if root and root:IsA("BasePart")
		then root.Position
		else (workspace.CurrentCamera and workspace.CurrentCamera.Focus.Position or Vector3.zero)
	-- The nearest lamps within the radius keep their shadows.
	local near: { { lamp: Lamp, distance: number } } = {}
	for _, lamp in lamps do
		local distance = (lamp.position() - focus).Magnitude
		if distance <= SHADOW_RADIUS then
			table.insert(near, { lamp = lamp, distance = distance })
		end
	end
	table.sort(near, function(a, b)
		return a.distance < b.distance
	end)
	local keep: { [Lamp]: boolean } = {}
	for index = 1, math.min(MAX_SHADOW_LIGHTS, #near) do
		keep[near[index].lamp] = true
	end
	for _, lamp in lamps do
		local wanted = keep[lamp] == true
		if lamp.on ~= wanted and lamp.light.Parent then
			lamp.on = wanted
			lamp.light.Shadows = wanted
		end
	end
end

function LobbyLampShadowController.Start(_self: typeof(LobbyLampShadowController))
	task.spawn(function()
		local ignore = workspace:WaitForChild("IgnoreInstances", MAP_WAIT_SECONDS)
		local map = ignore and ignore:WaitForChild("Map", MAP_WAIT_SECONDS)
		if not map then
			return
		end
		collect(map)
		while true do
			update()
			task.wait(CHECK_SECONDS)
		end
	end)
end

return LobbyLampShadowController
