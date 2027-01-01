--!strict
--[[
	Module: TutorialController.lua (Dungeons)
	Description:
	The first-run tutorial's client half (TutorialData, 2026-12-22). Idle
	unless the workspace attribute TutorialData.RUN_ATTRIBUTE is set
	(TutorialService).

	  * The objective: TutorialService's objective attributes become a
	    pinned objective on the quest tracker
	    (QuestInterfaceController:SetObjective), which plays its "Complete!"
	    animation each time the step moves on. Its target ObjectValue feeds
	    the guide trail (GuideBeamController); in an event room
	    EventGuideController's own target leads, and the tutorial's comes
	    back when that one empties.
	  * The lessons, one per combat room, in order (TutorialData.Lessons):
	    SPREAD OUT since 2026-12-25 (the user's call: all three came close
	    together, mid-fight): switch weapons in the quiet after the first
	    relic is picked (WEAPON_AFTER_RELIC; else after the first barricade
	    breaks, else LESSON_DELAY into a fight), roll in the first fight
	    (the moment an enemy near them starts an attack, else at
	    ROLL_FALLBACK), cast in the SECOND fight (LESSON_DELAY in). During
	    one, every input but the prompted one is held (holdStill). Every lesson runs, even for a player who has done
	    the action already (2026-12-23, the user's call). Each is a QUICK
	    TIME EVENT: QTE_SECONDS to do it, a bar draining on its card, then
	    the game goes on regardless. A lesson asks the server to freeze the game (TutorialFreeze:
	    the time scale drops, so the world also greys), dims the screen
	    around the button that does it (the keyboard slot, or the mobile
	    button) and waits for them to do it, then lets the game go.
	  * The relic lesson on the first offer PAUSES the game (2026-12-23):
	    the world freezes and greys, the cards and their countdown sit
	    dimmed under a veil that takes no input, and the pick's clock stops
	    on both sides until Continue (_showPausedCard).
	  * The event card (EVENT_CARD_DELAY into the event room), the boss
	    card (when the boss room's lobby opens; its countdown waits for
	    Continue, EncounterService:SetLobbyHeld) pause the same way
	    (2026-12-23; an extract card too, as the portal rose, until
	    2026-12-25, when extraction left the game). The saved-death
	    card does not pause.
	  * "Skip tutorial" on a lesson: TutorialSkip, and everything stops.
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local Lighting = game:GetService("Lighting")
local ProximityPromptService = game:GetService("ProximityPromptService")
local ContextActionService = game:GetService("ContextActionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

--[ Imports ]--

local AimController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.AimController)
local ArcaneController = require(ReplicatedStorage.Controllers.ArcaneController)
local DodgeController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.DodgeController)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local GuideBeamController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.GuideBeamController)
local InputPlatformController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.InputPlatformController)
local ToolBarController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.ToolBarController)
local MobileActionButtonInterface =
	require(ReplicatedStorage.Submodules.Core.Source.Interfaces.MobileActionButtonInterface)
local QuestInterfaceController = require(ReplicatedStorage.Submodules.Core.Source.Interfaces.QuestInterfaceController)
local RelicOfferInterfaceController = require(ReplicatedStorage.Interfaces.RelicOfferInterfaceController)
local EncounterLobbyInterfaceController = require(ReplicatedStorage.Interfaces.EncounterLobbyInterfaceController)
local TutorialNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Tutorial)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local TutorialData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TutorialData)
local Theme = require(ReplicatedStorage.Submodules.Core.Source.Interfaces.PlayInterfaceController.ReactComponents.Theme)
local uiSound = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.uiSound)

--[ Constants ]--

-- Seconds into a combat room before the weapon and spell lessons.
local LESSON_DELAY = 6
-- The roll lesson: watch for an attack from this far in, within this
-- range, and fall back to a timer if none comes.
local ROLL_WATCH_AFTER = 2
local ROLL_WATCH_STUDS = 18
local ROLL_FALLBACK = 14
-- A lesson is a quick-time event: the game goes on after this long
-- (2026-12-23, the user's call: 35 s, long enough that the slowed
-- character fell back to idle).
local QTE_SECONDS = 5
-- The weapon lesson: this long after the first barricade breaks (not
-- mid-fight in the room).
-- ONLY then since 2026-12-26 (the user's report: it came up right after
-- the first relic, while they still stood at the barricade with nothing
-- to use a weapon on; 2.5 s after the relic pick from 2026-12-25). 2 s
-- until that day.
local WEAPON_AFTER_BARRICADE = 1
-- The spell lesson waits for this fight (the roll has the first).
local SPELL_FROM_FIGHT = 2
local LESSON_POLL = 0.1
-- The cards: how long one stays without "Got it".
local CARD_SECONDS = 10
-- The grace (2026-12-23, the user's call): a card's buttons take no click
-- for this long after it appears, and a lesson takes no action for this
-- long after it starts, so a click already on its way does not skip it.
local GRACE_SECONDS = 1
-- The share of the screen, from the left, a mobile roll lesson leaves
-- free for the movement stick.
local STICK_SIDE_SHARE = 0.45
-- The event card: this long after entering the event room, a pause like
-- the relic one (2026-12-23, the user's call: it showed beside the
-- fountain, without a pause; its spotlight on the fountain was dropped the
-- same day).
-- 2 until 2026-12-26 (the user's call: a little sooner).
local EVENT_CARD_DELAY = 1.25
-- Seconds from the first gear pickup to the gear card.
local GEAR_CARD_DELAY = 1
-- Game seconds from the boss lobby opening to its card: the room's
-- vending machine has landed by then (RelicMachine: 0.85 s).
local BOSS_CARD_DELAY = 1

local EVENT_GUIDE_VALUE = "EventGuideTarget"
local COMBAT_CONTROL_TAG = "MobileCombatControl"

local GOLD = Color3.fromRGB(255, 170, 0)
local PANEL_COLOR = Color3.fromRGB(22, 18, 30)
local DIM_TRANSPARENCY = 0.35
-- The relic lesson's veil over the cards: dark enough to read as paused,
-- light enough to see the cards and the stopped countdown through.
local PAUSE_VEIL_TRANSPARENCY = 0.4
-- Every pause card blurs the world behind it (2026-12-23, the user's
-- call). ScreenGuis are never blurred, so the card stays sharp; nor is
-- the relic hand (AlwaysOnTop SurfaceGuis: it left AlwaysOnTop for the
-- blur until 2026-12-25, which drew its cards black).
local PAUSE_BLUR_SIZE = 16
local SPOT_PADDING = 6
-- MINIMAL (2026-12-23, the user's call): a lighter panel with a faint
-- edge instead of the gold frame, tighter, smaller type.
local CARD_WIDTH = 330
local DESIGN_HEIGHT = 720
local GREY_SATURATION = -0.75
local FADE_INFO = TweenInfo.new(0.25, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
local PULSE_INFO = TweenInfo.new(0.6, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true)

--[ Controller ]--

local TutorialController = {
	Name = "TutorialController",
	Dependencies = {
		QuestInterfaceController,
		GuideBeamController,
		InputPlatformController,
		ToolBarController,
		DodgeController,
		ArcaneController,
		RelicOfferInterfaceController,
		MobileActionButtonInterface,
	} :: { any },

	_active = false,
	_skipped = false,
	_lessonIndex = 1,
	-- When this fight began, and when the last lesson ended (os.clock()).
	_combatSince = nil :: number?,
	_lastLessonEnd = 0,
	_busy = false,
	_did = { weapon = false, roll = false, spell = false } :: { [string]: boolean },
	_firstTool = nil :: number?,
	-- The toolbar slot in hand (1 sword, 2 bow).
	_tool = 1,
	-- The objective last shown, and when the first barricade broke.
	_lastObjective = nil :: string?,
	_barricadeBrokenAt = nil :: number?,
	-- When the first relic was picked (the weapon lesson's cue), and how
	-- many fights have started (the spell lesson waits for the second).
	_relicPickedAt = nil :: number?,
	_fights = 0,
	_cardsShown = {} :: { [string]: boolean },
	_gui = nil :: ScreenGui?,
	_closeCard = nil :: (() -> ())?,
}

--[ Helpers ]--

local localPlayer = Players.LocalPlayer

local function rootOf(): BasePart?
	local character = localPlayer.Character
	return character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
end

-- The hole's corner radius (px): the target's own rounding, padded out
-- with the hole, so the ring follows the button's shape.
local function cornerRadiusOf(target: GuiObject?): number
	if not target then
		return SPOT_PADDING
	end
	local side = math.min(target.AbsoluteSize.X, target.AbsoluteSize.Y)
	local corner = target:FindFirstChildOfClass("UICorner")
	if not corner then
		-- The mobile action buttons are round images with no corner: a
		-- circle round them.
		return if target:IsA("ImageButton") or target:IsA("ImageLabel") then side * 0.5 + SPOT_PADDING else SPOT_PADDING
	end
	return corner.CornerRadius.Scale * side + corner.CornerRadius.Offset + SPOT_PADDING
end

-- The screen rectangle around `targets`, in `screen`'s space, or nil
-- when none is on screen. Measured from the overlay's own origin
-- (2026-12-23: adding the inset by the target's IgnoreGuiInset put the
-- ring 58 px high, since an inset-ignoring gui's origin is at -58).
local function rectOf(targets: { GuiObject }, screen: ScreenGui): (Vector2?, Vector2?)
	local minimum, maximum
	local origin = screen.AbsolutePosition
	for _, target in targets do
		if target.Parent and target.AbsoluteSize.X > 0 and target.Visible then
			local low = target.AbsolutePosition - origin
			local high = low + target.AbsoluteSize
			minimum = if minimum then minimum:Min(low) else low
			maximum = if maximum then maximum:Max(high) else high
		end
	end
	if not minimum or not maximum then
		return nil, nil
	end
	local pad = Vector2.new(SPOT_PADDING, SPOT_PADDING)
	return minimum - pad, maximum + pad
end

local function toolbarSlots(): { [number]: GuiObject }
	local slots = {}
	local gui = localPlayer.PlayerGui:FindFirstChild("ToolBarInterface")
	local bar = gui and gui:FindFirstChild("ToolBarFrame", true)
	if bar then
		for _, child in bar:GetChildren() do
			if child:IsA("GuiObject") then
				slots[child.LayoutOrder] = child
			end
		end
	end
	return slots
end

local function mobileButton(name: string): GuiObject?
	local gui = localPlayer.PlayerGui:FindFirstChild("MobileActionButtonInterface")
	local found = gui and gui:FindFirstChild(name, true)
	return if found and found:IsA("GuiObject") then found else nil
end

-- The first arcane stick (the place file tags them COMBAT_CONTROL_TAG).
local function mobileSpellStick(): GuiObject?
	local best: GuiObject? = nil
	for _, instance in CollectionService:GetTagged(COMBAT_CONTROL_TAG) do
		if instance:IsA("GuiObject") and instance:IsDescendantOf(localPlayer.PlayerGui) then
			if not best or instance.Name < best.Name then
				best = instance
			end
		end
	end
	return best
end

-- The weapon slot NOT in hand, and its name.
local WEAPON_NAMES = { "sword", "bow" }
local function otherWeapon(inHand: number): (number, string)
	local other = if inHand == 2 then 1 else 2
	return other, WEAPON_NAMES[other]
end

-- What a lesson spotlights on this device. `inHand`: the weapon slot held.
local function lessonTargets(id: string, inHand: number): { GuiObject }
	local mobile = InputPlatformController:IsMobilePlatform()
	local slots = toolbarSlots()
	local targets: { GuiObject } = {}
	-- The plate a player sees (2026-12-23): a toolbar slot's ContainerFrame,
	-- not its layout box, which sits off it, so the ring was misplaced.
	local function add(target: GuiObject?)
		if target then
			local plate = target:FindFirstChild("ContainerFrame")
			table.insert(targets, if plate and plate:IsA("GuiObject") then plate else target)
		end
	end
	if id == "weapon" then
		if mobile then
			add(mobileButton("SwapWeapon"))
		end
		if #targets == 0 then
			-- Both slots (2026-12-23, the user's call); the line names the one
			-- to press.
			local _ = inHand
			add(slots[1])
			add(slots[2])
		end
	elseif id == "roll" then
		if mobile then
			add(mobileButton("RollButton"))
		end
		if #targets == 0 then
			local gui = localPlayer.PlayerGui:FindFirstChild("ToolBarInterface")
			local dodge = gui and gui:FindFirstChild("DodgeStackFrame", true)
			add(if dodge and dodge:IsA("GuiObject") then dodge else nil)
		end
	elseif id == "spell" then
		if mobile then
			add(mobileSpellStick())
		end
		if #targets == 0 then
			add(slots[3])
		end
	end
	return targets
end

local function label(props: { [string]: any }): TextLabel
	local text = Instance.new("TextLabel")
	text.AutomaticSize = Enum.AutomaticSize.Y
	text.BackgroundTransparency = 1
	text.RichText = true
	text.Size = UDim2.fromScale(1, 0)
	text.TextWrapped = true
	text.TextXAlignment = Enum.TextXAlignment.Left
	for key, value in props do
		(text :: any)[key] = value
	end
	return text
end

--[ Overlay ]--

function TutorialController._screen(self: typeof(TutorialController)): ScreenGui
	local gui = self._gui
	if gui and gui.Parent then
		return gui
	end
	local created = Instance.new("ScreenGui")
	created.Name = "TutorialOverlay"
	created.DisplayOrder = 300
	created.IgnoreGuiInset = true
	created.ResetOnSpawn = false
	created.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	created.Parent = localPlayer.PlayerGui
	self._gui = created
	return created
end

-- A card: title, lines, an optional extra line and buttons. Returns the
-- frame (placed by the caller) and a close function.
function TutorialController._card(
	self: typeof(TutorialController),
	title: string,
	lines: { string },
	extra: string?,
	buttons: { { text: string, primary: boolean, onClick: () -> () } }
): (Frame, () -> ())
	local screen = self:_screen()
	local card = Instance.new("Frame")
	card.AutomaticSize = Enum.AutomaticSize.Y
	card.BackgroundColor3 = PANEL_COLOR
	card.BackgroundTransparency = 0.15
	card.Size = UDim2.fromOffset(CARD_WIDTH, 0)
	card.ZIndex = 10
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 10)
	corner.Parent = card
	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.new(1, 1, 1)
	stroke.Thickness = 1
	stroke.Transparency = 0.88
	stroke.Parent = card
	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, 12)
	padding.PaddingBottom = UDim.new(0, 12)
	padding.PaddingLeft = UDim.new(0, 16)
	padding.PaddingRight = UDim.new(0, 16)
	padding.Parent = card
	local layout = Instance.new("UIListLayout")
	layout.Padding = UDim.new(0, 4)
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Parent = card
	local scale = Instance.new("UIScale")
	scale.Scale = math.clamp(screen.AbsoluteSize.Y / DESIGN_HEIGHT, 0.6, 1.2)
	scale.Parent = card

	label({
		FontFace = Theme.FONT_HEAVY,
		LayoutOrder = 1,
		Text = title,
		TextColor3 = GOLD,
		TextSize = 18,
		ZIndex = 11,
	}).Parent =
		card
	for index, line in lines do
		label({
			FontFace = Theme.FONT_BOLD,
			LayoutOrder = 1 + index,
			Text = line,
			TextColor3 = Theme.TEXT_COLOR,
			TextSize = 14,
			ZIndex = 11,
		}).Parent =
			card
	end
	if extra then
		label({
			FontFace = Theme.FONT_BOLD,
			LayoutOrder = 50,
			Text = extra,
			TextColor3 = Theme.DESCRIPTION_COLOR,
			TextSize = 13,
			ZIndex = 11,
		}).Parent =
			card
	end
	if #buttons > 0 then
		local row = Instance.new("Frame")
		row.BackgroundTransparency = 1
		row.LayoutOrder = 100
		row.Size = UDim2.new(1, 0, 0, 30)
		row.ZIndex = 11
		local rowLayout = Instance.new("UIListLayout")
		rowLayout.FillDirection = Enum.FillDirection.Horizontal
		rowLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
		rowLayout.Padding = UDim.new(0, 10)
		rowLayout.VerticalAlignment = Enum.VerticalAlignment.Center
		rowLayout.Parent = row
		for index, spec in buttons do
			local button = Instance.new("TextButton")
			button.AutoButtonColor = true
			button.BackgroundColor3 = if spec.primary then GOLD else PANEL_COLOR
			button.BackgroundTransparency = if spec.primary then 0 else 1
			button.FontFace = Theme.FONT_HEAVY
			button.LayoutOrder = index
			button.Size = UDim2.fromOffset(if spec.primary then 96 else 110, 26)
			button.Text = spec.text
			button.TextColor3 = if spec.primary then PANEL_COLOR else Theme.DESCRIPTION_COLOR
			button.TextSize = if spec.primary then 14 else 12
			button.ZIndex = 12
			local buttonCorner = Instance.new("UICorner")
			buttonCorner.CornerRadius = UDim.new(0, 6)
			buttonCorner.Parent = button
			local shownAt = os.clock()
			button.Activated:Connect(function()
				if os.clock() - shownAt < GRACE_SECONDS then
					return
				end
				uiSound:PlayClick()
				spec.onClick()
			end)
			button.Parent = row
		end
		row.Parent = card
	end
	card.Parent = screen

	local closed = false
	local function close()
		if closed then
			return
		end
		closed = true
		card:Destroy()
	end
	uiSound:PlayOpen()
	return card, close
end

-- The dim with a hole around `targets` (whole screen when none shows) and
-- a pulsing ring on it; the card sits beside the hole. Follows the targets
-- every frame. Returns a close function.
--
-- ONE piece (2026-12-23, the user's call: four frames left a seam line
-- across the screen and square corners round a rounded button): the hole
-- is a transparent frame whose border stroke, thick enough to cover the
-- screen, is the dim, so the hole takes the button's own rounded corners
-- and the ring sits exactly on its edge.
-- `block` (mobile, 2026-12-25: on a phone every button still worked under
-- a lesson, the keyboard's sink does nothing there): invisible plates
-- swallow every touch outside the spotlit control, and for the first
-- GRACE_SECONDS the control itself. "right" leaves the left of the screen
-- free, for the movement stick (the roll lesson's steering).
function TutorialController._spotlight(
	self: typeof(TutorialController),
	targets: { GuiObject },
	card: Frame,
	block: ("all" | "right")?
): () -> ()
	local screen = self:_screen()
	local radius = cornerRadiusOf(targets[1])

	local plates: { TextButton } = {}
	local plug: TextButton? = nil
	if block then
		for index = 1, 5 do
			local plate = Instance.new("TextButton")
			plate.Name = "SpotlightBlock"
			plate.Text = ""
			plate.AutoButtonColor = false
			plate.BackgroundTransparency = 1
			plate.Active = true
			plate.ZIndex = 1
			plate.Visible = false
			plate.Parent = screen
			plates[index] = plate
		end
		plug = plates[5]
		task.delay(GRACE_SECONDS, function()
			if plug then
				plug:Destroy()
			end
			plug = nil
		end)
	end

	local hole = Instance.new("Frame")
	hole.Name = "SpotlightDim"
	hole.BackgroundTransparency = 1
	hole.ZIndex = 1
	local holeCorner = Instance.new("UICorner")
	holeCorner.CornerRadius = UDim.new(0, radius)
	holeCorner.Parent = hole
	local shade = Instance.new("UIStroke")
	shade.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	shade.Color = Color3.new(0, 0, 0)
	shade.LineJoinMode = Enum.LineJoinMode.Round
	shade.Transparency = 1
	shade.Parent = hole
	hole.Parent = screen
	TweenService:Create(shade, FADE_INFO, { Transparency = DIM_TRANSPARENCY }):Play()

	local ring = Instance.new("Frame")
	ring.Name = "SpotlightRing"
	ring.BackgroundTransparency = 1
	ring.ZIndex = 2
	local ringCorner = Instance.new("UICorner")
	ringCorner.CornerRadius = UDim.new(0, radius)
	ringCorner.Parent = ring
	local ringStroke = Instance.new("UIStroke")
	ringStroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	ringStroke.Color = GOLD
	ringStroke.Thickness = 2
	ringStroke.Parent = ring
	ring.Parent = screen
	TweenService:Create(ringStroke, PULSE_INFO, { Transparency = 0.6, Thickness = 4 }):Play()

	local function place()
		local size = screen.AbsoluteSize
		shade.Thickness = (size.X + size.Y) * 2
		local low, high = rectOf(targets, screen)
		if not low or not high then
			hole.Position = UDim2.fromOffset(size.X * 0.5, size.Y * 0.5)
			hole.Size = UDim2.fromOffset(0, 0)
			ring.Visible = false
			card.AnchorPoint = Vector2.new(0.5, 0.5)
			card.Position = UDim2.fromScale(0.5, 0.4)
			return
		end
		hole.Position = UDim2.fromOffset(low.X, low.Y)
		hole.Size = UDim2.fromOffset(high.X - low.X, high.Y - low.Y)
		if block then
			-- Four plates round the hole (left, right, above, below), from
			-- `left` across: the stick's side stays free when asked.
			local left = if block == "right" then math.min(size.X * STICK_SIDE_SHARE, low.X) else 0
			local function put(plate: TextButton, x0: number, y0: number, x1: number, y1: number)
				plate.Visible = x1 > x0 and y1 > y0
				plate.Position = UDim2.fromOffset(x0, y0)
				plate.Size = UDim2.fromOffset(math.max(x1 - x0, 0), math.max(y1 - y0, 0))
			end
			put(plates[1], left, 0, low.X, size.Y)
			put(plates[2], high.X, 0, size.X, size.Y)
			put(plates[3], low.X, 0, high.X, low.Y)
			put(plates[4], low.X, high.Y, high.X, size.Y)
			if plug then
				put(plug, low.X, low.Y, high.X, high.Y)
			end
		end
		ring.Visible = true
		ring.Position = hole.Position
		ring.Size = hole.Size
		-- The card above the hole when there is room, else to its left.
		local cardHeight = card.AbsoluteSize.Y
		if low.Y > cardHeight + 30 then
			card.AnchorPoint = Vector2.new(0.5, 1)
			local half = card.AbsoluteSize.X * 0.5 + 10
			local x = math.clamp((low.X + high.X) * 0.5, half, math.max(size.X - half, half))
			card.Position = UDim2.fromOffset(x, low.Y - 18)
		else
			card.AnchorPoint = Vector2.new(1, 0.5)
			card.Position = UDim2.fromOffset(low.X - 20, (low.Y + high.Y) * 0.5)
		end
	end
	place()
	local connection = RunService.RenderStepped:Connect(place)

	local closed = false
	return function()
		if closed then
			return
		end
		closed = true
		connection:Disconnect()
		for _, plate in plates do
			plate:Destroy()
		end
		plug = nil
		ring:Destroy()
		local fade = TweenService:Create(shade, FADE_INFO, { Transparency = 1 })
		fade.Completed:Once(function()
			hole:Destroy()
		end)
		fade:Play()
	end
end

-- Holds the character for a pause or a lesson: every key and click is
-- sunk but the ones let through, and the body does not turn.
-- REWORKED 2026-12-25 (the user's reports: after a pause they stood
-- still with W held, their run animation cut; and a roll under the
-- lesson went forward whatever they steered). The movement controls
-- stay ON and the movement keys always pass, so what is held is still
-- held when the pause ends and the roll reads the real steering. The
-- world's slow-down already holds the body (its WalkSpeed is scaled
-- with everything else, so the run plays on, all but still); only when
-- the world is NOT slowed (its freezes used up) is the move zeroed here.
-- The facing is frozen through AimController, so WASD cannot spin them.
-- `allow` (a lesson): the keys the lesson asks for pass too. A gamepad
-- is left alone there, so its player can still do the prompted move.
-- `steer` (the roll lesson): with the world unslowed and the move zeroed,
-- the steering is still handed to the dodge (DodgeController
-- .MoveDirectionOverride).
local PAUSE_SINK_ACTION = "TutorialPauseSink"
local PAUSE_HOLD_STEP = "TutorialPauseHold"
-- How fast the body's move follows the steering, per second of game time.
local MOVE_FOLLOW_PER_SECOND = 14
local STEER_KEYS = {
	Enum.KeyCode.W,
	Enum.KeyCode.A,
	Enum.KeyCode.S,
	Enum.KeyCode.D,
	Enum.KeyCode.Up,
	Enum.KeyCode.Down,
	Enum.KeyCode.Left,
	Enum.KeyCode.Right,
}
local function holdStill(allow: { Enum.KeyCode }?, steer: boolean?): () -> ()
	local playerScripts = localPlayer:FindFirstChild("PlayerScripts")
	local playerModule = playerScripts and playerScripts:FindFirstChild("PlayerModule")
	local controls: any = nil
	if playerModule then
		pcall(function()
			controls = (require :: any)(playerModule):GetControls()
		end)
	end
	AimController.FacingFrozen = true
	local steered: Vector3? = nil
	if steer then
		DodgeController.MoveDirectionOverride = function(): Vector3?
			return steered
		end
	end
	local function sink(_name: string, _state: Enum.UserInputState, input: InputObject)
		if table.find(STEER_KEYS, input.KeyCode) or (allow and table.find(allow, input.KeyCode)) then
			return Enum.ContextActionResult.Pass
		end
		return Enum.ContextActionResult.Sink
	end
	if allow then
		ContextActionService:BindActionAtPriority(
			PAUSE_SINK_ACTION,
			sink,
			false,
			Enum.ContextActionPriority.High.Value + 100,
			Enum.UserInputType.Keyboard,
			Enum.UserInputType.MouseButton1,
			Enum.UserInputType.MouseButton2
		)
	else
		ContextActionService:BindActionAtPriority(
			PAUSE_SINK_ACTION,
			sink,
			false,
			Enum.ContextActionPriority.High.Value + 100,
			Enum.UserInputType.Keyboard,
			Enum.UserInputType.Gamepad1,
			Enum.UserInputType.MouseButton1,
			Enum.UserInputType.MouseButton2
		)
	end
	-- Every frame, after the control scripts have written their move.
	-- THE MOVE LAGS WITH THE WORLD (2026-12-25, the user's report: tapping
	-- A and D under a pause flipped the character at once, the one thing
	-- on screen still answering in real time). The move the body is given
	-- chases the steering at MOVE_FOLLOW_PER_SECOND on the GAME's clock, so
	-- at 8% speed a change of direction takes about a second to come
	-- through, and the roll alone reads the real steering.
	local applied: Vector3? = nil
	RunService:BindToRenderStep(PAUSE_HOLD_STEP, Enum.RenderPriority.Input.Value + 1, function(realDelta: number)
		steered = nil
		local character = localPlayer.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if not humanoid then
			return
		end
		-- Where they are steering, in the world (the control scripts'
		-- move vector is relative to the camera).
		local wanted = Vector3.zero
		if controls then
			local ok, move = pcall(function()
				return controls:GetMoveVector()
			end)
			local camera = workspace.CurrentCamera
			if ok and typeof(move) == "Vector3" and move.Magnitude > 0.1 and camera then
				local world = camera.CFrame:VectorToWorldSpace(move)
				local flat = Vector3.new(world.X, 0, world.Z)
				if flat.Magnitude > 0.01 then
					wanted = flat.Unit
				end
			end
		end
		if steer and wanted.Magnitude > 0 then
			steered = wanted
		end
		if not GameClock.IsSlowed() then
			-- No slow-down to hold them (its freezes used up): stood still.
			humanoid:Move(Vector3.zero, false)
			return
		end
		local current = applied or humanoid.MoveDirection
		local alpha = 1 - math.exp(-MOVE_FOLLOW_PER_SECOND * GameClock.Dt(realDelta))
		current = current:Lerp(wanted, alpha)
		applied = current
		humanoid:Move(current, false)
	end)
	return function()
		RunService:UnbindFromRenderStep(PAUSE_HOLD_STEP)
		ContextActionService:UnbindAction(PAUSE_SINK_ACTION)
		AimController.FacingFrozen = false
		if steer then
			DodgeController.MoveDirectionOverride = nil
		end
	end
end

-- Greys the world (a local ColorCorrection) and lights `focus` up.
-- Returns the undo.
local function greyAround(focus: Instance?): () -> ()
	local grade = Instance.new("ColorCorrectionEffect")
	grade.Name = "TutorialGrade"
	grade.Saturation = 0
	grade.Parent = Lighting
	TweenService:Create(grade, FADE_INFO, { Saturation = GREY_SATURATION }):Play()
	local highlight: Highlight? = nil
	if focus then
		local light = Instance.new("Highlight")
		light.DepthMode = Enum.HighlightDepthMode.Occluded
		light.FillColor = Color3.fromRGB(255, 220, 140)
		light.FillTransparency = 0.8
		light.OutlineColor = GOLD
		light.Adornee = focus
		light.Parent = focus
		highlight = light
	end
	return function()
		local fade = TweenService:Create(grade, FADE_INFO, { Saturation = 0 })
		fade.Completed:Once(function()
			grade:Destroy()
		end)
		fade:Play()
		if highlight then
			highlight:Destroy()
		end
	end
end

--[ Cards ]--

-- A no-freeze card, once per kind. `focus` greys the world around it;
-- any of `closeOn` (signals) closes it early.
function TutorialController._showCard(
	self: typeof(TutorialController),
	kind: string,
	focus: Instance?,
	closeOn: { any }?
)
	if self._skipped or self._cardsShown[kind] then
		return
	end
	local spec = TutorialData.Cards[kind]
	if not spec then
		return
	end
	self._cardsShown[kind] = true
	if self._closeCard then
		self._closeCard()
	end
	local undoGrey = if focus then greyAround(focus) else nil
	local card, closeCard
	local function close()
		closeCard()
		if undoGrey then
			undoGrey()
			undoGrey = nil
		end
		if self._closeCard == close then
			self._closeCard = nil
		end
	end
	card, closeCard = self:_card(spec.title, spec.lines, nil, {
		{ text = "Got it", primary = true, onClick = close },
	})
	card.AnchorPoint = Vector2.new(0.5, 0)
	card.Position = UDim2.fromScale(0.5, 0.08)
	self._closeCard = close
	if closeOn then
		for _, signal in closeOn do
			signal:Once(close)
		end
	end
	task.delay(CARD_SECONDS, close)
end

-- THE RELIC LESSON (2026-12-23, the user's call): the game PAUSES under
-- it. The world freezes and greys, the relic cards and their countdown sit
-- dimmed under a veil that takes no input, and the card waits in the
-- middle, with no timer of its own, until Continue. The pick's clock stops
-- on both sides (TutorialFreeze -> RelicOfferService:PauseOffers, and
-- RelicOfferInterfaceController:SetTimerPaused) and runs on from there.
-- Every proximity prompt is put away and the character held still until
-- Continue (2026-12-23). `ownBackdrop`: the screen under the
-- card already dims the world (the relic hand), so no grey and no dim
-- veil are added on top; it greys its own hand while paused.
function TutorialController._showPausedCard(
	self: typeof(TutorialController),
	kind: string,
	closeOn: { any }?,
	ownBackdrop: boolean?
)
	if self._skipped or self._cardsShown[kind] then
		return
	end
	local spec = TutorialData.Cards[kind]
	if not spec then
		return
	end
	self._cardsShown[kind] = true
	if self._closeCard then
		self._closeCard()
	end
	TutorialNetwork.TutorialFreeze.Fire(true)
	RelicOfferInterfaceController:SetTimerPaused(true)
	local undoGrey: () -> () = if ownBackdrop then function() end else greyAround(nil)
	local promptsWere = ProximityPromptService.Enabled
	ProximityPromptService.Enabled = false
	local letGo = holdStill()
	local blur = Instance.new("BlurEffect")
	blur.Name = "TutorialPauseBlur"
	blur.Size = 0
	blur.Parent = Lighting
	TweenService:Create(blur, FADE_INFO, { Size = PAUSE_BLUR_SIZE }):Play()

	local veil = Instance.new("TextButton")
	veil.Name = "PauseVeil"
	veil.AutoButtonColor = false
	veil.BackgroundColor3 = Color3.new(0, 0, 0)
	veil.BackgroundTransparency = 1
	veil.BorderSizePixel = 0
	veil.Size = UDim2.fromScale(1, 1)
	veil.Text = ""
	veil.ZIndex = 1
	veil.Parent = self:_screen()
	-- The same veil over everything, the relic hand included (2026-12-25,
	-- the user's call: pause, one semi-transparent black frame over the
	-- lot, the card on top; it stayed clear over the hand before, which
	-- shaded its own cards and drew them black).
	TweenService:Create(veil, FADE_INFO, { BackgroundTransparency = PAUSE_VEIL_TRANSPARENCY }):Play()

	local closed = false
	local closeCard: () -> ()
	local function close()
		if closed then
			return
		end
		closed = true
		closeCard()
		ProximityPromptService.Enabled = promptsWere
		letGo()
		local unblur = TweenService:Create(blur, FADE_INFO, { Size = 0 })
		unblur.Completed:Once(function()
			blur:Destroy()
		end)
		unblur:Play()
		local fade = TweenService:Create(veil, FADE_INFO, { BackgroundTransparency = 1 })
		fade.Completed:Once(function()
			veil:Destroy()
		end)
		fade:Play()
		undoGrey()
		RelicOfferInterfaceController:SetTimerPaused(false)
		TutorialNetwork.TutorialFreeze.Fire(false)
		if self._closeCard == close then
			self._closeCard = nil
		end
	end
	local card
	card, closeCard = self:_card(spec.title, spec.lines, nil, {
		{ text = "Continue", primary = true, onClick = close },
	})
	card.AnchorPoint = Vector2.new(0.5, 0.5)
	card.Position = UDim2.fromScale(0.5, 0.5)
	self._closeCard = close
	if closeOn then
		for _, signal in closeOn do
			signal:Once(close)
		end
	end
end

--[ Lessons ]--

-- Runs lesson `lesson`: freeze, spotlight, wait for the action, let go.
function TutorialController._runLesson(self: typeof(TutorialController), lesson: TutorialData.Lesson)
	self._busy = true
	if self._closeCard then
		self._closeCard()
	end
	TutorialNetwork.TutorialFreeze.Fire(true)

	local mobile = InputPlatformController:IsMobilePlatform()
	local finished = false
	local closeCard, closeSpot
	-- Only the prompted move gets through while the lesson is up, and
	-- NOTHING during the grace (2026-12-25, the user's report: pressing 2
	-- did not end it. A press inside the grace swapped the weapon and was
	-- then discarded, which left the card asking for a key that no longer
	-- did anything). The key opens once the grace is over.
	local allow: { Enum.KeyCode } = {}
	local prompted: Enum.KeyCode
	-- The weapon in hand as the lesson opens, from the toolbar itself
	-- (2026-12-25, the user's report: they swapped and the lesson stayed.
	-- It waited for a swap EVENT after the grace, so a swap it missed or
	-- dropped left it stuck). The lesson is done the moment the weapon in
	-- hand is not this one, however it was swapped.
	local live = ToolBarController._activeToolIndex
	if live == 1 or live == 2 then
		self._tool = live
	end
	local startTool = self._tool
	if lesson.id == "weapon" then
		local other = otherWeapon(startTool)
		prompted = if other == 1 then Enum.KeyCode.One else Enum.KeyCode.Two
	elseif lesson.id == "roll" then
		prompted = Enum.KeyCode.Space
	else
		prompted = Enum.KeyCode.Three
	end
	local letGo = holdStill(allow, lesson.id == "roll")
	local function finish()
		if finished then
			return
		end
		finished = true
		letGo()
		closeSpot()
		closeCard()
		TutorialNetwork.TutorialFreeze.Fire(false)
		self._busy = false
		self._lastLessonEnd = os.clock()
	end
	local card
	local line = if mobile then lesson.mobile else lesson.keyboard
	if lesson.id == "weapon" then
		local other, name = otherWeapon(self._tool)
		line = if mobile then string.format(line, name) else string.format(line, tostring(other), name)
	end
	card, closeCard = self:_card(lesson.title, { line }, lesson.extra, {
		{
			text = "Skip tutorial",
			primary = false,
			onClick = function()
				finish()
				self:_skip()
			end,
		},
	})
	closeSpot = self:_spotlight(
		lessonTargets(lesson.id, self._tool),
		card,
		if mobile then (if lesson.id == "roll" then "right" else "all") else nil
	)
	-- The quick-time bar, draining over QTE_SECONDS (real time).
	local track = Instance.new("Frame")
	track.Name = "QuickTimeBar"
	track.BackgroundColor3 = Color3.new(1, 1, 1)
	track.BackgroundTransparency = 0.85
	track.BorderSizePixel = 0
	track.LayoutOrder = 50
	track.Size = UDim2.new(1, 0, 0, 4)
	track.ZIndex = 11
	local trackCorner = Instance.new("UICorner")
	trackCorner.CornerRadius = UDim.new(1, 0)
	trackCorner.Parent = track
	local fill = Instance.new("Frame")
	fill.BackgroundColor3 = GOLD
	fill.BorderSizePixel = 0
	fill.Size = UDim2.fromScale(1, 1)
	fill.ZIndex = 12
	local fillCorner = Instance.new("UICorner")
	fillCorner.CornerRadius = UDim.new(1, 0)
	fillCorner.Parent = fill
	fill.Parent = track
	track.Parent = card
	TweenService:Create(fill, TweenInfo.new(QTE_SECONDS, Enum.EasingStyle.Linear), { Size = UDim2.fromScale(0, 1) })
		:Play()

	local before = self._did[lesson.id]
	self._did[lesson.id] = false
	local started = os.clock()
	task.spawn(function()
		local open = false
		while not finished and os.clock() - started < QTE_SECONDS do
			if not open and os.clock() - started >= GRACE_SECONDS then
				-- The grace is over: an action already on its way before
				-- it is dropped, and the prompted key opens.
				open = true
				self._did[lesson.id] = false
				table.insert(allow, prompted)
			end
			if open and (self._did[lesson.id] or (lesson.id == "weapon" and self._tool ~= startTool)) then
				self._did[lesson.id] = true
				break
			end
			task.wait(LESSON_POLL)
		end
		if not self._did[lesson.id] then
			self._did[lesson.id] = before
		end
		finish()
	end)
end

-- An enemy near the player has just started an attack.
local function enemyWindingUp(): boolean
	local root = rootOf()
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local mobs = ignore and ignore:FindFirstChild("Mobs")
	if not root or not mobs then
		return false
	end
	for _, mob in mobs:GetChildren() do
		if mob:IsA("Model") and mob:GetAttribute(Attributes.MobIsAttacking) == true then
			if (mob:GetPivot().Position - root.Position).Magnitude <= ROLL_WATCH_STUDS then
				return true
			end
		end
	end
	return false
end

-- Each poll: is it time for the next lesson?
function TutorialController._pollLesson(self: typeof(TutorialController))
	if self._skipped or self._busy then
		return
	end
	local lesson = TutorialData.Lessons[self._lessonIndex]
	if not lesson then
		return
	end
	-- The weapon lesson: shortly after the first barricade breaks, and
	-- never before it (the later lessons wait behind it).
	if lesson.id == "weapon" then
		if self._barricadeBrokenAt and os.clock() - self._barricadeBrokenAt >= WEAPON_AFTER_BARRICADE then
			self._lessonIndex += 1
			self:_runLesson(lesson)
		end
		return
	end
	-- The rest in a fight, each a while after the last one ended (2026-12-23:
	-- one per combat room before, so a short floor ran out of rooms before
	-- the spell lesson).
	local room = localPlayer:GetAttribute(TutorialData.COMBAT_ROOM_ATTRIBUTE)
	if type(room) ~= "number" or room <= 0 then
		self._combatSince = nil
		return
	end
	if not self._combatSince then
		self._combatSince = os.clock()
		self._fights += 1
	end
	local since = math.max(self._combatSince :: number, self._lastLessonEnd)
	local elapsed = os.clock() - since

	local due = false
	if lesson.id == "roll" then
		due = (elapsed >= ROLL_WATCH_AFTER and enemyWindingUp()) or elapsed >= ROLL_FALLBACK
	elseif lesson.id == "spell" then
		due = self._fights >= SPELL_FROM_FIGHT and elapsed >= LESSON_DELAY
	elseif elapsed >= LESSON_DELAY then
		due = true
	end
	if due then
		self._lessonIndex += 1
		self:_runLesson(lesson)
	end
end

--[ Objective ]--

-- THE CRYSTAL'S CUE (2026-12-26, the user's call: the trail alone did not
-- say "break this", and a pause card would be in the way): while "Break a
-- crystal" is the objective, the vein the trail leads to pulses in the
-- quest trail's gold (purple at first; gold, a fuller fill and a lower
-- arrow later that day, the user's call) with an arrow bobbing over it.
-- No pause. Both
-- are this client's own instances under the vein, so they go with it
-- when it breaks.
local CRYSTAL_CUE_COLOR = Color3.fromRGB(255, 205, 90)
local CRYSTAL_CUE_PULSE = TweenInfo.new(0.7, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true)
local CRYSTAL_CUE_ARROW_STUDS = 30
local CRYSTAL_CUE_ARROW_RISE = 1.2
local CRYSTAL_CUE_MAX_DISTANCE = 140
local crystalCue: { target: Instance, instances: { Instance } }? = nil

local function clearCrystalCue()
	local cue = crystalCue
	crystalCue = nil
	if cue then
		for _, instance in cue.instances do
			instance:Destroy()
		end
	end
end

function TutorialController._applyCrystalCue(self: typeof(TutorialController))
	local ours = localPlayer:FindFirstChild(TutorialData.TARGET_VALUE)
	local target = if ours and ours:IsA("ObjectValue") then ours.Value else nil
	local wanted = not self._skipped
		and localPlayer:GetAttribute(TutorialData.OBJECTIVE_ATTRIBUTE) == "crystal"
		and target ~= nil
		and (target:IsA("Model") or target:IsA("BasePart"))
	if not wanted or not target then
		clearCrystalCue()
		return
	end
	if crystalCue and crystalCue.target == target then
		return
	end
	clearCrystalCue()

	local highlight = Instance.new("Highlight")
	highlight.Name = "TutorialCrystalCue"
	highlight.Adornee = target
	highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	highlight.FillColor = CRYSTAL_CUE_COLOR
	highlight.OutlineColor = CRYSTAL_CUE_COLOR
	highlight.FillTransparency = 0.4
	highlight.OutlineTransparency = 0
	highlight.Parent = target
	TweenService:Create(highlight, CRYSTAL_CUE_PULSE, { FillTransparency = 0.75, OutlineTransparency = 0.3 }):Play()

	local height = if target:IsA("Model") then target:GetExtentsSize().Y else (target :: BasePart).Size.Y
	local rest = Vector3.new(0, height / 2 + 0.75, 0)
	local billboard = Instance.new("BillboardGui")
	billboard.Name = "TutorialCrystalArrow"
	billboard.Adornee = target
	billboard.AlwaysOnTop = true
	billboard.LightInfluence = 0
	billboard.MaxDistance = CRYSTAL_CUE_MAX_DISTANCE
	billboard.Size = UDim2.fromOffset(CRYSTAL_CUE_ARROW_STUDS, CRYSTAL_CUE_ARROW_STUDS)
	billboard.StudsOffsetWorldSpace = rest
	local arrow = Instance.new("TextLabel")
	arrow.Name = "Arrow"
	arrow.Size = UDim2.fromScale(1, 1)
	arrow.BackgroundTransparency = 1
	arrow.Font = Enum.Font.GothamBlack
	arrow.Text = "▼"
	arrow.TextScaled = true
	arrow.TextColor3 = CRYSTAL_CUE_COLOR
	arrow.TextStrokeColor3 = Color3.fromRGB(46, 30, 4)
	arrow.TextStrokeTransparency = 0.2
	arrow.Parent = billboard
	billboard.Parent = target
	TweenService:Create(billboard, CRYSTAL_CUE_PULSE, {
		StudsOffsetWorldSpace = rest + Vector3.new(0, CRYSTAL_CUE_ARROW_RISE, 0),
	}):Play()

	crystalCue = { target = target, instances = { highlight, billboard } }
end

function TutorialController._applyObjective(self: typeof(TutorialController))
	if self._skipped then
		return
	end
	local id = localPlayer:GetAttribute(TutorialData.OBJECTIVE_ATTRIBUTE)
	if self._lastObjective == "barricade" and id ~= "barricade" and not self._barricadeBrokenAt then
		self._barricadeBrokenAt = os.clock()
	end
	if self._lastObjective == "relic" and id ~= "relic" and not self._relicPickedAt then
		self._relicPickedAt = os.clock()
	end
	-- "Break a crystal" left unbroken (the player moved on): no "Complete!".
	local abandoned = self._lastObjective == "crystal"
		and id ~= "crystal"
		and localPlayer:GetAttribute(TutorialData.CRYSTAL_DONE_ATTRIBUTE) ~= true
	local completed: boolean? = if abandoned then false else nil
	self._lastObjective = if type(id) == "string" then id else nil
	self:_applyCrystalCue()
	local detail = localPlayer:GetAttribute(TutorialData.OBJECTIVE_DETAIL_ATTRIBUTE)
	local spec = if type(id) == "string" then TutorialData.Objectives[id] else nil
	if not spec or type(id) ~= "string" then
		QuestInterfaceController:SetObjective(nil, nil, nil, completed)
		return
	end
	local line = if type(detail) == "string" and detail ~= "" then detail else spec.description
	local progress = localPlayer:GetAttribute(TutorialData.OBJECTIVE_PROGRESS_ATTRIBUTE)
	local fraction = if type(progress) == "number" and progress >= 0 then progress else nil
	QuestInterfaceController:SetObjective(id, spec.title, line, completed, fraction)
end

-- The trail: the tutorial's target, unless an event room's guide leads.
function TutorialController._applyTrail(_self: typeof(TutorialController))
	local ours = localPlayer:FindFirstChild(TutorialData.TARGET_VALUE)
	local event = localPlayer:FindFirstChild(EVENT_GUIDE_VALUE)
	local eventTarget = if event and event:IsA("ObjectValue") then event.Value else nil
	if eventTarget then
		return
	end
	local target = if ours and ours:IsA("ObjectValue") then ours.Value else nil
	if target then
		GuideBeamController:PointTo(target)
	else
		GuideBeamController:Clear()
	end
end

--[ Skip ]--

function TutorialController._skip(self: typeof(TutorialController))
	if self._skipped then
		return
	end
	self._skipped = true
	TutorialNetwork.TutorialSkip.Fire(true)
	QuestInterfaceController:SetObjective(nil, nil, nil, false)
	GuideBeamController:Clear()
	self:_applyCrystalCue()
	if self._closeCard then
		self._closeCard()
	end
end

--[ Lifecycle ]--

function TutorialController._begin(self: typeof(TutorialController))
	if self._active then
		return
	end
	self._active = true

	-- What they've done on their own.
	ToolBarController.Signals.OnActiveToolUpdated:Connect(function(index: number)
		if index == 1 or index == 2 then
			self._tool = index
		end
		if self._firstTool == nil then
			self._firstTool = index
		elseif index ~= self._firstTool or self._busy then
			self._did.weapon = true
		end
	end)
	MobileActionButtonInterface.MobileSwapRequested:Connect(function()
		self._did.weapon = true
	end)
	DodgeController.Signals.OnDashRequested:Connect(function()
		self._did.roll = true
	end)
	ArcaneController.Signals.OnArcaneCasted:Connect(function()
		self._did.spell = true
	end)

	-- The objective and its trail.
	localPlayer:GetAttributeChangedSignal(TutorialData.OBJECTIVE_ATTRIBUTE):Connect(function()
		self:_applyObjective()
	end)
	localPlayer:GetAttributeChangedSignal(TutorialData.OBJECTIVE_DETAIL_ATTRIBUTE):Connect(function()
		self:_applyObjective()
	end)
	localPlayer:GetAttributeChangedSignal(TutorialData.OBJECTIVE_PROGRESS_ATTRIBUTE):Connect(function()
		self:_applyObjective()
	end)
	self:_applyObjective()
	task.spawn(function()
		local ours = localPlayer:WaitForChild(TutorialData.TARGET_VALUE, 60)
		if not ours or not ours:IsA("ObjectValue") then
			return
		end
		ours.Changed:Connect(function()
			if not self._skipped then
				self:_applyTrail()
			end
			self:_applyCrystalCue()
		end)
		self:_applyTrail()
		self:_applyCrystalCue()
		local event = localPlayer:WaitForChild(EVENT_GUIDE_VALUE, 60)
		if event and event:IsA("ObjectValue") then
			-- After EventGuideController's own handler has cleared it.
			event.Changed:Connect(function()
				task.defer(function()
					if not self._skipped then
						self:_applyTrail()
					end
				end)
			end)
		end
	end)

	-- The cards.
	-- The relic card comes up as the hand's deal lands, the moment the
	-- hand greys and fades under the pause (2026-12-23, the user's call:
	-- it came up first, over the cards still dealing in).
	RelicOfferInterfaceController.Signals.OnOffered:Connect(function(payload: any)
		if self._skipped or self._cardsShown.relic then
			return
		end
		local offerId = payload and payload.OfferId
		local opened, resolved
		opened = RelicOfferInterfaceController.Signals.OnHandOpened:Connect(function(openedId: any)
			if openedId ~= offerId then
				return
			end
			opened:Disconnect()
			resolved:Disconnect()
			self:_showPausedCard("relic", { RelicOfferInterfaceController.Signals.OnResolved }, true)
		end)
		resolved = RelicOfferInterfaceController.Signals.OnResolved:Connect(function(result: any)
			if result and result.OfferId == offerId then
				opened:Disconnect()
				resolved:Disconnect()
			end
		end)
	end)
	localPlayer:GetAttributeChangedSignal(TutorialData.SAVED_ATTRIBUTE):Connect(function()
		local saved = localPlayer:GetAttribute(TutorialData.SAVED_ATTRIBUTE)
		if type(saved) == "number" and saved > 0 then
			self:_showCard("saved", nil)
		end
	end)

	-- The boss card, BOSS_CARD_DELAY after the boss room's lobby opens
	-- (2026-12-25, the user's call: it came up at once and slowed the
	-- vending machine mid-fall; the machine lands 0.85 s in).
	local bossCardQueued = false
	EncounterLobbyInterfaceController.EncounterLobbyData:Observe(function(data: any)
		if type(data) == "table" and (data.kind == "Boss" or data.kind == "Miniboss") and not bossCardQueued then
			bossCardQueued = true
			GameClock.Delay(BOSS_CARD_DELAY, function()
				bossCardQueued = false
				if not self._skipped then
					self:_showPausedCard("boss")
				end
			end)
		end
	end)

	-- The lessons and the fountain card, polled.
	local eventEnteredAt: number? = nil
	local gearPickedAt: number? = nil
	task.spawn(function()
		while not self._skipped do
			self:_pollLesson()
			-- EVENT_CARD_DELAY into the event room (not from its door).
			local inEventRoom = localPlayer:GetAttribute(TutorialData.OBJECTIVE_ATTRIBUTE) == "event"
				and localPlayer:GetAttribute(TutorialData.OBJECTIVE_AHEAD_ATTRIBUTE) ~= true
			if self._cardsShown.event or not inEventRoom then
				eventEnteredAt = nil
			elseif not eventEnteredAt then
				eventEnteredAt = os.clock()
			elseif os.clock() - eventEnteredAt >= EVENT_CARD_DELAY and not self._busy and not self._closeCard then
				local event = localPlayer:FindFirstChild(EVENT_GUIDE_VALUE)
				local fountain = if event and event:IsA("ObjectValue") then event.Value else nil
				if fountain then
					self:_showPausedCard("event")
				end
			end
			-- The gear card: GEAR_CARD_DELAY after the first gear is picked
			-- up, fight or no fight (it pauses the game; it waited for the
			-- room to be cleared at first, which read as about 5 s late,
			-- the user's call 2026-12-27).
			if
				not self._cardsShown.gear
				and ((localPlayer:GetAttribute(Attributes.GearGained) :: number?) or 0) > 0
			then
				local pickedAt: number = gearPickedAt or os.clock()
				gearPickedAt = pickedAt
				if os.clock() - pickedAt >= GEAR_CARD_DELAY and not self._busy and not self._closeCard then
					self:_showPausedCard("gear")
				end
			end
			task.wait(LESSON_POLL)
		end
	end)
end

function TutorialController.Start(self: typeof(TutorialController))
	if workspace:GetAttribute(TutorialData.RUN_ATTRIBUTE) == true then
		self:_begin()
		return
	end
	local connection
	connection = workspace:GetAttributeChangedSignal(TutorialData.RUN_ATTRIBUTE):Connect(function()
		if workspace:GetAttribute(TutorialData.RUN_ATTRIBUTE) == true then
			connection:Disconnect()
			self:_begin()
		end
	end)
end

return TutorialController
