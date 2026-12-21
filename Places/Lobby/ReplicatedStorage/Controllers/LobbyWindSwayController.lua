--!strict
--[[
	Module: LobbyWindSwayController.lua
	Description:
	The town's wind sway (2026-12-19), on this client only. Ported as-is
	from the new lobby design's own WindShake module (projecthadeslobbyv7),
	so the town moves exactly as it was authored:

	  * Parts (anchored) rock gently around their base, like foliage.
	  * Models sway as ONE piece around the bottom of the whole model, so
	    nothing comes apart.
	  * Anything with Bones (the rigged banners) bends bone by bone, so the
	    movement rolls down the cloth.

	Moves everything tagged "Windshake" (or "windshake"). The shared
	WindShakeController owns the "WindShake" spelling (boatbomber's
	library, driven by workspace.GlobalWind); the two never touch the same
	instance, so nothing is driven twice.

	Only things within RADIUS studs of the camera move, and (2026-12-20,
	the lobby performance pass) only while on screen or near its edge
	(SCREEN_MARGIN); they ease back to rest as they leave. Per instance (attributes on the tagged
	instance):
	  WindPower  multiplier for this object (0.5 calmer, 2 wilder)
	  WindSpeed  multiplier for how fast it moves
	  WindPivot  "Top" for things that HANG (flags on a rope, signs,
	             lanterns): they swing out from their top edge, hinged
	             along their long side. Default: things stand and lean
	             from the bottom.
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local RunService = game:GetService("RunService")

--[ Constants ]--

-- The tag spellings this controller moves (tags are case-sensitive).
local TAGS = { "Windshake", "windshake" }

-- The wind, as the design file tuned it.
local WIND_DIRECTION = Vector3.new(1, 0, 0.35)
local WIND_SPEED = 0.55
local WIND_POWER = 1
local RADIUS = 180

-- Peak lean of a rigid part, swing of a hanging one, and bend per bone, in
-- degrees at WindPower 1 (bones add up down the chain).
local PART_DEGREES = 2.6
local HANG_DEGREES = 6
local BONE_DEGREES = 7
-- Seconds between "who is near the camera" checks.
local RESCAN_EVERY = 0.4
-- How far past the screen's edge (a share of its size) still counts as
-- on screen, so things start swaying before they come into view.
local SCREEN_MARGIN = 0.35
-- Rigid parts moved per frame at most (the rest wait a frame, round-robin).
local MAX_PART_UPDATES = 600
-- How fast an item eases in and out with distance (weight per second).
local EASE_RATE = 1.5
local RENDER_STEP_NAME = "LobbyWindSway"
local UP = Vector3.new(0, 1, 0)

--[ Types ]--

type PartEntry = { part: BasePart, origin: CFrame, base: Vector3, height: number, hinge: Vector3?, key: number }
type BoneEntry = { bone: Bone, depth: number }
type Item = {
	inst: Instance,
	seed: number,
	parts: { PartEntry },
	bones: { BoneEntry },
	anchor: BasePart?,
	power: number,
	speed: number,
	active: boolean,
	-- 0..1, eases in and out with distance.
	weight: number,
	conns: { RBXScriptConnection },
}

--[ Controller ]--

local LobbyWindSwayController = {
	Name = "LobbyWindSwayController",
}

LobbyWindSwayController._items = {} :: { [Instance]: Item }
LobbyWindSwayController._list = {} :: { Item }
LobbyWindSwayController._cursor = 1
LobbyWindSwayController._rescanAt = 0
LobbyWindSwayController._moveParts = {} :: { BasePart }
LobbyWindSwayController._moveCFrames = {} :: { CFrame }

--[ Helpers ]--

local function boneDepth(bone: Bone): number
	local depth, parent = 0, bone.Parent
	while parent and parent:IsA("Bone") do
		depth += 1
		parent = parent.Parent
	end
	return depth
end

-- Where something pivots: the bottom of its box (standing), or the top
-- edge, hinged along its long horizontal side (hanging).
local function pivotOf(cframe: CFrame, size: Vector3, hang: boolean): (Vector3, Vector3?)
	if not hang then
		return (cframe * CFrame.new(0, -size.Y / 2, 0)).Position, nil
	end
	local top = (cframe * CFrame.new(0, size.Y / 2, 0)).Position
	local long = if size.X >= size.Z then cframe.RightVector else cframe.LookVector
	long = Vector3.new(long.X, 0, long.Z)
	if long.Magnitude < 1e-3 then
		long = Vector3.xAxis
	end
	return top, long.Unit
end

local function partEntry(part: BasePart, base: Vector3, height: number, hinge: Vector3?, key: number): PartEntry
	return { part = part, origin = part.CFrame, base = base, height = math.max(height, 1), hinge = hinge, key = key }
end

local function hasTag(inst: Instance): boolean
	for _, tag in TAGS do
		if inst:HasTag(tag) then
			return true
		end
	end
	return false
end

local function collect(item: Item)
	table.clear(item.parts)
	table.clear(item.bones)
	local inst = item.inst
	local hasBones = false
	for _, descendant in inst:GetDescendants() do
		if descendant:IsA("Bone") then
			hasBones = true
			table.insert(item.bones, { bone = descendant, depth = boneDepth(descendant) })
		end
	end
	local hang = inst:GetAttribute("WindPivot") == "Top"
	if inst:IsA("BasePart") then
		item.anchor = inst
		if not hasBones and inst.Anchored then
			local base, hinge = pivotOf(inst.CFrame, inst.Size, hang)
			table.insert(item.parts, partEntry(inst, base, inst.Size.Y, hinge, base.X * 0.05 + base.Z * 0.05))
		end
		return
	end
	-- A model moves as one piece: every part turns about the same pivot by
	-- the same amount. A folder's parts each move on their own.
	local modelBase: Vector3?, modelHinge: Vector3?, modelHeight: number = nil, nil, 0
	if inst:IsA("Model") then
		local cframe, size = inst:GetBoundingBox()
		modelBase, modelHinge = pivotOf(cframe, size, hang)
		modelHeight = size.Y
	end
	for _, descendant in inst:GetDescendants() do
		if descendant:IsA("BasePart") then
			item.anchor = item.anchor or descendant
			-- A rigged mesh bends with its bones instead of rocking whole.
			if not hasBones and descendant.Anchored then
				if modelBase then
					table.insert(item.parts, partEntry(descendant, modelBase, modelHeight, modelHinge, 0))
				else
					local base, hinge = pivotOf(descendant.CFrame, descendant.Size, hang)
					table.insert(
						item.parts,
						partEntry(descendant, base, descendant.Size.Y, hinge, base.X * 0.05 + base.Z * 0.05)
					)
				end
			end
		end
	end
	if inst:IsA("Model") and inst.PrimaryPart then
		item.anchor = inst.PrimaryPart
	end
end

local function restore(item: Item)
	for _, entry in item.parts do
		if entry.part.Parent then
			entry.part.CFrame = entry.origin
		end
	end
	for _, entry in item.bones do
		if entry.bone.Parent then
			entry.bone.Transform = CFrame.identity
		end
	end
end

--[ Private ]--

function LobbyWindSwayController._add(self: typeof(LobbyWindSwayController), inst: Instance)
	if self._items[inst] or not (inst:IsA("BasePart") or inst:IsA("Model") or inst:IsA("Folder")) then
		return
	end
	local item: Item = {
		inst = inst,
		seed = math.random() * 1000,
		parts = {},
		bones = {},
		anchor = nil,
		power = 1,
		speed = 1,
		active = false,
		weight = 0,
		conns = {},
	}
	collect(item)
	local function readAttributes()
		item.power = tonumber(inst:GetAttribute("WindPower")) or 1
		item.speed = tonumber(inst:GetAttribute("WindSpeed")) or 1
	end
	readAttributes()
	table.insert(
		item.conns,
		inst.AttributeChanged:Connect(function(name: string)
			readAttributes()
			if name == "WindPivot" then
				restore(item)
				collect(item)
			end
		end)
	)
	-- Parts or bones added later.
	table.insert(
		item.conns,
		inst.DescendantAdded:Connect(function(descendant: Instance)
			if descendant:IsA("BasePart") or descendant:IsA("Bone") then
				restore(item)
				collect(item)
			end
		end)
	)
	self._items[inst] = item
	table.insert(self._list, item)
end

function LobbyWindSwayController._remove(self: typeof(LobbyWindSwayController), inst: Instance)
	local item = self._items[inst]
	-- Still carries the other spelling of the tag.
	if not item or hasTag(inst) then
		return
	end
	self._items[inst] = nil
	local index = table.find(self._list, item)
	if index then
		table.remove(self._list, index)
	end
	for _, connection in item.conns do
		connection:Disconnect()
	end
	restore(item)
end

function LobbyWindSwayController._step(self: typeof(LobbyWindSwayController), dt: number)
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	local now = os.clock()
	local cameraPosition = camera.CFrame.Position
	local list = self._list
	if now >= self._rescanAt then
		self._rescanAt = now + RESCAN_EVERY
		local viewport = camera.ViewportSize
		local marginX, marginY = viewport.X * SCREEN_MARGIN, viewport.Y * SCREEN_MARGIN
		for _, item in list do
			local anchor = item.anchor
			local active = anchor ~= nil
				and anchor.Parent ~= nil
				and (anchor.Position - cameraPosition).Magnitude <= RADIUS
			if active and anchor then
				local point, inFront = camera:WorldToViewportPoint(anchor.Position)
				active = inFront
					and point.X >= -marginX
					and point.X <= viewport.X + marginX
					and point.Y >= -marginY
					and point.Y <= viewport.Y + marginY
			end
			item.active = active
		end
	end

	local direction = Vector3.new(WIND_DIRECTION.X, 0, WIND_DIRECTION.Z).Unit
	-- Lean "downwind".
	local axis = UP:Cross(direction)
	-- Slow gusts on top of the steady breeze.
	local gust = 0.7 + 0.45 * (math.noise(now * 0.07, 3.1) + 0.5)

	local moveParts, moveCFrames = self._moveParts, self._moveCFrames
	table.clear(moveParts)
	table.clear(moveCFrames)
	local budget = MAX_PART_UPDATES
	local count = #list
	for offset = 1, count do
		local item = list[((self._cursor + offset - 2) % count) + 1]
		-- Ease in when the camera gets close, back to rest when it leaves.
		local target = if item.active then 1 else 0
		if item.weight ~= target then
			local change = if target > item.weight then dt else -dt
			item.weight = math.clamp(item.weight + change * EASE_RATE, 0, 1)
			if item.weight == 0 then
				restore(item)
			end
		end
		if item.weight > 0 then
			local strength = item.weight * WIND_POWER * item.power * gust
			local t = now * WIND_SPEED * item.speed
			for _, entry in item.parts do
				if budget <= 0 then
					break
				end
				local part = entry.part
				if part.Parent then
					local seed = item.seed + entry.key
					local rotation
					local hinge = entry.hinge
					if hinge then
						-- Hanging: swing out from the top edge, downwind (or
						-- both ways when the wind runs along it).
						local amplitude = math.rad(HANG_DEGREES) * strength
						local facing = UP:Cross(hinge):Dot(direction)
						local sign = (if facing >= 0 then 1 else -1) * math.max(math.abs(facing), 0.35)
						-- The +0.3 leans it downwind.
						local swing = (math.noise(t * 1.4, seed) * 1.6 + 0.3) * amplitude * sign
						local twist = math.noise(t * 1.1, seed + 17) * amplitude * 0.25
						rotation = CFrame.fromAxisAngle(hinge, swing) * CFrame.fromAxisAngle(Vector3.yAxis, twist)
					else
						-- Standing: taller things sway a little less (stiffer).
						local amplitude = math.rad(PART_DEGREES) * strength / math.sqrt(entry.height / 4 + 0.75)
						local lean = (math.noise(t, seed) * 1.6 + 0.35) * amplitude
						local side = math.noise(t * 1.3, seed + 17) * amplitude * 0.45
						rotation = CFrame.fromAxisAngle(axis, lean) * CFrame.fromAxisAngle(direction, side)
					end
					local pivot = CFrame.new(entry.base)
					table.insert(moveParts, part)
					table.insert(moveCFrames, pivot * rotation * pivot:Inverse() * entry.origin)
					budget -= 1
				end
			end
			for _, entry in item.bones do
				local bone = entry.bone
				-- The root bone stays pinned.
				if bone.Parent and entry.depth > 0 then
					local seed = item.seed + entry.depth * 0.37
					-- The wave travels down the chain.
					local phase = t * 1.6 - entry.depth * 0.45
					local amplitude = math.rad(BONE_DEGREES) * strength
					local flap = (math.noise(phase, seed) * 1.7 + 0.25) * amplitude
					local twist = math.noise(phase * 1.2, seed + 9) * amplitude * 0.35
					local parent = bone.Parent
					local parentCFrame = if parent:IsA("Bone")
						then parent.WorldCFrame
						elseif parent:IsA("BasePart") then parent.CFrame
						else nil
					local localAxis = if parentCFrame then parentCFrame:VectorToObjectSpace(axis) else Vector3.zAxis
					bone.Transform = CFrame.fromAxisAngle(localAxis, flap) * CFrame.Angles(0, twist, 0)
				end
			end
		end
	end
	self._cursor = if count > 0 then (self._cursor % count) + 1 else 1
	if #moveParts > 0 then
		workspace:BulkMoveTo(moveParts, moveCFrames, Enum.BulkMoveMode.FireCFrameChanged)
	end
end

--[ Lifecycle ]--

function LobbyWindSwayController.Start(self: typeof(LobbyWindSwayController))
	for _, tag in TAGS do
		for _, inst in CollectionService:GetTagged(tag) do
			self:_add(inst)
		end
		CollectionService:GetInstanceAddedSignal(tag):Connect(function(inst: Instance)
			self:_add(inst)
		end)
		CollectionService:GetInstanceRemovedSignal(tag):Connect(function(inst: Instance)
			self:_remove(inst)
		end)
	end
	RunService:BindToRenderStep(RENDER_STEP_NAME, Enum.RenderPriority.Last.Value, function(dt: number)
		self:_step(dt)
	end)
end

return LobbyWindSwayController
