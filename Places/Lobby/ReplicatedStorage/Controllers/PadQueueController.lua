--!strict
--[[
	Module: PadQueueController.lua
	Description:
	The queue pads, on this client (2026-12-20). The server runs them
	(PadQueueService) and sends every pad's state (PadsUpdated); this:

	  * Draws a billboard over each pad: "Play Dungeons" when
	    free; the host's name and a countdown while they pick a run; the
	    run and its level, "(2/3 players)" under it, once the lobby is open.
	  * Tells PlayInterfaceController which pad the local player is on
	    (SetPad), which opens the Play screen for a host picking a run and
	    turns PLAY into EXIT (and START, for the host) in a lobby.
	  * Puts up the quick-join card the server offers (PadInvite) in the
	    notification stack; accepting asks to be moved onto the pad
	    (PadQuickJoin). The card comes down when the server says so.

	The pads are found the way the server finds them (PAD_PREFIX models
	under workspace.IgnoreInstances, numbered west to east).
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Imports ]--

local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local PartyNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Party)
local PlayInterfaceController = require(ReplicatedStorage.Submodules.Core.Source.Interfaces.PlayInterfaceController)
local Theme = require(ReplicatedStorage.Submodules.Core.Source.Interfaces.PlayInterfaceController.ReactComponents.Theme)
local UserNotificationSystem = require(ReplicatedStorage.Submodules.Core.Libraries.UserNotificationSystem).Controller

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local PAD_PREFIX = "Heroes_Rock_Platform"
local FIND_TIMEOUT_SECONDS = 30
-- The billboard: its size in studs and its height over the pad's top.
-- (2026-12-21: taller and wider for a bigger title, was 12 x 3.6, and
-- lower, was 5.5: the title sits 0.35 studs lower than before.)
-- (Wider again, 18 from 14, for the level in the title, 2026-12-21.)
local BILLBOARD_SIZE = UDim2.new(18, 0, 4, 0)
local BILLBOARD_LIFT = 5.15
local BILLBOARD_MAX_DISTANCE = 140
-- The quick-join card's life (the server takes it down sooner when the
-- lobby fills, starts or closes).
local INVITE_SECONDS = 45
local TITLE_COLOR = Color3.fromRGB(255, 255, 255)
local ACCENT_COLOR = Color3.fromRGB(255, 170, 0)
-- An open lobby's title takes its difficulty's colour (2026-12-21); one
-- not listed stays ACCENT_COLOR.
local DIFFICULTY_COLORS: { [string]: Color3 } = {
	Easy = Color3.fromRGB(85, 255, 127),
	Normal = Color3.fromRGB(255, 220, 90),
	Hard = Color3.fromRGB(255, 170, 0),
	Nightmare = Color3.fromRGB(255, 92, 92),
}
local SUB_COLOR = Color3.fromRGB(200, 200, 200)
-- The outline sits back a little so the words read softer.
local STROKE_TRANSPARENCY = 0.45

--[ Types ]--

type PadState = {
	PadId: number,
	Phase: "Idle" | "Choosing" | "Lobby",
	HostUserId: number,
	EndsAt: number,
	DungeonId: string,
	Difficulty: string,
	Squad: number,
	MinLevel: number,
	Members: { number },
}

type Board = {
	title: TextLabel,
	sub: TextLabel,
}

--[ Controller ]--

local PadQueueController = {
	Name = "PadQueueController",
	Dependencies = { PlayInterfaceController } :: { any },
}

local boards: { [number]: Board } = {}
local states: { [number]: PadState } = {}
local myPadKey = ""

--[ Helpers ]--

local function displayName(userId: number): string
	local player = Players:GetPlayerByUserId(userId)
	return if player then player.DisplayName else "Someone"
end

local function runName(state: PadState): string
	local dungeon = DungeonData[state.DungeonId]
	return (if dungeon then dungeon.displayName else state.DungeonId) .. " · " .. state.Difficulty
end

local function inviteKey(padId: number): string
	return "pad:" .. tostring(padId)
end

local function label(name: string, position: UDim2, size: UDim2, color: Color3, parent: Instance): TextLabel
	local text = Instance.new("TextLabel")
	text.Name = name
	text.BackgroundTransparency = 1
	text.Position = position
	text.Size = size
	text.FontFace = Theme.FONT_HEAVY
	text.TextScaled = true
	text.TextColor3 = color
	text.Text = ""
	local stroke = Instance.new("UIStroke")
	stroke.Color = Theme.TEXT_STROKE_COLOR
	stroke.Thickness = 2
	stroke.Transparency = STROKE_TRANSPARENCY
	stroke.Parent = text
	text.Parent = parent
	return text
end

-- A billboard over `model`'s top.
local function buildBoard(model: Model): Board
	local box, size = model:GetBoundingBox()
	local anchor = Instance.new("Part")
	anchor.Name = "PadBoardAnchor"
	anchor.Anchored = true
	anchor.CanCollide = false
	anchor.CanQuery = false
	anchor.CanTouch = false
	anchor.Transparency = 1
	anchor.Size = Vector3.one * 0.2
	anchor.Position = box.Position + Vector3.new(0, size.Y / 2 + BILLBOARD_LIFT, 0)
	anchor.Parent = workspace
	local gui = Instance.new("BillboardGui")
	gui.Name = "PadBoard"
	gui.Adornee = anchor
	gui.Size = BILLBOARD_SIZE
	gui.MaxDistance = BILLBOARD_MAX_DISTANCE
	gui.LightInfluence = 0
	gui.ResetOnSpawn = false
	gui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")
	-- Title 2.4 studs tall (was 2), the line under it 1.08 as before.
	local title = label("Title", UDim2.fromScale(0, 0), UDim2.fromScale(1, 0.6), TITLE_COLOR, gui)
	local sub = label("Sub", UDim2.fromScale(0, 0.62), UDim2.fromScale(1, 0.27), SUB_COLOR, gui)
	return { title = title, sub = sub }
end

-- What `state`'s board says now.
local function drawBoard(board: Board, state: PadState?)
	if not state or state.Phase == "Idle" then
		board.title.Text = "Play Dungeons"
		board.title.TextColor3 = TITLE_COLOR
		board.sub.Text = "Step on to create a lobby"
	elseif state.Phase == "Choosing" then
		local left = math.max(0, math.ceil(state.EndsAt - workspace:GetServerTimeNow()))
		board.title.Text = tostring(left)
		board.title.TextColor3 = ACCENT_COLOR
		board.sub.Text = displayName(state.HostUserId) .. " is setting up a lobby"
	else
		-- "Runegrove Forest · Easy (Lvl. 1+)" over "(1/2 players)".
		board.title.Text = runName(state) .. string.format(" (Lvl. %d+)", state.MinLevel)
		board.title.TextColor3 = DIFFICULTY_COLORS[state.Difficulty] or ACCENT_COLOR
		board.sub.Text = string.format("(%d/%d players)", #state.Members, state.Squad)
	end
end

--[ State ]--

-- The local player's pad, as PlayInterfaceController wants it.
local function myPad(): PlayInterfaceController.Pad?
	local me = Players.LocalPlayer.UserId
	for _, state in states do
		if state.Phase == "Choosing" and state.HostUserId == me then
			return { padId = state.PadId, phase = "Choosing", isHost = true }
		end
		if state.Phase == "Lobby" and table.find(state.Members, me) then
			return { padId = state.PadId, phase = "Lobby", isHost = state.HostUserId == me }
		end
	end
	return nil
end

local function onPads(list: { PadState })
	table.clear(states)
	for _, state in list do
		states[state.PadId] = state
	end
	for padId, board in boards do
		drawBoard(board, states[padId])
	end
	local pad = myPad()
	local key = if pad then ("%d|%s|%s"):format(pad.padId, pad.phase, tostring(pad.isHost)) else ""
	if key ~= myPadKey then
		myPadKey = key
		PlayInterfaceController:SetPad(pad)
	end
end

local function onInvite(invite: { PadId: number, Open: boolean })
	if not invite.Open then
		UserNotificationSystem:CloseRequest(inviteKey(invite.PadId))
		return
	end
	local state = states[invite.PadId]
	local text = if state and state.Phase == "Lobby"
		then ("%s is starting %s (%d/%d). Join?"):format(
			displayName(state.HostUserId),
			runName(state),
			#state.Members,
			state.Squad
		)
		else "A party is forming on a queue pad. Join?"
	UserNotificationSystem:ShowRequest({
		key = inviteKey(invite.PadId),
		titleText = "Quick Join",
		titleTextColor3 = Theme.ACCENT_TEXT_COLOR,
		text = text,
		acceptText = "Join",
		declineText = "No thanks",
		seconds = INVITE_SECONDS,
		onRespond = function(accepted: boolean)
			if accepted then
				PartyNetwork.PadQuickJoin.Fire(invite.PadId)
			end
		end,
	})
end

--[ Lifecycle ]--

function PadQueueController.Start(_self: typeof(PadQueueController))
	PartyNetwork.PadsUpdated.On(onPads)
	PartyNetwork.PadInvite.On(onInvite)
	task.spawn(function()
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, FIND_TIMEOUT_SECONDS)
		if not ignore then
			return
		end
		local found: { Model } = {}
		for _, descendant in ignore:GetDescendants() do
			if descendant:IsA("Model") and string.sub(descendant.Name, 1, #PAD_PREFIX) == PAD_PREFIX then
				table.insert(found, descendant)
			end
		end
		table.sort(found, function(a: Model, b: Model)
			return a:GetPivot().Position.X < b:GetPivot().Position.X
		end)
		for index, model in found do
			boards[index] = buildBoard(model)
			drawBoard(boards[index], states[index])
		end
		-- The countdown ticks between updates.
		local last = 0
		RunService.Heartbeat:Connect(function()
			local clock = os.clock()
			if clock - last < 0.2 then
				return
			end
			last = clock
			for padId, state in states do
				local board = boards[padId]
				if board and state.Phase == "Choosing" then
					drawBoard(board, state)
				end
			end
		end)
	end)
end

return PadQueueController
