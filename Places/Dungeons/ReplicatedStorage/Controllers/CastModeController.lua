--!strict
--[[
	Module: Client/Controllers/CastModeController.lua
	Description:
	Owns the QUICK CAST / NORMAL CAST toggle for arcane on keyboard + mouse
	(League-style), and the topbar button that flips it.

	  Quick Cast             Press the spell key -> fires instantly toward
	                         the cursor.
	  Normal Cast (default   HOLD TO AIM, RELEASE TO FIRE (2026-12-04, the
	  since 2026-12-04)      user's call; until then the press armed the aim
	                         and a LEFT-CLICK fired it, the release doing
	                         nothing, and Quick Cast was the default).
	                         Pressing the spell key turns the character to
	                         the cursor AT ONCE (a snap, so the line starts
	                         where the cursor is and never sweeps round to
	                         it) and from then on it follows the mouse
	                         smoothly (AimController's cursor-follow).
	                         RELEASING the key fires. The indicator comes up
	                         only once the key has been held for
	                         AIM_INDICATOR_HOLD_SECONDS, so a quick tap is a
	                         cast with no line shown. RIGHT-CLICK or ESCAPE
	                         cancels with nothing spent, and the release
	                         that follows does nothing. A left-click on the
	                         world still fires as well. Pressing ANY OTHER
	                         spell key / toolbar slot while one is held
	                         cancels it (it does not switch). Clicking an
	                         arcane slot on the toolbar has no key to let
	                         go of, so it arms as before: indicator up at
	                         once, the next left-click on the WORLD fires
	                         it (a click on UI is gameProcessed and
	                         ignored), the same slot again cancels.

	Blocked spells never enter aim mode: the press runs the exact same
	gates a Quick Cast would (ArcaneController:CanCastArcane -- mana,
	cooldown, action state) and gives the same feedback up front, so the
	player never aims something that then refuses to fire.

	Mobile: the toggle is HIDDEN and irrelevant -- touch always taps a
	toolbar slot to cast (the existing behavior; the hold-thumbstick flow
	is a separate task). Every entry point here therefore short-circuits
	to a plain cast on mobile.

	Persistence: profile Settings.QuickCast via SettingsService; read back
	from DataController's snapshot. The local flag flips optimistically on
	click so the button and input feel instant.

	The topbar button lives in TopBarInterface (all topbar chrome in one
	place); it calls ToggleQuickCast() and mirrors IsQuickCast() /
	Signals.OnCastModeChanged for its label. This controller owns only the
	STATE and the input behaviour.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

--[ Imports ]--

local ArcaneController = require(ReplicatedStorage.Controllers.ArcaneController)
local PlayerStateController = require(ReplicatedStorage.Controllers.PlayerStateController)
local InputPlatformController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.InputPlatformController)
local DataController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.DataController)
local PlayerNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Player)
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)

--[ Constants ]--

-- Default when the profile has no saved preference yet. Normal Cast since
-- 2026-12-04 (DataTemplate Settings.QuickCast says the same).
local DEFAULT_QUICK_CAST = false
-- How long a spell key must be held before its indicator shows. A tap
-- shorter than this casts with no line on screen.
local AIM_INDICATOR_HOLD_SECONDS = 0.15

--[ Controller ]--

local CastModeController = {
	Name = "CastModeController",
	Dependencies = { ArcaneController, PlayerStateController, InputPlatformController, DataController } :: { any },
}

CastModeController.Signals = {
	-- Fires (quickCast: boolean) whenever the mode flips.
	OnCastModeChanged = Signal.new(),
}

CastModeController._quickCast = DEFAULT_QUICK_CAST
-- Slot currently being aimed in Normal Cast, or nil.
CastModeController._aimingSlot = nil :: number?
CastModeController._aimWatch = nil :: RBXScriptConnection?
-- The open aim was armed by a HELD KEY (its release fires it), not by a
-- toolbar click (a left-click fires that).
CastModeController._aimHeldKey = false
-- Whether the open aim's indicator is up yet, and a number that changes
-- with every aim, so a late "show it" for an aim already over does nothing.
CastModeController._aimIndicatorShown = false
CastModeController._aimToken = 0

--[ Public: mode ]--

function CastModeController.IsQuickCast(self: typeof(CastModeController)): boolean
	return self._quickCast
end

-- True while a Normal Cast aim is open (indicator up, waiting on release
-- / click). Weapons read this so the firing left-click doesn't ALSO swing.
function CastModeController.IsAiming(self: typeof(CastModeController)): boolean
	return self._aimingSlot ~= nil
end

function CastModeController.SetQuickCast(self: typeof(CastModeController), enabled: boolean)
	if self._quickCast == enabled then
		return
	end
	self._quickCast = enabled

	-- Switching TO Quick Cast mid-aim: the held key would now be a
	-- one-shot, so drop the open aim rather than fire it on release.
	if enabled then
		self:CancelAim()
	end

	self.Signals.OnCastModeChanged:Fire(enabled)

	PlayerNetwork.SetQuickCast.Fire(enabled)
end

function CastModeController.ToggleQuickCast(self: typeof(CastModeController))
	self:SetQuickCast(not self._quickCast)
end

--[ Private ]--

-- Normal Cast input only exists on keyboard + mouse.
function CastModeController._normalCastActive(self: typeof(CastModeController)): boolean
	return not self._quickCast and not InputPlatformController:IsMobilePlatform()
end

-- Indicator show/hide, isolated so a marker/asset mismatch for one spell
-- can never strand aim mode (it warns and the aim proceeds without it).
function CastModeController._setIndicator(_self: typeof(CastModeController), slot: number, visible: boolean)
	local ok, err = pcall(function()
		ArcaneController:ToggleMobileIndicator(visible, slot)
	end)
	if not ok then
		warn("[CastModeController] indicator toggle failed for slot " .. tostring(slot) .. ": " .. tostring(err))
	end
end

--[ Public: Normal Cast aim ]--

-- Arms `slot` if the spell can fire right now, until its key is let go, a
-- left-click fires it or something cancels it. Any spell input
-- while an aim is already open -- the SAME slot again or a DIFFERENT one --
-- is a cancel, never a switch: the player re-presses the spell they want.
-- `heldKey`: armed by a spell key going down. Its indicator waits for
-- AIM_INDICATOR_HOLD_SECONDS and the key's release fires it (OnSpellKey).
function CastModeController.BeginAim(self: typeof(CastModeController), slot: number, heldKey: boolean?)
	if self._aimingSlot ~= nil then
		self:CancelAim()
		return
	end

	-- Same gates + same feedback as a Quick Cast attempt.
	if not ArcaneController:CanCastArcane(slot) then
		return
	end

	self._aimingSlot = slot
	self._aimHeldKey = heldKey == true
	self._aimToken += 1
	local token = self._aimToken

	-- THE LINE STARTS ON THE CURSOR: the character faces it in this frame,
	-- and AimController lerps after it from here (it tracks while
	-- IsAiming). Without the snap the line swept round from wherever the
	-- character happened to be facing.
	local aimController = Blitz.OptionalController("AimController") :: any
	if aimController then
		aimController:SnapFacingToCursor()
	end

	if self._aimHeldKey then
		-- Shown only if the key is still down after the hold.
		self._aimIndicatorShown = false
		task.delay(AIM_INDICATOR_HOLD_SECONDS, function()
			if self._aimToken == token and self._aimingSlot == slot and not self._aimIndicatorShown then
				self._aimIndicatorShown = true
				self:_setIndicator(slot, true)
			end
		end)
	else
		self._aimIndicatorShown = true
		self:_setIndicator(slot, true)
	end

	self._aimWatch = RunService.Heartbeat:Connect(function()
		-- Anything that would block the cast mid-aim (dodge, death,
		-- dialogue, respawn) drops the aim rather than leaving a stale
		-- indicator.
		local character = Players.LocalPlayer.Character
		if not character or not character.Parent or PlayerStateController:GeneralActionEnabled() == false then
			self:CancelAim()
		end
	end)
end

function CastModeController._closeAim(self: typeof(CastModeController)): number?
	local slot = self._aimingSlot
	if slot == nil then
		return nil
	end
	self._aimingSlot = nil
	self._aimHeldKey = false
	self._aimToken += 1
	if self._aimWatch then
		self._aimWatch:Disconnect()
		self._aimWatch = nil
	end
	if self._aimIndicatorShown then
		self._aimIndicatorShown = false
		self:_setIndicator(slot, false)
	end
	return slot
end

function CastModeController.CancelAim(self: typeof(CastModeController))
	self:_closeAim()
end

-- Fires the aimed spell. CastArcane re-runs the gates itself, so a spell
-- that became uncastable during the aim is still refused there.
function CastModeController.FireAim(self: typeof(CastModeController))
	local slot = self:_closeAim()
	if slot ~= nil then
		ArcaneController:CastArcane(slot)
	end
end

--[ Public: input entry points ]--

-- Spell key pressed / released (from UserInputController's 3 / 4 binds).
function CastModeController.OnSpellKey(self: typeof(CastModeController), slot: number, inputState: Enum.UserInputState)
	if not self:_normalCastActive() then
		if inputState == Enum.UserInputState.Begin then
			ArcaneController:CastArcane(slot)
		end
		return
	end

	-- Press arms (or cancels an open aim -- see BeginAim); RELEASE FIRES
	-- the aim that same key armed. A release with no such aim open (it was
	-- cancelled by a right-click, Escape or another spell key, fired by a
	-- left-click, or never armed) does nothing.
	if inputState == Enum.UserInputState.Begin then
		self:BeginAim(slot, true)
	elseif inputState == Enum.UserInputState.End then
		if self._aimingSlot == slot and self._aimHeldKey then
			self:FireAim()
		end
	end
end

-- Toolbar slot clicked. Normal Cast: arms the spell (the click that got us
-- here was on UI, so it can't double as the firing click) -- or cancels an
-- open aim, same as a spell key. The next left-click on the world fires.
-- Otherwise: plain cast, as always.
function CastModeController.OnToolbarSlotClicked(self: typeof(CastModeController), slot: number)
	if self:_normalCastActive() then
		self:BeginAim(slot)
	else
		ArcaneController:CastArcane(slot)
	end
end

--[ Lifecycle ]--

function CastModeController._applyProfile(self: typeof(CastModeController), profile: { [string]: any }?)
	local settings = profile and profile.Settings
	local saved = settings and settings.QuickCast
	if typeof(saved) ~= "boolean" then
		return
	end
	if saved ~= self._quickCast then
		self._quickCast = saved
		self.Signals.OnCastModeChanged:Fire(saved)
	end
end

function CastModeController.Start(self: typeof(CastModeController))
	-- Saved preference: whatever snapshot is already here, then every push
	-- (the join-time snapshot may land after Start).
	self:_applyProfile(DataController:GetProfileData())
	DataController.Signals.OnProfileChanged:Connect(function(profile)
		self:_applyProfile(profile)
	end)

	-- Mobile drops any open aim (the topbar button itself is owned and
	-- platform-gated by TopBarInterface).
	InputPlatformController.OnInputPlatformChanged:Connect(function()
		if InputPlatformController:IsMobilePlatform() then
			self:CancelAim()
		end
	end)

	-- Fire / cancel inputs while aiming. Only WORLD clicks count
	-- (gameProcessedEvent = a click on UI, e.g. the toolbar).
	UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
		if self._aimingSlot == nil or gameProcessedEvent then
			return
		end
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			self:FireAim()
		elseif input.UserInputType == Enum.UserInputType.MouseButton2 or input.KeyCode == Enum.KeyCode.Escape then
			self:CancelAim()
		end
	end)
end

return CastModeController
