--!strict
--[[
	Module: BlacksmithSceneController.lua
	Description:
	PROTOTYPE (2026-12-23): the forge staged in 3D behind its window.
	SWITCHED OFF 2026-12-26 (SCENE_ENABLED, the user's call): the forge
	circle opens the window where the player stands, as before the
	prototype, and the camera stays in the hub. The rest of this file
	describes the scene as it runs when the switch is on.

	Opening the Blacksmith window (BlacksmithInterfaceController) moves
	this client's camera into workspace.BlacksmithScene, the forge
	interior built under the map, where a copy of Yulgar stands behind
	the scene's Anvil. The window keeps its place; its
	backdrop goes clear and its viewport Yulgar steps aside
	(BlacksmithInterfaceController:SetStaged), so the real lighting,
	fire and sparks read around it. Closing the window puts the camera
	back on the player.

	Yulgar is a client clone (the hub's NPC, left where it is) playing
	the idle the hub NPCs play (the players' own idle, as
	LobbyNpcLifeController picks it), his head and body straight ahead
	(the hub's head-look turns the original's joints; the clone's are
	reset). Upgrade
	attempts (BlacksmithInterfaceController.OnForgeBeat) only light the
	anvil: sparks, a flash and a clang on a strike, a gold flare on a
	success, a puff of smoke on a failure. He does not act them out
	(the user's call, 2026-12-23).

	The scene's own lights cast shadows only while the forge is open
	(2026-12-26, the lobby performance pass): the room sits out of sight
	of the hub, and its eight shadow lights were re-rendering shadows
	every frame for nobody.

	Client-only, nothing is saved. Placement and framing are measured
	off the Anvil (its X axis faces the camera side), so the scene can
	be moved without editing this file.
]]

--[ Roblox Services ]--

local ContentProvider = game:GetService("ContentProvider")
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

--[ Imports ]--

local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)

--[ Module ]--

local BlacksmithSceneController = {
	Name = "BlacksmithSceneController",
}

--[ Constants ]--

-- Off: the forge window opens in the hub and the camera never moves.
local SCENE_ENABLED = false
local SCENE_NAME = "BlacksmithScene"
local ANVIL_NAME = "Anvil"
local NPC_NAME = "Yulgar the Blacksmith"
local CLONE_NAME = "SceneBlacksmith"

-- Yulgar stands this far behind the anvil's centre (studs, along the
-- anvil's X axis, away from the camera).
local STAND_BACK = 2.4
-- And this far to the screen's right of it, so the anvil sits a little
-- left of him in the shot (2026-12-23, the user's call).
local STAND_SIDE = 0.2
-- An R6 root sits 3 studs above the floor it stands on.
local ROOT_HEIGHT = 3

-- The shot (2026-12-23, the user's call): Yulgar whole, centred in the
-- screen's right third (the window slides left while staged). The camera
-- backs off until FRAME_HEIGHT studs of him fill FRAME_SHARE of the
-- screen's height, sits CAMERA_RISE above his middle, and turns so his
-- middle lands at SCREEN_X across the screen (0 left, 1 right), worked
-- out from the screen's own size.
local CAMERA_FOV = 40
-- Framed from a little under the anvil's top (his waist, the root) to
-- above his hair, the anvil across the bottom (the mockup's shot).
local FRAME_HEIGHT = 4.8
local FRAME_SHARE = 0.5
-- The frame's middle, from the root.
local FRAME_CENTER = 0.4
-- Above that middle, so the shot looks down over the anvil.
local CAMERA_RISE = 3.2
local SCREEN_X = 0.78
-- Depth of field: sharp around him, the room behind and the fire in
-- front soft.
-- The user's values, tuned live in Studio (2026-12-23).
local FOCUS_DISTANCE = 4.44
local FOCUS_RADIUS = 4.115
local FAR_BLUR = 1
local NEAR_BLUR = 0.051
local FADE_TIME = 0.25

-- The scene's light while staged (the hub's Ambient is a strong orange
-- that floods an enclosed room).
-- Dimmed (2026-12-23, after the reference mockup): the room sinks into
-- shadow, the fire and the anvil's glow stay bright.
local SCENE_AMBIENT = Color3.fromRGB(42, 32, 27)
local SCENE_EXPOSURE = -0.3

-- The 2D shade over the scene, under the forge window (its ScreenGui is
-- DisplayOrder 100): a dark wash behind the window fading out toward
-- Yulgar, and a vignette on the other edges. Transparency keypoints
-- across the screen (0 = opaque).
local SHADE_DISPLAY_ORDER = 99
local SHADE_COLOR = Color3.fromRGB(10, 8, 8)
local SHADE_WASH = { { 0, 0.12 }, { 0.42, 0.28 }, { 0.66, 1 }, { 1, 1 } }
-- Vignette edges: thickness (screen share) and the opacity at the edge.
local SHADE_TOP = { 0.28, 0.35 }
local SHADE_BOTTOM = { 0.3, 0.3 }
local SHADE_RIGHT = { 0.16, 0.45 }
local GLOW_COLOR = Color3.fromRGB(255, 150, 60)
local GLOW_BRIGHTNESS = 1.4
local GLOW_RANGE = 12
local FLASH_BRIGHTNESS = 6
local GOLD_COLOR = Color3.fromRGB(255, 205, 90)

local STRIKE_SOUND = "rbxassetid://9125361455"
local SPARK_TEXTURE = "rbxasset://textures/particles/sparkles_main.dds"
local SMOKE_TEXTURE = "rbxasset://textures/particles/smoke_main.dds"

--[ Types ]--

type Stage = {
	model: Model,
	rootPosition: Vector3,
	toCamera: Vector3,
	viewport: Vector2,
	anvilTop: Vector3,
	shot: CFrame,
	glow: PointLight,
	sparks: ParticleEmitter,
	smoke: ParticleEmitter,
	impact: Attachment,
	folder: Folder,
}

--[ State ]--

BlacksmithSceneController._stage = nil :: Stage?
BlacksmithSceneController._active = false
BlacksmithSceneController._queue = {} :: { string }
BlacksmithSceneController._shake = 0
BlacksmithSceneController._connections = {} :: { RBXScriptConnection }
BlacksmithSceneController._saved =
	nil :: { ambient: Color3, exposure: number, fov: number, cameraType: Enum.CameraType }?
BlacksmithSceneController._effects = {} :: { Instance }
-- The scene's lights authored with shadows; on only while it is open.
BlacksmithSceneController._shadowLights = {} :: { Light }

--[ Helpers ]--

local function fade(signalName: "FadeIn" | "FadeOut")
	local screenFade = Blitz.OptionalController("ScreenFadeInterfaceController")
	if screenFade then
		screenFade.Signals[signalName]:Fire(FADE_TIME)
		task.wait(FADE_TIME)
	end
end

local function setControls(enabled: boolean)
	local playerScripts = Players.LocalPlayer:FindFirstChild("PlayerScripts")
	local playerModule = playerScripts and playerScripts:FindFirstChild("PlayerModule")
	if not playerModule then
		return
	end
	pcall(function()
		local controls = (require :: any)(playerModule):GetControls()
		if enabled then
			controls:Enable()
		else
			controls:Disable()
		end
	end)
end

local function anvilBody(anvil: Instance): BasePart?
	local best: BasePart? = nil
	for _, part in anvil:GetDescendants() do
		if part:IsA("BasePart") and (not best or part.Size.Magnitude > best.Size.Magnitude) then
			best = part
		end
	end
	return best
end

local function playStrikeSound(parent: Instance, speed: number)
	local sound = Instance.new("Sound")
	sound.SoundId = STRIKE_SOUND
	sound.Volume = 0.6
	sound.PlaybackSpeed = speed
	sound.Parent = parent
	sound.Ended:Once(function()
		sound:Destroy()
	end)
	sound:Play()
end

-- The clone, stripped down: no scripts, tags or collisions, only the
-- root anchored. Its Animator stays, to play the idle.
local function makePuppet(source: Model, rootCFrame: CFrame, folder: Instance): Model?
	local wasArchivable = source.Archivable
	source.Archivable = true
	local model = source:Clone()
	source.Archivable = wasArchivable
	if not model then
		return nil
	end
	model.Name = CLONE_NAME
	for _, item in model:GetDescendants() do
		for _, tag in item:GetTags() do
			item:RemoveTag(tag)
		end
		-- The hub's near-player outline comes along if it was showing.
		if item:IsA("LuaSourceContainer") or item:IsA("Highlight") then
			item:Destroy()
		end
	end
	for _, tag in model:GetTags() do
		model:RemoveTag(tag)
	end
	local humanoid = model:FindFirstChildOfClass("Humanoid")
	if humanoid then
		humanoid.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
		humanoid.EvaluateStateMachine = false
	end
	local root = model:FindFirstChild("HumanoidRootPart") :: BasePart?
	for _, part in model:GetDescendants() do
		if part:IsA("BasePart") then
			part.Anchored = part == root
			part.CanCollide = false
			part.CanQuery = false
			part.CanTouch = false
		end
	end
	-- Placed by its root, not the model's pivot (which need not sit on it).
	if root then
		model:PivotTo(rootCFrame * root.CFrame:ToObjectSpace(model:GetPivot()))
	else
		model:PivotTo(rootCFrame)
	end
	model.Parent = folder
	return model
end

-- The R6 rest frames of the joints the hub's head-look turns (its C0s);
-- the clone copies them mid-turn.
local NECK_REST_C0 = CFrame.new(0, 1, 0, -1, 0, 0, 0, 0, 1, 0, 1, 0)
local ROOT_REST_C0 = CFrame.new(0, 0, 0, -1, 0, 0, 0, 0, 1, 0, 1, 0)

local function straighten(model: Model)
	local torso = model:FindFirstChild("Torso")
	local root = model:FindFirstChild("HumanoidRootPart")
	local neck = torso and torso:FindFirstChild("Neck")
	local rootJoint = root and root:FindFirstChild("RootJoint")
	if neck and neck:IsA("Motor6D") then
		neck.C0 = NECK_REST_C0
	end
	if rootJoint and rootJoint:IsA("Motor6D") then
		rootJoint.C0 = ROOT_REST_C0
	end
end

-- The first Animation under an Animate script's "idle".
local function animateIdle(animate: Instance?): Animation?
	local idle = animate and animate:FindFirstChild("idle")
	if idle then
		for _, child in idle:GetChildren() do
			if child:IsA("Animation") and child.AnimationId ~= "" then
				return child
			end
		end
	end
	return nil
end

-- The idle the hub NPCs play: the players' own (LobbyNpcLifeController),
-- not the stock one in the NPC's Animate script.
local function playIdle(model: Model)
	local character = Players.LocalPlayer.Character
	local starter = game:GetService("StarterPlayer"):FindFirstChild("StarterCharacterScripts")
	local animation = animateIdle(character and character:FindFirstChild("Animate"))
		or animateIdle(starter and starter:FindFirstChild("Animate"))
	local humanoid = model:FindFirstChildOfClass("Humanoid")
	if not animation or not humanoid then
		return
	end
	local animator = humanoid:FindFirstChildOfClass("Animator")
	if not animator then
		local created = Instance.new("Animator")
		created.Parent = humanoid
		animator = created
	end
	if not animator then
		return
	end
	local track = animator:LoadAnimation(animation)
	track.Looped = true
	track.Priority = Enum.AnimationPriority.Idle
	track:Play(0)
end

-- One edge band, opaque at `edge`'s side and fading inward.
local function shadeBand(
	parent: Instance,
	name: string,
	size: UDim2,
	position: UDim2,
	rotation: number,
	opacity: number
)
	local band = Instance.new("Frame")
	band.Name = name
	band.BorderSizePixel = 0
	band.BackgroundColor3 = SHADE_COLOR
	band.Size = size
	band.Position = position
	local gradient = Instance.new("UIGradient")
	gradient.Rotation = rotation
	gradient.Transparency = NumberSequence.new(1 - opacity, 1)
	gradient.Parent = band
	band.Parent = parent
end

-- The wash and vignette (see SHADE_*), under the forge window.
local function buildShade(): ScreenGui
	local gui = Instance.new("ScreenGui")
	gui.Name = "BlacksmithSceneShade"
	gui.IgnoreGuiInset = true
	gui.ResetOnSpawn = false
	gui.DisplayOrder = SHADE_DISPLAY_ORDER
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

	local wash = Instance.new("Frame")
	wash.Name = "Wash"
	wash.BorderSizePixel = 0
	wash.BackgroundColor3 = SHADE_COLOR
	wash.Size = UDim2.fromScale(1, 1)
	local gradient = Instance.new("UIGradient")
	local keys = {}
	for _, key in SHADE_WASH do
		table.insert(keys, NumberSequenceKeypoint.new(key[1], key[2]))
	end
	gradient.Transparency = NumberSequence.new(keys)
	gradient.Parent = wash
	wash.Parent = gui

	-- A gradient at rotation 0 runs left to right; 90 top to bottom.
	shadeBand(gui, "Top", UDim2.fromScale(1, SHADE_TOP[1]), UDim2.fromScale(0, 0), 90, SHADE_TOP[2])
	shadeBand(
		gui,
		"Bottom",
		UDim2.fromScale(1, SHADE_BOTTOM[1]),
		UDim2.fromScale(0, 1 - SHADE_BOTTOM[1]),
		-90,
		SHADE_BOTTOM[2]
	)
	shadeBand(
		gui,
		"Right",
		UDim2.fromScale(SHADE_RIGHT[1], 1),
		UDim2.fromScale(1 - SHADE_RIGHT[1], 0),
		180,
		SHADE_RIGHT[2]
	)

	gui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")
	return gui
end

local function newEmitter(texture: string, parent: Instance): ParticleEmitter
	local emitter = Instance.new("ParticleEmitter")
	emitter.Texture = texture
	emitter.Enabled = false
	emitter.LightEmission = 1
	emitter.LockedToPart = false
	emitter.Parent = parent
	return emitter
end

--[ Building the stage ]--

function BlacksmithSceneController._setSceneShadows(self: typeof(BlacksmithSceneController), on: boolean)
	for _, light in self._shadowLights do
		if light.Parent then
			light.Shadows = on
		end
	end
end

function BlacksmithSceneController._build(_self: typeof(BlacksmithSceneController)): Stage?
	local scene = workspace:FindFirstChild(SCENE_NAME)
	local anvil = scene and scene:FindFirstChild(ANVIL_NAME)
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local npcs = ignore and ignore:FindFirstChild("NPCs")
	local source = npcs and npcs:FindFirstChild(NPC_NAME)
	local body = anvil and anvilBody(anvil)
	if not scene or not body or not source or not source:IsA("Model") then
		return nil
	end

	local toCamera = body.CFrame.XVector
	local anvilTop = body.Position + Vector3.new(0, body.Size.Y / 2, 0)

	local folder = Instance.new("Folder")
	folder.Name = "BlacksmithSceneStage"
	folder.Parent = scene

	-- Stand on the floor behind the anvil, facing the camera side.
	-- The screen's right, seen from the camera side.
	local screenRight = (-toCamera):Cross(Vector3.yAxis).Unit
	local standAt = body.Position - toCamera * STAND_BACK + screenRight * STAND_SIDE
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = { scene }
	-- From just above the anvil's foot, under the tools lying across it.
	local castFrom = Vector3.new(standAt.X, body.Position.Y - body.Size.Y / 2 + 1.5, standAt.Z)
	local floor = workspace:Raycast(castFrom, Vector3.new(0, -10, 0), params)
	local floorY = if floor then floor.Position.Y else body.Position.Y - body.Size.Y / 2
	local rootPosition = Vector3.new(standAt.X, floorY + ROOT_HEIGHT, standAt.Z)
	local model = makePuppet(source, CFrame.lookAt(rootPosition, rootPosition + toCamera), folder)
	if not model then
		folder:Destroy()
		return nil
	end
	straighten(model)
	playIdle(model)

	-- The forge's glow on the anvil, and the emitters the beats use.
	local lightAnchor = Instance.new("Part")
	lightAnchor.Name = "ForgeGlow"
	lightAnchor.Anchored = true
	lightAnchor.CanCollide = false
	lightAnchor.CanQuery = false
	lightAnchor.CanTouch = false
	lightAnchor.Transparency = 1
	lightAnchor.Size = Vector3.new(0.2, 0.2, 0.2)
	lightAnchor.CFrame = CFrame.new(anvilTop + Vector3.new(0, 0.4, 0))
	lightAnchor.Parent = folder
	local glow = Instance.new("PointLight")
	glow.Color = GLOW_COLOR
	glow.Brightness = GLOW_BRIGHTNESS
	glow.Range = GLOW_RANGE
	glow.Shadows = true
	glow.Parent = lightAnchor

	local impact = Instance.new("Attachment")
	impact.Name = "Impact"
	impact.Parent = lightAnchor

	local sparks = newEmitter(SPARK_TEXTURE, impact)
	sparks.Color = ColorSequence.new(Color3.fromRGB(255, 240, 190), Color3.fromRGB(255, 120, 30))
	sparks.Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.22), NumberSequenceKeypoint.new(1, 0) })
	sparks.Lifetime = NumberRange.new(0.3, 0.7)
	sparks.Speed = NumberRange.new(10, 22)
	sparks.SpreadAngle = Vector2.new(75, 75)
	sparks.Acceleration = Vector3.new(0, -45, 0)
	sparks.Drag = 2
	sparks.EmissionDirection = Enum.NormalId.Top

	local smoke = newEmitter(SMOKE_TEXTURE, impact)
	smoke.LightEmission = 0
	smoke.Color = ColorSequence.new(Color3.fromRGB(70, 65, 62))
	smoke.Transparency = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.3), NumberSequenceKeypoint.new(1, 1) })
	smoke.Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.8), NumberSequenceKeypoint.new(1, 2.6) })
	smoke.Lifetime = NumberRange.new(0.8, 1.3)
	smoke.Speed = NumberRange.new(2, 4)
	smoke.SpreadAngle = Vector2.new(40, 40)
	smoke.Acceleration = Vector3.new(0, 3, 0)
	smoke.EmissionDirection = Enum.NormalId.Top

	return {
		model = model,
		rootPosition = rootPosition,
		toCamera = toCamera,
		viewport = Vector2.zero,
		anvilTop = anvilTop,
		shot = CFrame.identity,
		glow = glow,
		sparks = sparks,
		smoke = smoke,
		impact = impact,
		folder = folder,
	}
end

--[ The shot ]--

-- Frames Yulgar for a screen of `viewport` pixels (see FRAME_*).
local function solveShot(stage: Stage, viewport: Vector2): CFrame
	local halfTan = math.tan(math.rad(CAMERA_FOV) / 2)
	local aspect = if viewport.Y > 0 then viewport.X / viewport.Y else 16 / 9
	local distance = FRAME_HEIGHT / FRAME_SHARE / (2 * halfTan)
	local middle = stage.rootPosition + Vector3.new(0, FRAME_CENTER, 0)
	local position = middle + stage.toCamera * distance + Vector3.new(0, CAMERA_RISE, 0)
	-- Turning the camera left by this much puts his middle at SCREEN_X.
	local turn = math.atan((SCREEN_X * 2 - 1) * halfTan * aspect)
	return CFrame.lookAt(position, middle) * CFrame.Angles(0, turn, 0)
end

--[ Beats ]--

-- The light flash and its fall back to the forge glow.
function BlacksmithSceneController._flash(
	_self: typeof(BlacksmithSceneController),
	stage: Stage,
	color: Color3,
	brightness: number,
	seconds: number
)
	stage.glow.Color = color
	stage.glow.Brightness = brightness
	TweenService:Create(stage.glow, TweenInfo.new(seconds, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Brightness = GLOW_BRIGHTNESS,
		Color = GLOW_COLOR,
	}):Play()
end

-- The anvil's answer to each upgrade attempt (Yulgar keeps idling).
function BlacksmithSceneController._strike(self: typeof(BlacksmithSceneController), stage: Stage)
	stage.impact.WorldPosition = stage.anvilTop
	stage.sparks:Emit(40)
	self:_flash(stage, Color3.fromRGB(255, 200, 120), GLOW_BRIGHTNESS + FLASH_BRIGHTNESS, 0.35)
	self._shake = 0.12
	playStrikeSound(stage.impact, 0.9 + math.random() * 0.15)
	task.wait(0.35)
end

function BlacksmithSceneController._success(self: typeof(BlacksmithSceneController), stage: Stage)
	stage.sparks:Emit(45)
	self:_flash(stage, GOLD_COLOR, GLOW_BRIGHTNESS + 8, 0.9)
	task.wait(0.9)
end

function BlacksmithSceneController._fail(self: typeof(BlacksmithSceneController), stage: Stage)
	stage.smoke:Emit(8)
	self:_flash(stage, Color3.fromRGB(160, 90, 70), 0.4, 0.8)
	task.wait(0.8)
end

-- Plays queued beats in order.
function BlacksmithSceneController._runQueue(self: typeof(BlacksmithSceneController))
	while self._active do
		local stage = self._stage
		local beat = table.remove(self._queue, 1)
		if stage and beat then
			if beat == "strike" then
				self:_strike(stage)
			elseif beat == "success" then
				self:_success(stage)
			elseif beat == "fail" then
				self:_fail(stage)
			end
		else
			task.wait()
		end
	end
end

--[ Enter / leave ]--

function BlacksmithSceneController._enter(self: typeof(BlacksmithSceneController))
	if self._active then
		return
	end
	local forge = Blitz.OptionalController("BlacksmithInterfaceController")
	local cameraController = Blitz.OptionalController("IsometricCameraController")
	fade("FadeIn")
	-- Closed again while the screen faded: stand down.
	if forge and not forge:IsVisible() then
		forge:SetStaged(false)
		fade("FadeOut")
		return
	end
	local stage = self:_build()
	if not stage then
		if forge then
			forge:SetStaged(false)
		end
		fade("FadeOut")
		return
	end
	self._stage = stage
	self._active = true
	self._queue = {}
	self:_setSceneShadows(true)

	local camera = workspace.CurrentCamera
	self._saved = {
		ambient = Lighting.Ambient,
		exposure = Lighting.ExposureCompensation,
		fov = camera.FieldOfView,
		cameraType = camera.CameraType,
	}
	if cameraController then
		cameraController:Pause()
	end
	camera.CameraType = Enum.CameraType.Scriptable
	camera.FieldOfView = CAMERA_FOV
	stage.viewport = camera.ViewportSize
	stage.shot = solveShot(stage, stage.viewport)
	camera.CFrame = stage.shot
	Lighting.Ambient = SCENE_AMBIENT
	Lighting.ExposureCompensation = SCENE_EXPOSURE

	local depth = Instance.new("DepthOfFieldEffect")
	depth.Name = "BlacksmithSceneDepth"
	depth.FocusDistance = FOCUS_DISTANCE
	depth.InFocusRadius = FOCUS_RADIUS
	depth.FarIntensity = FAR_BLUR
	depth.NearIntensity = NEAR_BLUR
	depth.Parent = Lighting
	self._effects = { depth, buildShade() }

	setControls(false)
	if forge then
		forge:SetStaged(true)
	end
	local markers = Blitz.OptionalController("NpcMarkerController")
	if markers then
		markers:SetHidden(self.Name, true)
	end

	table.insert(
		self._connections,
		RunService.RenderStepped:Connect(function(dt: number)
			-- A resized window (or a phone turned) re-frames the shot.
			if camera.ViewportSize ~= stage.viewport then
				stage.viewport = camera.ViewportSize
				stage.shot = solveShot(stage, stage.viewport)
			end
			local shake = self._shake
			if shake > 0.001 then
				local offset = Vector3.new(math.random() - 0.5, math.random() - 0.5, 0) * shake
				camera.CFrame = stage.shot * CFrame.new(offset)
				self._shake = shake * math.exp(-dt * 14)
			else
				self._shake = 0
				camera.CFrame = stage.shot
			end
		end)
	)
	if forge then
		table.insert(
			self._connections,
			forge.OnForgeBeat:Connect(function(beat: string)
				table.insert(self._queue, beat)
			end)
		)
	end
	task.spawn(function()
		self:_runQueue()
	end)
	fade("FadeOut")
end

function BlacksmithSceneController._leave(self: typeof(BlacksmithSceneController))
	if not self._active then
		return
	end
	fade("FadeIn")
	self._active = false
	for _, connection in self._connections do
		connection:Disconnect()
	end
	self._connections = {}
	for _, effect in self._effects do
		effect:Destroy()
	end
	self._effects = {}
	local stage = self._stage
	self._stage = nil
	if stage then
		stage.folder:Destroy()
	end
	self:_setSceneShadows(false)

	local camera = workspace.CurrentCamera
	local saved = self._saved
	if saved then
		camera.FieldOfView = saved.fov
		camera.CameraType = saved.cameraType
		Lighting.Ambient = saved.ambient
		Lighting.ExposureCompensation = saved.exposure
	end
	self._saved = nil
	local cameraController = Blitz.OptionalController("IsometricCameraController")
	if cameraController then
		cameraController:Resume(true)
	end
	local forge = Blitz.OptionalController("BlacksmithInterfaceController")
	if forge then
		forge:SetStaged(false)
	end
	local markers = Blitz.OptionalController("NpcMarkerController")
	if markers then
		markers:SetHidden(self.Name, false)
	end
	setControls(true)
	fade("FadeOut")
end

--[ Lifecycle ]--

function BlacksmithSceneController.Start(self: typeof(BlacksmithSceneController))
	task.spawn(function()
		pcall(function()
			-- The clang as a Sound (a bare id string preloads as an image).
			local clang = Instance.new("Sound")
			clang.SoundId = STRIKE_SOUND
			ContentProvider:PreloadAsync({ clang :: any, SPARK_TEXTURE, SMOKE_TEXTURE })
			clang:Destroy()
		end)
	end)
	local forge = Blitz.OptionalController("BlacksmithInterfaceController")
	local scene = workspace:FindFirstChild(SCENE_NAME)
	if not forge or not scene then
		return
	end
	for _, descendant in scene:GetDescendants() do
		if descendant:IsA("Light") and descendant.Shadows then
			table.insert(self._shadowLights, descendant)
		end
	end
	self:_setSceneShadows(false)
	if not SCENE_ENABLED then
		return
	end
	-- One change at a time: a quick close-and-reopen waits for the fade.
	local changing = false
	local function sync()
		if changing then
			return
		end
		changing = true
		while forge:IsVisible() ~= self._active do
			if forge:IsVisible() then
				self:_enter()
				if not self._active then
					break
				end
			else
				self:_leave()
			end
		end
		changing = false
	end
	forge.OnVisibilityChanged:Connect(function(visible: boolean)
		-- Staged before the window's first frame, so it opens straight
		-- into its staged place (no slide across).
		if visible then
			forge:SetStaged(true)
		end
		task.spawn(sync)
	end)
end

return BlacksmithSceneController
