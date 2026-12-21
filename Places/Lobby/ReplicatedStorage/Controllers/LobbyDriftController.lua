--!strict
--[[
	Module: LobbyDriftController.lua
	Description:
	Falling leaves and drifting flower petals in the town (2026-12-20), on
	this client only.

	  * LEAVES fall from the trees' canopies (found at start the way the
	    occlusion controller finds trees: the Map's Tree folder and the
	    town's Tree_* models under Buildings; the list below if none are
	    found). They start at the canopy's rim, just under or beside it,
	    and never far above the player, so they are seen from the start.
	  * PETALS swirl low round the flower patches and settle, and some rise
	    from a patch and ride the wind a few studs before they come down.

	Each drift is one flat, invisible part with its image as a decal on
	its top and bottom (both faces show), and moves like a thing in the
	wind:

	  * Wind: its centre is carried along the town's wind (WIND_DIRECTION),
	    at a speed that gusts slowly (math.noise), and sinks slowly, now
	    and then lifting for a moment.
	  * Orbit: it circles that centre (a tilted circle, its size wavering),
	    the circular wind flow.
	  * Gust loops: now and then it does one loop-the-loop, or a widening
	    spiral, like a wind line, and carries on.
	  * Tumble: it turns on a random axis; a leaf also rocks side to side
	    like a pendulum (a falling leaf's flutter).
	  * Landing: the ground under where it should land is found by a ray
	    at spawn, and checked again (a short ray every
	    GROUND_RECHECK_SECONDS) only once it is near it. It turns flat as
	    it comes down, lies a few seconds, fades out and goes back to the
	    pool.

	Cost: at most LEAF_CAP leaves and PETAL_CAP petals live, created once
	as needed and reused (no new parts after the pool is full); only
	sources within SPAWN_RADIUS of the camera's focus spawn; one
	BulkMoveTo a frame, and a resting drift is not moved. The parts are
	anchored, not collidable, queryable or touchable, and cast no shadow.
	A drift farther than SLEEP_DISTANCE from the focus (the character, or
	the camera's focus) goes straight back to the pool.
]]

--[ Roblox Services ]--

local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

--[ Constants ]--

local FOLDER_NAME = "LobbyDrift"
local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local MAP_NAME = "Map"
local BUILDINGS_NAME = "Buildings"
local TREES_NAME = "Tree"
-- The town's trees: Tree_* models, a Canopy_* part each (older trees
-- call theirs Leaves).
local TREE_PATTERN = "^Tree_"
local CANOPY_PREFIX = "Canopy"
local LEAVES_NAME = "Leaves"

-- Image ids, not decal ids: a decal's own id does not load as a texture.
-- The leaf (2026-12-20): an original green leaf drawn for the game and
-- uploaded to the group (decal 87263543955788). The first leaf picked
-- belonged to another creator and could not load here.
local LEAF_IMAGE = "rbxassetid://101099269427004"
-- If the leaf image will not load (2026-12-20: this place had no
-- permission for it), no leaves fall: no stand-in shapes.
-- The petal: the image behind decal 14437254534.
local PETAL_IMAGE = "rbxassetid://14437254504"
-- The petal image holds three petals; each petal shows only the big
-- top-left one, this box of the image (shares of its width and height,
-- measured from its alpha, 2026-12-20), by a Texture zoomed and offset to
-- it. PETAL_OFFSET_SIGN flips the offset's direction if Roblox counts it
-- the other way.
local PETAL_CROP_X0 = 0.095
local PETAL_CROP_Y0 = 0.033
local PETAL_CROP_X1 = 0.521
local PETAL_CROP_Y1 = 0.512
local PETAL_OFFSET_SIGN = -1

-- The town's wind (the wind lines blow this way), and its speed (studs
-- a second): BASE, give or take GUST, wandering at GUST_RATE.
local WIND_DIRECTION = Vector3.new(1, 0, 0.35).Unit
local WIND_SPEED_BASE = 2.25
local WIND_SPEED_GUST = 0.75
local GUST_RATE = 0.12

-- The most alive at once, and how many spawn a second (near the camera).
local LEAF_CAP = 40
local PETAL_CAP = 35
local LEAF_RATE = 3
local PETAL_RATE = 3
-- Only sources this close to the focus spawn (studs, flat).
local SPAWN_RADIUS = 110
-- A drift this far from the focus goes back to the pool (studs). From
-- the focus, not the camera: the camera sits ~62 studs back, so a far
-- source in view would be culled as it spawned.
local SLEEP_DISTANCE = 160
-- Nothing spawns higher than this above the focus (off the screen).
local SPAWN_MAX_ABOVE_FOCUS = 14
-- How often the nearby sources and the ray filter are refreshed (s), and
-- the tree list rescanned (as the map streams in).
local SOURCE_REFRESH_SECONDS = 0.5
local FILTER_REFRESH_SECONDS = 2
local TREE_RESCAN_SECONDS = 15

-- Size (studs square) and thickness.
-- 2026-12-20: bigger (were 0.5-0.8 and 0.35-0.5), which were too small
-- to see from the camera's distance.
local LEAF_SIZE_MIN = 1.1
local LEAF_SIZE_MAX = 1.6
local PETAL_SIZE_MIN = 0.7
local PETAL_SIZE_MAX = 1
local THICKNESS = 0.04
-- Decal tints (a multiply on the image), picked per drift.
local LEAF_TINTS: { Color3 } = {
	Color3.fromRGB(255, 255, 255),
	Color3.fromRGB(255, 245, 215),
	Color3.fromRGB(235, 255, 225),
	Color3.fromRGB(255, 225, 190),
}
local PETAL_TINTS: { Color3 } = {
	Color3.fromRGB(255, 255, 255),
	Color3.fromRGB(255, 235, 245),
	Color3.fromRGB(255, 215, 235),
}

-- Leaves start at the canopy's rim: this share of its radius out from
-- the middle, and from RIM_BELOW studs under the canopy's bottom to
-- RIM_ABOVE studs up its side.
local RIM_MIN = 0.7
local RIM_MAX = 1.05
local RIM_BELOW = 2
local RIM_ABOVE = 4
-- A tree with no canopy part: its top share is the canopy.
local TREE_CANOPY_SHARE = 0.6
-- A listed tree's canopy height, per stud of radius.
local FALLBACK_HEIGHT_PER_RADIUS = 1.5
-- Ground height when a ray finds none.
local GROUND_FALLBACK_Y = 28

-- Leaves: sink speed (studs a second), wind share, orbit, tumble, flutter.
local LEAF_FALL_MIN = 0.7
local LEAF_FALL_MAX = 1.4
local LEAF_WIND_MIN = 0.85
local LEAF_WIND_MAX = 1.15
local LEAF_ORBIT_MIN = 0.4
local LEAF_ORBIT_MAX = 2
local LEAF_SPIN_MIN = 0.4
local LEAF_SPIN_MAX = 1.4
-- The pendulum: sway (studs side to side), rate (rad/s), tilt (radians).
local LEAF_SWAY_MIN = 0.5
local LEAF_SWAY_MAX = 1.1
local LEAF_SWAY_RATE_MIN = 2.2
local LEAF_SWAY_RATE_MAX = 3.6
local LEAF_ROCK = 0.9

-- Petals: as leaves. A swirling petal stays near its patch (a small wind
-- share); a rising one (PETAL_RISE_CHANCE) lifts first, then rides the
-- wind.
local PETAL_FALL_MIN = 0.3
local PETAL_FALL_MAX = 0.6
local PETAL_SWIRL_WIND_MIN = 0.25
local PETAL_SWIRL_WIND_MAX = 0.5
local PETAL_RISE_WIND_MIN = 0.9
local PETAL_RISE_WIND_MAX = 1.2
local PETAL_ORBIT_MIN = 1
local PETAL_ORBIT_MAX = 2
local PETAL_SPIN_MIN = 1.5
local PETAL_SPIN_MAX = 4
local PETAL_SWAY = 0.2
local PETAL_SWAY_RATE = 3
local PETAL_ROCK = 0.35
local PETAL_START_MIN = 1
local PETAL_START_MAX = 4
local PETAL_RISE_CHANCE = 0.35
local PETAL_RISE_SPEED_MIN = 1.2
local PETAL_RISE_SPEED_MAX = 2
local PETAL_RISE_SECONDS_MIN = 1
local PETAL_RISE_SECONDS_MAX = 2

-- Orbit speed (rad/s, either way round), its tilt off flat (radians),
-- and how much its size wavers (share).
local ORBIT_SPEED_MIN = 1.2
local ORBIT_SPEED_MAX = 3
local ORBIT_TILT = 0.7
local ORBIT_WAVER = 0.3
-- The brief lifts: sink speed wavers by up to this (studs a second);
-- past the sink speed, it rises for a moment.
local LIFT_SIZE = 0.8
local LIFT_RATE = 0.5

-- Gust loops: the chance a second, not below LOOP_MIN_HEIGHT above the
-- ground; half are a loop-the-loop (radius, length), half a widening
-- spiral (growth share, lift, length).
local LOOP_CHANCE = 0.07
local LOOP_MIN_HEIGHT = 3
local LOOP_RADIUS_MIN = 0.8
local LOOP_RADIUS_MAX = 1.8
local LOOP_SECONDS_MIN = 1.2
local LOOP_SECONDS_MAX = 2
local SPIRAL_GROWTH = 1.6
local SPIRAL_LIFT = 1.2
local SPIRAL_SECONDS_MIN = 1.5
local SPIRAL_SECONDS_MAX = 2.5

-- Landing: it turns flat over the last SETTLE_HEIGHT studs, lies
-- REST_MIN..MAX seconds, then fades over FADE_OUT_SECONDS. It fades in
-- over FADE_IN_SECONDS, and gives up after MAX_FLIGHT_SECONDS aloft.
local SETTLE_HEIGHT = 0.7
local LIE_LIFT = 0.03
local REST_MIN = 3
local REST_MAX = 6
local FADE_OUT_SECONDS = 1
local FADE_IN_SECONDS = 0.5
local MAX_FLIGHT_SECONDS = 30
-- The ground is checked again only within this height of it, this
-- often (s), with a short ray.
local GROUND_RECHECK_HEIGHT = 2.5
local GROUND_RECHECK_SECONDS = 0.35
local SPAWN_RAY_LENGTH = 200

-- The town's trees: canopy top (x, top y, z) and radius. Only used if
-- none are found in the map.
local FALLBACK_TREES: { { number } } = {
	{ 454, 56, -12, 8 },
	{ 497, 145, -10, 31 },
	{ 474, 56, -33, 8 },
	{ 478, 68, 12, 11 },
	{ 376, 105, -142, 20 },
	{ 486, 111, -26, 22 },
	{ 619, 72, -62, 13 },
	{ 625, 66, -286, 8 },
	{ 461, 65, -64, 11 },
	{ 477, 106, -40, 21 },
	{ 541, 57, -167, 8 },
	{ 467, 87, -86, 16 },
	{ 645, 108, -54, 22 },
	{ 497, 49, -223, 7 },
	{ 636, 90, -268, 16 },
	{ 432, 62, -141, 11 },
	{ 616, 68, -260, 11 },
	{ 385, 143, 42, 29 },
	{ 688, 72, -160, 13 },
	{ 514, 71, -23, 9 },
	{ 631, 106, -2, 21 },
	{ 689, 72, -99, 13 },
	{ 404, 58, -90, 9 },
	{ 561, 66, -35, 11 },
	{ 544, 75, -28, 14 },
	{ 663, 51, -105, 8 },
	{ 422, 106, 43, 21 },
	{ 538, 130, -307, 30 },
	{ 562, 81, 1, 12 },
	{ 632, 86, -170, 18 },
}

-- The flower patches (centre, radius), as the butterflies'.
local FLOWER_PATCHES: { { number } } = {
	{ 543, 30, -101, 9 },
	{ 497, 30, -127, 8 },
	{ 441, 32, -71, 7 },
	{ 392, 32, -112, 10 },
	{ 605, 28, -90, 6 },
	{ 578, 29, -156, 6 },
	{ 556, 23, -258, 12 },
}

-- Petals also rise from every flower in the map (2026-12-20: the list
-- above alone left most flowers bare): the flower-clump meshes (by their
-- texture) and the flower pots' flower parts (by name).
local FLOWER_CLUMP_TEXTURE = "rbxassetid://118996203321389"
local FLOWER_PART_PATTERN = "Mi_Flower"
local FLOWER_WEIGHT = 4

-- Drift states.
local FLYING = 1
local RESTING = 2
local FADING = 3
local PARKED = 4

--[ Types ]--

type Source = {
	-- Canopy top's middle (trees) or the patch's centre (flowers).
	center: Vector3,
	radius: number,
	-- Canopy height (trees).
	height: number,
	weight: number,
	-- A patch's ground height, found on first use.
	ground: number?,
}

type Drift = {
	part: BasePart,
	decals: { Decal },
	isLeaf: boolean,
	state: number,
	born: number,
	stateUntil: number,
	transparency: number,
	moved: boolean,
	center: Vector3,
	ground: number,
	normal: Vector3,
	nextGroundCheck: number,
	fall: number,
	wind: number,
	seed: number,
	riseSpeed: number,
	riseUntil: number,
	orbitRadius: number,
	orbitAngle: number,
	orbitSpeed: number,
	orbitA: Vector3,
	orbitB: Vector3,
	swaySize: number,
	swayRate: number,
	swayAxis: Vector3,
	rockAxis: Vector3,
	rock: number,
	tumbleAxis: Vector3,
	tumbleSpeed: number,
	yaw: number,
	restYaw: number,
	-- Gust loop: 0 none, 1 loop-the-loop, 2 spiral.
	loopKind: number,
	loopStart: number,
	loopSeconds: number,
	loopSize: number,
	position: Vector3,
	rotation: CFrame,
}

--[ Controller ]--

local LobbyDriftController = {
	Name = "LobbyDriftController",
}

local rng = Random.new()
local folder: Folder? = nil
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
local BASEPLATES_NAME = "PlayerBaseplates"

local treesFolder: Instance? = nil
local buildingsFolder: Instance? = nil
local treeInstances: { Instance } = {}
local treeSources: { Source } = {}
local patchSources: { Source } = {}
local nearTrees: { Source } = {}
local nearPatches: { Source } = {}
local nearTreeWeight = 0
local nearPatchWeight = 0

local liveLeaves: { Drift } = {}
local livePetals: { Drift } = {}
local freeLeaves: { Drift } = {}
local freePetals: { Drift } = {}
local leafCount = 0
local petalCount = 0

local UP = Vector3.yAxis
local SIDE = Vector3.new(-WIND_DIRECTION.Z, 0, WIND_DIRECTION.X)

--[ Helpers ]--

local function isTree(instance: Instance): boolean
	return instance:IsA("Model") and string.match(instance.Name, TREE_PATTERN) ~= nil
end

local function isCanopy(part: BasePart): boolean
	return part.Name == LEAVES_NAME or string.sub(part.Name, 1, #CANOPY_PREFIX) == CANOPY_PREFIX
end

-- A part's world box (min, max).
local function partBox(part: BasePart): (Vector3, Vector3)
	local cf = part.CFrame
	local half = part.Size / 2
	local r, u, l = cf.RightVector, cf.UpVector, cf.LookVector
	local extent = Vector3.new(
		math.abs(r.X) * half.X + math.abs(u.X) * half.Y + math.abs(l.X) * half.Z,
		math.abs(r.Y) * half.X + math.abs(u.Y) * half.Y + math.abs(l.Y) * half.Z,
		math.abs(r.Z) * half.X + math.abs(u.Z) * half.Y + math.abs(l.Z) * half.Z
	)
	return cf.Position - extent, cf.Position + extent
end

-- A tree source from a canopy box; its canopy is the top `share` of it.
local function sourceFromBox(low: Vector3, high: Vector3, share: number): Source
	local size = high - low
	local radius = math.max(size.X, size.Z) / 2
	return {
		center = Vector3.new((low.X + high.X) / 2, high.Y, (low.Z + high.Z) / 2),
		radius = radius,
		height = math.max(1, size.Y * share),
		weight = math.clamp(radius, 4, 15),
	}
end

local function treeSource(tree: Instance): Source?
	if tree:IsA("BasePart") then
		local low, high = partBox(tree)
		return sourceFromBox(low, high, TREE_CANOPY_SHARE)
	end
	if not tree:IsA("Model") then
		return nil
	end
	local low: Vector3? = nil
	local high: Vector3? = nil
	for _, descendant in tree:GetDescendants() do
		if descendant:IsA("BasePart") and isCanopy(descendant) then
			local a, b = partBox(descendant)
			low = if low then low:Min(a) else a
			high = if high then high:Max(b) else b
		end
	end
	if low and high then
		return sourceFromBox(low, high, 1)
	end
	local cf, size = tree:GetBoundingBox()
	if size.Magnitude < 1 then
		return nil
	end
	return sourceFromBox(cf.Position - size / 2, cf.Position + size / 2, TREE_CANOPY_SHARE)
end

-- Every tree: the Tree folder's children, and Tree_* models under
-- Buildings (not looking inside a tree).
local function scanTrees()
	local list: { Instance } = {}
	if treesFolder then
		for _, tree in treesFolder:GetChildren() do
			table.insert(list, tree)
		end
	end
	local function walk(parent: Instance)
		for _, child in parent:GetChildren() do
			if isTree(child) then
				table.insert(list, child)
			elseif not child:IsA("BasePart") then
				walk(child)
			end
		end
	end
	if buildingsFolder then
		walk(buildingsFolder)
	end
	local sources: { Source } = {}
	for _, tree in list do
		local source = treeSource(tree)
		if source then
			table.insert(sources, source)
		end
	end
	if #sources == 0 then
		for _, entry in FALLBACK_TREES do
			local top, radius = entry[2], entry[4]
			table.insert(sources, {
				center = Vector3.new(entry[1], top, entry[3]),
				radius = radius,
				height = math.max(2, math.min(radius * FALLBACK_HEIGHT_PER_RADIUS, top - GROUND_FALLBACK_Y)),
				weight = math.clamp(radius, 4, 15),
			})
		end
	end
	treeInstances = list
	treeSources = sources
end

-- The map's invisible boundary walls (Map...maphitbox), skipped by rays
-- (2026-12-20: one stands over the lake shore and blocked them). Looked
-- up once, and again at most every MAP_WALLS_RETRY seconds if missing.
local MAP_WALLS_NAME = "maphitbox"
local MAP_WALLS_RETRY = 10
local mapWalls: Instance? = nil
local mapWallsSearched = -math.huge
local function findMapWalls(): Instance?
	if mapWalls and mapWalls.Parent then
		return mapWalls
	end
	if os.clock() - mapWallsSearched < MAP_WALLS_RETRY then
		return nil
	end
	mapWallsSearched = os.clock()
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local map = if ignore then ignore:FindFirstChild("Map") else nil
	mapWalls = if map then map:FindFirstChild(MAP_WALLS_NAME, true) else nil
	return mapWalls
end

local function refreshFilter()
	local holder = folder
	if not holder then
		return
	end
	local filter: { Instance } = { holder }
	for _, tree in treeInstances do
		table.insert(filter, tree)
	end
	for _, player in Players:GetPlayers() do
		local character = player.Character
		if character then
			table.insert(filter, character)
		end
	end
	local walls = findMapWalls()
	if walls then
		table.insert(filter, walls)
	end
	-- The per-player invisible baseplates (IgnoreListService's mouse
	-- plates, ~130 studs wide at the player's feet) are not ground
	-- (2026-12-21). Made after join, so looked up on every refresh
	-- (every FILTER_REFRESH_SECONDS).
	local plates = workspace:FindFirstChild(BASEPLATES_NAME)
	if plates then
		table.insert(filter, plates)
	end
	rayParams.FilterDescendantsInstances = filter
end

-- The sources near `focus` (flat distance), and their total weight.
local function nearby(sources: { Source }, focus: Vector3, out: { Source }): number
	table.clear(out)
	local total = 0
	for _, source in sources do
		local dx, dz = source.center.X - focus.X, source.center.Z - focus.Z
		local reach = SPAWN_RADIUS + source.radius
		if dx * dx + dz * dz <= reach * reach then
			table.insert(out, source)
			total += source.weight
		end
	end
	return total
end

local function pick(sources: { Source }, total: number): Source?
	local roll = rng:NextNumber() * total
	for _, source in sources do
		roll -= source.weight
		if roll <= 0 then
			return source
		end
	end
	return sources[#sources]
end

-- The ground under (x, z) from `fromY` down: its height and normal.
local function groundAt(x: number, z: number, fromY: number, length: number): (number?, Vector3)
	local result = workspace:Raycast(Vector3.new(x, fromY, z), Vector3.new(0, -length, 0), rayParams)
	if result then
		return result.Position.Y, result.Normal
	end
	return nil, UP
end

-- The turn that takes straight up to `normal` (lying on a slope).
local function tiltTo(normal: Vector3): CFrame
	local axis = UP:Cross(normal)
	if axis.Magnitude < 0.01 then
		return CFrame.identity
	end
	return CFrame.fromAxisAngle(axis.Unit, math.acos(math.clamp(UP:Dot(normal), -1, 1)))
end

-- Whether the leaf image failed to load (then no leaves spawn).
local leafImageMissing = false

local function setTransparency(drift: Drift, value: number)
	if math.abs(drift.transparency - value) < 0.01 then
		return
	end
	drift.transparency = value
	for _, decal in drift.decals do
		decal.Transparency = value
	end
end

local function newDrift(isLeaf: boolean, parent: Instance): Drift
	local size = if isLeaf
		then rng:NextNumber(LEAF_SIZE_MIN, LEAF_SIZE_MAX)
		else rng:NextNumber(PETAL_SIZE_MIN, PETAL_SIZE_MAX)
	local cropWidth = PETAL_CROP_X1 - PETAL_CROP_X0
	local cropHeight = PETAL_CROP_Y1 - PETAL_CROP_Y0
	-- A petal's part has the cropped box's shape.
	local depth = if isLeaf then size else size * cropHeight / cropWidth
	local part = Instance.new("Part")
	part.Name = if isLeaf then "Leaf" else "Petal"
	part.Size = Vector3.new(size, THICKNESS, depth)
	part.Transparency = 1
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Massless = true
	local decals: { Decal } = {}
	for _, face in { Enum.NormalId.Top, Enum.NormalId.Bottom } do
		local decal: Decal
		if isLeaf then
			decal = Instance.new("Decal")
			decal.Texture = LEAF_IMAGE
		else
			-- One tile is the whole image, scaled so the crop box fills
			-- the part, and shifted to the box.
			local texture = Instance.new("Texture")
			texture.Texture = PETAL_IMAGE
			local tileU = size / cropWidth
			local tileV = depth / cropHeight
			texture.StudsPerTileU = tileU
			texture.StudsPerTileV = tileV
			texture.OffsetStudsU = PETAL_OFFSET_SIGN * PETAL_CROP_X0 * tileU
			texture.OffsetStudsV = PETAL_OFFSET_SIGN * PETAL_CROP_Y0 * tileV
			decal = texture
		end
		decal.Face = face
		decal.Transparency = 1
		decal.Parent = part
		table.insert(decals, decal)
	end
	part.Parent = parent
	return {
		part = part,
		decals = decals,
		isLeaf = isLeaf,
		state = PARKED,
		born = 0,
		stateUntil = 0,
		transparency = 1,
		moved = false,
		center = Vector3.zero,
		ground = GROUND_FALLBACK_Y,
		normal = UP,
		nextGroundCheck = 0,
		fall = 1,
		wind = 1,
		seed = 0,
		riseSpeed = 0,
		riseUntil = 0,
		orbitRadius = 1,
		orbitAngle = 0,
		orbitSpeed = 1,
		orbitA = WIND_DIRECTION,
		orbitB = SIDE,
		swaySize = 0,
		swayRate = 1,
		swayAxis = SIDE,
		rockAxis = WIND_DIRECTION,
		rock = 0,
		tumbleAxis = UP,
		tumbleSpeed = 0,
		yaw = 0,
		restYaw = 0,
		loopKind = 0,
		loopStart = 0,
		loopSeconds = 1,
		loopSize = 0,
		position = Vector3.zero,
		rotation = CFrame.identity,
	}
end

-- A drift from the pool (made if the pool is short), or nil at the cap.
local function takeDrift(isLeaf: boolean): Drift?
	local holder = folder
	if not holder then
		return nil
	end
	local free = if isLeaf then freeLeaves else freePetals
	local drift = table.remove(free)
	if drift then
		return drift
	end
	if isLeaf then
		if leafCount >= LEAF_CAP then
			return nil
		end
		leafCount += 1
	else
		if petalCount >= PETAL_CAP then
			return nil
		end
		petalCount += 1
	end
	return newDrift(isLeaf, holder)
end

local function randomUnit(): Vector3
	local v = Vector3.new(rng:NextNumber(-1, 1), rng:NextNumber(-1, 1), rng:NextNumber(-1, 1))
	return if v.Magnitude > 0.05 then v.Unit else UP
end

-- Sets up `drift`'s flight from `start`, landing near `ground`.
local function launch(drift: Drift, start: Vector3, ground: number, normal: Vector3, now: number)
	local tilt = rng:NextNumber(-ORBIT_TILT, ORBIT_TILT)
	local turn = rng:NextNumber(0, 2 * math.pi)
	local a = WIND_DIRECTION * math.cos(turn) + SIDE * math.sin(turn)
	local b = UP:Cross(a)
	drift.orbitA = a
	drift.orbitB = b * math.cos(tilt) + UP * math.sin(tilt)
	drift.orbitAngle = rng:NextNumber(0, 2 * math.pi)
	drift.orbitSpeed = rng:NextNumber(ORBIT_SPEED_MIN, ORBIT_SPEED_MAX) * (if rng:NextNumber() < 0.5 then -1 else 1)
	drift.seed = rng:NextNumber(0, 1000)
	drift.state = FLYING
	drift.born = now
	drift.moved = false
	drift.ground = ground
	drift.normal = normal
	drift.nextGroundCheck = 0
	drift.loopKind = 0
	drift.yaw = rng:NextNumber(0, 2 * math.pi)
	drift.restYaw = rng:NextNumber(0, 2 * math.pi)
	drift.tumbleAxis = randomUnit()
	local sway = if rng:NextNumber() < 0.5 then SIDE else -SIDE
	drift.swayAxis = sway
	drift.rockAxis = sway:Cross(UP)
	-- The centre starts so that the drift itself is at `start`.
	drift.center = start
		- (drift.orbitA * math.cos(drift.orbitAngle) + drift.orbitB * math.sin(drift.orbitAngle))
			* drift.orbitRadius
	drift.position = start
	drift.rotation = CFrame.identity
	local tints = if drift.isLeaf then LEAF_TINTS else PETAL_TINTS
	local tint = tints[rng:NextInteger(1, #tints)]
	for _, decal in drift.decals do
		decal.Color3 = tint
	end
	setTransparency(drift, 1)
end

local function spawnLeaf(focus: Vector3, now: number)
	if leafImageMissing then
		return
	end
	local source = pick(nearTrees, nearTreeWeight)
	if not source then
		return
	end
	local drift = takeDrift(true)
	if not drift then
		return
	end
	-- 2026-12-20 fix: a leaf started inside the canopy was hidden by the
	-- leaves above it (the camera looks down) and rarely got out before
	-- MAX_FLIGHT_SECONDS. Now it starts at the canopy's rim, from just
	-- under the canopy to a little way up its side, and never far above
	-- the player, so it is in the open from the start.
	local angle = rng:NextNumber(0, 2 * math.pi)
	local distance = source.radius * rng:NextNumber(RIM_MIN, RIM_MAX)
	local bottom = source.center.Y - source.height
	local y = bottom + rng:NextNumber(-RIM_BELOW, RIM_ABOVE)
	y = math.max(math.min(y, focus.Y + SPAWN_MAX_ABOVE_FOCUS), GROUND_FALLBACK_Y + 3)
	local start =
		Vector3.new(source.center.X + math.cos(angle) * distance, y, source.center.Z + math.sin(angle) * distance)
	drift.fall = rng:NextNumber(LEAF_FALL_MIN, LEAF_FALL_MAX)
	drift.wind = rng:NextNumber(LEAF_WIND_MIN, LEAF_WIND_MAX)
	drift.orbitRadius = rng:NextNumber(LEAF_ORBIT_MIN, LEAF_ORBIT_MAX)
	drift.tumbleSpeed = rng:NextNumber(LEAF_SPIN_MIN, LEAF_SPIN_MAX)
	drift.swaySize = rng:NextNumber(LEAF_SWAY_MIN, LEAF_SWAY_MAX)
	drift.swayRate = rng:NextNumber(LEAF_SWAY_RATE_MIN, LEAF_SWAY_RATE_MAX)
	drift.rock = LEAF_ROCK
	drift.riseSpeed = 0
	drift.riseUntil = 0
	-- One ray, under where it should land.
	local fallTime = math.max(0, start.Y - GROUND_FALLBACK_Y) / drift.fall
	local land = start + WIND_DIRECTION * (WIND_SPEED_BASE * drift.wind * fallTime)
	local ground, normal = groundAt(land.X, land.Z, start.Y, SPAWN_RAY_LENGTH)
	launch(drift, start, ground or GROUND_FALLBACK_Y, normal, now)
	table.insert(liveLeaves, drift)
end

local function spawnPetal(now: number)
	local source = pick(nearPatches, nearPatchWeight)
	if not source then
		return
	end
	local drift = takeDrift(false)
	if not drift then
		return
	end
	local ground = source.ground
	local normal = UP
	if not ground then
		local found, foundNormal = groundAt(source.center.X, source.center.Z, source.center.Y + 40, 120)
		ground = found or source.center.Y
		normal = foundNormal
		source.ground = ground
	end
	local groundY: number = ground or source.center.Y
	local angle = rng:NextNumber(0, 2 * math.pi)
	local distance = source.radius * math.sqrt(rng:NextNumber())
	local start = Vector3.new(
		source.center.X + math.cos(angle) * distance,
		groundY + rng:NextNumber(PETAL_START_MIN, PETAL_START_MAX),
		source.center.Z + math.sin(angle) * distance
	)
	local rising = rng:NextNumber() < PETAL_RISE_CHANCE
	drift.fall = rng:NextNumber(PETAL_FALL_MIN, PETAL_FALL_MAX)
	drift.wind = if rising
		then rng:NextNumber(PETAL_RISE_WIND_MIN, PETAL_RISE_WIND_MAX)
		else rng:NextNumber(PETAL_SWIRL_WIND_MIN, PETAL_SWIRL_WIND_MAX)
	drift.orbitRadius = rng:NextNumber(PETAL_ORBIT_MIN, PETAL_ORBIT_MAX) * (if rising then 0.6 else 1)
	drift.tumbleSpeed = rng:NextNumber(PETAL_SPIN_MIN, PETAL_SPIN_MAX)
	drift.swaySize = PETAL_SWAY
	drift.swayRate = PETAL_SWAY_RATE * rng:NextNumber(0.8, 1.2)
	drift.rock = PETAL_ROCK
	drift.riseSpeed = if rising then rng:NextNumber(PETAL_RISE_SPEED_MIN, PETAL_RISE_SPEED_MAX) else 0
	drift.riseUntil = if rising then rng:NextNumber(PETAL_RISE_SECONDS_MIN, PETAL_RISE_SECONDS_MAX) else 0
	launch(drift, start, groundY, normal, now)
	table.insert(livePetals, drift)
end

-- Parks `drift` (invisible where it is) back in its pool.
local function park(drift: Drift)
	drift.state = PARKED
	setTransparency(drift, 1)
	table.insert(if drift.isLeaf then freeLeaves else freePetals, drift)
end

-- The gust's wind speed now (studs a second).
local function windSpeed(now: number): number
	return WIND_SPEED_BASE + WIND_SPEED_GUST * math.clamp(math.noise(now * GUST_RATE, 3.7, 0.5) * 2, -1, 1)
end

-- Moves a flying (or fading aloft) drift on, to its new position and
-- rotation; on reaching the ground it lies down (RESTING).
local function fly(drift: Drift, now: number, dt: number, wind: number)
	local age = now - drift.born
	local seed = drift.seed

	-- The centre: wind, sinking, brief lifts, a petal's rise.
	local lift = LIFT_SIZE * math.clamp(math.noise(age * LIFT_RATE, seed, 0.5) * 2, -1, 1)
	local vy = -drift.fall + lift
	if age < drift.riseUntil then
		vy += drift.riseSpeed * (1 - age / drift.riseUntil)
	end
	drift.center += WIND_DIRECTION * (wind * drift.wind * dt) + UP * (vy * dt)

	-- The orbit, and a gust loop now and then.
	local radius = drift.orbitRadius * (1 + ORBIT_WAVER * math.clamp(math.noise(seed, age * 0.4, 0.5) * 2, -1, 1))
	local spin = 1
	local loopOffset = Vector3.zero
	if drift.loopKind ~= 0 then
		local p = (now - drift.loopStart) / drift.loopSeconds
		if p >= 1 then
			drift.loopKind = 0
		else
			local eased = p * p * (3 - 2 * p)
			local swell = math.sin(math.pi * p)
			if drift.loopKind == 1 then
				local theta = 2 * math.pi * eased
				loopOffset = WIND_DIRECTION * (math.sin(theta) * drift.loopSize)
					+ UP * ((1 - math.cos(theta)) * drift.loopSize)
			else
				radius *= 1 + SPIRAL_GROWTH * swell
				spin = 1 + 1.5 * swell
				loopOffset = UP * (SPIRAL_LIFT * swell)
			end
		end
	elseif age > 0.8 and drift.center.Y - drift.ground > LOOP_MIN_HEIGHT and rng:NextNumber() < LOOP_CHANCE * dt then
		drift.loopStart = now
		if rng:NextNumber() < 0.5 then
			drift.loopKind = 1
			drift.loopSeconds = rng:NextNumber(LOOP_SECONDS_MIN, LOOP_SECONDS_MAX)
			drift.loopSize = rng:NextNumber(LOOP_RADIUS_MIN, LOOP_RADIUS_MAX)
		else
			drift.loopKind = 2
			drift.loopSeconds = rng:NextNumber(SPIRAL_SECONDS_MIN, SPIRAL_SECONDS_MAX)
		end
	end
	drift.orbitAngle += drift.orbitSpeed * spin * dt
	local orbit = (drift.orbitA * math.cos(drift.orbitAngle) + drift.orbitB * math.sin(drift.orbitAngle)) * radius

	-- The pendulum: side to side, a little higher at each end.
	local swing = math.sin(age * drift.swayRate + seed)
	local sway = drift.swayAxis * (swing * drift.swaySize) + UP * (swing * swing * drift.swaySize * 0.3)

	local position = drift.center + orbit + loopOffset + sway

	-- Near the ground, check it again now and then (a short ray).
	local height = position.Y - drift.ground
	if height < GROUND_RECHECK_HEIGHT and now >= drift.nextGroundCheck then
		drift.nextGroundCheck = now + GROUND_RECHECK_SECONDS
		local ground, normal = groundAt(position.X, position.Z, position.Y + 3, GROUND_RECHECK_HEIGHT + 6)
		if not ground then
			ground, normal = groundAt(position.X, position.Z, position.Y, SPAWN_RAY_LENGTH)
		end
		if ground then
			drift.ground = ground
			drift.normal = normal
			height = position.Y - ground
		end
	end

	local flight = CFrame.fromAxisAngle(drift.rockAxis, swing * drift.rock)
		* CFrame.Angles(0, drift.yaw, 0)
		* CFrame.fromAxisAngle(drift.tumbleAxis, age * drift.tumbleSpeed)
	local flat = tiltTo(drift.normal) * CFrame.Angles(0, drift.restYaw, 0)

	if height <= LIE_LIFT then
		drift.position = Vector3.new(position.X, drift.ground + LIE_LIFT + THICKNESS / 2, position.Z)
		drift.rotation = flat
		drift.state = RESTING
		drift.stateUntil = now + rng:NextNumber(REST_MIN, REST_MAX)
		return
	end
	local settle = math.clamp(1 - height / SETTLE_HEIGHT, 0, 1)
	drift.position = position
	drift.rotation = if settle > 0 then flight:Lerp(flat, settle) else flight
	setTransparency(drift, 1 - math.min(1, age / FADE_IN_SECONDS))
	if drift.state == FLYING and age > MAX_FLIGHT_SECONDS then
		drift.state = FADING
		drift.stateUntil = now + FADE_OUT_SECONDS
	end
end

-- Updates one live list; appends what moves to `parts` / `frames`.
local function step(
	live: { Drift },
	now: number,
	dt: number,
	wind: number,
	focus: Vector3,
	parts: { BasePart },
	frames: { CFrame }
)
	local i = 1
	while i <= #live do
		local drift = live[i]
		local done = false
		if (drift.position - focus).Magnitude > SLEEP_DISTANCE then
			done = true
		elseif drift.state == FLYING then
			fly(drift, now, dt, wind)
			table.insert(parts, drift.part)
			table.insert(frames, CFrame.new(drift.position) * drift.rotation)
		elseif drift.state == RESTING then
			if not drift.moved then
				-- Landed this frame: moved once, then left lying.
				drift.moved = true
				setTransparency(drift, 0)
				table.insert(parts, drift.part)
				table.insert(frames, CFrame.new(drift.position) * drift.rotation)
			end
			if now >= drift.stateUntil then
				drift.state = FADING
				drift.stateUntil = now + FADE_OUT_SECONDS
			end
		elseif drift.state == FADING then
			local left = (drift.stateUntil - now) / FADE_OUT_SECONDS
			setTransparency(drift, 1 - math.clamp(left, 0, 1))
			if left <= 0 then
				done = true
			elseif not drift.moved then
				-- Fading aloft (it flew too long): keep it drifting.
				local fadeEnd = drift.stateUntil
				fly(drift, now, dt, wind)
				-- Touched down mid-fade: it lies there from now on.
				drift.moved = drift.state == RESTING
				drift.state = FADING
				drift.stateUntil = fadeEnd
				setTransparency(drift, 1 - math.clamp(left, 0, 1))
				table.insert(parts, drift.part)
				table.insert(frames, CFrame.new(drift.position) * drift.rotation)
			end
		end
		if done then
			park(drift)
			live[i] = live[#live]
			live[#live] = nil
		else
			i += 1
		end
	end
end

--[ Lifecycle ]--

function LobbyDriftController.Start(_self: typeof(LobbyDriftController))
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace
	folder = holder

	for _, entry in FLOWER_PATCHES do
		table.insert(patchSources, {
			center = Vector3.new(entry[1], entry[2], entry[3]),
			radius = entry[4],
			height = 0,
			weight = entry[4],
		})
	end

	task.spawn(function()
		-- Let the map stream in before finding trees and ground.
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, 30)
		local map = if ignore then ignore:WaitForChild(MAP_NAME, 30) else nil
		task.wait(2)
		-- Check the leaf image loads before any leaf is made.
		pcall(function()
			-- Preloaded through a Decal: a bare image id string reports
			-- Failure even when the image loads.
			local probe = Instance.new("Decal")
			probe.Texture = LEAF_IMAGE
			ContentProvider:PreloadAsync({ probe }, function(_: string, status: Enum.AssetFetchStatus)
				if status ~= Enum.AssetFetchStatus.Success then
					leafImageMissing = true
				end
			end)
		end)
		if map then
			buildingsFolder = map:FindFirstChild(BUILDINGS_NAME)
			treesFolder = map:FindFirstChild(TREES_NAME)
		end
		scanTrees()
		refreshFilter()
		if map then
			for _, part in map:GetDescendants() do
				if
					part:IsA("MeshPart")
					and (part.TextureID == FLOWER_CLUMP_TEXTURE or string.find(part.Name, FLOWER_PART_PATTERN, 1, true))
				then
					table.insert(patchSources, {
						center = part.Position,
						radius = math.max(part.Size.X, part.Size.Z) / 2 + 1,
						height = 0,
						weight = FLOWER_WEIGHT,
					})
				end
			end
		end

		local parts: { BasePart } = {}
		local frames: { CFrame } = {}
		local localPlayer = Players.LocalPlayer
		local root: BasePart? = nil
		local nextSources = 0
		local nextFilter = 0
		local nextScan = os.clock() + TREE_RESCAN_SECONDS
		local leafDue = 0
		local petalDue = 0
		RunService.RenderStepped:Connect(function(deltaTime: number)
			local camera = workspace.CurrentCamera
			if not camera then
				return
			end
			local now = os.clock()
			local dt = math.min(deltaTime, 0.1)

			if now >= nextScan then
				nextScan = now + TREE_RESCAN_SECONDS
				scanTrees()
			end
			if now >= nextFilter then
				nextFilter = now + FILTER_REFRESH_SECONDS
				refreshFilter()
			end
			local focus = camera.Focus.Position
			local refreshNear = now >= nextSources
			if refreshNear then
				nextSources = now + SOURCE_REFRESH_SECONDS
				local character = localPlayer.Character
				local found = if character then character:FindFirstChild("HumanoidRootPart") else nil
				root = if found and found:IsA("BasePart") then found else nil
			end
			local body = root
			if body and body.Parent then
				focus = body.Position
			end
			if refreshNear then
				nearTreeWeight = nearby(treeSources, focus, nearTrees)
				nearPatchWeight = nearby(patchSources, focus, nearPatches)
			end

			-- Spawning, at the rates, while under the caps.
			leafDue = math.min(leafDue + LEAF_RATE * dt, 2)
			while leafDue >= 1 do
				leafDue -= 1
				if #liveLeaves < LEAF_CAP and nearTreeWeight > 0 then
					spawnLeaf(focus, now)
				end
			end
			petalDue = math.min(petalDue + PETAL_RATE * dt, 2)
			while petalDue >= 1 do
				petalDue -= 1
				if #livePetals < PETAL_CAP and nearPatchWeight > 0 then
					spawnPetal(now)
				end
			end

			table.clear(parts)
			table.clear(frames)
			local wind = windSpeed(now)
			step(liveLeaves, now, dt, wind, focus, parts, frames)
			step(livePetals, now, dt, wind, focus, parts, frames)
			if #parts > 0 then
				workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
			end
		end)
	end)
end

return LobbyDriftController
