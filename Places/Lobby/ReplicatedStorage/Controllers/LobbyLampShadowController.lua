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

	MAX_SHADOW_LIGHTS is 1 since 2026-12-28. Four lamps were
	three-quarters of the lobby's shadow work (about 2,250 of 2,860
	shadow draw calls), so the second performance pass (2026-12-26) cut
	them to 0. That left the town flat: the sun sits low at 7:00 and
	most streets are in a building's shade, so the lamps were what gave
	a character its shadow. One lamp keeps that at about a quarter of
	the cost.

	ONLY WHERE THE DEVICE KEEPS UP (2026-12-28): a lamp's cost depends
	on what stands round it (130 to 630 shadow casters in its range), and
	the fountain's lamp alone took this client from 57 to 49 FPS. So each
	lamp is judged on this device: once its shadows have been on for
	SETTLE_SECONDS, an average under LOW_FPS over JUDGE_SECONDS turns
	them off and rests that lamp for RETRY_SECONDS (the next nearest one
	is not tried in its place, so nothing pops). A device that holds its
	frame rate keeps every lamp's shadows; one that never does ends up
	with none.

	MAX_SHADOW_LIGHTS is 0 again since 2026-12-28 (later the same day):
	the place's clock moved from 7:00 to 16:30, which puts the sun past
	the eastern cliffs and on about half the streets, so the sun gives
	the town its depth and no lamp casts shadows. The frame rate test
	below only matters if this is raised again.

	Lights authored without shadows are never touched.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

--[ Constants ]--

local MAX_SHADOW_LIGHTS = 0
local SHADOW_RADIUS = 70
local CHECK_SECONDS = 0.5
local MAP_WAIT_SECONDS = 30
-- The frame rate a lamp's shadows must leave this device with (45 since
-- 2026-12-28: at 50 a desktop averaging 53 lost its shadows in the plaza,
-- and the flat town was the worse trade).
local LOW_FPS = 45
-- A lamp is judged on the average over this long, starting this long
-- after its shadows came on (the switch itself costs a frame or two).
-- (6 s since the first test, 2026-12-28: over 3 s one hitch was enough to
-- rest a lamp on a client averaging 53.)
local JUDGE_SECONDS = 6
local SETTLE_SECONDS = 1.5
-- How long a lamp that failed stays without shadows before it is tried
-- again.
local RETRY_SECONDS = 120
-- Nothing is judged this soon after the map loads: the join itself is slow.
local WARMUP_SECONDS = 15

--[ Controller ]--

local LobbyLampShadowController = {
	Name = "LobbyLampShadowController",
}

type Lamp = {
	light: Light,
	position: () -> Vector3,
	on: boolean,
	-- os.clock() when its shadows last came on.
	onSince: number,
	-- os.clock() until which it rests after failing the frame rate test.
	restUntil: number,
}

local lamps: { Lamp } = {}
-- Frames drawn since the last check, and the recent checks' frame rates
-- (newest last), for the test above.
local framesSinceCheck = 0
local lastCheckAt = os.clock()
local recentFps: { number } = {}
local judgeFrom = math.huge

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
			table.insert(lamps, {
				light = descendant,
				position = positionOf(descendant),
				on = true,
				onSince = os.clock(),
				restUntil = 0,
			})
		end
	end
end

-- This check's frame rate into `recentFps`, and the average over the
-- last JUDGE_SECONDS (nil until that much has been seen).
local function sampleFps(now: number): number?
	local elapsed = now - lastCheckAt
	if elapsed > 0 then
		table.insert(recentFps, framesSinceCheck / elapsed)
	end
	framesSinceCheck = 0
	lastCheckAt = now
	local wanted = math.ceil(JUDGE_SECONDS / CHECK_SECONDS)
	while #recentFps > wanted do
		table.remove(recentFps, 1)
	end
	if #recentFps < wanted then
		return nil
	end
	local sum = 0
	for _, fps in recentFps do
		sum += fps
	end
	return sum / #recentFps
end

local function update()
	local now = os.clock()
	local averageFps = sampleFps(now)
	-- The device is not keeping up: every lamp whose shadows have been on
	-- for the whole test rests.
	if averageFps and averageFps < LOW_FPS and now >= judgeFrom then
		for _, lamp in lamps do
			if lamp.on and now - lamp.onSince >= SETTLE_SECONDS + JUDGE_SECONDS then
				lamp.restUntil = now + RETRY_SECONDS
			end
		end
	end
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
	-- A resting lamp keeps its place among the nearest, so the next one out
	-- does not light up in its stead.
	local keep: { [Lamp]: boolean } = {}
	for index = 1, math.min(MAX_SHADOW_LIGHTS, #near) do
		local lamp = near[index].lamp
		if now >= lamp.restUntil then
			keep[lamp] = true
		end
	end
	for _, lamp in lamps do
		local wanted = keep[lamp] == true
		if lamp.on ~= wanted and lamp.light.Parent then
			lamp.on = wanted
			lamp.light.Shadows = wanted
			if wanted then
				lamp.onSince = now
			end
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
		judgeFrom = os.clock() + WARMUP_SECONDS
		RunService.RenderStepped:Connect(function()
			framesSinceCheck += 1
		end)
		while true do
			update()
			task.wait(CHECK_SECONDS)
		end
	end)
end

return LobbyLampShadowController
