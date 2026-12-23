--!strict
--[[
	Module: LobbyLandingService.lua
	Description:
	Server half of the Lobby join "landing": the same sequence as
	DungeonService:_runPlayerLanding, with the dungeon start marker swapped
	for workspace.IgnoreInstances.LobbySpawnPoint and none of the run
	bookkeeping (no dungeon gate, no exited/dead checks, no starter machine).

	  1. PlayerEventService.OnPlayerAdded (this player's client finished
	     preloading and called SetupCharacter) -> land them at a random
	     spot in SPAWN_ARC (2026-12-21): the arc of the plaza between the
	     fountain and the dungeon pads' steps, near the fountain, facing
	     the pads. A spot is kept only if open ground is under it (not a
	     crate, table or the basin) and nothing solid stands there; after
	     ARC_TRIES misses, one of the LobbySpawnPoint parts (four round
	     the fountain; the least recently used, ties at random).
	  2. Prime the LandingAnimation so every client fetches the asset during
	     the start delay.
	  3. Freeze the character in the animation's first frame (+25 studs)
	     while still at the staging spawn, let it replicate, then set the
	     HRP CFrame onto the spawn point (scattered a little sideways).
	  4. OnLandingStart (to the player): their LobbyLandingController drops the
	     loading screen and locks controls. The track resumes and the body
	     falls to the ground; Attributes.LandingFadeStart marks that moment,
	     and every client fades the character in from it
	     (LobbyLandingFadeController). Until then it is invisible, so nobody
	     sees it snap in frozen in the air.
	  5. OnLandingImpact (broadcast): dust + landing sound at the player.
	  6. OnLandingEnd (to the player): controls restored.

	Constants are DungeonService's join-landing values; keep them in sync.
]]

--[ Roblox Services ]--

local Debris = game:GetService("Debris")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local DungeonNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Dungeon)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local ScreenSweepData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ScreenSweepData)

--[ Constants ]--

-- Where players land: every Part named LobbySpawnPoint directly under
-- workspace.IgnoreInstances. Its CFrame is used as-is (position + facing),
-- so point its LookVector the way players should face when they touch down.
local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local SPAWN_POINT_NAME = "LobbySpawnPoint"
-- Sideways scatter (studs, either way) so two players sent to the same
-- point a moment apart do not land inside each other.
local LANDING_JITTER_STUDS = 2

-- The spawn arc (2026-12-21, drawn by the user): round the fountain's
-- centre, from `inner` to `outer` studs out, within `spread` degrees
-- either side of the way to the pads (`toward`); players face `toward`.
-- `floorY` is the plaza's height and `floorSlack` how far above it the
-- ground may be (higher is a crate, table or the basin's rim).
local SPAWN_ARC = {
	centre = Vector3.new(524, 26, -115),
	toward = Vector3.new(514, 26, -40),
	inner = 16.5,
	outer = 27,
	spread = 85,
	floorY = 26,
	floorSlack = 1.5,
}
local ARC_TRIES = 16
-- The space a landing player needs clear (studs).
local CLEAR_BOX = Vector3.new(3, 5, 3)
-- The root's height over the ground it stands on.
local ROOT_HEIGHT = 3

-- Same values as DungeonService's join landing.
local LANDING_START_DELAY = 0 -- armor / weapons finish welding before the pose
local LANDING_POSE_SETTLE = 0.2 -- frozen pose replicates before the teleport
local LANDING_POSE_HOLD_SECONDS = 0.5 -- pose is rendered everywhere before the reveal
local LANDING_DROP_SPEED = 0.75
local LANDING_IMPACT_DELAY = 1.6
local LANDING_DURATION = 1.7
-- Join landing: the drop waits until the screen is fully revealed (the
-- loader fade, then the cascade, both started by the landing cue) and a
-- further beat, so the player SEES themselves fall rather than landing
-- under the tiles.
local LANDING_DROP_AFTER_REVEAL_SECONDS = 0.35
local JOIN_DROP_DELAY_SECONDS = ScreenSweepData.JoinRevealSeconds + LANDING_DROP_AFTER_REVEAL_SECONDS
local LANDING_HOLD_TOLERANCE_STUDS = 2 -- see _holdLandingPosition

-- The isometric corner every client's camera faces in the hub (2026-12-19,
-- the new town): 2 = the default corner turned twice (Q Q), see
-- IsometricCamera.SetRotationCorner. Set on workspace (Attributes.CameraCorner)
-- at boot; IsometricCameraController reads it.
local LOBBY_CAMERA_CORNER = 2

--[ Helpers ]--

-- Ends the landing for every client: hidden dressing back, fade over.
local function clearLanding(character: Model)
	character:SetAttribute(Attributes.Landing, nil)
	character:SetAttribute(Attributes.LandingFadeStart, nil)
end

--[ Service ]--

local LobbyLandingService = {
	Name = "LobbyLandingService",
	Dependencies = { PlayerEventService } :: { any },
}

LobbyLandingService._landed = {} -- [Player]: true -- landed once this join
-- [spawn point] = os.clock() it was last handed out.
LobbyLandingService._spawnLastUsed = {} :: { [BasePart]: number }

--[ Private Functions ]--

-- The spawn point for the next landing: the least recently used one,
-- ties (every point unused at first) broken at random.
function LobbyLandingService._getSpawnPoint(self: typeof(LobbyLandingService)): BasePart?
	local ignoreInstances = workspace:FindFirstChild(IGNORE_INSTANCES_NAME)
	local candidates: { BasePart } = {}
	local oldest = math.huge
	if ignoreInstances then
		for _, child in ignoreInstances:GetChildren() do
			if child.Name == SPAWN_POINT_NAME and child:IsA("BasePart") then
				local used = self._spawnLastUsed[child] or 0
				if used < oldest then
					oldest = used
					table.clear(candidates)
				end
				if used == oldest then
					table.insert(candidates, child)
				end
			end
		end
	end
	if #candidates == 0 then
		warn(
			("[LobbyLandingService] workspace.%s.%s missing -- players stay at their spawn"):format(
				IGNORE_INSTANCES_NAME,
				SPAWN_POINT_NAME
			)
		)
		return nil
	end
	local spawnPoint = candidates[math.random(#candidates)]
	self._spawnLastUsed[spawnPoint] = os.clock()
	return spawnPoint
end

-- A random open spot in SPAWN_ARC for `character`'s root, or nil.
local function arcSpot(character: Model): CFrame?
	local arc = SPAWN_ARC
	local ahead = Vector3.new(arc.toward.X - arc.centre.X, 0, arc.toward.Z - arc.centre.Z).Unit
	local exclude: { Instance } = { character }
	for _, other in Players:GetPlayers() do
		if other.Character then
			table.insert(exclude, other.Character)
		end
	end
	local ray = RaycastParams.new()
	ray.FilterType = Enum.RaycastFilterType.Exclude
	ray.FilterDescendantsInstances = exclude
	ray.RespectCanCollide = true
	local overlap = OverlapParams.new()
	overlap.FilterType = Enum.RaycastFilterType.Exclude
	overlap.FilterDescendantsInstances = exclude
	overlap.RespectCanCollide = true
	for _ = 1, ARC_TRIES do
		local angle = math.rad((math.random() * 2 - 1) * arc.spread)
		-- Even over the area (more spots farther out, where there is more room).
		local share = math.random()
		local distance = math.sqrt(arc.inner ^ 2 + share * (arc.outer ^ 2 - arc.inner ^ 2))
		local direction = CFrame.Angles(0, angle, 0):VectorToWorldSpace(ahead)
		local at = arc.centre + direction * distance
		local hit = workspace:Raycast(Vector3.new(at.X, arc.floorY + 20, at.Z), Vector3.new(0, -30, 0), ray)
		if hit and math.abs(hit.Position.Y - arc.floorY) <= arc.floorSlack then
			local root = hit.Position + Vector3.new(0, ROOT_HEIGHT, 0)
			local box = CFrame.new(hit.Position + Vector3.new(0, CLEAR_BOX.Y / 2 + 0.2, 0))
			if #workspace:GetPartBoundsInBox(box, CLEAR_BOX, overlap) == 0 then
				local facing = Vector3.new(arc.toward.X, root.Y, arc.toward.Z)
				return CFrame.lookAt(root, facing)
			end
		end
	end
	return nil
end

-- Mirrors DungeonService:_teleportPlayerToStart minus the marker lookup.
function LobbyLandingService._teleportPlayerToSpawnPoint(self: typeof(LobbyLandingService), player: Player): CFrame?
	local character = player.Character
	if not character then
		return
	end

	local targetCFrame: CFrame
	local inArc = arcSpot(character)
	if inArc then
		targetCFrame = inArc
	else
		local spawnPoint = self:_getSpawnPoint()
		if not spawnPoint then
			return
		end
		-- A little sideways scatter, in the spawn CFrame's own right axis.
		local lateral = (math.random() * 2 - 1) * LANDING_JITTER_STUDS
		targetCFrame = spawnPoint.CFrame * CFrame.new(lateral, 0, 0)
	end

	-- Set the HumanoidRootPart CFrame DIRECTLY rather than character:PivotTo:
	-- the landing animation lifts the visible body +25 studs, which shifts the
	-- model's bounding-box pivot up, so PivotTo(ground) would sink the root
	-- below the floor. The HRP's own CFrame is unaffected by the animation.
	local hrp = character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if hrp then
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.CFrame = targetCFrame
	else
		character:PivotTo(targetCFrame)
	end
	return targetCFrame
end

-- Re-asserts the landing spot for `seconds` after the teleport (the pose
-- hold + the fall). The teleport is a server CFrame write on a root the
-- CLIENT owns; a client-side root write in the same window (a dash, a dodge,
-- mobile aim -- all gated client-side now, this is the safety net) would
-- otherwise win. Horizontal only: the humanoid settles vertically onto the
-- floor by itself and must not be fought.
function LobbyLandingService._holdLandingPosition(
	_self: typeof(LobbyLandingService),
	character: Model,
	hrp: BasePart,
	targetCFrame: CFrame,
	seconds: number
)
	task.spawn(function()
		local deadline = os.clock() + seconds
		while os.clock() < deadline do
			RunService.Heartbeat:Wait()
			if not character.Parent or not hrp.Parent then
				return
			end
			local offset = hrp.Position - targetCFrame.Position
			if Vector3.new(offset.X, 0, offset.Z).Magnitude > LANDING_HOLD_TOLERANCE_STUDS then
				hrp.AssemblyLinearVelocity = Vector3.zero
				hrp.CFrame = targetCFrame
			end
		end
	end)
end

-- Same dust + sound as DungeonService:_onLandingImpact. The Dungeons place
-- parents the clone under IgnoreInstances.ArcaneSpells; the Lobby may not
-- have that folder, so fall back to IgnoreInstances, then workspace.
function LobbyLandingService._onLandingImpact(_self: typeof(LobbyLandingService), player: Player)
	local character = player.Character
	local root = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not root then
		return
	end

	local vfxFolder = ReplicatedStorage.GameAssets:FindFirstChild("VFX")
	local dodgeFolder = vfxFolder and vfxFolder:FindFirstChild("Dodge")
	local template = dodgeFolder and dodgeFolder:FindFirstChild("Dodge")
	if not template then
		return
	end

	local ignoreInstances = workspace:FindFirstChild(IGNORE_INSTANCES_NAME)
	local parent = (ignoreInstances and ignoreInstances:FindFirstChild("ArcaneSpells")) or ignoreInstances or workspace

	local dodgeVFX = template:Clone()
	dodgeVFX:PivotTo(CFrame.new(root.Position) - Vector3.new(0, 3, 0))
	dodgeVFX.Parent = parent

	local attachment = dodgeVFX:FindFirstChild("Part") and dodgeVFX.Part:FindFirstChild("Attachment")
	if attachment then
		for _, particle in attachment:GetChildren() do
			if particle:IsA("ParticleEmitter") then
				particle:Emit(20)
			end
		end
	end

	local landingSound = dodgeVFX:FindFirstChild("Part") and dodgeVFX.Part:FindFirstChild("Landing")
	if landingSound then
		landingSound:Play()
	end

	Debris:AddItem(dodgeVFX, 5)
end

-- DungeonService:_runPlayerLanding, minus the run bookkeeping.
function LobbyLandingService._runPlayerLanding(self: typeof(LobbyLandingService), player: Player)
	if self._landed[player] then
		return
	end
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not character or not humanoid or not hrp then
		return
	end
	if humanoid.Health <= 0 or character:GetAttribute(Attributes.Death) == true then
		return
	end

	self._landed[player] = true

	-- Mark the character as mid-fall for every client (Attributes.Landing);
	-- cleared on the landing beat below.
	character:SetAttribute(Attributes.Landing, true)

	local animator = humanoid:FindFirstChildOfClass("Animator")
	local animationsFolder = ReplicatedStorage.GameAssets:FindFirstChild("Animations")
	local landAnimation = animationsFolder and animationsFolder:FindFirstChild("LandingAnimation")
	-- Guarded: a load that throws (the engine has reported a valid id as
	-- empty on a cold start) must not abort the landing with the Landing
	-- attribute still set. The landing then runs without the pose.
	local landAnimationTrack: AnimationTrack? = nil
	if animator and landAnimation and landAnimation:IsA("Animation") then
		local loaded, track = pcall(animator.LoadAnimation, animator, landAnimation)
		if loaded then
			landAnimationTrack = track
		else
			warn("[LobbyLandingService] Landing animation did not load: " .. tostring(track))
		end
	end

	-- Top priority so the pose overrides whatever else is on the Animator
	-- (default idle, the owner's weapon idle) instead of stopping it; the
	-- idle resumes underneath when the landing finishes.
	if landAnimationTrack then
		landAnimationTrack.Priority = Enum.AnimationPriority.Action4

		-- PRIME: a server-side Play makes each client fetch the animation
		-- asset. Zero-length play-then-stop hands them the whole start delay
		-- to download it, so the real freeze below lands on a resident asset.
		landAnimationTrack:Play(0, 1, 1)
		landAnimationTrack:Stop(0)
	end

	task.spawn(function()
		-- Brief hold so armor / weapons / appearance finish welding before we
		-- pose the character (otherwise they pop in mid-landing).
		task.wait(LANDING_START_DELAY)
		if not character.Parent or not hrp.Parent then
			return
		end

		-- Pose into the animation's first frame (+25 studs) while STILL at the
		-- staging spawn -- off-map, and the joiner's own view is behind the
		-- loading screen. Frozen (speed 0), no fade-in.
		if landAnimationTrack then
			landAnimationTrack:Play(0, 1, 0)
		end

		-- Let the frozen pose apply + replicate before we move into view.
		task.wait(LANDING_POSE_SETTLE)
		if not character.Parent or not hrp.Parent then
			return
		end

		-- Teleport in. The character arrives already in the +25 pose.
		local targetCFrame = self:_teleportPlayerToSpawnPoint(player)
		if targetCFrame then
			self:_holdLandingPosition(
				character,
				hrp,
				targetCFrame,
				LANDING_POSE_HOLD_SECONDS + JOIN_DROP_DELAY_SECONDS + LANDING_DURATION
			)
		end

		-- Hold the frozen frame in place, still behind the loading screen, so
		-- the pose has rendered on every client before anyone sees it.
		task.wait(LANDING_POSE_HOLD_SECONDS)
		if not character.Parent or not hrp.Parent then
			if character.Parent then
				clearLanding(character)
			end
			return
		end

		-- Reveal: drop the joiner's loading screen + lock controls.
		DungeonNetwork.LandingStart.Fire(player, targetCFrame)

		-- Hold the frozen pose until the screen has revealed.
		task.wait(JOIN_DROP_DELAY_SECONDS)
		if not character.Parent or not hrp.Parent then
			if character.Parent then
				clearLanding(character)
			end
			return
		end

		-- Drop: resume the animation from the frozen pose down to the ground,
		-- and start every client's fade-in from this moment.
		character:SetAttribute(Attributes.LandingFadeStart, workspace:GetServerTimeNow())
		if landAnimationTrack then
			landAnimationTrack:AdjustSpeed(LANDING_DROP_SPEED)
		end

		-- Impact beat -- broadcast so any client can play VFX at the landing
		-- player's position.
		task.delay(LANDING_IMPACT_DELAY, function()
			if not character.Parent then
				return
			end
			self:_onLandingImpact(player)
			DungeonNetwork.LandingImpact.FireAll(player)
		end)

		-- End -- restore controls.
		task.delay(LANDING_DURATION, function()
			if character.Parent then
				clearLanding(character)
			end
			DungeonNetwork.LandingEnd.Fire(player)
		end)
	end)
end

--[ Lifecycle ]--

function LobbyLandingService.Start(self: typeof(LobbyLandingService))
	workspace:SetAttribute(Attributes.CameraCorner, LOBBY_CAMERA_CORNER)

	-- PlayerEventService.OnPlayerAdded fires AFTER this player's client
	-- finishes preloading (PlayerEventController waits on OnPreloadComplete
	-- before calling SetupCharacter) -- the same per-player "ready" cue
	-- DungeonService lands on.
	PlayerEventService.OnPlayerAdded:Connect(function(player: Player)
		self:_runPlayerLanding(player)
	end)

	Players.PlayerRemoving:Connect(function(player: Player)
		self._landed[player] = nil
	end)
end

return LobbyLandingService
