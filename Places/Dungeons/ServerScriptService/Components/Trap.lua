--!strict
--[[
     Author(s): ryanisawesome25
     Module: Trap.luau
     Description: Spike trap that damages ANY humanoid entity (mobs and
                  players) walking over it. Uses ZonePlus for zone
                  detection. Plays a spike extension animation on trigger,
                  then enters a cooldown.

                  Ownership: traps may carry an OwnerId attribute OR have
                  no owner at all (the chunk system's dungeon-room traps —
                  pre-tagged 'Trap' inside Combat chunks, auto-instantiated
                  when the chunk parents into workspace). Owner is used
                  only for kill attribution against mobs; it does NOT
                  exempt the owner from self-damage. Traps are pure
                  hazards.
]]

--[ Exports & Types & Defaults ]--

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local Component = require(ReplicatedStorage.Submodules.Core.Packages.Component)
local Janitor = require(ReplicatedStorage.Submodules.Core.Packages.Janitor)
local Zone = require(ReplicatedStorage.Submodules.Core.Packages.ZonePlus)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local DamageService = require(ServerScriptService.Services.DamageService)
local DamageIndicatorService = require(ServerScriptService.Submodules.Core.Source.Services.DamageIndicatorService)
local DungeonNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Dungeon)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

--[ Component Root ]--

local Trap = Component.new({
	Tag = "Trap",
})

--[ Constants ]--

local TRAP_COOLDOWN = 5
local DETECTION_HEIGHT = 10
local TRAP_DELAY = 0.1
-- Every trap hit costs 20% of the VICTIM's own maximum health, so five
-- steps kill anything that can step on one — a player, a mob, or a
-- boss with fifty times their health. A flat number could not do that:
-- it was either irrelevant to a boss or lethal to a player.
--
-- Deliberately NOT scaled by anything. Both call sites below take the
-- unmitigated path, because a trap that five steps kill for one build
-- and ten for another is no longer a rule the player can learn.
local TRAP_MAX_HEALTH_FRACTION = 0.20
-- A BOSS (Attributes.IsBoss) takes only this share (2026-11-11: five steps
-- killed one).
local TRAP_BOSS_MAX_HEALTH_FRACTION = 0.03

--[ Private Functions ]--

-- What stands in the zone: every mob and player character whose root is
-- inside the trap's box, worked out HERE and not by ZonePlus.
-- Zone:getItems is broken in ZonePlus 3.2.2 (found 2026-12-24): it passes
-- `{ self = true }`, a table keyed by the STRING "self", and whenever the
-- tracked mobs and players together take up more room than the one zone
-- it walks that table as zones and throws "attempt to index nil with
-- 'CFrame'". That was the error of 2026-12-23, which was caught and read
-- as "nobody here": the spikes came up and hurt no one. ZonePlus still
-- raises the trigger (itemEntered works); only this count is ours.
function Trap:_itemsInZone(): { Instance }
	local items: { Instance } = {}
	if self._stopped or not self._zoneCFrame then
		return items
	end
	local half = self._zoneSize / 2
	local function inside(model: Instance)
		local root: Instance? = model
		if model:IsA("Model") then
			root = model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart
		end
		if not (root and root:IsA("BasePart")) then
			return
		end
		local offset = self._zoneCFrame:PointToObjectSpace(root.Position)
		if math.abs(offset.X) <= half.X and math.abs(offset.Y) <= half.Y and math.abs(offset.Z) <= half.Z then
			table.insert(items, model)
		end
	end
	for _, mob in CollectionService:GetTagged(TagList.Zombie) do
		if mob:IsDescendantOf(workspace) then
			inside(mob)
		end
	end
	for _, player in Players:GetPlayers() do
		if player.Character then
			inside(player.Character)
		end
	end
	return items
end

--[ Public Functions ]--

-- Triggered when ANY tracked entity (mob or player character)
-- enters the trap zone. Iterates everything currently inside and
-- damages each humanoid once, then enters the cooldown — so a row
-- of mobs walking onto the same trap during a single tick all take
-- the hit on this proc.
function Trap:_onEntityEntered()
	if self._onCooldown then
		return
	end
	-- A COMPLETED room's traps are scenery: no spikes, no damage, on the
	-- way back through a cleared chamber or while looting an arena.
	if self.Instance:GetAttribute(Attributes.TrapDisabled) == true then
		return
	end

	self._onCooldown = true

	GameClock.Delay(TRAP_DELAY, function()
		-- Gone in the delay (2026-12-23): its zone is destroyed, and
		-- getItems on it threw ("attempt to index nil with 'CFrame'").
		if self._stopped then
			return
		end
		self._spikeSound:Play()

		local entitiesInZone = 0

		for _, model in self:_itemsInZone() do
			if not model or not model.Parent then
				continue
			end
			local humanoid = model:FindFirstChildOfClass("Humanoid")

			if not humanoid or humanoid.Health <= 0 then
				continue
			end
			-- A downed or dead body on the plate is scenery: it neither sets
			-- the spikes off nor takes the hit. Attributes.Death is written by
			-- LifeService at the downing and cleared by a revive, so the body
			-- that lies there through the whole revive window is skipped and
			-- a live player stepping on is not.
			if model:GetAttribute(Attributes.Death) == true then
				continue
			end

			entitiesInZone += 1

			-- Per victim, not per trap: the fraction is of THIS humanoid's
			-- maximum health.
			local fraction = if model:GetAttribute(Attributes.IsBoss) == true
				then TRAP_BOSS_MAX_HEALTH_FRACTION
				else TRAP_MAX_HEALTH_FRACTION
			local damage = humanoid.MaxHealth * fraction

			local victimPlayer = Players:GetPlayerFromCharacter(model)

			if victimPlayer then
				-- `~= true`, NOT `== false`: the attribute is only ever written by
				-- DodgeService (true at dodge start, false at dodge end), so a
				-- fresh character carries nil until its first dodge — and
				-- `nil == false` is false, which made traps silently skip a
				-- player for their whole first life. Missing must mean "not
				-- dodging", the way MobService already reads it.
				if model:GetAttribute(Attributes.IsDodging) ~= true then
					-- `true`: fixed damage, so no relic or set bonus can turn
					-- five steps into ten.
					DamageService:PlayerTakeDamage(victimPlayer, self.Instance, damage, false, true)
					DamageIndicatorService:ShowIndicator(victimPlayer, humanoid.Parent, math.round(damage), false)
				end
			else
				if self._player then
					DamageService:TakeDamage(self._player, humanoid, damage, false, true, false, false, true)
				else
					-- CONTINUE, not return: an invulnerable mob standing on the
					-- trap used to abort the whole proc, sparing everything
					-- else in the zone along with it.
					if humanoid.Parent:GetAttribute(Attributes.Invulnerable) == true then
						continue
					end
					humanoid:TakeDamage(damage)

					for _, player in Players:GetPlayers() do
						-- if humanoid.Health <= 0 then
						-- 	TextIndicatorService:ShowIndicator(
						-- 		player,
						-- 		humanoid.Parent.HumanoidRootPart,
						-- 		"Trap Killed!",
						-- 		Color3.fromRGB(247, 67, 67),
						-- 		true
						-- 	)
						-- end

						DamageIndicatorService:ShowIndicator(player, humanoid.Parent, math.round(damage), false)
					end
				end
			end
		end

		if entitiesInZone == 0 then
			self._onCooldown = false
			return
		end

		DungeonNetwork.TrapSpikesTriggered.FireAll(self.Instance)

		GameClock.Delay(TRAP_COOLDOWN, function()
			self._onCooldown = false

			if not self._stopped and #self:_itemsInZone() > 0 then
				self:_onEntityEntered()
			end
		end)
	end)
end

--[ Initializers ]--

function Trap:Construct()
	self._janitor = Janitor.new()
	self._onCooldown = false
	self._stopped = false
	self._player = Players:GetPlayerByUserId(self.Instance:GetAttribute(Attributes.OwnerId) or -1)
end

function Trap:Start()
	-- Trigger region resolution.
	--   * If the trap model has a child BasePart named "BoundingBox",
	--     use its CFrame + Size as the zone. Dungeon-chunk traps ship
	--     with a precisely-sized BoundingBox part for exactly this
	--     purpose — Model:GetBoundingBox() would otherwise return the
	--     union of every descendant (Base plate, CollisionBox, the
	--     inner spike Model, etc.) which can be much wider/taller
	--     than the intended trigger volume.
	--   * A trap with no BoundingBox child falls back to
	--     Model:GetBoundingBox().
	local boundCFrame: CFrame, boundSize: Vector3
	local boundingBoxPart = self.Instance:FindFirstChild("BoundingBox")
	if boundingBoxPart and boundingBoxPart:IsA("BasePart") then
		boundCFrame = boundingBoxPart.CFrame
		boundSize = boundingBoxPart.Size
	else
		boundCFrame, boundSize = self.Instance:GetBoundingBox()
	end

	self._spikeSound = ReplicatedStorage.GameAssets.Sounds.SpikeTrap:Clone()
	self._spikeSound.Parent = self.Instance.PrimaryPart

	-- The same box _itemsInZone counts in.
	self._zoneCFrame = boundCFrame * CFrame.new(0, DETECTION_HEIGHT / 2, 0)
	self._zoneSize = boundSize + Vector3.new(0, DETECTION_HEIGHT, 0)
	self._zone = Zone.fromRegion(self._zoneCFrame, self._zoneSize)

	-- ── Mob tracking (existing) ─────────────────────────────
	-- Only what the zone can track: a part, or a model with a Humanoid.
	-- The tag is also on the mob TEMPLATES in ReplicatedStorage, and the
	-- Boar and Wolf templates (skinned rigs, no Humanoid) made trackItem
	-- throw, which stopped every trap from starting (2026-12-02).
	local function trackable(mob: Instance): boolean
		return mob:IsA("BasePart") or (mob:IsA("Model") and mob:FindFirstChildOfClass("Humanoid") ~= nil)
	end
	for _, mob in ipairs(CollectionService:GetTagged(TagList.Zombie)) do
		if trackable(mob) then
			self._zone:trackItem(mob)
		end
	end

	self._janitor:Add(CollectionService:GetInstanceAddedSignal(TagList.Zombie):Connect(function(mob)
		if not trackable(mob) then
			return
		end
		self._zone:trackItem(mob)
	end))

	self._janitor:Add(CollectionService:GetInstanceRemovedSignal(TagList.Zombie):Connect(function(mob)
		self._zone:untrackItem(mob)
	end))

	-- ── Player character tracking (new) ────────────────────────
	-- Players don't have a CollectionService tag, so we follow
	-- CharacterAdded/Removing per-player. A small helper makes the
	-- per-player wiring legible — keeps the Add/Removed connections
	-- + initial-character handling in one place.
	local function bindPlayer(player: Player)
		if player.Character then
			self._zone:trackItem(player.Character)
		end
		self._janitor:Add(player.CharacterAdded:Connect(function(character)
			self._zone:trackItem(character)
		end))
		self._janitor:Add(player.CharacterRemoving:Connect(function(character)
			self._zone:untrackItem(character)
		end))
	end

	for _, player in Players:GetPlayers() do
		bindPlayer(player)
	end

	self._janitor:Add(Players.PlayerAdded:Connect(bindPlayer))

	-- ── Trigger ────────────────────────────────────────────────
	self._zone.itemEntered:Connect(function()
		self:_onEntityEntered()
	end)

	self._janitor:Add(function()
		self._zone:destroy()
	end)
end

function Trap:Stop()
	self._stopped = true
	self._janitor:Cleanup()
end

return Trap
