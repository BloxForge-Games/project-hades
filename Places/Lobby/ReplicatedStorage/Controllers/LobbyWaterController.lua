--!strict
--[[
	Module: LobbyWaterController.lua
	Description:
	The town pond (2026-12-19), on this client only. Ported from the new
	lobby design's two place scripts (CausticsAnimator, TideAnimator):

	  CAUSTICS  Every Texture named "Top" on a part of the town drifts its
	            pattern, and the nearest "Bottom" texture (its shadow on
	            the pond floor) drifts with it, offset by the sun's angle.
	  TIDE      Everything in the map's WaterSurface (the water and its
	            floating plants) rises and falls TIDE_HEIGHT studs over
	            TIDE_PERIOD seconds, on server time so every player sees
	            the same height; the floating plants bob a little more.
	            (The design file looked for workspace.WaterSurface, which
	            sat under its Map folder, so its tide never ran; here it
	            is found inside the map.)

	The town lives in workspace.IgnoreInstances.Map.Buildings.

	Both skip what is far from the camera (2026-12-20): a caustic whose
	Top part, or a tide part whose bounds, lie farther than ACTIVE_STUDS
	away is not updated. The lobby camera never shows ground past ~120
	studs, and both motions are functions of the clock, so a part coming
	back in range simply lands on the current drift and height.
]]

--[ Roblox Services ]--

local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local MAP_NAME = "Map"
local BUILDINGS_NAME = "Buildings"
local WATER_SURFACE_NAME = "WaterSurface"
local WATER_MODEL_NAME = "Stylized_Water"
local MAP_WAIT_SECONDS = 30

-- Caustics: studs per second the pattern drifts (U, V), the gentle
-- side-to-side sway (studs) and its speed, and the cap on how far the
-- shadow is offset by the sun.
local CAUSTICS_SPEED = Vector2.new(0.45, 0.30)
local CAUSTICS_WOBBLE = 0.35
local CAUSTICS_WOBBLE_SPEED = 0.8
local SHADOW_SHIFT_MAX = 1.5
local TOP_TEXTURE_NAME = "Top"
local BOTTOM_TEXTURE_NAME = "Bottom"

-- Tide: studs up AND down from rest, seconds per full cycle, and the
-- floating plants' extra bob (studs, seconds per bob).
local TIDE_HEIGHT = 0.8
local TIDE_PERIOD = 24
local PLANT_BOB = 0.06
local PLANT_BOB_PERIOD = 3.5

-- Parts whose bounds are farther than this from the camera are not
-- updated (2026-12-20; see the header).
local ACTIVE_STUDS = 200

--[ Types ]--

type CausticPair = {
	top: Texture,
	bottom: Texture?,
	topU: number,
	topV: number,
	bottomU: number,
	bottomV: number,
}

--[ Controller ]--

local LobbyWaterController = {
	Name = "LobbyWaterController",
}

LobbyWaterController._town = nil :: Instance?
LobbyWaterController._pairs = {} :: { CausticPair }
LobbyWaterController._causticsDirty = true
-- [part] = its resting CFrame, and whether it is a floating plant.
LobbyWaterController._tideBase = {} :: { [BasePart]: CFrame }
LobbyWaterController._tidePlant = {} :: { [BasePart]: boolean }
LobbyWaterController._tidePhase = {} :: { [BasePart]: number }
-- [part] = the radius of its bounds, for the camera range check.
LobbyWaterController._tideReach = {} :: { [BasePart]: number }
LobbyWaterController._moveParts = {} :: { BasePart }
LobbyWaterController._moveCFrames = {} :: { CFrame }

--[ Helpers ]--

local function isCausticTexture(instance: Instance): boolean
	return instance:IsA("Texture") and (instance.Name == TOP_TEXTURE_NAME or instance.Name == BOTTOM_TEXTURE_NAME)
end

local function textureBase(texture: Texture, axis: string, fallback: number): number
	local value = texture:GetAttribute(axis)
	return if type(value) == "number" then value else fallback
end

--[ Private ]--

-- Pairs every Top texture with the nearest Bottom one (by XZ distance).
function LobbyWaterController._rebuildCaustics(self: typeof(LobbyWaterController))
	table.clear(self._pairs)
	local town = self._town
	if not town then
		return
	end
	local tops: { Texture } = {}
	local bottoms: { Texture } = {}
	for _, descendant in town:GetDescendants() do
		if isCausticTexture(descendant) and descendant.Parent and descendant.Parent:IsA("BasePart") then
			local texture = descendant :: Texture
			if texture.Name == TOP_TEXTURE_NAME then
				table.insert(tops, texture)
			else
				table.insert(bottoms, texture)
			end
		end
	end
	for _, top in tops do
		local topPart = top.Parent :: BasePart
		local best: Texture?, bestDistance: number? = nil, nil
		for _, bottom in bottoms do
			local a, b = topPart.Position, (bottom.Parent :: BasePart).Position
			local distance = Vector2.new(a.X - b.X, a.Z - b.Z).Magnitude
			if not bestDistance or distance < bestDistance then
				best, bestDistance = bottom, distance
			end
		end
		local pair: CausticPair = {
			top = top,
			bottom = best,
			topU = textureBase(top, "BaseU", top.OffsetStudsU),
			topV = textureBase(top, "BaseV", top.OffsetStudsV),
			bottomU = if best then textureBase(best, "BaseU", best.OffsetStudsU) else 0,
			bottomV = if best then textureBase(best, "BaseV", best.OffsetStudsV) else 0,
		}
		-- The resting offsets are kept on the textures, so a rebuild
		-- mid-drift starts from rest rather than from the drifted value.
		top:SetAttribute("BaseU", pair.topU)
		top:SetAttribute("BaseV", pair.topV)
		if best then
			best:SetAttribute("BaseU", pair.bottomU)
			best:SetAttribute("BaseV", pair.bottomV)
		end
		table.insert(self._pairs, pair)
	end
end

function LobbyWaterController._stepCaustics(self: typeof(LobbyWaterController))
	if self._causticsDirty then
		self._causticsDirty = false
		self:_rebuildCaustics()
	end
	if #self._pairs == 0 then
		return
	end
	local camera = workspace.CurrentCamera
	local eye = if camera then camera.CFrame.Position else nil
	local t = os.clock()
	local u = CAUSTICS_SPEED.X * t + math.sin(t * CAUSTICS_WOBBLE_SPEED) * CAUSTICS_WOBBLE
	local v = CAUSTICS_SPEED.Y * t + math.cos(t * CAUSTICS_WOBBLE_SPEED * 0.73) * CAUSTICS_WOBBLE
	local sun = Lighting:GetSunDirection()
	for _, pair in self._pairs do
		local topPart = pair.top.Parent
		if not topPart or not topPart:IsA("BasePart") then
			self._causticsDirty = true
			continue
		end
		-- Off screen: skipped (2026-12-20).
		if eye and (topPart.Position - eye).Magnitude - topPart.Size.Magnitude / 2 > ACTIVE_STUDS then
			continue
		end
		pair.top.OffsetStudsU = pair.topU + u
		pair.top.OffsetStudsV = pair.topV + v
		local bottom = pair.bottom
		local bottomPart = bottom and bottom.Parent
		if bottom and bottomPart and bottomPart:IsA("BasePart") then
			local topY = topPart.Position.Y + topPart.Size.Y / 2
			local bottomY = bottomPart.Position.Y + bottomPart.Size.Y / 2
			local depth = math.max(topY - bottomY, 0)
			local shiftX, shiftZ = 0, 0
			if sun.Y > 0.05 then
				shiftX = math.clamp(-sun.X / sun.Y * depth, -SHADOW_SHIFT_MAX, SHADOW_SHIFT_MAX)
				shiftZ = math.clamp(-sun.Z / sun.Y * depth, -SHADOW_SHIFT_MAX, SHADOW_SHIFT_MAX)
			end
			bottom.OffsetStudsU = pair.bottomU + u - shiftX
			bottom.OffsetStudsV = pair.bottomV + v - shiftZ
		end
	end
end

function LobbyWaterController._track(self: typeof(LobbyWaterController), surface: Instance, instance: Instance)
	if not instance:IsA("BasePart") or self._tideBase[instance] then
		return
	end
	self._tideBase[instance] = instance.CFrame
	local water = surface:FindFirstChild(WATER_MODEL_NAME)
	-- Anything outside the water model itself is a floating plant.
	self._tidePlant[instance] = not water or not instance:IsDescendantOf(water)
	self._tidePhase[instance] = (instance.Position.X * 0.37 + instance.Position.Z * 0.21) % (math.pi * 2)
	self._tideReach[instance] = instance.Size.Magnitude / 2 + TIDE_HEIGHT + PLANT_BOB
end

function LobbyWaterController._untrack(self: typeof(LobbyWaterController), instance: Instance)
	if instance:IsA("BasePart") then
		self._tideBase[instance] = nil
		self._tidePlant[instance] = nil
		self._tidePhase[instance] = nil
		self._tideReach[instance] = nil
	end
end

function LobbyWaterController._stepTide(self: typeof(LobbyWaterController))
	if next(self._tideBase) == nil then
		return
	end
	local t = workspace:GetServerTimeNow()
	local tide = math.sin(t * (2 * math.pi / TIDE_PERIOD)) * TIDE_HEIGHT
	local moveParts, moveCFrames = self._moveParts, self._moveCFrames
	table.clear(moveParts)
	table.clear(moveCFrames)
	local camera = workspace.CurrentCamera
	local eye = if camera then camera.CFrame.Position else nil
	for part, rest in self._tideBase do
		-- Off screen: left where it is (2026-12-20).
		if eye and (rest.Position - eye).Magnitude - (self._tideReach[part] or 0) > ACTIVE_STUDS then
			continue
		end
		if part.Parent then
			local rise = tide
			if self._tidePlant[part] then
				rise += math.sin(t * (2 * math.pi / PLANT_BOB_PERIOD) + (self._tidePhase[part] or 0)) * PLANT_BOB
			end
			table.insert(moveParts, part)
			table.insert(moveCFrames, rest + Vector3.new(0, rise, 0))
		end
	end
	if #moveParts > 0 then
		workspace:BulkMoveTo(moveParts, moveCFrames, Enum.BulkMoveMode.FireCFrameChanged)
	end
end

function LobbyWaterController._begin(self: typeof(LobbyWaterController), town: Instance)
	self._town = town
	town.DescendantAdded:Connect(function(descendant: Instance)
		if isCausticTexture(descendant) then
			self._causticsDirty = true
		end
	end)
	town.DescendantRemoving:Connect(function(descendant: Instance)
		if isCausticTexture(descendant) then
			self._causticsDirty = true
		end
	end)

	local surface = town:FindFirstChild(WATER_SURFACE_NAME, true)
	if surface then
		for _, descendant in surface:GetDescendants() do
			self:_track(surface, descendant)
		end
		surface.DescendantAdded:Connect(function(descendant: Instance)
			self:_track(surface, descendant)
		end)
		surface.DescendantRemoving:Connect(function(descendant: Instance)
			self:_untrack(descendant)
		end)
	end

	RunService.RenderStepped:Connect(function()
		self:_stepCaustics()
		self:_stepTide()
	end)
end

--[ Lifecycle ]--

function LobbyWaterController.Start(self: typeof(LobbyWaterController))
	task.spawn(function()
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, MAP_WAIT_SECONDS)
		local map = ignore and ignore:WaitForChild(MAP_NAME, MAP_WAIT_SECONDS)
		local town = map and map:WaitForChild(BUILDINGS_NAME, MAP_WAIT_SECONDS)
		if not town then
			return
		end
		self:_begin(town)
	end)
end

return LobbyWaterController
