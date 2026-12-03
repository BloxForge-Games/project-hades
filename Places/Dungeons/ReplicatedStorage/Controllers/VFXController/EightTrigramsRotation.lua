--!strict
-- Eight Trigrams Rotation, client side (2026-11-29; this module was Sand
-- Armor's until then). Stock art, all built here:
--   THE SPIN (`spinSeconds`): a chakra dome at the hit radius grows over
--   the caster, ribbons of chakra sweep round it, dust is dragged round
--   its foot and the caster turns on the spot. The caster's own client
--   roots them (a WalkSpeed 0 claim) and turns the body.
--   THE RELEASE: the dome swells out to `releaseRadius` and fades behind
--   one bright floor ring.
--   THE MARK (`zoneSeconds`): a trigram diagram left on the floor where
--   the caster spun, out to `zoneRadius`, turning slowly. Every living
--   player standing in it wears a chakra shell and a ring at their feet
--   (2026-11-30): the sign of the damage reduction, found by this client
--   the way the server finds who to protect.
-- The invulnerability, the hits, the push, the stun and the mark's damage
-- reduction are the server's (VFXService/ServerCasts/EightTrigramsRotation).
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local claimWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.claimWalkSpeed)
local restoreWalkSpeed = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Movement.restoreWalkSpeed)

local SPELL = ArcaneNames["Eight Trigrams Rotation"]
-- Chakra: the dome and the dust, and the brighter ribbons and ring.
local CHAKRA = Color3.fromRGB(140, 205, 255)
local CHAKRA_BRIGHT = Color3.fromRGB(230, 246, 255)
local DUST_TEXTURE = "rbxasset://textures/particles/smoke_main.dds"
-- The floor under the caster's root.
local FLOOR_DROP = 2.9
local DOME_GROW_SECONDS = 0.2
-- The dome fades away as the spin ends (it swelled out as the release
-- until 2026-11-30; that pulse comes half-way through now).
local DOME_FADE_SECONDS = 0.2
local DOME_TRANSPARENCY = 0.35
-- Turns per second: the ribbons round the dome, and the caster's body.
local RIBBON_TURNS = 2.2
local BODY_TURNS = 3
-- Ribbons round the dome, each between these two heights on it (degrees
-- up from the floor).
local RIBBONS = 4
local RIBBON_LOW = 12
local RIBBON_HIGH = 58
local RELEASE_SECONDS = 0.35
local ROOTED_WALK_SPEED = 0
-- The mark on the floor: how high it sits, its lines, and its slow turn
-- (radians a second).
local MARK_LIFT = 0.12
local MARK_THICKNESS = 0.08
local MARK_LINE_WIDTH = 0.28
local MARK_INNER_SHARE = 0.45
local MARK_DISC_TRANSPARENCY = 0.86
local MARK_LINE_TRANSPARENCY = 0.25
local MARK_FADE_SECONDS = 0.4
-- 0.25 at first, and all eight trigrams were the same, so the turn could
-- not be seen: they are the eight different ones now.
local MARK_TURN_RATE = 0.45
-- A broken trigram line: the share of the line its gap takes.
local MARK_BREAK_SHARE = 0.26
-- The yin-yang in the mark's middle (2026-11-30): its radius as a share of
-- the mark's, its dark half, how solid it is, how far apart its layers
-- sit, and how many strips draw the light half.
local SYMBOL_SHARE = 0.3
local SYMBOL_DARK = Color3.fromRGB(16, 34, 78)
local SYMBOL_TRANSPARENCY = 0.12
local SYMBOL_LAYER = 0.02
local SYMBOL_STRIPS = 16
-- The shell on a protected player.
local AURA_SIZE = 7
local AURA_TRANSPARENCY = 0.25
local AURA_FADE_SECONDS = 0.25

local function effectsFolder(): Instance
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	return (ignore and ignore:FindFirstChild("ArcaneSpells")) or ignore or workspace
end

local function bare(part: Part)
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
end

-- A point on the dome, `degrees` up from the floor at `angle` round it.
local function onDome(radius: number, angle: number, degrees: number): Vector3
	local up = math.rad(degrees)
	return Vector3.new(math.cos(up) * math.cos(angle), math.sin(up), math.cos(up) * math.sin(angle)) * radius
end

-- The release: the dome swells to `radius` and fades, behind one bright
-- floor ring and a ring of dust.
local function release(dome: Part, floor: Vector3, radius: number)
	local folder = effectsFolder()
	local out = TweenInfo.new(RELEASE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	TweenService:Create(dome, out, { Size = Vector3.one * radius * 2, Transparency = 1 }):Play()
	GameClock.Debris(dome, RELEASE_SECONDS + 0.1)

	local ring = Instance.new("Part")
	bare(ring)
	ring.Shape = Enum.PartType.Cylinder
	ring.Material = Enum.Material.Neon
	ring.Color = CHAKRA_BRIGHT
	ring.Transparency = 0.1
	ring.Size = Vector3.new(0.4, 2, 2)
	ring.CFrame = CFrame.new(floor + Vector3.new(0, 0.2, 0)) * CFrame.Angles(0, 0, math.rad(90))
	ring.Parent = folder
	TweenService:Create(ring, out, { Size = Vector3.new(0.4, radius * 2, radius * 2), Transparency = 1 }):Play()
	GameClock.Debris(ring, RELEASE_SECONDS + 0.1)

	local holder = Instance.new("Part")
	bare(holder)
	holder.Transparency = 1
	holder.Size = Vector3.one
	holder.CFrame = CFrame.new(floor + Vector3.new(0, 0.5, 0))
	local dust = Instance.new("ParticleEmitter")
	dust.Texture = DUST_TEXTURE
	dust.Color = ColorSequence.new(CHAKRA_BRIGHT, CHAKRA)
	dust.Size = NumberSequence.new(2.2, 4.5)
	dust.Transparency = NumberSequence.new(0.45, 1)
	dust.Lifetime = NumberRange.new(0.4, 0.7)
	dust.Speed = NumberRange.new(radius * 1.2, radius * 2)
	dust.SpreadAngle = Vector2.new(180, 6)
	dust.Drag = 3
	dust.Rate = 0
	dust.Parent = holder
	holder.Parent = folder
	dust:Emit(36)
	GameClock.Debris(holder, 1.2)
end

-- A flat neon bar of the mark, `length` long, centred `offset` from the
-- mark's middle and turned `angle` about the vertical.
local function markBar(parent: Instance, length: number, width: number, offset: Vector3, angle: number): Part
	local bar = Instance.new("Part")
	bare(bar)
	bar.Material = Enum.Material.Neon
	bar.Color = CHAKRA_BRIGHT
	bar.Transparency = 1
	bar.Size = Vector3.new(length, MARK_THICKNESS, width)
	bar:SetAttribute("Offset", CFrame.new(offset) * CFrame.Angles(0, angle, 0))
	bar.Parent = parent
	return bar
end

-- The trigram mark left on the floor for `seconds`: a faint disc out to
-- `radius` (the edge of the protection), an outer and an inner octagon and
-- the eight trigrams between them, three bars each, round a yin-yang in
-- the middle. It turns slowly, and fades in and out. Everything inside takes less damage (the server's).
local function groundMark(floor: Vector3, radius: number, seconds: number)
	local model = Instance.new("Model")
	model.Name = "RotationMark"
	local centre = CFrame.new(floor + Vector3.new(0, MARK_LIFT, 0))

	local disc = Instance.new("Part")
	bare(disc)
	disc.Shape = Enum.PartType.Cylinder
	disc.Material = Enum.Material.Neon
	disc.Color = CHAKRA
	disc.Transparency = 1
	disc.Size = Vector3.new(MARK_THICKNESS, radius * 2, radius * 2)
	disc.CFrame = centre * CFrame.Angles(0, 0, math.rad(90))
	disc.Parent = model

	local bars: { Part } = {}
	local half = math.pi / 8
	for side = 0, 7 do
		local angle = side * math.pi / 4
		local out = Vector3.new(math.cos(angle), 0, math.sin(angle))
		local turn = -angle + math.pi / 2
		-- The octagons' edges (their corners sit between the trigrams).
		for _, share in { 1, MARK_INNER_SHARE } do
			local reach = radius * share
			table.insert(
				bars,
				markBar(model, 2 * reach * math.sin(half), MARK_LINE_WIDTH, out * reach * math.cos(half), turn)
			)
		end
		-- The trigram: three lines across the spoke, each whole or broken.
		-- The eight differ (side 0-7 read as three bits), so the turn shows.
		local along = Vector3.new(-out.Z, 0, out.X)
		local length = radius * 0.24
		for row = 1, 3 do
			local reach = radius * (MARK_INNER_SHARE + (0.92 - MARK_INNER_SHARE) * row / 4)
			if bit32.band(side, bit32.lshift(1, row - 1)) ~= 0 then
				local piece = length * (1 - MARK_BREAK_SHARE) / 2
				local shift = (length - piece) / 2
				for _, sign in { -1, 1 } do
					table.insert(
						bars,
						markBar(model, piece, MARK_LINE_WIDTH * 1.4, out * reach + along * shift * sign, turn)
					)
				end
			else
				table.insert(bars, markBar(model, length, MARK_LINE_WIDTH * 1.4, out * reach, turn))
			end
		end
	end

	-- The yin-yang, in layers from the floor up: a dark disc, the light
	-- half over it (strips, since a part cannot be half a disc), the two
	-- half-size discs that make the S, and the two dots.
	local reach = radius * SYMBOL_SHARE
	local flat = CFrame.Angles(0, 0, math.rad(90))
	local function symbolDisc(size: number, at: Vector3, layer: number, light: boolean)
		local piece = Instance.new("Part")
		bare(piece)
		piece.Shape = Enum.PartType.Cylinder
		piece.Material = if light then Enum.Material.Neon else Enum.Material.SmoothPlastic
		piece.Color = if light then CHAKRA_BRIGHT else SYMBOL_DARK
		piece.Transparency = 1
		piece.Size = Vector3.new(MARK_THICKNESS, size * 2, size * 2)
		piece:SetAttribute("Offset", CFrame.new(at + Vector3.new(0, layer * SYMBOL_LAYER, 0)) * flat)
		piece:SetAttribute("Shown", SYMBOL_TRANSPARENCY)
		piece.Parent = model
		table.insert(bars, piece)
	end
	symbolDisc(reach, Vector3.zero, 1, false)
	for index = 1, SYMBOL_STRIPS do
		local across = (index - 0.5) / SYMBOL_STRIPS * reach
		local chord = 2 * math.sqrt(reach * reach - across * across)
		local strip = markBar(model, reach / SYMBOL_STRIPS, chord, Vector3.new(across, SYMBOL_LAYER * 2, 0), 0)
		strip:SetAttribute("Shown", SYMBOL_TRANSPARENCY)
		table.insert(bars, strip)
	end
	symbolDisc(reach / 2, Vector3.new(0, 0, reach / 2), 3, true)
	symbolDisc(reach / 2, Vector3.new(0, 0, -reach / 2), 3, false)
	symbolDisc(reach / 7, Vector3.new(0, 0, reach / 2), 4, false)
	symbolDisc(reach / 7, Vector3.new(0, 0, -reach / 2), 4, true)
	for _, bar in bars do
		local offset = bar:GetAttribute("Offset")
		if typeof(offset) == "CFrame" then
			bar.CFrame = centre * offset
		end
	end
	model.Parent = effectsFolder()

	local fade = TweenInfo.new(MARK_FADE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	TweenService:Create(disc, fade, { Transparency = MARK_DISC_TRANSPARENCY }):Play()
	for _, bar in bars do
		local shown = bar:GetAttribute("Shown")
		TweenService:Create(bar, fade, {
			Transparency = if type(shown) == "number" then shown else MARK_LINE_TRANSPARENCY,
		}):Play()
	end

	-- The shells on the players standing in the mark.
	type Aura = { shell: Part, ring: Part }
	local auras: { [Player]: Aura } = {}
	local auraFade = TweenInfo.new(AURA_FADE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	local closing = false
	local function dropAura(other: Player)
		local aura = auras[other]
		if not aura then
			return
		end
		auras[other] = nil
		TweenService:Create(aura.shell, auraFade, { Transparency = 1 }):Play()
		TweenService:Create(aura.ring, auraFade, { Transparency = 1 }):Play()
		GameClock.Debris(aura.shell, AURA_FADE_SECONDS + 0.05)
		GameClock.Debris(aura.ring, AURA_FADE_SECONDS + 0.05)
	end
	local function updateAuras()
		for _, other in Players:GetPlayers() do
			local otherCharacter = other.Character
			local humanoid = otherCharacter and otherCharacter:FindFirstChildOfClass("Humanoid")
			local otherRoot = otherCharacter and otherCharacter:FindFirstChild("HumanoidRootPart")
			local inside = false
			if not closing and humanoid and humanoid.Health > 0 and otherRoot and otherRoot:IsA("BasePart") then
				local offset = otherRoot.Position - floor
				inside = Vector3.new(offset.X, 0, offset.Z).Magnitude <= radius
			end
			if not inside or not otherRoot or not otherRoot:IsA("BasePart") then
				dropAura(other)
				continue
			end
			local aura = auras[other]
			if not aura then
				local shell = Instance.new("Part")
				bare(shell)
				shell.Name = "RotationGuard"
				shell.Shape = Enum.PartType.Ball
				shell.Material = Enum.Material.ForceField
				shell.Color = CHAKRA
				shell.Transparency = 1
				shell.Size = Vector3.one * AURA_SIZE
				shell.Parent = model
				local ring = Instance.new("Part")
				bare(ring)
				ring.Name = "RotationGuardRing"
				ring.Shape = Enum.PartType.Cylinder
				ring.Material = Enum.Material.Neon
				ring.Color = CHAKRA_BRIGHT
				ring.Transparency = 1
				ring.Size = Vector3.new(MARK_THICKNESS, 4.2, 4.2)
				ring.Parent = model
				TweenService:Create(shell, auraFade, { Transparency = AURA_TRANSPARENCY }):Play()
				TweenService:Create(ring, auraFade, { Transparency = 0.6 }):Play()
				aura = { shell = shell, ring = ring }
				auras[other] = aura
			end
			aura.shell.CFrame = CFrame.new(otherRoot.Position)
			aura.ring.CFrame = CFrame.new(otherRoot.Position - Vector3.new(0, FLOOR_DROP - MARK_LIFT - 0.1, 0))
				* CFrame.Angles(0, 0, math.rad(90))
		end
		-- Someone who left the game.
		for other in auras do
			if not other.Parent then
				dropAura(other)
			end
		end
	end

	local started = GameClock.Now()
	local turning: RBXScriptConnection
	turning = RunService.Heartbeat:Connect(function()
		if not model.Parent then
			turning:Disconnect()
			return
		end
		local spun = centre * CFrame.Angles(0, (GameClock.Now() - started) * MARK_TURN_RATE, 0)
		for _, bar in bars do
			local offset = bar:GetAttribute("Offset")
			if typeof(offset) == "CFrame" then
				bar.CFrame = spun * offset
			end
		end
		updateAuras()
	end)
	GameClock.Delay(math.max(seconds - MARK_FADE_SECONDS, 0), function()
		if not model.Parent then
			return
		end
		closing = true
		TweenService:Create(disc, fade, { Transparency = 1 }):Play()
		for _, bar in bars do
			TweenService:Create(bar, fade, { Transparency = 1 }):Play()
		end
	end)
	GameClock.Debris(model, seconds + 0.1)
end

return function(player: Player, preload: boolean?)
	local character = player.Character
	if preload or not character then
		return
	end
	local data = ArcaneData[SPELL]
	local spinSeconds = data.spinSeconds or 1.5
	local radius = data.hitboxSize and data.hitboxSize.X or 8
	local root = character:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then
		return
	end
	local sound = ReplicatedStorage.GameAssets.Sounds:FindFirstChild(data.castSound)
	if sound and sound:IsA("Sound") then
		local copy = sound:Clone()
		copy.Parent = root
		copy:Play()
		GameClock.Debris(copy, 4)
	end

	local folder = effectsFolder()
	local function floorUnder(): Vector3
		return root.Position - Vector3.new(0, FLOOR_DROP, 0)
	end

	-- The dome: a ball centred on the floor, so half of it shows.
	local dome = Instance.new("Part")
	bare(dome)
	dome.Name = "RotationDome"
	dome.Shape = Enum.PartType.Ball
	dome.Material = Enum.Material.ForceField
	dome.Color = CHAKRA
	dome.Transparency = 1
	dome.Size = Vector3.one * 2
	dome.CFrame = CFrame.new(floorUnder())
	dome.Parent = folder
	TweenService:Create(
		dome,
		TweenInfo.new(DOME_GROW_SECONDS, Enum.EasingStyle.Back, Enum.EasingDirection.Out),
		{ Size = Vector3.one * radius * 2, Transparency = DOME_TRANSPARENCY }
	):Play()

	-- The spinner: an unseen part turned every frame, carrying the ribbons
	-- and the dust dragged round the dome's foot.
	local spinner = Instance.new("Part")
	bare(spinner)
	spinner.Name = "RotationSpinner"
	spinner.Transparency = 1
	spinner.Size = Vector3.one
	spinner.CFrame = CFrame.new(floorUnder())
	for index = 1, RIBBONS do
		local angle = (index - 1) / RIBBONS * math.pi * 2
		local low = Instance.new("Attachment")
		low.Position = onDome(radius, angle, RIBBON_LOW)
		low.Parent = spinner
		local high = Instance.new("Attachment")
		high.Position = onDome(radius, angle, RIBBON_HIGH)
		high.Parent = spinner
		local ribbon = Instance.new("Trail")
		ribbon.Attachment0 = low
		ribbon.Attachment1 = high
		ribbon.Color = ColorSequence.new(CHAKRA_BRIGHT, CHAKRA)
		ribbon.Transparency = NumberSequence.new(0.15, 1)
		ribbon.Lifetime = 0.22
		ribbon.LightEmission = 1
		ribbon.FaceCamera = false
		ribbon.Parent = spinner

		local foot = Instance.new("Attachment")
		foot.Position = onDome(radius * 0.92, angle, 0) + Vector3.new(0, 0.6, 0)
		foot.Parent = spinner
		local dust = Instance.new("ParticleEmitter")
		dust.Texture = DUST_TEXTURE
		dust.Color = ColorSequence.new(CHAKRA_BRIGHT, CHAKRA)
		dust.Size = NumberSequence.new(1.8, 0.4)
		dust.Transparency = NumberSequence.new(0.5, 1)
		dust.Lifetime = NumberRange.new(0.35, 0.6)
		dust.Speed = NumberRange.new(1, 3)
		dust.SpreadAngle = Vector2.new(40, 40)
		dust.Rate = 30
		dust.Parent = foot
	end
	spinner.Parent = folder

	local glow = Instance.new("PointLight")
	glow.Color = CHAKRA
	glow.Brightness = 2
	glow.Range = radius * 1.5
	glow.Parent = root
	GameClock.Debris(glow, spinSeconds)

	-- Only the caster's own client roots and turns their body.
	local own = player == Players.LocalPlayer
	local walkSpeedClaim = if own then claimWalkSpeed(character, ROOTED_WALK_SPEED) else nil

	local started = GameClock.Now()
	local turned = 0
	-- The pulse goes out as the spin ends (the server's one hit), from a
	-- copy of the dome, as the dome itself fades.
	local pulsed = false
	local spinning: RBXScriptConnection? = nil
	local function stop()
		if spinning then
			spinning:Disconnect()
			spinning = nil
		end
		if own then
			restoreWalkSpeed(character, ROOTED_WALK_SPEED, walkSpeedClaim)
		end
		spinner:Destroy()
	end
	spinning = RunService.Heartbeat:Connect(function(dt: number)
		if not root.Parent or not dome.Parent then
			stop()
			if dome.Parent then
				dome:Destroy()
			end
			return
		end
		local step = GameClock.Dt(dt)
		turned += step * RIBBON_TURNS * math.pi * 2
		local floor = floorUnder()
		spinner.CFrame = CFrame.new(floor) * CFrame.Angles(0, turned, 0)
		dome.CFrame = CFrame.new(floor)
		if own then
			root.CFrame = root.CFrame * CFrame.Angles(0, -step * BODY_TURNS * math.pi * 2, 0)
		end
		local elapsed = GameClock.Now() - started
		if not pulsed and elapsed >= spinSeconds then
			pulsed = true
			local wave = dome:Clone()
			wave.Parent = dome.Parent
			release(wave, floor, data.releaseRadius or radius)
		end
		if elapsed >= spinSeconds then
			stop()
			TweenService:Create(dome, TweenInfo.new(DOME_FADE_SECONDS), { Transparency = 1 }):Play()
			GameClock.Debris(dome, DOME_FADE_SECONDS + 0.05)
			groundMark(floor, data.zoneRadius or radius, data.zoneSeconds or 5)
		end
	end)
end
