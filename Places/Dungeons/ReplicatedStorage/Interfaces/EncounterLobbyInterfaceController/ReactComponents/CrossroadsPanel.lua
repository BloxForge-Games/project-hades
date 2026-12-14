--!strict
--[[
	Module: CrossroadsPanel.lua
	Description:
	THE CROSSROADS (2026-12-14, the extraction run, Docs/Extraction.md): the
	choice after a non-final floor's boss, under the countdown banner while
	the NextDungeon lobby is up.

	  header    "Floor N cleared"
	  at risk   what the player carries (the run escrow): lost on a death
	  buttons   Extract (DungeonNetwork.CrossroadsChoose false: the portal
	            now, the loot banked) and Descend (true: counts as standing
	            on the pad)
	  party     everyone's choice (Players' Attributes.CrossroadsChoice)

	A player who chooses nothing extracts when the timer ends (the safe
	default, RunFlowService.ResolveCrossroads).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local React = require(ReplicatedStorage.Submodules.Core.Packages.React)
local DungeonNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Dungeon)
local PlayerNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Player)
local RemoteProperty = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Network.RemoteProperty)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)

local FONT = Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.Bold)
local HEAVY = Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.Heavy)

local WIDTH = 460
local EXTRACT_COLOR = Color3.fromRGB(60, 170, 110)
local DESCEND_COLOR = Color3.fromRGB(150, 70, 220)
local RISK_COLOR = Color3.fromRGB(255, 120, 100)
local GOLD_COLOR = Color3.fromRGB(255, 200, 70)
local CRYSTAL_COLOR = Color3.fromRGB(150, 140, 255)
local MUTED = Color3.fromRGB(190, 190, 200)

-- The local player's run escrow { items, coins, arcaneCrystals, ... }.
local EscrowData = RemoteProperty.Client({
	changed = PlayerNetwork.EscrowDataChanged,
	get = PlayerNetwork.GetEscrowData,
})

local function hex(color: Color3): string
	return "#" .. color:ToHex()
end

local function button(props: {
	text: string,
	color: Color3,
	position: UDim2,
	enabled: boolean,
	onActivated: () -> (),
})
	return React.createElement("TextButton", {
		AnchorPoint = Vector2.new(0.5, 0),
		AutoButtonColor = props.enabled,
		Interactable = props.enabled,
		BackgroundColor3 = props.color,
		BackgroundTransparency = if props.enabled then 0 else 0.5,
		BorderSizePixel = 0,
		FontFace = HEAVY,
		Position = props.position,
		Size = UDim2.fromOffset(200, 46),
		Text = props.text,
		TextColor3 = Color3.new(1, 1, 1),
		TextSize = 19,
		ZIndex = 3,
		[React.Event.Activated] = props.onActivated,
	}, {
		Corner = React.createElement("UICorner", { CornerRadius = UDim.new(0, 10) }),
		Stroke = React.createElement("UIStroke", {
			ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
			Color = Color3.new(1, 1, 1),
			Transparency = 0.7,
			Thickness = 1.5,
		}),
		TextStroke = React.createElement("UIStroke", { Color = Color3.new(0, 0, 0), Thickness = 1.2 }),
	})
end

local function CrossroadsPanel(props: { visible: boolean })
	local escrow, setEscrow = React.useState(nil :: any)
	-- Bumped whenever anyone's choice changes (or the roster does).
	local partyTick, setPartyTick = React.useState(0)

	React.useEffect(function()
		return EscrowData:Observe(function(value: any)
			setEscrow(value)
		end)
	end, {})

	React.useEffect(function()
		local connections: { RBXScriptConnection } = {}
		local function bump()
			setPartyTick(function(value: number)
				return value + 1
			end)
		end
		local function watch(player: Player)
			table.insert(connections, player:GetAttributeChangedSignal(Attributes.CrossroadsChoice):Connect(bump))
		end
		for _, player in Players:GetPlayers() do
			watch(player)
		end
		table.insert(
			connections,
			Players.PlayerAdded:Connect(function(player: Player)
				watch(player)
				bump()
			end)
		)
		table.insert(connections, Players.PlayerRemoving:Connect(bump))
		return function()
			for _, connection in connections do
				connection:Disconnect()
			end
		end
	end, {})
	local _ = partyTick

	local localPlayer = Players.LocalPlayer
	local myChoice = localPlayer:GetAttribute(Attributes.CrossroadsChoice)
	if not props.visible or myChoice == "Extract" then
		return nil
	end

	local floor = tonumber(Workspace:GetAttribute(Attributes.RunFloor)) or 1
	local coins = if type(escrow) == "table" then tonumber(escrow.coins) or 0 else 0
	local crystals = if type(escrow) == "table" then tonumber(escrow.arcaneCrystals) or 0 else 0
	local gear = if type(escrow) == "table" and type(escrow.items) == "table" then #escrow.items else 0

	local party = {}
	local players = Players:GetPlayers()
	table.sort(players, function(a: Player, b: Player)
		return a.UserId < b.UserId
	end)
	if #players > 1 then
		for index, player in players do
			local choice = player:GetAttribute(Attributes.CrossroadsChoice)
			local status = if choice == "Descend"
				then string.format(
					'<font color="%s">Descending</font>',
					hex(DESCEND_COLOR:Lerp(Color3.new(1, 1, 1), 0.35))
				)
				elseif choice == "Extract" then string.format(
					'<font color="%s">Extracted</font>',
					hex(EXTRACT_COLOR)
				)
				else string.format('<font color="%s">Deciding…</font>', hex(MUTED))
			party["Member" .. index] = React.createElement("TextLabel", {
				BackgroundTransparency = 1,
				FontFace = FONT,
				LayoutOrder = index,
				RichText = true,
				Size = UDim2.new(1, 0, 0, 18),
				Text = (if player == localPlayer then "You" else player.DisplayName) .. "  " .. status,
				TextColor3 = Color3.new(1, 1, 1),
				TextSize = 15,
				ZIndex = 3,
			})
		end
		party.Layout = React.createElement("UIListLayout", {
			HorizontalAlignment = Enum.HorizontalAlignment.Center,
			SortOrder = Enum.SortOrder.LayoutOrder,
			Padding = UDim.new(0, 2),
		})
	end
	local partyHeight = if #players > 1 then #players * 20 + 6 else 0
	local descending = myChoice == "Descend"

	return React.createElement("Frame", {
		AnchorPoint = Vector2.new(0.5, 1),
		BackgroundColor3 = Color3.fromRGB(18, 18, 24),
		BackgroundTransparency = 0.2,
		BorderSizePixel = 0,
		Position = UDim2.new(0.5, 0, 1, -110),
		Size = UDim2.fromOffset(WIDTH, 168 + partyHeight),
		ZIndex = 2,
	}, {
		Corner = React.createElement("UICorner", { CornerRadius = UDim.new(0, 12) }),
		Stroke = React.createElement("UIStroke", { Color = DESCEND_COLOR, Thickness = 2, Transparency = 0.4 }),
		Title = React.createElement("TextLabel", {
			BackgroundTransparency = 1,
			FontFace = HEAVY,
			Position = UDim2.fromOffset(0, 10),
			Size = UDim2.new(1, 0, 0, 26),
			Text = string.format("Floor %d cleared", floor),
			TextColor3 = Color3.new(1, 1, 1),
			TextSize = 24,
			ZIndex = 3,
		}),
		AtRisk = React.createElement("TextLabel", {
			BackgroundTransparency = 1,
			FontFace = FONT,
			Position = UDim2.fromOffset(0, 40),
			RichText = true,
			Size = UDim2.new(1, 0, 0, 20),
			Text = string.format(
				'Carrying <font color="%s">%d Gold</font>, <font color="%s">%d Crystals</font>, %d gear',
				hex(GOLD_COLOR),
				coins,
				hex(CRYSTAL_COLOR),
				crystals,
				gear
			),
			TextColor3 = Color3.new(1, 1, 1),
			TextSize = 16,
			ZIndex = 3,
		}),
		Warning = React.createElement("TextLabel", {
			BackgroundTransparency = 1,
			FontFace = FONT,
			Position = UDim2.fromOffset(0, 60),
			Size = UDim2.new(1, 0, 0, 18),
			Text = "All of it is lost if you die deeper. Equipped gear is always safe.",
			TextColor3 = RISK_COLOR,
			TextSize = 13,
			ZIndex = 3,
		}),
		Extract = button({
			text = "Extract",
			color = EXTRACT_COLOR,
			position = UDim2.new(0.5, -106, 0, 88),
			enabled = true,
			onActivated = function()
				DungeonNetwork.CrossroadsChoose.Fire(false)
			end,
		}),
		Descend = button({
			text = if descending then "Descending ✓" else string.format("Descend to Floor %d", floor + 1),
			color = DESCEND_COLOR,
			position = UDim2.new(0.5, 106, 0, 88),
			enabled = not descending,
			onActivated = function()
				DungeonNetwork.CrossroadsChoose.Fire(true)
			end,
		}),
		Hint = React.createElement("TextLabel", {
			BackgroundTransparency = 1,
			FontFace = FONT,
			Position = UDim2.fromOffset(0, 140),
			Size = UDim2.new(1, 0, 0, 16),
			Text = "Undecided when the timer ends? You extract.",
			TextColor3 = MUTED,
			TextSize = 12,
			ZIndex = 3,
		}),
		Party = if #players > 1
			then React.createElement("Frame", {
				BackgroundTransparency = 1,
				Position = UDim2.fromOffset(0, 162),
				Size = UDim2.new(1, 0, 0, partyHeight),
				ZIndex = 3,
			}, party)
			else nil,
	})
end

return CrossroadsPanel
