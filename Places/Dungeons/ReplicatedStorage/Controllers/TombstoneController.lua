--!strict
--[[
     Module: TombstoneController.lua
     Description:
     Client-side death-marker renderer. THE MARKER IS A GRAVE again since
     2026-12-22 (the user's call): the Model named Grave under
     GameAssets.Tombstones (a stylized headstone, Tripo), rising out of
     the floor where the player fell, their name over it up close. The
     soul wisp below (2026-12-03 to 2026-12-22) is drawn only if that
     model is missing. THE WISP: a small pale flame floating where the player fell, their
     name over it and a thin thread running down into the floor (the Soul
     Broker's hold on it: the paid revive buys it back). ITS NAME SHOWS
     ONLY UP CLOSE: the label is clear until the local player comes within
     NAME_SHOW_STUDS, fades in, and fades out again as they leave. (For a
     few hours the dead player's relics lay in a ring round it; removed
     the same day, the user's call.) The wisp is a placeholder
     built here; a Model named SoulWisp under GameAssets.Tombstones (with a
     PrimaryPart) is used in its place once one is made.
     Observes LifeController.DeathState
     (entries carry phase, deathPosition, diedAtServerTime and, once the
     revive window has closed, fullyDiedAtServerTime) and spawns / tweens
     / destroys a tombstone instance locally per FULLY dead player. A
     DOWNED player (phase "downed", revive window open) gets no marker:
     the body is lying right there and may yet stand back up. Server
     doesn't track the marker at all — it just publishes the death
     metadata.

     Why client-side instead of server-instanced:
       - Tombstones are pure visual; no gameplay system reads or interacts
         with the instance on the server.
       - Each client runs the rise tween at their own frame rate (60-120Hz)
         instead of inheriting Roblox's ~20Hz CFrame replication interp.
       - No server-side bookkeeping (registry table, cleanup on revive /
         player leave, race-checks across task.delays) — the DeathState
         observer is the single source of truth.

     Timing:
       - SPAWN_DELAY_AFTER_FULL_DEATH (= the body fade + a small buffer)
         gates when the tombstone appears after the window closes.
         Computed against the entry's fullyDiedAtServerTime so all clients
         agree on the spawn moment regardless of when they observed the
         change.
       - Late joiners get the snapshot via Observe's initial fire. If the
         full death is older than SPAWN_DELAY_AFTER_FULL_DEATH at the time
         of join, we spawn immediately (no wait).

     Cleanup:
       - DeathState entry vanishes (revive / player leave) → destroy
         the local instance + cancel any pending spawn task.
       - A "downed" entry never schedules anything, so the phase flipping
         to "dead" on a later observation is what schedules the spawn.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TextChatService = game:GetService("TextChatService")
local TweenService = game:GetService("TweenService")

--[ Exports & Types & Defaults ]--

local LifeController = require(ReplicatedStorage.Controllers.LifeController)

local TombstoneController = {
	Name = "TombstoneController",
	Dependencies = { LifeController } :: { any },
}

--[ Tuning ]--

-- The authored wisp, when there is one: a Model with a PrimaryPart under
-- GameAssets.Tombstones. A TextLabel named PlayerName anywhere in it gets
-- the player's name.
local WISP_PREFAB_NAME = "SoulWisp"

-- THE GRAVE (GameAssets.Tombstones.Grave, a Model with a PrimaryPart at
-- its base): it rises out of the floor this far over this long, turned a
-- little at random so two never line up, its name this high over it.
local GRAVE_PREFAB_NAME = "Grave"
-- The old gravestone (to 2026-12-03), whose name tag the grave wears.
local OLD_TOMBSTONE_NAME = "Default"
local GRAVE_RISE_SECONDS = 0.9
local GRAVE_YAW_JITTER_DEGREES = 12
local GRAVE_NAME_CLEARANCE_STUDS = 1.2

-- The placeholder wisp.
local WISP_COLOR = Color3.fromRGB(150, 215, 255)
local WISP_CORE_STUDS = 1.1
-- How high over the floor it floats, how long it takes to rise there, and
-- its slow bob once it has.
local WISP_HEIGHT_STUDS = 3.2
local WISP_RISE_SECONDS = 1
local WISP_BOB_STUDS = 0.25
local WISP_BOB_SECONDS = 1.6
local WISP_LIGHT_RANGE = 10
local WISP_THREAD_WIDTH = 0.08
local WISP_NAME_OFFSET_STUDS = 1.6

-- THE NAME: shown while the local player is this close (flat distance),
-- over this long each way, checked this often.
local NAME_SHOW_STUDS = 14
local NAME_FADE_SECONDS = 0.35
local NAME_CHECK_SECONDS = 0.15
local NAME_STROKE_TRANSPARENCY = 0.4

-- Delay from the moment of FULL death (the revive window closing) to the
-- start of the rise tween. Sized so the marker only appears AFTER the
-- body has faded out (LifeController's CHARACTER_FADE_DURATION, 1s) —
-- for the dead player the rise plays under their fade-to-black; for
-- other players it reads as "the body fades, then the marker rises."
-- Slight desync is fine — other players have no fade to align with.
local SPAWN_DELAY_AFTER_FULL_DEATH = 2

-- Where to parent the tombstone in the world tree. Falls back to
-- workspace if IgnoreInstances.ArcaneSpells isn't present yet.
local function getTombstoneContainer(): Instance
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local arcaneSpells = ignore and ignore:FindFirstChild("ArcaneSpells")
	return arcaneSpells or workspace
end

-- Raycast filter for the ground-finding raycast. Excludes the dying
-- player's character so the tombstone sits on the actual floor instead
-- of on top of the ragdoll.
local function getGroundRaycastParams(excludeCharacter: Model?): RaycastParams
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	if excludeCharacter then
		params.FilterDescendantsInstances = { excludeCharacter }
	end
	return params
end

-- The first solid, visible surface under `origin` (2026-12-22: the grave
-- stood on the rooms' invisible PrimaryPart boxes, floating over the
-- floor). See-through or non-colliding hits are stepped past.
local GROUND_MAX_PASSES = 6
local function castGround(origin: Vector3, depth: number, excludeCharacter: Model?): RaycastResult?
	local params = getGroundRaycastParams(excludeCharacter)
	local skipped: { Instance } = if excludeCharacter then { excludeCharacter } else {}
	for _ = 1, GROUND_MAX_PASSES do
		local hit = workspace:Raycast(origin, Vector3.new(0, -depth, 0), params)
		if not hit then
			return nil
		end
		local part = hit.Instance
		if not part:IsA("BasePart") or (part.Transparency < 0.5 and part.CanCollide) then
			return hit
		end
		table.insert(skipped, part)
		params.FilterDescendantsInstances = skipped
	end
	return nil
end

--[ State ]--

-- Per-userId local tombstone instance. Cleared when the player's
-- DeathState entry vanishes (revive / player leave) or when a fresh
-- death replaces an older one.
TombstoneController._tombstones = {} :: { [number]: Instance }

-- Per-userId pending spawn token. When we schedule a delayed spawn we
-- stamp a unique token; the delay callback compares it against the
-- current token before spawning. Any subsequent DeathState change for
-- that userId stamps a new token, invalidating any in-flight delays.
-- Cheaper than tracking task handles (which task.cancel doesn't support
-- ergonomically when the closure has already captured upvalues).
TombstoneController._pendingTokens = {} :: { [number]: any }

--[ Helpers ]--

local function quiet(part: BasePart)
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
end

-- The grave at `floor`, sunk out of sight under it (the caller raises it),
-- with a name tag over it; nil when there is no Grave model.
local function buildGrave(displayName: string, floor: Vector3): (Model?, CFrame?)
	local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
	local folder = gameAssets and gameAssets:FindFirstChild("Tombstones")
	local prefab = folder and folder:FindFirstChild(GRAVE_PREFAB_NAME)
	if not (prefab and prefab:IsA("Model")) then
		return nil, nil
	end
	local grave = prefab:Clone()
	for _, descendant in grave:GetDescendants() do
		if descendant:IsA("BasePart") then
			quiet(descendant)
		end
	end
	local _, size = grave:GetBoundingBox()
	local yaw = math.rad((math.random() * 2 - 1) * GRAVE_YAW_JITTER_DEGREES)
	-- Its pivot is its base and its inscribed face its front (the model is
	-- authored that way), turned to this player's camera (its corner is
	-- rolled per server and players turn it), give or take the jitter.
	local facing = CFrame.new(floor)
	local camera = workspace.CurrentCamera
	if camera then
		local toCamera = camera.CFrame.Position - floor
		local flat = Vector3.new(toCamera.X, 0, toCamera.Z)
		if flat.Magnitude > 0.01 then
			facing = CFrame.lookAt(floor, floor + flat)
		end
	end
	local rest = facing * CFrame.Angles(0, yaw, 0)
	grave:PivotTo(rest - Vector3.new(0, size.Y, 0))

	local anchorPart = grave.PrimaryPart or grave:FindFirstChildWhichIsA("BasePart", true)
	-- THE OLD GRAVESTONE'S TAG (GameAssets.Tombstones.Default's NameTag:
	-- "Gravestone", and "(name)" under it), the user's call, 2026-12-22.
	local oldTombstone = folder and folder:FindFirstChild(OLD_TOMBSTONE_NAME)
	local oldTag = oldTombstone and oldTombstone:FindFirstChild("NameTag", true)
	if anchorPart and oldTag and oldTag:IsA("BillboardGui") then
		local tag = oldTag:Clone()
		tag.Adornee = anchorPart
		local anchorHeight = (grave:GetPivot():Inverse() * anchorPart.CFrame).Position.Y
		tag.StudsOffset = Vector3.zero
		tag.StudsOffsetWorldSpace = Vector3.new(0, size.Y - anchorHeight + GRAVE_NAME_CLEARANCE_STUDS, 0)
		local playerName = tag:FindFirstChild("PlayerName")
		if playerName and playerName:IsA("TextLabel") then
			playerName.Text = "(" .. displayName .. ")"
		end
		tag.Parent = grave
	elseif anchorPart then
		local tag = Instance.new("BillboardGui")
		tag.Name = "NameTag"
		tag.Size = UDim2.fromOffset(200, 28)
		tag.MaxDistance = 150
		tag.LightInfluence = 0
		tag.Adornee = anchorPart
		-- Over the top of the stone, wherever the anchor part sits in it.
		local anchorHeight = (grave:GetPivot():Inverse() * anchorPart.CFrame).Position.Y
		tag.StudsOffsetWorldSpace = Vector3.new(0, size.Y - anchorHeight + GRAVE_NAME_CLEARANCE_STUDS, 0)
		local label = Instance.new("TextLabel")
		label.Name = "PlayerName"
		label.BackgroundTransparency = 1
		label.Size = UDim2.fromScale(1, 1)
		label.Font = Enum.Font.GothamBold
		label.Text = displayName
		label.TextColor3 = Color3.new(1, 1, 1)
		label.TextSize = 16
		label.TextTransparency = 1
		label.TextStrokeTransparency = 1
		label.Parent = tag
		tag.Parent = grave
	end
	return grave, rest
end

-- The wisp at `floor`: the authored one, else the placeholder. Returns the
-- model and the part that floats (tweened by the caller).
local function buildWisp(displayName: string, floor: Vector3): (Model, BasePart?)
	local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
	local folder = gameAssets and gameAssets:FindFirstChild("Tombstones")
	local prefab = folder and folder:FindFirstChild(WISP_PREFAB_NAME)
	if prefab and prefab:IsA("Model") and prefab.PrimaryPart then
		local clone = prefab:Clone()
		for _, descendant in clone:GetDescendants() do
			if descendant:IsA("TextLabel") and descendant.Name == "PlayerName" then
				descendant.Text = displayName
			end
		end
		clone:PivotTo(CFrame.new(floor))
		return clone, clone.PrimaryPart
	end

	local model = Instance.new("Model")
	local core = Instance.new("Part")
	core.Name = "Core"
	core.Shape = Enum.PartType.Ball
	core.Material = Enum.Material.Neon
	core.Color = WISP_COLOR
	core.Transparency = 0.15
	core.Size = Vector3.one * WISP_CORE_STUDS
	core.CFrame = CFrame.new(floor)
	quiet(core)
	core.Parent = model
	model.PrimaryPart = core

	local light = Instance.new("PointLight")
	light.Color = WISP_COLOR
	light.Range = WISP_LIGHT_RANGE
	light.Brightness = 1.5
	light.Parent = core

	local flame = Instance.new("ParticleEmitter")
	flame.Texture = "rbxasset://textures/particles/fire_main.dds"
	flame.Color = ColorSequence.new(WISP_COLOR)
	flame.LightEmission = 1
	flame.Rate = 18
	flame.Lifetime = NumberRange.new(0.6, 1)
	flame.Speed = NumberRange.new(1.5, 2.5)
	flame.SpreadAngle = Vector2.new(12, 12)
	flame.Acceleration = Vector3.new(0, 2, 0)
	flame.EmissionDirection = Enum.NormalId.Top
	flame.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1.4),
		NumberSequenceKeypoint.new(1, 0),
	})
	flame.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.2),
		NumberSequenceKeypoint.new(1, 1),
	})
	flame.Parent = core

	-- The thread into the floor: from the flame down to where it will hang.
	local top = Instance.new("Attachment")
	top.Parent = core
	local bottom = Instance.new("Attachment")
	bottom.Position = Vector3.new(0, -WISP_HEIGHT_STUDS, 0)
	bottom.Parent = core
	local thread = Instance.new("Beam")
	thread.Attachment0 = top
	thread.Attachment1 = bottom
	thread.Width0 = WISP_THREAD_WIDTH
	thread.Width1 = WISP_THREAD_WIDTH
	thread.FaceCamera = true
	thread.Color = ColorSequence.new(WISP_COLOR)
	thread.LightEmission = 1
	thread.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.3),
		NumberSequenceKeypoint.new(1, 0.9),
	})
	thread.Parent = core

	local tag = Instance.new("BillboardGui")
	tag.Name = "NameTag"
	tag.Size = UDim2.fromOffset(200, 28)
	tag.StudsOffset = Vector3.new(0, WISP_NAME_OFFSET_STUDS, 0)
	tag.MaxDistance = 150
	tag.LightInfluence = 0
	local label = Instance.new("TextLabel")
	label.Name = "PlayerName"
	label.BackgroundTransparency = 1
	label.Size = UDim2.fromScale(1, 1)
	label.Font = Enum.Font.GothamBold
	label.Text = displayName
	label.TextColor3 = Color3.new(1, 1, 1)
	label.TextSize = 16
	-- Clear until someone is near (see NAME_SHOW_STUDS).
	label.TextTransparency = 1
	label.TextStrokeTransparency = 1
	label.Parent = tag
	tag.Parent = core

	return model, core
end

function TombstoneController._destroyTombstone(self: typeof(TombstoneController), userId: number)
	-- Invalidate any pending spawn for this userId.
	self._pendingTokens[userId] = nil

	local instance = self._tombstones[userId]
	if not instance then
		return
	end
	instance:Destroy()
	self._tombstones[userId] = nil
end

-- Builds the marker in place: the wisp rising from the floor to where it
-- floats, and the relics round it. Called either immediately (late joiner
-- past the spawn delay) or from the delayed spawn closure. No-op if a
-- marker for this userId already exists (defensive against double-spawn
-- races).
function TombstoneController._spawnTombstone(
	self: typeof(TombstoneController),
	userId: number,
	player: Player,
	recordedDeathPosition: Vector3?
)
	if self._tombstones[userId] then
		return
	end

	-- The body never moves between downed and dead, so its root part and
	-- the server's recorded position agree; the record covers a character
	-- that has already been removed.
	local character = player and player.Character
	local rootPart = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	local deathPosition = ((rootPart and rootPart.Position) or recordedDeathPosition) :: Vector3

	-- Raycast down to find the ground, excluding the dying player's
	-- character so we don't hit the ragdoll body.
	local hit = castGround(deathPosition, 50, character)
	local groundY = hit and hit.Position.Y or (deathPosition.Y - 3)
	local floor = Vector3.new(deathPosition.X, groundY, deathPosition.Z)

	local displayName = player.DisplayName ~= "" and player.DisplayName or player.Name

	local graveMarker = self:_raiseGrave(displayName, floor, "Grave_" .. userId)
	if graveMarker then
		self._tombstones[userId] = graveMarker
		return
	end
	local marker = Instance.new("Model")
	marker.Name = "SoulWisp_" .. userId

	local wisp, floater = buildWisp(displayName, floor)
	wisp.Name = "Wisp"
	wisp.Parent = marker

	marker.Parent = getTombstoneContainer()
	self._tombstones[userId] = marker

	-- It rises out of the floor to where it floats, then bobs there.
	if floater then
		local hover = CFrame.new(floor + Vector3.new(0, WISP_HEIGHT_STUDS, 0))
		local rise = TweenService:Create(
			floater,
			TweenInfo.new(WISP_RISE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
			{ CFrame = hover }
		)
		rise.Completed:Once(function()
			if floater.Parent then
				TweenService:Create(
					floater,
					TweenInfo.new(WISP_BOB_SECONDS, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true),
					{ CFrame = hover + Vector3.new(0, WISP_BOB_STUDS, 0) }
				):Play()
			end
		end)
		rise:Play()
	end

	self:_showNameNear(marker, floor)
end

-- Its name, only while the local player is near (see NAME_SHOW_STUDS).
function TombstoneController._showNameNear(_self: typeof(TombstoneController), marker: Model, floor: Vector3)
	-- Every line of its tag (the grave's: "Gravestone" and the name),
	-- back to its own look when shown.
	local labels: { TextLabel } = {}
	local shownLook: { [TextLabel]: { text: number, stroke: number } } = {}
	for _, descendant in marker:GetDescendants() do
		if descendant:IsA("TextLabel") and descendant:FindFirstAncestorOfClass("BillboardGui") then
			local authored = descendant.Name ~= "PlayerName" or descendant.TextTransparency < 1
			shownLook[descendant] = {
				text = if authored then descendant.TextTransparency else 0,
				stroke = if authored then descendant.TextStrokeTransparency else NAME_STROKE_TRANSPARENCY,
			}
			descendant.TextTransparency = 1
			descendant.TextStrokeTransparency = 1
			table.insert(labels, descendant)
		end
	end
	if #labels > 0 then
		task.spawn(function()
			local shown = false
			local fade = TweenInfo.new(NAME_FADE_SECONDS, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut)
			while marker.Parent do
				local localCharacter = Players.LocalPlayer.Character
				local localRoot = localCharacter and localCharacter:FindFirstChild("HumanoidRootPart")
				local near = false
				if localRoot and localRoot:IsA("BasePart") then
					local offset = localRoot.Position - floor
					near = Vector3.new(offset.X, 0, offset.Z).Magnitude <= NAME_SHOW_STUDS
				end
				if near ~= shown then
					shown = near
					for _, label in labels do
						local look = shownLook[label]
						TweenService:Create(label, fade, {
							TextTransparency = if near then look.text else 1,
							TextStrokeTransparency = if near then look.stroke else 1,
						}):Play()
					end
				end
				task.wait(NAME_CHECK_SECONDS)
			end
		end)
	end
end

-- A grave rising out of `floor`, named `markerName`, its name tag up
-- close; nil when there is no Grave model (the caller draws the wisp).
function TombstoneController._raiseGrave(
	self: typeof(TombstoneController),
	displayName: string,
	floor: Vector3,
	markerName: string
): Model?
	local grave, rest = buildGrave(displayName, floor)
	if not (grave and rest) then
		return nil
	end
	local marker = Instance.new("Model")
	marker.Name = markerName
	grave.Name = "Grave"
	grave.Parent = marker
	marker.Parent = getTombstoneContainer()
	-- It rises out of the floor: each part tweened itself, as the old
	-- gravestone was (2026-12-22: a CFrameValue moving the model's pivot
	-- stuttered).
	local rise = rest.Position - grave:GetPivot().Position
	-- A plain Quad, no overshoot (2026-12-24, the user's call; Back before,
	-- which carried the stone past its place and let it drop back).
	local riseInfo = TweenInfo.new(GRAVE_RISE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	for _, descendant in grave:GetDescendants() do
		if descendant:IsA("BasePart") then
			TweenService:Create(descendant, riseInfo, { CFrame = descendant.CFrame + rise }):Play()
		end
	end
	self:_showNameNear(marker, floor)
	return marker
end

-- STUDIO ONLY (2026-12-22, the user's call): "/grave" raises a grave
-- PREVIEW_AHEAD_STUDS in front of the local player, as if they had died
-- there. Only this client draws it, nothing happens to the character, and
-- it sinks away after PREVIEW_SECONDS.
local PREVIEW_AHEAD_STUDS = 8
local PREVIEW_SECONDS = 20

function TombstoneController._previewGrave(self: typeof(TombstoneController))
	local player = Players.LocalPlayer
	local character = player.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not (root and root:IsA("BasePart")) then
		return
	end
	local ahead = root.Position + root.CFrame.LookVector * PREVIEW_AHEAD_STUDS
	local hit = castGround(ahead + Vector3.new(0, 4, 0), 50, character)
	local floor = Vector3.new(ahead.X, if hit then hit.Position.Y else root.Position.Y - 3, ahead.Z)
	local displayName = player.DisplayName ~= "" and player.DisplayName or player.Name
	local marker = self:_raiseGrave(displayName, floor, "GravePreview")
	if marker then
		task.delay(PREVIEW_SECONDS, function()
			marker:Destroy()
		end)
	end
end

-- Decides whether to spawn now or schedule a delayed spawn for a
-- newly-observed DeathState entry. Token-stamps so subsequent changes
-- for the same userId cancel an in-flight delay. A DOWNED entry is left
-- alone (no token either), so the observation that flips it to "dead"
-- is the one that schedules.
function TombstoneController._scheduleSpawn(
	self: typeof(TombstoneController),
	userId: number,
	entry: {
		phase: string,
		diedAtServerTime: number,
		fullyDiedAtServerTime: number?,
		deathPosition: Vector3,
		player: Player,
	}
)
	if entry.phase ~= "dead" then
		return
	end
	local fullyDiedAt = entry.fullyDiedAtServerTime
	if not entry.deathPosition or not fullyDiedAt then
		return
	end

	-- New token for this scheduling pass. The delay callback checks it
	-- before spawning; any subsequent observation (including revive /
	-- die-again) replaces the token and the old delay no-ops.
	local token = {}
	self._pendingTokens[userId] = token

	local spawnAt = fullyDiedAt + SPAWN_DELAY_AFTER_FULL_DEATH
	local waitFor = spawnAt - workspace:GetServerTimeNow()

	if waitFor <= 0 then
		-- Late joiner: the death is already older than the spawn delay.
		-- Spawn immediately, skip the visual delay (we missed the
		-- "moment of silence" beat anyway).
		self._pendingTokens[userId] = nil
		self:_spawnTombstone(userId, entry.player, entry.deathPosition)
		return
	end

	task.delay(waitFor, function()
		if self._pendingTokens[userId] ~= token then
			-- Superseded by a newer observation (player revived, died
			-- again, left — anything that swapped the token).
			return
		end
		self._pendingTokens[userId] = nil
		self:_spawnTombstone(userId, entry.player, entry.deathPosition)
	end)
end

--[ Lifecycle ]--

function TombstoneController.Start(self: typeof(TombstoneController))
	if RunService:IsStudio() then
		local command = Instance.new("TextChatCommand")
		command.Name = "GravePreviewCommand"
		command.PrimaryAlias = "/grave"
		command.Triggered:Connect(function()
			self:_previewGrave()
		end)
		command.Parent = TextChatService
	end
	-- Single source of truth: observe DeathState changes and reconcile
	-- the local tombstone set against it on every update.
	--
	-- For each userId currently rendered locally:
	--   - if the server entry vanished → destroy
	-- For each userId in the server state without a local instance:
	--   - schedule a spawn once its phase is "dead" (delayed for fresh
	--     deaths, immediate for late-join); "downed" entries are skipped
	--     and picked up by the observation that flips them
	LifeController.DeathState:Observe(function(deathState: { [any]: any }?)
		local serverEntries: { [any]: any } = deathState or {}

		-- 1. Reap stale local tombstones.
		for userId, _ in self._tombstones do
			-- DeathState keys may have replicated as string or number;
			-- check both shapes.
			local serverEntry = serverEntries[userId] or serverEntries[tostring(userId)]
			if not serverEntry then
				self:_destroyTombstone(userId)
			end
		end

		-- 2. Spawn / reschedule for entries that appear or change.
		for rawKey, entry in serverEntries do
			local userId = tonumber(rawKey) or rawKey
			if typeof(userId) ~= "number" then
				continue
			end
			if self._tombstones[userId] then
				-- Already rendered. Could compare diedAtServerTime here
				-- to detect "die → revive → die" within the spawn-delay
				-- window, but that path is vanishingly rare given the
				-- revive cutscene takes ~3+ seconds itself. Skipping
				-- for simplicity — worst case the marker stays at the
				-- old spot for one cycle.
				continue
			end
			-- Only schedule if there's no pending spawn already
			-- (e.g. we observed the same entry twice in rapid succession).
			if self._pendingTokens[userId] then
				continue
			end
			self:_scheduleSpawn(userId, entry)
		end
	end)

	-- Defensive cleanup on player leave: the server's PlayerRemoved
	-- handler already clears DeathState for the leaver (which the
	-- observer above reacts to), but if for any reason that
	-- replication is delayed we'll still destroy local instances when
	-- the player itself goes away.
	Players.PlayerRemoving:Connect(function(player: Player)
		self:_destroyTombstone(player.UserId)
	end)
end

return TombstoneController
