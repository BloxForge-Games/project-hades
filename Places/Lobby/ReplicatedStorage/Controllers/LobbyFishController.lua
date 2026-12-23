--!strict
--[[
	Module: LobbyFishController.lua
	Description:
	Fish jumping in the lake and the pond (2026-12-20), on this client
	only. Every few seconds (JUMP_INTERVAL_MIN..MAX), while the camera
	looks at water, a fish leaps out at a random point over the water:

	  * Where: a ray from a random point of the screen (SCREEN_MARGIN in
	    from the edges) that lands within JUMP_RANGE of the camera's
	    focus, and only if a ray down from it (and from where the fish
	    lands) first hits the map's WaterSurface or terrain water; the
	    hit's height is the surface. So every leap is on the screen.
	  * The leap: a parabola HEIGHT_MIN..MAX high and LENGTH_MIN..MAX
	    long, from just under the surface to just under it again, the
	    nose following the arc (pitching up, then down), the tail
	    wiggling.
	  * Splashes: on the way out and back in, a burst from a pooled
	    ParticleEmitter and two thin rings spreading out.

	At most MAX_AIRBORNE fish leap at once; between leaps they are
	parked out of sight (PARK).

	The fish are the real koi and bass (LobbyFishLooks, from
	2026-12-21), a random one each pool slot; the stand-in built from
	parts is only used if those models are missing. To override both,
	put a Model (or a single BasePart) named "LobbyFish" in workspace,
	facing -Z (or set ROTATION_FIX), and it is cloned instead, at start
	or whenever it is added; the original is destroyed on this client.
	Its parts whose names contain "Tail" wiggle.

	Every part is anchored, not collidable, queryable or touchable, casts
	no shadow, and moves in one BulkMoveTo a frame.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

--[ Dependencies ]--

local LobbyFishLooks = require(script.Parent.LobbyFishLooks)

--[ Constants ]--

local FOLDER_NAME = "LobbyFishJumps"
-- The real fish, when the artist drops it into workspace.
local TEMPLATE_NAME = "LobbyFish"
-- Turns the template's own pivot to face -Z (identity if it already
-- does; CFrame.Angles(0, math.pi / 2, 0) for a fish facing +X).
local ROTATION_FIX = CFrame.identity
-- A ray that first hits a part with this in its full name is water.
local WATER_TAG = "WaterSurface"

-- The water's rest height (2026-12-20).
local WATER_Y = 21.7
-- Spots tried before giving up until the next leap.
local TRIES = 16
-- A leap's spot is picked this far in from the screen's edges (share),
-- by a ray this long.
local SCREEN_MARGIN = 0.12
local SCREEN_RAY_LENGTH = 400
-- Leaps only happen this near the camera's focus (studs, flat).
local JUMP_RANGE = 110

-- Seconds between leaps, and the most fish in the air at once.
-- (2026-12-20, later: more often, was 3..8 s and 2 at once, and only
-- where the camera sees it.)
local JUMP_INTERVAL_MIN = 1.5
local JUMP_INTERVAL_MAX = 4
local MAX_AIRBORNE = 3

-- The leap: its height and length (studs), how deep under the surface
-- it starts and ends (studs), and the gravity that times it (studs per second per second).
local HEIGHT_MIN = 1.5
local HEIGHT_MAX = 3.5
local LENGTH_MIN = 2
local LENGTH_MAX = 4
local SUBMERGE = 0.5
-- After it is back in: how much deeper it swims off (a share of
-- LobbyFishLooks.SETTLE_DEPTH) as it fades.
local SETTLE_AWAY_DEPTH = 1.5
local GRAVITY = 40
-- The tail's wiggle (radians, beats a second) and the body's sway
-- against it (radians).
local TAIL_WIGGLE = 0.5
local TAIL_HZ = 6
local BODY_SWAY = 0.08
-- A real fish's stroke rate in a leap (Hz).
local REAL_STROKE_HZ = 2.6

-- The stand-in fish: the body ellipsoid (studs), the darker back's, the
-- tail fin's, and their colours.
-- (2026-12-20, later: half again bigger, too small to see from the
-- camera.)
local BODY_SIZE = Vector3.new(0.75, 0.68, 1.95)
local BACK_SIZE = Vector3.new(0.45, 0.36, 1.6)
local BACK_LIFT = 0.15
local TAIL_SIZE = Vector3.new(0.09, 0.68, 0.52)
local BODY_COLOR = Color3.fromRGB(120, 170, 200)
local BACK_COLOR = Color3.fromRGB(80, 120, 155)
local TAIL_COLOR = Color3.fromRGB(105, 150, 185)

-- Splashes reused in turn (LobbyFishLooks: droplets, foam, rings).
local SPLASH_POOL = 3

-- Where idle fish wait, out of sight.
local PARK = CFrame.new(0, -300, 0)

--[ Types ]--

type FishPart = {
	part: BasePart,
	-- In the fish's space (-Z forward).
	frame: CFrame,
	-- Tails wiggle round `hinge` (fish space).
	tail: boolean,
	hinge: CFrame,
	hingeInverse: CFrame,
	-- The wiggle's share (the stand-in's tail: 1).
	swing: number,
}

type Fish = {
	model: Instance,
	parts: { FishPart },
	busy: boolean,
	-- A real fish model (LobbyFishLooks), posed by its Frame; nil for the
	-- stand-in or a dropped-in template.
	body: LobbyFishLooks.Body?,
}

type Jump = {
	fish: Fish,
	-- The start, on the surface, and the flat direction of the leap.
	start: Vector3,
	surface: number,
	direction: Vector3,
	yaw: number,
	length: number,
	height: number,
	duration: number,
	elapsed: number,
	above: boolean,
	phase: number,
	-- Back in the water (2026-12-21): seconds since, how far it has
	-- swum on, and its nose-down pitch as it went in; nil until then.
	settle: number?,
	settleReach: number,
	entryPitch: number,
}

--[ Controller ]--

local LobbyFishController = {
	Name = "LobbyFishController",
}

local rng = Random.new()
local folder: Folder? = nil
-- The real fish's clone (never parented), once it arrives.
local template: Instance? = nil
local fishes: { Fish } = {}
local jumps: { Jump } = {}
local splashPool: LobbyFishLooks.SplashPool? = nil
local nextJumpAt = 0
-- Moves and bursts queued for this frame's BulkMoveTo.
local parts: { BasePart } = {}
local frames: { CFrame } = {}
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude

--[ Helpers ]--

local function quiet(part: BasePart)
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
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

-- Rays skip the fish and every character.
local function refreshFilter()
	local list: { Instance } = {}
	if folder then
		table.insert(list, folder)
	end
	for _, player in Players:GetPlayers() do
		if player.Character then
			table.insert(list, player.Character)
		end
	end
	local walls = findMapWalls()
	if walls then
		table.insert(list, walls)
	end
	-- 2026-12-21: players' invisible 130-stud plates (CanQuery) hid the
	-- water near them.
	local plates = workspace:FindFirstChild("PlayerBaseplates")
	if plates then
		table.insert(list, plates)
	end
	rayParams.FilterDescendantsInstances = list
end

-- An ellipsoid: a part with a sphere mesh scaled to `size`.
local function makeEllipsoid(name: string, size: Vector3, color: Color3, parent: Instance): BasePart
	local part = Instance.new("Part")
	part.Name = name
	part.Size = Vector3.one
	part.Color = color
	part.Material = Enum.Material.SmoothPlastic
	quiet(part)
	local mesh = Instance.new("SpecialMesh")
	mesh.MeshType = Enum.MeshType.Sphere
	mesh.Scale = size
	mesh.Parent = part
	part.CFrame = PARK
	part.Parent = parent
	return part
end

local function fishPart(part: BasePart, frame: CFrame, tail: boolean, hinge: CFrame): FishPart
	return { part = part, frame = frame, tail = tail, hinge = hinge, hingeInverse = hinge:Inverse(), swing = 1 }
end

-- The stand-in: a silver-blue body, a darker back and a tail fin.
local function buildStandIn(parent: Instance): Fish
	local model = Instance.new("Model")
	model.Name = "StandInFish"
	local tailHinge = CFrame.new(0, 0, BODY_SIZE.Z / 2 - 0.05)
	local list = {
		fishPart(makeEllipsoid("Body", BODY_SIZE, BODY_COLOR, model), CFrame.identity, false, CFrame.identity),
		fishPart(
			makeEllipsoid("Back", BACK_SIZE, BACK_COLOR, model),
			CFrame.new(0, BACK_LIFT, 0),
			false,
			CFrame.identity
		),
		fishPart(
			makeEllipsoid("Tail", TAIL_SIZE, TAIL_COLOR, model),
			tailHinge * CFrame.new(0, 0, TAIL_SIZE.Z / 2),
			true,
			tailHinge
		),
	}
	model.Parent = parent
	return { model = model, parts = list, busy = false }
end

-- A clone of the real fish, its parts placed by their offsets from its
-- pivot (turned by ROTATION_FIX).
local function buildFromTemplate(source: Instance, parent: Instance): Fish?
	local copy = source:Clone()
	if not copy:IsA("PVInstance") then
		copy:Destroy()
		return nil
	end
	local pivot = copy:GetPivot()
	local found: { BasePart } = {}
	if copy:IsA("BasePart") then
		table.insert(found, copy)
	end
	for _, descendant in copy:GetDescendants() do
		if descendant:IsA("BasePart") then
			table.insert(found, descendant)
		end
	end
	local list: { FishPart } = {}
	for _, part in found do
		quiet(part)
		local frame = ROTATION_FIX * pivot:ToObjectSpace(part.CFrame)
		local tail = string.find(string.lower(part.Name), "tail", 1, true) ~= nil
		table.insert(list, fishPart(part, frame, tail, CFrame.new(frame.Position)))
		part.CFrame = PARK * frame
	end
	copy.Parent = parent
	return { model = copy :: Instance, parts = list, busy = false }
end

-- One of the real fish models (2026-12-21: a rigged koi or bass, from
-- LobbyFishLooks), its whole body swinging round a hinge near its head.
local function buildReal(parent: Instance): Fish?
	local body = LobbyFishLooks.Make(parent)
	if not body then
		return nil
	end
	-- (Posed by LobbyFishLooks.Frame in a leap; this entry only parks it.)
	local entry = fishPart(body.part, body.fix, false, CFrame.identity)
	body.part.CFrame = PARK * body.fix
	return { model = body.part :: Instance, parts = { entry }, busy = false, body = body }
end

-- (Re)builds the pool: a "LobbyFish" template if one was dropped in, else
-- the real fish models, else the stand-in.
-- Leaps under way are dropped.
local function rebuildFish()
	local holder = folder
	if not holder then
		return
	end
	table.clear(jumps)
	for _, fish in fishes do
		fish.model:Destroy()
	end
	table.clear(fishes)
	for _ = 1, MAX_AIRBORNE do
		local source = template
		local fish = if source then buildFromTemplate(source, holder) else buildReal(holder)
		table.insert(fishes, fish or buildStandIn(holder))
	end
end

-- Takes the real fish: keeps a clone, destroys the original here.
local function adopt(original: Instance)
	if not (original:IsA("Model") or original:IsA("BasePart")) then
		return
	end
	local source: Instance = original
	task.spawn(function()
		-- Let a streamed model's parts arrive.
		task.wait(0.5)
		if not source.Parent then
			return
		end
		source.Archivable = true
		template = source:Clone()
		source:Destroy()
		rebuildFish()
	end)
end

local function buildEffects(parent: Instance)
	splashPool = LobbyFishLooks.MakeSplashes(parent, SPLASH_POOL)
end

-- A splash at `position` (on the surface): LobbyFishLooks' droplets,
-- foam puff and rings (2026-12-21; was its own burst and ripple).
local function splash(position: Vector3, _now: number)
	local pool = splashPool
	if pool then
		LobbyFishLooks.SplashAt(pool, position)
	end
end

-- The water's surface height under (x, z), or nil if the first thing
-- under it is not water.
local function waterAt(x: number, z: number): number?
	local result = workspace:Raycast(Vector3.new(x, WATER_Y + 15, z), Vector3.new(0, -30, 0), rayParams)
	-- The water parts, or terrain water (much of the lake is terrain).
	if
		result
		and (string.find(result.Instance:GetFullName(), WATER_TAG, 1, true) or result.Material == Enum.Material.Water)
	then
		return result.Position.Y
	end
	return nil
end

-- Where the camera looks at the water's height.
local function cameraFocus(camera: Camera): Vector3
	local eye = camera.CFrame.Position
	local look = camera.CFrame.LookVector
	if look.Y < -0.05 then
		local distance = (eye.Y - WATER_Y) / -look.Y
		if distance > 0 and distance < 300 then
			return eye + look * distance
		end
	end
	return eye
end

local function flatDistance(a: Vector3, x: number, z: number): number
	return math.sqrt((a.X - x) ^ 2 + (a.Z - z) ^ 2)
end

-- Starts a leap near `focus` with a free fish, if a good spot is found.
local function tryJump(focus: Vector3)
	local fish: Fish? = nil
	for _, candidate in fishes do
		if not candidate.busy then
			fish = candidate
			break
		end
	end
	if not fish then
		return
	end
	-- 2026-12-20, later: the leap's spot is found from the screen, not
	-- from SHORE: a ray from a random point of the view, kept if it lands
	-- on water within JUMP_RANGE. (The shore list was often all off the
	-- screen, behind or below the tilted camera.)
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	local view = camera.ViewportSize
	for _ = 1, TRIES do
		local ray = camera:ViewportPointToRay(
			view.X * rng:NextNumber(SCREEN_MARGIN, 1 - SCREEN_MARGIN),
			view.Y * rng:NextNumber(SCREEN_MARGIN, 1 - SCREEN_MARGIN)
		)
		local hit = workspace:Raycast(ray.Origin, ray.Direction * SCREEN_RAY_LENGTH, rayParams)
		local x = if hit then hit.Position.X else 0
		local z = if hit then hit.Position.Z else 0
		if hit and flatDistance(focus, x, z) <= JUMP_RANGE then
			local surface = waterAt(x, z)
			if surface then
				local yaw = rng:NextNumber(0, 2 * math.pi)
				local direction = Vector3.new(-math.sin(yaw), 0, -math.cos(yaw))
				local length = rng:NextNumber(LENGTH_MIN, LENGTH_MAX)
				local landing = Vector3.new(x, 0, z) + direction * length
				if waterAt(landing.X, landing.Z) then
					local height = rng:NextNumber(HEIGHT_MIN, HEIGHT_MAX)
					fish.busy = true
					table.insert(jumps, {
						fish = fish,
						start = Vector3.new(x, surface, z),
						surface = surface,
						direction = direction,
						yaw = yaw,
						length = length,
						height = height,
						duration = 2 * math.sqrt(2 * (height + SUBMERGE) / GRAVITY),
						elapsed = 0,
						above = false,
						phase = rng:NextNumber(0, 2 * math.pi),
						settle = nil,
						settleReach = 0,
						entryPitch = 0,
					})
					return
				end
			end
		end
	end
end

-- Moves one leap along; true when it is over.
local function stepJump(jump: Jump, now: number, deltaTime: number): boolean
	jump.elapsed += deltaTime
	local u = math.min(1, jump.elapsed / jump.duration)
	local rise = jump.height + SUBMERGE
	local flat = jump.start + jump.direction * (jump.length * u)
	local y = jump.surface - SUBMERGE + 4 * rise * u * (1 - u)
	local position = Vector3.new(flat.X, y, flat.Z)
	local above = y > jump.surface
	if above ~= jump.above then
		jump.above = above
		splash(Vector3.new(flat.X, jump.surface, flat.Z), now)
	end
	local fish = jump.fish
	-- The nose follows the arc: up (positive X turn) on the way up.
	local pitch = math.atan2(4 * rise * (1 - 2 * u), jump.length)
	local strength = 0.7
	if u >= 1 then
		-- Back in (2026-12-21; it used to vanish at once): it carries on
		-- down, slows, hangs a moment, then swims off deeper, fading into
		-- the water, and only then is parked.
		if not jump.settle then
			jump.settle = 0
			jump.entryPitch = math.atan2(-4 * rise, jump.length)
		end
		local t = (jump.settle :: number) + deltaTime
		jump.settle = t
		local depth, noseDown, noseUp, stroke, speed = LobbyFishLooks.Settle(t)
		if not depth then
			for _, fishPartEntry in fish.parts do
				fishPartEntry.part.LocalTransparencyModifier = 0
				table.insert(parts, fishPartEntry.part)
				table.insert(frames, PARK * fishPartEntry.frame)
			end
			fish.busy = false
			return true
		end
		-- Swimming off: on down instead of back up, fading.
		local away = math.max(0, t - LobbyFishLooks.SETTLE_RISE_AT)
			/ (LobbyFishLooks.SETTLE_SECONDS - LobbyFishLooks.SETTLE_RISE_AT)
		local sink = if away > 0 then 1 + away * SETTLE_AWAY_DEPTH else depth
		jump.settleReach += deltaTime * speed * jump.length / jump.duration * 0.6
		local ahead = jump.start + jump.direction * (jump.length + jump.settleReach)
		position = Vector3.new(ahead.X, jump.surface - SUBMERGE - sink * LobbyFishLooks.SETTLE_DEPTH, ahead.Z)
		pitch = jump.entryPitch * noseDown - noseUp * 0.5
		strength = 0.7 * stroke
		for _, fishPartEntry in fish.parts do
			fishPartEntry.part.LocalTransparencyModifier = away * away
		end
	end
	local body = fish.body
	if body then
		-- A real fish: the shared, gentle swim (2026-12-21; the 6 Hz
		-- wiggle below read as a jitter on a whole body).
		local root = CFrame.new(position) * CFrame.Angles(0, jump.yaw, 0) * CFrame.Angles(pitch, 0, 0)
		local stroke = jump.elapsed * REAL_STROKE_HZ * 2 * math.pi + jump.phase
		table.insert(parts, body.part)
		table.insert(frames, LobbyFishLooks.Frame(body, root, stroke, strength))
		return false
	end
	local wiggle = math.sin(jump.elapsed * TAIL_HZ * 2 * math.pi + jump.phase)
	local root = CFrame.new(position)
		* CFrame.Angles(0, jump.yaw, 0)
		* CFrame.Angles(pitch, 0, 0)
		* CFrame.Angles(0, -wiggle * BODY_SWAY, 0)
	for _, entry in fish.parts do
		table.insert(parts, entry.part)
		if entry.tail then
			local tailTurn = CFrame.Angles(0, wiggle * TAIL_WIGGLE * entry.swing, 0)
			table.insert(frames, root * entry.hinge * tailTurn * entry.hingeInverse * entry.frame)
		else
			table.insert(frames, root * entry.frame)
		end
	end
	return false
end

--[ Lifecycle ]--

function LobbyFishController.Start(_self: typeof(LobbyFishController))
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace
	folder = holder
	refreshFilter()
	buildEffects(holder)
	rebuildFish()

	-- The real fish, now or whenever it is added.
	local existing = workspace:FindFirstChild(TEMPLATE_NAME)
	if existing then
		adopt(existing)
	end
	workspace.ChildAdded:Connect(function(child)
		if child.Name == TEMPLATE_NAME then
			adopt(child)
		end
	end)

	for _, player in Players:GetPlayers() do
		player.CharacterAdded:Connect(function()
			refreshFilter()
		end)
	end
	Players.PlayerAdded:Connect(function(player)
		player.CharacterAdded:Connect(function()
			refreshFilter()
		end)
	end)

	nextJumpAt = os.clock() + rng:NextNumber(JUMP_INTERVAL_MIN, JUMP_INTERVAL_MAX)
	RunService.RenderStepped:Connect(function(deltaTime: number)
		local now = os.clock()
		if now >= nextJumpAt then
			nextJumpAt = now + rng:NextNumber(JUMP_INTERVAL_MIN, JUMP_INTERVAL_MAX)
			local camera = workspace.CurrentCamera
			if camera and #jumps < MAX_AIRBORNE then
				-- The filter is rebuilt each try (a few players), so the
				-- map's walls are in it once they have streamed in.
				refreshFilter()
				tryJump(cameraFocus(camera))
			end
		end
		if #jumps == 0 then
			return
		end
		local dt = math.min(deltaTime, 0.1)
		for index = #jumps, 1, -1 do
			if stepJump(jumps[index], now, dt) then
				table.remove(jumps, index)
			end
		end
		if #parts > 0 then
			workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
		end
		table.clear(parts)
		table.clear(frames)
	end)
end

return LobbyFishController
