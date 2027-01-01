--!strict
--[[
	Module: LobbyWaterSoundsController.lua
	Description:
	Water sounds in the town (2026-12-21), on this client only:

	  * Fountain: FOUNTAIN_SOUND loops as a 3D sound with a Linear
	    roll-off: full within FOUNTAIN_NEAR studs of the player, silent
	    past FOUNTAIN_FAR, heard from the fountain's side. Roblox hears 3D
	    sound from the camera, which sits far above the town, so the
	    sound's part is kept where the fountain is FROM THE PLAYER, moved
	    to the camera every frame: the camera's distance to it is the
	    character's distance to the fountain.
	  * Water: WATER_SOUND loops (not in 3D) at a level that follows how
	    near the player is to the lake's open water: full within
	    WATER_NEAR studs, silent past WATER_FAR, rising evenly in between
	    (2026-12-28: it was squared and ended at 45 studs, so it was only
	    heard at the very tip of the dock). It is quiet as recorded, so
	    its level is above the other ambience (WATER_VOLUME).

	The lake's water is one wide mesh (WATER_NAME, under the whole town),
	seen only where the ground opens over it; so at start, rays down on a
	WATER_GRID-stud grid over it keep the points where the water is the
	first thing hit, and the player's distance to the nearest of those
	(checked every CHECK_SECONDS) sets the level.

	Both sounds play in SoundService.Ambience when it is there, so the
	Settings window's SFX slider turns them down with the other ambience
	(LobbyAmbienceController). Both are preloaded at Start.
]]

--[ Roblox Services ]--

local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")

--[ Constants ]--

local FOLDER_NAME = "LobbyWaterSounds"
local GROUP_NAME = "Ambience"

-- The fountain: where it is, the sound, its level, and the distances
-- (studs, from the player) it is full within and silent past.
local FOUNTAIN_AT = Vector3.new(524, 31, -115)
local FOUNTAIN_SOUND = "rbxassetid://9120557577"
local FOUNTAIN_VOLUME = 0.03
local FOUNTAIN_NEAR = 10
local FOUNTAIN_FAR = 45

-- The lake: its water's name, the sound, its level (louder than the
-- rest: the recording is quiet), and the distances (studs) it is full
-- within and silent past.
local WATER_NAME = "WaterSurface"
local WATER_SOUND = "rbxassetid://91093515881902"
local WATER_VOLUME = 4.5
local WATER_NEAR = 8
local WATER_FAR = 75
-- The grid the open water is found on (studs), and rays a frame while
-- finding it.
local WATER_GRID = 8
local RAYS_PER_FRAME = 120
-- How often the level is set (seconds), and how fast it follows (per s).
local CHECK_SECONDS = 0.25
local LEVEL_EASE = 3

local MAP_WAIT_SECONDS = 30

--[ Controller ]--

local LobbyWaterSoundsController = {
	Name = "LobbyWaterSoundsController",
}

--[ Helpers ]--

local function makeSound(id: string, parent: Instance): Sound
	local sound = Instance.new("Sound")
	sound.SoundId = id
	sound.Looped = true
	local group = SoundService:FindFirstChild(GROUP_NAME)
	if group and group:IsA("SoundGroup") then
		sound.SoundGroup = group
	end
	sound.Parent = parent
	return sound
end

-- Where the lake's water shows (x, z points), found with rays straight
-- down; yields across frames.
local function findOpenWater(water: Instance, box: BasePart): { Vector2 }
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local skip: { Instance } = {}
	for _, name in { "PlayerBaseplates", FOLDER_NAME } do
		local found = workspace:FindFirstChild(name)
		if found then
			table.insert(skip, found)
		end
	end
	for _, player in Players:GetPlayers() do
		if player.Character then
			table.insert(skip, player.Character)
		end
	end
	params.FilterDescendantsInstances = skip
	local points: { Vector2 } = {}
	local low = box.Position - box.Size / 2
	local top = box.Position.Y + 200
	local rays = 0
	for x = low.X, low.X + box.Size.X, WATER_GRID do
		for z = low.Z, low.Z + box.Size.Z, WATER_GRID do
			local hit = workspace:Raycast(Vector3.new(x, top, z), Vector3.new(0, -260, 0), params)
			if hit and hit.Instance:IsDescendantOf(water) then
				table.insert(points, Vector2.new(x, z))
			end
			rays += 1
			if rays % RAYS_PER_FRAME == 0 then
				task.wait()
			end
		end
	end
	return points
end

--[ Lifecycle ]--

function LobbyWaterSoundsController.Start(_self: typeof(LobbyWaterSoundsController))
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace

	-- The fountain: a 3D sound on an unseen part, moved below.
	local source = Instance.new("Part")
	source.Name = "FountainSound"
	source.Anchored = true
	source.CanCollide = false
	source.CanQuery = false
	source.CanTouch = false
	source.Transparency = 1
	source.Size = Vector3.one
	source.Position = FOUNTAIN_AT
	source.Parent = holder
	local fountain = makeSound(FOUNTAIN_SOUND, source)
	fountain.Volume = FOUNTAIN_VOLUME
	fountain.RollOffMode = Enum.RollOffMode.Linear
	fountain.RollOffMinDistance = FOUNTAIN_NEAR
	fountain.RollOffMaxDistance = FOUNTAIN_FAR

	-- The lake: a flat sound, its level set below.
	local lake = makeSound(WATER_SOUND, holder)
	lake.Volume = 0

	task.spawn(function()
		ContentProvider:PreloadAsync({ fountain, lake })
	end)
	fountain:Play()

	-- The player's root, or nil.
	local function rootPosition(): Vector3?
		local character = Players.LocalPlayer.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if root and root:IsA("BasePart") then
			return root.Position
		end
		return nil
	end
	-- 0..1: full within `near`, silent past `far`, eased in between.
	local function share(distance: number, near: number, far: number): number
		local t = math.clamp((far - distance) / (far - near), 0, 1)
		return t * t
	end

	-- The fountain's part sits at the camera plus the fountain's offset
	-- from the character (or at the fountain with no character).
	RunService.RenderStepped:Connect(function()
		local camera = workspace.CurrentCamera
		local at = rootPosition()
		source.Position = if camera and at then camera.CFrame.Position + (FOUNTAIN_AT - at) else FOUNTAIN_AT
	end)

	task.spawn(function()
		local ignore = workspace:WaitForChild("IgnoreInstances", MAP_WAIT_SECONDS)
		local map = ignore and ignore:WaitForChild("Map", MAP_WAIT_SECONDS)
		if not map then
			return
		end
		task.wait(2)
		local water = map:FindFirstChild(WATER_NAME, true)
		local box = water and (water:FindFirstChild("Foam", true) or water:FindFirstChildWhichIsA("BasePart", true))
		if not (water and box and box:IsA("BasePart")) then
			return
		end
		local points = findOpenWater(water, box)
		if #points == 0 then
			return
		end
		lake:Play()

		local level = 0
		local wanted = 0
		local nextCheck = 0
		RunService.Heartbeat:Connect(function(deltaTime: number)
			local now = os.clock()
			if now >= nextCheck then
				nextCheck = now + CHECK_SECONDS
				local position = rootPosition()
				wanted = 0
				if position then
					local at = Vector2.new(position.X, position.Z)
					local nearest = math.huge
					for _, point in points do
						local distance = (point - at).Magnitude
						if distance < nearest then
							nearest = distance
						end
					end
					-- Half a grid step: a point stands for the square round it.
					nearest = math.max(0, nearest - WATER_GRID / 2)
					-- The root of the eased share: an even rise.
					wanted = math.sqrt(share(nearest, WATER_NEAR, WATER_FAR)) * WATER_VOLUME
				end
			end
			level += (wanted - level) * (1 - math.exp(-LEVEL_EASE * deltaTime))
			lake.Volume = level
		end)
	end)
end

return LobbyWaterSoundsController
