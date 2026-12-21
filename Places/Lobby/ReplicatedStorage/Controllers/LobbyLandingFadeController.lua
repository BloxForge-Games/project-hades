--!strict
--[[
	Module: LobbyLandingFadeController.lua
	Description:
	Fades a character into the hub as it falls in (2026-12-19), on every
	client, for every character -- your own and everyone else's.

	LobbyLandingService stamps Attributes.Landing when a join landing
	starts (the character is still posed off-map) and
	Attributes.LandingFadeStart, a server time, the moment the fall begins.
	Both replicate, so each client draws the same thing:

	  HIDDEN   Landing set, no LandingFadeStart: the character is fully
	           invisible -- it is being posed and teleported, and used to
	           be seen hanging frozen in the air before it dropped.
	  FADING   From LandingFadeStart, over FADE_SECONDS (eased): the body
	           and everything on it comes in together while the fall
	           animation plays, finishing before it touches down.
	  DONE     Faded in, or Landing cleared: every value goes back to what
	           it was and the character is let go.

	EVERYTHING fades, as one: every BasePart, Decal and Texture (body,
	armour, weapons, accessories), every ParticleEmitter, Beam and Trail
	(armour, weapon and aura effects), Highlights and lights, plus the
	player's Spirit Companion (its own model outside the character,
	matched by OwnerId). Billboards are not touched here:
	CharacterRevealController switches them back on at LandingFadeStart and
	fades them in itself.

	Parts go through LocalTransparencyModifier, this client's own layer over
	Transparency, so the game's Transparency writes (sheathing, drawing a
	weapon) are never fought. Effects go through their Transparency
	sequence. A value is only restored while it still holds what this
	controller last wrote: if anything else changed it meanwhile, that
	write stands. Anything that welds on mid-fall is picked up at the
	current fade.
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Imports ]--

local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)

--[ Constants ]--

-- How long the fade-in takes from the start of the fall. The drop reaches
-- the ground ~1.6 s in (LobbyLandingService's LANDING_IMPACT_DELAY), so
-- the character is solid just before it lands.
local FADE_SECONDS = 1.2

--[ Types ]--

type Entry = {
	instance: Instance,
	kind: "surface" | "effect" | "highlight" | "light",
	-- The authored values, restored at the end.
	modifier: number?,
	sequence: NumberSequence?,
	fill: number?,
	outline: number?,
	brightness: number?,
	-- What this controller last wrote, to leave others' writes alone.
	written: any,
	writtenOutline: number?,
}

type Fade = {
	character: Model,
	player: Player,
	entries: { [Instance]: Entry },
	alpha: number,
	connections: { RBXScriptConnection },
}

--[ Controller ]--

local LobbyLandingFadeController = {
	Name = "LobbyLandingFadeController",
}

LobbyLandingFadeController._fades = {} :: { [Model]: Fade }
LobbyLandingFadeController._renderConnection = nil :: RBXScriptConnection?

--[ Helpers ]--

-- `value` pushed `alpha` of the way to fully transparent.
local function toward(value: number, alpha: number): number
	return value + (1 - value) * alpha
end

local function fadedSequence(sequence: NumberSequence, alpha: number): NumberSequence
	local keypoints = {}
	for _, keypoint in sequence.Keypoints do
		table.insert(
			keypoints,
			NumberSequenceKeypoint.new(keypoint.Time, toward(keypoint.Value, alpha), keypoint.Envelope)
		)
	end
	return NumberSequence.new(keypoints)
end

local function newEntry(instance: Instance): Entry?
	-- The entry keeps the plain Instance type (the checks below narrow it).
	local subject: Instance = instance
	if instance:IsA("BasePart") or instance:IsA("Decal") or instance:IsA("Texture") then
		local surface = instance :: any
		return { instance = subject, kind = "surface", modifier = surface.LocalTransparencyModifier, written = nil }
	elseif instance:IsA("ParticleEmitter") or instance:IsA("Beam") or instance:IsA("Trail") then
		local effect = instance :: any
		return { instance = subject, kind = "effect", sequence = effect.Transparency, written = nil }
	elseif instance:IsA("Highlight") then
		return {
			instance = subject,
			kind = "highlight",
			fill = instance.FillTransparency,
			outline = instance.OutlineTransparency,
			written = nil,
		}
	elseif instance:IsA("Light") then
		return { instance = subject, kind = "light", brightness = instance.Brightness, written = nil }
	end
	return nil
end

-- Writes `alpha` (1 hidden, 0 as authored) onto one entry.
local function applyEntry(entry: Entry, alpha: number)
	local instance = entry.instance :: any
	if entry.kind == "surface" then
		local value = toward(entry.modifier :: number, alpha)
		instance.LocalTransparencyModifier = value
		-- Read back: the engine stores it at its own precision.
		entry.written = instance.LocalTransparencyModifier
	elseif entry.kind == "effect" then
		local sequence = fadedSequence(entry.sequence :: NumberSequence, alpha)
		instance.Transparency = sequence
		entry.written = instance.Transparency
	elseif entry.kind == "highlight" then
		instance.FillTransparency = toward(entry.fill :: number, alpha)
		instance.OutlineTransparency = toward(entry.outline :: number, alpha)
		entry.written = instance.FillTransparency
		entry.writtenOutline = instance.OutlineTransparency
	elseif entry.kind == "light" then
		instance.Brightness = (entry.brightness :: number) * (1 - alpha)
		entry.written = instance.Brightness
	end
end

-- Puts the authored values back, unless something else wrote over ours.
local function restoreEntry(entry: Entry)
	local instance = entry.instance :: any
	if not instance.Parent then
		return
	end
	if entry.kind == "surface" then
		if instance.LocalTransparencyModifier == entry.written then
			instance.LocalTransparencyModifier = entry.modifier
		end
	elseif entry.kind == "effect" then
		if instance.Transparency == entry.written then
			instance.Transparency = entry.sequence
		end
	elseif entry.kind == "highlight" then
		if instance.FillTransparency == entry.written then
			instance.FillTransparency = entry.fill
		end
		if instance.OutlineTransparency == entry.writtenOutline then
			instance.OutlineTransparency = entry.outline
		end
	elseif entry.kind == "light" then
		if instance.Brightness == entry.written then
			instance.Brightness = entry.brightness
		end
	end
end

-- This player's Spirit Companion, if one is out (it lives outside the
-- character, matched by the OwnerId attribute SpiritCompanionService sets).
local function companionOf(player: Player): Model?
	for _, companion in CollectionService:GetTagged(TagList.SpiritCompanion) do
		if companion:GetAttribute(Attributes.OwnerId) == player.UserId and companion:IsA("Model") then
			return companion
		end
	end
	return nil
end

-- 1 while hidden, easing to 0 over FADE_SECONDS from the fade start.
local function alphaFor(character: Model): number
	local fadeStart = character:GetAttribute(Attributes.LandingFadeStart)
	if type(fadeStart) ~= "number" then
		return 1
	end
	local progress = math.clamp((workspace:GetServerTimeNow() - fadeStart) / FADE_SECONDS, 0, 1)
	-- Ease out: quick to become visible, gentle into fully solid.
	return (1 - progress) ^ 2
end

--[ Private ]--

function LobbyLandingFadeController._track(_self: typeof(LobbyLandingFadeController), fade: Fade, instance: Instance)
	if fade.entries[instance] then
		return
	end
	local entry = newEntry(instance)
	if not entry then
		return
	end
	fade.entries[instance] = entry
	applyEntry(entry, fade.alpha)
end

function LobbyLandingFadeController._trackTree(self: typeof(LobbyLandingFadeController), fade: Fade, root: Instance)
	self:_track(fade, root)
	for _, descendant in root:GetDescendants() do
		self:_track(fade, descendant)
	end
end

function LobbyLandingFadeController._finish(self: typeof(LobbyLandingFadeController), character: Model)
	local fade = self._fades[character]
	if not fade then
		return
	end
	self._fades[character] = nil
	for _, connection in fade.connections do
		connection:Disconnect()
	end
	for _, entry in fade.entries do
		restoreEntry(entry)
	end
	if next(self._fades) == nil and self._renderConnection then
		self._renderConnection:Disconnect()
		self._renderConnection = nil
	end
end

function LobbyLandingFadeController._step(self: typeof(LobbyLandingFadeController))
	for character, fade in self._fades do
		if not character.Parent or character:GetAttribute(Attributes.Landing) ~= true then
			self:_finish(character)
			continue
		end
		local alpha = alphaFor(character)
		if alpha <= 0 then
			self:_finish(character)
			continue
		end
		if alpha ~= fade.alpha then
			fade.alpha = alpha
			for instance, entry in fade.entries do
				if instance.Parent then
					applyEntry(entry, alpha)
				else
					fade.entries[instance] = nil
				end
			end
		end
	end
end

-- Starts hiding `character` (its Landing attribute just turned on).
function LobbyLandingFadeController._begin(self: typeof(LobbyLandingFadeController), player: Player, character: Model)
	if self._fades[character] then
		return
	end
	local fade: Fade = {
		character = character,
		player = player,
		entries = {},
		alpha = alphaFor(character),
		connections = {},
	}
	self._fades[character] = fade
	self:_trackTree(fade, character)
	local companion = companionOf(player)
	if companion then
		self:_trackTree(fade, companion)
	end
	-- Armour, weapons and their effects weld on throughout the fall.
	table.insert(
		fade.connections,
		character.DescendantAdded:Connect(function(descendant: Instance)
			self:_track(fade, descendant)
		end)
	)
	-- A companion can spawn mid-fall.
	table.insert(
		fade.connections,
		CollectionService:GetInstanceAddedSignal(TagList.SpiritCompanion):Connect(function(model: Instance)
			if model:GetAttribute(Attributes.OwnerId) == player.UserId then
				self:_trackTree(fade, model)
			end
		end)
	)
	if not self._renderConnection then
		self._renderConnection = RunService.RenderStepped:Connect(function()
			self:_step()
		end)
	end
end

function LobbyLandingFadeController._bind(self: typeof(LobbyLandingFadeController), player: Player, character: Model)
	local function check()
		if character:GetAttribute(Attributes.Landing) == true then
			self:_begin(player, character)
		else
			self:_finish(character)
		end
	end
	check()
	character:GetAttributeChangedSignal(Attributes.Landing):Connect(check)
end

--[ Lifecycle ]--

function LobbyLandingFadeController.Start(self: typeof(LobbyLandingFadeController))
	local function bindPlayer(player: Player)
		if player.Character then
			self:_bind(player, player.Character)
		end
		player.CharacterAdded:Connect(function(character: Model)
			self:_bind(player, character)
		end)
	end
	for _, player in Players:GetPlayers() do
		bindPlayer(player)
	end
	Players.PlayerAdded:Connect(bindPlayer)
end

return LobbyLandingFadeController
