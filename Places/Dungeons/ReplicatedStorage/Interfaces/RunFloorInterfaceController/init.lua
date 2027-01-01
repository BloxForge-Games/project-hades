--!strict
--[[
	Module: RunFloorInterfaceController.lua
	Description:
	THE EXTRACTION RUN's floor title card (2026-12-14, Docs/Extraction.md):
	once the local player's landing cutscene ends on a new floor, "Floor N"
	and the floor's name glide up into place near the top of the screen
	while fading in, hold, then sink back while fading out. Built like the
	relic offer's "Pick a Relic" header and countdown (same font, colours,
	stroke, glide and timings), one row higher so the two never collide.

	Read-only: nothing here talks to the server.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local Workspace = game:GetService("Workspace")

local React = require(ReplicatedStorage.Submodules.Core.Packages.React)
local ReactRoblox = require(ReplicatedStorage.Submodules.Core.Packages["React-Roblox"])
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local TowerData = require(ReplicatedStorage.Submodules.Core.Shared.Data.TowerData)

-- The relic offer header's look (RelicOfferInterfaceController Container:
-- TITLE_*, COUNTDOWN_*, HEADER_*): white title, grey line under it, a black
-- text stroke at half transparency at rest.
local FONT_BOLD = Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.Bold)
local TITLE_COLOR = Color3.fromRGB(255, 255, 255)
local SUBTITLE_COLOR = Color3.fromRGB(208, 208, 208)
local STROKE_REST_TRANSPARENCY = 0.5
-- Where they rest (shares of the screen).
local TITLE_POSITION = Vector2.new(0.5, 0.13)
local TITLE_SIZE = UDim2.fromScale(0.318, 0.058)
local TITLE_MAX_TEXT_SIZE = 50
local SUBTITLE_POSITION = Vector2.new(0.5, 0.182)
local SUBTITLE_SIZE = UDim2.fromScale(0.3, 0.042)
local SUBTITLE_MAX_TEXT_SIZE = 34
-- Arrive HEADER_RISE lower and glide up while fading in, then leave the
-- same way in reverse. "Floor N" and the floor's name move AS ONE, in and
-- out (2026-12-15, the user's call; the name trailed by a beat and left
-- 1.5 s early before), and the fade-in is slower (1.2 s, was 0.5).
local HEADER_RISE = 0.03
local IN_MOVE = TweenInfo.new(1.2, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)
local IN_FADE = TweenInfo.new(1.2, Enum.EasingStyle.Sine, Enum.EasingDirection.Out)
local OUT_MOVE = TweenInfo.new(0.6, Enum.EasingStyle.Quint, Enum.EasingDirection.In)
local OUT_FADE = TweenInfo.new(0.5, Enum.EasingStyle.Sine, Enum.EasingDirection.In)
local HOLD_SECONDS = 6
-- After the landing: a short beat, and a fallback if no landing is seen.
local AFTER_LANDING_SECONDS = 1.75
local LANDING_FALLBACK_SECONDS = 20
-- What each floor is called on its card (the floor's place in the run).
-- The fallback; this place's dungeon's floorNames win (DungeonData,
-- 2026-12-15: "Runegrove Edge", ...).
local FLOOR_TITLES = { "The Edge", "The Depths", "The Heart" }
local function placeFloorNames(): { string }?
	for _, config in DungeonData do
		if config.placeId == game.PlaceId and config.floorNames then
			return config.floorNames
		end
	end
	return nil
end
local PLACE_FLOOR_NAMES = placeFloorNames()

local RunFloorInterfaceController = {
	Name = "RunFloorInterfaceController",
}

local function readFloor(): (number?, number?)
	return tonumber(Workspace:GetAttribute(Attributes.RunFloor)),
		tonumber(Workspace:GetAttribute(Attributes.RunFloorCount))
end

-- Fades a label's text and stroke together off one alpha (0 = rest).
local function bindAlpha(label: TextLabel, alpha: NumberValue): RBXScriptConnection
	local function apply()
		label.TextTransparency = alpha.Value
		label.TextStrokeTransparency = STROKE_REST_TRANSPARENCY + (1 - STROKE_REST_TRANSPARENCY) * alpha.Value
	end
	apply()
	return alpha.Changed:Connect(apply)
end

-- The Endless Tower's floor (Attributes.TowerFloor, the Dungeons
-- TowerService), nil outside a tower run.
local function readTowerFloor(): number?
	return tonumber(Workspace:GetAttribute(Attributes.TowerFloor))
end

-- `title` and `subtitle` replace the layer's own (the Endless Tower's
-- "Floor N" card).
local function TitleCard(props: { floor: number, count: number, title: string?, subtitle: string? })
	local titleRef = React.useRef(nil :: TextLabel?)
	local subRef = React.useRef(nil :: TextLabel?)
	React.useEffect(function()
		local title, sub = titleRef.current, subRef.current
		if not title or not sub then
			return function() end
		end
		local entries = {
			{
				label = title,
				rest = TITLE_POSITION,
				delay = 0,
				outAt = IN_MOVE.Time + HOLD_SECONDS,
				alpha = Instance.new("NumberValue"),
			},
			{
				label = sub,
				rest = SUBTITLE_POSITION,
				delay = 0,
				outAt = IN_MOVE.Time + HOLD_SECONDS,
				alpha = Instance.new("NumberValue"),
			},
		}
		local connections = {}
		local tweens: { Tween } = {}
		local threads: { thread } = {}
		local function play(target: Instance, info: TweenInfo, goal: { [string]: any })
			local tween = TweenService:Create(target, info, goal)
			tween:Play()
			table.insert(tweens, tween)
		end
		for _, entry in entries do
			entry.alpha.Value = 1
			table.insert(connections, bindAlpha(entry.label, entry.alpha))
			entry.label.Position = UDim2.fromScale(entry.rest.X, entry.rest.Y + HEADER_RISE)
			table.insert(
				threads,
				task.delay(entry.delay, function()
					play(entry.label, IN_MOVE, { Position = UDim2.fromScale(entry.rest.X, entry.rest.Y) })
					play(entry.alpha, IN_FADE, { Value = 0 })
				end)
			)
			table.insert(
				threads,
				task.delay(entry.outAt, function()
					play(
						entry.label,
						OUT_MOVE,
						{ Position = UDim2.fromScale(entry.rest.X, entry.rest.Y + HEADER_RISE) }
					)
					play(entry.alpha, OUT_FADE, { Value = 1 })
				end)
			)
		end
		return function()
			for _, thread in threads do
				task.cancel(thread)
			end
			for _, tween in tweens do
				tween:Cancel()
			end
			for _, connection in connections do
				connection:Disconnect()
			end
			for _, entry in entries do
				entry.label.TextTransparency = 1
				entry.label.TextStrokeTransparency = 1
				entry.alpha:Destroy()
			end
		end
	end, { props.floor })

	local subtitle = props.subtitle
		or (PLACE_FLOOR_NAMES and PLACE_FLOOR_NAMES[props.floor])
		or (if props.floor == props.count then "The Final Layer" else FLOOR_TITLES[props.floor] or "")
	local function label(ref: any, position: Vector2, size: UDim2, text: string, color: Color3, maxSize: number)
		return React.createElement("TextLabel", {
			ref = ref,
			AnchorPoint = Vector2.new(0.5, 0.5),
			BackgroundTransparency = 1,
			FontFace = FONT_BOLD,
			Position = UDim2.fromScale(position.X, position.Y + HEADER_RISE),
			Size = size,
			Text = text,
			TextColor3 = color,
			TextScaled = true,
			TextStrokeColor3 = Color3.new(0, 0, 0),
			TextStrokeTransparency = 1,
			TextTransparency = 1,
			ZIndex = 2,
		}, {
			UITextSizeConstraint = React.createElement("UITextSizeConstraint", { MaxTextSize = maxSize }),
		})
	end
	return React.createElement(React.Fragment, nil, {
		Title = label(
			titleRef,
			TITLE_POSITION,
			TITLE_SIZE,
			props.title or string.format("Layer %d", props.floor),
			TITLE_COLOR,
			TITLE_MAX_TEXT_SIZE
		),
		Subtitle = label(subRef, SUBTITLE_POSITION, SUBTITLE_SIZE, subtitle, SUBTITLE_COLOR, SUBTITLE_MAX_TEXT_SIZE),
	})
end

local function Root()
	local initialFloor, initialCount = readFloor()
	local floor, setFloor = React.useState(initialFloor)
	local count, setCount = React.useState(initialCount)
	-- The floor whose card is showing: set only once the landing is over.
	local cardFloor, setCardFloor = React.useState(nil :: number?)
	-- The Endless Tower: its floor changes with every lever pull, with no
	-- landing to wait for, so its card shows at once.
	local towerFloor, setTowerFloor = React.useState(readTowerFloor())
	React.useEffect(function()
		local connection = Workspace:GetAttributeChangedSignal(Attributes.TowerFloor):Connect(function()
			setTowerFloor(readTowerFloor())
		end)
		return function()
			connection:Disconnect()
		end
	end, {})

	React.useEffect(function()
		local function refresh()
			local nextFloor, nextCount = readFloor()
			setFloor(nextFloor)
			setCount(nextCount)
		end
		local a = Workspace:GetAttributeChangedSignal(Attributes.RunFloor):Connect(refresh)
		local b = Workspace:GetAttributeChangedSignal(Attributes.RunFloorCount):Connect(refresh)
		return function()
			a:Disconnect()
			b:Disconnect()
		end
	end, {})

	-- A new floor: wait for the local character's landing to end (its
	-- Landing attribute clears; LandingService), then show the card. A
	-- fallback shows it anyway if no landing is seen.
	React.useEffect(function()
		if not floor then
			return function() end
		end
		local shown = false
		local pending: thread? = nil
		local function show(delay: number)
			if shown then
				return
			end
			shown = true
			pending = task.delay(delay, function()
				setCardFloor(floor)
			end)
		end
		local characterConnection: RBXScriptConnection? = nil
		local function watch(character: Model?)
			if characterConnection then
				characterConnection:Disconnect()
				characterConnection = nil
			end
			if not character then
				return
			end
			local wasLanding = character:GetAttribute(Attributes.Landing) ~= nil
			characterConnection = character:GetAttributeChangedSignal(Attributes.Landing):Connect(function()
				local landing = character:GetAttribute(Attributes.Landing) ~= nil
				if wasLanding and not landing then
					show(AFTER_LANDING_SECONDS)
				end
				wasLanding = landing
			end)
		end
		local localPlayer = Players.LocalPlayer
		watch(localPlayer.Character)
		local added = localPlayer.CharacterAdded:Connect(watch)
		local fallback = task.delay(LANDING_FALLBACK_SECONDS, function()
			show(0)
		end)
		return function()
			added:Disconnect()
			if characterConnection then
				characterConnection:Disconnect()
			end
			task.cancel(fallback)
			if pending then
				task.cancel(pending)
			end
		end
	end, { floor })

	if towerFloor then
		return React.createElement("ScreenGui", {
			Name = "RunFloorInterface",
			IgnoreGuiInset = true,
			ResetOnSpawn = false,
			ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
			ClipToDeviceSafeArea = true,
		}, {
			Card = React.createElement(TitleCard, {
				floor = towerFloor,
				count = 0,
				title = string.format("Floor %d", towerFloor),
				subtitle = if towerFloor % TowerData.FLOORS_PER_STAGE == 0
					then "Boss Floor"
					else TowerData.DISPLAY_NAME,
			}),
		})
	end
	if not cardFloor or not count then
		return nil
	end
	return React.createElement("ScreenGui", {
		Name = "RunFloorInterface",
		IgnoreGuiInset = true,
		ResetOnSpawn = false,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		ClipToDeviceSafeArea = true,
	}, {
		Card = React.createElement(TitleCard, { floor = cardFloor, count = count }),
	})
end

--[ Lifecycle ]--

function RunFloorInterfaceController.Init(_self: typeof(RunFloorInterfaceController))
	local root = ReactRoblox.createRoot(Instance.new("Folder"))
	root:render(ReactRoblox.createPortal(React.createElement(Root), Players.LocalPlayer.PlayerGui))
end

return RunFloorInterfaceController
