--!strict
--[[
	Module: CharacterHighlightController.lua
	Description:
	Single client-side Highlight renderer for the local player AND
	every mob in workspace.IgnoreInstances.Mobs. Per mob there
	is exactly ONE Highlight Instance — the server-replicated
	"MobHighlight" created by MobBase. This controller mutates its
	visual properties via a per-frame priority resolver so multiple
	effects (damage flash, occlusion outline, attack windup) share the
	same slot instead of stacking new Highlights.

	Why a single highlight: Roblox enforces a HARD 255 active-Highlight
	cap. The previous design created one Highlight per effect per mob
	(AttackHighlightIndicator + DamageIndicatorHighlight +
	CharacterHighlight ≈ 3 per mob). With 50 mobs + waves of dying
	bodies you cleared the cap and new Highlight Instances silently
	failed to render — that was the root cause of the "wizard's cast
	highlight sometimes doesn't appear" bug.

	==========================================================
	Priority resolver (highest → lowest)
	==========================================================

	  0. ATTACK WINDUP, WHILE IT IS HELD ON (2026-12-04): the white below,
	                     over everything, so a hit or a heal never blinks
	                     the warning off. Its fade-out tail is layer 3.
	  1. DAMAGE FLASH  — red, ~0.25s decay. Fires on damage events;
	                     overrides everything because combat feedback
	                     is the most readable signal.
	  2. OUTLINE       — white, partly transparent, AlwaysOnTop. Active
	                     whenever the mob's head is occluded by
	                     terrain so you can read threats through walls.
	                     The occlusion answer is OcclusionController's
	                     (one shared pass per tick; this used to query
	                     the camera once per mob per tick).
	  3. ATTACK WINDUP — white, transparent, AlwaysOnTop. Server-driven
	                     via the MobHighlightAttackActive attribute on
	                     the model. Client tweens local intensity over
	                     WINDUP_FADE_DURATION for fade-in / fade-out.
	  4. NONE          — Enabled = false (2026-11-05: was FillTransparency /
	                     OutlineTransparency = 1 on a still-Enabled
	                     Highlight, which Roblox still renders as a pass
	                     per mob -- costly on mobile).

	Every property write is skipped when it would write the value already
	there (2026-11-05): an idle mob costs no writes per tick.

	The local player highlight is separate — kept on the player's own
	model — and resolves FIVE layers through the same single Instance,
	highest first: DEATH flash (red, LifeController), DAMAGE flash (red),
	DODGE flash (white, perfect dodge), INVULNERABLE (white fill, on while
	Attributes.Invulnerable is true -- jetpack, life loss, cutscene arcane
	-- ramped over INVULN_FADE_DURATION) and the occlusion outline. Every
	one of those used to be its OWN Highlight parented to the character,
	and Roblox renders one per adornee -- the most recently added -- so a
	dodge hid the outline for a second, and the death flash (never
	destroyed) hid it for the rest of the life. OTHER players' invulnerability is drawn
	by this client too, as one small Highlight per character keyed on the
	same attribute (they carry no other client highlight, so no slot
	fight). The server parents no Highlight for it at all.
	It used to be occlusion-only, with the flash coming from a SECOND
	Highlight that HumanoidStateController parented to the character.
	Roblox renders one Highlight per adornee — the most recently added —
	so from the first hit onward that (Occluded, fully faded, still
	Enabled) flash instance owned the slot and the white through-wall
	outline never rendered again. One Instance, one resolver, no slot
	fight.

	==========================================================
	Public API
	==========================================================

	  CharacterHighlightController:RequestDamageFlash(model)
	    Flips the damage-flash state for `model` so the per-frame
	    resolver renders red for DAMAGE_HOLD + DAMAGE_FADE. Safe to call
	    on any model; no-ops if not in the mob registry.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")

local Janitor = require(ReplicatedStorage.Submodules.Core.Packages.Janitor)

local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local EnemyTypes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.EnemyTypes)
local PlayerEventController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.PlayerEventController)
local OcclusionController = require(ReplicatedStorage.Controllers.OcclusionController)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

local MOB_HIGHLIGHT_NAME = "MobHighlight"
local MOB_ATTACK_ATTRIBUTE = "MobHighlightAttackActive"
local PLAYER_HIGHLIGHT_NAME = "CharacterHighlight"

-- Per-frame loop cadence. 0.025s ≈ 40Hz — matches the legacy tick
-- this controller used. Only property writes and the local ramps
-- (windup, invulnerable) run here now; the occlusion queries are
-- OcclusionController's, on its own clock.
local TICK_INTERVAL = 0.025

-- Damage flash (a mob you hit, and your own character when hurt): red
-- from peak transparency 0.4, held for DAMAGE_HOLD, then faded to 1
-- over DAMAGE_FADE on an ease-in curve, so it stays red most of the way
-- and drops off at the end (2026-10-25: the old 0.25 s linear fade read
-- as barely there).
local DAMAGE_PEAK_TRANSPARENCY = 0.4
local DAMAGE_COLOR = Color3.fromRGB(255, 0, 0)
-- Heal flash (a support mob healed this mob): the damage flash's twin in
-- green, same peak, hold and fade (damageFlashTransparency).
local HEAL_COLOR = Color3.fromRGB(85, 255, 127)
local DAMAGE_HOLD = 0.15
local DAMAGE_FADE = 0.25
-- PICKUP FLASH (2026-11-28): the local player's body glows in the colour
-- of what they just gained -- gold for Coins, green for a heal, blue for
-- Mana (DropIndicatorController). It fades IN over PICKUP_IN to
-- PICKUP_PEAK_TRANSPARENCY (softer than the damage flash), holds for
-- PICKUP_HOLD and fades out over PICKUP_FADE. A pickup of the same colour
-- while one is up only extends the hold, so a stream of coins is one
-- steady glow and not a strobe. It sits under the damage flash.
local PICKUP_PEAK_TRANSPARENCY = 0.35 -- 0.55 before: read too faint
-- SMOOTHED (2026-11-28): the glow is a STRENGTH that eases toward 1 while
-- a pickup holds it up and toward 0 after, never set outright, so a
-- pickup landing mid-fade climbs back from where the glow is instead of
-- jumping to the peak; and its colour blends to a new pickup's colour
-- over PICKUP_COLOR_BLEND instead of switching. (0.08 in, 0.12 hold, 0.3
-- out, linear, before.)
local PICKUP_IN = 0.18
local PICKUP_HOLD = 0.12
local PICKUP_FADE = 0.5
local PICKUP_COLOR_BLEND = 0.15
-- The longest step one frame may take (the resolver skips this layer
-- while a damage flash shows).
local PICKUP_MAX_STEP = 0.1

-- Transparency of a damage flash ending at `endAt`, at `now`.
local function damageFlashTransparency(endAt: number, now: number): number
	local progress = math.clamp(1 - (endAt - now) / DAMAGE_FADE, 0, 1)
	return DAMAGE_PEAK_TRANSPARENCY + (1 - DAMAGE_PEAK_TRANSPARENCY) * progress * progress
end

-- Perfect-dodge flash: white, snaps to peak over DODGE_ATTACK then fades
-- out over DODGE_DECAY (the old onDodgeIndicator's 0.1 / 1 tweens).
local DODGE_PEAK_TRANSPARENCY = 0.25
local DODGE_ATTACK_DURATION = 0.1
local DODGE_DECAY_DURATION = 1
local DODGE_COLOR = Color3.fromRGB(255, 255, 255)

-- Death flash: red, from fully opaque, fading over DEATH_DECAY (the old
-- onDeathIndicator's values).
local DEATH_PEAK_TRANSPARENCY = 0
local DEATH_DECAY_DURATION = 0.5
local DEATH_COLOR = Color3.fromRGB(237, 56, 56)

-- Names the legacy per-effect highlights used. Nothing creates them any
-- more; one left on a live character from an older client build would
-- take the slot, so they are purged when the local highlight is built.
local LEGACY_LOCAL_HIGHLIGHT_NAMES = {
	"LocalCharacterDamageIndicator",
	"DodgeIndicator",
	"OnDeathHighlight",
	"OnDamageHighlight",
	"InvulnerableHighlight",
}

-- Invulnerable: white fill while Attributes.Invulnerable is true, ramped
-- in / out so it never pops. The fill is the old server highlight's.
-- 0.15 since 2026-12-28 (0.35; the user's call: more obvious on the
-- player). The local player's also PULSES: INVULN_PULSE_DEPTH clearer and
-- back, INVULN_PULSE_RATE radians a second, so it reads as a state and
-- not as a pale skin.
local INVULN_FILL_TRANSPARENCY = 0.15
local INVULN_PULSE_DEPTH = 0.3
local INVULN_PULSE_RATE = 9
local INVULN_COLOR = Color3.fromRGB(255, 255, 255)
local INVULN_FADE_DURATION = 0.25
-- The per-character highlight this client creates on OTHER players.
local OTHER_INVULN_HIGHLIGHT_NAME = "InvulnerableHighlight"

-- Downed (Attributes.Downed: out of lives, inside the revive window): a red
-- fill that BREATHES between the two transparencies, DOWNED_PULSE_SECONDS
-- each way, for as long as the body can still be saved. Every client
-- draws it on every downed character -- the attribute is server-stamped
-- -- so a teammate reads "revivable" from across the room. Ends the
-- moment the player revives or fully dies (the attribute drops).
local DOWNED_COLOR = Color3.fromRGB(255, 0, 0)
local DOWNED_TRANSPARENCY_FAR = 0.9
local DOWNED_TRANSPARENCY_NEAR = 0.5
local DOWNED_PULSE_SECONDS = 1
local OTHER_DOWNED_HIGHLIGHT_NAME = "DownedHighlight"
-- The teammate tween: far -> near over the pulse, reversed, forever.
local DOWNED_TWEEN_INFO =
	TweenInfo.new(DOWNED_PULSE_SECONDS, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true)

-- A teammate's damage flash (_bindOtherCharacter): the local flash's hold,
-- then its ease-in fade.
local OTHER_DAMAGE_HIGHLIGHT_NAME = "DamageHighlight"
local OTHER_DAMAGE_TWEEN_INFO =
	TweenInfo.new(DAMAGE_FADE, Enum.EasingStyle.Quad, Enum.EasingDirection.In, 0, false, DAMAGE_HOLD)

-- The same breath for the local resolver, which sets the value per tick
-- instead of tweening: far at the start of each cycle, near at its middle.
local function downedPulseTransparency(elapsed: number): number
	local cycle = (elapsed % (DOWNED_PULSE_SECONDS * 2)) / DOWNED_PULSE_SECONDS
	local alpha = if cycle <= 1 then cycle else 2 - cycle
	local eased = TweenService:GetValue(alpha, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut)
	return DOWNED_TRANSPARENCY_FAR + (DOWNED_TRANSPARENCY_NEAR - DOWNED_TRANSPARENCY_FAR) * eased
end
-- The server's reason for a window (Attributes.InvulnerableReason). A
-- cutscene window never paints ANY character white -- the cinematic is
-- the feedback -- and this is how a TEAMMATE's screen knows: the local
-- CutscenePlaying attributes never replicate. nil (a window nothing
-- stamped) counts as combat and shows.
local INVULN_REASON_CUTSCENE = "Cutscene"
-- The Experimental Jetpack's window: shown ALWAYS -- through a cutscene,
-- snapped on instead of ramped, and over the dodge flash a perfect dodge
-- leaves behind (that flash used to hide the jetpack's glow for its whole
-- decay, which read as the jetpack "taking half a second to become
-- invulnerable").
local INVULN_REASON_JETPACK = "Jetpack"

local function wantsInvulnerableHighlight(character: Model): boolean
	return character:GetAttribute(Attributes.Invulnerable) == true
		and character:GetAttribute(Attributes.InvulnerableReason) ~= INVULN_REASON_CUTSCENE
end

-- Occlusion outline: stays at this transparency whenever the head is
-- behind terrain. White, occlusion-only DepthMode (AlwaysOnTop so it
-- bleeds through walls — that's the whole point).
local OUTLINE_TRANSPARENCY = 0.65
local OUTLINE_COLOR = Color3.fromRGB(255, 255, 255)

-- Attack windup: client-side intensity tween 0 → 1 driven by the
-- server attribute. At intensity 1 the FillTransparency lands at
-- ATTACK_WINDUP_PEAK_TRANSPARENCY (most opaque white). At 0 it's
-- fully transparent. WINDUP_FADE_DURATION matches the old server
-- TweenInfo so the visual is unchanged.
local ATTACK_WINDUP_PEAK_TRANSPARENCY = 0.35
local WINDUP_FADE_DURATION = 0.35
local WINDUP_COLOR = Color3.fromRGB(255, 255, 255)

-- How long to wait for the server-replicated MobHighlight to arrive
-- on a freshly-spawned mob. Generous because spawn replication can
-- be slow under load. If it never arrives we just skip the mob.
local MOB_HIGHLIGHT_WAIT_TIMEOUT = 5

-- What this controller last wrote to one Highlight (2026-11-05). nil =
-- never written, so the first write always lands. Only this controller
-- writes these properties on the highlights it drives, so the cache
-- stands in for reading them back.
type HighlightWritten = {
	enabled: boolean?,
	fillColor: Color3?,
	fillTransparency: number?,
	outlineTransparency: number?,
	depthMode: Enum.HighlightDepthMode?,
}

-- Writes one active layer's look, skipping every property already holding
-- that value. Every layer draws fill only (outline fully transparent).
local function writeLayer(
	highlight: Highlight,
	written: HighlightWritten,
	fillColor: Color3,
	fillTransparency: number,
	depthMode: Enum.HighlightDepthMode
)
	if written.fillColor ~= fillColor then
		highlight.FillColor = fillColor
		written.fillColor = fillColor
	end
	if written.fillTransparency ~= fillTransparency then
		highlight.FillTransparency = fillTransparency
		written.fillTransparency = fillTransparency
	end
	if written.outlineTransparency ~= 1 then
		highlight.OutlineTransparency = 1
		written.outlineTransparency = 1
	end
	if written.depthMode ~= depthMode then
		highlight.DepthMode = depthMode
		written.depthMode = depthMode
	end
end

-- A mob's active layer: its look, then Enabled on the change (2026-11-05),
-- back onto the mob first: an idle mob's highlight is UNPARENTED
-- (2026-11-06), since even a disabled one held one of the client's 31
-- Highlight render slots, and a big wave pushed the map's art-style
-- outline past the cap.
local function showMobLayer(
	mob: Model,
	highlight: Highlight,
	written: HighlightWritten,
	fillColor: Color3,
	fillTransparency: number
)
	if highlight.Parent ~= mob then
		-- A destroyed highlight (the mob's death cleanup) has a locked
		-- Parent: nothing to show.
		if not pcall(function()
			highlight.Parent = mob
		end) then
			return
		end
	end
	-- A miniboss's or boss's is OCCLUDED (2026-12-22, the user's call):
	-- drawn through the floor, it showed the Runebark Executioner's
	-- cleaver buried in it. Every other mob's shows through walls.
	local enemyType = mob:GetAttribute(Attributes.EnemyType)
	local depthMode = if enemyType == EnemyTypes.Miniboss or enemyType == EnemyTypes.Boss
		then Enum.HighlightDepthMode.Occluded
		else Enum.HighlightDepthMode.AlwaysOnTop
	writeLayer(highlight, written, fillColor, fillTransparency, depthMode)
	if written.enabled ~= true then
		highlight.Enabled = true
		written.enabled = true
	end
end

-- The local player's active layer: its look, then back onto the character
-- on the change (2026-11-05). Idle hides it by UNPARENTING, not through
-- Enabled: vanishCharacter (the perfect-dodge vanish) switches every
-- Highlight under the character off by Enabled and restores it after, and
-- a layer starting mid-vanish (the jetpack it grants) must not switch it
-- back on. Re-parented, it is one of the vanish's arrivals and is hidden
-- with the rest.
local function showPlayerLayer(
	highlight: Highlight,
	written: HighlightWritten,
	character: Model,
	fillColor: Color3,
	fillTransparency: number,
	depthMode: Enum.HighlightDepthMode
)
	writeLayer(highlight, written, fillColor, fillTransparency, depthMode)
	-- Read back, not only cached: CutsceneIsolationController switches
	-- every Highlight off for a cutscene and restores what it found.
	if written.enabled ~= true or not highlight.Enabled then
		if highlight.Parent ~= character then
			highlight.Parent = character
		end
		highlight.Enabled = true
		written.enabled = true
	end
end

-- Switches the local player's highlight off but KEEPS it on the character
-- (2026-11-11). Unparenting it and parenting it back (walking out of one's
-- domain and in again) re-added it to the scene, and a re-added Highlight
-- overlapping another on screen (a mob's) flickered on and off. Disabled,
-- it costs no render pass either. (A spell's HighlightOverride still takes
-- it OFF the character: that is about the one slot per adornee.)
local function hidePlayerLayer(highlight: Highlight, written: HighlightWritten)
	if written.enabled ~= false or highlight.Enabled then
		highlight.Enabled = false
		written.enabled = false
	end
end

-- Per-mob state for the priority resolver (see _RegisterMob).
type MobHighlightData = {
	head: BasePart,
	highlight: Highlight,
	written: HighlightWritten,
	-- The server's MOB_ATTACK_ATTRIBUTE, cached off its changed signal
	-- instead of read per tick (2026-11-05).
	attackActive: boolean,
	-- Damage flash state: nil if not flashing, else the os.clock()
	-- timestamp at which the flash expires.
	damageFlashEndAt: number?,
	-- Heal flash state, the same shape (RequestHealFlash).
	healFlashEndAt: number?,
	-- Attack windup local-tween intensity (0..1).
	windupIntensity: number,
}

local CharacterHighlightController = {
	Name = "CharacterHighlightController",
	Dependencies = { PlayerEventController, OcclusionController } :: { any },

	-- Built in Init. Holds the local character's loop thread and highlight
	-- (see _initHighlightThread).
	_janitor = nil :: typeof(Janitor.new())?,

	_mobRegistry = {} :: { [Model]: MobHighlightData },

	-- Local player highlight state (see _InitHighlightThread).
	_playerHighlight = nil :: Highlight?,
	_playerHighlightWritten = {} :: HighlightWritten,
	_playerInvulnIntensity = 0,
	_playerDamageFlashEndAt = nil :: number?,
	_playerDodgeStartAt = nil :: number?,
	-- The pickup flash: its colour, when it began and when its hold ends.
	_playerPickupFlash = nil :: {
		color: Color3,
		targetColor: Color3,
		strength: number,
		holdUntil: number,
		lastAt: number,
	}?,
	_playerDeathStartAt = nil :: number?,
	_playerDownedStartAt = nil :: number?,
}

--------------------------------------------------
-- INTERNAL
--------------------------------------------------

-- Used only for the LOCAL player highlight. Mobs don't get a
-- client-created Highlight — they use the server-replicated MobHighlight.
function CharacterHighlightController._createPlayerHighlightInstance(
	_self: typeof(CharacterHighlightController),
	model: Model
)
	for _, name in LEGACY_LOCAL_HIGHLIGHT_NAMES do
		local legacy = model:FindFirstChild(name)
		if legacy then
			legacy:Destroy()
		end
	end
	-- A previous build of OUR highlight on the same character (a second
	-- OnCharacterLoaded for one character) would be a second Highlight too.
	local previous = model:FindFirstChild(PLAYER_HIGHLIGHT_NAME)
	if previous then
		previous:Destroy()
	end

	local highlight = Instance.new("Highlight")
	highlight.Name = PLAYER_HIGHLIGHT_NAME
	highlight.DepthMode = Enum.HighlightDepthMode.Occluded
	highlight.FillColor = Color3.fromRGB(255, 255, 255)
	highlight.FillTransparency = 1
	highlight.OutlineColor = Color3.fromRGB(255, 255, 255)
	highlight.OutlineTransparency = 1
	highlight.Parent = model

	return highlight
end

-- Register a mob. Finds the server-replicated MobHighlight (waits
-- up to MOB_HIGHLIGHT_WAIT_TIMEOUT seconds), then seeds per-mob
-- state for the priority resolver. NO new Highlight Instance is
-- created here — that's the whole point.
function CharacterHighlightController._registerMob(self: typeof(CharacterHighlightController), mob: Model)
	if not mob:FindFirstChild("Head") then
		return
	end
	if self._mobRegistry[mob] then
		return
	end

	-- Wait in a separate task so a slow-replicating MobHighlight
	-- doesn't block ChildAdded for the next mob.
	task.spawn(function()
		local highlight = mob:WaitForChild(MOB_HIGHLIGHT_NAME, MOB_HIGHLIGHT_WAIT_TIMEOUT)
		if not highlight or not mob.Parent then
			-- Either the server never created one (shouldn't happen
			-- given MobBase always does) or the mob was removed
			-- before it arrived. Either way: bail silently.
			return
		end
		if self._mobRegistry[mob] then
			return -- raced with another _RegisterMob call
		end

		local head = mob:FindFirstChild("Head") :: BasePart
		local data: MobHighlightData = {
			head = head,
			highlight = highlight :: Highlight,
			-- Empty: the first resolve writes everything, including
			-- Enabled = false on an idle mob (2026-11-05).
			written = {},
			attackActive = mob:GetAttribute(MOB_ATTACK_ATTRIBUTE) == true,

			-- Damage flash state: nil if not flashing, else tick()
			-- timestamp at which the flash expires.
			damageFlashEndAt = nil :: number?,
			healFlashEndAt = nil :: number?,

			-- Attack windup local-tween state. The server toggles a
			-- model attribute and the client smoothly tweens intensity
			-- toward the target so the visual fades in/out instead
			-- of snapping.
			windupIntensity = 0,
		}
		self._mobRegistry[mob] = data
		mob:GetAttributeChangedSignal(MOB_ATTACK_ATTRIBUTE):Connect(function()
			data.attackActive = mob:GetAttribute(MOB_ATTACK_ATTRIBUTE) == true
		end)
		-- ALL damage flashes red (2026-12-01): any drop in the mob's health,
		-- whatever dealt it. RequestDamageFlash only arrives with a hit's
		-- Combat.DamageVFX, which status ticks (Burn, Poison, ...) and other
		-- sparkless damage never send, so those left the mob unlit. Silent:
		-- the hit sound stays with RequestDamageFlash, one per real hit.
		local humanoid = mob:FindFirstChildOfClass("Humanoid")
		if humanoid then
			local previousHealth = humanoid.Health
			humanoid.HealthChanged:Connect(function(health: number)
				if health < previousHealth and self._mobRegistry[mob] == data then
					data.damageFlashEndAt = GameClock.Now() + DAMAGE_HOLD + DAMAGE_FADE
				end
				previousHealth = health
			end)
		end
		-- Into the shared occlusion pass, on the head.
		OcclusionController:Track(mob, head)

		-- AncestryChanged fires on ANY parent change. We want to drop
		-- the registry entry the moment the mob leaves the live-
		-- mobs folder (e.g. moved to DeadMobs on death, or
		-- destroyed outright). Without this we'd keep poking dead
		-- mobs in the per-frame loop forever — which was the
		-- original CharacterHighlight leak path.
		mob.AncestryChanged:Connect(function(_, parent)
			if parent ~= workspace.IgnoreInstances.Mobs then
				self._mobRegistry[mob] = nil
				-- Dead (DeadMobs) or gone: its highlight off the model, out of
				-- the slot count, rather than parked on the body.
				data.highlight.Parent = nil
				OcclusionController:Untrack(mob)
			end
		end)
	end)
end

-- Public: the local player's pickup flash in `color` (see PICKUP FLASH).
function CharacterHighlightController.RequestPickupFlash(self: typeof(CharacterHighlightController), color: Color3)
	local now = GameClock.Now()
	local flash = self._playerPickupFlash
	if flash then
		-- Already glowing: hold it up and blend to this colour.
		flash.targetColor = color
		flash.holdUntil = now + PICKUP_HOLD
		return
	end
	self._playerPickupFlash = {
		color = color,
		targetColor = color,
		strength = 0,
		holdUntil = now + PICKUP_IN + PICKUP_HOLD,
		lastAt = now,
	}
end

-- Public: request a damage flash for `model`. Called by
-- DamageIndicatorController when the local player damages a mob, and
-- HumanoidStateController when the LOCAL PLAYER takes damage. No-ops for
-- any other model (those go through the legacy onDamageIndicator path).
function CharacterHighlightController.RequestDamageFlash(self: typeof(CharacterHighlightController), model: Model)
	if model == Players.LocalPlayer.Character then
		self._playerDamageFlashEndAt = GameClock.Now() + DAMAGE_HOLD + DAMAGE_FADE
		ReplicatedStorage.GameAssets.Sounds.HitIndicator:Play()
		return
	end
	local data = self._mobRegistry[model]
	if not data then
		return
	end
	data.damageFlashEndAt = GameClock.Now() + DAMAGE_HOLD + DAMAGE_FADE
	-- One sound per hit, mirroring the old onDamageIndicator behavior.
	ReplicatedStorage.GameAssets.Sounds.HitIndicator:Play()
end

-- Public: a green heal flash on a tracked mob (DamageIndicatorController,
-- on a heal number). Silent; a damage flash still wins while both run.
function CharacterHighlightController.RequestHealFlash(self: typeof(CharacterHighlightController), model: Model)
	local data = self._mobRegistry[model]
	if data then
		data.healFlashEndAt = GameClock.Now() + DAMAGE_HOLD + DAMAGE_FADE
	end
end

-- Perfect dodge: the white snap-and-fade, as a layer. Local player only.
function CharacterHighlightController.RequestDodgeFlash(self: typeof(CharacterHighlightController), model: Model)
	if model ~= Players.LocalPlayer.Character then
		return
	end
	self._playerDodgeStartAt = GameClock.Now()
end

-- Death: the red flash, as a layer. Local player only.
function CharacterHighlightController.RequestDeathFlash(self: typeof(CharacterHighlightController), model: Model)
	if model ~= Players.LocalPlayer.Character then
		return
	end
	self._playerDeathStartAt = GameClock.Now()
end

-- Per-frame resolver for the LOCAL player's single highlight. Same shape
-- as the mob resolver, highest layer wins: death, damage, dodge,
-- invulnerable, then the through-wall outline, then nothing.
function CharacterHighlightController._resolvePlayerHighlight(
	self: typeof(CharacterHighlightController),
	character: Model,
	deltaTime: number
)
	local highlight = self._playerHighlight
	-- The highlight can sit unparented (a HighlightOverride), so the
	-- liveness test is the character's: a destroyed character takes the
	-- slot with it, and a parent write onto it would throw.
	if not highlight or not character.Parent then
		return
	end
	local written = self._playerHighlightWritten

	-- A spell owns the character's highlight (Attributes.HighlightOverride,
	-- Sand Armor): off the character, so the two never fight for the one
	-- slot Roblox draws. The layers come back the tick it clears.
	if character:GetAttribute(Attributes.HighlightOverride) == true then
		if highlight.Parent ~= nil then
			highlight.Parent = nil
		end
		written.enabled = false
		return
	end

	-- Off for an arcane cutscene (2026-11-10): Highlights draw over
	-- particles (which write no depth), so any layer here -- the occlusion
	-- outline the close camera can trip, a damage flash -- drew over the
	-- Susanoo cutscene's Sharingan held in front of the camera.
	if character:GetAttribute(Attributes.ArcaneCutscenePlaying) == true then
		hidePlayerLayer(highlight, written)
		return
	end

	-- Ramp the invulnerable intensity toward the attribute (1 / 0). NOT
	-- during ANY cutscene: a cinematic framed on your character should not
	-- also paint it white. That covers the arcane casts (Susanoo, Domain
	-- Expansion), whose own presentation is the feedback, and the encounter
	-- intro / landing / event beats, which grant no i-frames but can
	-- overlap one. The glow comes up as the cutscene ends and covers the
	-- grace tail of the window. The server's reason (wantsInvulnerable-
	-- Highlight) applies the same rule to windows this client cannot see
	-- locally; the local checks stay as the extra guard.
	local inCutscene = character:GetAttribute(Attributes.CutscenePlaying) == true
		or character:GetAttribute(Attributes.ArcaneCutscenePlaying) == true
	local jetpackInvuln = character:GetAttribute(Attributes.Invulnerable) == true
		and character:GetAttribute(Attributes.InvulnerableReason) == INVULN_REASON_JETPACK
	local invulnTarget = if wantsInvulnerableHighlight(character) and (jetpackInvuln or not inCutscene) then 1 else 0
	if jetpackInvuln then
		-- At once, and the dodge flash that granted it steps aside.
		self._playerInvulnIntensity = 1
		self._playerDodgeStartAt = nil
	else
		local step = deltaTime / INVULN_FADE_DURATION
		local diff = invulnTarget - (self._playerInvulnIntensity or 0)
		if math.abs(diff) <= step then
			self._playerInvulnIntensity = invulnTarget
		else
			self._playerInvulnIntensity = (self._playerInvulnIntensity or 0) + (if diff > 0 then step else -step)
		end
	end

	local now = GameClock.Now()

	-- Priority 0: death (red, opaque -> clear over DEATH_DECAY_DURATION).
	if self._playerDeathStartAt then
		local elapsed = now - self._playerDeathStartAt
		if elapsed < DEATH_DECAY_DURATION then
			local progress = elapsed / DEATH_DECAY_DURATION
			showPlayerLayer(
				highlight,
				written,
				character,
				DEATH_COLOR,
				DEATH_PEAK_TRANSPARENCY + (1 - DEATH_PEAK_TRANSPARENCY) * progress,
				Enum.HighlightDepthMode.Occluded
			)
			return
		end
		self._playerDeathStartAt = nil
	end

	-- Priority 0.5: downed. Under the death flash (which plays once at the
	-- downing) and over everything else: the pulse owns the body until
	-- the window closes or a revive lands.
	if character:GetAttribute(Attributes.Downed) == true then
		local downedStartAt = self._playerDownedStartAt or now
		self._playerDownedStartAt = downedStartAt
		-- Occluded: the pulse is on the body, not a through-wall marker.
		showPlayerLayer(
			highlight,
			written,
			character,
			DOWNED_COLOR,
			downedPulseTransparency(now - downedStartAt),
			Enum.HighlightDepthMode.Occluded
		)
		return
	end
	self._playerDownedStartAt = nil

	if self._playerDamageFlashEndAt and now < self._playerDamageFlashEndAt then
		showPlayerLayer(
			highlight,
			written,
			character,
			DAMAGE_COLOR,
			damageFlashTransparency(self._playerDamageFlashEndAt, now),
			Enum.HighlightDepthMode.AlwaysOnTop
		)
		return
	end
	self._playerDamageFlashEndAt = nil

	-- The pickup flash, under the damage flash and over everything else.
	local pickup = self._playerPickupFlash
	if pickup then
		local step = math.clamp(now - pickup.lastAt, 0, PICKUP_MAX_STEP)
		pickup.lastAt = now
		if now < pickup.holdUntil then
			pickup.strength = math.min(1, pickup.strength + step / PICKUP_IN)
		else
			pickup.strength = math.max(0, pickup.strength - step / PICKUP_FADE)
		end
		if pickup.strength <= 0 and now >= pickup.holdUntil then
			self._playerPickupFlash = nil
		else
			pickup.color = pickup.color:Lerp(pickup.targetColor, math.min(1, step / PICKUP_COLOR_BLEND))
			-- Smoothstep: the glow eases in and out of both ends.
			local strength = pickup.strength * pickup.strength * (3 - 2 * pickup.strength)
			showPlayerLayer(
				highlight,
				written,
				character,
				pickup.color,
				1 - (1 - PICKUP_PEAK_TRANSPARENCY) * strength,
				Enum.HighlightDepthMode.Occluded
			)
			return
		end
	end

	local occluded = OcclusionController:IsOccluded(character)

	-- Priority 1.5: perfect dodge (white: 1 -> peak over the attack, then
	-- peak -> 1 over the decay).
	if self._playerDodgeStartAt then
		local elapsed = now - self._playerDodgeStartAt
		local total = DODGE_ATTACK_DURATION + DODGE_DECAY_DURATION
		if elapsed < total then
			local transparency
			if elapsed < DODGE_ATTACK_DURATION then
				transparency = 1 - (1 - DODGE_PEAK_TRANSPARENCY) * (elapsed / DODGE_ATTACK_DURATION)
			else
				local progress = (elapsed - DODGE_ATTACK_DURATION) / DODGE_DECAY_DURATION
				transparency = DODGE_PEAK_TRANSPARENCY + (1 - DODGE_PEAK_TRANSPARENCY) * progress
			end
			showPlayerLayer(
				highlight,
				written,
				character,
				DODGE_COLOR,
				transparency,
				if occluded then Enum.HighlightDepthMode.AlwaysOnTop else Enum.HighlightDepthMode.Occluded
			)
			return
		end
		self._playerDodgeStartAt = nil
	end

	-- Priority 2: invulnerable. Keeps the through-wall depth mode while
	-- occluded so the fill still reads behind cover.
	local intensity = self._playerInvulnIntensity or 0
	if intensity > 0 then
		showPlayerLayer(
			highlight,
			written,
			character,
			INVULN_COLOR,
			1
				- intensity
					* (1 - INVULN_FILL_TRANSPARENCY - INVULN_PULSE_DEPTH * (0.5 + 0.5 * math.sin(
						now * INVULN_PULSE_RATE
					))),
			if occluded then Enum.HighlightDepthMode.AlwaysOnTop else Enum.HighlightDepthMode.Occluded
		)
		return
	end

	if occluded then
		showPlayerLayer(
			highlight,
			written,
			character,
			OUTLINE_COLOR,
			OUTLINE_TRANSPARENCY,
			Enum.HighlightDepthMode.AlwaysOnTop
		)
		return
	end

	-- No layer: disabled (2026-11-05: was a fully transparent fill, still
	-- rendered every frame). Written once, on the change.
	hidePlayerLayer(highlight, written)
end

-- OTHER players: one small Highlight per character, created while their
-- Attributes.Invulnerable is true for a non-cutscene reason and faded
-- out + destroyed when that stops holding.
-- Their characters carry no other client highlight, so this cannot take
-- a slot from anything.
function CharacterHighlightController._bindOtherCharacter(_self: typeof(CharacterHighlightController), character: Model)
	local function refresh()
		local wants = wantsInvulnerableHighlight(character)
		local existing = character:FindFirstChild(OTHER_INVULN_HIGHLIGHT_NAME)
		if wants and not existing then
			-- A teammate's jetpack glow snaps on like the owner's; every
			-- other window fades in.
			local isJetpack = character:GetAttribute(Attributes.InvulnerableReason) == INVULN_REASON_JETPACK
			local highlight = Instance.new("Highlight")
			highlight.Name = OTHER_INVULN_HIGHLIGHT_NAME
			highlight.FillColor = INVULN_COLOR
			highlight.FillTransparency = if isJetpack then INVULN_FILL_TRANSPARENCY else 1
			highlight.OutlineTransparency = 1
			highlight.DepthMode = Enum.HighlightDepthMode.Occluded
			highlight.Parent = character
			if not isJetpack then
				GameClock.Tween(
					highlight,
					TweenInfo.new(INVULN_FADE_DURATION, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
					{ FillTransparency = INVULN_FILL_TRANSPARENCY }
				):Play()
			end
		elseif not wants and existing then
			local fade = GameClock.Tween(
				existing,
				TweenInfo.new(INVULN_FADE_DURATION, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
				{ FillTransparency = 1 }
			)
			fade.Completed:Once(function()
				-- Re-checked: the attributes may have come back mid-fade.
				if existing.Parent and not wantsInvulnerableHighlight(character) then
					existing:Destroy()
				end
			end)
			fade:Play()
		end
	end
	character:GetAttributeChangedSignal(Attributes.Invulnerable):Connect(refresh)
	character:GetAttributeChangedSignal(Attributes.InvulnerableReason):Connect(refresh)
	refresh()

	-- The downed pulse on a TEAMMATE: its own Highlight, alive exactly as
	-- long as the attribute is. A downed player is never invulnerable, so
	-- it never fights the invulnerable highlight for the slot.
	local function refreshDowned()
		local wants = character:GetAttribute(Attributes.Downed) == true
		local existing = character:FindFirstChild(OTHER_DOWNED_HIGHLIGHT_NAME)
		if wants and not existing then
			local highlight = Instance.new("Highlight")
			highlight.Name = OTHER_DOWNED_HIGHLIGHT_NAME
			highlight.FillColor = DOWNED_COLOR
			highlight.FillTransparency = DOWNED_TRANSPARENCY_FAR
			highlight.OutlineTransparency = 1
			-- Occluded on every screen: the pulse marks the body, never a
			-- through-wall beacon.
			highlight.DepthMode = Enum.HighlightDepthMode.Occluded
			highlight.Parent = character
			GameClock.Tween(highlight, DOWNED_TWEEN_INFO, { FillTransparency = DOWNED_TRANSPARENCY_NEAR }):Play()
		elseif not wants and existing then
			existing:Destroy()
		end
	end
	character:GetAttributeChangedSignal(Attributes.Downed):Connect(refreshDowned)
	refreshDowned()

	-- The damage flash on a TEAMMATE (2026-12-01: all damage flashes red,
	-- on every screen): any drop in their health. Its own short-lived
	-- Highlight with the local flash's peak, hold and fade. Skipped while
	-- the invulnerable or downed highlight is up, which own the slot.
	task.spawn(function()
		local humanoid = character:WaitForChild("Humanoid", MOB_HIGHLIGHT_WAIT_TIMEOUT)
		if not humanoid or not humanoid:IsA("Humanoid") then
			return
		end
		local previousHealth = humanoid.Health
		humanoid.HealthChanged:Connect(function(health: number)
			local hurt = health < previousHealth
			previousHealth = health
			if
				not hurt
				or character:FindFirstChild(OTHER_INVULN_HIGHLIGHT_NAME)
				or character:FindFirstChild(OTHER_DOWNED_HIGHLIGHT_NAME)
			then
				return
			end
			local highlight = character:FindFirstChild(OTHER_DAMAGE_HIGHLIGHT_NAME) :: Highlight?
			if not highlight then
				local created = Instance.new("Highlight")
				created.Name = OTHER_DAMAGE_HIGHLIGHT_NAME
				created.FillColor = DAMAGE_COLOR
				created.OutlineTransparency = 1
				created.DepthMode = Enum.HighlightDepthMode.Occluded
				created.FillTransparency = DAMAGE_PEAK_TRANSPARENCY
				created.Parent = character
				highlight = created
			end
			local flash = highlight :: Highlight
			flash.FillTransparency = DAMAGE_PEAK_TRANSPARENCY
			-- A hit during the fade restarts it: the new tween cancels the
			-- old, whose Completed then reports Cancelled and leaves it be.
			local fade = GameClock.Tween(flash, OTHER_DAMAGE_TWEEN_INFO, { FillTransparency = 1 })
			fade.Completed:Once(function(state: Enum.PlaybackState)
				if state == Enum.PlaybackState.Completed and flash.Parent then
					flash:Destroy()
				end
			end)
			fade:Play()
		end)
	end)
end

function CharacterHighlightController._watchOtherPlayers(self: typeof(CharacterHighlightController))
	local function bind(player: Player)
		if player == Players.LocalPlayer then
			return
		end
		if player.Character then
			self:_bindOtherCharacter(player.Character)
		end
		player.CharacterAdded:Connect(function(character: Model)
			self:_bindOtherCharacter(character)
		end)
	end
	for _, player in Players:GetPlayers() do
		bind(player)
	end
	Players.PlayerAdded:Connect(bind)
end

-- Per-frame priority resolver for a single mob. Picks the highest
-- priority active layer and writes its color/transparency to the
-- single MobHighlight Instance. Lower-priority layers are NOT
-- additive — only the winner is rendered.
function CharacterHighlightController._resolveMobHighlight(
	_self: typeof(CharacterHighlightController),
	mob: Model,
	data: MobHighlightData,
	deltaTime: number
)
	local highlight = data.highlight
	-- The mob gone (its highlight is unparented while idle, so the MOB is
	-- what says it is alive). AncestryChanged scrubs the entry shortly.
	if not highlight or not mob.Parent then
		return
	end
	local head = data.head
	if not head or not head.Parent then
		return
	end

	-- Tween the local windup intensity toward the server-driven
	-- target (1 when attribute is true, 0 when false). Linear ramp
	-- over WINDUP_FADE_DURATION matches the previous TweenInfo curve
	-- closely enough that the visual is indistinguishable.
	local targetIntensity = if data.attackActive then 1 else 0
	if data.windupIntensity ~= targetIntensity then
		local step = deltaTime / WINDUP_FADE_DURATION
		local diff = targetIntensity - data.windupIntensity
		if math.abs(diff) <= step then
			data.windupIntensity = targetIntensity
		else
			data.windupIntensity += if diff > 0 then step else -step
		end
	end

	local now = GameClock.Now()
	local written = data.written

	-- Priority 0: THE WHITE OF AN ATTACK IS NEVER TAKEN OFF (2026-12-04, the
	-- user's call). While the server holds the wind-up on
	-- (MobHighlightAttackActive), a hit or a heal no longer paints its red
	-- or green over it: the white is the warning, and it used to blink out
	-- for 0.4 s every time the mob was struck. A flash asked for meanwhile
	-- is simply not shown (the damage number and the hit effects still
	-- are); one still running when the white lets go shows its tail.
	if data.attackActive then
		showMobLayer(
			mob,
			highlight,
			written,
			WINDUP_COLOR,
			1 - data.windupIntensity * (1 - ATTACK_WINDUP_PEAK_TRANSPARENCY)
		)
		return
	end

	-- Priority 1: damage flash (red; held, then an ease-in fade, see
	-- DAMAGE_HOLD / DAMAGE_FADE).
	if data.damageFlashEndAt and now < data.damageFlashEndAt then
		showMobLayer(mob, highlight, written, DAMAGE_COLOR, damageFlashTransparency(data.damageFlashEndAt, now))
		return
	end
	-- Priority 1b: heal flash (green, the damage flash's curve).
	if data.healFlashEndAt and now < data.healFlashEndAt then
		showMobLayer(mob, highlight, written, HEAL_COLOR, damageFlashTransparency(data.healFlashEndAt, now))
		return
	end
	-- Clear stale damageFlashEndAt so subsequent frames don't pay the
	-- comparison cost forever.
	if data.healFlashEndAt and now >= data.healFlashEndAt then
		data.healFlashEndAt = nil
	end
	if data.damageFlashEndAt and now >= data.damageFlashEndAt then
		data.damageFlashEndAt = nil
	end

	-- Priority 2: occlusion outline (white, 0.65, AlwaysOnTop). Never on
	-- a miniboss or a boss (2026-12-22): theirs is drawn Occluded (see
	-- showMobLayer), so it can only tint the body that is in view, and a
	-- tall boss read as "behind something" left him tinted white for good.
	local enemyType = mob:GetAttribute(Attributes.EnemyType)
	local isBoss = enemyType == EnemyTypes.Miniboss or enemyType == EnemyTypes.Boss
	local occluded = not isBoss and OcclusionController:IsOccluded(mob)
	if occluded then
		showMobLayer(mob, highlight, written, OUTLINE_COLOR, OUTLINE_TRANSPARENCY)
		return
	end

	-- Priority 3: attack windup (white, intensity-driven).
	if data.windupIntensity > 0 then
		-- intensity 1 → FillTransparency = ATTACK_WINDUP_PEAK_TRANSPARENCY
		-- intensity 0 → FillTransparency = 1
		showMobLayer(
			mob,
			highlight,
			written,
			WINDUP_COLOR,
			1 - data.windupIntensity * (1 - ATTACK_WINDUP_PEAK_TRANSPARENCY)
		)
		return
	end

	-- Default: switched off (2026-11-05: was a fully transparent fill on
	-- a still-Enabled Highlight, rewritten every tick, which Roblox still
	-- rendered as its own pass). Written once, on the change; the layers
	-- above rewrite their whole look before switching it back on.
	if written.enabled ~= false then
		highlight.Enabled = false
		written.enabled = false
	end
	if highlight.Parent ~= nil then
		highlight.Parent = nil
	end
end

function CharacterHighlightController._initHighlightThread(self: typeof(CharacterHighlightController))
	local janitor = assert(self._janitor, "[CharacterHighlightController] Init has not run")
	-- RE-ENTRANT. OnCharacterLoaded can fire more than once for one
	-- character (the initial load and CharacterAdded both fire it), and
	-- again on every respawn. The previous loop thread and its highlight
	-- are the janitor's, so this cancels them before building the next
	-- pair, instead of two loops driving two highlights on one model.
	janitor:Cleanup()

	local player = Players.LocalPlayer
	local character = player.Character
	if not character then
		return
	end

	self._playerHighlight = janitor:Add(self:_createPlayerHighlightInstance(character))
	-- A fresh instance: nothing cached, so the first resolve writes it all.
	self._playerHighlightWritten = {}
	self._playerDamageFlashEndAt = nil
	self._playerPickupFlash = nil
	self._playerDodgeStartAt = nil
	self._playerDeathStartAt = nil
	self._playerDownedStartAt = nil
	self._playerInvulnIntensity = 0

	janitor:Add(
		task.spawn(function()
			local lastTick = GameClock.Now()
			while task.wait(TICK_INTERVAL) do
				local now = GameClock.Now()
				local deltaTime = now - lastTick
				lastTick = now

				self:_resolvePlayerHighlight(character, deltaTime)

				-- Resolve priority for every registered mob. AncestryChanged
				-- has already scrubbed entries for dead/destroyed mobs, so
				-- this iteration is over live mobs only.
				for mob, data in pairs(self._mobRegistry) do
					self:_resolveMobHighlight(mob, data, deltaTime)
				end
			end
		end),
		true
	)
end

function CharacterHighlightController.Init(self: typeof(CharacterHighlightController))
	self._janitor = Janitor.new()
	self._mobRegistry = {}
end

function CharacterHighlightController.Start(self: typeof(CharacterHighlightController))
	PlayerEventController.OnCharacterLoaded:Connect(function()
		self:_initHighlightThread()
	end)

	self:_watchOtherPlayers()

	for _, mob in ipairs(workspace.IgnoreInstances.Mobs:GetChildren()) do
		self:_registerMob(mob)
	end

	workspace.IgnoreInstances.Mobs.ChildAdded:Connect(function(mob)
		self:_registerMob(mob)
	end)
end

return CharacterHighlightController
