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
	    switch weapons (LESSON_DELAY in; skipped when they already have),
	    roll (the moment an enemy near them starts an attack, else at
	    ROLL_FALLBACK), cast (LESSON_DELAY in; skipped when they already
	    have). A lesson asks the server to freeze the game (TutorialFreeze:
	    the time scale drops, so the world also greys), dims the screen
	    around the button that does it (the keyboard slot, or the mobile
	    button) and waits for them to do it, then lets the game go.
	  * The cards (no freeze): relics on the first offer, events at the
	    fountain, the saved death, and extraction when the portal rises.
	    The event and extract cards also light up the fountain / portal
	    (a Highlight) while the world greys.
	  * "Skip tutorial" on a lesson: TutorialSkip, and everything stops.
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local GuiService = game:GetService("GuiService")
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

--[ Imports ]--

local ArcaneController = require(ReplicatedStorage.Controllers.ArcaneController)
local DodgeController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.DodgeController)
local GuideBeamController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.GuideBeamController)
local InputPlatformController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.InputPlatformController)
local ToolBarController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.ToolBarController)
local MobileActionButtonInterface =
	require(ReplicatedStorage.Submodules.Core.Source.Interfaces.MobileActionButtonInterface)
local QuestInterfaceController = require(ReplicatedStorage.Submodules.Core.Source.Interfaces.QuestInterfaceController)
local RelicOfferInterfaceController = require(ReplicatedStorage.Interfaces.RelicOfferInterfaceController)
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
-- A lesson nobody answers lets the game go after this long.
local LESSON_TIMEOUT = 35
local LESSON_POLL = 0.1
-- The cards: how long one stays without "Got it", and how near the
-- fountain the event card shows.
local CARD_SECONDS = 10
local EVENT_CARD_STUDS = 16

local EVENT_GUIDE_VALUE = "EventGuideTarget"
local COMBAT_CONTROL_TAG = "MobileCombatControl"

local GOLD = Color3.fromRGB(255, 170, 0)
local PANEL_COLOR = Color3.fromRGB(22, 18, 30)
local DIM_TRANSPARENCY = 0.35
local SPOT_PADDING = 10
local CARD_WIDTH = 380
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
	_lastLessonRoom = 0,
	_roomSince = {} :: { [number]: number },
	_busy = false,
	_did = { weapon = false, roll = false, spell = false } :: { [string]: boolean },
	_firstTool = nil :: number?,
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

local function positionOf(instance: Instance): Vector3?
	if instance:IsA("Model") then
		return instance:GetPivot().Position
	elseif instance:IsA("BasePart") then
		return instance.Position
	elseif instance:IsA("Attachment") then
		return instance.WorldPosition
	end
	return nil
end

-- The screen rectangle around `targets`, in this overlay's space (it
-- ignores the top-bar inset), or nil when none is on screen.
local function rectOf(targets: { GuiObject }): (Vector2?, Vector2?)
	local minimum, maximum
	local inset = GuiService:GetGuiInset()
	for _, target in targets do
		if target.Parent and target.AbsoluteSize.X > 0 and target.Visible then
			local gui = target:FindFirstAncestorWhichIsA("ScreenGui")
			local offset = if gui and not gui.IgnoreGuiInset then inset else Vector2.zero
			local low = target.AbsolutePosition + offset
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

-- What a lesson spotlights on this device.
local function lessonTargets(id: string): { GuiObject }
	local mobile = InputPlatformController:IsMobilePlatform()
	local slots = toolbarSlots()
	local targets: { GuiObject } = {}
	local function add(target: GuiObject?)
		if target then
			table.insert(targets, target)
		end
	end
	if id == "weapon" then
		if mobile then
			add(mobileButton("SwapWeapon"))
		end
		if #targets == 0 then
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
	card.BackgroundTransparency = 0.08
	card.Size = UDim2.fromOffset(CARD_WIDTH, 0)
	card.ZIndex = 10
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 12)
	corner.Parent = card
	local stroke = Instance.new("UIStroke")
	stroke.Color = GOLD
	stroke.Thickness = 2
	stroke.Transparency = 0.2
	stroke.Parent = card
	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, 14)
	padding.PaddingBottom = UDim.new(0, 14)
	padding.PaddingLeft = UDim.new(0, 18)
	padding.PaddingRight = UDim.new(0, 18)
	padding.Parent = card
	local layout = Instance.new("UIListLayout")
	layout.Padding = UDim.new(0, 6)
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
		TextSize = 22,
		ZIndex = 11,
	}).Parent =
		card
	for index, line in lines do
		label({
			FontFace = Theme.FONT_BOLD,
			LayoutOrder = 1 + index,
			Text = line,
			TextColor3 = Theme.TEXT_COLOR,
			TextSize = 16,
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
			TextSize = 14,
			ZIndex = 11,
		}).Parent =
			card
	end
	if #buttons > 0 then
		local row = Instance.new("Frame")
		row.BackgroundTransparency = 1
		row.LayoutOrder = 100
		row.Size = UDim2.new(1, 0, 0, 34)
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
			button.Size = UDim2.fromOffset(if spec.primary then 110 else 120, 30)
			button.Text = spec.text
			button.TextColor3 = if spec.primary then PANEL_COLOR else Theme.DESCRIPTION_COLOR
			button.TextSize = if spec.primary then 16 else 13
			button.ZIndex = 12
			local buttonCorner = Instance.new("UICorner")
			buttonCorner.CornerRadius = UDim.new(0, 8)
			buttonCorner.Parent = button
			button.Activated:Connect(function()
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
function TutorialController._spotlight(self: typeof(TutorialController), targets: { GuiObject }, card: Frame): () -> ()
	local screen = self:_screen()
	local dims: { Frame } = {}
	for index = 1, 4 do
		local dim = Instance.new("Frame")
		dim.BackgroundColor3 = Color3.new(0, 0, 0)
		dim.BackgroundTransparency = 1
		dim.BorderSizePixel = 0
		dim.Name = "Dim" .. index
		dim.ZIndex = 1
		dim.Parent = screen
		TweenService:Create(dim, FADE_INFO, { BackgroundTransparency = DIM_TRANSPARENCY }):Play()
		table.insert(dims, dim)
	end
	local ring = Instance.new("Frame")
	ring.BackgroundTransparency = 1
	ring.ZIndex = 2
	local ringCorner = Instance.new("UICorner")
	ringCorner.CornerRadius = UDim.new(0, 14)
	ringCorner.Parent = ring
	local ringStroke = Instance.new("UIStroke")
	ringStroke.Color = GOLD
	ringStroke.Thickness = 3
	ringStroke.Parent = ring
	ring.Parent = screen
	TweenService:Create(ringStroke, PULSE_INFO, { Transparency = 0.7, Thickness = 6 }):Play()

	local function place()
		local size = screen.AbsoluteSize
		local low, high = rectOf(targets)
		if not low or not high then
			dims[1].Position = UDim2.fromOffset(0, 0)
			dims[1].Size = UDim2.fromOffset(size.X, size.Y)
			for index = 2, 4 do
				dims[index].Size = UDim2.fromOffset(0, 0)
			end
			ring.Visible = false
			card.AnchorPoint = Vector2.new(0.5, 0.5)
			card.Position = UDim2.fromScale(0.5, 0.4)
			return
		end
		-- Above, below, left and right of the hole.
		dims[1].Position = UDim2.fromOffset(0, 0)
		dims[1].Size = UDim2.fromOffset(size.X, low.Y)
		dims[2].Position = UDim2.fromOffset(0, high.Y)
		dims[2].Size = UDim2.fromOffset(size.X, math.max(size.Y - high.Y, 0))
		dims[3].Position = UDim2.fromOffset(0, low.Y)
		dims[3].Size = UDim2.fromOffset(low.X, high.Y - low.Y)
		dims[4].Position = UDim2.fromOffset(high.X, low.Y)
		dims[4].Size = UDim2.fromOffset(math.max(size.X - high.X, 0), high.Y - low.Y)
		ring.Visible = true
		ring.Position = UDim2.fromOffset(low.X, low.Y)
		ring.Size = UDim2.fromOffset(high.X - low.X, high.Y - low.Y)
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
		ring:Destroy()
		for _, dim in dims do
			local fade = TweenService:Create(dim, FADE_INFO, { BackgroundTransparency = 1 })
			fade.Completed:Once(function()
				dim:Destroy()
			end)
			fade:Play()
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

--[ Lessons ]--

function TutorialController._lessonDone(self: typeof(TutorialController), id: string): boolean
	return self._did[id] == true
end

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
	local function finish()
		if finished then
			return
		end
		finished = true
		closeSpot()
		closeCard()
		TutorialNetwork.TutorialFreeze.Fire(false)
		self._busy = false
	end
	local card
	card, closeCard = self:_card(lesson.title, { if mobile then lesson.mobile else lesson.keyboard }, lesson.extra, {
		{
			text = "Skip tutorial",
			primary = false,
			onClick = function()
				finish()
				self:_skip()
			end,
		},
	})
	closeSpot = self:_spotlight(lessonTargets(lesson.id), card)

	local before = self._did[lesson.id]
	self._did[lesson.id] = false
	local started = os.clock()
	task.spawn(function()
		while not finished and os.clock() - started < LESSON_TIMEOUT do
			if self._did[lesson.id] then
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
	local room = localPlayer:GetAttribute(TutorialData.COMBAT_ROOM_ATTRIBUTE)
	if type(room) ~= "number" or room < self._lessonIndex or room == self._lastLessonRoom then
		return
	end
	local since = self._roomSince[room]
	if not since then
		since = os.clock()
		self._roomSince[room] = since
	end
	local elapsed = os.clock() - since

	local due = false
	if lesson.id == "roll" then
		due = (elapsed >= ROLL_WATCH_AFTER and enemyWindingUp()) or elapsed >= ROLL_FALLBACK
	elseif elapsed >= LESSON_DELAY then
		if self:_lessonDone(lesson.id) then
			-- They already know it: on to the next, no freeze.
			self._lessonIndex += 1
			return
		end
		due = true
	end
	if due then
		self._lessonIndex += 1
		self._lastLessonRoom = room
		self:_runLesson(lesson)
	end
end

--[ Objective ]--

function TutorialController._applyObjective(self: typeof(TutorialController))
	if self._skipped then
		return
	end
	local id = localPlayer:GetAttribute(TutorialData.OBJECTIVE_ATTRIBUTE)
	local detail = localPlayer:GetAttribute(TutorialData.OBJECTIVE_DETAIL_ATTRIBUTE)
	local spec = if type(id) == "string" then TutorialData.Objectives[id] else nil
	if not spec or type(id) ~= "string" then
		QuestInterfaceController:SetObjective(nil)
		return
	end
	local line = if type(detail) == "string" and detail ~= "" then detail else spec.description
	QuestInterfaceController:SetObjective(id, spec.title, line)

	if id == "extract" then
		local target = localPlayer:FindFirstChild(TutorialData.TARGET_VALUE)
		local portal = if target and target:IsA("ObjectValue") then target.Value else nil
		self:_showCard("extract", portal)
	end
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
		end)
		self:_applyTrail()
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
	RelicOfferInterfaceController.Signals.OnOffered:Connect(function(_payload: any)
		self:_showCard("relic", nil, { RelicOfferInterfaceController.Signals.OnResolved })
	end)
	localPlayer:GetAttributeChangedSignal(TutorialData.SAVED_ATTRIBUTE):Connect(function()
		local saved = localPlayer:GetAttribute(TutorialData.SAVED_ATTRIBUTE)
		if type(saved) == "number" and saved > 0 then
			self:_showCard("saved", nil)
		end
	end)

	-- The lessons and the fountain card, polled.
	task.spawn(function()
		while not self._skipped do
			self:_pollLesson()
			if not self._cardsShown.event and localPlayer:GetAttribute(TutorialData.OBJECTIVE_ATTRIBUTE) == "event" then
				local event = localPlayer:FindFirstChild(EVENT_GUIDE_VALUE)
				local fountain = if event and event:IsA("ObjectValue") then event.Value else nil
				local root = rootOf()
				local at = fountain and positionOf(fountain)
				if root and at and (at - root.Position).Magnitude <= EVENT_CARD_STUDS then
					self:_showCard("event", fountain)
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
