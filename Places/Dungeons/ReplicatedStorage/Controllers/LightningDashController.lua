--!strict
--[[
	Module: LightningDashController
	Description:
	Sparkle Time Hoverboard's LIGHTNING DASH, as every client sees it. While
	a character carries the LightningDash attribute (DodgeService sets it
	for the dash's i-frames), its body is hidden on this client and an
	electric current is drawn along the path it travels: short jagged
	neon segments from where it was last frame to where it is now, each
	flashing out, with a light riding the head of the current and an
	electric crackle at the start.

	Purely visual and local; the dash itself (speed, i-frames, Shock) is
	the server's and DodgeController's.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local relicProcColors = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.relicProcColors)
local vfxBudget = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.vfxBudget)

local SEGMENT_FADE_SECONDS = 0.3
local SEGMENT_THICKNESS = 0.3
local JITTER = 1.1
-- Each stretch of path is drawn as this many jagged pieces (one on a
-- phone or low quality); a stretch is drawn once the root has moved
-- SEGMENT_STUDS (2026-11-05; every frame before, two parts a frame).
local PIECES_PER_FRAME = 2
local SEGMENT_STUDS = 1.5
-- (109264260607772 until 2026-11-28.)
local DASH_SOUND_ID = "rbxassetid://121164775085900"
local DASH_SOUND_VOLUME = 1.5
-- The current is the dasher's Shock colour pushed this far toward white
-- (2026-11-28: the plain status purple read dull as a bolt), with a
-- stronger light on the dasher (brightness 3 before).
local DASH_COLOR_WHITEN = 0.3
local DASH_LIGHT_BRIGHTNESS = 5

local LightningDashController = {
	Name = "LightningDashController",
}

-- `restore`: what hide() changed and its value before (a transparency, or
-- an effect's Enabled).
type Dash = { connection: RBXScriptConnection, light: PointLight, restore: { [Instance]: any } }
local active: { [Model]: Dash } = {}

local function effectsFolder(): Instance
	return workspace.IgnoreInstances:FindFirstChild("ArcaneSpells") or workspace.IgnoreInstances
end

local function drawPiece(a: Vector3, b: Vector3, color: Color3)
	local length = (b - a).Magnitude
	if length < 0.05 then
		return
	end
	local piece = Instance.new("Part")
	piece.Name = "LightningDashCurrent"
	piece.Anchored = true
	piece.CanCollide = false
	piece.CanQuery = false
	piece.CanTouch = false
	piece.CastShadow = false
	piece.Material = Enum.Material.Neon
	piece.Color = color
	piece.Size = Vector3.new(SEGMENT_THICKNESS, SEGMENT_THICKNESS, length)
	piece.CFrame = CFrame.lookAt(a:Lerp(b, 0.5), b)
	piece.Parent = effectsFolder()
	GameClock.Tween(piece, TweenInfo.new(SEGMENT_FADE_SECONDS), {
		Transparency = 1,
		Size = Vector3.new(0.05, 0.05, length),
	}):Play()
	GameClock.Debris(piece, SEGMENT_FADE_SECONDS + 0.05)
end

local function drawCurrent(from: Vector3, to: Vector3, color: Color3)
	local previous = from
	local pieces = vfxBudget.count(PIECES_PER_FRAME, 1)
	for index = 1, pieces do
		local point = from:Lerp(to, index / pieces)
		if index < pieces then
			point += Vector3.new(
				(math.random() * 2 - 1) * JITTER,
				(math.random() * 2 - 1) * JITTER,
				(math.random() * 2 - 1) * JITTER
			)
		end
		drawPiece(previous, point, color)
		previous = point
	end
end

-- Hides the whole character: its parts and decals, and (2026-11-28)
-- everything drawn ON it too -- particles, trails, beams, lights and
-- highlights (a weapon's trail, an aura, a status) -- so the dasher is
-- completely unseen. (The relic trigger glow sits outside the character:
-- RelicTriggerController hides it on the same attribute.)
local function hide(character: Model): { [Instance]: any }
	local restore: { [Instance]: any } = {}
	for _, descendant in character:GetDescendants() do
		if descendant:IsA("BasePart") then
			restore[descendant] = descendant.LocalTransparencyModifier
			descendant.LocalTransparencyModifier = 1
		elseif descendant:IsA("Decal") then
			restore[descendant] = descendant.Transparency
			descendant.Transparency = 1
		elseif
			descendant:IsA("ParticleEmitter")
			or descendant:IsA("Trail")
			or descendant:IsA("Beam")
			or descendant:IsA("Light")
			or descendant:IsA("Highlight")
		then
			local effect = descendant :: any
			if effect.Enabled then
				restore[descendant] = true
				effect.Enabled = false
				if descendant:IsA("ParticleEmitter") then
					descendant:Clear()
				end
			end
		end
	end
	return restore
end

local function stop(character: Model)
	local dash = active[character]
	if not dash then
		return
	end
	active[character] = nil
	dash.connection:Disconnect()
	dash.light:Destroy()
	for instance, value in dash.restore do
		if instance.Parent then
			if instance:IsA("BasePart") then
				instance.LocalTransparencyModifier = value
			elseif instance:IsA("Decal") then
				instance.Transparency = value
			else
				(instance :: any).Enabled = true
			end
		end
	end
end

local function start(character: Model)
	stop(character)
	local root = character:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then
		return
	end
	local sound = Instance.new("Sound")
	sound.SoundId = DASH_SOUND_ID
	sound.Volume = DASH_SOUND_VOLUME
	sound.Parent = root
	sound:Play()
	GameClock.Debris(sound, 5)

	-- The dasher's Shock colour (2026-11-28): purple, or Coil Shocked's
	-- yellow for a Deluxe Coil Gun owner. (A pale blue for everyone from
	-- 2026-11-05 until then.)
	local dasher = Players:GetPlayerFromCharacter(character)
	local relicController: any = Blitz.OptionalController("RelicController")
	local relics = dasher and relicController and relicController:GetRelicsFromUserId(dasher.UserId)
	local color = relicProcColors.shock(relics):Lerp(Color3.new(1, 1, 1), DASH_COLOR_WHITEN)
	-- Hidden BEFORE the dash's own light goes on the root, or hide() would
	-- switch that off with everything else.
	local restore = hide(character)
	local light = Instance.new("PointLight")
	light.Color = color
	light.Brightness = DASH_LIGHT_BRIGHTNESS
	light.Range = 12
	light.Parent = root
	local last = root.Position
	local connection = RunService.RenderStepped:Connect(function()
		local now = root.Position
		if (now - last).Magnitude >= SEGMENT_STUDS then
			drawCurrent(last, now, color)
			last = now
		end
	end)
	active[character] = { connection = connection, light = light, restore = restore }
end

local function watch(character: Model)
	character:GetAttributeChangedSignal(Attributes.LightningDash):Connect(function()
		if character:GetAttribute(Attributes.LightningDash) == true then
			start(character)
		else
			stop(character)
		end
	end)
	character.AncestryChanged:Connect(function(_, parent)
		if not parent then
			stop(character)
		end
	end)
end

local function watchPlayer(player: Player)
	if player.Character then
		watch(player.Character)
	end
	player.CharacterAdded:Connect(watch)
end

function LightningDashController.Start(_self: typeof(LightningDashController))
	for _, player in Players:GetPlayers() do
		watchPlayer(player)
	end
	Players.PlayerAdded:Connect(watchPlayer)
end

return LightningDashController
