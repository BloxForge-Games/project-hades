--!strict
local Debris = game:GetService("Debris")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")

local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local DropData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DropData)
local DropTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DropTypes)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)

-- local INDICATOR_LIFETIME = 5
-- local TRANSPARENCY_TWEEN_INFO_PROPS = TweenInfo.new(3, Enum.EasingStyle.Quad, Enum.EasingDirection.InOut, 0, false, 0)
-- local DEFAULT_TWEEN_INFO_PROPS = TweenInfo.new(0.5, Enum.EasingStyle.Quad, Enum.EasingDirection.InOut, 0, false, 0)
-- local MOVEMENT_TWEEN_INFO_PROPS = TweenInfo.new(0.75, Enum.EasingStyle.Quad, Enum.EasingDirection.InOut, 0, false, 0)
-- local RANDOM_OFFSET_THRESHOLD = 125
-- local RANDOM_ROTATION_THRESHOLD = 25
-- local SHOW_DELAY = 0.5
-- local INDICATOR_ENABLED = true

-- THE CURRENCY TICKS. Coins, Gems and Arcane Crystals arrive in streams,
-- so each pickup plays its own CLONE of the sound and the ticks overlap
-- (the shared sound cut itself short). Always at the sound's own pitch:
-- the pitch ladder (2026-11-19, each pickup in a stream a step higher, up
-- to an octave) was lowered three times and then removed on 2026-11-28.
-- Orbs keep their one flat cue.
local OVERLAPPING_TYPES: { [string]: boolean } = {
	[DropTypes.Coins] = true,
	[DropTypes.Gems] = true,
	[DropTypes.ArcaneCrystals] = true,
}
-- The body's pickup flash by what was gained (2026-11-28,
-- CharacterHighlightController.RequestPickupFlash): gold for Coins, green
-- for a heal, blue for Mana. Other pickups do not flash.
local PICKUP_FLASH_COLORS: { [string]: Color3 } = {
	-- A brighter, purer gold since 2026-11-29 (255, 205, 80 before).
	[DropTypes.Coins] = Color3.fromRGB(255, 226, 40),
	[DropTypes.Health] = Color3.fromRGB(85, 255, 127),
	[DropTypes.Mana] = Color3.fromRGB(108, 196, 255),
	[DropTypes.SuperMana] = Color3.fromRGB(108, 196, 255),
	-- The crystals, in their own drop colours (DropData).
	[DropTypes.Gems] = Color3.fromRGB(115, 255, 102),
	[DropTypes.ArcaneCrystals] = Color3.fromRGB(133, 229, 255),
}
-- Slack on a cloned sound's cleanup, and its lifetime while the asset has
-- not loaded yet (TimeLength reads 0 until it has).
local SOUND_CLEANUP_MARGIN = 0.5
local SOUND_UNKNOWN_LENGTH = 3

local DropIndicatorController = {
	Name = "DropIndicatorController",
}

-- The pickup sound as a CLONE, so a stream of pickups overlaps: the shared
-- GameAssets sound cannot overlap itself.
function DropIndicatorController._playOverlapping(_self: typeof(DropIndicatorController), template: Sound)
	local sound = template:Clone()
	sound.Parent = SoundService
	sound:Play()
	local length = if sound.TimeLength > 0 then sound.TimeLength else SOUND_UNKNOWN_LENGTH
	Debris:AddItem(sound, length + SOUND_CLEANUP_MARGIN)
end

DropIndicatorController.OnDropIndicatorRequested = Signal.new()

function DropIndicatorController.Start(self: typeof(DropIndicatorController))
	self.OnDropIndicatorRequested:Connect(function(_: Model, dropType: string, _: number)
		if OVERLAPPING_TYPES[dropType] then
			self:_playOverlapping(DropData[dropType].sound)
		else
			DropData[dropType].sound:Play()
		end

		local flashColor = PICKUP_FLASH_COLORS[dropType]
		local highlights: any = if flashColor then Blitz.OptionalController("CharacterHighlightController") else nil
		if highlights then
			highlights:RequestPickupFlash(flashColor)
		end

		-- The cue can arrive after the character is gone (a coin still in
		-- flight when the player died): the sound plays, the burst does not.
		local character = Players.LocalPlayer.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if not root then
			return
		end
		local attachment = root:FindFirstChild("DropParticlesAttachment")
		if not attachment then
			attachment = ReplicatedStorage.GameAssets.Particles.DropParticlesAttachment.DropParticlesAttachment:Clone()
			attachment.Parent = root
		end
		attachment.Particles.Color = ColorSequence.new(DropData[dropType].color)
		attachment.Particles:Emit(10)

		if dropType == DropTypes.Mana then
			return
		end

		if dropType ~= DropTypes.Coins then
			return
		end

		-- local dropIndicator = game.ReplicatedStorage.GameAssets.Particles.DropIndicator:Clone()
		-- -- Removed visibility, since feel like it collides with the damage numbers on screen, too many numbers!
		-- dropIndicator.Indicator.Enabled = INDICATOR_ENABLED

		-- local indicator = dropIndicator.Indicator
		-- local textLabel = dropIndicator.Indicator.TextLabel

		-- -- Indicator Billboard GUI prop changes
		-- indicator.ExtentsOffsetWorldSpace = Vector3.new(0, 0, 0)
		-- -- TextLabel prop changes
		-- textLabel.Text = value .. "     "
		-- textLabel.TextTransparency = 0
		-- textLabel.UIStroke.Transparency = 0.25
		-- textLabel.UIStroke.Color = Color3.fromRGB(0, 0, 0)
		-- textLabel.TextColor3 = DropData[dropType].color
		-- textLabel.Image.Image = DropData[dropType].image

		-- -- Part prop changes
		-- dropIndicator.Position = character.HumanoidRootPart.Position
		-- dropIndicator.Parent = workspace.IgnoreInstances.ArcaneSpells

		-- TweenService:Create(indicator, DEFAULT_TWEEN_INFO_PROPS, {
		-- 	Size = UDim2.fromScale(5, 1.25),
		-- }):Play()

		-- TweenService:Create(indicator, MOVEMENT_TWEEN_INFO_PROPS, {
		-- 	ExtentsOffsetWorldSpace = Vector3.new(
		-- 		math.random(0, RANDOM_OFFSET_THRESHOLD),
		-- 		math.random(RANDOM_OFFSET_THRESHOLD / 2, RANDOM_OFFSET_THRESHOLD),
		-- 		math.random(0, RANDOM_OFFSET_THRESHOLD)
		-- 	),
		-- }):Play()

		-- TweenService:Create(
		-- 	indicator.TextLabel,
		-- 	MOVEMENT_TWEEN_INFO_PROPS,
		-- 	{ Rotation = math.random(-RANDOM_ROTATION_THRESHOLD, RANDOM_ROTATION_THRESHOLD) }
		-- ):Play()

		-- task.wait(SHOW_DELAY)

		-- TweenService:Create(indicator.TextLabel, TRANSPARENCY_TWEEN_INFO_PROPS, { TextTransparency = 1 }):Play()
		-- TweenService:Create(indicator.TextLabel.UIStroke, TRANSPARENCY_TWEEN_INFO_PROPS, { Transparency = 1 }):Play()
		-- TweenService:Create(indicator.TextLabel.Image, TRANSPARENCY_TWEEN_INFO_PROPS, { ImageTransparency = 1 }):Play()

		-- Debris:AddItem(indicator.Parent, INDICATOR_LIFETIME)
	end)
end

return DropIndicatorController
