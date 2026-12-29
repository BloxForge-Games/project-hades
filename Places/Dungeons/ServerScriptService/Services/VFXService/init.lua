--!strict
--[[
     Author(s): 
     Module: VFXService.lua
     Description:
]]

--[ Roblox Services ]--

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Exports & Types & Defaults ]--

local IgnoreListService = require(ServerScriptService.Submodules.Core.Source.Services.IgnoreListService)
local PlayerEventService = require(ServerScriptService.Submodules.Core.Source.Services.PlayerEventService)
local CameraShakeService = require(ServerScriptService.Services.CameraShakeService)
local ArcaneService = require(ServerScriptService.Services.ArcaneService)

-- Korblox Mage Staff (2026-10-31): stamped true on the Player while the
-- owner's NEXT cast is the free one, so ArcaneController's cost and
-- cooldown previews agree with the server. A literal, not an Attributes
-- row, to keep that shared enum untouched; ArcaneController spells it the
-- same way.
local NEXT_SPELL_FREE_ATTRIBUTE = "NextSpellFree"
local ArcaneLoadoutService = require(ServerScriptService.Submodules.Core.Source.Services.ArcaneLoadoutService)
local InvulnerabilityService = require(ServerScriptService.Services.InvulnerabilityService)

-- How often the caster's place in their own domain is checked (its
-- sanctuary: invulnerable inside it).
local DOMAIN_SANCTUARY_CHECK_SECONDS = 0.1
-- Its cap past the domain's slashing time (the shrine rises ~1.5 s after
-- the cast), should the end of the domain never arrive.
local DOMAIN_SANCTUARY_MAX_EXTRA_SECONDS = 3
local DOMAIN_SANCTUARY_EDGE_STUDS = 2
local DOMAIN_SANCTUARY_HOLD_SECONDS = 1
local Arcane = require(ServerScriptService.Submodules.Core.Source.Network.Arcane)
local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local CameraShakePresets = require(ReplicatedStorage.Submodules.Core.Shared.Enums.CameraShakePresets)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local Breakable = require(script.Parent.Parent.Components.Breakable)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)

-- Cast-site relic knobs. MUST mirror ArcaneController's client chain.
-- (Forbidden Box's mana multiplier left 2026-10-31: its drawback is
-- -50% weapon damage now, DamageService/MoreDamage.)
-- Cast-cutscene i-frame length when a ArcaneData `cutscene` entry sets no
-- duration. MUST match CutsceneController's DEFAULT_ARCANE_CUTSCENE_SECONDS.
local DEFAULT_ARCANE_CUTSCENE_SECONDS = 2
-- Cutscene arcane is invulnerable for its whole cutscene PLUS this: the
-- client's camera path and the server's timer start a replication hop
-- apart, and the player is still recovering (animation tail, walkspeed
-- restore) as the bars come down. A frame of exposure at either end is
-- exactly what the window exists to prevent.
local ARCANE_CUTSCENE_INVULNERABLE_GRACE_SECONDS = 1.5
-- Mystical Staff of Cyan: every equipped cast drops a Arcane Sigil at the
-- caster's feet. The registry below is consumed by DamageService's
-- MysticalSigil module via :IsInSigilZone. Radius is the BUFF zone --
-- the visual ring is smaller; forgiving on purpose.
-- Twice the size and the time since 2026-10-30 (5 s / 13 studs before);
-- MYSTICAL_SIGIL_SCALE grows the model to match the radius.
local MYSTICAL_SIGIL_DURATION = 10
local MYSTICAL_SIGIL_RADIUS = 26
local MYSTICAL_SIGIL_SCALE = 2
-- Visual fade tail: the beams fade out over MYSTICAL_SIGIL_BEAM_FADE_OUT
-- and the emitters switch off at the buff end; the model is destroyed
-- MYSTICAL_SIGIL_FADE_SECONDS later so in-flight particles finish their
-- lifetime instead of vanishing mid-air (2026-10-31: 1 -> 2.5, with the
-- floor particles' lifetime lengthened below).
local MYSTICAL_SIGIL_FADE_SECONDS = 2.5
-- The asset's floor emitters sit on its "Main" attachment; the ring is
-- placed so that attachment lands this far ABOVE the map floor. (It was a
-- fixed 1.75 lift on the root, authored before the 2x scale, which put
-- the particles ~1.6 studs under the ground; 2026-10-31.)
local MYSTICAL_SIGIL_FLOOR_LIFT = 0.25
-- Floor particles: the asset's rate 1.5 / lifetime 1 read as a 0.7 s
-- flicker; these overlap four particles at a time so the ring holds.
local MYSTICAL_SIGIL_PARTICLE_RATE = 2
local MYSTICAL_SIGIL_PARTICLE_LIFETIME = 2
-- The beams (constant authored transparency) ramp in and out instead of
-- popping; the ramp interpolates towards the authored sequence.
local MYSTICAL_SIGIL_BEAM_FADE_IN = 0.5
local MYSTICAL_SIGIL_BEAM_FADE_OUT = 1.2
-- How far below the caster the sigil looks for the map floor: a short ray
-- on purpose, so a mid-jump cast over the void drops no sigil.
local MYSTICAL_SIGIL_GROUND_RAY_STUDS = 50
local onHitboxDamage = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Hitbox.onHitboxDamage)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local toggleWeaponSheath = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Weapon.toggleWeaponSheath)
local getRoot = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Character.getRoot)
local snapToGround = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Combat.snapToGround)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

-- RelicService requires this module at load, so this side reaches it
-- lazily: required on first use, once both modules exist.
local relicServiceLazy: any = nil
local function getRelicService(): any
	if relicServiceLazy == nil then
		relicServiceLazy = (require :: any)(ServerScriptService.Services.RelicService)
	end
	return relicServiceLazy
end

-- ShieldService requires this module at load, so this side reaches it
-- lazily: required on first use, once both modules exist.
local shieldServiceLazy: any = nil
local function getShieldService(): any
	if shieldServiceLazy == nil then
		shieldServiceLazy = (require :: any)(ServerScriptService.Services.ShieldService)
	end
	return shieldServiceLazy
end

local BUILDING_FLOOR_STRING = "Floor"
local BROKEN_BUILDING_MIN_LIFETIME = 2
local BROKEN_BUILDING_MAX_LIFETIME = 4
-- Destructable (map building) break launch. Every broken part leaves at
-- exactly BUILDING_BREAK_SPEED studs/s (impulse = direction * its own mass
-- * speed) along the horizontal line from the hit point out through the
-- part, lifted by BUILDING_UPWARD_KICK (1 = 45 degrees). Mass-independent
-- and spell-independent on purpose -- see the block in RegisterHitbox.
local BUILDING_BREAK_SPEED = 30
local BUILDING_UPWARD_KICK = 1
local BUILDING_SPIN_RANGE = 90 -- angular impulse per axis, scaled by mass
-- Broken pieces keep their hue and drop to this brightness (same value the
-- Breakable component uses). Lower = darker.
local BUILDING_DARKEN_VALUE = 0.35
-- SUPPORT parts: any Destructable part whose name starts with this (Support,
-- Support1, ...) holds the building up. Breaking one collapses every other
-- breakable part of that building in the SAME frame -- the whole pillar
-- goes at once instead of leaving its top floating. Non-support parts
-- break alone. Authored per prefab: name the bottom pieces.
local BUILDING_SUPPORT_PREFIX = "Support"
local AURA_DELAY = 1
-- Grace between an aura being CAST and its first swing. The aura's rig
-- (Susanoo's armour) streams in and plays its own activation beat, and an
-- attack that lands before it is on screen reads as damage from nowhere.
-- Only the FIRST swing waits: attackInterval owns the cadence after it.
-- It matters because holding attack THROUGH the cast is a supported (and
-- good) way to open with an aura — the swing fires the instant the
-- attribute flips, which is exactly when the rig is least ready.
local AURA_ACTIVATION_DELAY = 2
-- Studs a client-placed hitbox may land PAST the spell's authored reach
-- (range + travel + half the hitbox). Covers the caster moving between
-- the cast and the request, and latency. See _isHitboxPlacementValid.
local HITBOX_PLACEMENT_SLACK_STUDS = 12
-- Sweep spells (Hollow Purple) step a hitbox along their travel line. The
-- authored stepDistance (1 stud over 100) meant ~100 spatial queries per
-- cast; the step is raised so one cast issues at most this many, but never
-- past the hitbox radius, so nothing can slip between two steps.
local SWEEP_MAX_QUERIES = 25

local vfxServer = script.VFXServer
-- Spells whose effect the SERVER runs (2026-11-07 prototypes: Shadow Clone
-- Barrage's clones). One module per
-- spell, named like the VFXController module (spaces removed), called as
-- module(VFXService, player, cframe) once a cast is committed.
local serverCasts = script:WaitForChild("ServerCasts")

local VFXService = {
	Name = "VFXService",
	-- [userId] = committed casts since the last free one (Korblox Mage
	-- Staff); the castsPerFree-th is free.
	_spellCastCounts = {} :: { [number]: number },
	Dependencies = {
		IgnoreListService,
		PlayerEventService,
		CameraShakeService,
		ArcaneService,
		ArcaneLoadoutService,
		InvulnerabilityService,
	} :: { any },
}

--[ Imports ]--

--[ Constants ]--

--[ Properties ]--

-- [userId][vfxName] = the Models this cast already hit (dedupe), plus a
-- `hitboxCount` for multi-hitbox spells. WEAK-keyed on the Model: a dead
-- mob is not pinned in memory until the same player's next cast of the
-- same spell happens to reset the table.
type DetectedParts = { [Model]: boolean, hitboxCount: number? }
local DETECTED_PARTS_WEAK_KEYS = { __mode = "k" }
local function newDetectedParts(): DetectedParts
	return setmetatable({}, DETECTED_PARTS_WEAK_KEYS) :: any
end
VFXService._playerDetectedPartsRegistry = {} :: { [number]: { [string]: DetectedParts } }
VFXService._vfxReplicationQueue = {}
-- Per player, bumped per accepted cast. The end-of-duration timer clears
-- ArcaneEnabled / restores the weapon only while its serial is the latest:
-- an earlier cast's timer used to clear the flag a later cast had set
-- (Fire Blast into Wind Bomb), and the false replicated over the client's
-- true and unlocked dodging mid-cast.
VFXService._castSerials = {} :: { [number]: number }
VFXService._vfxAuraRegistry = {}
VFXService._vfxAttackRegistry = {}

-- Live Arcane Sigil zones -- { position: Vector3, expiresAt: number }.
-- Every cast APPENDS (sigils stack on the floor; the BUFF doesn't --
-- IsInSigilZone is boolean). Expired entries are pruned lazily on
-- every read/write.
VFXService._activeSigils = {}
VFXService._vfxRegistry = {}
VFXService._serverCastRegistry = {} :: { [string]: (any, Player, CFrame) -> () }

VFXService.OnBuildingBroken = Signal.new()

-- The hitboxes that are RELIC damage, not a cast (2026-10-29: "relic
-- damage affects every breakable"). Their hits land on EVERY Breakable --
-- barricades and props too, not only loot -- as one weapon-equivalent hit
-- each, never the instant break a spell's is.
local RELIC_HITBOXES: { [string]: boolean } = {
	[ArcaneNames["Ghost Dragon"]] = true,
	[ArcaneNames["Fireworks Explosion"]] = true,
	[ArcaneNames["Pumpkin Explosion"]] = true,
	[ArcaneNames["Big Pumpkin Explosion"]] = true,
	[ArcaneNames["Fuse Bomb Explosion"]] = true,
}
-- The takedown BOMBS among them hit a Breakable as a SPELL does
-- (2026-11-10): a crate / barricade / prop breaks outright and a loot
-- breakable takes its ArcaneHits, where one weapon-equivalent hit only
-- dented them. Buildings (Destructables) stay out of reach
-- (canBreakBuildings false).
local BOMB_HITBOXES: { [string]: boolean } = {
	[ArcaneNames["Pumpkin Explosion"]] = true,
	[ArcaneNames["Big Pumpkin Explosion"]] = true,
	[ArcaneNames["Fuse Bomb Explosion"]] = true,
}

--[ Private Functions ]--

-- A real spell's hit on one mob: the damage, then the spell-hit gimmicks
-- (RelicGimmickService).
-- `impactAt` (2026-12-04): where the SPELL landed, for the gimmicks that
-- go down on the spot (the Frost Zone). nil = the hit's own CFrame, which
-- for every hitbox and sweep is the blast's centre or the projectile's
-- point; false = this hit is not the spell's impact (the Water Dragon
-- sweeping past a mob on its way to the explosion), so nothing settles here.
function VFXService._spellHit(
	_self: typeof(VFXService),
	model: Model,
	cframe: CFrame,
	activePlayer: Player,
	vfxName: string,
	arcaneIndexData: { [any]: any },
	impactAt: (Vector3 | false)?
)
	-- Where the mob stood, read BEFORE the damage (2026-11-28): a hit that
	-- kills takes the body away, and the gimmicks that land on the spot
	-- (the Frost Zone, the hailstorm) then had nowhere to go.
	local hitAt = model:GetPivot().Position
	onHitboxDamage(model, cframe, activePlayer, arcaneIndexData, true, false)
	local gimmicks = Blitz.OptionalService("RelicGimmickService")
	if gimmicks then
		local impact: Vector3 | false = if impactAt == nil then cframe.Position else impactAt
		gimmicks:OnSpellHit(activePlayer, vfxName, model, hitAt, impact)
	end
end

local function shouldResetHitRegistry(vfxName: string): boolean
	return vfxName == ArcaneNames["Pumpkin Explosion"]
		or vfxName == ArcaneNames["Big Pumpkin Explosion"]
		-- Was missing: without the reset a mob grazed by one Fuse Bomb was
		-- immune to every later one for the session.
		or vfxName == ArcaneNames["Fuse Bomb Explosion"]
		or vfxName == ArcaneNames["Fireworks Explosion"]
		or vfxName == ArcaneNames["Ghost Dragon"]
		or vfxName == ArcaneNames["Susanoo Armor"]
		or vfxName == ArcaneNames["Domain Expansion"]
end

function VFXService._checkVFXOwned(_self: typeof(VFXService), player: Player, vfxName: string): boolean
	local loadout = ArcaneLoadoutService:GetArcaneLoadout(player)

	if not loadout then
		print("[VFXService] No arcane loadout found for player:", player.Name)
		return false
	end

	local vfxOwned = false

	for _, arcaneData in loadout do
		if arcaneData and arcaneData.name == vfxName then
			vfxOwned = true
			break
		end
	end

	if not vfxOwned then
		print("[VFXService] Player does not own the arcane for this VFX:", player.Name, vfxName)
		return false
	end

	return true
end

function VFXService._toggleWeaponTransparency(_self: typeof(VFXService), player: Player, transparency: number)
	local character = player.Character
	if not character then
		return
	end
	local equippedWeapon = character:GetAttribute(Attributes.EquippedWeapon)
	local toggle = transparency == 0
	local weaponModel = nil

	for _, weapon in pairs(character:GetChildren()) do
		-- Weapons are plain Models now (converted from Accessory). Match by
		-- the Weapon tag + name; skip the Sheathed back-copy so we only
		-- toggle the in-hand weapon.
		if weapon:IsA("Model") and weapon:HasTag("Weapon") and weapon.Name == equippedWeapon then
			if weapon:HasTag("Sheathed") then
				continue
			end

			weaponModel = weapon
			break
		end
	end

	if weaponModel then
		toggleWeaponSheath(weaponModel, character, toggle)
	end
end

--[ Public Functions ]--

function VFXService.AuraAttack(self: typeof(VFXService), player: Player)
	if not self._vfxAuraRegistry[player] then
		return warn("[VFXService] No active aura VFX found for player:", player.Name)
	end

	-- Still arriving (AURA_ACTIVATION_DELAY). Checked before the cadence
	-- gate and WITHOUT stamping lastAttacked, so the wait costs the player
	-- nothing: the first swing lands the moment the grace is up.
	local readyAt = self._vfxAuraRegistry[player].readyAt
	if readyAt and GameClock.Now() < readyAt then
		return
	end

	if GameClock.Now() - self._vfxAuraRegistry[player].lastAttacked < self._vfxAuraRegistry[player].attackInterval then
		return
	end

	self._vfxAuraRegistry[player].lastAttacked = GameClock.Now()

	self._vfxAuraRegistry[player].attack()
end

function VFXService.RegisterHitbox(
	self: typeof(VFXService),
	activePlayer: Player,
	cframe: CFrame,
	radius: number,
	overlapParams: OverlapParams,
	targetTag: string,
	hitCallback: (Model) -> (),
	vfxName: string,
	canBreakBuildings: boolean
)
	local userId = activePlayer.UserId

	if not self._playerDetectedPartsRegistry[userId] then
		self._playerDetectedPartsRegistry[userId] = {}
	end

	if not self._playerDetectedPartsRegistry[userId][vfxName] then
		self._playerDetectedPartsRegistry[userId][vfxName] = newDetectedParts()
	end

	local detectedRegistry = self._playerDetectedPartsRegistry[userId][vfxName]
	local rootPart = getRoot.fromPlayer(activePlayer)

	local partsTable = nil
	local hitParts = workspace:GetPartBoundsInRadius(cframe.Position, radius, overlapParams)

	for i = 1, #hitParts do
		local part = hitParts[i]
		local model = part:FindFirstAncestorWhichIsA("Model")

		if not model then
			continue
		end

		if model:HasTag(targetTag) then
			local humanoid = model:FindFirstChildOfClass("Humanoid")

			if not humanoid then
				continue
			end

			if detectedRegistry[model] then
				continue
			end

			detectedRegistry[model] = true
			hitCallback(model)
		elseif
			(canBreakBuildings or RELIC_HITBOXES[vfxName] or model:GetAttribute(Attributes.ArcaneHits) ~= nil)
			and model:HasTag(TagList.Breakable)
		then
			-- Loot breakables (ArcaneHits set: veins, pots) take every
			-- spell, relic procs included -- mining them is the point.
			-- Arcane spells that opt in via ArcaneData.canBreakBuildings can
			-- instantly destroy Breakables (gates, barricades, props). Passive
			-- relic procs (Ghost Dragon, Fireworks, the Pumpkin and Fuse
			-- Bomb blasts) set this to false; RELIC_HITBOXES lands them as one
			-- weapon hit instead of an instant break (Big Pumpkin has no
			-- ArcaneData row).
			-- Dedupe so a multi-part breakable only fires once per AOE.
			if detectedRegistry[model] then
				continue
			end
			detectedRegistry[model] = true

			local breakable = Breakable:FromInstance(model)

			if breakable then
				-- (isMagic, isMelee, origin, player) -- see MeleeWeapon for the
				-- same slot fix. A relic hitbox lands one weapon-equivalent hit.
				if RELIC_HITBOXES[vfxName] and not BOMB_HITBOXES[vfxName] then
					breakable:Hit(false, true, cframe.Position, activePlayer)
				else
					breakable:Hit(true, false, cframe.Position, activePlayer)
				end
			end
		elseif canBreakBuildings and model:HasTag(TagList.Destructable) and part.Name ~= BUILDING_FLOOR_STRING then
			if not rootPart then
				continue
			end

			self:_breakBuildingPart(part, cframe.Position)

			partsTable = partsTable or {}
			partsTable[#partsTable + 1] = part

			-- A SUPPORT went: the rest of the building comes down with it
			-- (one client cue for the whole batch).
			if string.sub(part.Name, 1, #BUILDING_SUPPORT_PREFIX) == BUILDING_SUPPORT_PREFIX then
				self:_collapseBuilding(model, cframe.Position)
			end
		end
	end

	if partsTable then
		Arcane.BuildingsBroken.FireAll(partsTable)
	end
end

-- Breaks ONE Destructable part: darken, detach from its assembly, fling
-- outward from `origin`, fade out and clean up. The caller owns the client
-- OnBuildingBroken cue (batched for a hit, per piece for a collapse).
function VFXService._breakBuildingPart(self: typeof(VFXService), part: BasePart, origin: Vector3)
	self.OnBuildingBroken:Fire(part)

	local hue, saturation = part.Color:ToHSV()
	part.Color = Color3.fromHSV(hue, saturation, BUILDING_DARKEN_VALUE)

	-- Its OWN assembly first. A part welded to still-anchored siblings
	-- is part of an anchored assembly and ignores the impulse; once the
	-- last sibling unanchors, the whole welded pillar took ONE impulse
	-- with the whole assembly's mass -- order-dependent, which is why
	-- pieces sometimes drifted and sometimes blasted.
	for _, joint in part:GetJoints() do
		joint:Destroy()
	end

	part.Parent = workspace.IgnoreInstances.ArcaneSpells
	part.Anchored = false

	local pathfindingModifier = Instance.new("PathfindingModifier")
	pathfindingModifier.PassThrough = true
	pathfindingModifier.Parent = part

	-- Outward from the HIT POINT through the part (not toward the
	-- caster: a self-centred spell put the hit point ON the caster and
	-- that direction degenerated), lifted by the fixed kick.
	local radial = part.Position - origin
	radial = Vector3.new(radial.X, 0, radial.Z)
	if radial.Magnitude < 0.05 then
		local angle = math.random() * math.pi * 2
		radial = Vector3.new(math.cos(angle), 0, math.sin(angle))
	end
	local direction = (radial.Unit + Vector3.new(0, BUILDING_UPWARD_KICK, 0)).Unit
	local mass = part.AssemblyMass

	GameClock.ApplyImpulse(part, direction * mass * BUILDING_BREAK_SPEED)

	part:ApplyAngularImpulse(
		Vector3.new(
			math.random(-BUILDING_SPIN_RANGE, BUILDING_SPIN_RANGE),
			math.random(-BUILDING_SPIN_RANGE, BUILDING_SPIN_RANGE),
			math.random(-BUILDING_SPIN_RANGE, BUILDING_SPIN_RANGE)
		) * mass
	)

	GameClock.Delay(math.random(BROKEN_BUILDING_MIN_LIFETIME, BROKEN_BUILDING_MAX_LIFETIME), function()
		if not part.Parent then
			return
		end

		for _, child in part:GetChildren() do
			if child:IsA("ParticleEmitter") then
				child.Enabled = false
			elseif child:IsA("Texture") then
				GameClock.Tween(child, TweenInfo.new(1), { Transparency = 1 }):Play()
			end
		end

		GameClock.Tween(part, TweenInfo.new(1), { Transparency = 1 }):Play()
		GameClock.Debris(part, 1)
	end)
end

-- A support part broke: every remaining breakable part of `model` comes
-- down with it, all in this frame, each flung outward from `origin`, with
-- ONE client cue for the batch. Parts already broken have left the model,
-- so a second support going in the same hit just finds fewer pieces.
function VFXService._collapseBuilding(self: typeof(VFXService), model: Model, origin: Vector3)
	local remaining = {}
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("BasePart") and descendant.Name ~= BUILDING_FLOOR_STRING then
			table.insert(remaining, descendant)
		end
	end
	if #remaining == 0 then
		return
	end

	for _, piece in remaining do
		self:_breakBuildingPart(piece, origin)
	end
	Arcane.BuildingsBroken.FireAll(remaining)
end

function VFXService.CreateHitbox(
	self: typeof(VFXService),
	vfxName: string,
	activePlayer: Player,
	cframe: CFrame,
	targetTag: string,
	overlapParamsRef,
	callback: (Model) -> (),
	radius: number,
	skipCameraShake: boolean?
)
	local arcaneIndexData = ArcaneData[vfxName] or {}
	local character = activePlayer.Character

	if not character then
		warn("[VFXService] Character not found for player " .. activePlayer.Name)
		return
	end

	local rootPart = getRoot(character)
	if not rootPart then
		warn("[VFXService] HumanoidRootPart not found for player " .. activePlayer.Name)
		return
	end

	-- skipCameraShake: high-frequency callers (the sweep loop calls this
	-- per STEP) fire their own single cast shake instead — per-step
	-- re-triggers kept resetting the shake envelope and suppressed it.
	if arcaneIndexData.cameraShake and not skipCameraShake then
		-- Arcane spell explosions read as Medium — punchier than the Small
		-- default other radius emitters fall back to.
		CameraShakeService.OnGetBoundsInShakeRadius:Fire(character, cframe, radius, CameraShakePresets.Medium)
	end

	local canBreakBuildings = arcaneIndexData.canBreakBuildings or false

	if shouldResetHitRegistry(vfxName) then
		if not self._playerDetectedPartsRegistry[activePlayer.UserId] then
			self._playerDetectedPartsRegistry[activePlayer.UserId] = {}
		end

		self._playerDetectedPartsRegistry[activePlayer.UserId][vfxName] = newDetectedParts()
	end

	-- A fresh OverlapParams per call. The old shared instance had its filter
	-- list swapped by every caller, and the sweep / persistent loops yield
	-- between calls, so one cast could query with another's exclusions.
	-- The collision group is what keeps mob RaycastHitbox parts out (see
	-- IgnoreListService) now that they are no longer in the ignore list.
	local overlapParams = OverlapParams.new()
	overlapParams.FilterType = Enum.RaycastFilterType.Exclude
	overlapParams.FilterDescendantsInstances = overlapParamsRef
	overlapParams.CollisionGroup = IgnoreListService.WeaponQueryCollisionGroup

	self:RegisterHitbox(activePlayer, cframe, radius, overlapParams, targetTag, callback, vfxName, canBreakBuildings)
end

function VFXService._onAuraAttackStart(self: typeof(VFXService), player: Player)
	-- The loop below ENDS on its own when Susanoo drops, leaving a dead
	-- thread in the registry. Only a LIVE thread means "already attacking";
	-- a dead one is swept so the next start (a fresh cast under a held
	-- button) is not refused.
	local existing = self._vfxAttackRegistry[player]
	if existing then
		if coroutine.status(existing) ~= "dead" then
			return
		end
		self._vfxAttackRegistry[player] = nil
	end

	self._vfxAttackRegistry[player] = task.spawn(function()
		while player.Parent and player.Character and player.Character:GetAttribute(Attributes.SusanooEnabled) do
			self:AuraAttack(player)
			GameClock.Wait(AURA_DELAY)
		end
	end)
end

function VFXService._onAuraAttackStop(self: typeof(VFXService), player: Player)
	if self._vfxAttackRegistry[player] then
		task.cancel(self._vfxAttackRegistry[player])
		self._vfxAttackRegistry[player] = nil
	end
end

-- Mystical Staff of Cyan -- sigil placement. Ground point = a downward
-- ray against the MAP geometry only (Include filter, same convention as
-- EncounterService's chest floor snap), so mobs, spell debris, and the
-- caster can't become the "floor". No hit (mid-jump over the void) =
-- no sigil, cast otherwise unaffected.
function VFXService._spawnArcaneSigil(self: typeof(VFXService), player: Player)
	local hrp = getRoot.fromPlayer(player)
	if not hrp then
		return
	end

	local floorPosition = snapToGround(hrp.Position, { maxDistance = MYSTICAL_SIGIL_GROUND_RAY_STUDS, mapOnly = true })
	if not floorPosition then
		return
	end

	local template = ReplicatedStorage.GameAssets.VFX:FindFirstChild("ArcaneSigil")
	local model = template and template:FindFirstChild("Model")
	if not model then
		warn("[VFXService] ArcaneSigil model missing from GameAssets.VFX.ArcaneSigil")
		return
	end

	local sigil = model:Clone()
	if sigil:IsA("Model") then
		sigil:ScaleTo(sigil:GetScale() * MYSTICAL_SIGIL_SCALE)
	end
	local beams: { Beam } = {}
	local beamSequences: { [Beam]: NumberSequence } = {}
	local mainAttachment: Attachment? = nil
	for _, descendant in sigil:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.Anchored = true
			descendant.CanCollide = false
			descendant.CanQuery = false
		elseif descendant:IsA("ParticleEmitter") then
			descendant.Rate = MYSTICAL_SIGIL_PARTICLE_RATE
			descendant.Lifetime = NumberRange.new(MYSTICAL_SIGIL_PARTICLE_LIFETIME)
		elseif descendant:IsA("Beam") then
			table.insert(beams, descendant)
			beamSequences[descendant] = descendant.Transparency
			descendant.Transparency = NumberSequence.new(1)
		elseif descendant:IsA("Attachment") and descendant.Name == "Main" then
			mainAttachment = descendant
		end
	end
	-- Pivot so the floor emitters' attachment sits just above the floor
	-- (the attachment's offset is in the model's scaled space).
	local lift = MYSTICAL_SIGIL_FLOOR_LIFT
	if mainAttachment then
		lift -= mainAttachment.Position.Y
	end
	sigil:PivotTo(CFrame.new(floorPosition + Vector3.new(0, lift, 0)))
	sigil.Parent = workspace.IgnoreInstances.ArcaneSpells

	-- Ramps a beam's transparency between 1 (invisible) and its authored
	-- sequence: Beam.Transparency is a NumberSequence, which TweenService
	-- cannot drive, so step it by hand.
	local function rampBeams(toVisible: boolean, seconds: number)
		local startedAt = GameClock.Now()
		while sigil.Parent do
			local alpha = math.clamp((GameClock.Now() - startedAt) / seconds, 0, 1)
			local eased = alpha * alpha * (3 - 2 * alpha)
			local visibility = if toVisible then eased else 1 - eased
			for _, beam in beams do
				local authored = beamSequences[beam]
				local keypoints = {}
				for _, keypoint in authored.Keypoints do
					table.insert(
						keypoints,
						NumberSequenceKeypoint.new(
							keypoint.Time,
							1 - (1 - keypoint.Value) * visibility,
							keypoint.Envelope
						)
					)
				end
				beam.Transparency = NumberSequence.new(keypoints)
			end
			if alpha >= 1 then
				break
			end
			GameClock.Wait(0)
		end
	end

	-- Smooth lifecycle. Burst 1 particle from every emitter AFTER
	-- parenting (:Emit on an unparented emitter silently discards -- the
	-- parent-then-Emit rule) so the ring reads the instant it lands
	-- instead of waiting on emitter Rate, and ramp the beams in. At the
	-- buff end, ramp the beams out and DISABLE the emitters rather than
	-- destroying -- live particles fade out through their own curves --
	-- then the model dies once they've cleared.
	for _, descendant in sigil:GetDescendants() do
		if descendant:IsA("ParticleEmitter") then
			descendant:Emit(1)
		end
	end
	task.spawn(rampBeams, true, MYSTICAL_SIGIL_BEAM_FADE_IN)
	GameClock.Delay(MYSTICAL_SIGIL_DURATION - MYSTICAL_SIGIL_BEAM_FADE_OUT, function()
		if sigil.Parent then
			rampBeams(false, MYSTICAL_SIGIL_BEAM_FADE_OUT)
		end
	end)
	GameClock.Delay(MYSTICAL_SIGIL_DURATION, function()
		if not sigil.Parent then
			return
		end
		for _, descendant in sigil:GetDescendants() do
			if descendant:IsA("ParticleEmitter") or descendant:IsA("Beam") then
				descendant.Enabled = false
			end
		end
	end)
	GameClock.Debris(sigil, MYSTICAL_SIGIL_DURATION + MYSTICAL_SIGIL_FADE_SECONDS)

	self:_pruneExpiredSigils()
	table.insert(self._activeSigils, {
		position = floorPosition,
		expiresAt = GameClock.Now() + MYSTICAL_SIGIL_DURATION,
	})
end

function VFXService._pruneExpiredSigils(self: typeof(VFXService))
	local now = GameClock.Now()
	for i = #self._activeSigils, 1, -1 do
		if now >= self._activeSigils[i].expiresAt then
			table.remove(self._activeSigils, i)
		end
	end
end

-- True when `position` is inside ANY live sigil circle. XZ distance
-- only -- height is ignored so a jumping attacker doesn't drop the
-- buff. One true is all MysticalSigil.lua needs; overlaps don't stack.
function VFXService.IsInSigilZone(self: typeof(VFXService), position: Vector3): boolean
	self:_pruneExpiredSigils()
	for _, sigil in self._activeSigils do
		local dx = position.X - sigil.position.X
		local dz = position.Z - sigil.position.Z
		if (dx * dx + dz * dz) <= (MYSTICAL_SIGIL_RADIUS * MYSTICAL_SIGIL_RADIUS) then
			return true
		end
	end
	return false
end

function VFXService._onCastRequested(self: typeof(VFXService), player: Player, vfxName: string, cframe: CFrame)
	if not self:_checkVFXOwned(player, vfxName) then
		return warn("[VFXService] Player attempted to cast unowned arcane:", player)
	end

	-- Mana cost multipliers. MUST mirror the client's
	-- ArcaneController:GetEffectiveManaCost -- that helper drives both the
	-- cast precheck and the toolbar grey-out, and a drift here means the
	-- UI lies about affordability:
	local manaCostMultiplier = 1
	--   (Wizard Orb's Frostburst discount left when the relic came back as
	--   plain +20% Arcane Damage, 2026-11-30.)
	--   * Mana Cost Reduction gear lines (BonusStatData), stamped as the
	--     replicated ManaCostReductionPercent attribute by PlayerStatsService.
	manaCostMultiplier *= 1 - ((player:GetAttribute("ManaCostReductionPercent") :: number?) or 0)

	local effectiveManaCost = ArcaneData[vfxName].manaCost * manaCostMultiplier

	-- Korblox Mage Staff: the owner's every castsPerFree-th cast costs
	-- nothing (_isNextCastFree; committed below) and has half the cooldown.
	local freeCast = self:_isNextCastFree(player)
	if freeCast then
		effectiveManaCost = 0
	end
	-- Studio test sessions cast for free (2026-12-07; mirrored in
	-- ArcaneController:GetEffectiveManaCost).
	if RunService:IsStudio() then
		effectiveManaCost = 0
	end

	local arcaneData = ArcaneService:GetPlayerArcaneData(player)
	if not arcaneData or arcaneData.mana - effectiveManaCost < 0 then
		warn("[VFXService] Player attempted to cast arcane without enough mana:", player)
		return
	end

	if ArcaneService:GetPlayerArcaneLastUsed(player, vfxName) == nil then
		ArcaneService:SetPlayerArcaneLastUsed(player, vfxName, 0)
	end

	if
		GameClock.Now() - ArcaneService:GetPlayerArcaneLastUsed(player, vfxName)
		< ArcaneService:GetPlayerArcaneCooldown(player, vfxName)
	then
		warn("[VFXService] Player attempted to cast arcane before cooldown was up:", player)

		return
	end

	-- Cooldown reduction: the Mana runes' CDR, stamped as the replicated
	-- CooldownReductionPercent attribute by PlayerStatsService (Abyss
	-- doubling included). MUST mirror the client chain in ArcaneController.
	local cooldownMultiplier = 1 - ((player:GetAttribute("CooldownReductionPercent") :: number?) or 0)

	local newCooldown = ArcaneData[vfxName].cooldown * cooldownMultiplier

	-- Never below the spell's own run time (an aura's lifetime, else its
	-- duration), unless the authored cooldown itself is shorter (a debug 0;
	-- 2026-11-09: clamp threw with min > max).
	local baseCooldown = ArcaneData[vfxName].cooldown
	local floor = if ArcaneData[vfxName].isAura then ArcaneData[vfxName].lifetime else ArcaneData[vfxName].duration
	newCooldown = math.clamp(newCooldown, math.min(floor or 0, baseCooldown), baseCooldown)

	-- Korblox Mage Staff's free cast has half the cooldown (no cooldown
	-- until 2026-12-26; data.freeCooldownMultiplier, mirrored in
	-- ArcaneController).
	if freeCast then
		local staff = RelicData[RelicNames["Korblox Mage Staff"]] :: any
		newCooldown *= (staff and staff.data and staff.data.freeCooldownMultiplier) or 0.5
	end
	-- Studio test sessions have no cooldowns (2026-12-09; mirrored in
	-- ArcaneController). The cast lock still holds for the cast itself.
	if RunService:IsStudio() then
		newCooldown = 0
	end

	-- Re-read: the cooldown checks above may have yielded.
	local latest = ArcaneService:GetPlayerArcaneData(player) or arcaneData
	ArcaneService:SetPlayerArcaneData(player, latest.mana - effectiveManaCost, latest.maxMana)
	ArcaneService:SetPlayerArcaneLastUsed(player, vfxName, GameClock.Now())

	ArcaneService:SetPlayerArcaneCooldown(player, vfxName, newCooldown)
	self:_commitCast(player, freeCast)

	-- Mystical Staff of Cyan: the cast is COMMITTED (mana paid, cooldown
	-- stamped), so drop a sigil at the caster's feet. Equipped casts
	-- only -- relic arcane never reaches this remote, same rule as the
	-- aura procs above. Placed here, not in the proc block, so a cast
	-- rejected for mana/cooldown can't paint the floor.
	if getRelicService():GetSpecificRelicRegistry(player, RelicNames["Mystical Staff of Cyan"]) > 0 then
		self:_spawnArcaneSigil(player)
	end

	-- Robloxian Battle Shield (Barrier + Stonebound) and Spartan Sword and
	-- Shield (Stonebound): "using an Arcane ability", so a committed cast
	-- only. These sat above the mana / cooldown checks until 2026-10-30,
	-- where a refused cast still paid out.
	getShieldService():TryRobloxionShield(player)

	-- The gimmick epics that trigger on a committed cast (Frost Wyrm, the
	-- Frost Field's arming, ...).
	local gimmicks = Blitz.OptionalService("RelicGimmickService")
	if gimmicks then
		gimmicks:OnSpellCast(player, vfxName, cframe, effectiveManaCost)
	end
	-- Korblox Mage Staff's unlock feat: committed casts (2026-11-06).
	local unlocks = Blitz.OptionalService("RelicUnlockService")
	if unlocks then
		unlocks:AddFeat(player, "SpellsCast")
	end

	if self._vfxReplicationQueue[player.UserId] == nil then
		self._vfxReplicationQueue[player.UserId] = {}
	end

	self._vfxReplicationQueue[player.UserId][vfxName] = true

	local duration = ArcaneData[vfxName] and ArcaneData[vfxName].duration or 1

	-- The caster's character. A cast this far in (mana paid, cooldown
	-- stamped) has one; the attribute writes below always indexed it
	-- directly, so a nil here throws exactly as it did before.
	local character = player.Character :: Model

	character:SetAttribute(Attributes.ArcaneEnabled, true)
	local castSerial = (self._castSerials[player.UserId] or 0) + 1
	self._castSerials[player.UserId] = castSerial

	-- CAST CUTSCENE i-frames. A spell with `cutscene` in ArcaneData holds
	-- the caster in a cinematic beat on their client (bars, no control);
	-- taking hits through it would be unfair and unseen. Server-owned,
	-- because the client's CutscenePlaying attribute never replicates.
	-- No highlight: the spell's own presentation is the feedback. The
	-- duration mirrors the client's beat (CutsceneController's default
	-- when the entry sets none).
	-- Any arcane with an enabled cutscene index -- bars-only beat OR camera
	-- path -- makes its caster untouchable for the whole thing. A cast you
	-- cannot move or dodge out of must not be one you can die during.
	local cutscene = ArcaneData[vfxName].cutscene
	if cutscene and cutscene.enabled == true and InvulnerabilityService then
		local window = (cutscene.duration or DEFAULT_ARCANE_CUTSCENE_SECONDS)
			+ ARCANE_CUTSCENE_INVULNERABLE_GRACE_SECONDS
		InvulnerabilityService:ApplyTo(character, window, "Cutscene")
	end

	self:_toggleWeaponTransparency(player, 1)

	local arcaneIndexData = ArcaneData[vfxName]
	local activePlayer = player

	if arcaneIndexData.superArmorDuration and arcaneIndexData.superArmorDuration > 0 then
		character:SetAttribute(Attributes.SuperArmor, true)

		GameClock.Delay(arcaneIndexData.superArmorDuration, function()
			if activePlayer.Character then
				activePlayer.Character:SetAttribute(Attributes.SuperArmor, false)
			end
		end)
	end

	-- The weapon stays hidden through the cast AND any cutscene it plays
	-- (2026-11-09; the cast's `duration` alone before, so Susanoo's weapon
	-- came back 2.25 s into a 9 s cutscene).
	-- A spell whose pose outlasts its `duration` names how long
	-- (weaponHiddenSeconds, Water Dragon's seal, 2026-12-08).
	local weaponHiddenSeconds = math.max(duration, tonumber(arcaneIndexData.weaponHiddenSeconds) or 0)
	if cutscene and cutscene.enabled == true then
		weaponHiddenSeconds = math.max(duration, cutscene.duration or DEFAULT_ARCANE_CUTSCENE_SECONDS)
	end

	GameClock.Delay(duration, function()
		if self._castSerials[activePlayer.UserId] ~= castSerial then
			return
		end
		if activePlayer.Character then
			if weaponHiddenSeconds <= duration then
				self:_toggleWeaponTransparency(activePlayer, 0)
			end

			activePlayer.Character:SetAttribute(Attributes.ArcaneEnabled, false)
		end
	end)
	if weaponHiddenSeconds > duration then
		GameClock.Delay(weaponHiddenSeconds, function()
			if self._castSerials[activePlayer.UserId] ~= castSerial then
				return
			end
			if activePlayer.Character then
				self:_toggleWeaponTransparency(activePlayer, 0)
			end
		end)
	end

	local modifiedVfxName = vfxName:gsub(" ", "")

	if vfxName == ArcaneNames["Domain Expansion"] then
		character:SetAttribute(Attributes.DomainExpansionActive, true)
		self:_runDomainSanctuary(activePlayer, character, ArcaneData[vfxName])
	end

	if vfxServer:FindFirstChild(modifiedVfxName) then
		local vfxAttack = self._vfxRegistry[modifiedVfxName](activePlayer)

		self._vfxAuraRegistry[activePlayer] = {
			name = vfxName,
			attack = vfxAttack,
			lastAttacked = 0,
			attackInterval = ArcaneData[vfxName].attackInterval,
			-- The rig gets AURA_ACTIVATION_DELAY to arrive before it can swing,
			-- or 1.5 s after a late rise (`appearSeconds`, Susanoo's 6 s).
			readyAt = GameClock.Now() + math.max(AURA_ACTIVATION_DELAY, (ArcaneData[vfxName].appearSeconds or 0) + 1.5),
		}
	end

	local casterRoot = getRoot(character)
	if not casterRoot then
		return
	end
	if (cframe.Position - casterRoot.Position).Magnitude > 10 then
		warn("[VFXService] Player attempted to cast arcane too far from their character:", player)
		cframe = casterRoot.CFrame
	end

	local serverCast = self._serverCastRegistry[modifiedVfxName]
	if serverCast then
		task.spawn(serverCast, self, activePlayer, cframe)
	end

	-- EVERYONE, caster included. The caster's VFXController already ran the
	-- effect module locally at cast time and skips it here, but other
	-- listeners on this event (the cast dialogue strip) still need the
	-- caster's own cast to arrive.
	Arcane.CastReplicated.FireAll({ Caster = activePlayer, ArcaneName = vfxName, CFrame = cframe })
end

-- A hitbox request carries the CFrame the CLIENT chose. The cast itself is
-- held within 10 studs of the caster (_onCastRequested) but nothing
-- bounded where its hitboxes then landed, so a tampered client could
-- detonate any owned spell anywhere in the room. The bound is the spell's
-- own data, measured from the caster's root NOW: `range` (how far it
-- reaches), `travelDistance` when `includeTravel` (Fire Blast's projectile
-- flies that far before it asks; a SWEEP's origin must not, it travels
-- from there on the server), half the hitbox, and the slack above.
function VFXService._isHitboxPlacementValid(
	_self: typeof(VFXService),
	player: Player,
	vfxName: string,
	cframe: CFrame,
	includeTravel: boolean
): boolean
	local root = getRoot.fromPlayer(player)
	if not root then
		return false
	end
	local arcaneIndexData = ArcaneData[vfxName] or {}
	local hitboxSize: Vector3 = arcaneIndexData.hitboxSize or Vector3.zero
	local allowed = (arcaneIndexData.range or 0)
		+ (if includeTravel then (arcaneIndexData.travelDistance or 0) else 0)
		+ hitboxSize.Magnitude / 2
		+ HITBOX_PLACEMENT_SLACK_STUDS
	local distance = (cframe.Position - root.Position).Magnitude
	if distance > allowed then
		warn(
			("[VFXService] %s placed a %s hitbox %.0f studs from their character (limit %.0f); dropped"):format(
				player.Name,
				vfxName,
				distance,
				allowed
			)
		)
		return false
	end
	return true
end

function VFXService._onHitboxRequested(
	self: typeof(VFXService),
	player: Player,
	activePlayer: Player,
	vfxName: string,
	cframe: CFrame
)
	if
		not self:_checkVFXOwned(activePlayer, vfxName)
		or self._vfxReplicationQueue[activePlayer.UserId] == nil
		or self._vfxReplicationQueue[activePlayer.UserId][vfxName] == nil
		or self._vfxReplicationQueue[activePlayer.UserId][vfxName] == false
	then
		return
	end

	-- Ensure that only the active player can trigger hitbox effects for their VFX
	if player ~= activePlayer then
		return
	end
	if not self:_isHitboxPlacementValid(player, vfxName, cframe, true) then
		return
	end

	local arcaneIndexData = ArcaneData[vfxName] or {}

	self._playerDetectedPartsRegistry[activePlayer.UserId][vfxName] = newDetectedParts()

	if arcaneIndexData.hitboxCount and arcaneIndexData.hitboxCount > 1 then
		local detected = self._playerDetectedPartsRegistry[activePlayer.UserId][vfxName]
		detected.hitboxCount = (detected.hitboxCount or 0) + 1
	end

	self:CreateHitbox(
		vfxName,
		activePlayer,
		cframe,
		if (activePlayer :: Player?) == nil then TagList.Player else TagList.Zombie,
		IgnoreListService:GetWeaponIgnoreList(),
		function(model: Model)
			self:_spellHit(model, cframe, activePlayer, vfxName, arcaneIndexData)
		end,
		arcaneIndexData.hitboxSize.X
	)

	if arcaneIndexData.hitboxCount and arcaneIndexData.hitboxCount > 1 then
		if
			self._playerDetectedPartsRegistry[activePlayer.UserId][vfxName].hitboxCount == arcaneIndexData.hitboxCount
		then
			self._vfxReplicationQueue[player.UserId][vfxName] = false
		end
	else
		self._vfxReplicationQueue[player.UserId][vfxName] = false
	end
end

function VFXService._onSweepHitboxRequested(
	self: typeof(VFXService),
	player: Player,
	activePlayer: Player,
	vfxName: string,
	cframe: CFrame
)
	if
		not self:_checkVFXOwned(activePlayer, vfxName)
		or self._vfxReplicationQueue[activePlayer.UserId] == nil
		or self._vfxReplicationQueue[activePlayer.UserId][vfxName] ~= true
	then
		return
	end

	if player ~= activePlayer then
		return
	end
	if not self:_isHitboxPlacementValid(player, vfxName, cframe, false) then
		return
	end
	-- Spent NOW, not when the sweep ends: while the flag stayed true for
	-- the length of the sweep, a second request in that window ran a
	-- second sweep off the same cast.
	self._vfxReplicationQueue[player.UserId][vfxName] = false

	local arcaneIndexData = ArcaneData[vfxName] or {}

	local overlapIgnoreList = IgnoreListService:GetWeaponIgnoreList()

	local direction = cframe.LookVector

	-- reset registry for this cast
	if not self._playerDetectedPartsRegistry[activePlayer.UserId] then
		self._playerDetectedPartsRegistry[activePlayer.UserId] = {}
	end

	self._playerDetectedPartsRegistry[activePlayer.UserId][vfxName] = newDetectedParts()

	local authoredStep = arcaneIndexData.stepDistance
	local travelDistance = arcaneIndexData.travelDistance
	local hitboxRadius = arcaneIndexData.hitboxSize.X
	-- At most SWEEP_MAX_QUERIES steps over the travel line (the loop below
	-- is inclusive of both ends), never coarser than the hitbox radius.
	local stepDistance = math.max(authoredStep, math.min(hitboxRadius, travelDistance / (SWEEP_MAX_QUERIES - 1)))
	-- BY THE CLOCK (2026-11-30): the damage front is authoredStep * 60 studs
	-- a second of game time down the line, the speed the client's orb flies
	-- (VFXController/HollowPurple, on the same clock). It waited a count of
	-- Heartbeats per step before: right only at a steady 60 Hz, slower on a
	-- busy server, and blind to slow motion.
	local sweepSpeed = authoredStep * 60
	local sweepStarted = GameClock.Now()

	-- ONE cast shake up front (players around the launch point feel it the
	-- moment the beam fires). The per-step CreateHitbox calls below skip
	-- theirs: ~100 steps × 0.01s re-triggered the shake every frame, which
	-- kept resetting its fade-in envelope so nothing was visible until the
	-- sweep ENDED — the "delayed shake" bug. Enemies damaged along the
	-- path still fire their own shake from onHitboxDamage.
	local character = activePlayer.Character
	if arcaneIndexData.cameraShake and character then
		CameraShakeService.OnGetBoundsInShakeRadius:Fire(
			character,
			cframe,
			arcaneIndexData.hitboxSize.X,
			CameraShakePresets.Medium
		)
	end

	for distance = 0, travelDistance, stepDistance do
		while (GameClock.Now() - sweepStarted) * sweepSpeed < distance do
			RunService.Heartbeat:Wait()
		end

		local stepCFrame = cframe + (direction * distance)

		self:CreateHitbox(vfxName, activePlayer, stepCFrame, TagList.Zombie, overlapIgnoreList, function(model: Model)
			self:_spellHit(model, stepCFrame, activePlayer, vfxName, arcaneIndexData)
		end, arcaneIndexData.hitboxSize.X, true)
	end
end

function VFXService._onPersistentHitboxRequested(
	self: typeof(VFXService),
	player: Player,
	activePlayer: Player,
	vfxName: string,
	cframe: CFrame
)
	if
		not self:_checkVFXOwned(activePlayer, vfxName)
		or self._vfxReplicationQueue[activePlayer.UserId] == nil
		or self._vfxReplicationQueue[activePlayer.UserId][vfxName] ~= true
	then
		return
	end

	if player ~= activePlayer then
		return
	end
	if not self:_isHitboxPlacementValid(player, vfxName, cframe, false) then
		return
	end
	-- Spent NOW. The flag used to stay true for the whole hitboxDuration
	-- (15 s for Domain Expansion) and every extra request inside that
	-- window started ANOTHER full damage loop off the one cast.
	self._vfxReplicationQueue[player.UserId][vfxName] = false

	local arcaneIndexData = ArcaneData[vfxName] or {}

	-- reset registry for this cast
	if not self._playerDetectedPartsRegistry[activePlayer.UserId] then
		self._playerDetectedPartsRegistry[activePlayer.UserId] = {}
	end

	self._playerDetectedPartsRegistry[activePlayer.UserId][vfxName] = newDetectedParts()

	local hitboxDuration = arcaneIndexData.hitboxDuration
	local elapsed = 0

	task.spawn(function()
		while elapsed < hitboxDuration do
			-- Caster gone (left, or a fresh character) or dead: nothing to
			-- deal damage for, so the domain stops instead of ticking out
			-- the full duration against a missing character.
			local casterCharacter = player.Character
			local casterHumanoid = casterCharacter and casterCharacter:FindFirstChildOfClass("Humanoid")
			if
				not casterCharacter
				or not casterHumanoid
				or casterHumanoid.Health <= 0
				or casterCharacter:GetAttribute(Attributes.Death) == true
			then
				break
			end

			self:CreateHitbox(
				vfxName,
				activePlayer,
				cframe,
				TagList.Zombie,
				IgnoreListService:GetWeaponIgnoreList(),
				function(model: Model)
					self:_spellHit(model, cframe, activePlayer, vfxName, arcaneIndexData)
				end,
				arcaneIndexData.hitboxSize.X
			)

			GameClock.Wait(arcaneIndexData.hitboxIncrement)

			elapsed += arcaneIndexData.hitboxIncrement
		end

		if vfxName == ArcaneNames["Domain Expansion"] then
			local casterCharacter = player.Character
			if casterCharacter then
				casterCharacter:SetAttribute(Attributes.DomainExpansionActive, false)
			end
		end
	end)
end

-- SANCTUARY (2026-11-11): the caster is invulnerable, with the white
-- highlight (a "Sanctuary" window), while they stand inside their own domain
-- (the hitbox's radius about where they cast it), from the CAST (they
-- start inside it; it waited ~1.5 s for the shrine's first slash before)
-- until the domain stops slashing (DomainExpansionActive clears), at most
-- DOMAIN_SANCTUARY_MAX_SECONDS. Checked every
-- DOMAIN_SANCTUARY_CHECK_SECONDS; the window opens on entering and closes
-- on leaving or when the domain ends.
function VFXService._runDomainSanctuary(
	_self: typeof(VFXService),
	player: Player,
	character: Model,
	data: { [string]: any }
)
	local root = character:FindFirstChild("HumanoidRootPart")
	if not InvulnerabilityService or not root or not root:IsA("BasePart") then
		return
	end
	local center = root.Position
	local radius = data.hitboxSize.X
	local maxSeconds = (data.hitboxDuration or 0) + DOMAIN_SANCTUARY_MAX_EXTRA_SECONDS
	task.spawn(function()
		local handle: InvulnerabilityService.WindowHandle? = InvulnerabilityService:OpenWindow(character, "Sanctuary")
		local started = GameClock.Now()
		-- A beat before the first check of the flag: it is set this frame.
		GameClock.Wait(DOMAIN_SANCTUARY_CHECK_SECONDS)
		while GameClock.Now() - started < maxSeconds do
			local humanoid = character:FindFirstChildOfClass("Humanoid")
			if
				player.Character ~= character
				or not humanoid
				or humanoid.Health <= 0
				or character:GetAttribute(Attributes.DomainExpansionActive) ~= true
			then
				break
			end
			-- In at the radius, out only DOMAIN_SANCTUARY_EDGE_STUDS past it:
			-- standing on the edge never toggles it every check.
			local distance = (root.Position - center).Magnitude
			local inside = if handle then distance <= radius + DOMAIN_SANCTUARY_EDGE_STUDS else distance <= radius
			if inside and not handle then
				handle = InvulnerabilityService:OpenWindow(character, "Sanctuary")
			elseif not inside and handle then
				InvulnerabilityService:CloseWindow(handle)
				handle = nil
			end
			GameClock.Wait(DOMAIN_SANCTUARY_CHECK_SECONDS)
		end
		-- Held DOMAIN_SANCTUARY_HOLD_SECONDS past the domain's end (2026-11-11),
		-- not for a death or a fresh character.
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if handle and player.Character == character and humanoid and humanoid.Health > 0 then
			GameClock.Wait(DOMAIN_SANCTUARY_HOLD_SECONDS)
		end
		InvulnerabilityService:CloseWindow(handle)
	end)
end

--[ Initializers ]--

-- Korblox Mage Staff: true when the owner's next committed cast is the
-- free one (every data.castsPerFree-th).
function VFXService._isNextCastFree(self: typeof(VFXService), player: Player): boolean
	local relicService = getRelicService()
	if
		not relicService
		or (relicService:GetSpecificRelicRegistry(player, RelicNames["Korblox Mage Staff"]) or 0) <= 0
	then
		return false
	end
	local row = RelicData[RelicNames["Korblox Mage Staff"]]
	local castsPerFree = (row and row.data and row.data.castsPerFree) or 3
	return (self._spellCastCounts[player.UserId] or 0) % castsPerFree == castsPerFree - 1
end

-- Counts a committed cast (a free one restarts the count) and restamps
-- the client's preview attribute.
function VFXService._commitCast(self: typeof(VFXService), player: Player, wasFree: boolean)
	-- Counted only while the Staff is owned (audit 2026-11-28): casts made
	-- before picking it up used to count, so the first cast after could be
	-- the free one.
	local relicService = getRelicService()
	local ownsStaff = relicService ~= nil
		and (relicService:GetSpecificRelicRegistry(player, RelicNames["Korblox Mage Staff"]) or 0) > 0
	self._spellCastCounts[player.UserId] = if wasFree or not ownsStaff
		then 0
		else (self._spellCastCounts[player.UserId] or 0) + 1
	player:SetAttribute(NEXT_SPELL_FREE_ATTRIBUTE, self:_isNextCastFree(player))
end

function VFXService.Start(self: typeof(VFXService))
	game:GetService("Players").PlayerRemoving:Connect(function(player: Player)
		self._spellCastCounts[player.UserId] = nil
	end)
	-- Picking the staff up (or dropping it) changes whether the next cast
	-- is free: restamp so the toolbar's cost preview follows at once.
	task.defer(function()
		local relicService = getRelicService()
		if relicService and relicService.Signals and relicService.Signals.OnRelicsUpdated then
			relicService.Signals.OnRelicsUpdated:Connect(function(player: Player)
				player:SetAttribute(NEXT_SPELL_FREE_ATTRIBUTE, self:_isNextCastFree(player))
			end)
		end
	end)
	-- Arcane domain requests. Every one is attributed to the SENDER: the
	-- old methods took an explicit caster from the packet (with a TODO
	-- about exploiters naming someone else); now the caster is `player`.
	Arcane.CastRequested.On(function(player: Player, payload)
		self:_onCastRequested(player, payload.ArcaneName, payload.CFrame)
	end)
	Arcane.HitboxRequested.On(function(player: Player, payload)
		self:_onHitboxRequested(player, player, payload.ArcaneName, payload.CFrame)
	end)
	Arcane.SweepHitboxRequested.On(function(player: Player, payload)
		self:_onSweepHitboxRequested(player, player, payload.ArcaneName, payload.CFrame)
	end)
	Arcane.PersistentHitboxRequested.On(function(player: Player, payload)
		self:_onPersistentHitboxRequested(player, player, payload.ArcaneName, payload.CFrame)
	end)
	Arcane.AuraAttackStart.On(function(player: Player)
		self:_onAuraAttackStart(player)
	end)
	Arcane.AuraAttackStop.On(function(player: Player)
		self:_onAuraAttackStop(player)
	end)

	for _, vfxModule in pairs(vfxServer:GetChildren()) do
		if vfxModule:IsA("ModuleScript") then
			local vfxName = vfxModule.Name:gsub(" ", "")
			self._vfxRegistry[vfxName] = (require :: any)(vfxModule)
		end
	end
	for _, castModule in serverCasts:GetChildren() do
		if castModule:IsA("ModuleScript") then
			self._serverCastRegistry[castModule.Name] = (require :: any)(castModule)
		end
	end

	PlayerEventService.OnPlayerAdded:Connect(function(player: Player)
		self._playerDetectedPartsRegistry[player.UserId] = {}
	end)

	PlayerEventService.OnPlayerRemoved:Connect(function(player: Player)
		self._playerDetectedPartsRegistry[player.UserId] = nil
		self._castSerials[player.UserId] = nil

		if self._vfxReplicationQueue[player.UserId] then
			self._vfxReplicationQueue[player.UserId] = nil
		end

		if self._vfxAuraRegistry[player] then
			self._vfxAuraRegistry[player] = nil
		end

		if self._vfxAttackRegistry[player] then
			task.cancel(self._vfxAttackRegistry[player])
			self._vfxAttackRegistry[player] = nil
		end
	end)
end

return VFXService
