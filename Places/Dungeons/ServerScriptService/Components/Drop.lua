--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local Component = require(ReplicatedStorage.Submodules.Core.Packages.Component)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local DropService = require(ServerScriptService.Services.DropService)
local DungeonNetwork = require(ServerScriptService.Submodules.Core.Source.Network.Dungeon)
local InstanceRouter = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Network.InstanceRouter)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local DropData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DropData)
local DropTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DropTypes)
local LifeService = require(ServerScriptService.Services.LifeService)
local withinPickupReach = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Drop.withinPickupReach)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

-- The client collects inside its PICKUP_RADIUS (15 since 2026-10-30; was
-- 10); this is that with margin for the trigger's latency (QA 2026-10-21,
-- P0 #3).
local PICKUP_REACH = 29
-- Pot Of Gold auto-collects these from anywhere (the same types as
-- DropPickupSweepController's COMPASS_DROP_TYPES; Crystals since 2026-12-03).
local POT_OF_GOLD = "Pot Of Gold"
local POT_OF_GOLD_TYPES: { [string]: boolean } = {
	[DropTypes.Coins] = true,
	[DropTypes.Gems] = true,
	[DropTypes.ArcaneCrystals] = true,
}
-- Coins and Ore (and room-bound drops outside a run) fade this long
-- after they spawn.
local DESTROY_DELAY = 25
-- A room-bound drop fades this long after a player enters the NEXT
-- combat room: a last moment to grab it on the way through the door.
local NEXT_ROOM_GRACE = 3

-- Gems and the two orbs are ROOM-BOUND (design call, 2026-10-30): no
-- clock at all while their room is in play, cleared or not. They fade
-- only once a player walks into the NEXT combat room (a combat chunk's
-- wave starting, DungeonService.Signals.OnCombatWaveStarted, which fires
-- when its entry gate is crossed), NEXT_ROOM_GRACE later. A drop that
-- spawns after that moment belongs to the new room and waits for the
-- one after it; the floor teardown clears whatever is left. Coins and
-- Ore keep the plain timer. DungeonService is reached through
-- OptionalService, never required (see Docs/Architecture.md); without
-- it (no run) the plain timer applies.
local ROOM_BOUND_TYPES: { [string]: boolean } = {
	[DropTypes.Gems] = true,
	[DropTypes.Mana] = true,
	[DropTypes.Health] = true,
}
-- A Coin that spawned in a Gem's place (DropService: the grunt rows while
-- Gems are off) is room-bound too; the spawner stamps this.
local ROOM_BOUND_ATTRIBUTE = "RoomBound"

-- THE ROOM-CLEAR VACUUM (2026-11-19). When a Combat room is cleared
-- (DungeonService.Signals.OnSegmentCleared), every currency drop on the
-- floor is stamped VACUUM_ATTRIBUTE: each client then pulls its own share
-- in from any distance (Client/Components/Drop), and the reach check below
-- is waived for it. Currency only: an orb left on the floor is still worth
-- walking back for. The clearing kill's own coins spawn a moment AFTER the
-- signal, so a drop that appears within VACUUM_LATE_SECONDS of a clear is
-- stamped as well.
-- OFF since 2026-12-08 (the user's call): a room clear no longer collects
-- the floor's currency; only Pot Of Gold collects from anywhere. Kept as a
-- switch.
local VACUUM_ENABLED = false
local VACUUM_ATTRIBUTE = "Vacuum"
local VACUUM_LATE_SECONDS = 3
local VACUUM_TYPES: { [string]: boolean } = {
	[DropTypes.Coins] = true,
	[DropTypes.Gems] = true,
	[DropTypes.ArcaneCrystals] = true,
}
local lastClearAt = -math.huge
local clearsWatched = false
local function watchClears(dungeonService: any)
	if clearsWatched then
		return
	end
	clearsWatched = true
	dungeonService.Signals.OnSegmentCleared:Connect(function()
		lastClearAt = os.clock()
	end)
end

-- The one emitter DropData `particleScale` resizes (Base.Attachment.Shine);
-- the drop sparkle and the Collected burst keep their authored size.
local SHINE_EMITTER_NAME = "Shine"

-- Multiplies every keypoint of a NumberSequence (and its envelope).
local function scaleSequence(sequence: NumberSequence, factor: number): NumberSequence
	local keypoints = {}
	for _, keypoint in sequence.Keypoints do
		table.insert(
			keypoints,
			NumberSequenceKeypoint.new(keypoint.Time, keypoint.Value * factor, keypoint.Envelope * factor)
		)
	end
	return NumberSequence.new(keypoints)
end

local collectedRouter = InstanceRouter.Server(DungeonNetwork.CoinDropCollected)

local Drop = Component.new({
	Tag = TagList.Drop,
})

function Drop:Construct()
	self._playerRegistry = {} :: { [Players]: boolean }
	self._connections = {} :: { RBXScriptConnection }
	self._dropValue = self.Instance:GetAttribute(Attributes.DropValue)
	self._dropType = self.Instance:GetAttribute(Attributes.DropType)
	self._imageId = self.Instance:GetAttribute(Attributes.ImageId)
end

function Drop:Start()
	self.Instance.PrimaryPart.BillboardGui.Image.Image = self._imageId
	self.Instance.PrimaryPart.BillboardGui.Image.ImageColor3 = DropData[self._dropType].color
	self.Instance.PrimaryPart.BillboardGui.Size = DropData[self._dropType].size

	-- DropData `particleScale` (1 / absent = authored) resizes the Shine
	-- emitter only.
	local particleScale = DropData[self._dropType].particleScale or 1
	for _, descendant in self.Instance:GetDescendants() do
		if not descendant:IsA("ParticleEmitter") then
			continue
		end

		descendant.Color = ColorSequence.new(DropData[self._dropType].color)
		if particleScale ~= 1 and descendant.Name == SHINE_EMITTER_NAME then
			descendant.Size = scaleSequence(descendant.Size, particleScale)
		end
	end

	-- Update drop image if updated
	self.Instance.AttributeChanged:Connect(function(attributeName: string)
		if attributeName ~= Attributes.ImageId then
			return
		end

		self.Instance.PrimaryPart.BillboardGui.Image.Image = self._imageId
	end)

	-- The fade-out, `delay` seconds after it is armed: DESTROY_DELAY from
	-- spawn for coins and ore, NEXT_ROOM_GRACE from the next combat room's
	-- entry for the room-bound types (ROOM_BOUND_TYPES).
	local fadeArmed = false
	local function armFade(delay: number)
		if fadeArmed then
			return
		end
		fadeArmed = true
		GameClock.Delay(delay, function()
			local primary = self.Instance and self.Instance.PrimaryPart
			if not primary or not primary.Parent then
				return -- collected or torn down already
			end
			for _, descendant in primary:GetDescendants() do
				if descendant:IsA("ParticleEmitter") then
					descendant.Enabled = false
				end
			end

			-- FADE_STEPS writes over 1 s (2026-11-05): a server tween wrote
			-- (and replicated) the transparency every frame, per drop.
			local FADE_STEPS = 4
			local image = primary.BillboardGui.Image
			for step = 1, FADE_STEPS do
				GameClock.Delay(step / FADE_STEPS, function()
					if image.Parent then
						image.ImageTransparency = step / FADE_STEPS
					end
					if step == FADE_STEPS and self.Instance then
						self.Instance:Destroy()
					end
				end)
			end
		end)
	end

	local roomBound = ROOM_BOUND_TYPES[self._dropType] or self.Instance:GetAttribute(ROOM_BOUND_ATTRIBUTE) == true
	local dungeonService = if roomBound then Blitz.OptionalService("DungeonService") else nil
	if dungeonService then
		-- Connected at spawn, so only a combat room entered AFTER this drop
		-- appeared counts as the next one.
		table.insert(
			self._connections,
			dungeonService.Signals.OnCombatWaveStarted:Connect(function()
				armFade(NEXT_ROOM_GRACE)
			end)
		)
	else
		armFade(DESTROY_DELAY)
	end

	local vacuumService = if VACUUM_ENABLED and VACUUM_TYPES[self._dropType]
		then Blitz.OptionalService("DungeonService")
		else nil
	if vacuumService then
		watchClears(vacuumService)
		if os.clock() - lastClearAt <= VACUUM_LATE_SECONDS then
			self.Instance:SetAttribute(VACUUM_ATTRIBUTE, true)
		else
			table.insert(
				self._connections,
				vacuumService.Signals.OnSegmentCleared:Connect(function()
					self.Instance:SetAttribute(VACUUM_ATTRIBUTE, true)
				end)
			)
		end
	end

	collectedRouter:Bind(self.Instance, function(player: Player)
		-- A dead player collects nothing: the run gear that spilled out of the
		-- corpse is for the living (or for this player after a revive).
		if LifeService:IsDeathState(player) then
			return
		end
		-- A vacuumed drop (the room was cleared) is taken from anywhere, and
		-- so is a Pot Of Gold owner's Coins and Gems: their client collects
		-- those from any distance (DropPickupSweepController), and without
		-- this the server refused every one past PICKUP_REACH after the
		-- client had already shown it collected (audit 2026-11-28).
		local relicService: any = Blitz.OptionalService("RelicService")
		local autoCollected = POT_OF_GOLD_TYPES[self._dropType] == true
			and relicService ~= nil
			and (relicService:GetSpecificRelicRegistry(player, POT_OF_GOLD) or 0) > 0
		if
			self.Instance:GetAttribute(VACUUM_ATTRIBUTE) ~= true
			and not autoCollected
			and not withinPickupReach(player, self.Instance, PICKUP_REACH)
		then
			return
		end
		-- PRIVATE drop (chest loot): only its owner banks it. The client
		-- already hides it from everyone else, but the credit is real
		-- currency — it gets checked HERE, where it cannot be faked.
		local ownerId = self.Instance:GetAttribute(Attributes.OwnerId)
		if ownerId and player.UserId ~= ownerId then
			return
		end

		if self._playerRegistry[player] then
			return
		end

		self._playerRegistry[player] = true

		DropService.OnDropCollected:Fire(player, self._dropType, self._dropValue)
	end)
end

function Drop:Stop()
	for _, connection in self._connections do
		connection:Disconnect()
	end
	table.clear(self._connections)
end

return Drop
