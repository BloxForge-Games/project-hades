--!strict
--[[
	Module: LobbyBirdShadowController.lua
	Description:
	Shadows of birds flying over the town (2026-12-20), on this client
	only. No birds are drawn (pigeons above them were tried and removed
	the same day): only their soft dark shadows glide across the ground,
	as if a flock passed between the town and the sun.

	Every FLOCK_GAP_MIN..FLOCK_GAP_MAX seconds a FLOCK of 1..MAX_BIRDS
	crosses the ground the camera sees, in a loose V or scattered. Its
	path is set to pass near the camera's focus (the character, or the
	camera's focus without one), entering and leaving off screen. Each
	shadow is built from three flat, dark, see-through parts (a body and
	two wings, rounded by a sphere SpecialMesh):

	  * Heading: one random heading a flock, biased with the wind
	    (WIND), bent by a gentle constant turn; each bird keeps its own
	    small offset in the flock and drifts a little on smooth noise.
	  * Flap: a few beats, then a long glide. A projected flapping wing
	    narrows and widens, so each wing's length (Size.X) follows the
	    beat; it is written only when it changed.
	  * Ground: each bird casts a ray down every RAY_INTERVAL seconds and
	    eases its height and tilt to the hit, so the shadow climbs over
	    roofs, steps and the bank. Characters, the shadows and nearly
	    invisible parts are not ground.

	The parts are pooled (MAX_BIRDS birds), anchored, not collidable,
	queryable or touchable, cast no shadow, and move in one BulkMoveTo a
	frame. A bird past DESPAWN_DISTANCE from the focus is hidden.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

--[ Constants ]--

local FOLDER_NAME = "LobbyBirdShadows"

-- Seconds between one flock and the next.
-- (2026-12-20, later: more often, was 12..30.)
local FLOCK_GAP_MIN = 8
local FLOCK_GAP_MAX = 20
-- Birds a flock (a pick from FLOCK_SIZES, so singles, pairs and bigger
-- flocks all turn up), and the share of flocks that fly in a V (the rest
-- are scattered). 2026-12-20, later: up to 6, was 1..4 evenly.
local FLOCK_SIZES = { 1, 1, 2, 3, 3, 4, 5, 6 }
local MAX_BIRDS = 6
local V_CHANCE = 0.5
-- A V's spacing: back and to the side per place (studs), and the jitter.
local V_BACK = 5
local V_SIDE = 4.5
local V_JITTER = 1.2
-- A scattered flock's spread (studs).
local SCATTER = 9

-- Path: speed (studs/s), the most a flock turns (radians a second), how
-- far before the focus it starts (studs) and how far to one side it may
-- pass it.
-- 2026-12-20, later: slower (were 14..22), and the path curves: its turn
-- rate wanders on smooth noise up to TURN_MAX (was a constant 0.04).
local SPEED_MIN = 8
local SPEED_MAX = 12
local TURN_MAX = 0.3
local TURN_RATE = 0.12
local SPAWN_DISTANCE = 125
local PASS_OFFSET = 30
-- The wind, and how strongly a flock's heading leans with it (1 = as much
-- as the random part).
local WIND = Vector3.new(1, 0, 0.35)
local WIND_BIAS = 1.3
-- Each bird's drift off its place in the flock (studs, noise rate).
local DRIFT_SIZE = 3
local DRIFT_RATE = 0.2
-- A bird past this from the focus, heading away and off the screen, is
-- done; a flock is given up after this long whatever happens.
local DESPAWN_DISTANCE = 140
local FLOCK_MAX_SECONDS = 70

-- Shape (studs, at scale 1): the body's length and width, each wing's
-- length out from the body and its chord, and how far the wings sweep
-- back (radians).
local BODY_LENGTH = 1.5
local BODY_WIDTH = 0.45
local WING_LENGTH = 2.4
local WING_CHORD = 0.7
local WING_SWEEP = math.rad(14)
local THICKNESS = 0.05
-- Each bird is scaled by a pick in this range.
local SCALE_MIN = 0.85
local SCALE_MAX = 1.2
-- Look.
local COLOR = Color3.new(0, 0, 0)
local TRANSPARENCY_MIN = 0.72
local TRANSPARENCY_MAX = 0.8

-- Flap: beats a second, the shortest a wing gets (share of its length),
-- flapping and gliding spells (seconds), and how fast it eases between.
-- 2026-12-20, later: the wings read as still, so they flap most of the
-- time (spells 2.5..5 s, glides 0.8..2 s; were 1..2.5 and 2.5..6), fold
-- further (to 25%, was 45%) and sweep back further as they fold.
local FLAP_HZ = 2.6
local FLAP_SHORTEST = 0.25
local FLAP_SWEEP = 0.55
local FLAP_MIN_SECONDS = 2.5
local FLAP_MAX_SECONDS = 5
local GLIDE_MIN_SECONDS = 0.8
local GLIDE_MAX_SECONDS = 2
local FLAP_EASE = 5
-- A wing length change smaller than this is not written (studs).
local MIN_SIZE_CHANGE = 0.01

-- Ground: seconds between rays, how high above the hit the shadow lies,
-- and how fast its height and tilt ease (a second).
local RAY_INTERVAL = 0.15
local RAY_UP = 60
local RAY_DOWN = 200
local LIFT = 0.15
-- (2026-12-20, later: eased slower, was 8 and 6, so a step up onto a roof
-- slides rather than snaps.)
local HEIGHT_EASE = 3
local TILT_EASE = 4
-- A hit higher than this above the focus is not ground (a roof ridge
-- or a tree the shadow would jump up onto, out of the view).
local MAX_ABOVE_FOCUS = 18
-- Hits on parts this see-through or more are skipped (tries a ray).
local SEE_THROUGH = 0.9
local RAY_TRIES = 4

--[ Types ]--

type Bird = {
	body: BasePart,
	rightWing: BasePart,
	leftWing: BasePart,
	active: boolean,
	scale: number,
	-- Its parts' transparency while shown.
	transparency: number,
	-- Its place in the flock: to the side and back (studs).
	side: number,
	back: number,
	seed: number,
	-- Ground: eased height and normal, the ray's target, the next ray's
	-- time, and whether it has had its first ray.
	y: number,
	targetY: number,
	normal: Vector3,
	targetNormal: Vector3,
	nextRay: number,
	grounded: boolean,
	-- Flap: phase (radians), weight (0 glide .. 1 flap), the spell's end,
	-- whether it is flapping, and the written wing length.
	phase: number,
	weight: number,
	spellEnd: number,
	flapping: boolean,
	wingWritten: number,
}

type Flock = {
	center: Vector3,
	heading: number,
	-- Seed for the turn's noise.
	seed: number,
	speed: number,
	started: number,
}

--[ Controller ]--

local LobbyBirdShadowController = {
	Name = "LobbyBirdShadowController",
}

local rng = Random.new()
local birds: { Bird } = {}
local flock: Flock? = nil
local folder: Folder? = nil
local skipped: { Instance } = {}
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
local BASEPLATES_NAME = "PlayerBaseplates"

--[ Helpers ]--

-- A flat, rounded, dark piece (a sphere mesh fills the part's box).
local function makePart(name: string, size: Vector3, parent: Instance): BasePart
	local part = Instance.new("Part")
	part.Name = name
	part.Size = size
	part.Color = COLOR
	part.Material = Enum.Material.SmoothPlastic
	part.Transparency = 1
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	local mesh = Instance.new("SpecialMesh")
	mesh.MeshType = Enum.MeshType.Sphere
	mesh.Parent = part
	part.Parent = parent
	return part
end

-- Shadows, characters and see-through parts skipped this session.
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
	for _, instance in skipped do
		table.insert(list, instance)
	end
	-- Trees are not ground: a canopy would lift the shadow out of view.
	local map = workspace:FindFirstChild("IgnoreInstances")
	map = if map then map:FindFirstChild("Map") else nil
	if map then
		local trees = map:FindFirstChild("Tree")
		if trees then
			table.insert(list, trees)
		end
		local buildings = map:FindFirstChild("Buildings")
		if buildings then
			for _, model in buildings:GetDescendants() do
				if model:IsA("Model") and string.sub(model.Name, 1, 5) == "Tree_" then
					table.insert(list, model)
				end
			end
		end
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

-- The ground under (x, z), searched down from `fromY`.
local function groundAt(x: number, z: number, fromY: number): RaycastResult?
	local origin = Vector3.new(x, fromY + RAY_UP, z)
	local direction = Vector3.new(0, -(RAY_UP + RAY_DOWN), 0)
	for _ = 1, RAY_TRIES do
		local result = workspace:Raycast(origin, direction, rayParams)
		if not result then
			return nil
		end
		local hit = result.Instance
		if hit:IsA("BasePart") and not hit:IsA("Terrain") and hit.Transparency >= SEE_THROUGH then
			table.insert(skipped, hit)
			rayParams:AddToFilter(hit)
		else
			return result
		end
	end
	return nil
end

local function makeBird(parent: Instance): Bird
	local scale = rng:NextNumber(SCALE_MIN, SCALE_MAX)
	local wing = Vector3.new(WING_LENGTH, THICKNESS, WING_CHORD) * scale
	return {
		body = makePart("Body", Vector3.new(BODY_WIDTH, THICKNESS, BODY_LENGTH) * scale, parent),
		rightWing = makePart("RightWing", wing, parent),
		leftWing = makePart("LeftWing", wing, parent),
		active = false,
		scale = scale,
		transparency = rng:NextNumber(TRANSPARENCY_MIN, TRANSPARENCY_MAX),
		side = 0,
		back = 0,
		seed = rng:NextNumber(0, 1000),
		y = 0,
		targetY = 0,
		normal = Vector3.yAxis,
		targetNormal = Vector3.yAxis,
		nextRay = 0,
		grounded = false,
		phase = 0,
		weight = 0,
		spellEnd = 0,
		flapping = false,
		wingWritten = WING_LENGTH * scale,
	}
end

local function setShown(bird: Bird, shown: boolean)
	local transparency = if shown then bird.transparency else 1
	bird.body.Transparency = transparency
	bird.rightWing.Transparency = transparency
	bird.leftWing.Transparency = transparency
end

-- Where the camera looks: the character, else the camera's focus.
local function focusPoint(camera: Camera): Vector3
	local character = Players.LocalPlayer.Character
	local root = if character then character:FindFirstChild("HumanoidRootPart") else nil
	if root and root:IsA("BasePart") then
		return root.Position
	end
	return camera.Focus.Position
end

local function forwardOf(heading: number): Vector3
	return Vector3.new(math.cos(heading), 0, math.sin(heading))
end

-- Sends a new flock across `focus`.
local function spawnFlock(focus: Vector3, now: number)
	local angle = rng:NextNumber(0, 2 * math.pi)
	local direction = WIND.Unit * WIND_BIAS + Vector3.new(math.cos(angle), 0, math.sin(angle))
	if direction.Magnitude < 0.05 then
		direction = WIND
	end
	direction = direction.Unit
	local heading = math.atan2(direction.Z, direction.X)
	local startHeading = heading
	local right = Vector3.new(-direction.Z, 0, direction.X)
	local center = focus - forwardOf(startHeading) * SPAWN_DISTANCE + right * rng:NextNumber(-PASS_OFFSET, PASS_OFFSET)
	local newFlock: Flock = {
		center = Vector3.new(center.X, focus.Y, center.Z),
		heading = startHeading,
		seed = rng:NextNumber(0, 1000),
		speed = rng:NextNumber(SPEED_MIN, SPEED_MAX),
		started = now,
	}
	flock = newFlock

	local count = FLOCK_SIZES[rng:NextInteger(1, #FLOCK_SIZES)]
	local inV = rng:NextNumber() < V_CHANCE
	for index = 1, count do
		local bird = birds[index]
		if inV then
			-- 1 leads; then 2 and 3 a place back to each side, 4 two back.
			local place = math.floor(index / 2)
			local sign = if index % 2 == 0 then 1 else -1
			bird.side = sign * place * V_SIDE + rng:NextNumber(-V_JITTER, V_JITTER)
			bird.back = place * V_BACK + rng:NextNumber(-V_JITTER, V_JITTER)
		else
			bird.side = rng:NextNumber(-SCATTER, SCATTER)
			bird.back = rng:NextNumber(0, SCATTER * 1.5)
		end
		bird.active = true
		bird.grounded = false
		bird.nextRay = 0
		bird.y = focus.Y
		bird.normal = Vector3.yAxis
		bird.targetNormal = Vector3.yAxis
		bird.phase = rng:NextNumber(0, 2 * math.pi)
		bird.flapping = rng:NextNumber() < 0.8
		bird.weight = if bird.flapping then 1 else 0
		bird.spellEnd = now + rng:NextNumber(0, GLIDE_MAX_SECONDS)
		setShown(bird, true)
	end
end

local function endFlock()
	for _, bird in birds do
		if bird.active then
			bird.active = false
			setShown(bird, false)
		end
	end
	flock = nil
end

-- A frame whose -Z is `forward` laid on `up`, at `at`.
local function lieOn(at: Vector3, forward: Vector3, up: Vector3): CFrame
	local look = forward - up * forward:Dot(up)
	if look.Magnitude < 0.01 then
		look = forward
	end
	look = look.Unit
	local right = up:Cross(-look).Unit
	return CFrame.fromMatrix(at, right, up, -look)
end

-- Moves `bird` this frame (appended to `parts` / `frames`). Returns
-- whether it is still in play.
local function step(
	bird: Bird,
	current: Flock,
	focus: Vector3,
	camera: Camera,
	now: number,
	deltaTime: number,
	parts: { BasePart },
	frames: { CFrame }
): boolean
	local forward = forwardOf(current.heading)
	local right = Vector3.new(-forward.Z, 0, forward.X)
	local drift = math.noise(bird.seed, now * DRIFT_RATE, 0.5) * 2 * DRIFT_SIZE
	local surge = math.noise(bird.seed + 41.9, now * DRIFT_RATE, 0.5) * 2 * DRIFT_SIZE
	local flat = current.center + right * (bird.side + drift) - forward * (bird.back + surge)

	local away = Vector3.new(flat.X - focus.X, 0, flat.Z - focus.Z)
	if away.Magnitude > DESPAWN_DISTANCE and away:Dot(forward) > 0 then
		local _, onScreen = camera:WorldToViewportPoint(Vector3.new(flat.X, bird.y, flat.Z))
		if not onScreen then
			return false
		end
	end

	-- Ground: a ray every RAY_INTERVAL, eased between.
	if now >= bird.nextRay then
		bird.nextRay = now + RAY_INTERVAL
		local result = groundAt(flat.X, flat.Z, if bird.grounded then bird.y else focus.Y)
		if result and result.Position.Y <= focus.Y + MAX_ABOVE_FOCUS then
			bird.targetY = result.Position.Y
			bird.targetNormal = result.Normal
			if not bird.grounded then
				bird.grounded = true
				bird.y = bird.targetY
				bird.normal = bird.targetNormal
			end
		end
	end
	bird.y += (bird.targetY - bird.y) * math.min(1, deltaTime * HEIGHT_EASE)
	local normal = bird.normal:Lerp(bird.targetNormal, math.min(1, deltaTime * TILT_EASE))
	bird.normal = if normal.Magnitude > 0.01 then normal.Unit else Vector3.yAxis

	-- Flap or glide, eased between.
	if now >= bird.spellEnd then
		bird.flapping = not bird.flapping
		bird.spellEnd = now
			+ (
				if bird.flapping
					then rng:NextNumber(FLAP_MIN_SECONDS, FLAP_MAX_SECONDS)
					else rng:NextNumber(GLIDE_MIN_SECONDS, GLIDE_MAX_SECONDS)
			)
	end
	local wanted = if bird.flapping then 1 else 0
	bird.weight += (wanted - bird.weight) * math.min(1, deltaTime * FLAP_EASE)
	bird.phase += deltaTime * FLAP_HZ * 2 * math.pi
	-- 0 at full spread, 1 at the narrowest.
	local fold = (0.5 - 0.5 * math.cos(bird.phase)) * bird.weight
	local length = WING_LENGTH * bird.scale * (1 - (1 - FLAP_SHORTEST) * fold)
	if math.abs(length - bird.wingWritten) > MIN_SIZE_CHANGE then
		bird.wingWritten = length
		local size = Vector3.new(length, THICKNESS, WING_CHORD * bird.scale)
		bird.rightWing.Size = size
		bird.leftWing.Size = size
	end

	local root = lieOn(Vector3.new(flat.X, bird.y, flat.Z) + bird.normal * LIFT, forward, bird.normal)
	local s = bird.scale
	local half = bird.wingWritten / 2
	-- Wings join a little ahead of the body's middle and sweep back more
	-- as they fold.
	local sweep = WING_SWEEP + fold * FLAP_SWEEP
	local hinge = BODY_WIDTH * 0.3 * s
	table.insert(parts, bird.body)
	table.insert(frames, root)
	table.insert(parts, bird.rightWing)
	table.insert(frames, root * CFrame.new(hinge, 0, -0.1 * s) * CFrame.Angles(0, -sweep, 0) * CFrame.new(half, 0, 0))
	table.insert(parts, bird.leftWing)
	table.insert(frames, root * CFrame.new(-hinge, 0, -0.1 * s) * CFrame.Angles(0, sweep, 0) * CFrame.new(-half, 0, 0))
	return true
end

--[ Lifecycle ]--

function LobbyBirdShadowController.Start(_self: typeof(LobbyBirdShadowController))
	local holder = Instance.new("Folder")
	holder.Name = FOLDER_NAME
	holder.Parent = workspace
	folder = holder
	for _ = 1, MAX_BIRDS do
		table.insert(birds, makeBird(holder))
	end
	refreshFilter()

	-- Characters are not ground.
	local function watch(player: Player)
		player.CharacterAdded:Connect(refreshFilter)
	end
	for _, player in Players:GetPlayers() do
		watch(player)
	end
	Players.PlayerAdded:Connect(watch)
	-- The player baseplates folder appears once a player joins (2026-12-21).
	workspace.ChildAdded:Connect(function(child)
		if child.Name == BASEPLATES_NAME then
			refreshFilter()
		end
	end)

	local nextFlock = os.clock() + rng:NextNumber(FLOCK_GAP_MIN, FLOCK_GAP_MAX)
	local parts: { BasePart } = {}
	local frames: { CFrame } = {}
	RunService.RenderStepped:Connect(function(deltaTime: number)
		local camera = workspace.CurrentCamera
		if not camera then
			return
		end
		local now = os.clock()
		local current = flock
		if not current then
			if now >= nextFlock then
				spawnFlock(focusPoint(camera), now)
			end
			return
		end

		local dt = math.min(deltaTime, 0.1)
		-- The turn wanders on smooth noise, so the path curves one way,
		-- then the other.
		current.heading += math.noise(current.seed, now * TURN_RATE, 0.5) * 2 * TURN_MAX * dt
		current.center += forwardOf(current.heading) * current.speed * dt
		local focus = focusPoint(camera)
		table.clear(parts)
		table.clear(frames)
		local alive = 0
		for _, bird in birds do
			if bird.active then
				if step(bird, current, focus, camera, now, dt, parts, frames) then
					alive += 1
				else
					bird.active = false
					setShown(bird, false)
				end
			end
		end
		if #parts > 0 then
			workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
		end
		if alive == 0 or now - current.started > FLOCK_MAX_SECONDS then
			endFlock()
			nextFlock = now + rng:NextNumber(FLOCK_GAP_MIN, FLOCK_GAP_MAX)
		end
	end)
end

return LobbyBirdShadowController
