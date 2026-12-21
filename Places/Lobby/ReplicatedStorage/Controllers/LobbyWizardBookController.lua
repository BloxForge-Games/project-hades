--!strict
--[[
	Module: LobbyWizardBookController.lua
	Description:
	Brings the wizard's open book on its lectern to life (2026-12-19), on
	this client only, like an enchanting table's book.

	The book is WizardBookModel.WizardBookRigged in the place file: one
	skinned MeshPart built in Blender, whose three loose page sheets each
	hang on a chain of bones (Page<n>_1 at the spine .. Page<n>_8 at the
	edge; short near the spine so the paper bends out of the gutter).

	  FLOAT  The book rises and sinks on a slow sine, BOB_HEIGHT studs over
	         BOB_PERIOD seconds, and turns a little (up to TURN_DEGREES)
	         toward the nearest player within NEAR_RADIUS.
	  PAGES  Now and then a sheet lifts off one page and turns over the spine
	         onto the other. Each part of the sheet follows the part nearer
	         the spine a little late (more toward the free edge), so it curls
	         like paper; it flutters slightly in flight, and its free edge
	         lifts and settles once after it lands. The
	         gaps between turns are random, sometimes a quick run of two or
	         three, and shorter while a player is close. A turned sheet lands
	         looking exactly like the page under it, then quietly returns.
	  GLOW   A faint warm PointLight on the book.

	Nothing here replicates or touches the server. While the camera is
	farther than ACTIVE_STUDS from the book (2026-12-20) none of this runs:
	the lobby camera never shows ground past ~120 studs, and on the way
	back the book simply picks up its bob and its next turn.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local BOOK_MODEL_NAME = "WizardBookRigged"
local FIND_TIMEOUT_SECONDS = 30
local SHEET_COUNT = 3
local BONES_PER_SHEET = 8

-- The float.
local BOB_HEIGHT = 0.22
local BOB_PERIOD = 3.8
local TURN_DEGREES = 14
local TURN_EASE = 1.5 -- per second, toward the target turn

local NEAR_RADIUS = 15
-- Beyond this distance from the camera the book is off screen and is not
-- animated (2026-12-20).
local ACTIVE_STUDS = 150
local NEAR_EASE = 2 -- per second

-- Seconds between page turns, from..to, idle and with a player close.
local IDLE_GAP = { 1.6, 5.5 }
local NEAR_GAP = { 0.6, 2.2 }
-- Chance that a turn is followed quickly by another, and that quick gap.
local RUN_CHANCE_IDLE = 0.2
local RUN_CHANCE_NEAR = 0.35
local RUN_GAP = { 0.2, 0.55 }
-- How long one turn takes, idle and near.
local IDLE_TURN_TIME = { 1.25, 1.9 }
local NEAR_TURN_TIME = { 0.95, 1.4 }
-- How far (in turn progress) the free edge trails the spine; a bigger lag
-- curls the sheet more. Picked at random per turn. CURL_POWER > 1 keeps
-- the paper near the spine moving together and the edge trailing most.
local CURL_LAG = { 0.22, 0.38 }
local CURL_POWER = 1.3
-- In flight the free edge flutters by up to this (radians), at about this
-- rate (cycles per turn).
local FLUTTER = { 0.05, 0.12 }
local FLUTTER_CYCLES = { 1.2, 2.2 }
-- After landing the free edge lifts by up to this (radians) and settles,
-- over SETTLE_TIME seconds.
local SETTLE_LIFT = { 0.08, 0.16 }
local SETTLE_TIME = 0.55

local GLOW_COLOR = Color3.fromRGB(255, 200, 130)
local GLOW_BRIGHTNESS = 0.45
local GLOW_RANGE = 6

--[ Types ]--

type BoneRig = {
	bone: Bone,
	axis: Vector3, -- the spine axis, in this bone's rest space
	restAngle: number, -- angle of the bone in the turning plane at rest
	reach: number, -- 0 at the spine .. 1 at the free edge
}

type Sheet = {
	bones: { BoneRig },
	turning: boolean,
	startedAt: number,
	duration: number,
	lag: number,
	flutter: number,
	flutterCycles: number,
	flutterPhase: number,
	settleLift: number,
}

--[ Controller ]--

local LobbyWizardBookController = {
	Name = "LobbyWizardBookController",
}

--[ Helpers ]--

local function randomIn(range: { number }): number
	return range[1] + (range[2] - range[1]) * math.random()
end

local function findBook(): Model?
	local ignoreInstances = workspace:WaitForChild(IGNORE_INSTANCES_NAME, FIND_TIMEOUT_SECONDS)
	if not ignoreInstances then
		return nil
	end
	local deadline = os.clock() + FIND_TIMEOUT_SECONDS
	while os.clock() < deadline do
		local book = ignoreInstances:FindFirstChild(BOOK_MODEL_NAME, true)
		if book and book:IsA("Model") and book.PrimaryPart then
			return book
		end
		task.wait(1)
	end
	return nil
end

-- Smooth start and finish.
local function ease(alpha: number): number
	alpha = math.clamp(alpha, 0, 1)
	return alpha * alpha * (3 - 2 * alpha)
end

-- Each player's character and its root, looked up once per character
-- (2026-12-20) rather than with FindFirstChild every frame.
local rootCache: { [Player]: { character: Model, root: BasePart? } } = {}

local function rootOf(player: Player): BasePart?
	local character = player.Character
	if not character then
		return nil
	end
	local cached = rootCache[player]
	if cached and cached.character == character then
		local root = cached.root
		if root and root.Parent == character then
			return root
		end
	end
	local found = character:FindFirstChild("HumanoidRootPart")
	local root = if found and found:IsA("BasePart") then found else nil
	rootCache[player] = { character = character, root = root }
	return root
end

-- The nearest player's root within NEAR_RADIUS of `position`, if any.
local function nearestPlayer(position: Vector3): Vector3?
	local nearest: Vector3? = nil
	local nearestDistance = NEAR_RADIUS
	for _, player in Players:GetPlayers() do
		local root = rootOf(player)
		if root then
			local distance = (root.Position - position).Magnitude
			if distance < nearestDistance then
				nearestDistance = distance
				nearest = root.Position
			end
		end
	end
	return nearest
end

-- Reads one sheet's bone chain at rest. Angles are measured in the plane
-- the sheet turns in, from the page it rests on (0) up over the spine to
-- the opposite page (pi), in the book part's space.
local function rigSheet(part: BasePart, index: number): Sheet?
	local chain: { Bone } = {}
	for boneIndex = 1, BONES_PER_SHEET do
		local bone = part:FindFirstChild("Page" .. index .. "_" .. boneIndex, true)
		if not (bone and bone:IsA("Bone")) then
			return nil
		end
		table.insert(chain, bone)
	end
	-- Which side of the spine the sheet rests on, along the part's X.
	local tip = part.CFrame:PointToObjectSpace(chain[BONES_PER_SHEET].WorldPosition)
	local side = if tip.X < 0 then -1 else 1
	-- Turning about +Z (or -Z for the -X side) lifts the sheet's free edge.
	local axisInPart = Vector3.zAxis * side
	local spine = part.CFrame:PointToObjectSpace(chain[1].WorldPosition)
	local edgeDistance = math.abs(tip.X - spine.X)
	local bones: { BoneRig } = {}
	for boneIndex, bone in chain do
		local head = part.CFrame:PointToObjectSpace(bone.WorldPosition)
		local tail = if boneIndex < BONES_PER_SHEET
			then part.CFrame:PointToObjectSpace(chain[boneIndex + 1].WorldPosition)
			else head + (head - part.CFrame:PointToObjectSpace(chain[boneIndex - 1].WorldPosition))
		local direction = tail - head
		local restRotation = part.CFrame.Rotation:ToObjectSpace(bone.WorldCFrame.Rotation)
		table.insert(bones, {
			bone = bone,
			axis = restRotation:VectorToObjectSpace(axisInPart),
			restAngle = math.atan2(direction.Y, direction.X * side),
			reach = if edgeDistance > 0 then math.abs(head.X - spine.X) / edgeDistance else 0,
		})
	end
	return {
		bones = bones,
		turning = false,
		startedAt = 0,
		duration = 1,
		lag = 0.3,
		flutter = 0,
		flutterCycles = 1,
		flutterPhase = 0,
		settleLift = 0,
	}
end

-- Poses a sheet `progress` of the way through a turn: 0..1 in flight,
-- then 1..1+settle while it settles (settle = SETTLE_TIME / duration).
-- Each bone's angle is its share of the sweep from its rest on one page to
-- its mirror on the other, plus flutter in flight and the landing lift,
-- both growing toward the free edge.
local function poseSheet(sheet: Sheet, progress: number)
	local previous = 0
	local span = 1 - sheet.lag
	local settle = SETTLE_TIME / sheet.duration
	for _, rig in sheet.bones do
		local trail = sheet.lag * rig.reach ^ CURL_POWER
		local flight = math.clamp(progress, 0, 1)
		local sweep = (math.pi - 2 * rig.restAngle) * ease((flight - trail) / span)
		local extra = 0
		if progress > 0 and progress < 1 then
			local wave = math.sin(2 * math.pi * (sheet.flutterCycles * progress + sheet.flutterPhase))
			extra = sheet.flutter * rig.reach * math.sin(math.pi * progress) * wave
		elseif progress >= 1 and settle > 0 then
			local settled = math.clamp((progress - 1) / settle, 0, 1)
			-- Lifts back off the page (less sweep), then lies down.
			extra = -sheet.settleLift * rig.reach ^ 1.5 * math.sin(math.pi * settled) * (1 - settled)
		end
		local delta = sweep + extra
		rig.bone.Transform = CFrame.fromAxisAngle(rig.axis, delta - previous)
		previous = delta
	end
end

--[ Lifecycle ]--

function LobbyWizardBookController.Start(_self: typeof(LobbyWizardBookController))
	Players.PlayerRemoving:Connect(function(player: Player)
		rootCache[player] = nil
	end)
	task.spawn(function()
		local book = findBook()
		local part = book and book.PrimaryPart
		if not (book and part) then
			return
		end

		local sheets: { Sheet } = {}
		for index = 1, SHEET_COUNT do
			local sheet = rigSheet(part, index)
			if sheet then
				table.insert(sheets, sheet)
			end
		end

		local glow = Instance.new("PointLight")
		glow.Name = "BookGlow"
		glow.Color = GLOW_COLOR
		glow.Brightness = GLOW_BRIGHTNESS
		glow.Range = GLOW_RANGE
		glow.Shadows = false
		glow.Parent = part

		local basePivot = book:GetPivot()
		local nearness = 0
		local turn = 0
		local nextTurnAt = os.clock() + randomIn(IDLE_GAP)

		local function startTurn(now: number)
			for _, sheet in sheets do
				if not sheet.turning then
					sheet.turning = true
					sheet.startedAt = now
					local near = nearness > 0.5
					sheet.duration = randomIn(if near then NEAR_TURN_TIME else IDLE_TURN_TIME)
					sheet.lag = randomIn(CURL_LAG)
					sheet.flutter = randomIn(FLUTTER)
					sheet.flutterCycles = randomIn(FLUTTER_CYCLES)
					sheet.flutterPhase = math.random()
					sheet.settleLift = randomIn(SETTLE_LIFT)
					return
				end
			end
		end

		local function scheduleNext(now: number)
			local near = nearness > 0.5
			local runChance = if near then RUN_CHANCE_NEAR else RUN_CHANCE_IDLE
			if math.random() < runChance then
				nextTurnAt = now + randomIn(RUN_GAP)
			else
				nextTurnAt = now + randomIn(if near then NEAR_GAP else IDLE_GAP)
			end
		end

		RunService.RenderStepped:Connect(function(deltaTime: number)
			if not book.Parent then
				return
			end
			-- Off screen: nothing to animate (2026-12-20).
			local camera = workspace.CurrentCamera
			if camera and (camera.CFrame.Position - basePivot.Position).Magnitude > ACTIVE_STUDS then
				return
			end
			local now = os.clock()
			local nearestAt = nearestPlayer(basePivot.Position)
			nearness += ((if nearestAt then 1 else 0) - nearness) * math.min(1, deltaTime * NEAR_EASE)

			-- Turn toward the nearest player, within TURN_DEGREES.
			local targetTurn = 0
			if nearestAt then
				local toPlayer = basePivot:PointToObjectSpace(nearestAt)
				local facing = math.atan2(toPlayer.X, -toPlayer.Z)
				targetTurn = math.clamp(facing, -math.rad(TURN_DEGREES), math.rad(TURN_DEGREES))
			end
			turn += (targetTurn - turn) * math.min(1, deltaTime * TURN_EASE)

			local bob = BOB_HEIGHT * math.sin(now * 2 * math.pi / BOB_PERIOD)
			book:PivotTo(
				CFrame.new(basePivot.Position + Vector3.new(0, bob, 0))
					* CFrame.Angles(0, -turn, 0)
					* basePivot.Rotation
			)

			if now >= nextTurnAt then
				startTurn(now)
				scheduleNext(now)
			end
			for _, sheet in sheets do
				if sheet.turning then
					local progress = (now - sheet.startedAt) / sheet.duration
					if progress >= 1 + SETTLE_TIME / sheet.duration then
						-- Landed: it now matches the page beneath, so return it.
						sheet.turning = false
						poseSheet(sheet, 0)
					else
						poseSheet(sheet, progress)
					end
				end
			end
		end)
	end)
end

return LobbyWizardBookController
