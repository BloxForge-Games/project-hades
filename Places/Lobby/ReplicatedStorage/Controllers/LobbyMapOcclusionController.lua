--!strict
--[[
	Module: LobbyMapOcclusionController.lua
	Description:
	Keeps the local player readable behind the hub's map (2026-11-11), on
	this client only. Watches two folders under
	workspace.IgnoreInstances.Map:

	  BUILDINGS  Map.Buildings. While any visible part of one sits between
	             the camera and the player, the player's character gets a
	             see-through white wash drawn over everything
	             (MapOcclusionHighlight, AlwaysOnTop, the dungeon
	             occlusion look), and (2026-12-19) the whole house that
	             part belongs to fades out (HOUSE_FADE_TRANSPARENCY), the
	             way isometric games clear a building off the player,
	             leaving a faint outline of it (HOUSE_OUTLINE_*): in over
	             HOUSE_FADE_IN, back over HOUSE_FADE_OUT once it has not
	             covered them for HOUSE_RELEASE_SECONDS. A house is the
	             outermost model the part sits in, and only a big one
	             fades (STRUCTURE_MIN_HEIGHT / _WIDTH, 2026-12-20): lamps,
	             fences and crates never do. Fading is
	             LocalTransparencyModifier, so it stays on this client and
	             rays still meet the house.
	  TREES      Map.Tree (each direct child of the folder is a tree) and
	             (2026-12-20) the town's Tree_* models under Buildings, its
	             two halves faded apart. The canopy (Leaves or Canopy_*, to
	             max(authored, LEAVES_FADE_TRANSPARENCY)) while it covers
	             the player or (2026-12-21) sits near the camera and fills
	             LEAVES_SCREEN_SHARE of the screen over the player; the
	             trunk and its decor (to max(authored,
	             TRUNK_FADE_TRANSPARENCY)) only while the trunk covers the
	             player. Either covering also lights the same wash. Each
	             comes back TREE_RELEASE_SECONDS after it stops.
	             Covering is tested against the tree's shape
	             (LEAVES_SHAPE_SCALE, TRUNK_CLEARANCE), not the canopy's
	             collision box.
	  WIND       Every "Leaves" part under Map.Tree gets the WindShake tag
	             (WindShakeController sways tagged parts; a tag on the tree
	             Model itself does nothing). Leaves added later are tagged
	             too. Per-part WindPower / WindSpeed attributes still tune
	             the sway.

	Buildings (2026-12-19, the new town): a ray from the camera to the
	head, the chest and the legs, every CHECK_INTERVAL. A solid part
	counts when the ray meets it more than COVER_CLEARANCE studs short of
	the body (the floor underfoot or a crate leant on is not cover). Parts
	authored fully invisible (the town's boundary walls, effect volumes)
	are seen through. Walk-through dressing (grass, moss, leaf piles) never
	answers rays in the hub, so it never counts; walk-through parts
	OVERHEAD (canopies, beams: big, their bottom above the player's head)
	are tested by shape instead (overheadCovers).

	Cost (2026-11-14): each tree's Leaves and trunk parts are listed once
	(treeRecord) and dropped when the Tree folder changes. A canopy or
	trunk whose bounding sphere the camera-to-player line misses is not
	tested, and a canopy whose on-screen rectangle is under
	LEAVES_SCREEN_SHARE is not outlined. Both skips are exact: they only
	reject what the full test would reject. The check used to walk every
	tree's descendants, cast three rays at every trunk and outline every
	canopy through the engine's projection, 20 times a second.
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local MAP_NAME = "Map"
local BUILDINGS_NAME = "Buildings"
local TREES_NAME = "Tree"
local LEAVES_NAME = "Leaves"
local WIND_SHAKE_TAG = "WindShake"
local MAP_WAIT_SECONDS = 30

-- How often the camera is checked.
local CHECK_INTERVAL = 1 / 20
-- Performance pass (2026-12-20): a tree farther than this from both the
-- camera and the player can neither cover the player nor fill the screen,
-- so it is not tested.
local TREE_CHECK_DISTANCE = 110
-- A change under Buildings (a part added or removed) clears the caches
-- this long after the first one, once, not on every change.
local INVALIDATE_DELAY = 0.5
-- The points checked, relative to the HumanoidRootPart: head, chest, legs.
-- (The legs at -1.5, not -2.5: that sat level with the floor.)
local BODY_OFFSETS = { Vector3.new(0, 1.5, 0), Vector3.new(0, 0, 0), Vector3.new(0, -1.5, 0) }
-- Trees also test a ring of points this far around the head and the root
-- (2026-12-21), across the screen (camera right and up), so a canopy just
-- grazing the player's outline counts and nothing farther off does.
local TREE_RING_RADIUS = 1.5
-- A part at least this transparent (as authored) never covers anyone.
local INVISIBLE_TRANSPARENCY = 0.95
-- A solid part met this close to the body is where the player stands or
-- leans, not cover.
local COVER_CLEARANCE = 1.5
-- Invisible parts a single ray looks through before giving up.
local MAX_SEE_THROUGH = 6
-- Walk-through parts that can cover the player: at least this big on
-- their longest side, their bottom at least OVERHEAD_ABOVE_ROOT above the
-- HumanoidRootPart, tested as the ellipsoid inside their box shrunk to
-- OVERHEAD_SHAPE_SCALE.
local OVERHEAD_MIN_SIZE = 6
local OVERHEAD_ABOVE_ROOT = 2
local OVERHEAD_SHAPE_SCALE = 0.85

-- A faded tree's parts go to at least these (2026-11-11: one 0.6, then
-- 0.75, for the whole tree hid the player under a dark canopy at night):
-- the Leaves nearly gone, the trunk and its decor half see-through
-- (2026-12-20: trunk 0.7, was 0.5). Later the same day: trees stay more
-- solid than houses (HOUSE_FADE_TRANSPARENCY 0.85), leaves 0.75 (was
-- 0.95) and trunk 0.6. (2026-12-21: more see-through when a tree does
-- fade, leaves 0.88, was 0.75; trunk 0.75, was 0.6.)
local LEAVES_FADE_TRANSPARENCY = 0.88
local TRUNK_FADE_TRANSPARENCY = 0.75
-- A tree also fades, with no wash on the player, while its canopy fills
-- at least this share of the screen (2026-11-11: a canopy right under
-- the camera covering half the view while the player stood clear of it).
-- The share is the Leaves box's on-screen outline, clipped to the screen
-- (canopyFillsView).
local LEAVES_SCREEN_SHARE = 0.2
-- (2026-12-21) The share alone faded trees nowhere near the player: the
-- box's outline overstates the canopy, so any big tree level with or
-- behind the player, anywhere on screen, passed 0.2 (a pine up-screen-left
-- of the player faded). Now the canopy must also be near the camera, its
-- centre less than LEAVES_NEAR_FRACTION of the player's depth in front of
-- it, and its outline must reach within LEAVES_CHARACTER_MARGIN (a share
-- of the screen height) of the player on screen.
local LEAVES_NEAR_FRACTION = 0.7
local LEAVES_CHARACTER_MARGIN = 0.05
-- Trees are tested against their SHAPE, not their parts' collision: the
-- leaves mesh is Box fidelity (a 40-stud block of air around the canopy)
-- and the trunk's hull takes in its roots, so a ray test faded a tree the
-- moment the player stood beside it. The canopy is the ellipsoid inside
-- the Leaves part's box, shrunk to LEAVES_SHAPE_SCALE; a trunk (a part
-- named "...Trunk") is raycast alone, on its own collision geometry
-- (segmentHitsTrunk), and a hit within TRUNK_CLEARANCE studs of the point
-- checked does not count.
local LEAVES_SHAPE_SCALE = 0.85
local TRUNK_CLEARANCE = 1.5
-- The canopy box's corners, for its screen outline.
local BOX_CORNERS: { Vector3 } = {}
for _, x in { -1, 1 } do
	for _, y in { -1, 1 } do
		for _, z in { -1, 1 } do
			table.insert(BOX_CORNERS, Vector3.new(x, y, z))
		end
	end
end
-- Its twelve edges (corner pairs differing on one axis), and the depth
-- in front of the camera it is clipped at.
local BOX_EDGES: { { number } } = {}
for a = 1, 8 do
	for b = a + 1, 8 do
		local difference = BOX_CORNERS[a] - BOX_CORNERS[b]
		if math.abs(difference.X) + math.abs(difference.Y) + math.abs(difference.Z) == 2 then
			table.insert(BOX_EDGES, { a, b })
		end
	end
end
local NEAR_DEPTH = 0.5
local trunkParams = RaycastParams.new()
trunkParams.FilterType = Enum.RaycastFilterType.Include
-- The fade in and out (2026-11-11: a Sine; 2026-12-20: 0.25 s, was 0.5;
-- later that day 0.6 s, longer and smoother).
local TREE_FADE_TWEEN = TweenInfo.new(0.6, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut)
-- A canopy or trunk stays faded this long after the last check that
-- wanted it faded, so walking along its edge does not strobe it.
-- (2026-12-21: 0.3 s, was 0.5; a wrongly faded tree came back slowly.)
local TREE_RELEASE_SECONDS = 0.3

-- The wash behind buildings: the dungeons' occlusion look (white fill at
-- 0.65, no outline, drawn through walls).
local HIGHLIGHT_NAME = "MapOcclusionHighlight"
local HIGHLIGHT_COLOR = Color3.fromRGB(255, 255, 255)
local HIGHLIGHT_FILL_TRANSPARENCY = 0.65

-- The house fade (2026-12-19). Only big structures fade (2026-12-20:
-- lamps, fences and crates vanished too): a structure is the outermost
-- model a part sits in (a whole building, not one of its pieces, so the
-- building fades as one), and it fades only if its box is at least
-- STRUCTURE_MIN_HEIGHT tall and STRUCTURE_MIN_WIDTH across, and no wider
-- than STRUCTURE_MAX_WIDTH (the cliffs and base plates).
local STRUCTURE_MIN_HEIGHT = 14
local STRUCTURE_MIN_WIDTH = 10
local STRUCTURE_MAX_WIDTH = 160
-- The new town's trees (2026-12-20): Tree_* models under Buildings, a
-- Canopy_* and a Trunk_* part each. They take the TREES path, not the
-- house fade.
local TREE_PATTERN = "^Tree_"
local CANOPY_PREFIX = "Canopy"
-- Fully out (2026-12-20, was 0.92). A house is a few huge MeshParts, one
-- per material, all overlapping; drawn see-through, the engine sorts them
-- per part, not per pixel, so as the camera moved the wood and wall
-- layers kept swapping in front of each other (the "snapping"). Faded
-- almost fully (0.97) that could not be seen, but the user preferred the
-- house still showing (2026-12-20): 0.75, then 0.9, then 0.94 with
-- faster fades (in 0.12 s, out 0.22 s); no outline. Then (2026-12-20)
-- 0.85 with the slower fades back (in 0.2 s, out 0.35 s). The
-- swapping can still show at any part-way fade; it is the engine's.
-- (2026-12-21: stronger again, 0.97; was 0.92, 0.85, and 0.94 first.)
local HOUSE_FADE_TRANSPARENCY = 0.97
local HOUSE_OUTLINE_ENABLED = false
-- Longer and smoother (2026-12-20, later): in 0.45 s, out 0.7 s.
local HOUSE_FADE_IN = 0.45
local HOUSE_FADE_OUT = 0.7
local HOUSE_OUTLINE_COLOR = Color3.fromRGB(255, 255, 255)
local HOUSE_OUTLINE_TRANSPARENCY = 0.55
-- An arch, a gate or a lone wall never fades (2026-12-20: the
-- training-ground gate): a structure no deeper than this across its
-- thinner side. (Before, only standing under one kept it, which also kept
-- the blacksmith's house, its forge being open under its roof.)
local ARCH_MAX_DEPTH = 8
local HOUSE_RELEASE_SECONDS = 0.4
-- A structure with this attribute set never fades (set in the place).
local NO_FADE_ATTRIBUTE = "NoOcclusionFade"

--[ Module ]--

local LobbyMapOcclusionController = {
	Name = "LobbyMapOcclusionController",
}

local player = Players.LocalPlayer

local buildingsFolder: Instance? = nil
local treesFolder: Instance? = nil

-- Each part's authored transparency, cached the first time it is faded.
local authored: { [BasePart]: number } = {}
-- Faded canopies and faded trunks, apart (2026-11-11: a canopy filling
-- the screen faded the trunk beside the player too): os.clock() of the
-- last check that wanted each one faded.
local fadedLeaves: { [Instance]: number } = {}
local fadedTrunks: { [Instance]: number } = {}

local highlight: Highlight? = nil

-- Fading houses: how far faded (0..1), until when they are held, and
-- everything in them that fades.
type HouseFade = {
	amount: number,
	heldUntil: number,
	members: { BasePart | Decal },
	outline: Highlight,
}
local houseFades: { [Instance]: HouseFade } = {}
-- Which structure each covering part fades (false: none, it is small or
-- a tree), and whether each structure is big enough to fade.
local houseOfPart: { [BasePart]: Instance | false } = {}
local structureIsBig: { [Instance]: boolean } = {}
-- Each big structure's box, cached with structureIsBig.
type Box = { cframe: CFrame, size: Vector3 }
local structureBox: { [Instance]: Box } = {}
-- Pieces built onto a structure (2026-12-20: a house's doors, frames and
-- chimneys are their own small models and stayed solid while it faded):
-- every structure under Buildings, and for each, the big structure it is
-- wholly inside (ATTACH_MARGIN of slack), if any, which it fades with.
-- nil until worked out, cleared when Buildings changes.
local ATTACH_MARGIN = 1
-- The big structures are bucketed in a flat grid of GRID_CELL studs, so a
-- piece only tests the ones near it (all against all took 90 ms).
local GRID_CELL = 32
local hostOf: { [Instance]: Instance }? = nil
local attachedTo: { [Instance]: { Instance } } = {}
-- Every tree: the Tree folder's children and the town's Tree_* models.
-- nil until listed, cleared when either folder changes.
local treeList: { Instance }? = nil
-- Each tree's centre (its pivot), for the distance skip; false when it has
-- none (a Folder), so it is always tested.
local treeCentre: { [Instance]: Vector3 | false } = {}
-- When the caches are due to be cleared (os.clock()), or nil.
local invalidateAt: number? = nil

-- The walk-through parts under Buildings big enough to cover the player
-- (see OVERHEAD_MIN_SIZE); nil until listed, cleared when Buildings
-- changes.
local overheadParts: { BasePart }? = nil
local coverParams = RaycastParams.new()
coverParams.FilterType = Enum.RaycastFilterType.Include

-- A tree's parts, listed once: every Leaves part, every trunk, and the
-- Leaves part its screen outline is taken from. Emptied when anything
-- under the Tree folder is added or removed.
type TreeRecord = {
	leaves: { BasePart },
	trunks: { BasePart },
	outline: BasePart?,
}
local treeRecords: { [Instance]: TreeRecord } = {}

--[ Helpers ]--

-- A canopy part: the old trees' Leaves, the town trees' Canopy_*.
local function isLeaves(part: Instance): boolean
	return part.Name == LEAVES_NAME or string.sub(part.Name, 1, #CANOPY_PREFIX) == CANOPY_PREFIX
end

local function authoredTransparency(part: BasePart): number
	local cached = authored[part]
	if cached then
		return cached
	end
	return part.Transparency
end

-- Fades (or restores) one half of `tree`: its Leaves, or everything
-- else (the trunk and its decor).
local function setTreeFaded(tree: Instance, leaves: boolean, faded: boolean)
	local fadeTo = if leaves then LEAVES_FADE_TRANSPARENCY else TRUNK_FADE_TRANSPARENCY
	for _, descendant in tree:GetDescendants() do
		if descendant:IsA("BasePart") and isLeaves(descendant) == leaves then
			if authored[descendant] == nil then
				authored[descendant] = descendant.Transparency
			end
			local base = authored[descendant]
			local goal = if faded then math.max(base, fadeTo) else base
			if descendant.Transparency ~= goal then
				TweenService:Create(descendant, TREE_FADE_TWEEN, { Transparency = goal }):Play()
			end
		end
	end
end

-- Marks one half of `tree` as wanted faded this check.
local function holdFaded(faded: { [Instance]: number }, tree: Instance, leaves: boolean, now: number)
	if faded[tree] == nil then
		setTreeFaded(tree, leaves, true)
	end
	faded[tree] = now
end

-- Restores the halves no check has wanted faded for TREE_RELEASE_SECONDS.
local function releaseFaded(faded: { [Instance]: number }, leaves: boolean, now: number)
	for tree, lastSeen in faded do
		if now - lastSeen > TREE_RELEASE_SECONDS or tree.Parent == nil then
			faded[tree] = nil
			if tree.Parent then
				setTreeFaded(tree, leaves, false)
			end
		end
	end
end

-- Whether the segment from `from` to `to` passes through the ellipsoid
-- at `cframe` with semi-axes `radii`.
local function segmentHitsEllipsoid(from: Vector3, to: Vector3, cframe: CFrame, radii: Vector3): boolean
	local a = cframe:PointToObjectSpace(from) / radii
	local b = cframe:PointToObjectSpace(to) / radii
	local d = b - a
	local dd = d:Dot(d)
	if dd < 1e-9 then
		return a.Magnitude <= 1
	end
	-- The closest point on the segment to the centre, inside the unit sphere.
	local t = math.clamp(-a:Dot(d) / dd, 0, 1)
	return (a + d * t).Magnitude <= 1
end

-- Whether the trunk `part` is between `from` (the camera) and `to`: a
-- ray against the trunk alone (2026-11-11; an upright column from its box
-- was wide enough with the roots to catch a player standing beside it).
-- The trunk's own collision geometry follows its mesh; a hit within
-- TRUNK_CLEARANCE of the player is the player's own spot, not cover.
local function segmentHitsTrunk(from: Vector3, to: Vector3, part: BasePart): boolean
	trunkParams.FilterDescendantsInstances = { part }
	local delta = to - from
	local hit = workspace:Raycast(from, delta, trunkParams)
	return hit ~= nil and (to - hit.Position).Magnitude > TRUNK_CLEARANCE
end

-- `tree`'s Leaves and trunk parts (see TreeRecord), listed on first use.
local function treeRecord(tree: Instance): TreeRecord
	local record = treeRecords[tree]
	if record then
		return record
	end
	local made: TreeRecord = {
		leaves = {},
		trunks = {},
		outline = nil,
	}
	for _, part in tree:GetDescendants() do
		if not part:IsA("BasePart") then
			continue
		end
		if isLeaves(part) then
			table.insert(made.leaves, part)
			made.outline = made.outline or part
		elseif string.find(string.lower(part.Name), "trunk", 1, true) ~= nil then
			table.insert(made.trunks, part)
		end
	end
	treeRecords[tree] = made
	return made
end

-- The distance from `point` to the segment `from`..`to`.
local function distanceToSegment(point: Vector3, from: Vector3, to: Vector3): number
	local d = to - from
	local dd = d:Dot(d)
	if dd < 1e-9 then
		return (point - from).Magnitude
	end
	local t = math.clamp((point - from):Dot(d) / dd, 0, 1)
	return (from + d * t - point).Magnitude
end

-- Whether `tree`'s canopy, and whether its trunk, sits between `from`
-- (the camera) and any of `points`. A part whose bounding sphere the
-- segment misses is skipped: neither test could hit it.
local function treeCovers(tree: Instance, from: Vector3, points: { Vector3 }): (boolean, boolean)
	local record = treeRecord(tree)
	local leavesCover, trunkCovers = false, false
	for _, part in record.leaves do
		local cframe = part.CFrame
		local centre = cframe.Position
		local radii = part.Size / 2 * LEAVES_SHAPE_SCALE
		local reach = math.max(radii.X, radii.Y, radii.Z)
		for _, point in points do
			if distanceToSegment(centre, from, point) <= reach and segmentHitsEllipsoid(from, point, cframe, radii) then
				leavesCover = true
				break
			end
		end
		if leavesCover then
			break
		end
	end
	for _, part in record.trunks do
		local centre = part.Position
		local reach = part.Size.Magnitude / 2
		for _, point in points do
			if distanceToSegment(centre, from, point) <= reach and segmentHitsTrunk(from, point, part) then
				trunkCovers = true
				break
			end
		end
		if trunkCovers then
			break
		end
	end
	return leavesCover, trunkCovers
end

-- 2D convex hull (monotone chain), counter-clockwise.
local function convexHull(points: { Vector2 }): { Vector2 }
	table.sort(points, function(a: Vector2, b: Vector2)
		return a.X < b.X or (a.X == b.X and a.Y < b.Y)
	end)
	local function cross(o: Vector2, a: Vector2, b: Vector2): number
		return (a.X - o.X) * (b.Y - o.Y) - (a.Y - o.Y) * (b.X - o.X)
	end
	local hull: { Vector2 } = {}
	for _, point in points do
		while #hull >= 2 and cross(hull[#hull - 1], hull[#hull], point) <= 0 do
			table.remove(hull)
		end
		table.insert(hull, point)
	end
	local lowerCount = #hull + 1
	for index = #points - 1, 1, -1 do
		local point = points[index]
		while #hull >= lowerCount and cross(hull[#hull - 1], hull[#hull], point) <= 0 do
			table.remove(hull)
		end
		table.insert(hull, point)
	end
	table.remove(hull)
	return hull
end

-- The four sides of the rectangle 0..size: how far inside each `p` is.
local RECT_EDGES: { (p: Vector2, size: Vector2) -> number } = {
	function(p: Vector2, _size: Vector2): number
		return p.X
	end,
	function(p: Vector2, size: Vector2): number
		return size.X - p.X
	end,
	function(p: Vector2, _size: Vector2): number
		return p.Y
	end,
	function(p: Vector2, size: Vector2): number
		return size.Y - p.Y
	end,
}

-- `polygon` clipped to the rectangle 0..size (Sutherland-Hodgman).
local function clipToRect(polygon: { Vector2 }, size: Vector2): { Vector2 }
	local output = polygon
	for _, inside in RECT_EDGES do
		local input = output
		output = {}
		for index, current in input do
			local previous = input[if index == 1 then #input else index - 1]
			local a, b = inside(previous, size), inside(current, size)
			local currentIn, previousIn = b >= 0, a >= 0
			if currentIn ~= previousIn then
				table.insert(output, previous:Lerp(current, a / (a - b)))
			end
			if currentIn then
				table.insert(output, current)
			end
		end
		if #output == 0 then
			break
		end
	end
	return output
end

local function polygonArea(polygon: { Vector2 }): number
	local area = 0
	for index, current in polygon do
		local nextPoint = polygon[if index == #polygon then 1 else index + 1]
		area += current.X * nextPoint.Y - nextPoint.X * current.Y
	end
	return math.abs(area) / 2
end

-- How far `point` is from the convex `polygon` (0 inside it).
local function distanceToPolygon(polygon: { Vector2 }, point: Vector2): number
	local positive, negative = false, false
	local nearest = math.huge
	for index, a in polygon do
		local b = polygon[if index == #polygon then 1 else index + 1]
		local edge = b - a
		local cross = edge.X * (point.Y - a.Y) - edge.Y * (point.X - a.X)
		if cross > 0 then
			positive = true
		elseif cross < 0 then
			negative = true
		end
		local length = edge:Dot(edge)
		local t = if length < 1e-9 then 0 else math.clamp((point - a):Dot(edge) / length, 0, 1)
		nearest = math.min(nearest, (a + edge * t - point).Magnitude)
	end
	if not (positive and negative) then
		return 0
	end
	return nearest
end

-- Whether `tree`'s canopy fills the view over the player: near the camera
-- (LEAVES_NEAR_FRACTION), covering LEAVES_SCREEN_SHARE of the screen, and
-- reaching the player on screen (LEAVES_CHARACTER_MARGIN). The share is
-- the Leaves part's box projected, its outline (convex hull of the eight
-- corners) clipped to the screen. The canopy mesh fills nearly all of its
-- box (2026-11-11: an ellipsoid inside it read a canopy over half the view
-- as 6%).
local function canopyFillsView(tree: Instance, camera: Camera, characterAt: Vector3): boolean
	local leaves = treeRecord(tree).outline
	if not leaves then
		return false
	end
	local viewport = camera.ViewportSize
	if viewport.X <= 0 or viewport.Y <= 0 then
		return false
	end
	local half = leaves.Size / 2
	local cframe = leaves.CFrame
	local cameraCFrame = camera.CFrame
	-- The player in camera space; the canopy must sit well in front of
	-- them (2026-12-21), not beside or behind.
	local character = cameraCFrame:PointToObjectSpace(characterAt)
	local characterDepth = -character.Z
	if characterDepth <= NEAR_DEPTH then
		return false
	end
	-- The box in camera space. One wholly behind the camera draws nothing.
	local inCamera = cameraCFrame:ToObjectSpace(cframe)
	if -inCamera.Position.Z > characterDepth * LEAVES_NEAR_FRACTION then
		return false
	end
	if -inCamera.Position.Z + half.Magnitude < NEAR_DEPTH then
		return false
	end
	-- Corners in camera space, depth = distance in front of the camera.
	local points: { Vector3 } = {}
	local depths: { number } = {}
	for index, corner in BOX_CORNERS do
		local local_ = inCamera * (corner * half)
		points[index] = local_
		depths[index] = -local_.Z
	end
	-- The box clipped at the near plane: the corners in front, and where
	-- each edge crosses the plane. (A corner behind the camera projects
	-- nonsense; this box is often beside the camera, part behind it.)
	local front: { Vector3 } = {}
	for index, point in points do
		if depths[index] >= NEAR_DEPTH then
			table.insert(front, point)
		end
	end
	for _, edge in BOX_EDGES do
		local da, db = depths[edge[1]], depths[edge[2]]
		if (da >= NEAR_DEPTH) ~= (db >= NEAR_DEPTH) then
			table.insert(front, points[edge[1]]:Lerp(points[edge[2]], (NEAR_DEPTH - da) / (db - da)))
		end
	end
	if #front == 0 then
		return false
	end
	-- Onto the screen, by the camera's own projection (the points are
	-- already in its space; this is WorldToViewportPoint without the
	-- trip back to world space and one engine call a point).
	local focal = viewport.Y / 2 / math.tan(math.rad(camera.FieldOfView) / 2)
	local projected: { Vector2 } = {}
	local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
	for _, point in front do
		local scale = focal / -point.Z
		local x = viewport.X / 2 + point.X * scale
		local y = viewport.Y / 2 - point.Y * scale
		table.insert(projected, Vector2.new(x, y))
		minX, minY, maxX, maxY = math.min(minX, x), math.min(minY, y), math.max(maxX, x), math.max(maxY, y)
	end
	-- The outline lies inside the points' on-screen rectangle: one too
	-- small to reach LEAVES_SCREEN_SHARE needs no outline.
	local width = math.min(maxX, viewport.X) - math.max(minX, 0)
	local height = math.min(maxY, viewport.Y) - math.max(minY, 0)
	if width <= 0 or height <= 0 or width * height < LEAVES_SCREEN_SHARE * viewport.X * viewport.Y then
		return false
	end
	local outline = clipToRect(convexHull(projected), viewport)
	if #outline < 3 then
		return false
	end
	if polygonArea(outline) / (viewport.X * viewport.Y) < LEAVES_SCREEN_SHARE then
		return false
	end
	local characterScale = focal / characterDepth
	local onScreenX = viewport.X / 2 + character.X * characterScale
	local onScreenY = viewport.Y / 2 - character.Y * characterScale
	local onScreen = Vector2.new(onScreenX, onScreenY)
	return distanceToPolygon(outline, onScreen) <= LEAVES_CHARACTER_MARGIN * viewport.Y
end

-- The solid, visible part under Buildings between the camera and
-- `point` (see COVER_CLEARANCE), if any; Terrain counts as cover but is
-- returned as nil. Invisible parts are looked through.
local function solidCovers(from: Vector3, point: Vector3): (boolean, BasePart?)
	local origin = from
	for _ = 1, MAX_SEE_THROUGH do
		local delta = point - origin
		local hit = workspace:Raycast(origin, delta, coverParams)
		if not hit then
			return false, nil
		end
		if (point - hit.Position).Magnitude <= COVER_CLEARANCE then
			return false, nil
		end
		local part = hit.Instance
		if part:IsA("Terrain") or not part:IsA("BasePart") then
			return true, nil
		end
		if authoredTransparency(part) < INVISIBLE_TRANSPARENCY then
			return true, part
		end
		-- An invisible part: carry on just past it.
		origin = hit.Position + delta.Unit * 0.05
	end
	return false, nil
end

local function isTree(instance: Instance): boolean
	return instance:IsA("Model") and string.match(instance.Name, TREE_PATTERN) ~= nil
end

-- Whether `structure` (a model or a loose part) is big enough to fade.
local function isBig(structure: Instance): boolean
	local known = structureIsBig[structure]
	if known ~= nil then
		return known
	end
	local size = Vector3.zero
	local cframe = CFrame.identity
	if structure:IsA("Model") then
		cframe, size = structure:GetBoundingBox()
	elseif structure:IsA("BasePart") then
		cframe, size = structure.CFrame, structure.Size
	end
	structureBox[structure] = { cframe = cframe, size = size }
	local width = math.max(size.X, size.Z)
	local big = size.Y >= STRUCTURE_MIN_HEIGHT
		and width >= STRUCTURE_MIN_WIDTH
		and width <= STRUCTURE_MAX_WIDTH
		and math.min(size.X, size.Z) > ARCH_MAX_DEPTH
	structureIsBig[structure] = big
	return big
end

-- Whether `structure` has anything to see. The map's invisible hitboxes
-- and climb blockers are big, and pieces of a house used to go with one
-- of them instead of the house, so they never faded (2026-12-20).
local function isSeen(structure: Instance): boolean
	if structure:IsA("BasePart") then
		return structure.Transparency < INVISIBLE_TRANSPARENCY
	end
	for _, descendant in structure:GetDescendants() do
		if descendant:IsA("BasePart") and descendant.Transparency < INVISIBLE_TRANSPARENCY then
			return true
		end
	end
	return false
end

-- Every structure's host (see hostOf), worked out once: each small
-- structure goes with the smallest big one whose box holds all of its own.
local function hosts(): { [Instance]: Instance }
	local cached = hostOf
	if cached then
		return cached
	end
	local made: { [Instance]: Instance } = {}
	table.clear(attachedTo)
	local structures: { Instance } = {}
	local function walk(parent: Instance)
		for _, child in parent:GetChildren() do
			if child:IsA("Model") or child:IsA("BasePart") then
				if not isTree(child) and isSeen(child) then
					table.insert(structures, child)
				end
			elseif not child:IsA("Script") then
				walk(child)
			end
		end
	end
	if buildingsFolder then
		walk(buildingsFolder)
	end
	local grid: { [Vector2]: { Instance } } = {}
	local function cellOf(position: Vector3): Vector2
		return Vector2.new(math.floor(position.X / GRID_CELL), math.floor(position.Z / GRID_CELL))
	end
	for _, structure in structures do
		if isBig(structure) then
			made[structure] = structure
			local box = structureBox[structure]
			-- Its world extent, flat, from the box's rotated half size.
			local half = box.size / 2 + Vector3.one * ATTACH_MARGIN
			local cframe = box.cframe
			local extentX = math.abs(cframe.RightVector.X) * half.X
				+ math.abs(cframe.UpVector.X) * half.Y
				+ math.abs(cframe.LookVector.X) * half.Z
			local extentZ = math.abs(cframe.RightVector.Z) * half.X
				+ math.abs(cframe.UpVector.Z) * half.Y
				+ math.abs(cframe.LookVector.Z) * half.Z
			local low = cellOf(cframe.Position - Vector3.new(extentX, 0, extentZ))
			local high = cellOf(cframe.Position + Vector3.new(extentX, 0, extentZ))
			for x = low.X, high.X do
				for z = low.Y, high.Y do
					local key = Vector2.new(x, z)
					local bucket = grid[key] or {}
					table.insert(bucket, structure)
					grid[key] = bucket
				end
			end
		end
	end
	for _, structure in structures do
		if made[structure] then
			continue
		end
		local box = structureBox[structure]
		local half = box.size / 2
		local best: Instance? = nil
		local bestVolume = math.huge
		local nearby: { Instance } = grid[cellOf(box.cframe.Position)] or {}
		for _, host in nearby do
			local hostBox = structureBox[host]
			local hostHalf = hostBox.size / 2 + Vector3.one * ATTACH_MARGIN
			local inside = true
			for _, corner in BOX_CORNERS do
				local at = hostBox.cframe:PointToObjectSpace(box.cframe * (corner * half))
				if math.abs(at.X) > hostHalf.X or math.abs(at.Y) > hostHalf.Y or math.abs(at.Z) > hostHalf.Z then
					inside = false
					break
				end
			end
			local volume = hostBox.size.X * hostBox.size.Y * hostBox.size.Z
			if inside and volume < bestVolume then
				best, bestVolume = host, volume
			end
		end
		if best then
			made[structure] = best
			local list = attachedTo[best] or {}
			table.insert(list, structure)
			attachedTo[best] = list
		end
	end
	hostOf = made
	return made
end

-- What fades with `part`: the big structure it belongs to (its outermost
-- model or loose part if that is big, else the big structure it is built
-- onto), if any. Trees never.
local function houseOf(part: BasePart): Instance?
	local known = houseOfPart[part]
	if known == false then
		return nil
	elseif known then
		return known :: Instance
	end
	local structure: Instance = part
	local current = part.Parent
	while current and current ~= buildingsFolder and current:IsA("Model") do
		structure = current
		current = current.Parent
	end
	-- A structure marked NoOcclusionFade (in the place: the green-roofed
	-- house on the cliff edge, 2026-12-20) never fades, nor what is built
	-- onto it.
	local found = if isTree(structure) then nil else hosts()[structure]
	if found and found:GetAttribute(NO_FADE_ATTRIBUTE) then
		found = nil
	end
	houseOfPart[part] = found or false
	return found
end

-- Every tree: the Tree folder's children, and Tree_* models under
-- Buildings (not looking inside a tree).
local function listTrees(): { Instance }
	local cached = treeList
	if cached then
		return cached
	end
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
	treeList = list
	return list
end

-- Keeps `house` faded until HOUSE_RELEASE_SECONDS from `now`.
local function holdHouse(house: Instance, now: number)
	local fade = houseFades[house]
	if not fade then
		local members: { BasePart | Decal } = {}
		local function gather(structure: Instance)
			local candidates = structure:GetDescendants()
			table.insert(candidates, structure)
			for _, member in candidates do
				if member:IsA("BasePart") or member:IsA("Decal") then
					table.insert(members, member)
				end
			end
		end
		gather(house)
		local pieces: { Instance } = attachedTo[house] or {}
		for _, piece in pieces do
			gather(piece)
		end
		local outline = Instance.new("Highlight")
		outline.Enabled = HOUSE_OUTLINE_ENABLED
		outline.Name = "OcclusionOutline"
		outline.Adornee = house
		outline.DepthMode = Enum.HighlightDepthMode.Occluded
		outline.FillTransparency = 1
		outline.OutlineColor = HOUSE_OUTLINE_COLOR
		outline.OutlineTransparency = 1
		outline.Parent = house
		fade = { amount = 0, heldUntil = now, members = members, outline = outline }
		houseFades[house] = fade
	end
	assert(fade, "fade")
	fade.heldUntil = now + HOUSE_RELEASE_SECONDS
end

local function smooth(x: number): number
	return x * x * (3 - 2 * x)
end

-- Eases every held house toward faded and every released one back.
local function stepHouses(deltaTime: number)
	local now = os.clock()
	for house, fade in houseFades do
		local held = now < fade.heldUntil and house.Parent ~= nil
		local before = fade.amount
		if held then
			fade.amount = math.min(1, fade.amount + deltaTime / HOUSE_FADE_IN)
		else
			fade.amount = math.max(0, fade.amount - deltaTime / HOUSE_FADE_OUT)
		end
		if fade.amount ~= before then
			local eased = smooth(fade.amount)
			local modifier = HOUSE_FADE_TRANSPARENCY * eased
			for _, member in fade.members do
				(member :: any).LocalTransparencyModifier = modifier
			end
			fade.outline.OutlineTransparency = 1 - (1 - HOUSE_OUTLINE_TRANSPARENCY) * eased
		end
		if fade.amount <= 0 and not held then
			fade.outline:Destroy()
			houseFades[house] = nil
		end
	end
end

local function listOverheadParts(buildings: Instance): { BasePart }
	local list = {}
	for _, descendant in buildings:GetDescendants() do
		if
			descendant:IsA("BasePart")
			and not descendant.CanCollide
			and descendant.Transparency < INVISIBLE_TRANSPARENCY
			and math.max(descendant.Size.X, descendant.Size.Y, descendant.Size.Z) >= OVERHEAD_MIN_SIZE
		then
			table.insert(list, descendant)
		end
	end
	return list
end

-- The big walk-through part above the player (a canopy, a beam) between
-- the camera and any of `points`, if any.
local function overheadCovers(from: Vector3, rootY: number, points: { Vector3 }): BasePart?
	local buildings = buildingsFolder
	if not buildings then
		return nil
	end
	local parts: { BasePart } = overheadParts or listOverheadParts(buildings)
	overheadParts = parts
	for _, part in parts do
		local size = part.Size
		local cframe = part.CFrame
		-- Its lowest point, from its world-aligned extent.
		local halfHeight = (
			math.abs(cframe.UpVector.Y) * size.Y
			+ math.abs(cframe.RightVector.Y) * size.X
			+ math.abs(cframe.LookVector.Y) * size.Z
		) / 2
		if cframe.Position.Y - halfHeight < rootY + OVERHEAD_ABOVE_ROOT then
			continue
		end
		local radii = size / 2 * OVERHEAD_SHAPE_SCALE
		for _, point in points do
			if segmentHitsEllipsoid(from, point, cframe, radii) then
				return part
			end
		end
	end
	return nil
end

local function tagLeaves(instance: Instance)
	if instance.Name == LEAVES_NAME and instance:IsA("BasePart") and not instance:HasTag(WIND_SHAKE_TAG) then
		CollectionService:AddTag(instance, WIND_SHAKE_TAG)
	end
end

local function ensureHighlight(character: Model): Highlight
	local existing = highlight
	if existing and existing.Parent == character then
		return existing
	end
	local made = Instance.new("Highlight")
	made.Name = HIGHLIGHT_NAME
	made.Adornee = character
	made.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	made.FillColor = HIGHLIGHT_COLOR
	made.FillTransparency = HIGHLIGHT_FILL_TRANSPARENCY
	made.OutlineTransparency = 1
	made.Enabled = false
	made.Parent = character
	highlight = made
	return made
end

--[ The check ]--

local function check()
	local character = player.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	local camera = workspace.CurrentCamera
	if not character or not root or not root:IsA("BasePart") or not camera then
		return
	end

	if invalidateAt and os.clock() >= invalidateAt then
		invalidateAt = nil
		hostOf = nil
		overheadParts = nil
		treeList = nil
		table.clear(houseOfPart)
		table.clear(structureIsBig)
		table.clear(structureBox)
		table.clear(treeRecords)
		table.clear(treeCentre)
	end

	local points = table.create(#BODY_OFFSETS)
	for _, offset in BODY_OFFSETS do
		table.insert(points, root.Position + offset)
	end
	local covered = false
	local now = os.clock()
	local cameraAt = camera.CFrame.Position
	if buildingsFolder then
		-- Every point, not just the first covered one: each house in the
		-- way fades.
		for _, point in points do
			local blocked, part = solidCovers(cameraAt, point)
			if blocked then
				covered = true
				local house = part and houseOf(part)
				if house then
					holdHouse(house, now)
				end
			end
		end
		local overhead = overheadCovers(cameraAt, root.Position.Y, points)
		if overhead then
			covered = true
			local house = houseOf(overhead)
			if house then
				holdHouse(house, now)
			end
		end
	end

	-- Trees by shape (see LEAVES_SHAPE_SCALE), each half on its own: the
	-- canopy fades while it covers the player or fills the screen, the
	-- trunk only while IT covers the player. Either covering also lights
	-- the player's wash, so they read under the canopy.
	do
		local from = camera.CFrame.Position
		local playerAt = root.Position
		-- The body points plus a small ring across the screen around the
		-- head and the root (TREE_RING_RADIUS).
		local treePoints = table.clone(points)
		local right = camera.CFrame.RightVector * TREE_RING_RADIUS
		local up = camera.CFrame.UpVector * TREE_RING_RADIUS
		for _, centrePoint in { points[1], points[2] } do
			table.insert(treePoints, centrePoint + right)
			table.insert(treePoints, centrePoint - right)
			table.insert(treePoints, centrePoint + up)
			table.insert(treePoints, centrePoint - up)
		end
		for _, tree in listTrees() do
			local centre = treeCentre[tree]
			if centre == nil then
				local found: Vector3 | false = false
				if tree:IsA("PVInstance") then
					found = tree:GetPivot().Position
				end
				centre = found
				treeCentre[tree] = found
			end
			if
				centre
				and (centre - from).Magnitude > TREE_CHECK_DISTANCE
				and (centre - playerAt).Magnitude > TREE_CHECK_DISTANCE
			then
				continue
			end
			local leavesCover, trunkCovers = treeCovers(tree, from, treePoints)
			local fillsScreen = not leavesCover and canopyFillsView(tree, camera, playerAt)
			if leavesCover or fillsScreen then
				holdFaded(fadedLeaves, tree, true, now)
			end
			-- A town tree's branches are part of its trunk mesh, so one
			-- filling the screen fades its trunk too (2026-12-20).
			if trunkCovers or (fillsScreen and isTree(tree)) then
				holdFaded(fadedTrunks, tree, false, now)
			end
			covered = covered or leavesCover or trunkCovers
		end
	end
	releaseFaded(fadedLeaves, true, now)
	releaseFaded(fadedTrunks, false, now)

	local wash = ensureHighlight(character)
	if wash.Enabled ~= covered then
		wash.Enabled = covered
	end
end

--[ Lifecycle ]--

function LobbyMapOcclusionController.Start(_self: typeof(LobbyMapOcclusionController))
	task.spawn(function()
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, MAP_WAIT_SECONDS)
		local map = ignore and ignore:WaitForChild(MAP_NAME, MAP_WAIT_SECONDS)
		if not map then
			return
		end
		buildingsFolder = map:FindFirstChild(BUILDINGS_NAME)
		treesFolder = map:FindFirstChild(TREES_NAME)

		local buildings = buildingsFolder
		if buildings then
			coverParams.FilterDescendantsInstances = { buildings, workspace.Terrain }
			buildings.DescendantAdded:Connect(function(added: Instance)
				-- A highlight or a readout on a dummy changes no shape.
				if not (added:IsA("BasePart") or added:IsA("Model")) then
					return
				end
				invalidateAt = invalidateAt or os.clock() + INVALIDATE_DELAY
			end)
			buildings.DescendantRemoving:Connect(function(removed: Instance)
				if not (removed:IsA("BasePart") or removed:IsA("Model")) then
					return
				end
				invalidateAt = invalidateAt or os.clock() + INVALIDATE_DELAY
			end)
			RunService.RenderStepped:Connect(stepHouses)
			-- Worked out while the map loads, not on the first fade.
			hosts()
		end

		local trees = treesFolder
		if trees then
			for _, descendant in trees:GetDescendants() do
				tagLeaves(descendant)
			end
			trees.DescendantAdded:Connect(function(descendant: Instance)
				tagLeaves(descendant)
				invalidateAt = invalidateAt or os.clock() + INVALIDATE_DELAY
			end)
			trees.DescendantRemoving:Connect(function()
				invalidateAt = invalidateAt or os.clock() + INVALIDATE_DELAY
			end)
		end

		while true do
			check()
			task.wait(CHECK_INTERVAL)
		end
	end)
end

return LobbyMapOcclusionController
