--!strict
--[[
	Module: ReviveAimController.lua
	Description:
	Client half of the revive aim (2026-12-08, LifeService._runReviveAim).
	Between a revive's burst and its fall the reviving player steers a green
	landing circle anywhere with a floor with their own movement input (WASD, the
	mobile thumbstick, a gamepad stick) for up to the server's `Seconds`
	(4 s). A click, a tap or a gamepad A drops them at once (2026-12-08,
	again the user's call; for a few hours that day the aim always ran its
	full 3 s). They then fall in on its centre and the landing hits
	everything inside it. No countdown fill since 2026-12-08: the circle is
	its faint base and outline until the impact's white flash.

	THE CIRCLE IS AN ENEMY HITBOX, GREEN (2026-12-08, the user's call; a
	plain neon disc with a "Click to land" label before): mobHitbox's own
	circle, its faint base, full fill and outline, in the safe zone's
	greens (mobHitbox.tintGreen), so it is 1:1 with the telegraphs the
	player reads all run.

	  ReviveAimStart  -> the circle appears on `Center`, the camera follows
	                     it, and the movement controls come back (the
	                     landing's lock took them; the server anchors the
	                     body, so input steers only the circle).
	  each frame      -> the move vector, camera-relative, moves a TARGET
	                     over any floor (no room bounds since 2026-12-08), and
	                     the circle glides after it (an exponential lerp, so
	                     it eases in and out of every turn). The circle's
	                     centre is streamed (ReviveAimUpdate, 10 Hz).
	  click / time up -> ReviveAimConfirm with the circle's centre.
	  ReviveAimEnd    -> the circle stops where they land and STAYS while
	                     they drop onto it, fading at the impact
	                     (LandingImpact); the controls are locked again (the
	                     landing's LandingEnd hands them back) and the camera
	                     returns to the character.

	THE BODY IS HIDDEN FOR EVERYONE while a player aims, until they drop:
	the server sets AIMING_ATTRIBUTE on their character, and every client
	holds LocalTransparencyModifier at 1 on its parts and decals each frame
	(the landing's first frame poses the body 25 studs up, which some
	camera angles still caught).

	The server clamps and floor-checks every centre itself; this side only
	keeps the circle where the server would accept it.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local DungeonNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Dungeon)
local snapToGround = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.snapToGround)
local mobHitbox = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.mobHitbox)

--[ Constants ]--

-- How fast the TARGET moves, studs per second, and how quickly the circle
-- closes on it (per second; higher is tighter).
-- 20 and 5 since 2026-12-08 (28 and 10 before: a bit slower and a
-- softer glide, the user's call).
local CIRCLE_SPEED = 20
local CIRCLE_FOLLOW = 5
-- How often the centre is streamed to the server.
local UPDATE_INTERVAL = 0.1
-- The floor is looked for from this far over the aim's floor, and a floor
-- further than MAX_STEP from it is not a floor (the server's rule).
local PROBE_HEIGHT = 20
local MAX_STEP = 15
-- The camera's glide onto the circle and back.
local CAMERA_SECONDS = 0.35
-- The camera follows a point this far over the circle: the root's own
-- height over the floor when it can be read (2026-12-08: following the
-- circle itself, on the floor, dipped the camera as the aim began).
local DEFAULT_ROOT_LIFT = 3
-- The circle's white flash and fade at the impact, and the longest it
-- waits for one.
local CIRCLE_FLASH_SECONDS = 0.2
local CIRCLE_FADE_SECONDS = 0.2
local CIRCLE_LINGER_MAX_SECONDS = 3
-- Set by LifeService on the aiming player's character (keep in step).
local AIMING_ATTRIBUTE = "ReviveAiming"

--[ Controller ]--

local ReviveAimController = {
	Name = "ReviveAimController",
}

type Aim = {
	target: Vector3,
	shown: Vector3,
	floorY: number,
	seconds: number,
	endsAt: number,
	sentAt: number,
	sent: Vector3?,
	done: boolean,
	telegraph: mobHitbox.Telegraph,
	connections: { RBXScriptConnection },
}

ReviveAimController._aim = nil :: Aim?
ReviveAimController._playerControls = nil :: any
-- The characters hidden right now (any player's, while they aim).
ReviveAimController._hidden = {} :: { [Model]: boolean }

--[ Private Functions ]--

local function getControls(self: typeof(ReviveAimController)): any
	if self._playerControls then
		return self._playerControls
	end
	local playerScripts = Players.LocalPlayer:FindFirstChild("PlayerScripts")
	local moduleScript = playerScripts and playerScripts:FindFirstChild("PlayerModule")
	if not moduleScript then
		return nil
	end
	local ok, playerModule = pcall(require, moduleScript)
	if not ok or not playerModule then
		return nil
	end
	self._playerControls = (playerModule :: any):GetControls()
	return self._playerControls
end

-- The floor under `x, z` for this aim, or nil.
local function floorAt(aim: Aim, x: number, z: number): Vector3?
	local floor =
		snapToGround(Vector3.new(x, aim.floorY + PROBE_HEIGHT, z), { mapOnly = true, maxDistance = PROBE_HEIGHT * 2 })
	if floor and math.abs(floor.Y - aim.floorY) <= MAX_STEP then
		return floor
	end
	return nil
end

-- Every part and decal of `character` at `modifier` (1 hidden, 0 shown).
local function setCharacterHidden(character: Model, modifier: number)
	for _, descendant in character:GetDescendants() do
		if descendant:IsA("BasePart") or descendant:IsA("Decal") then
			(descendant :: any).LocalTransparencyModifier = modifier
		end
	end
end

function ReviveAimController._finish(self: typeof(ReviveAimController), confirm: boolean)
	local aim = self._aim
	if not aim or aim.done then
		return
	end
	aim.done = true
	if confirm then
		DungeonNetwork.ReviveAimConfirm.Fire(aim.shown)
	end
	-- The circle stays up until the server's ReviveAimEnd (it lands there).
end

function ReviveAimController._teardown(self: typeof(ReviveAimController))
	local aim = self._aim
	if not aim then
		return
	end
	self._aim = nil
	for _, connection in aim.connections do
		connection:Disconnect()
	end
	-- The circle stays put while they fall onto it, and fades at the impact.
	local telegraph = aim.telegraph
	local fading = false
	local stopListening: (() -> ())? = nil
	local function fadeOut()
		if fading then
			return
		end
		fading = true
		if stopListening then
			stopListening()
		end
		-- A mob hit's own ending (MobController.stepFlash): it flashes white
		-- with the fill punched to full over CIRCLE_FLASH_SECONDS, then fades
		-- out over CIRCLE_FADE_SECONDS (2026-12-08, the user's call).
		local started = os.clock()
		local fadeConnection: RBXScriptConnection
		fadeConnection = RunService.RenderStepped:Connect(function()
			local elapsed = os.clock() - started
			if not telegraph.model.Parent then
				fadeConnection:Disconnect()
				return
			end
			if elapsed < CIRCLE_FLASH_SECONDS then
				local share = elapsed / CIRCLE_FLASH_SECONDS
				mobHitbox.pose(telegraph, 1, 1, 1 - (1 - share) ^ 2, math.min(share * 2, 1))
				return
			end
			local share = math.clamp((elapsed - CIRCLE_FLASH_SECONDS) / CIRCLE_FADE_SECONDS, 0, 1)
			mobHitbox.pose(telegraph, 1, (1 - share) ^ 3, 1, 1)
			if share >= 1 then
				fadeConnection:Disconnect()
				telegraph.model:Destroy()
			end
		end)
	end
	stopListening = DungeonNetwork.LandingImpact.On(function(who: Player?)
		if who == Players.LocalPlayer then
			fadeOut()
		end
	end)
	task.delay(CIRCLE_LINGER_MAX_SECONDS, fadeOut)
	local controls = getControls(self)
	if controls then
		controls:Disable()
	end
	local camera = Blitz.OptionalController("IsometricCameraController")
	if camera then
		camera:ResetFocus(CAMERA_SECONDS)
	end
end

function ReviveAimController._step(self: typeof(ReviveAimController), dt: number)
	local aim = self._aim
	if not aim then
		return
	end
	if not aim.done then
		local controls = getControls(self)
		local move: Vector3 = if controls then controls:GetMoveVector() else Vector3.zero
		local camera = workspace.CurrentCamera
		if move.Magnitude > 0.01 and camera then
			local look = camera.CFrame.LookVector
			local right = camera.CFrame.RightVector
			local forward = Vector3.new(look.X, 0, look.Z)
			local side = Vector3.new(right.X, 0, right.Z)
			if forward.Magnitude > 0.01 and side.Magnitude > 0.01 then
				local direction = side.Unit * move.X - forward.Unit * move.Z
				if direction.Magnitude > 1 then
					direction = direction.Unit
				end
				local step = direction * CIRCLE_SPEED * dt
				local x = aim.target.X + step.X
				local z = aim.target.Z + step.Z
				-- Both axes, else slide along whichever still has floor.
				local tries = { { x, z }, { x, aim.target.Z }, { aim.target.X, z } }
				for _, try in tries do
					if floorAt(aim, try[1], try[2]) then
						aim.target = Vector3.new(try[1], aim.floorY, try[2])
						break
					end
				end
			end
		end
	end

	-- The circle glides after the target (frame-rate independent).
	local blend = 1 - math.exp(-CIRCLE_FOLLOW * dt)
	aim.shown = aim.shown:Lerp(aim.target, blend)
	local floor = floorAt(aim, aim.shown.X, aim.shown.Z)
	local y = if floor then floor.Y else aim.floorY
	aim.telegraph.model:PivotTo(CFrame.new(aim.shown.X, y, aim.shown.Z))
	-- No countdown fill (2026-12-08, the user's call): base and outline.
	mobHitbox.pose(aim.telegraph, 1, 1, 0, 0)

	if not aim.done then
		local now = os.clock()
		if now - aim.sentAt >= UPDATE_INTERVAL and aim.sent ~= aim.shown then
			aim.sentAt = now
			aim.sent = aim.shown
			DungeonNetwork.ReviveAimUpdate.Fire(aim.shown)
		end
		if now >= aim.endsAt then
			self:_finish(true)
		end
	end
end

function ReviveAimController._onStart(
	self: typeof(ReviveAimController),
	payload: {
		Center: Vector3,
		Seconds: number,
		Radius: number,
	}
)
	self:_teardown()
	local diameter = payload.Radius * 2
	local telegraph =
		mobHitbox.build(CFrame.new(payload.Center), { shape = "circle", size = Vector3.new(diameter, 0, diameter) })
	mobHitbox.tintGreen(telegraph)
	-- The wash and the edge at once; the fill starts from the centre.
	mobHitbox.pose(telegraph, 1, 1, 0, 0)
	local aim: Aim = {
		target = payload.Center,
		shown = payload.Center,
		floorY = payload.Center.Y,
		seconds = payload.Seconds,
		endsAt = os.clock() + payload.Seconds,
		sentAt = 0,
		sent = nil,
		done = false,
		telegraph = telegraph,
		connections = {},
	}
	self._aim = aim
	local floor = floorAt(aim, aim.shown.X, aim.shown.Z)
	local floorPosition = if floor then floor else aim.shown
	telegraph.model:PivotTo(CFrame.new(floorPosition))

	-- What the camera watches: a point at the root's height over the circle,
	-- carried with it (a part of its model), so the view stays level.
	local character = Players.LocalPlayer.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	local rootLift = DEFAULT_ROOT_LIFT
	if root and root:IsA("BasePart") then
		local under = snapToGround(root.Position, { mapOnly = true, maxDistance = 30 })
		if under then
			rootLift = math.clamp(root.Position.Y - under.Y, 0, 10)
		end
	end
	local focus = Instance.new("Part")
	focus.Name = "CameraFocus"
	focus.Size = Vector3.one * 0.2
	focus.Transparency = 1
	focus.Anchored = true
	focus.CanCollide = false
	focus.CanQuery = false
	focus.CanTouch = false
	focus.CFrame = CFrame.new(floorPosition + Vector3.new(0, rootLift, 0))
	focus.Parent = telegraph.model
	telegraph.model.Parent = workspace.CurrentCamera

	local camera = Blitz.OptionalController("IsometricCameraController")
	if camera then
		camera:FocusOnPart(focus, CAMERA_SECONDS)
	end
	local controls = getControls(self)
	if controls then
		controls:Enable()
	end

	table.insert(
		aim.connections,
		RunService.RenderStepped:Connect(function(dt: number)
			self:_step(dt)
		end)
	)
	-- A click, a tap or a gamepad A lands now. Input the game already took
	-- (a button, the thumbstick) does not.
	table.insert(
		aim.connections,
		UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessed: boolean)
			if gameProcessed then
				return
			end
			if
				input.UserInputType == Enum.UserInputType.MouseButton1
				or input.UserInputType == Enum.UserInputType.Touch
				or input.KeyCode == Enum.KeyCode.ButtonA
			then
				self:_finish(true)
			end
		end)
	)
end

-- Holds every aiming character hidden (re-applied each frame: other code
-- may write the modifier meanwhile), and shows one again the moment its
-- attribute clears.
function ReviveAimController._hideAimers(self: typeof(ReviveAimController))
	for _, player in Players:GetPlayers() do
		local character = player.Character
		if character and character:GetAttribute(AIMING_ATTRIBUTE) == true then
			self._hidden[character] = true
			setCharacterHidden(character, 1)
		end
	end
	for character in self._hidden do
		if character:GetAttribute(AIMING_ATTRIBUTE) ~= true or not character.Parent then
			self._hidden[character] = nil
			if character.Parent then
				setCharacterHidden(character, 0)
			end
		end
	end
end

--[ Initializers ]--

function ReviveAimController.Start(self: typeof(ReviveAimController))
	DungeonNetwork.ReviveAimStart.On(function(payload)
		self:_onStart(payload)
	end)
	DungeonNetwork.ReviveAimEnd.On(function()
		self:_teardown()
	end)
	Players.LocalPlayer.CharacterRemoving:Connect(function()
		self:_teardown()
	end)
	RunService.RenderStepped:Connect(function()
		self:_hideAimers()
	end)
end

return ReviveAimController
