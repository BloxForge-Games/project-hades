--!strict
--[[
	Module: LobbyNpcWanderController.lua
	Description:
	The town folk walk about (2026-12-20), on this client only. An NPC
	under workspace.IgnoreInstances.NPCs with a WanderRoute attribute
	follows that route (ROUTES), never leaving its own area:

	  Theo   LOOP   round the open plaza about the town fountain, stopping
	                now and then to look at it (Artix since 2026-12-20;
	                the route ids are the WanderRoute values in the place).
	  Flora  VISIT  from flower to flower in the open plaza (pots and the
	                flower clumps, found by name: FLOWER_POT_PATTERN,
	                FLOWER_CLUMP_NAMES), standing at each a while
	                (Robina since 2026-12-20).
	  Finn   PIER   stands fishing at the end of the pier, now and then
	                strolling along it and back (2026-12-20: never sits).

	Areas (2026-12-20: walkers cut through houses and carts and climbed
	onto them). A LOOP or VISIT area is mapped once into a grid of spots
	GRID_SPACING apart: a spot is kept only if its floor is within
	AREA_LEVEL_TOLERANCE of the level the walker starts on (the plaza,
	not a step, a cart or a roof) and nothing solid stands on it, and two neighbouring
	spots are joined only if a body-wide sweep between them meets nothing.
	Walkers go from spot to spot along that graph (breadth-first), so they
	stay on open ground. Finn's pier is walked in straight lines.

	Smooth walking (2026-12-20: they stuttered at every grid spot and
	zig-zagged). The route is pulled tight first (each leg runs to the
	farthest spot still in a clear straight line), then walked as one
	stroll: the walk cycle plays from start to end, a leg's leftover step
	carries into the next, and the root is moved before physics
	(PreSimulation) so the loosened limbs follow in the same frame. The
	floor height ignores bumps under FLOOR_DEADBAND.

	Height: the root rides HIP_HEIGHT over the floor right under it, found
	by a ray from STEP_UP above the current floor, so a cart or a crate
	beside the path is never taken for floor; a real step (no more than
	STEP_UP) is followed, eased in over HEIGHT_EASE.

	The NPC's rest spot is moved through LobbyNpcLifeController:SetRestRoot,
	so its head still turns to the player and it still faces them while
	they talk. While the local player talks to one, it stops where it is,
	waves, and walks on TALK_RESUME_SECONDS after the conversation.

	Animations are the plain R6 ones (the idle is the life controller's):
	WALK while moving, WAVE when a conversation starts. (TEND, a point at
	a flower, was removed 2026-12-20: they just stand and look.)

	Rings (2026-12-20: walkers strolled through the key NPCs' glowing
	rings). The baked aura rings (workspace.IgnoreInstances.AuraRings, each
	with its AuraRadius) are no-go circles, RING_MARGIN wider: no spot is
	kept inside one and no leg is walked across one.

	Client-only: each client walks its own copy, so two players can see
	an NPC in different places. Nothing here matters to the server.
]]

--[ Roblox Services ]--

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Imports ]--

local DialogueBillboardInterface =
	require(ReplicatedStorage.Submodules.Core.Source.Interfaces.DialogueBillboardInterface)
local LobbyNpcLifeController = require(script.Parent.LobbyNpcLifeController)

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local NPC_FOLDER_NAME = "NPCs"
local MAP_NAME = "Map"
-- The baked aura rings (LobbyNpcAuraController) walkers keep out of.
local RINGS_FOLDER_NAME = "AuraRings"
local RING_RADIUS_ATTRIBUTE = "AuraRadius"
local RING_MARGIN = 1
local RINGS_WAIT_SECONDS = 10
local BUILDINGS_NAME = "Buildings"
local ROUTE_ATTRIBUTE = "WanderRoute"
local FIND_TIMEOUT_SECONDS = 30
-- How long to wait for the life controller to take the NPC on.
local SETUP_TIMEOUT_SECONDS = 15

local WALK_ANIMATION = "rbxassetid://180426354"
local WAVE_ANIMATION = "rbxassetid://128777973"

-- The R6 root's height over the floor.
local HIP_HEIGHT = 3
-- The highest step a walker takes, and how far down it looks for floor.
local STEP_UP = 1.2
local STEP_DOWN = 3
-- How fast the root settles on a new floor height (per second), and the
-- smallest change of floor it follows (cobbles and seams are ignored).
local HEIGHT_EASE = 8
local FLOOR_DEADBAND = 0.3
-- The walk cycle's playback speed per stud a second.
local WALK_ANIMATION_RATE = 1 / 10
local MIN_WALK_ANIMATION_SPEED = 0.5
-- How fast the body turns to face where it walks (per second).
local TURN_EASE = 10
local TALK_RESUME_SECONDS = 1.5

-- The area graph (see the header).
local GRID_SPACING = 4
local AREA_LEVEL_TOLERANCE = 1
-- The body the clearance tests sweep: a ball this wide, from knee to
-- chest height.
local BODY_RADIUS = 1.4
local BODY_LOW = 1.6
local BODY_HIGH = 3.6

local FLOWER_POT_PATTERN = "FlowerPot"
-- The town's loose flower clumps (MeshParts straight under the map).
local FLOWER_CLUMP_NAMES = { ["Plane"] = true, ["Plane.002"] = true }
-- How far in front of a pot's box Flora stands to tend it.
local TEND_STAND_OFF = 1.5
-- A pot's tending spot must be this near a spot of the area.
local TEND_REACH = GRID_SPACING * 1.5

type Range = { number }

type LoopRoute = {
	kind: "loop",
	-- The area: open ground within `radius` of `center`.
	center: Vector3,
	radius: number,
	-- The circle it walks, about `ringCenter` (the fountain).
	ringCenter: Vector3,
	ringRadius: number,
	stops: number,
	speed: number,
	-- The chance to stop at each point, and for how long.
	stopChance: number,
	stop: Range,
}

type VisitRoute = {
	kind: "visit",
	-- The area, and the pots in it.
	center: Vector3,
	radius: number,
	speed: number,
	tend: Range,
}

type PierRoute = {
	kind: "pier",
	-- Where to stand fishing (the floor) and the way to face.
	spot: Vector3,
	facing: Vector3,
	stroll: { Vector3 },
	speed: number,
	fish: Range,
}

type Route = LoopRoute | VisitRoute | PierRoute

-- Spots measured on the town map (2026-12-20).
local ROUTES: { [string]: Route } = {
	Theo = {
		kind = "loop",
		center = Vector3.new(524, 27, -115),
		radius = 40,
		ringCenter = Vector3.new(524, 27, -115),
		ringRadius = 28,
		stops = 10,
		speed = 7,
		stopChance = 0.4,
		stop = { 2, 5 },
	},
	Flora = {
		kind = "visit",
		center = Vector3.new(540, 27, -118),
		radius = 44,
		speed = 5,
		tend = { 5, 9 },
	},
	Finn = {
		kind = "pier",
		-- A step back from the pier's end.
		spot = Vector3.new(545.2, 25.4, -240.3),
		facing = Vector3.new(-0.59, 0, -0.81),
		stroll = { Vector3.new(556, 25.4, -225), Vector3.new(562, 25.4, -216.5) },
		speed = 3.5,
		fish = { 25, 50 },
	},
}

--[ Types ]--

type Walker = {
	model: Model,
	root: BasePart,
	walk: AnimationTrack,
	wave: AnimationTrack,
	-- Where the root is (flat), the floor under it, and the yaw.
	position: Vector3,
	floor: number,
	yaw: number,
	-- The root's height over the floor.
	height: number,
}

-- An area's walkable spots (on the floor) and which are joined.
type Graph = {
	spots: { Vector3 },
	links: { { number } },
}

--[ Module ]--

local LobbyNpcWanderController = {
	Name = "LobbyNpcWanderController",
}

local floorParams = RaycastParams.new()
floorParams.FilterType = Enum.RaycastFilterType.Include
floorParams.RespectCanCollide = true

-- Solid map only (the houses, carts, fences and their invisible blockers).
local solidParams = RaycastParams.new()
solidParams.FilterType = Enum.RaycastFilterType.Include
solidParams.RespectCanCollide = true

local solidOverlap = OverlapParams.new()
solidOverlap.FilterType = Enum.RaycastFilterType.Include
solidOverlap.RespectCanCollide = true

-- The no-go circles (flat centre, radius with RING_MARGIN), read once
-- before any walker maps its area.
local noGo: { { center: Vector2, radius: number } } = {}

--[ Helpers ]--

local function randomIn(range: Range): number
	return range[1] + math.random() * (range[2] - range[1])
end

local function loadTrack(
	animator: Animator,
	id: string,
	priority: Enum.AnimationPriority,
	looped: boolean
): AnimationTrack
	local animation = Instance.new("Animation")
	animation.AnimationId = id
	local track = animator:LoadAnimation(animation)
	track.Priority = priority
	track.Looped = looped
	return track
end

-- The floor at (x, z) for something standing on `floorY`: no higher than
-- a step up (so a cart beside it is not floor), no lower than STEP_DOWN.
-- nil if there is none in that band.
local function floorNear(x: number, z: number, floorY: number): number?
	local hit =
		workspace:Raycast(Vector3.new(x, floorY + STEP_UP, z), Vector3.new(0, -(STEP_UP + STEP_DOWN), 0), floorParams)
	return if hit then hit.Position.Y else nil
end

local function yawOf(direction: Vector3): number
	return math.atan2(-direction.X, -direction.Z)
end

local function wrapAngle(angle: number): number
	return (angle + math.pi) % (2 * math.pi) - math.pi
end

-- Writes the walker's root at its position and yaw.
local function place(walker: Walker)
	local rest = CFrame.new(walker.position) * CFrame.Angles(0, walker.yaw, 0)
	if not LobbyNpcLifeController:SetRestRoot(walker.model, rest) then
		walker.root.CFrame = rest
	end
end

-- Struck by a player (LobbyNpcLifeController:Startle): stand still,
-- facing them, until it passes.
local function waitOutStartle(walker: Walker)
	if not LobbyNpcLifeController:IsStartled(walker.model) then
		return
	end
	walker.walk:Stop(0.15)
	while LobbyNpcLifeController:IsStartled(walker.model) and walker.model.Parent do
		task.wait(0.1)
	end
end

local function waitOutTalk(walker: Walker)
	if DialogueBillboardInterface:GetActiveDialogueModel() ~= walker.model then
		return
	end
	walker.walk:Stop(0.2)
	walker.wave:Play(0.2)
	while DialogueBillboardInterface:GetActiveDialogueModel() == walker.model do
		task.wait(0.2)
	end
	task.wait(TALK_RESUME_SECONDS)
end

--[ Areas ]--

-- Whether `point` (flat) is inside a no-go circle.
local function inRing(point: Vector3): boolean
	local flat = Vector2.new(point.X, point.Z)
	for _, ring in noGo do
		if (flat - ring.center).Magnitude < ring.radius then
			return true
		end
	end
	return false
end

-- Whether the flat line from `from` to `to` passes through a no-go circle.
local function crossesRing(from: Vector3, to: Vector3): boolean
	local a = Vector2.new(from.X, from.Z)
	local ab = Vector2.new(to.X, to.Z) - a
	local lengthSquared = ab:Dot(ab)
	for _, ring in noGo do
		local t = if lengthSquared > 1e-6 then math.clamp((ring.center - a):Dot(ab) / lengthSquared, 0, 1) else 0
		if (a + ab * t - ring.center).Magnitude < ring.radius then
			return true
		end
	end
	return false
end

-- Whether a body standing on `spot` touches anything solid (or stands in
-- a ring).
local function spotClear(spot: Vector3): boolean
	if inRing(spot) then
		return false
	end
	local middle = spot + Vector3.new(0, (BODY_LOW + BODY_HIGH) / 2, 0)
	local size = Vector3.new(BODY_RADIUS * 2, BODY_HIGH - BODY_LOW, BODY_RADIUS * 2)
	return #workspace:GetPartBoundsInBox(CFrame.new(middle), size, solidOverlap) == 0
end

-- Whether a body can walk straight from `from` to `to` (both on the
-- floor) without meeting anything solid or crossing a ring.
local function lineClear(from: Vector3, to: Vector3): boolean
	if crossesRing(from, to) then
		return false
	end
	local offset = to - from
	if offset.Magnitude < 1e-3 then
		return true
	end
	for _, lift in { BODY_LOW + BODY_RADIUS * 0.5, BODY_HIGH } do
		local start = from + Vector3.new(0, lift, 0)
		if workspace:Spherecast(start, BODY_RADIUS * 0.9, offset, solidParams) then
			return false
		end
	end
	return true
end

-- A grid cell's key (Vector2 keys do not hash by value).
local function cellKey(gx: number, gz: number): number
	return gx * 1024 + gz
end

-- Maps the open ground within `radius` of `center` at floor height
-- `level` (see the header).
local function buildGraph(center: Vector3, radius: number, level: number): Graph
	local spots: { Vector3 } = {}
	local cells: { [number]: number } = {}
	local cellOf: { [number]: Vector2 } = {}
	local reach = math.floor(radius / GRID_SPACING)
	for gx = -reach, reach do
		for gz = -reach, reach do
			local x = center.X + gx * GRID_SPACING
			local z = center.Z + gz * GRID_SPACING
			if Vector2.new(x - center.X, z - center.Z).Magnitude <= radius then
				local floor = floorNear(x, z, level)
				if floor and math.abs(floor - level) <= AREA_LEVEL_TOLERANCE then
					local spot = Vector3.new(x, floor, z)
					if spotClear(spot) then
						table.insert(spots, spot)
						cells[cellKey(gx, gz)] = #spots
						cellOf[#spots] = Vector2.new(gx, gz)
					end
				end
			end
		end
		task.wait()
	end
	local links: { { number } } = table.create(#spots)
	for index = 1, #spots do
		links[index] = {}
	end
	for index, cell in cellOf do
		-- Each pair once: the four neighbours ahead of this cell.
		for _, step in { Vector2.new(1, 0), Vector2.new(0, 1), Vector2.new(1, 1), Vector2.new(1, -1) } do
			local other = cells[cellKey(cell.X + step.X, cell.Y + step.Y)]
			if other and lineClear(spots[index], spots[other]) then
				table.insert(links[index], other)
				table.insert(links[other], index)
			end
		end
	end
	return { spots = spots, links = links }
end

-- The spot of `graph` nearest `position` (flat), and its distance.
local function nearestSpot(graph: Graph, position: Vector3): (number?, number)
	local best: number? = nil
	local bestDistance = math.huge
	for index, spot in graph.spots do
		local distance = Vector2.new(spot.X - position.X, spot.Z - position.Z).Magnitude
		if distance < bestDistance then
			best, bestDistance = index, distance
		end
	end
	return best, bestDistance
end

-- The spots from `from` to `to` along the graph (breadth-first), not
-- counting `from`; nil if they are not joined.
local function route(graph: Graph, from: number, to: number): { Vector3 }?
	local cameFrom: { [number]: number } = { [from] = from }
	local queue = { from }
	local head = 1
	while head <= #queue do
		local current = queue[head]
		head += 1
		if current == to then
			break
		end
		for _, next in graph.links[current] do
			if cameFrom[next] == nil then
				cameFrom[next] = current
				table.insert(queue, next)
			end
		end
	end
	if cameFrom[to] == nil then
		return nil
	end
	local path: { Vector3 } = {}
	local current = to
	while current ~= from do
		table.insert(path, 1, graph.spots[current])
		current = cameFrom[current]
	end
	return path
end

--[ Moving ]--

-- Pauses for a conversation or a hit; true if the walk cycle was
-- stopped for it (the caller restarts it).
local function waitOutInterruptions(walker: Walker): boolean
	local talking = DialogueBillboardInterface:GetActiveDialogueModel() == walker.model
	local startled = LobbyNpcLifeController:IsStartled(walker.model)
	if not talking and not startled then
		return false
	end
	waitOutTalk(walker)
	waitOutStartle(walker)
	return true
end

-- Walks the walker through `points` (floor points) in order at `speed`
-- as one stroll (see the header), following the floor, turning to face
-- the way it goes, stopping for conversations and hits.
local function walkPath(walker: Walker, points: { Vector3 }, speed: number)
	if #points == 0 then
		return
	end
	local function startWalk()
		walker.walk:Play(0.25)
		walker.walk:AdjustSpeed(math.max(speed * WALK_ANIMATION_RATE, MIN_WALK_ANIMATION_SPEED))
	end
	startWalk()
	local index = 1
	while walker.model.Parent and index <= #points do
		if waitOutInterruptions(walker) then
			startWalk()
		end
		local dt = RunService.PreSimulation:Wait()
		local flat = Vector3.new(walker.position.X, 0, walker.position.Z)
		local left = speed * dt
		local heading = Vector3.zero
		-- Spend this frame's step, carrying what is left past a point.
		while left > 0 and index <= #points do
			local goal = Vector3.new(points[index].X, 0, points[index].Z)
			local offset = goal - flat
			local distance = offset.Magnitude
			if distance > 1e-3 then
				heading = offset / distance
			end
			if distance <= left then
				flat = goal
				left -= distance
				index += 1
			else
				flat += heading * left
				left = 0
			end
		end
		local floor = floorNear(flat.X, flat.Z, walker.floor)
		if floor and math.abs(floor - walker.floor) >= FLOOR_DEADBAND then
			walker.floor = floor
		end
		local wantedY = walker.floor + walker.height
		local y = walker.position.Y + (wantedY - walker.position.Y) * (1 - math.exp(-HEIGHT_EASE * dt))
		walker.position = Vector3.new(flat.X, y, flat.Z)
		if heading.Magnitude > 0 then
			local wanted = yawOf(heading)
			walker.yaw = wrapAngle(walker.yaw + wrapAngle(wanted - walker.yaw) * (1 - math.exp(-TURN_EASE * dt)))
		end
		place(walker)
	end
	walker.walk:Stop(0.3)
end

local function walkTo(walker: Walker, target: Vector3, speed: number)
	walkPath(walker, { target }, speed)
end

-- `path` pulled tight from `from`: each leg runs to the farthest point
-- still in a clear straight line (lineClear), so a walker crosses open
-- ground in one line instead of a staircase of grid steps.
local function tighten(from: Vector3, path: { Vector3 }): { Vector3 }
	local tight: { Vector3 } = {}
	local anchor = from
	local index = 1
	while index <= #path do
		local farthest = index
		for candidate = #path, index + 1, -1 do
			if lineClear(anchor, path[candidate]) then
				farthest = candidate
				break
			end
		end
		table.insert(tight, path[farthest])
		anchor = path[farthest]
		index = farthest + 1
	end
	return tight
end

-- Walks the walker along `graph` to spot `to`.
local function walkGraph(walker: Walker, graph: Graph, to: number, speed: number): boolean
	local from = nearestSpot(graph, walker.position)
	if not from then
		return false
	end
	local path = route(graph, from, to)
	if not path then
		return false
	end
	-- Onto the graph first (it may stand a little off it); tightening
	-- skips that step when the way on is already clear.
	table.insert(path, 1, graph.spots[from])
	local feet = Vector3.new(walker.position.X, walker.floor, walker.position.Z)
	walkPath(walker, tighten(feet, path), speed)
	return true
end

-- Turns the walker on the spot to face `direction`.
local function turnTo(walker: Walker, direction: Vector3)
	local wanted = yawOf(direction)
	local elapsed = 0
	while elapsed < 0.8 and walker.model.Parent do
		local dt = RunService.PreSimulation:Wait()
		elapsed += dt
		walker.yaw = wrapAngle(walker.yaw + wrapAngle(wanted - walker.yaw) * (1 - math.exp(-TURN_EASE * dt)))
		place(walker)
	end
end

-- Waits `seconds`, pausing the count while the player talks to it.
local function linger(walker: Walker, seconds: number)
	local left = seconds
	while left > 0 and walker.model.Parent do
		waitOutTalk(walker)
		left -= task.wait(0.25)
	end
end

--[ Routes ]--

local function runLoop(walker: Walker, loop: LoopRoute)
	local graph = buildGraph(loop.center, loop.radius, walker.floor)
	-- The stops: the spot nearest each point of the circle.
	local stops: { number } = {}
	for index = 1, loop.stops do
		local angle = index / loop.stops * math.pi * 2
		local at = loop.ringCenter + Vector3.new(math.cos(angle), 0, math.sin(angle)) * loop.ringRadius
		local spot, distance = nearestSpot(graph, at)
		if spot and distance <= GRID_SPACING * 2 and stops[#stops] ~= spot then
			table.insert(stops, spot)
		end
	end
	if #stops == 0 then
		return
	end
	local index = 1
	local best = math.huge
	for candidate, spot in stops do
		local distance = (graph.spots[spot] - walker.position).Magnitude
		if distance < best then
			index, best = candidate, distance
		end
	end
	local step = if math.random() < 0.5 then 1 else -1
	while walker.model.Parent do
		if walkGraph(walker, graph, stops[index], loop.speed) and math.random() < loop.stopChance then
			local toCenter = loop.ringCenter - walker.position
			turnTo(walker, Vector3.new(toCenter.X, 0, toCenter.Z))
			linger(walker, randomIn(loop.stop))
		end
		index = (index - 1 + step) % #stops + 1
		if math.random() < 0.1 then
			step = -step
		end
		task.wait()
	end
end

-- The flowers in `visit`'s area Flora can reach: where to stand (a spot
-- of the graph, one flower each) and the way to face.
local function tendingSpots(visit: VisitRoute, graph: Graph, buildings: Instance): { { spot: number, face: Vector3 } }
	local found = {}
	local taken: { [number]: boolean } = {}
	for _, flower in buildings:GetDescendants() do
		local box: CFrame, size: Vector3
		if flower:IsA("Model") and string.find(flower.Name, FLOWER_POT_PATTERN, 1, true) then
			box, size = flower:GetBoundingBox()
		elseif flower:IsA("BasePart") and FLOWER_CLUMP_NAMES[flower.Name] then
			box, size = flower.CFrame, flower.Size
		else
			continue
		end
		local at = Vector3.new(box.Position.X, visit.center.Y, box.Position.Z)
		if (at - visit.center).Magnitude <= visit.radius then
			-- The spot nearest it, facing it.
			local spot, distance = nearestSpot(graph, at)
			local reach = math.max(size.X, size.Z) / 2 + TEND_STAND_OFF + TEND_REACH
			if spot and distance <= reach and not taken[spot] then
				taken[spot] = true
				local toFlower = at - graph.spots[spot]
				table.insert(found, { spot = spot, face = Vector3.new(toFlower.X, 0, toFlower.Z) })
			end
		end
	end
	return found
end

local function runVisit(walker: Walker, visit: VisitRoute, buildings: Instance)
	local graph = buildGraph(visit.center, visit.radius, walker.floor)
	local pots = tendingSpots(visit, graph, buildings)
	if #pots == 0 then
		return
	end
	local last = 0
	while walker.model.Parent do
		local pick = math.random(1, #pots)
		if #pots > 1 and pick == last then
			pick = pick % #pots + 1
		end
		last = pick
		local pot = pots[pick]
		if walkGraph(walker, graph, pot.spot, visit.speed) then
			if pot.face.Magnitude > 1e-3 then
				turnTo(walker, pot.face)
			end
			linger(walker, randomIn(visit.tend))
		end
		task.wait()
	end
end

local function runPier(walker: Walker, pier: PierRoute)
	while walker.model.Parent do
		-- Fish at the pier's end.
		local flat = Vector3.new(walker.position.X - pier.spot.X, 0, walker.position.Z - pier.spot.Z)
		if flat.Magnitude > 0.5 then
			walkTo(walker, pier.spot, pier.speed)
		end
		turnTo(walker, pier.facing)
		linger(walker, randomIn(pier.fish))
		-- A stroll up the pier and back.
		for _, point in pier.stroll do
			walkTo(walker, point, pier.speed)
			linger(walker, randomIn({ 2, 4 }))
		end
	end
end

--[ Setup ]--

local function startWalker(model: Model, buildings: Instance)
	local routeName = model:GetAttribute(ROUTE_ATTRIBUTE)
	local chosen = if type(routeName) == "string" then ROUTES[routeName] else nil
	if not chosen then
		return
	end
	local humanoid = model:WaitForChild("Humanoid", FIND_TIMEOUT_SECONDS)
	local root = model:WaitForChild("HumanoidRootPart", FIND_TIMEOUT_SECONDS)
	if not (humanoid and humanoid:IsA("Humanoid") and root and root:IsA("BasePart")) then
		return
	end
	-- The life controller loosens the rig first; until then the limbs are
	-- anchored and would not follow the root.
	local waited = 0
	while not LobbyNpcLifeController:SetRestRoot(model, root.CFrame) do
		waited += task.wait(0.25)
		if waited > SETUP_TIMEOUT_SECONDS or not model.Parent then
			return
		end
	end
	local animator = humanoid:FindFirstChildOfClass("Animator")
	if not animator then
		return
	end
	local look = root.CFrame.LookVector
	local start = root.Position
	local walker: Walker = {
		model = model,
		root = root,
		walk = loadTrack(animator, WALK_ANIMATION, Enum.AnimationPriority.Movement, true),
		wave = loadTrack(animator, WAVE_ANIMATION, Enum.AnimationPriority.Action, false),
		position = start,
		floor = floorNear(start.X, start.Z, start.Y - HIP_HEIGHT) or (start.Y - HIP_HEIGHT),
		yaw = yawOf(Vector3.new(look.X, 0, look.Z)),
		height = HIP_HEIGHT,
	}
	if chosen.kind == "loop" then
		runLoop(walker, chosen :: LoopRoute)
	elseif chosen.kind == "visit" then
		runVisit(walker, chosen :: VisitRoute, buildings)
	else
		runPier(walker, chosen :: PierRoute)
	end
end

--[ Lifecycle ]--

function LobbyNpcWanderController.Start(_self: typeof(LobbyNpcWanderController))
	task.spawn(function()
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, FIND_TIMEOUT_SECONDS)
		local folder = ignore and ignore:WaitForChild(NPC_FOLDER_NAME, FIND_TIMEOUT_SECONDS)
		local map = ignore and ignore:WaitForChild(MAP_NAME, FIND_TIMEOUT_SECONDS)
		local buildings = map and map:WaitForChild(BUILDINGS_NAME, FIND_TIMEOUT_SECONDS)
		if not (folder and buildings) then
			return
		end
		floorParams.FilterDescendantsInstances = { buildings, workspace.Terrain }
		solidParams.FilterDescendantsInstances = { buildings }
		solidOverlap.FilterDescendantsInstances = { buildings }
		local rings = ignore:WaitForChild(RINGS_FOLDER_NAME, RINGS_WAIT_SECONDS)
		if rings then
			for _, ring in rings:GetChildren() do
				local radius = ring:GetAttribute(RING_RADIUS_ATTRIBUTE)
				if ring:IsA("Model") and type(radius) == "number" then
					local center = ring:GetPivot().Position
					table.insert(noGo, { center = Vector2.new(center.X, center.Z), radius = radius + RING_MARGIN })
				end
			end
		end
		local started: { [Model]: boolean } = {}
		local function add(child: Instance)
			if child:IsA("Model") and not started[child] and child:GetAttribute(ROUTE_ATTRIBUTE) ~= nil then
				started[child] = true
				task.spawn(startWalker, child, buildings)
			end
		end
		for _, child in folder:GetChildren() do
			add(child)
		end
		folder.ChildAdded:Connect(add)
	end)
end

return LobbyNpcWanderController
