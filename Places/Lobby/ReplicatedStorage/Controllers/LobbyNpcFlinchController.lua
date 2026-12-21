--!strict
--[[
	Module: LobbyNpcFlinchController.lua
	Description:
	The hub's NPCs yelp when a player swings at them or shoots at them
	(2026-12-20), on every client. They take no damage and do not move
	(the cower pose was removed the same day); they yelp a line in
	character (HubNpcLines "ouch", through LobbyNpcBarkController's
	bubble), and stop and turn once toward whoever struck them
	(LobbyNpcLifeController:Startle).

	HURT FACE (2026-12-20: they looked pleased to be hit). For
	HURT_FACE_SECONDS after a hit (renewed by each hit) the head's face
	layers (CharacterFaceData's EyeColor, EyeOutline, Brow, Mouth) hide and
	one of HURT_FACES shows instead: shouting, or an annoyed frown (the
	game's own angry mob faces).

	SWINGS. The local player's swing arrives through :OnSwing (core's
	client MeleeWeapon calls it, with the weapon's reach); other players'
	through Combat.MeleeSwingReplicated. An NPC is struck if its root is
	inside the same box the server's swing checks: SWING_WIDTH wide, from
	2 studs behind the swinger to `reach` in front.

	SHOTS. Every shot is broadcast to every client (ProjectileCast's
	SpawnProjectile). Its path is traced here in short steps until it meets
	the world; an NPC within SHOT_RADIUS of it reacts the moment the
	shot is fired.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

--[ Imports ]--

local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local Combat = require(ReplicatedStorage.Submodules.Core.Source.Network.Combat)

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local NPC_FOLDER_NAME = "NPCs"
local FIND_TIMEOUT_SECONDS = 30

-- The swing box (as the server's MeleeWeapon builds it).
local SWING_WIDTH = 10
local DEFAULT_REACH = 8
-- How close a shot must pass, and the step and the farthest it is traced.
local SHOT_RADIUS = 3
local SHOT_STEP_SECONDS = 1 / 30
local SHOT_MAX_SECONDS = 3

-- The face worn while hurt (see the header), and for how long; as long
-- as the NPC holds its startled facing (LobbyNpcLifeController).
local HURT_FACES = {
	"rbxassetid://3065188986",
	"rbxassetid://15590506766",
}
local HURT_FACE_NAME = "HurtFace"
local HURT_FACE_SECONDS = 2.5
local FACE_LAYERS = { "EyeColor", "EyeOutline", "Brow", "Mouth" }

--[ Types ]--

type Npc = {
	model: Model,
	root: BasePart,
}

--[ Controller ]--

local LobbyNpcFlinchController = {
	Name = "LobbyNpcFlinchController",
}

local npcs: { [Model]: Npc } = {}
-- The latest hit on each hurt NPC (a newer hit renews the face).
local hurtTokens: { [Model]: number } = {}

--[ Helpers ]--

local function track(model: Instance)
	if not model:IsA("Model") or npcs[model] then
		return
	end
	task.spawn(function()
		local root = model:WaitForChild("HumanoidRootPart", 10)
		if not root or not root:IsA("BasePart") then
			return
		end
		npcs[model] = {
			model = model,
			root = root,
		}
	end)
end

-- Shows the hurt face on `model` for HURT_FACE_SECONDS from now.
local function showHurtFace(model: Model)
	local head = model:FindFirstChild("Head")
	if not (head and head:IsA("BasePart")) then
		return
	end
	local hurt = head:FindFirstChild(HURT_FACE_NAME)
	if not (hurt and hurt:IsA("Decal")) then
		local decal = Instance.new("Decal")
		decal.Name = HURT_FACE_NAME
		decal.Face = Enum.NormalId.Front
		decal.Texture = HURT_FACES[math.random(#HURT_FACES)]
		decal.Parent = head
		hurt = decal
	end
	for _, name in FACE_LAYERS do
		local layer = head:FindFirstChild(name)
		if layer and layer:IsA("Decal") then
			layer.Transparency = 1
		end
	end
	local token = (hurtTokens[model] or 0) + 1
	hurtTokens[model] = token
	task.delay(HURT_FACE_SECONDS, function()
		if hurtTokens[model] ~= token then
			return
		end
		hurtTokens[model] = nil
		local face = head:FindFirstChild(HURT_FACE_NAME)
		if face then
			face:Destroy()
		end
		for _, name in FACE_LAYERS do
			local layer = head:FindFirstChild(name)
			if layer and layer:IsA("Decal") then
				layer.Transparency = 0
			end
		end
	end)
end

-- `npc` was struck by `attacker`: it stops, turns toward them, looks
-- hurt, and yelps.
local function react(npc: Npc, attacker: Model?)
	showHurtFace(npc.model)
	local life = Blitz.OptionalController("LobbyNpcLifeController")
	if life then
		life:Startle(npc.model, attacker)
	end
	-- Every hit yelps, at once (2026-12-20: no cooldown).
	local barks = Blitz.OptionalController("LobbyNpcBarkController")
	if barks then
		barks:Yelp(npc.model)
	end
end

-- The character standing nearest `position` (who fired a shot from it).
local function shooterAt(position: Vector3): Model?
	local best: Model? = nil
	local bestDistance = math.huge
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if root and root:IsA("BasePart") then
			local distance = (root.Position - position).Magnitude
			if distance < bestDistance then
				best, bestDistance = character, distance
			end
		end
	end
	return best
end

local function swing(character: Model?, reach: number)
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then
		return
	end
	local look = root.CFrame.LookVector * Vector3.new(1, 0, 1)
	if look.Magnitude < 1e-3 then
		return
	end
	local frame = CFrame.lookAt(root.Position, root.Position + look.Unit)
	for _, npc in npcs do
		local at = frame:PointToObjectSpace(npc.root.Position)
		-- Forward is -Z: from 2 studs behind to `reach` in front.
		if math.abs(at.X) <= SWING_WIDTH / 2 and math.abs(at.Y) <= SWING_WIDTH / 2 and at.Z <= 2 and at.Z >= -reach then
			react(npc, character)
		end
	end
end

local function shot(origin: Vector3, velocity: Vector3, acceleration: Vector3, maxRange: number)
	local ignore = {}
	for _, player in Players:GetPlayers() do
		if player.Character then
			table.insert(ignore, player.Character)
		end
	end
	-- The per-player invisible baseplates (IgnoreListService's mouse
	-- plates, ~130 studs wide at each player's feet) do not stop a shot
	-- (2026-12-21). Looked up per shot, as they are made after join.
	local plates = workspace:FindFirstChild("PlayerBaseplates")
	if plates then
		table.insert(ignore, plates)
	end
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = ignore
	local struck: { [Npc]: number } = {}
	local position = origin
	local travelled = 0
	local t = 0
	while t < SHOT_MAX_SECONDS and travelled < maxRange do
		t += SHOT_STEP_SECONDS
		local nextPosition = origin + velocity * t + acceleration * (0.5 * t * t)
		local step = nextPosition - position
		for _, npc in npcs do
			if struck[npc] then
				continue
			end
			-- Closest approach of this step to the NPC's body.
			local toNpc = npc.root.Position - position
			local length = step.Magnitude
			local along = if length > 1e-4 then math.clamp(toNpc:Dot(step) / (length * length), 0, 1) else 0
			if (toNpc - step * along).Magnitude <= SHOT_RADIUS then
				struck[npc] = t
			end
		end
		local hit = workspace:Raycast(position, step, params)
		if hit then
			break
		end
		travelled += step.Magnitude
		position = nextPosition
	end
	-- At once, not when the shot would get there (2026-12-20).
	local shooter = shooterAt(origin)
	for npc in struck do
		react(npc, shooter)
	end
end

--[ Public ]--

-- The local player swung a melee weapon of `reach` studs (core's client
-- MeleeWeapon).
function LobbyNpcFlinchController.OnSwing(_self: typeof(LobbyNpcFlinchController), character: Model, reach: number)
	swing(character, reach)
end

--[ Lifecycle ]--

function LobbyNpcFlinchController.Start(_self: typeof(LobbyNpcFlinchController))
	Combat.MeleeSwingReplicated.On(function(payload)
		local character = payload.Character
		if character and character ~= Players.LocalPlayer.Character then
			swing(character, DEFAULT_REACH)
		end
	end)

	local remotes = ReplicatedStorage.Submodules.Core.Libraries.ProjectileCast.Assets.Remotes
	local spawnProjectile = remotes:WaitForChild("SpawnProjectile", FIND_TIMEOUT_SECONDS)
	if spawnProjectile and spawnProjectile:IsA("RemoteEvent") then
		spawnProjectile.OnClientEvent:Connect(function(data: any)
			if type(data) ~= "table" then
				return
			end
			local origin, velocity = data.Origin, data.Velocity
			if typeof(origin) ~= "Vector3" or typeof(velocity) ~= "Vector3" then
				return
			end
			local acceleration = if typeof(data.Acceleration) == "Vector3" then data.Acceleration else Vector3.zero
			local maxRange = if type(data.MaxRange) == "number" then data.MaxRange else 200
			shot(origin, velocity, acceleration, maxRange)
		end)
	end

	task.spawn(function()
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, FIND_TIMEOUT_SECONDS)
		local folder = ignore and ignore:WaitForChild(NPC_FOLDER_NAME, FIND_TIMEOUT_SECONDS)
		if not folder then
			return
		end
		for _, child in folder:GetChildren() do
			track(child)
		end
		folder.ChildAdded:Connect(track)
	end)
end

return LobbyNpcFlinchController
