--!strict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Component = require(ReplicatedStorage.Submodules.Core.Packages.Component)
local waitForPrimaryPart = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Drop.waitForPrimaryPart)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local JanitorAdder = require(ReplicatedStorage.Submodules.Core.Source.ComponentExtensions.JanitorAdder)
local DropIndicatorController = require(ReplicatedStorage.Controllers.DropIndicatorController)
local ScreenGradientInterfaceController = require(ReplicatedStorage.Interfaces.ScreenGradientInterfaceController)
local DropFloatController = require(ReplicatedStorage.Controllers.DropFloatController)
local DropPickupSweepController = require(ReplicatedStorage.Controllers.DropPickupSweepController)
local EarthOrbBankController = require(ReplicatedStorage.Controllers.EarthOrbBankController)
local DropTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.DropTypes)
local DungeonNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Dungeon)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local lootSound = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.lootSound)
local arcPath = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Drop.arcPath)
local privateDropVisibility = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Drop.privateDropVisibility)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

-- Studs from the local player's root within which a landed drop is
-- collected (DropPickupSweepController tests it). Pot Of Gold owners skip
-- the gate for coins and orbs; that rule lives in the sweep. 10 -> 15
-- (+50%, 2026-10-30); keep the server's PICKUP_REACH this plus its margin.
local PICKUP_RADIUS = 15

-- Set by the server on loot that came out of a chest (Miniboss, Boss
-- or Treasure). Those drops get a blip each as they pop; mob death
-- loot deliberately does not.
local CHEST_DROP_ATTRIBUTE = "ChestDrop"

local PICKUP_DELAY = 0.25
-- The pull into the player on collect (2026-10-30). The old 0.5 s linear
-- tween went to where the root WAS when the sweep fired, so a moving
-- player watched the pickup land behind them. Now a Heartbeat homes on
-- the LIVE root for COLLECT_SECONDS along a smoothstep (eases out of the
-- float, eases into the chest), with a small lift at the midpoint so it
-- arcs rather than slides. The image fades over the second half.
local COLLECT_SECONDS = 0.5
-- A drop pulled in from far away (the room-clear vacuum, Pot Of Gold)
-- takes longer, so it reads as a flight and not a teleport: a second per
-- COLLECT_STUDS_PER_SECOND, between COLLECT_SECONDS and this.
local COLLECT_SECONDS_MAX = 0.9
local COLLECT_STUDS_PER_SECOND = 60
-- Stamped by the server on currency when its room is cleared
-- (Server/Components/Drop): collected from any distance.
local VACUUM_ATTRIBUTE = "Vacuum"
-- Currency makes its pickup sound and burst when it REACHES the player
-- (2026-11-19; at the start of the pull before), so a stream of coins
-- lands as a run of ticks (DropIndicatorController raises their pitch).
-- An orb keeps its cue at the start, with the heal.
local ARRIVAL_CUE_TYPES: { [string]: boolean } = {
	[DropTypes.Coins] = true,
	[DropTypes.Gems] = true,
	[DropTypes.ArcaneCrystals] = true,
}
-- That cue plays this long BEFORE the drop lands (2026-11-26): on the
-- landing itself the tick trailed the pickup by the whole 0.5-0.9 s
-- flight and read as late. The drops still arrive one after another, so
-- the rising run of ticks is kept.
local ARRIVAL_CUE_LEAD_SECONDS = 0.35
local COLLECT_LIFT_STUDS = 1.25
-- Chest height on an R6 / R15 root (its centre is at the hips).
local COLLECT_TARGET_OFFSET = Vector3.new(0, 0.75, 0)
local DEFAULT_X_Z_DISTANCE = 8
local BOSS_X_Z_DISTANCE = 20
local Y_POS_OFFSET = -1
-- How long Construct waits for a streamed-in descendant before giving up.
local STREAM_WAIT_SECONDS = 10

-- The landed float (DropFloatController): a gentle sine bob about the
-- landing pose. The old 0.01-0.015 was a PER-FRAME increment added to
-- wherever the coin already was, which integrated to roughly a third of a
-- stud at 60 fps (and less at lower frame rates); these are the studs the
-- fixed bob actually travels, sized to read the same.
local BOB_AMPLITUDE_MIN = 0.15
local BOB_AMPLITUDE_MAX = 0.35
local BOB_CYCLE_MIN = 2
local BOB_CYCLE_MAX = 3.5
-- The landing arc's flight time for a plain arc (a ricochet stretches it
-- by arcPath's durationScale). It used to step 0.02 of the path per
-- frame, so a 30 fps phone flew twice as long; it is timed now, at the
-- length that step took at 60 fps (2026-11-05).
local ARC_FLIGHT_SECONDS = (1 / 0.02) / 60

-- THE COLLECT TRAIL (2026-12-08): a thin anime streak behind a coin,
-- crystal or orb as it flies into the player, brightest at the drop and
-- tapering to nothing, in the drop's own colour (the pickup numbers'
-- palette, DropIndicatorController). Gems and relics have none.
local TRAIL_COLORS: { [string]: Color3 } = {
	[DropTypes.Coins] = Color3.fromRGB(255, 226, 40),
	[DropTypes.ArcaneCrystals] = Color3.fromRGB(133, 229, 255),
	[DropTypes.Health] = Color3.fromRGB(85, 255, 127),
	[DropTypes.Mana] = Color3.fromRGB(108, 196, 255),
	[DropTypes.SuperMana] = Color3.fromRGB(108, 196, 255),
}
-- The screen's edge glow on picking an orb up: green health, blue mana.
local PICKUP_GLOW_COLORS: { [string]: Color3 } = {
	[DropTypes.Health] = Color3.fromRGB(85, 255, 127),
	[DropTypes.Mana] = Color3.fromRGB(60, 150, 255),
	[DropTypes.SuperMana] = Color3.fromRGB(60, 150, 255),
}
-- How long a point of the streak lives (its length), its width at the
-- drop, and the white mixed into its head so it reads as a glow.
local TRAIL_LIFETIME = 0.2
local TRAIL_WIDTH = 0.45
local TRAIL_HEAD_WHITE = 0.35

-- The streak on `part`, facing the camera.
local function addCollectTrail(part: BasePart, color: Color3): Trail
	local top = Instance.new("Attachment")
	top.Name = "CollectTrailTop"
	top.Position = Vector3.new(0, TRAIL_WIDTH / 2, 0)
	top.Parent = part
	local bottom = Instance.new("Attachment")
	bottom.Name = "CollectTrailBottom"
	bottom.Position = Vector3.new(0, -TRAIL_WIDTH / 2, 0)
	bottom.Parent = part
	local trail = Instance.new("Trail")
	trail.Name = "CollectTrail"
	trail.Attachment0 = top
	trail.Attachment1 = bottom
	trail.FaceCamera = true
	trail.Lifetime = TRAIL_LIFETIME
	trail.MinLength = 0.05
	trail.LightEmission = 1
	trail.LightInfluence = 0
	trail.Color = ColorSequence.new(color:Lerp(Color3.new(1, 1, 1), TRAIL_HEAD_WHITE), color)
	trail.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0),
		NumberSequenceKeypoint.new(0.6, 0.45),
		NumberSequenceKeypoint.new(1, 1),
	})
	trail.WidthScale = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1),
		NumberSequenceKeypoint.new(1, 0),
	})
	trail.Parent = part
	return trail
end

-- The drop has arrived: everything of it is hidden at once, and the
-- model goes once its streak has shrunk away (destroyed with it, the tail
-- would vanish in one frame).
local function finishWithTrail(model: Model)
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.LocalTransparencyModifier = 1
		elseif descendant:IsA("BillboardGui") or descendant:IsA("ParticleEmitter") then
			(descendant :: any).Enabled = false
		end
	end
	GameClock.Debris(model, TRAIL_LIFETIME + 0.05)
end

local Drop = Component.new({
	Tag = TagList.Drop,
	Extensions = { JanitorAdder } :: { any },
})

-- The pickup. Runs once, from the shared sweep, with the root that walked
-- into range (resolved on that tick, so a respawned character collects
-- just like the first one did).
function Drop:_collect(root: BasePart)
	-- Takes the drop out of the float (and the sweep, if it is still there).
	self._janitor:Cleanup()

	-- Earth Protection Orb (2026-11-01): an orb the bank will take is not
	-- picked up, it floats into its slot above the character. The bank
	-- renderer takes the model over; the server still hears the collect
	-- and decides for real (EarthOrbBankController.Adopt).
	local dropType = self.Instance:GetAttribute(Attributes.DropType)
	if (dropType == DropTypes.Health or dropType == DropTypes.Mana) and EarthOrbBankController:WillBank(dropType) then
		EarthOrbBankController:Adopt(self.Instance, dropType)
		DungeonNetwork.CoinDropCollected.Fire(self.Instance)
		return
	end

	local dropValue = self.Instance:GetAttribute(Attributes.DropValue)
	local cueOnArrival = ARRIVAL_CUE_TYPES[dropType] == true
	local function cue()
		DropIndicatorController.OnDropIndicatorRequested:Fire(Players.LocalPlayer.Character, dropType, dropValue)
		-- The screen's edge glow for an orb, full or not (2026-12-23, the
		-- user's call: healing only showed when health actually rose).
		local glow = PICKUP_GLOW_COLORS[dropType]
		if glow then
			ScreenGradientInterfaceController.Signals.OnPulseGradient:Fire(glow)
		end
	end
	if not cueOnArrival then
		cue()
	end
	local collectSeconds = math.clamp(
		(self.Instance.PrimaryPart.Position - root.Position).Magnitude / COLLECT_STUDS_PER_SECOND,
		COLLECT_SECONDS,
		COLLECT_SECONDS_MAX
	)

	for _, descendant in self.Instance.PrimaryPart:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			descendant.Enabled = false
		end
	end

	for _, v in pairs(self._collected:GetChildren()) do
		v:Emit(1)
	end

	local coinImageTransparencyTween = GameClock.Tween(
		self._billboardImage,
		TweenInfo.new(collectSeconds / 2, Enum.EasingStyle.Quad, Enum.EasingDirection.Out, 0, false, collectSeconds / 2),
		{ ImageTransparency = 1 }
	)
	coinImageTransparencyTween:Play()

	DungeonNetwork.CoinDropCollected.Fire(self.Instance)

	-- Home on the live root (see COLLECT_SECONDS).
	local part = self.Instance.PrimaryPart
	local rotation = part.CFrame - part.CFrame.Position
	local trailColor = TRAIL_COLORS[dropType]
	local trail = if trailColor then addCollectTrail(part, trailColor) else nil
	local startPosition = part.Position
	local startedAt = GameClock.Now()
	local cued = not cueOnArrival
	local connection: RBXScriptConnection
	connection = RunService.Heartbeat:Connect(function()
		if not part.Parent then
			connection:Disconnect()
			return
		end
		local flown = GameClock.Now() - startedAt
		if not cued and flown >= collectSeconds - ARRIVAL_CUE_LEAD_SECONDS then
			cued = true
			cue()
		end
		local alpha = math.clamp(flown / collectSeconds, 0, 1)
		local eased = alpha * alpha * (3 - 2 * alpha)
		local target = (if root.Parent then root.Position else startPosition) + COLLECT_TARGET_OFFSET
		local lift = Vector3.new(0, COLLECT_LIFT_STUDS * math.sin(alpha * math.pi), 0)
		part.CFrame = CFrame.new(startPosition:Lerp(target, eased) + lift) * rotation
		if alpha >= 1 then
			connection:Disconnect()
			if not cued then
				cue()
			end
			if trail then
				finishWithTrail(self.Instance)
			else
				self.Instance:Destroy()
			end
		end
	end)
end

function Drop:Construct()
	self._gone = false
	self._taken = false
	self._sweepReady = false
	self._amplitude = Random.new():NextNumber(BOB_AMPLITUDE_MIN, BOB_AMPLITUDE_MAX)
	self._durationPerCycle = Random.new():NextNumber(BOB_CYCLE_MIN, BOB_CYCLE_MAX)
	-- The parts can stream in after the tagged Model does; wait for them.
	self._primaryPart = waitForPrimaryPart(self.Instance)
	if not self._primaryPart then
		-- Taken / expired while still streaming in: nothing to build, and
		-- Start checks _gone. Anything else is a real failure.
		if self.Instance.Parent == nil then
			self._gone = true
			return
		end
		error("[Drop] PrimaryPart never replicated for " .. self.Instance:GetFullName())
	end
	-- Start (and what runs after it) reads these directly. The server
	-- spawns the model atomic, so they normally arrive with it; the waits
	-- cover an asset that is not, and turn a random "not a valid member"
	-- crash into a clear timeout. Nil only when the model left the
	-- DataModel mid-wait (taken / expired while streaming in): Construct
	-- then bails and Start checks _gone.
	local function need(parent: Instance?, name: string): Instance?
		if parent == nil or self._gone then
			return nil
		end
		local child = parent:WaitForChild(name, STREAM_WAIT_SECONDS)
		if child == nil and self.Instance.Parent == nil then
			self._gone = true
			return nil
		end
		assert(child, ("[Drop] %s never replicated under %s"):format(name, parent:GetFullName()))
		return child
	end
	self._dropParticles = need(need(self._primaryPart, "DropAttachment"), "DropParticles")
	self._collected = need(self._primaryPart, "Collected")
	self._billboardImage = need(need(self._primaryPart, "BillboardGui"), "Image")
	if self._gone then
		return
	end
	-- A drop with no OwnerId is SHARED (mob death loot — everyone
	-- collects it). One WITH an OwnerId is private chest loot: only that
	-- player sees it or can pick it up.
	local ownerId = self.Instance:GetAttribute(Attributes.OwnerId)
	self._isMine = ownerId == nil or ownerId == Players.LocalPlayer.UserId
	self._isBoss = self.Instance:GetAttribute(Attributes.IsBoss)
	self._originPosition = self.Instance:GetPivot().Position
	self._intermediatePosition = self._originPosition + Vector3.new(0, math.random(10, 25), 0)
	self._endPosition = self._originPosition
		+ Vector3.new(
			math.random(
				if not self._isBoss then -DEFAULT_X_Z_DISTANCE else -BOSS_X_Z_DISTANCE,
				if not self._isBoss then DEFAULT_X_Z_DISTANCE else BOSS_X_Z_DISTANCE
			),
			Y_POS_OFFSET,
			math.random(
				if not self._isBoss then -DEFAULT_X_Z_DISTANCE else -BOSS_X_Z_DISTANCE,
				if not self._isBoss then DEFAULT_X_Z_DISTANCE else BOSS_X_Z_DISTANCE
			)
		)
	-- Server-picked landing (DropService), when stamped: everyone sees the
	-- coin settle in the SAME spot, and a wall in the way has already been
	-- turned into a ricochet (BouncePosition). The local scatter above is
	-- only the fallback for a drop spawned without one.
	local serverTarget = self.Instance:GetAttribute("TargetPosition")
	if typeof(serverTarget) == "Vector3" then
		self._endPosition = serverTarget + Vector3.new(0, Y_POS_OFFSET, 0)
	end
	self._arc, self._arcDurationScale = arcPath(
		self._originPosition,
		self._intermediatePosition,
		self._endPosition,
		self.Instance:GetAttribute(Attributes.BouncePosition)
	)
end

function Drop:Start()
	if self._gone then
		return
	end
	-- Someone else's private loot. The server spawned it invisible
	-- (privateDropVisibility.hide) and only the owner reveals it, so there
	-- is nothing to do here; the local hide below is a fallback for a spawn
	-- path that forgot, so at worst a coin flashes rather than lingers.
	if not self._isMine then
		for _, descendant in self.Instance:GetDescendants() do
			if descendant:IsA("BasePart") then
				descendant.LocalTransparencyModifier = 1
			elseif descendant:IsA("ParticleEmitter") or descendant:IsA("Trail") or descendant:IsA("BillboardGui") then
				descendant.Enabled = false
			end
		end
		return
	end

	-- Ours: put the authored look back before the flight. A no-op on a
	-- shared drop, which was never hidden.
	privateDropVisibility.reveal(self.Instance)

	if self.Instance:GetAttribute(CHEST_DROP_ATTRIBUTE) then
		lootSound:PlayCoin()
	end

	-- Longer for a ricochet (arcPath's durationScale): same pace as a plain
	-- arc over the longer path. Driven by frame time (ARC_FLIGHT_SECONDS).
	local flightSeconds = ARC_FLIGHT_SECONDS * (self._arcDurationScale or 1)
	local flown = 0
	repeat
		flown += RunService.RenderStepped:Wait()
		local alpha = math.min(flown / flightSeconds, 1)

		self._primaryPart.Position = self._arc(alpha)
	until alpha >= 1

	self._dropParticles.Enabled = false

	-- Settled. The float (one shared Heartbeat, DropFloatController) runs
	-- from the landing pose at once; the pickup sweep takes the drop after
	-- the grace delay. Both leave with the janitor: a collect, an expire or
	-- a destroy unregisters them.
	DropFloatController:Register(self.Instance, {
		base = self.Instance:GetPivot(),
		bobAmplitude = self._amplitude,
		bobCycle = self._durationPerCycle,
		phase = math.random() * 2 * math.pi,
	})
	self._janitor:Add(function()
		DropFloatController:Unregister(self.Instance)
		DropPickupSweepController:Unregister(self.Instance)
	end, true)

	-- Into the sweep, or back into it with a new radius: a vacuumed drop
	-- (VACUUM_ATTRIBUTE) is collected from any distance.
	local function register()
		-- Gone (destroyed / expired) or already on its way in: nothing to sweep.
		if self._gone or self._taken or not self.Instance.Parent then
			return
		end
		DropPickupSweepController:Register(self.Instance, {
			part = self._primaryPart,
			radius = if self.Instance:GetAttribute(VACUUM_ATTRIBUTE) == true then math.huge else PICKUP_RADIUS,
			dropType = self.Instance:GetAttribute(Attributes.DropType) :: string?,
			onPickup = function(root: BasePart)
				-- The sweep staggers a batch, so this can run a moment after
				-- the drop was chosen.
				if self._taken or not self.Instance.Parent then
					return
				end
				self._taken = true
				self:_collect(root)
			end,
		})
	end
	self._janitor:Add(
		self.Instance:GetAttributeChangedSignal(VACUUM_ATTRIBUTE):Connect(function()
			if self._sweepReady then
				register()
			end
		end),
		"Disconnect"
	)

	GameClock.Delay(PICKUP_DELAY, function()
		self._sweepReady = true
		register()
	end)
end

return Drop
