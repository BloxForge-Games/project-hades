--!strict
--[[
	Module: LobbyFireflyController.lua
	Description:
	Fireflies round the lake, its coast and a few lit windows (2026-12-20),
	on this client only. Always on: there is no day or night to wait for.

	Most of them hang in CLUSTERS of CLUSTER_MIN..CLUSTER_MAX over the
	water's edge and the bank, at a random few of SHORE_POINTS (a fresh
	pick every session); a few more sit just outside some of the lit house
	windows (the same `WindowLight_<house>` parts LobbyWindowLightController
	breathes). Each firefly is one tiny Neon ball; its glow is the Neon
	and the place's Bloom, never a Light (lights were the lobby's biggest
	cost):

	  * Blink: each one fades in, glows a while, fades out and stays dark
	    a while, every stage on its own random length, so the swarm never
	    pulses together.
	  * Wander: a slow, lazy drift round its home point on smooth noise
	    (one noise field a firefly), low over the surface.
	  * Rise: now and then it drifts slowly up and to one side, then
	    sinks back.

	The parts are anchored, not collidable, queryable or touchable, cast
	no shadow, and move in one BulkMoveTo a frame (only the lit ones). A
	firefly whose home is far from the camera (SLEEP_DISTANCE) is hidden
	once and not updated.
]]

--[ Roblox Services ]--

local RunService = game:GetService("RunService")

--[ Constants ]--

local FOLDER_NAME = "LobbyFireflies"
local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local WINDOW_PREFIX = "WindowLight_"

-- Points on the lake's water edge (x, z), 2026-12-20. A session uses
-- SHORE_CLUSTERS of them, picked at random.
local SHORE_POINTS: { Vector2 } = {
	Vector2.new(468, -281),
	Vector2.new(564, -279),
	Vector2.new(519, -300),
	Vector2.new(520, -320),
	Vector2.new(460, -236),
	Vector2.new(536, -256),
	Vector2.new(488, -272),
	Vector2.new(372, -175),
	Vector2.new(540, -292),
	Vector2.new(540, -327),
	Vector2.new(448, -224),
	Vector2.new(556, -304),
	Vector2.new(516, -252),
	Vector2.new(415, -185),
	Vector2.new(348, -180),
	Vector2.new(400, -200),
	Vector2.new(564, -327),
	Vector2.new(420, -199),
	Vector2.new(496, -260),
	Vector2.new(452, -272),
	Vector2.new(588, -302),
	Vector2.new(580, -320),
	Vector2.new(452, -252),
	Vector2.new(544, -276),
	Vector2.new(398, -176),
	Vector2.new(441, -204),
}
-- The water's surface, used when the ray finds nothing.
local WATER_Y = 21.7
-- How many shore points a session uses, and fireflies at each.
local SHORE_CLUSTERS = 13
local CLUSTER_MIN = 2
local CLUSTER_MAX = 4
-- How far a cluster's fireflies' homes spread round its point (studs).
local CLUSTER_SPREAD = 2.5

-- Windows: the share of lit houses that get fireflies, how many each,
-- the most in all, and how far out from the wall they sit (studs).
local WINDOW_SHARE = 0.25
local WINDOW_FLIES_MIN = 1
local WINDOW_FLIES_MAX = 2
local WINDOW_CAP = 8
local WINDOW_OUTSIDE = 2.2

-- The most fireflies in all (shore and windows).
local TOTAL_CAP = 45

-- Look: diameter range (studs) and colour. 2026-12-20: bigger and
-- brighter (were 0.18-0.25, 210,255,120), which were a few pixels from
-- the camera's distance and not seen.
local SIZE_MIN = 0.45
local SIZE_MAX = 0.6
local COLOR = Color3.fromRGB(235, 255, 140)
-- The halo: its width (studs), how see-through it is when lit, and its
-- bright core's share of the width and colour.
local HALO_SIZE = 1.4
local HALO_TRANSPARENCY = 0.7
local CORE_SHARE = 0.35
local CORE_COLOR = Color3.fromRGB(255, 255, 210)

-- Blink: seconds lit, seconds dark, and each fade's length.
-- (2026-12-20: lit longer and dark shorter, so more glow at once.)
local GLOW_MIN = 1.8
local GLOW_MAX = 3.5
local DARK_MIN = 0.6
local DARK_MAX = 1.8
local FADE_SECONDS = 0.45

-- Wander: speed (studs/s), how far from home (studs) at the shore and at a
-- window, and the hover band over the surface at the shore (studs).
local SPEED_MIN = 0.5
local SPEED_MAX = 1.2
local SHORE_RADIUS_MIN = 3
local SHORE_RADIUS_MAX = 5
local WINDOW_RADIUS = 1.5
local HOVER_LOW = 0.5
local HOVER_HIGH = 3
-- At a window, the band is this far below and above its home point.
local WINDOW_BELOW = 0.8
local WINDOW_ABOVE = 1.2

-- Rise: chances a second to start one, its length (s), how far up (share
-- of the hover band) and to one side (studs).
local RISE_RATE = 0.04
local RISE_MIN_SECONDS = 5
local RISE_MAX_SECONDS = 9
local RISE_UP = 0.4
local RISE_SIDE = 2

-- Fireflies whose home is farther than this from the camera are hidden
-- and not updated.
local SLEEP_DISTANCE = 150
-- A transparency change smaller than this is not written.
local MIN_CHANGE = 0.01

--[ Types ]--

type Firefly = {
	part: BasePart,
	-- The halo round it (see makeHalo).
	core: Frame,
	halo: Frame,
	home: Vector3,
	-- The hover band's bottom and top (world y).
	low: number,
	high: number,
	radius: number,
	-- Noise speed (noise units a second) and seed.
	rate: number,
	seed: number,
	-- The blink cycle: when it started (os.clock()) and its stages' lengths.
	blinkStart: number,
	glow: number,
	dark: number,
	-- The rise: start and end (os.clock()), height share, side drift.
	riseStart: number,
	riseEnd: number,
	riseUp: number,
	riseSide: Vector3,
	written: number,
	asleep: boolean,
}

--[ Controller ]--

local LobbyFireflyController = {
	Name = "LobbyFireflyController",
}

local rng = Random.new()
local fireflies: { Firefly } = {}
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
local BASEPLATES_NAME = "PlayerBaseplates"
local filterHolder: Instance? = nil
local filterWalls: Instance? = nil

--[ Helpers ]--

-- Rays skip the fireflies and the map's invisible walls (2026-12-21:
-- built here, was set inline).
local function refreshFilter()
	local list: { Instance } = {}
	if filterHolder then
		table.insert(list, filterHolder)
	end
	if filterWalls then
		table.insert(list, filterWalls)
	end
	-- The per-player invisible baseplates (IgnoreListService's mouse
	-- plates, ~130 studs wide at the player's feet) are not ground
	-- (2026-12-21). Made after join, so looked up on every refresh.
	local plates = workspace:FindFirstChild(BASEPLATES_NAME)
	if plates then
		table.insert(list, plates)
	end
	rayParams.FilterDescendantsInstances = list
end

-- A soft round halo that ignores the lighting, so a firefly reads in
-- daylight too (2026-12-20: Neon alone barely glowed by day). Its size
-- is in studs, so it shrinks with distance like the firefly.
local function makeHalo(part: BasePart): (Frame, Frame)
	local gui = Instance.new("BillboardGui")
	gui.Name = "Glow"
	gui.Size = UDim2.fromScale(HALO_SIZE, HALO_SIZE)
	gui.LightInfluence = 0
	gui.MaxDistance = SLEEP_DISTANCE
	gui.ResetOnSpawn = false
	local halo = Instance.new("Frame")
	halo.Name = "Halo"
	halo.AnchorPoint = Vector2.new(0.5, 0.5)
	halo.Position = UDim2.fromScale(0.5, 0.5)
	halo.Size = UDim2.fromScale(1, 1)
	halo.BackgroundColor3 = COLOR
	halo.BackgroundTransparency = 1
	halo.BorderSizePixel = 0
	local haloCorner = Instance.new("UICorner")
	haloCorner.CornerRadius = UDim.new(0.5, 0)
	haloCorner.Parent = halo
	halo.Parent = gui
	local core = Instance.new("Frame")
	core.Name = "Core"
	core.AnchorPoint = Vector2.new(0.5, 0.5)
	core.Position = UDim2.fromScale(0.5, 0.5)
	core.Size = UDim2.fromScale(CORE_SHARE, CORE_SHARE)
	core.BackgroundColor3 = CORE_COLOR
	core.BackgroundTransparency = 1
	core.BorderSizePixel = 0
	local coreCorner = Instance.new("UICorner")
	coreCorner.CornerRadius = UDim.new(0.5, 0)
	coreCorner.Parent = core
	core.Parent = gui
	gui.Parent = part
	return core, halo
end

-- Writes a firefly's look at `transparency` (0 lit .. 1 dark).
local function setLit(fly: Firefly, transparency: number)
	fly.part.Transparency = transparency
	fly.core.BackgroundTransparency = transparency
	fly.halo.BackgroundTransparency = HALO_TRANSPARENCY + (1 - HALO_TRANSPARENCY) * transparency
end

local function makePart(parent: Instance): BasePart
	local size = rng:NextNumber(SIZE_MIN, SIZE_MAX)
	local part = Instance.new("Part")
	part.Name = "Firefly"
	part.Shape = Enum.PartType.Ball
	part.Size = Vector3.new(size, size, size)
	part.Color = COLOR
	part.Material = Enum.Material.Neon
	part.Transparency = 1
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Parent = parent
	return part
end

-- The surface's height (ground or water) under (x, z).
local function surfaceAt(x: number, z: number, fromY: number): number?
	local result = workspace:Raycast(Vector3.new(x, fromY + 40, z), Vector3.new(0, -120, 0), rayParams)
	return if result then result.Position.Y else nil
end

local function smoothStep(t: number): number
	t = math.clamp(t, 0, 1)
	return t * t * (3 - 2 * t)
end

local function rollBlink(fly: Firefly)
	fly.glow = rng:NextNumber(GLOW_MIN, GLOW_MAX)
	fly.dark = rng:NextNumber(DARK_MIN, DARK_MAX)
end

local function build(home: Vector3, low: number, high: number, radius: number, parent: Instance): Firefly
	local now = os.clock()
	local part = makePart(parent)
	local core, halo = makeHalo(part)
	local fly: Firefly = {
		part = part,
		core = core,
		halo = halo,
		home = home,
		low = low,
		high = high,
		radius = radius,
		-- The noise drifts about radius * 2 studs per unit, so this gives
		-- roughly the wanted speed.
		rate = rng:NextNumber(SPEED_MIN, SPEED_MAX) / (radius * 2),
		seed = rng:NextNumber(0, 1000),
		blinkStart = now,
		glow = 1,
		dark = 1,
		riseStart = 0,
		riseEnd = 0,
		riseUp = 0,
		riseSide = Vector3.zero,
		written = 1,
		asleep = false,
	}
	rollBlink(fly)
	-- Start somewhere in the cycle, so they do not all light at once.
	fly.blinkStart = now - rng:NextNumber(0, FADE_SECONDS * 2 + fly.glow + fly.dark)
	return fly
end

-- 0..1: how lit `fly` is at `now`.
local function brightness(fly: Firefly, now: number): number
	local cycle = FADE_SECONDS * 2 + fly.glow + fly.dark
	local t = now - fly.blinkStart
	if t >= cycle then
		fly.blinkStart = now
		rollBlink(fly)
		t = 0
	end
	if t < FADE_SECONDS then
		return smoothStep(t / FADE_SECONDS)
	elseif t < FADE_SECONDS + fly.glow then
		return 1
	elseif t < FADE_SECONDS * 2 + fly.glow then
		return 1 - smoothStep((t - FADE_SECONDS - fly.glow) / FADE_SECONDS)
	end
	return 0
end

-- Where `fly` is at `now`.
local function position(fly: Firefly, now: number, deltaTime: number): Vector3
	local t = now * fly.rate
	local offset = Vector3.new(
		math.noise(fly.seed, t, 0.5) * 2 * fly.radius,
		0,
		math.noise(fly.seed + 71.3, t, 0.5) * 2 * fly.radius
	)
	-- Low in its band mostly.
	local level = 0.35 + math.noise(fly.seed + 13.7, t * 1.3, 0.5) * 0.8

	if now >= fly.riseEnd and rng:NextNumber() < RISE_RATE * deltaTime then
		local angle = rng:NextNumber(0, 2 * math.pi)
		fly.riseStart = now
		fly.riseEnd = now + rng:NextNumber(RISE_MIN_SECONDS, RISE_MAX_SECONDS)
		fly.riseUp = RISE_UP * rng:NextNumber(0.6, 1)
		fly.riseSide = Vector3.new(math.cos(angle), 0, math.sin(angle)) * RISE_SIDE * rng:NextNumber(0.5, 1)
	end
	if now < fly.riseEnd then
		local p = (now - fly.riseStart) / (fly.riseEnd - fly.riseStart)
		local bump = 0.5 - 0.5 * math.cos(p * 2 * math.pi)
		level += fly.riseUp * bump
		offset += fly.riseSide * bump
	end

	if offset.Magnitude > fly.radius then
		offset = offset.Unit * fly.radius
	end
	local y = fly.low + (fly.high - fly.low) * math.clamp(level, 0, 1)
	return Vector3.new(fly.home.X + offset.X, y, fly.home.Z + offset.Z)
end

local function shuffle<T>(list: { T })
	for i = #list, 2, -1 do
		local j = rng:NextInteger(1, i)
		list[i], list[j] = list[j], list[i]
	end
end

-- Fireflies over the water's edge and the bank.
local function buildShore(parent: Instance, cap: number)
	local points = table.clone(SHORE_POINTS)
	shuffle(points)
	local made = 0
	for index = 1, math.min(SHORE_CLUSTERS, #points) do
		local point = points[index]
		for _ = 1, rng:NextInteger(CLUSTER_MIN, CLUSTER_MAX) do
			if made >= cap then
				return
			end
			local angle = rng:NextNumber(0, 2 * math.pi)
			local spread = CLUSTER_SPREAD * math.sqrt(rng:NextNumber())
			local x = point.X + math.cos(angle) * spread
			local z = point.Y + math.sin(angle) * spread
			local surface = surfaceAt(x, z, WATER_Y) or WATER_Y
			local radius = rng:NextNumber(SHORE_RADIUS_MIN, SHORE_RADIUS_MAX)
			table.insert(
				fireflies,
				build(Vector3.new(x, surface, z), surface + HOVER_LOW, surface + HOVER_HIGH, radius, parent)
			)
			made += 1
		end
	end
end

-- A point just outside one of `window`'s walls, at window height.
local function outsideWindow(window: BasePart): Vector3
	local cframe = window.CFrame
	local half = window.Size / 2
	-- One of the four side faces: across the part's X or its Z.
	local acrossX = rng:NextNumber() < 0.5
	local sign = if rng:NextNumber() < 0.5 then 1 else -1
	local out = (if acrossX then cframe.RightVector else cframe.LookVector) * Vector3.new(sign, 0, sign)
	local along = (if acrossX then cframe.LookVector else cframe.RightVector) * Vector3.new(1, 0, 1)
	local depth = if acrossX then half.X else half.Z
	local width = if acrossX then half.Z else half.X
	if out.Magnitude < 0.01 then
		out = Vector3.new(1, 0, 0)
	end
	out = out.Unit
	local y = cframe.Position.Y + rng:NextNumber(-0.4, 0.4) * half.Y
	local onFace = Vector3.new(cframe.Position.X, y, cframe.Position.Z)
		+ out * depth
		+ along * width * rng:NextNumber(-0.7, 0.7)
	-- Find the wall by a ray back in, and sit just off it.
	local from = onFace + out * 8
	local result = workspace:Raycast(from, -out * 16, rayParams)
	if result then
		local normal = Vector3.new(result.Normal.X, 0, result.Normal.Z)
		normal = if normal.Magnitude > 0.1 then normal.Unit else out
		return result.Position + normal * WINDOW_OUTSIDE
	end
	return onFace + out * WINDOW_OUTSIDE
end

-- Fireflies just outside a random few of the lit windows.
local function buildWindows(root: Instance, parent: Instance)
	local windows: { BasePart } = {}
	for _, descendant in root:GetDescendants() do
		if descendant:IsA("BasePart") and string.sub(descendant.Name, 1, #WINDOW_PREFIX) == WINDOW_PREFIX then
			table.insert(windows, descendant)
		end
	end
	if #windows == 0 then
		return
	end
	shuffle(windows)
	local made = 0
	for index = 1, math.max(1, math.floor(#windows * WINDOW_SHARE + 0.5)) do
		for _ = 1, rng:NextInteger(WINDOW_FLIES_MIN, WINDOW_FLIES_MAX) do
			if made >= WINDOW_CAP or #fireflies >= TOTAL_CAP then
				return
			end
			local home = outsideWindow(windows[index])
			table.insert(fireflies, build(home, home.Y - WINDOW_BELOW, home.Y + WINDOW_ABOVE, WINDOW_RADIUS, parent))
			made += 1
		end
	end
end

--[ Lifecycle ]--

function LobbyFireflyController.Start(_self: typeof(LobbyFireflyController))
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace
	filterHolder = holder
	refreshFilter()
	-- The player baseplates folder appears once a player joins (2026-12-21).
	workspace.ChildAdded:Connect(function(child)
		if child.Name == BASEPLATES_NAME then
			refreshFilter()
		end
	end)

	task.spawn(function()
		-- Let the map stream in before finding the surface.
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, 30)
		if ignore then
			ignore:WaitForChild("Map", 30)
		end
		task.wait(2)
		-- The map's invisible boundary walls are not ground (2026-12-20:
		-- one stands over the lake shore).
		local map = if ignore then ignore:FindFirstChild("Map") else nil
		local walls = if map then map:FindFirstChild("maphitbox", true) else nil
		filterWalls = walls
		refreshFilter()
		buildShore(holder, TOTAL_CAP - WINDOW_CAP)
		if ignore then
			buildWindows(ignore, holder)
		end
		if #fireflies == 0 then
			return
		end

		local parts: { BasePart } = {}
		local frames: { CFrame } = {}
		RunService.RenderStepped:Connect(function(deltaTime: number)
			local camera = workspace.CurrentCamera
			if not camera then
				return
			end
			local eye = camera.CFrame.Position
			local now = os.clock()
			local step = math.min(deltaTime, 0.1)
			table.clear(parts)
			table.clear(frames)
			for _, fly in fireflies do
				if (fly.home - eye).Magnitude > SLEEP_DISTANCE then
					if not fly.asleep then
						fly.asleep = true
						fly.written = 1
						setLit(fly, 1)
					end
					continue
				end
				fly.asleep = false
				local transparency = 1 - brightness(fly, now)
				if math.abs(transparency - fly.written) > MIN_CHANGE or (transparency == 1 and fly.written ~= 1) then
					fly.written = transparency
					setLit(fly, transparency)
				end
				-- Dark ones are not moved; their noise path is the same
				-- when they light again.
				local at = position(fly, now, step)
				if transparency < 1 then
					table.insert(parts, fly.part)
					table.insert(frames, CFrame.new(at))
				end
			end
			if #parts > 0 then
				workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
			end
		end)
	end)
end

return LobbyFireflyController
