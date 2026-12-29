--[[
     Module: Container.lua
     Description:
     Props screen UI
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TextService = game:GetService("TextService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local React = require(ReplicatedStorage.Submodules.Core.Packages.React)
local RelicListFragment = require(script.Parent.RelicListFragment)
local RelicEntryContainer = require(script.Parent.RelicEntryContainer)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local ItemRarity = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ItemRarity)
local getRelicDescription = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Relic.getRelicDescription)
local tweenGui = require(ReplicatedStorage.Submodules.Core.Shared.Functions.UI.tweenGui)
local ShineRing = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.ShineRing)
local RarityColors = require(ReplicatedStorage.Submodules.Core.Shared.Data.RarityColors)
local getItemImageId = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.getItemImageId)
local getQualityInfo = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.getQualityInfo)
local BonusStatData = require(ReplicatedStorage.Submodules.Core.Shared.Data.BonusStatData)
local uiSound = require(ReplicatedStorage.Submodules.Core.Shared.Functions.VFX.uiSound)

local localPlayer = Players.LocalPlayer

--[ Selection ]--

-- The tray's selection is an owned relic: { name = relicName, count = n }.
-- The boxes past the run's relic cap / bag size are LOCKED: a padlock. A
-- click selects one ({ locked = true, slotIndex, kind }) and the card says
-- which floor opens it (2026-12-15; inert from 2026-11-24).
-- The toggle plate's ring (see the effect in Container): the inventory
-- tiles' animated shine outline in the tray's accent blue, at the plate
-- stroke's own thickness, for as long as the toggle exists.
-- Rich text, the relic-description blue for the two nouns.
-- Every relic description renders at ONE size (2026-10-29): TextScaled
-- shrank the longer ones to squeeze them in, so cards disagreed. The size
-- is the largest at which the LONGEST card -- DESCRIPTION_REFERENCE_RELIC's,
-- the length budget every description is written to -- fits the label,
-- measured with TextService for the label's live size, so it follows the
-- card on any screen, phones included. A description longer than that
-- budget shrinks to fit instead of spilling.
local DESCRIPTION_REFERENCE_RELIC = "Golem's Hammer"
local DESCRIPTION_FONT =
	Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.SemiBold, Enum.FontStyle.Normal)
local DESCRIPTION_MIN_TEXT_SIZE = 8
local DESCRIPTION_MAX_TEXT_SIZE = 60

-- The largest whole TextSize at which `text` (rich text) fits `box`.
-- Yields (TextService); cached per text and box.
local fitCache: { [string]: number } = {}
local function fitTextSize(text: string, box: Vector2): number
	local key = string.format("%d:%d:%s", box.X, box.Y, text)
	local cached = fitCache[key]
	if cached then
		return cached
	end
	local low, high = DESCRIPTION_MIN_TEXT_SIZE, DESCRIPTION_MAX_TEXT_SIZE
	while low < high do
		local size = math.ceil((low + high) / 2)
		local params = Instance.new("GetTextBoundsParams")
		params.Text = text
		params.Font = DESCRIPTION_FONT
		params.Size = size
		params.Width = box.X
		params.RichText = true
		local ok, bounds = pcall(TextService.GetTextBoundsAsync, TextService, params)
		if ok and bounds.Y <= box.Y then
			low = size
		else
			high = size - 1
		end
	end
	fitCache[key] = low
	return low
end

--[ Layout ]--

-- The description card slides RIGHT as it fades in. Authored positions --
-- keep these two in step with the card's own Position below, which is the
-- resting pose it is re-snapped to before each slide.
-- The card rests just right of the slim panel (2026-10-31; it sat at
-- 0.484 when the panel was a 3 x 5 grid) and slides in from 0.04 left.
-- Both take the panel's EXTRA width in pixels (every column past the
-- first, 2026-11-12), so the card always clears the panel's edge.
-- Their height on the screen is DESCRIPTION_Y, set below once the panel's
-- own height is known: the card's plate starts level with the panel's top.
local DESCRIPTION_Y = 0.372
local function descriptionHiddenPosition(extra: number): UDim2
	return UDim2.new(0.34, extra, DESCRIPTION_Y, 0)
end
local function descriptionShownPosition(extra: number): UDim2
	return UDim2.new(0.38, extra, DESCRIPTION_Y, 0)
end
-- The appear: the slide keeps its quick-then-settle Quint, but the fade
-- rides a Sine curve -- a Quint fade front-loads two thirds of the
-- opacity into the first few frames and reads as a snap. The retract
-- (below) stays fast on purpose.
local DESCRIPTION_APPEAR_SLIDE_SECONDS = 0.75
local DESCRIPTION_APPEAR_FADE_SECONDS = 0.6

-- Tray slide: the whole Container shifts left to park the relic list
-- off-screen, and the toggle button counter-shifts so it stays reachable.
local CONTAINER_SHOWN_POSITION = UDim2.fromScale(0.5, 0.5)
-- The panel is one slim column (2026-10-31), so the park shift is a
-- tenth of the screen, plus the width of every extra column.
local function containerHiddenPosition(extra: number): UDim2
	return UDim2.new(0.38, -extra, 0.5, 0)
end

-- THE PANEL IS FITTED TO THE GRID (two columns of three since 2026-12-14, see
-- RelicListFragment). Everything here is a share of the screen's HEIGHT,
-- so the boxes, the gaps and the margin round them are the same on every
-- screen: the list's height, one column's step (a box and a gap), and the
-- margin between the grid and the panel's edge, on all four sides.
-- (Until then the panel was a slim strip 0.095 of the screen's WIDTH,
-- widened by a column's pixels for each column past the first; its width
-- is all pixels now, and `extra` below is what it differs from that old
-- strip by, so the card and the slide that are placed from it still clear
-- its edge.)
local LIST_HEIGHT = RelicListFragment.ListHeight
local COLUMN_STEP = RelicListFragment.BoxSide + RelicListFragment.BoxSpacingX
local PANEL_MARGIN = 0.03
local PANEL_HEIGHT = LIST_HEIGHT + PANEL_MARGIN * 2
-- The panel's centre down the screen, and the description card's height
-- and how far below the card's own top edge its visible plate starts
-- (both as shares of the screen's height; the plate is inset inside the
-- card's CanvasGroup). From them, where the card's centre goes so that
-- THE PLATE'S TOP IS LEVEL WITH THE PANEL'S (2026-12-04; a fixed 0.372
-- before, which sat above the shorter panel).
local PANEL_CENTER_Y = 0.499879
local DESCRIPTION_HEIGHT = 0.291
local DESCRIPTION_PLATE_INSET = 0.0165
DESCRIPTION_Y = PANEL_CENTER_Y - PANEL_HEIGHT / 2 + DESCRIPTION_HEIGHT / 2 - DESCRIPTION_PLATE_INSET
-- The old strip's width, as a share of the screen's width: the panel's
-- left edge and every `extra`-relative position are still measured from it.
local PANEL_BASE_WIDTH = 0.095
-- How the panel widens (or narrows) when a column opens (or empties).
local GROW_INFO = TweenInfo.new(0.45, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)

-- THE TABS (2026-12-08): RELICS and BAG (the Run Bag's gear), two pills
-- on top of the panel, as wide as it, TAB_HEIGHT of the screen's height
-- and TAB_GAP above its top edge. The tab with something unseen wears the
-- red "!" pip the toolbar's C button does.
local TAB_HEIGHT = 0.045
local TAB_GAP = 0.012
local TAB_ACTIVE_COLOR = Color3.fromRGB(45, 70, 90)
local TAB_IDLE_COLOR = Color3.fromRGB(20, 31, 40)
local TAB_ACTIVE_TEXT = Color3.new(1, 1, 1)
local TAB_IDLE_TEXT = Color3.fromRGB(150, 165, 180)
local TAB_FONT = Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.Bold, Enum.FontStyle.Normal)
local GEAR_LEVEL_COLOR = "#AAB4C0"
-- A bag piece's card (2026-12-15, the user's call, the old run inventory's
-- rules): the quality's stars and colour show, its percent and the
-- Damage / Health number are masked until the piece is banked; the traits
-- show in full.
local GEAR_MASKED = "???"
-- A locked card's text may grow to this many times the relic size.
local OWN_SIZE_CAP = 1.45
-- A gear card's text never outgrows the relic size (2026-12-20, the user's
-- call: a one-line stat grew past the item's name).
local GEAR_SIZE_CAP = 1
-- The card's text column: its left edge (name, rarity line, description
-- and action bar all start here).
local CARD_TEXT_LEFT = 0.2645
-- The action bar's width: it holds one button (see SetBonusFrame).
local ACTION_BAR_GEAR_WIDTH = 0.3

-- The first floor whose cap opens slot `slotIndex` on `ladder`
-- (DifficultyData RelicSlotsByFloor / BagSlotsByFloor), nil if none does.
local function floorOpening(ladder: { number }, slotIndex: number): number?
	for floor, slots in ladder do
		if slots >= slotIndex then
			return floor
		end
	end
	return nil
end

-- A locked box's card text.
local function lockedSlotText(kind: string?, slotIndex: number): string
	local isBag = kind == "Bag"
	local floor =
		floorOpening(if isBag then DifficultyData.BagSlotsByFloor else DifficultyData.RelicSlotsByFloor, slotIndex)
	if not floor then
		return "This slot does not open in a run."
	end
	return string.format(
		'Opens on <font color="#FFAA00">Layer %d</font>. Beat this layer\'s boss and descend to carry more %s.',
		floor,
		if isBag then "gear" else "relics"
	)
end
local GEAR_TRAIT_COLOR = "#6CFF55"

local function hexOf(color: Color3): string
	return string.format(
		"#%02X%02X%02X",
		math.floor(color.R * 255 + 0.5),
		math.floor(color.G * 255 + 0.5),
		math.floor(color.B * 255 + 0.5)
	)
end

-- The bag card's text for one escrow entry's item.
-- FEWER, BIGGER LINES (2026-12-15, the user's call: the text was tiny and
-- a trait read as a stray "+"): the level rides on the rarity line
-- (gearRarityText); the stat and quality share one line; each trait is its
-- own bold line, "◆ Mana Regen II  +10%". A gear card sizes to its own
-- text (see the size effect), not the longest relic's.
local function gearCardText(item: { [string]: any }, isArmor: boolean): string
	local quality = getQualityInfo(tonumber(item.scalarMultiplier))
	local lines = {
		string.format(
			'%s <font color="%s">%s</font>   Quality <font color="%s">%s</font> <font color="%s">(%s%%)</font>',
			if isArmor then "Health" else "Damage",
			GEAR_LEVEL_COLOR,
			GEAR_MASKED,
			hexOf(quality.color),
			quality.label,
			GEAR_LEVEL_COLOR,
			GEAR_MASKED
		),
	}
	if type(item.bonusStats) == "table" then
		for _, line in BonusStatData.Describe(item.bonusStats) do
			local name = string.match(line.text, "^%+%d+%%%s+(.+)$") or line.text
			table.insert(
				lines,
				string.format(
					'<font color="%s"><b>◆ %s</b>  +%d%%</font>',
					GEAR_TRAIT_COLOR,
					name,
					math.round(line.value * 100)
				)
			)
		end
	end
	return table.concat(lines, "\n")
end

-- The rarity line of a gear card: "Epic  ·  Level 11".
local function gearRarityText(item: { [string]: any }): string
	return string.format("%s  ·  Level %d", tostring(item.rarity or ""), tonumber(item.level) or 1)
end

-- The "!" pip in a tab's corner.
local function tabPip(visible: boolean)
	return React.createElement("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		BackgroundColor3 = Color3.fromRGB(255, 102, 102),
		Position = UDim2.fromScale(0.96, 0.08),
		Size = UDim2.fromScale(0.7, 0.7),
		SizeConstraint = Enum.SizeConstraint.RelativeYY,
		Visible = visible,
		ZIndex = 25,
	}, {
		UICorner = React.createElement("UICorner", {
			CornerRadius = UDim.new(1, 0),
		}),
		UIStroke = React.createElement("UIStroke", {
			ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
			Color = Color3.fromRGB(22, 22, 22),
			Thickness = 1.5,
		}),
		TextLabel = React.createElement("TextLabel", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			BackgroundTransparency = 1,
			FontFace = TAB_FONT,
			Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromScale(0.85, 0.85),
			Text = "!",
			TextColor3 = Color3.new(1, 1, 1),
			TextScaled = true,
			ZIndex = 26,
		}),
	})
end

local taskConnection = nil

local function Container(props: any)
	local visible, setVisible = React.useState(false)
	local selectedRelic, setSelectedRelic = React.useState(nil)
	local descriptionSelectedRelic, setDescriptionSelectedRelic = React.useState(nil)
	-- Merchant sell session. Only ever true between the Merchant's
	-- "sell relics" dialogue option and this tray closing.
	local sellMode, setSellMode = React.useState(false)
	-- Forge reforge session. Mutually exclusive with sellMode in practice
	-- (the two events cannot run at once), but tracked separately so each
	-- button only ever answers to its own event.
	local reforgeMode, setReforgeMode = React.useState(false)
	-- The anvil button's label: "Reforge" at the Forge, "Unbind" at the
	-- Shrine of Unbinding (2026-12-14).
	local reforgeLabel, setReforgeLabel = React.useState("Reforge")
	-- "Relics" or "Bag" (the Run Bag's gear, 2026-12-08).
	local tab, setTab = React.useState("Relics")
	local unseen = props.unseen or {}
	local function showTab(newTab: string)
		if newTab == tab then
			return
		end
		setSelectedRelic(nil)
		setTab(newTab)
	end
	-- The tray has no toggle of its own since 2026-10-31: the toolbar's C
	-- button and the C key open it (RelicInterfaceController.Toggle), and
	-- the controller refuses while the player is downed or in a cutscene.

	-- Unavailable buttons keep a DIM of their identity color (gold Sell,
	-- blue Reforge) and mask their label as "???" until their event
	-- makes them live. Inert clicks do NOTHING.
	local function greyed(color: Color3): Color3
		return color:Lerp(Color3.fromRGB(50, 50, 50), 0.55)
	end

	-- DROP is live whenever no event session owns the row and the selected
	-- relic is not Cursed (a curse is the price of its payoff, so it is the
	-- one thing you cannot shed). Greyed like the others when it is not.
	-- The Bag tab's selection carries its escrow entry (`gear`).
	local selectedGear = descriptionSelectedRelic and descriptionSelectedRelic.gear
	local gearItem = if type(selectedGear) == "table" and type(selectedGear.item) == "table"
		then selectedGear.item
		else nil
	local selectedRelicName = if gearItem then nil else descriptionSelectedRelic and descriptionSelectedRelic.name
	local selectedIsCursed = selectedRelicName ~= nil
		and RelicData[selectedRelicName] ~= nil
		and RelicData[selectedRelicName].rarity == ItemRarity.Cursed
	-- RELICS ARE BOUND since 2026-12-14 (the extraction run): only a Bag
	-- piece drops; a relic slot is freed at a Shrine of Unbinding.
	local selectedIsBound = selectedRelicName ~= nil
	-- A LOCKED box (see Selection): the card explains it; nothing to drop.
	local selectedIsLocked = descriptionSelectedRelic ~= nil and descriptionSelectedRelic.locked == true
	local dropLive = not sellMode
		and not reforgeMode
		and not selectedIsCursed
		and not selectedIsBound
		and not selectedIsLocked

	-- A Cursed relic reads LOCKED rather than masked. The other unavailable
	-- buttons say "???" in a dim tint, because they are waiting on an event
	-- that will eventually arrive — Sell needs the Merchant, Reforge needs
	-- the Forge. Dropping a curse is not pending anything: it is refused
	-- outright, forever, so it states the reason legibly instead of hiding
	-- it behind a placeholder the player is invited to keep checking.
	local DROP_LOCKED_BACKGROUND = Color3.fromRGB(142, 72, 72)
	local DROP_LOCKED_COLOR = Color3.fromRGB(80, 7, 7)

	local relicData = props.relicData

	-- THE COLUMNS (2026-11-12): one per six relics. A column's width is a
	-- share of the screen HEIGHT (the boxes are squares sized off it), so
	-- it is measured in pixels from the screen, and the panel, the list
	-- and the card move by `extra`, the width of every column past the
	-- first. `extraWidth` is the binding the panel and list are drawn
	-- from; it tweens to `extra` so the panel widens smoothly.
	local screenHeight, setScreenHeight = React.useState(0)
	local screenWidth, setScreenWidth = React.useState(0)
	local columns = RelicListFragment.ColumnsFor(relicData)
	local columnWidth = math.floor(screenHeight * COLUMN_STEP + 0.5)
	-- The panel's whole width in pixels: its columns (the last one's gap is
	-- not drawn) and a margin each side. `extra` is that less the old
	-- strip's width (it can be negative on a very wide screen).
	local panelWidth = columns * columnWidth
		- math.floor(screenHeight * RelicListFragment.BoxSpacingX + 0.5)
		+ math.floor(screenHeight * PANEL_MARGIN * 2 + 0.5)
	local extra = if screenHeight > 0 then panelWidth - math.floor(screenWidth * PANEL_BASE_WIDTH + 0.5) else 0
	local extraWidth, setExtraWidth = React.useBinding(extra)

	local containerRef = React.useRef(nil)
	local backgroundFrameRef = React.useRef(nil)
	local descriptionFrameRef = React.useRef(nil)
	local descriptionLabelRef = React.useRef(nil)
	local descriptionTextSize, setDescriptionTextSize = React.useState(14)

	local visibleRef = React.useRef(visible)

	local selectedRelicRef = React.useRef(selectedRelic)

	local extraRef = React.useRef(extra)
	extraRef.current = extra

	-- The screen's height, for the column width. The Container fills the
	-- screen (it slides, never resizes), so its own height is the screen's.
	React.useEffect(function()
		local frame = containerRef.current
		if not frame then
			return
		end
		local function measure()
			setScreenHeight(frame.AbsoluteSize.Y)
			setScreenWidth(frame.AbsoluteSize.X)
		end
		measure()
		local connection = frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(measure)
		return function()
			connection:Disconnect()
		end
	end, {})

	-- Widen (or narrow) the panel to `extra` over GROW_INFO, and carry the
	-- card and the parked pose along. Snaps while the screen is unmeasured.
	React.useEffect(function()
		local from = extraWidth:getValue()
		if screenHeight <= 0 or from == extra then
			setExtraWidth(extra)
		else
			local started = os.clock()
			local connection
			connection = RunService.RenderStepped:Connect(function()
				local alpha = math.clamp((os.clock() - started) / GROW_INFO.Time, 0, 1)
				local eased = TweenService:GetValue(alpha, GROW_INFO.EasingStyle, GROW_INFO.EasingDirection)
				setExtraWidth(from + (extra - from) * eased)
				if alpha >= 1 then
					connection:Disconnect()
				end
			end)
			return function()
				connection:Disconnect()
			end
		end
		return nil
	end, { extra })

	-- The card and the parked tray follow a new column (the slide uses the
	-- same Quint as the panel, so they move together).
	React.useEffect(function()
		local card = descriptionFrameRef.current
		local container = containerRef.current
		if not card or not container then
			return
		end
		if visibleRef.current then
			if selectedRelicRef.current then
				TweenService:Create(card, GROW_INFO, { Position = descriptionShownPosition(extra) }):Play()
			else
				card.Position = descriptionHiddenPosition(extra)
			end
		else
			-- THROUGH tweenGui, overriding (2026-12-04): on join the tray is
			-- already sliding to its parked pose when the screen is first
			-- measured and the panel's width becomes known. A plain write
			-- here was undone by that slide, which ended at the pose for a
			-- panel of no extra width: the tray poked out of the screen's
			-- left edge until it was opened and closed once.
			tweenGui.position(
				container,
				containerHiddenPosition(extra),
				Enum.EasingDirection.Out,
				Enum.EasingStyle.Quint,
				0.05,
				true
			)
			card.Position = descriptionHiddenPosition(extra)
		end
	end, { extra })

	React.useEffect(function()
		visibleRef.current = visible
	end, { visible })

	-- InterfaceManagerController drives this through the controller's
	-- SetVisible signal, handed down as a prop (requiring the controller
	-- here would be circular). Everything below already tweens off
	-- `visible`, so a scope close slides the tray out exactly like the
	-- player pressing its own toggle button.
	React.useEffect(function()
		local signal = props.setVisibleSignal
		if not signal then
			return
		end
		local conn = signal:Connect(function(newVisible: boolean)
			setVisible(newVisible)
		end)
		local sellConn
		if props.sellModeSignal then
			sellConn = props.sellModeSignal:Connect(function(active: boolean)
				setSellMode(active)
			end)
		end
		local reforgeConn
		if props.reforgeModeSignal then
			reforgeConn = props.reforgeModeSignal:Connect(function(active: boolean, label: string?)
				setReforgeMode(active)
				if active then
					setReforgeLabel(label or "Reforge")
				end
			end)
		end
		return function()
			conn:Disconnect()
			if sellConn then
				sellConn:Disconnect()
			end
			if reforgeConn then
				reforgeConn:Disconnect()
			end
		end
	end, {})

	-- THE close hook for the Merchant's sell session. Keyed on `visible`
	-- so every close path lands here — the scope/signal close AND the
	-- tray's own toggle button, which flips state without firing any
	-- signal. Ending the session notifies EventController, which advances
	-- the waiting merchant dialogue (the "..." node).
	React.useEffect(function()
		if not visible and sellMode then
			setSellMode(false)
			if props.onSellModeEnded then
				task.spawn(props.onSellModeEnded)
			end
		end
		-- Same for the Forge: its "..." node is AwaitExternal, so closing
		-- the tray is one of the only two things that can move the
		-- blacksmith on (the other being an actual reforge).
		if not visible and reforgeMode then
			setReforgeMode(false)
			if props.onReforgeModeEnded then
				task.spawn(props.onReforgeModeEnded)
			end
		end
	end, { visible })

	-- Reports every open / close upward (the toggle button flips `visible`
	-- without firing any signal, so this is the one place that sees all
	-- of them). OPENING lands on the Bag when only the Bag has something
	-- new; the Merchant's and the Forge's sessions are relic business.
	React.useEffect(function()
		if visible then
			if sellMode or reforgeMode then
				showTab("Relics")
			elseif unseen.Bag and not unseen.Relics then
				showTab("Bag")
			end
		end
		if props.onVisibilityChanged then
			props.onVisibilityChanged(visible)
		end
	end, { visible })

	React.useEffect(function()
		if sellMode or reforgeMode then
			showTab("Relics")
		end
	end, { sellMode, reforgeMode })

	-- The tab on screen while open clears its pip (the controller's state).
	React.useEffect(function()
		if visible and props.onTabShown then
			props.onTabShown(tab)
		end
	end, { visible, tab, unseen[tab] } :: { any })

	React.useEffect(function()
		selectedRelicRef.current = selectedRelic
	end, { selectedRelic })

	React.useEffect(function()
		if selectedRelic and visible then
			TweenService:Create(
				descriptionFrameRef.current,
				TweenInfo.new(0.05, Enum.EasingStyle.Quint, Enum.EasingDirection.Out),
				{ GroupTransparency = 1 }
			):Play()

			if taskConnection then
				task.cancel(taskConnection)
			end

			taskConnection = task.delay(0.05, function()
				setDescriptionSelectedRelic(selectedRelic)

				if visibleRef.current and selectedRelicRef.current then
					descriptionFrameRef.current.Position = descriptionHiddenPosition(extraRef.current)

					tweenGui.position(
						descriptionFrameRef.current,
						descriptionShownPosition(extraRef.current),
						Enum.EasingDirection.Out,
						Enum.EasingStyle.Quint,
						DESCRIPTION_APPEAR_SLIDE_SECONDS,
						true
					)

					TweenService
						:Create(
							descriptionFrameRef.current,
							TweenInfo.new(
								DESCRIPTION_APPEAR_FADE_SECONDS,
								Enum.EasingStyle.Sine,
								Enum.EasingDirection.Out
							),
							{ GroupTransparency = 0 }
						)
						:Play()
				end
			end)
		elseif visible then
			-- DESELECT (sell / destroy / future clears): retract with the
			-- same language the entry used — slide back to the hidden pose
			-- while fading out. The card's CONTENT (descriptionSelectedRelic)
			-- deliberately survives until the fade lands, so the sold relic's
			-- details never blink out of a still-visible card.
			TweenService:Create(
				descriptionFrameRef.current,
				TweenInfo.new(0.5, Enum.EasingStyle.Quint, Enum.EasingDirection.Out),
				{ GroupTransparency = 1 }
			):Play()
			tweenGui.position(
				descriptionFrameRef.current,
				descriptionHiddenPosition(extraRef.current),
				Enum.EasingDirection.Out,
				Enum.EasingStyle.Quint,
				0.5,
				true
			)

			if taskConnection then
				task.cancel(taskConnection)
			end
			taskConnection = task.delay(0.5, function()
				-- Only clear if nothing was re-selected during the retract.
				if not selectedRelicRef.current then
					setDescriptionSelectedRelic(nil)
				end
			end)
		end
	end, { selectedRelic, visible })

	React.useEffect(function()
		if visible then
			tweenGui.position(
				containerRef.current,
				CONTAINER_SHOWN_POSITION,
				Enum.EasingDirection.Out,
				Enum.EasingStyle.Quint,
				0.5,
				true
			)

			TweenService:Create(
				backgroundFrameRef.current,
				TweenInfo.new(0.5, Enum.EasingStyle.Quint, Enum.EasingDirection.Out),
				{ BackgroundTransparency = 0.5 }
			):Play()
		else
			tweenGui.position(
				containerRef.current,
				containerHiddenPosition(extraRef.current),
				Enum.EasingDirection.Out,
				Enum.EasingStyle.Quint,
				0.5,
				true
			)

			TweenService:Create(
				backgroundFrameRef.current,
				TweenInfo.new(0.5, Enum.EasingStyle.Quint, Enum.EasingDirection.Out),
				{ BackgroundTransparency = 1 }
			):Play()

			TweenService:Create(
				descriptionFrameRef.current,
				TweenInfo.new(0.5, Enum.EasingStyle.Quint, Enum.EasingDirection.Out),
				{ GroupTransparency = 1 }
			):Play()
		end
	end, { visible })

	-- Resolve the description for the currently-hovered relic ONCE per
	-- render and reuse across the 4 label / visibility sites below.
	-- Routes through getRelicDescription so level-scaled relics (Super
	-- Stomp Boots, Summer Fireworks, Trick Or Trap) show the concrete
	-- damage at the player's current level instead of the static
	-- "(N × PlayerLevel)" formula text. Static relics fall back to
	-- RelicData[name].description unchanged.
	local descriptionText = ""
	if selectedIsLocked then
		descriptionText =
			lockedSlotText(descriptionSelectedRelic.kind, tonumber(descriptionSelectedRelic.slotIndex) or 1)
	elseif gearItem then
		-- A gear piece: level, the masked stat, quality stars, traits.
		descriptionText = gearCardText(gearItem, selectedGear.armorSlot ~= nil)
	elseif descriptionSelectedRelic and RelicData[descriptionSelectedRelic.name] then
		descriptionText = getRelicDescription(localPlayer, descriptionSelectedRelic.name) or ""
	end
	local cardRarity: string = if gearItem
		then gearRarityText(gearItem)
		elseif
			descriptionSelectedRelic and RelicData[descriptionSelectedRelic.name]
		then RelicData[descriptionSelectedRelic.name].rarity
		else ""
	local cardRarityColor: Color3 = if gearItem
		then RarityColors:Get(gearItem.rarity)
		elseif
			descriptionSelectedRelic and RelicData[descriptionSelectedRelic.name]
		then RelicData[descriptionSelectedRelic.name].color
		else Color3.fromRGB(255, 255, 255)
	local cardName: string = if selectedIsLocked
		then "Locked Slot"
		elseif gearItem then tostring(gearItem.name or "")
		else descriptionSelectedRelic and descriptionSelectedRelic.name or ""

	local ownSized = gearItem ~= nil or selectedIsLocked
	local isGearCard = gearItem ~= nil
	-- The shared description size (see DESCRIPTION_REFERENCE_RELIC): the
	-- reference card's fit, or this card's if it is the longer one. Re-run
	-- when the label resizes or the text changes.
	React.useEffect(function()
		local label = descriptionLabelRef.current
		if not label then
			return
		end
		local cancelled = false
		local function refit()
			task.spawn(function()
				local box = label.AbsoluteSize
				if box.X < 1 or box.Y < 1 then
					return
				end
				local reference = getRelicDescription(localPlayer, DESCRIPTION_REFERENCE_RELIC) or ""
				local size = fitTextSize(reference, box)
				if ownSized and descriptionText ~= "" then
					-- A gear or locked card: its own fit, up to its cap times
					-- the relic size so a short card is not huge.
					local cap = if isGearCard then GEAR_SIZE_CAP else OWN_SIZE_CAP
					size = math.min(fitTextSize(descriptionText, box), math.floor(size * cap))
				elseif descriptionText ~= "" then
					size = math.min(size, fitTextSize(descriptionText, box))
				end
				if not cancelled then
					setDescriptionTextSize(size)
				end
			end)
		end
		refit()
		local connection = label:GetPropertyChangedSignal("AbsoluteSize"):Connect(refit)
		return function()
			cancelled = true
			connection:Disconnect()
		end
	end, { descriptionText, ownSized, isGearCard } :: { any })

	return React.createElement("Frame", {
		ref = containerRef,

		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = CONTAINER_SHOWN_POSITION,
		Size = UDim2.fromScale(1, 1),
		BackgroundTransparency = 1,
		Visible = true,
	}, {
		BackgroundBlurFrame = React.createElement("Frame", {
			ref = backgroundFrameRef,

			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromScale(2, 2),
			BackgroundColor3 = Color3.fromRGB(25, 25, 25),
			BackgroundTransparency = 0.5,
			ZIndex = -1,
		}),

		-- Click-away close: a clear full-screen button under the tray that
		-- shuts it on any click outside the panel, the card or the toggle
		-- (each of those sits above it and sinks its own clicks). Only
		-- present while open, so it never eats input with the tray shut.
		-- Every close path runs through `visible`, so a Merchant / Forge
		-- session ends here exactly as it does on the toggle.
		ClickAwayButton = React.createElement("TextButton", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromScale(2, 2),
			BackgroundTransparency = 1,
			AutoButtonColor = false,
			Text = "",
			Visible = visible,
			ZIndex = -1,
			[React.Event.Activated] = function()
				setVisible(false)
			end,
		}),

		-- The card sits just right of the panel (2026-10-31), past every
		-- extra column (2026-11-12).
		RelicDescriptionFrame = React.createElement("CanvasGroup", {
			ref = descriptionFrameRef,

			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = descriptionShownPosition(extraRef.current),
			Size = UDim2.fromScale(0.424019, DESCRIPTION_HEIGHT),
			BackgroundTransparency = 1,
		}, {
			-- Sinks clicks on the card's empty space so they do not reach
			-- ClickAwayButton. Only while the card is showing: a faded-out
			-- card must not leave an invisible dead zone.
			ClickBlocker = React.createElement("TextButton", {
				Size = UDim2.fromScale(1, 1),
				BackgroundTransparency = 1,
				AutoButtonColor = false,
				Text = "",
				Visible = visible and selectedRelic ~= nil,
				ZIndex = 0,
			}),

			ContainerFrame = React.createElement("Frame", {
				AnchorPoint = Vector2.new(0.5, 0.5),
				Position = UDim2.fromScale(0.467, 0.5),
				Size = UDim2.fromScale(0.914, 0.914),
				BackgroundColor3 = Color3.fromRGB(22, 22, 22),
				BackgroundTransparency = 1,
			}, {
				BackgroundFrame = React.createElement("Frame", {
					AnchorPoint = Vector2.new(0.5, 0.5),
					Position = UDim2.fromScale(0.536, 0.434178),
					Size = UDim2.fromScale(1.071, 0.838356),
					BackgroundColor3 = Color3.fromRGB(20, 31, 40),
					BackgroundTransparency = 0,
					ZIndex = -1,
				}, {
					UICorner = React.createElement("UICorner", {
						CornerRadius = UDim.new(0.05, 0),
					}),

					-- A soft top-down shade on the plate (the 2026-10-22 export).
					UIGradient = React.createElement("UIGradient", {
						Color = ColorSequence.new({
							ColorSequenceKeypoint.new(0, Color3.new(1, 1, 1)),
							ColorSequenceKeypoint.new(1, Color3.fromRGB(184, 184, 184)),
						}),
						Rotation = 90,
					}),

					-- The bag's panel stroke and its shine ring (ShineRing), so the
					-- card matches the tray panel beside it.
					UIStroke = React.createElement("UIStroke", {
						Color = Color3.fromRGB(43, 65, 85),
						StrokeSizingMode = Enum.StrokeSizingMode.ScaledSize,
						Thickness = 0.008,
					}),

					ShineRing = React.createElement(ShineRing, {
						color = Color3.fromRGB(43, 65, 85),
						thickness = 0.015,
						cornerRadius = UDim.new(0.05, 0),
						active = visible and selectedRelic ~= nil,
					}),
				}),

				-- ShadowBackgroundImageLabelFrame = React.createElement("ImageLabel", {
				-- 	AnchorPoint = Vector2.new(0.5, 0.5),
				-- 	Position = UDim2.fromScale(0.536, 0.457319),
				-- 	Size = UDim2.fromScale(1.071, 0.884638),
				-- 	Image = "rbxassetid://6096768861",
				-- 	BackgroundTransparency = 1,
				-- 	ImageColor3 = Color3.fromRGB(255, 255, 255),
				-- 	ImageTransparency = 0.35,
				-- 	ScaleType = Enum.ScaleType.Stretch,
				-- 	ZIndex = -1,
				-- }, {
				-- 	UICorner = React.createElement("UICorner", {
				-- 		CornerRadius = UDim.new(0.05, 0),
				-- 	}),
				-- }),

				-- Under the name, as wide as it (2026-12-20: a 0.168-wide box
				-- shrank "Common · Level 3" to a sliver).
				RelicRarityTextLabel = React.createElement("TextLabel", {
					AnchorPoint = Vector2.new(0, 0.5),
					Position = UDim2.fromScale(CARD_TEXT_LEFT, 0.276),
					Size = UDim2.fromScale(0.646, 0.062),
					Text = cardRarity,
					TextColor3 = cardRarityColor,
					TextScaled = true,
					BackgroundTransparency = 1,
					FontFace = Font.new(
						"rbxasset://fonts/families/Montserrat.json",
						Enum.FontWeight.Bold,
						Enum.FontStyle.Normal
					),
					TextXAlignment = Enum.TextXAlignment.Left,
				}),

				-- One label, one size for every relic (DESCRIPTION_REFERENCE_RELIC).
				RelicDescriptionTextLabel = React.createElement("TextLabel", {
					ref = descriptionLabelRef,
					AnchorPoint = Vector2.new(0.5, 0),
					Position = UDim2.fromScale(0.64, 0.345),
					Size = UDim2.fromScale(0.752, 0.205),
					Text = descriptionText,
					TextColor3 = Color3.fromRGB(255, 255, 255),
					TextScaled = false,
					TextSize = descriptionTextSize,
					TextWrapped = true,
					RichText = true,
					TextXAlignment = Enum.TextXAlignment.Left,
					TextYAlignment = Enum.TextYAlignment.Top,
					BackgroundTransparency = 1,
					FontFace = DESCRIPTION_FONT,
				}),

				RelicNameTextLabel = React.createElement("TextLabel", {
					AnchorPoint = Vector2.new(0.5, 0.5),
					Position = UDim2.fromScale(0.587, 0.186),
					Size = UDim2.fromScale(0.646, 0.1),
					Text = cardName,
					TextColor3 = Color3.fromRGB(255, 255, 255),
					TextScaled = true,
					BackgroundTransparency = 1,
					FontFace = Font.new(
						"rbxasset://fonts/families/Montserrat.json",
						Enum.FontWeight.Bold,
						Enum.FontStyle.Normal
					),
					TextXAlignment = Enum.TextXAlignment.Left,
				}),

				RelicEntryFrame = React.createElement("Frame", {
					AnchorPoint = Vector2.new(0.5, 0.5),
					Position = UDim2.fromScale(0.138, 0.302),
					Size = UDim2.fromScale(0.158, 0.364),
					BackgroundTransparency = 1,
				}, {
					UIAspectRatioConstraint = React.createElement("UIAspectRatioConstraint", {
						AspectRatio = 1,
					}),

					RelicEntryContainer = React.createElement(RelicEntryContainer, {
						relicName = descriptionSelectedRelic and descriptionSelectedRelic.name or "",
						count = descriptionSelectedRelic and descriptionSelectedRelic.count or 0,
						locked = selectedIsLocked,
						slotIndex = if selectedIsLocked then descriptionSelectedRelic.slotIndex else nil,
						item = if gearItem
							then { image = getItemImageId(gearItem.name), rarity = gearItem.rarity }
							else nil,
					}),
				}),

				-- The action bar lives in the old Set Bonus slot (the mock keeps
				-- the SetBonusFrame name). Drop leads the row and is always live
				-- outside an event session (see dropLive). Reforge always renders:
				-- dim identity tint + "???" outside the Forge's anvil, full color +
				-- real label inside it. (Sell left 2026-11-13: relics are never sold,
				-- only dropped, and the two buttons share the row.)
				SetBonusFrame = React.createElement("Frame", {
					AnchorPoint = Vector2.new(0, 0.5),
					BackgroundColor3 = Color3.fromRGB(45, 70, 90),
					Position = UDim2.fromScale(CARD_TEXT_LEFT, 0.676),
					-- ONE BUTTON AT MOST since 2026-12-27 (the user's call): a
					-- relic shows nothing here ("Bound" and a masked "???"
					-- before) until an event asks for a relic, and then only
					-- that event's action (the Forge's Reforge, the Shrine's
					-- Unbind). A Bag piece has its Drop. No button, no bar.
					Size = UDim2.fromScale(ACTION_BAR_GEAR_WIDTH, 0.247),
					Visible = (isGearCard and not selectedIsLocked) or (reforgeMode and selectedRelicName ~= nil),
				}, {
					UICorner = React.createElement("UICorner", {
						CornerRadius = UDim.new(0.1, 0),
					}),

					UIListLayout = React.createElement("UIListLayout", {
						FillDirection = Enum.FillDirection.Horizontal,
						HorizontalAlignment = Enum.HorizontalAlignment.Left,
						Padding = UDim.new(0.025, 0),
						SortOrder = Enum.SortOrder.LayoutOrder,
						VerticalAlignment = Enum.VerticalAlignment.Center,
					}),

					UIPadding = React.createElement("UIPadding", {
						PaddingBottom = UDim.new(0.05, 0),
						PaddingLeft = UDim.new(0.025, 0),
						PaddingTop = UDim.new(0.05, 0),
					}),

					-- FIRST in the row and live outside an event session: tosses
					-- the selected relic onto the floor ahead of the player as a
					-- PUBLIC drop anyone can pick up (RelicService.DropRelic). Greyed
					-- and inert for a Cursed relic, matching the Reforge masking
					-- language.
					Drop = React.createElement("TextButton", {
						AnchorPoint = Vector2.new(0.5, 0.5),
						AutoButtonColor = dropLive,
						BackgroundColor3 = if dropLive
							then Color3.fromRGB(255, 99, 99)
							elseif selectedIsCursed then DROP_LOCKED_BACKGROUND
							else greyed(Color3.fromRGB(255, 99, 99)),
						FontFace = Font.new(
							"rbxasset://fonts/families/GothamSSm.json",
							Enum.FontWeight.Bold,
							Enum.FontStyle.Normal
						),
						LayoutOrder = 1,
						Size = UDim2.fromScale(0.95, 0.739654),
						-- Gear only: a relic is never dropped.
						Visible = isGearCard,
						Text = if selectedIsLocked
							then "???"
							elseif selectedIsCursed then "Cursed"
							elseif selectedIsBound then "Bound"
							else "Drop",
						TextColor3 = if dropLive
							then Color3.fromRGB(79, 34, 30)
							elseif selectedIsCursed then DROP_LOCKED_COLOR
							else greyed(Color3.fromRGB(79, 34, 30)),
						TextScaled = true,
						-- Only the locked label carries a stroke: it is the one
						-- unavailable state meant to be READ rather than glossed over.
						TextStrokeTransparency = if selectedIsCursed then 1 else 1,
						[React.Event.Activated] = function()
							if not dropLive then
								return -- greyed; inert
							end
							-- A Bag piece: onto the floor by the player (RunEscrowService).
							if gearItem then
								local uuid = gearItem.uuid
								if type(uuid) == "string" and props.onDropGear then
									task.spawn(function()
										props.onDropGear(uuid)
									end)
									setSelectedRelic(nil)
								end
								return
							end
						end,
					}, {
						UIStroke = React.createElement("UIStroke", {
							ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
							-- Near-black while greyed, identity dark-red while live.
							Color = if dropLive then Color3.fromRGB(59, 20, 20) else Color3.fromRGB(25, 25, 25),
						}),
						UIPadding1 = React.createElement("UIPadding", {
							PaddingBottom = UDim.new(0.2, 0),
							PaddingTop = UDim.new(0.2, 0),
						}),
						UICorner1 = React.createElement("UICorner", {
							CornerRadius = UDim.new(0.1, 0),
						}),
					}),

					Reroll = React.createElement("TextButton", {
						AnchorPoint = Vector2.new(0.5, 0.5),
						AutoButtonColor = reforgeMode,
						BackgroundColor3 = if reforgeMode
							then Color3.fromRGB(93, 150, 255)
							else greyed(Color3.fromRGB(93, 150, 255)),
						FontFace = Font.new(
							"rbxasset://fonts/families/GothamSSm.json",
							Enum.FontWeight.Bold,
							Enum.FontStyle.Normal
						),
						LayoutOrder = 2,
						Size = UDim2.fromScale(0.95, 0.739654),
						-- A relic, and only while an event's session asks for one.
						Visible = gearItem == nil and reforgeMode,
						Text = if reforgeMode then reforgeLabel else "???",
						TextColor3 = if reforgeMode
							then Color3.fromRGB(24, 60, 79)
							else greyed(Color3.fromRGB(24, 60, 79)),
						TextScaled = true,
						[React.Event.Activated] = function()
							if not reforgeMode then
								return -- masked outside a Forge session; inert
							end
							local relicName = descriptionSelectedRelic and descriptionSelectedRelic.name
							if relicName and props.onReforgeRelic then
								task.spawn(function()
									props.onReforgeRelic(relicName)
								end)
								-- Deselect only: the description effect retracts
								-- the card and clears its content AFTER the fade.
								setSelectedRelic(nil)
							end
						end,
					}, {
						UIPadding1 = React.createElement("UIPadding", {
							PaddingBottom = UDim.new(0.2, 0),
							PaddingTop = UDim.new(0.2, 0),
						}),
						UICorner1 = React.createElement("UICorner", {
							CornerRadius = UDim.new(0.1, 0),
						}),
						UIStroke = React.createElement("UIStroke", {
							ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
							-- Identity stroke while the Forge session is live, the
							-- near-black masked stroke otherwise.
							Color = if reforgeMode then Color3.fromRGB(59, 20, 20) else Color3.fromRGB(25, 25, 25),
						}),
					}),
				}),
			}),
		}),

		-- The columns, side by side (RelicListFragment: six boxes each, box
		-- height 0.14 + gap 0.045 of the list, the 2026-10-31 export). The
		-- list shares the panel's rect and its left edge; every extra column
		-- widens both by one column (`extraWidth`), centred, so the first
		-- column sits exactly where the single column always did.
		RelicListFrame = React.createElement("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = extraWidth:map(function(width: number)
				return UDim2.new(0.058, width / 2, 0.496712, 0)
			end),
			Size = extraWidth:map(function(width: number)
				return UDim2.new(PANEL_BASE_WIDTH, width, LIST_HEIGHT, 0)
			end),
			BackgroundTransparency = 1,
			ZIndex = 1,
		}, {
			UIListLayout = React.createElement("UIListLayout", {
				SortOrder = Enum.SortOrder.LayoutOrder,
				FillDirection = Enum.FillDirection.Horizontal,
				HorizontalAlignment = Enum.HorizontalAlignment.Center,
				VerticalAlignment = Enum.VerticalAlignment.Center,
			}),

			RelicListFragment = if tab == "Bag"
				then React.createElement(RelicListFragment.BagComponent, {
					bagItems = props.bagItems,
					bagSize = props.bagSize,
					columnWidth = if screenHeight > 0 then columnWidth else 0,
					selectedRelic = selectedRelic,
					setSelectedRelic = function(selectedData: { [any]: any }?)
						setSelectedRelic(selectedData)
					end,
				})
				else React.createElement(RelicListFragment.Component, {
					relicData = relicData,
					relicSlots = props.relicSlots,
					columnWidth = if screenHeight > 0 then columnWidth else 0,
					selectedRelic = selectedRelic,

					setSelectedRelic = function(selectedData: { [any]: any })
						setSelectedRelic(selectedData)
					end,
				}),
		}),

		-- THE TABS, on top of the panel and as wide as it (see TAB_HEIGHT).
		TabsFrame = React.createElement("Frame", {
			AnchorPoint = Vector2.new(0.5, 1),
			Position = extraWidth:map(function(width: number)
				return UDim2.new(0.058, width / 2, PANEL_CENTER_Y - PANEL_HEIGHT / 2 - TAB_GAP, 0)
			end),
			Size = extraWidth:map(function(width: number)
				return UDim2.new(PANEL_BASE_WIDTH, width, TAB_HEIGHT, 0)
			end),
			BackgroundTransparency = 1,
			ZIndex = 1,
		}, {
			UIListLayout = React.createElement("UIListLayout", {
				FillDirection = Enum.FillDirection.Horizontal,
				HorizontalAlignment = Enum.HorizontalAlignment.Center,
				VerticalAlignment = Enum.VerticalAlignment.Center,
				Padding = UDim.new(0.04, 0),
				SortOrder = Enum.SortOrder.LayoutOrder,
			}),
			Relics = React.createElement("TextButton", {
				LayoutOrder = 1,
				Size = UDim2.fromScale(0.48, 1),
				AutoButtonColor = tab ~= "Relics",
				BackgroundColor3 = if tab == "Relics" then TAB_ACTIVE_COLOR else TAB_IDLE_COLOR,
				FontFace = TAB_FONT,
				Text = "Relics",
				TextColor3 = if tab == "Relics" then TAB_ACTIVE_TEXT else TAB_IDLE_TEXT,
				TextScaled = true,
				ZIndex = 2,
				[React.Event.Activated] = function()
					if tab ~= "Relics" then
						uiSound:PlayClick()
						showTab("Relics")
					end
				end,
			}, {
				UICorner = React.createElement("UICorner", { CornerRadius = UDim.new(0.25, 0) }),
				UIStroke = React.createElement("UIStroke", {
					ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
					Color = Color3.fromRGB(43, 65, 85),
					Thickness = 1.5,
				}),
				UIPadding = React.createElement("UIPadding", {
					PaddingTop = UDim.new(0.22, 0),
					PaddingBottom = UDim.new(0.22, 0),
				}),
				Pip = tabPip(unseen.Relics == true and tab ~= "Relics"),
			}),
			Bag = React.createElement("TextButton", {
				LayoutOrder = 2,
				Size = UDim2.fromScale(0.48, 1),
				AutoButtonColor = tab ~= "Bag",
				BackgroundColor3 = if tab == "Bag" then TAB_ACTIVE_COLOR else TAB_IDLE_COLOR,
				FontFace = TAB_FONT,
				Text = string.format("Bag %d/%d", #(props.bagItems or {}), props.bagSize or 0),
				TextColor3 = if tab == "Bag" then TAB_ACTIVE_TEXT else TAB_IDLE_TEXT,
				TextScaled = true,
				ZIndex = 2,
				[React.Event.Activated] = function()
					if tab ~= "Bag" and not sellMode and not reforgeMode then
						uiSound:PlayClick()
						showTab("Bag")
					end
				end,
			}, {
				UICorner = React.createElement("UICorner", { CornerRadius = UDim.new(0.25, 0) }),
				UIStroke = React.createElement("UIStroke", {
					ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
					Color = Color3.fromRGB(43, 65, 85),
					Thickness = 1.5,
				}),
				UIPadding = React.createElement("UIPadding", {
					PaddingTop = UDim.new(0.22, 0),
					PaddingBottom = UDim.new(0.22, 0),
				}),
				Pip = tabPip(unseen.Bag == true and tab ~= "Bag"),
			}),
		}),

		-- The panel behind the grid, hugging the left edge and fitted to it
		-- (PANEL_MARGIN on every side; `extraWidth` carries its width).
		RelicBackgroundFrame = React.createElement("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = extraWidth:map(function(width: number)
				return UDim2.new(0.058, width / 2, PANEL_CENTER_Y, 0)
			end),
			Size = extraWidth:map(function(width: number)
				return UDim2.new(PANEL_BASE_WIDTH, width, PANEL_HEIGHT, 0)
			end),
			BackgroundColor3 = Color3.fromRGB(20, 31, 40),
			BackgroundTransparency = 0,
			ZIndex = 0,
		}, {
			-- Sinks clicks on the panel's gaps so they do not reach
			-- ClickAwayButton. The tiles (RelicListFrame) draw above it.
			ClickBlocker = React.createElement("TextButton", {
				Size = UDim2.fromScale(1, 1),
				BackgroundTransparency = 1,
				AutoButtonColor = false,
				Text = "",
				ZIndex = 0,
			}),

			-- The animated shine ring (ShineRing), over the static stroke.
			ShineRing = React.createElement(ShineRing, {
				color = Color3.fromRGB(43, 65, 85),
				-- Thinner and squarer (2026-12-04; 0.02 and 0.085, sized for the
				-- slim strip the panel was).
				thickness = 0.008,
				cornerRadius = UDim.new(0.04, 0),
				active = visible,
			}),
			UICorner = React.createElement("UICorner", {
				CornerRadius = UDim.new(0.04, 0),
			}),

			-- A soft top-down shade on the plate (the 2026-10-22 export).
			UIGradient = React.createElement("UIGradient", {
				Color = ColorSequence.new({
					ColorSequenceKeypoint.new(0, Color3.new(1, 1, 1)),
					ColorSequenceKeypoint.new(1, Color3.fromRGB(184, 184, 184)),
				}),
				Rotation = 90,
			}),

			-- The bevel is kept but off (the 2026-10-22 export): the panel wears
			-- the bag's blue-grey stroke instead.
			ShadowBackgroundImageLabel = React.createElement("ImageLabel", {
				AnchorPoint = Vector2.new(0.5, 0.5),
				Position = UDim2.fromScale(0.5, 0.5),
				Size = UDim2.fromScale(1, 1),
				Image = "rbxassetid://6096768861",
				BackgroundTransparency = 1,
				ImageTransparency = 0.35,
				ScaleType = Enum.ScaleType.Stretch,
				Visible = false,
				ZIndex = 2,
			}, {
				UICorner = React.createElement("UICorner", {
					CornerRadius = UDim.new(0.12, 0),
				}),
			}),

			UIStroke = React.createElement("UIStroke", {
				Color = Color3.fromRGB(43, 65, 85),
				StrokeSizingMode = Enum.StrokeSizingMode.ScaledSize,
				Thickness = 0.003,
			}, {
				UIGradient = React.createElement("UIGradient", {
					Color = ColorSequence.new({
						ColorSequenceKeypoint.new(0, Color3.new(1, 1, 1)),
						ColorSequenceKeypoint.new(0.141623, Color3.fromRGB(206, 206, 206)),
						ColorSequenceKeypoint.new(0.499136, Color3.fromRGB(211, 211, 211)),
						ColorSequenceKeypoint.new(0.777202, Color3.fromRGB(206, 206, 206)),
						ColorSequenceKeypoint.new(1, Color3.new(1, 1, 1)),
					}),
					Rotation = 45,
					Transparency = NumberSequence.new({
						NumberSequenceKeypoint.new(0, 0),
						NumberSequenceKeypoint.new(0.625156, 0),
						NumberSequenceKeypoint.new(1, 0),
					}),
				}),
			}),
		}),
	})
end

return Container
