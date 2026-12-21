--!strict
--[[
	Module: LobbyWindowLightController.lua
	Description:
	Makes the lit house windows (2026-12-19) breathe like a hearth or torch
	inside, on this client only.

	Every house's window glow is a `WindowLight_<house>` MeshPart in the
	place file: a copy of the house's window mesh whose SurfaceAppearance
	shows warm light through the glass only. This controller eases each
	one's EmissiveStrength up and down around the value saved in the place,
	on its own slow, smooth noise, so no two houses move together. The
	light never goes out: it stays between MIN_SHARE and MAX_SHARE of the
	saved strength.

	To retune the look, edit EmissiveStrength / EmissiveTint / Color on the
	WindowLight parts in Studio; this controller scales whatever is there.

	Only the lights within ACTIVE_STUDS of the camera are updated
	(2026-12-20), and a strength is written only when it moved: the
	lobby camera never shows ground past ~120 studs, so a far window is
	off screen and simply resumes its noise when it comes back in range.
]]

--[ Roblox Services ]--

local RunService = game:GetService("RunService")

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local LIGHT_PREFIX = "WindowLight_"
local FIND_TIMEOUT_SECONDS = 30

-- The flicker range, as shares of the saved EmissiveStrength.
local MIN_SHARE = 0.72
local MAX_SHARE = 1.08
-- Two layers of noise: a slow swell (seconds per cycle, roughly) and a
-- faster, fainter waver on top, like a flame.
local SWELL_SPEED = 0.18
local WAVER_SPEED = 0.9
local WAVER_WEIGHT = 0.3
-- Updates per second; the noise is smooth, so this need not be every frame.
local UPDATE_RATE = 20
-- Lights whose bounds are farther than this from the camera are skipped
-- (2026-12-20), and a change smaller than MIN_CHANGE (of the strength) is
-- not written.
local ACTIVE_STUDS = 150
local MIN_CHANGE = 0.002

--[ Types ]--

type Light = {
	appearance: SurfaceAppearance,
	base: number,
	seed: number,
	-- The part's centre and the radius of its bounds (2026-12-20).
	center: Vector3,
	reach: number,
	written: number,
}

--[ Controller ]--

local LobbyWindowLightController = {
	Name = "LobbyWindowLightController",
}

--[ Helpers ]--

local function collectLights(root: Instance): { Light }
	local lights: { Light } = {}
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("MeshPart") and string.sub(descendant.Name, 1, #LIGHT_PREFIX) == LIGHT_PREFIX then
			local appearance = descendant:FindFirstChildOfClass("SurfaceAppearance")
			if appearance then
				table.insert(lights, {
					appearance = appearance,
					base = appearance.EmissiveStrength,
					seed = math.random() * 1000,
					center = descendant.Position,
					reach = descendant.Size.Magnitude / 2,
					written = appearance.EmissiveStrength,
				})
			end
		end
	end
	return lights
end

-- Smooth 0..1 flame level for one light at time `now`.
local function flameLevel(seed: number, now: number): number
	local swell = math.noise(seed, now * SWELL_SPEED, 0.5)
	local waver = math.noise(seed + 37.1, now * WAVER_SPEED, 0.5)
	-- math.noise sits mostly within -0.5..0.5.
	local value = (swell + waver * WAVER_WEIGHT) / (1 + WAVER_WEIGHT)
	return math.clamp(value + 0.5, 0, 1)
end

--[ Lifecycle ]--

function LobbyWindowLightController.Start(_self: typeof(LobbyWindowLightController))
	task.spawn(function()
		local ignoreInstances = workspace:WaitForChild(IGNORE_INSTANCES_NAME, FIND_TIMEOUT_SECONDS)
		if not ignoreInstances then
			return
		end
		local lights = collectLights(ignoreInstances)
		if #lights == 0 then
			return
		end

		local sinceUpdate = 0
		RunService.Heartbeat:Connect(function(deltaTime: number)
			sinceUpdate += deltaTime
			if sinceUpdate < 1 / UPDATE_RATE then
				return
			end
			sinceUpdate = 0
			local now = os.clock()
			local camera = workspace.CurrentCamera
			local eye = if camera then camera.CFrame.Position else nil
			for _, light in lights do
				-- Off screen: skipped (2026-12-20).
				if eye and (light.center - eye).Magnitude - light.reach > ACTIVE_STUDS then
					continue
				end
				local share = MIN_SHARE + (MAX_SHARE - MIN_SHARE) * flameLevel(light.seed, now)
				local strength = light.base * share
				if math.abs(strength - light.written) > light.base * MIN_CHANGE then
					light.written = strength
					light.appearance.EmissiveStrength = strength
				end
			end
		end)
	end)
end

return LobbyWindowLightController
