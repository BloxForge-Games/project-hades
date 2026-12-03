--!strict
--[[
     Module: RelicController.lua
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local QuadraticBezierController = require(ReplicatedStorage.Controllers.QuadraticBezierController)
local RelicNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Relic)
local emitVFXPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.emitVFXPart)
local vanishCharacter = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.vanishCharacter)
local DodgeConfig = require(ReplicatedStorage.Submodules.Core.Shared.Data.DodgeConfig)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local RarityColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.RarityColors)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local SignalTypes = require(ReplicatedStorage.Submodules.Core.Shared.Types.Signal)

-- Relic effects
local Volleyball = require(script.Volleyball)
local ThrownRelic = require(script.ThrownRelic)
local Shatter = require(script.Shatter)
local LightningStrike = require(script.LightningStrike)
local Jail = require(script.Jail)
local Fireworks = require(script.Fireworks)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)

local RelicController = {
	Name = "RelicController",
	Dependencies = { QuadraticBezierController } :: { any },

	-- Every player's relics as the server last told us, keyed by NUMERIC
	-- UserId (RelicRenderController keys its copy the same way): seeded by
	-- RelicsSnapshot on join, kept current by RelicsReplicated deltas, one
	-- player per packet.
	_relicRegistry = {} :: { [number]: { [string]: number } },
	_relicsList = {} :: { [number]: { string } },
}

RelicController.Signals = {
	OnRelicCollected = Signal.new() :: SignalTypes.Signal<RelicNames.RelicNames>,
	-- (userId: number, registry: { [relicName]: count }?, list: { RelicNames })
	OnRelicsUpdated = Signal.new() :: SignalTypes.Signal<number, any, any>,
}

-- `relicName` is a RelicNames VALUE (the enum's type is the table itself,
-- which is why the parameter is typed as the string it actually is).
function RelicController.GetRelicEffect(self: typeof(RelicController), player: Player, relicName: string)
	local registry = self._relicRegistry[player.UserId]
	local count = registry and registry[relicName]
	if count and count > 0 then
		return RelicData[relicName].callback(player, count)
	end
end

-- { [relicName] = count } for that player, or nil when the server has
-- told us nothing about them.
function RelicController.GetRelicsFromUserId(self: typeof(RelicController), userId: number)
	return self._relicRegistry[userId] or nil
end

-- See the PerfectDodgeBurst handler in Start.
local PERFECT_DODGE_VFX_NAME = "DodgeVFXPart"
local PERFECT_DODGE_DEFAULT_EMIT = 25
-- The burst's ACTIVE window: how long the prefab streams.
local PERFECT_DODGE_ACTIVE_SECONDS = 0.25
-- How long the dodger's body is gone (vanishCharacter) -- the whole
-- character, armour, weapons and particles included, so the burst reads
-- as the player blinking out of existence and back. A touch longer than
-- the stream so the body returns after the last particles have left.
local PERFECT_DODGE_VANISH_SECONDS = 0.1
-- The burst sits where the body WAS this many seconds ago, not where it
-- is: a roll is a straight line at a known speed (DodgeConfig's dash),
-- so "0.05 s ago" is that many studs back along the roll, and the burst
-- trails the body like an after-image instead of sitting on top of it.
-- 0 puts it on the root.
local PERFECT_DODGE_TRAIL_SECONDS = 0
local PERFECT_DODGE_LIFETIME = 3
local warnedMissingDodgeVFX = false

function RelicController._playPerfectDodgeBurst(_self: typeof(RelicController), cframe: CFrame)
	local gameAssets = ReplicatedStorage:FindFirstChild("GameAssets")
	local vfxFolder = gameAssets and gameAssets:FindFirstChild("VFX")
	local template = vfxFolder and vfxFolder:FindFirstChild(PERFECT_DODGE_VFX_NAME)
	if not template or not template:IsA("BasePart") then
		if not warnedMissingDodgeVFX then
			warnedMissingDodgeVFX = true
			warn(
				("[RelicController] GameAssets.VFX.%s is missing; no perfect-dodge burst"):format(
					PERFECT_DODGE_VFX_NAME
				)
			)
		end
		return
	end

	local clone = template:Clone()
	clone.Anchored = true
	clone.CanCollide = false
	clone.CanQuery = false
	clone.CanTouch = false
	clone.CFrame = cframe
	local ignoreInstances = workspace:FindFirstChild("IgnoreInstances")
	clone.Parent = (ignoreInstances and ignoreInstances:FindFirstChild("ArcaneSpells")) or workspace

	local emitters: { ParticleEmitter } = {}
	for _, descendant in clone:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			descendant.Enabled = true
			local count = descendant:GetAttribute("EmitCount")
			descendant:Emit(if typeof(count) == "number" then count else PERFECT_DODGE_DEFAULT_EMIT)
			table.insert(emitters, descendant)
		end
	end

	GameClock.Delay(PERFECT_DODGE_ACTIVE_SECONDS, function()
		for _, emitter in emitters do
			if emitter.Parent then
				emitter.Enabled = false
			end
		end
	end)
	GameClock.Debris(clone, PERFECT_DODGE_LIFETIME)
end

-- See the TntExplosionEffect handler in Start.
local TNT_EXPLOSION_VFX_PATH = "BundleOfTNT/Explosion/Explosion"
local TNT_BLAST_VISUAL_SCALE = 1.15
-- Studs the blast is drawn below the floor it would sit on.
local TNT_BLAST_LOWER_STUDS = 1.5

function RelicController.Start(self: typeof(RelicController))
	-- Registry cache: one player's entry at a time, from either path. Only
	-- the LOCAL player's change wakes the tray and the other listeners.
	local function applyEntry(userId: number, registry: { [string]: number }?, list: { string }?)
		if registry and list then
			self._relicRegistry[userId] = registry
			self._relicsList[userId] = list
		else
			self._relicRegistry[userId] = nil
			self._relicsList[userId] = nil
		end
		if userId == Players.LocalPlayer.UserId then
			RelicController.Signals.OnRelicsUpdated:Fire(userId, registry, list)
		end
	end

	-- The whole table, once, on join.
	RelicNetwork.RelicsSnapshot.On(function(snapshot)
		table.clear(self._relicRegistry)
		table.clear(self._relicsList)
		for userId, entry in snapshot do
			applyEntry(userId, entry.Registry, entry.List)
		end
	end)

	-- One player's relics changed (or they left: Removed).
	RelicNetwork.RelicsReplicated.On(function(payload)
		if payload.Removed then
			applyEntry(payload.UserId, nil, nil)
			return
		end
		-- The local player GAINED a relic (a new one, or another copy): their
		-- body flashes in its rarity's colour (2026-11-29, the pickup flash
		-- coins and orbs use). The join snapshot is not a gain.
		if payload.UserId == Players.LocalPlayer.UserId and payload.Registry then
			local before = self._relicRegistry[payload.UserId] or {}
			for relicName, count in payload.Registry :: { [string]: number } do
				if count > (before[relicName] or 0) then
					local data = (RelicData :: any)[relicName]
					local highlights: any = Blitz.OptionalController("CharacterHighlightController")
					if data and highlights then
						highlights:RequestPickupFlash(RarityColors:GetGlow(data.rarity))
					end
					break
				end
			end
		end
		applyEntry(payload.UserId, payload.Registry, payload.List)
	end)

	RelicNetwork.FireworksEffect.On(
		function(payload: { Caster: Player?, Target: Model?, StartTime: number, Duration: number })
			local player, targetCharacter, startTime, duration =
				payload.Caster, payload.Target, payload.StartTime, payload.Duration
			if not player or not targetCharacter then
				return
			end
			-- Fireworks indexes the character's HumanoidRootPart when played,
			-- so a caster with no character has always errored; the cast
			-- keeps that behaviour.
			Fireworks.new(player.Character :: Model, targetCharacter, duration, startTime, QuadraticBezierController)
				:PlayEffect()
		end
	)

	RelicNetwork.JailEffect.On(function(targetCharacter: Model?)
		if not targetCharacter then
			return
		end
		Jail.new(targetCharacter):PlayEffect()
	end)

	-- Thrown-relic visuals: a model lobbed from the corpse that arcs to the
	-- ground and detonates (ThrownRelic). Trick Or Trap's pumpkins and
	-- Fuse Bomb's bombs both ride it — the payload's relicName picks the
	-- model (older payloads omit it; default to the pumpkin). The real
	-- damage hitbox is fired server-side on the same clock.
	RelicNetwork.ThrownRelicLaunched.On(function(payload: {
		Position: Vector3,
		TargetPosition: Vector3,
		StartTime: number,
		Duration: number,
		ArcaneName: string?,
		RelicName: string?,
	})
		local position, targetPosition, startTime, duration, relicName =
			payload.Position, payload.TargetPosition, payload.StartTime, payload.Duration, payload.RelicName
		ThrownRelic.new(
			relicName or RelicNames["Trick Or Trap"],
			position,
			targetPosition,
			startTime,
			duration,
			QuadraticBezierController
		):PlayEffect()
	end)

	-- `scale` is 1 for a normal Shatter. (The 2x Staff of Azure Ever Ice
	-- variant was cut in the 2026-09 pass; the parameter stays so a future
	-- variant needs no signal change.)
	-- Bundle of TNT's blast: the prefab's part (folder > Explosion model >
	-- Explosion part) through the attribute-driven helper, plus every
	-- Sound authored on it.
	RelicNetwork.TntExplosionEffect.On(function(position: Vector3)
		-- The authored blast (GameAssets.VFX.RelicFX.TntBlast, 2026-11-26),
		-- scaled to the relic's radius, with its own sound (2026-11-28: the
		-- older prefab's Sounds before); that prefab still plays whole when
		-- the new one is missing.
		local gimmickFX: any = Blitz.OptionalController("RelicGimmickFXController")
		if gimmickFX then
			local row = RelicData[RelicNames["Bundle of TNT"]]
			local radius = (row and row.data and row.data.radius) or 10
			-- Drawn a little past the radius (2026-11-27: at 1:1 it read small
			-- around the character standing in it; 2026-11-28: 1.35 was too
			-- big, now 15% smaller and sunk TNT_BLAST_LOWER_STUDS).
			local played = gimmickFX:PlayPrefab(
				"TntBlast",
				position,
				radius * TNT_BLAST_VISUAL_SCALE,
				nil,
				nil,
				nil,
				TNT_BLAST_LOWER_STUDS
			)
			if played then
				gimmickFX:PlayRelicSound("TntBlast", position)
				return
			end
		end
		local blast = emitVFXPart(TNT_EXPLOSION_VFX_PATH, CFrame.new(position))
		if not blast then
			return
		end
		for _, descendant in blast:GetDescendants() do
			if descendant:IsA("Sound") then
				descendant:Play()
			end
		end
	end)

	RelicNetwork.ShatterEffect.On(function(payload: { Position: Vector3, Scale: number })
		Shatter.new(payload.Position, payload.Scale):PlayEffect()
	end)

	RelicNetwork.LightningStrikeEffect.On(function(payload: { Position: Vector3, Caster: Player? })
		LightningStrike.new(payload.Position, payload.Caster):PlayEffect()
	end)

	-- Perfect dodge: the burst on the dodger's root, read HERE so it sits
	-- where this client sees the body (the server's copy trails a roll).
	-- Built on every client and emitted on the frame it is placed: a burst
	-- from each emitter at once (EmitCount, default
	-- PERFECT_DODGE_DEFAULT_EMIT) plus the prefab's own stream for
	-- PERFECT_DODGE_ACTIVE_SECONDS, then gone after PERFECT_DODGE_LIFETIME.
	-- For PERFECT_DODGE_VANISH_SECONDS the dodger's whole body vanishes on
	-- this client, so the burst is all that is left of them.
	RelicNetwork.PerfectDodgeBurst.On(function(dodger: Player?)
		local character = dodger and dodger.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if character and root and root:IsA("BasePart") then
			-- The mover faces the root along the roll, so "behind" is
			-- straight back along its look vector at the roll's speed.
			local rollSpeed = DodgeConfig.DashDistance / DodgeConfig.DashDuration
			local trail = root.CFrame.LookVector * (rollSpeed * PERFECT_DODGE_TRAIL_SECONDS)
			self:_playPerfectDodgeBurst(root.CFrame - trail)
			vanishCharacter(character, PERFECT_DODGE_VANISH_SECONDS)
		end
	end)

	RelicNetwork.VolleyballEffect.On(
		function(payload: { Character: Model?, Target: Model?, StartTime: number, Duration: number })
			local character, targetCharacter, startTime, duration =
				payload.Character, payload.Target, payload.StartTime, payload.Duration
			if not character or not targetCharacter then
				return
			end
			Volleyball.new(character, targetCharacter, duration, startTime, QuadraticBezierController):PlayEffect()
		end
	)

	-- Super Stomp Boots VFX hook. Server fires AFTER damage application
	-- in SuperStompBoots:InvokeStomp. Placeholder print until VFX is
	-- authored — replace with the stomp visual when ready. Payload:
	--   caster          : Player who stomped
	--   landingPosition : Vector3 where the dodge ended
	--   radius          : number  (AOE radius, in studs)
	--   baseDamage      : number  (pre-variance, pre-rounding)
	RelicNetwork.SuperStomp.On(
		function(payload: { Caster: Player?, LandingPosition: Vector3, Radius: number, BaseDamage: number })
			local landingPosition = payload.LandingPosition
			local superStompBootsVFX =
				ReplicatedStorage.GameAssets.VFX["Super Stomp Boots"]["Super Stomp Boots"]:Clone()
			superStompBootsVFX:PivotTo(CFrame.new(landingPosition))
			superStompBootsVFX.Parent = workspace.IgnoreInstances.ArcaneSpells

			for _, particle in superStompBootsVFX.Part.Attachment:GetChildren() do
				if particle:IsA("ParticleEmitter") then
					particle:Emit(25)
				end
			end

			superStompBootsVFX.Part.Stomp:Play()

			GameClock.Debris(superStompBootsVFX, 5)
		end
	)
end

return RelicController
