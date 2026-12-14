--!strict
--[[
	Module: RunFloorInterfaceController.lua
	Description:
	THE EXTRACTION RUN's HUD (2026-12-14, Docs/Extraction.md):

	  tracker      top right: "Floor 2 / 3", from workspace
	               Attributes.RunFloor / RunFloorCount (RunFlowService)
	  at risk      under it: the Gold, Crystals and gear the player carries
	               (the run escrow), lost if they die before extracting
	  title card   a floor's name fades in at the screen centre whenever
	               the floor changes

	Read-only: nothing here talks to the server.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local Workspace = game:GetService("Workspace")

local React = require(ReplicatedStorage.Submodules.Core.Packages.React)
local ReactRoblox = require(ReplicatedStorage.Submodules.Core.Packages["React-Roblox"])
local PlayerNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Player)
local RemoteProperty = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Network.RemoteProperty)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)

local FONT = Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.Bold)
local HEAVY = Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.Heavy)
local GOLD_COLOR = Color3.fromRGB(255, 200, 70)
local CRYSTAL_COLOR = Color3.fromRGB(150, 140, 255)
local RISK_COLOR = Color3.fromRGB(255, 120, 100)
-- The title card: hold, then fade.
local CARD_HOLD_SECONDS = 2.2
local CARD_FADE_SECONDS = 0.8
-- What each floor is called on its card (the floor's place in the run).
local FLOOR_TITLES = { "The Descent", "The Depths", "The Heart" }

local RunFloorInterfaceController = {
	Name = "RunFloorInterfaceController",
}

local EscrowData = RemoteProperty.Client({
	changed = PlayerNetwork.EscrowDataChanged,
	get = PlayerNetwork.GetEscrowData,
})

local function hex(color: Color3): string
	return "#" .. color:ToHex()
end

local function readFloor(): (number?, number?)
	return tonumber(Workspace:GetAttribute(Attributes.RunFloor)),
		tonumber(Workspace:GetAttribute(Attributes.RunFloorCount))
end

local function TitleCard(props: { floor: number, count: number })
	local labelRef = React.useRef(nil :: TextLabel?)
	local subRef = React.useRef(nil :: TextLabel?)
	React.useEffect(function()
		local label, sub = labelRef.current, subRef.current
		if not label or not sub then
			return function() end
		end
		label.TextTransparency = 0
		sub.TextTransparency = 0
		local alive = true
		task.delay(CARD_HOLD_SECONDS, function()
			if not alive then
				return
			end
			local info = TweenInfo.new(CARD_FADE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
			TweenService:Create(label, info, { TextTransparency = 1 }):Play()
			TweenService:Create(sub, info, { TextTransparency = 1 }):Play()
		end)
		return function()
			alive = false
		end
	end, { props.floor })
	local title = if props.floor == props.count then "The Final Floor" else FLOOR_TITLES[props.floor] or ""
	return React.createElement("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		BackgroundTransparency = 1,
		Position = UDim2.fromScale(0.5, 0.3),
		Size = UDim2.fromOffset(600, 90),
	}, {
		Floor = React.createElement("TextLabel", {
			ref = labelRef,
			BackgroundTransparency = 1,
			FontFace = HEAVY,
			Size = UDim2.new(1, 0, 0, 56),
			Text = string.format("FLOOR %d", props.floor),
			TextColor3 = Color3.new(1, 1, 1),
			TextSize = 52,
			TextTransparency = 1,
		}, {
			Stroke = React.createElement("UIStroke", { Color = Color3.new(0, 0, 0), Thickness = 2 }),
		}),
		Title = React.createElement("TextLabel", {
			ref = subRef,
			BackgroundTransparency = 1,
			FontFace = FONT,
			Position = UDim2.fromOffset(0, 58),
			Size = UDim2.new(1, 0, 0, 26),
			Text = title,
			TextColor3 = Color3.fromRGB(220, 200, 255),
			TextSize = 24,
			TextTransparency = 1,
		}, {
			Stroke = React.createElement("UIStroke", { Color = Color3.new(0, 0, 0), Thickness = 1.5 }),
		}),
	})
end

local function Root()
	local initialFloor, initialCount = readFloor()
	local floor, setFloor = React.useState(initialFloor)
	local count, setCount = React.useState(initialCount)
	local escrow, setEscrow = React.useState(nil :: any)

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

	React.useEffect(function()
		return EscrowData:Observe(function(value: any)
			setEscrow(value)
		end)
	end, {})

	if not floor or not count then
		return nil
	end
	local coins = if type(escrow) == "table" then tonumber(escrow.coins) or 0 else 0
	local crystals = if type(escrow) == "table" then tonumber(escrow.arcaneCrystals) or 0 else 0
	local gear = if type(escrow) == "table" and type(escrow.items) == "table" then #escrow.items else 0
	local carrying = coins > 0 or crystals > 0 or gear > 0

	return React.createElement("ScreenGui", {
		Name = "RunFloorInterface",
		IgnoreGuiInset = true,
		ResetOnSpawn = false,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		ClipToDeviceSafeArea = true,
	}, {
		Tracker = React.createElement("Frame", {
			AnchorPoint = Vector2.new(1, 0),
			BackgroundColor3 = Color3.fromRGB(14, 14, 20),
			BackgroundTransparency = 0.35,
			BorderSizePixel = 0,
			Position = UDim2.new(1, -16, 0, 64),
			Size = UDim2.fromOffset(230, if carrying then 54 else 30),
			ZIndex = 1,
		}, {
			Corner = React.createElement("UICorner", { CornerRadius = UDim.new(0, 8) }),
			Floor = React.createElement("TextLabel", {
				BackgroundTransparency = 1,
				FontFace = HEAVY,
				Position = UDim2.fromOffset(0, 5),
				Size = UDim2.new(1, 0, 0, 20),
				Text = string.format("Floor %d / %d", floor, count),
				TextColor3 = Color3.new(1, 1, 1),
				TextSize = 18,
				ZIndex = 2,
			}),
			AtRisk = if carrying
				then React.createElement("TextLabel", {
					BackgroundTransparency = 1,
					FontFace = FONT,
					Position = UDim2.fromOffset(0, 28),
					RichText = true,
					Size = UDim2.new(1, 0, 0, 18),
					Text = string.format(
						'<font color="%s">At risk</font>  <font color="%s">%d</font> Gold  <font color="%s">%d</font> Crys  %d gear',
						hex(RISK_COLOR),
						hex(GOLD_COLOR),
						coins,
						hex(CRYSTAL_COLOR),
						crystals,
						gear
					),
					TextColor3 = Color3.new(1, 1, 1),
					TextSize = 13,
					ZIndex = 2,
				})
				else nil,
		}),
		Card = React.createElement(TitleCard, { floor = floor, count = count }),
	})
end

--[ Lifecycle ]--

function RunFloorInterfaceController.Init(_self: typeof(RunFloorInterfaceController))
	local root = ReactRoblox.createRoot(Instance.new("Folder"))
	root:render(ReactRoblox.createPortal(React.createElement(Root), Players.LocalPlayer.PlayerGui))
end

return RunFloorInterfaceController
