--!strict
--[[
	Module: PadQueueController.lua
	Description:
	The queue pads, on this client (2026-12-20). The server runs them
	(PadQueueService) and sends every pad's state (PadsUpdated); this:

	  * Draws a billboard over each pad: "Play Dungeons" when
	    free; the host's name and a countdown while they pick a run. Once
	    the lobby is open (2026-12-23, after the user's reference): the
	    difficulty in its colour, the dungeon big in white, "Starting in:
	    N" in orange (the server starts the run when that runs out,
	    PadQueueService LOBBY_SECONDS) and the players, "1/2".
	  * Tints each pad's baked ring (LobbyNpcAuraController bakes it
	    blue, 2026-12-21): blue while free, orange while the host picks a
	    run (only the host can set it up: the server turns others away),
	    green once the lobby is open.
	  * Tells PlayInterfaceController which pad the local player is on
	    (SetPad), which opens the Play screen for a host picking a run and
	    turns PLAY into EXIT (and START, for the host) in a lobby.
	  * Puts up the quick-join card the server offers (PadInvite) in the
	    notification stack; accepting asks to be moved onto the pad
	    (PadQuickJoin). The card comes down when the server says so.

	It also hides the nameplate of everyone standing on a pad
	(2026-12-22): plates draw over everything, and a crowd on a pad
	covered its board. They come back as players step off
	(NameplateController.SetHiddenFor).

	The pads are found the way the server finds them (PAD_PREFIX models
	under workspace.IgnoreInstances, numbered west to east).
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Imports ]--

local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local DungeonData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DungeonData)
local PartyNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Party)
local NameplateController = require(ReplicatedStorage.Submodules.Core.Source.Controllers.NameplateController)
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
-- (Taller, 6.4 from 4, for the lobby's four lines, 2026-12-23: the
-- extra height is on top, so the free and picking boards sit where they
-- did.)
local BOARD_HEIGHT = 6.4
local OLD_BOARD_HEIGHT = 4
local BILLBOARD_SIZE = UDim2.new(18, 0, BOARD_HEIGHT, 0)
local BILLBOARD_LIFT = 5.15 + (BOARD_HEIGHT - OLD_BOARD_HEIGHT) / 2
local BILLBOARD_MAX_DISTANCE = 140
-- The quick-join card's life (the server takes it down sooner when the
-- lobby fills, starts or closes).
local INVITE_SECONDS = 45
-- Standing on a pad, for the nameplates: within PAD_STAND_STUDS of its
-- centre, flat (its ring is 8.9 out, plus a body's width), and at most
-- PAD_STAND_HEIGHT above or below its top.
local PAD_STAND_STUDS = 10
local PAD_STAND_HEIGHT = 8
local PLATE_SOURCE = "PadQueue"
local TITLE_COLOR = Color3.fromRGB(255, 255, 255)
local SUB_COLOR = Color3.fromRGB(200, 200, 200)
-- The line under the title is its colour pulled this far toward
-- SUB_COLOR, so it reads a little greyed out (2026-12-21). Title and
-- line take the ring's colour while the host picks a run (orange) and
-- once the lobby is open (green).
local SUB_GREY = 0.45
-- The line's height, as a share of the board: one size on every pad
-- (2026-12-21, a little under the 0.27 it was), sitting just under the
-- title's text (a long title is fitted to the width and so sits shorter).
-- (Shares of the old 4-stud board, scaled to the taller one.)
local SCALE = OLD_BOARD_HEIGHT / BOARD_HEIGHT
local SUB_HEIGHT = 0.22 * SCALE
local SUB_GAP = 0.02 * SCALE
local TITLE_HEIGHT = 0.6 * SCALE
-- Where the title starts: the free and picking boards keep the old
-- board's spot (its bottom 4 studs); the lobby's title sits higher to
-- leave room for two lines under it and the difficulty over it.
local TITLE_TOP = 1 - OLD_BOARD_HEIGHT / BOARD_HEIGHT
local LOBBY_TITLE_TOP = 0.17
local LOBBY_TOP_HEIGHT = 0.15
local LOBBY_COUNT_HEIGHT = 0.17
-- The lobby board's colours (the reference): the dungeon white, the
-- countdown orange, the count white, the difficulty in its own colour.
local STARTING_COLOR = Color3.fromRGB(255, 170, 0)
local DIFFICULTY_COLORS: { [string]: Color3 } = {
	Easy = Color3.fromRGB(40, 150, 255),
	Normal = Color3.fromRGB(255, 120, 40),
	Hard = Color3.fromRGB(200, 60, 255),
	-- The Endless Tower (TowerData.KEY): gold.
	Tower = Color3.fromRGB(255, 200, 60),
}
-- The pad rings (baked by LobbyNpcAuraController under
-- IgnoreInstances.AuraRings, named PAD_RING_NAME, all PAD_IDLE_TINT).
-- The rest of a ring's look copies the aura controller's numbers.
local RINGS_FOLDER_NAME = "AuraRings"
local PAD_RING_NAME = "AuraRing_Pad"
local PAD_IDLE_TINT = Color3.fromRGB(70, 165, 255)
local PAD_CHOOSING_TINT = Color3.fromRGB(255, 140, 40)
-- (Darker, from 90, 230, 120, 2026-12-21.)
local PAD_LOBBY_TINT = Color3.fromRGB(60, 195, 95)
local RING_PALE_TINT = 0.85
local RING_GLOW_BOOST = 1.5
-- How long a ring takes to change colour.
local RING_FADE_SECONDS = 0.6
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
	-- The lobby's difficulty (over the title) and player count (under
	-- the countdown); blank otherwise.
	top: TextLabel,
	count: TextLabel,
	fit: () -> (),
}

-- A pad's ring, and its colour fading from `from` to `to`.
type Ring = {
	beams: { Beam },
	decals: { Decal },
	emitters: { ParticleEmitter },
	from: Color3,
	to: Color3,
	since: number,
	-- Whether `to` has been painted (a long frame can jump past the
	-- fade's end, which must still be painted).
	settled: boolean,
}

--[ Controller ]--

local PadQueueController = {
	Name = "PadQueueController",
	Dependencies = { PlayInterfaceController } :: { any },
}

local boards: { [number]: Board } = {}
local rings: { [number]: Ring } = {}
local states: { [number]: PadState } = {}
local myPadKey = ""
-- Each pad's top centre (for who stands on it) and who is hidden now.
local padTops: { Vector3 } = {}
local platesHidden: { [Player]: boolean? } = {}

--[ Helpers ]--

local function displayName(userId: number): string
	local player = Players:GetPlayerByUserId(userId)
	return if player then player.DisplayName else "Someone"
end

local function runName(state: PadState): string
	local dungeon = DungeonData[state.DungeonId]
	return (if dungeon then dungeon.displayName else state.DungeonId)
		.. " · "
		.. DifficultyData.DisplayName(state.Difficulty)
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
	local title = label("Title", UDim2.fromScale(0, TITLE_TOP), UDim2.fromScale(1, TITLE_HEIGHT), TITLE_COLOR, gui)
	local sub = label("Sub", UDim2.fromScale(0, 0), UDim2.fromScale(1, SUB_HEIGHT), SUB_COLOR, gui)
	local top = label("Top", UDim2.fromScale(0, 0), UDim2.fromScale(1, LOBBY_TOP_HEIGHT), TITLE_COLOR, gui)
	local count = label("Count", UDim2.fromScale(0, 0), UDim2.fromScale(1, LOBBY_COUNT_HEIGHT), TITLE_COLOR, gui)
	-- The lines hug the title's text: the difficulty just over it, the
	-- line and the count just under it.
	local function fit()
		local labelHeight = title.AbsoluteSize.Y
		if labelHeight <= 0 then
			return
		end
		local fill = math.clamp(title.TextBounds.Y / labelHeight, 0, 1)
		local titleTop = title.Position.Y.Scale
		local textTop = titleTop + TITLE_HEIGHT / 2 * (1 - fill)
		local textBottom = titleTop + TITLE_HEIGHT / 2 * (1 + fill)
		top.Position = UDim2.fromScale(0, textTop - LOBBY_TOP_HEIGHT)
		sub.Position = UDim2.fromScale(0, textBottom + SUB_GAP)
		count.Position = UDim2.fromScale(0, textBottom + SUB_GAP + SUB_HEIGHT + SUB_GAP)
	end
	title:GetPropertyChangedSignal("TextBounds"):Connect(fit)
	title:GetPropertyChangedSignal("AbsoluteSize"):Connect(fit)
	return { title = title, sub = sub, top = top, count = count, fit = fit }
end

-- The ring baked round `model` (the AuraRings ring nearest its centre).
local function findRing(model: Model, folder: Instance): Ring?
	local centre = model:GetBoundingBox().Position
	local best: Model?, bestDistance = nil, math.huge
	for _, child in folder:GetChildren() do
		if child.Name == PAD_RING_NAME and child:IsA("Model") then
			local offset = child:GetPivot().Position - centre
			local distance = Vector2.new(offset.X, offset.Z).Magnitude
			if distance < bestDistance then
				best, bestDistance = child, distance
			end
		end
	end
	if not best then
		return nil
	end
	local ring: Ring = {
		beams = {},
		decals = {},
		emitters = {},
		from = PAD_IDLE_TINT,
		to = PAD_IDLE_TINT,
		since = 0,
		settled = true,
	}
	for _, descendant in best:GetDescendants() do
		if descendant:IsA("Beam") then
			table.insert(ring.beams, descendant)
		elseif descendant:IsA("Decal") then
			table.insert(ring.decals, descendant)
		elseif descendant:IsA("ParticleEmitter") then
			table.insert(ring.emitters, descendant)
		end
	end
	return ring
end

local function paintRing(ring: Ring, tint: Color3)
	for _, beam in ring.beams do
		beam.Color = ColorSequence.new(tint)
	end
	for _, decal in ring.decals do
		decal.Color3 = Color3.new(tint.R * RING_GLOW_BOOST, tint.G * RING_GLOW_BOOST, tint.B * RING_GLOW_BOOST)
	end
	local sequence = ColorSequence.new(Color3.new(1, 1, 1):Lerp(tint, RING_PALE_TINT), tint)
	for _, emitter in ring.emitters do
		emitter.Color = sequence
	end
end

-- Starts `padId`'s ring fading to its colour for `state`.
local function aimRing(padId: number, state: PadState?)
	local ring = rings[padId]
	if not ring then
		return
	end
	local phase = if state then state.Phase else "Idle"
	local tint = if phase == "Choosing"
		then PAD_CHOOSING_TINT
		elseif phase == "Lobby" then PAD_LOBBY_TINT
		else PAD_IDLE_TINT
	if tint == ring.to then
		return
	end
	local share = math.clamp((os.clock() - ring.since) / RING_FADE_SECONDS, 0, 1)
	ring.from = ring.from:Lerp(ring.to, share * share * (3 - 2 * share))
	ring.to = tint
	ring.since = os.clock()
	ring.settled = false
end

local function stepRings()
	local now = os.clock()
	for _, ring in rings do
		if not ring.settled then
			local share = math.clamp((now - ring.since) / RING_FADE_SECONDS, 0, 1)
			ring.settled = share >= 1
			share = share * share * (3 - 2 * share)
			paintRing(ring, ring.from:Lerp(ring.to, share))
		end
	end
end

-- What `state`'s board says now.
local function drawBoard(board: Board, state: PadState?)
	local lobby = state ~= nil and state.Phase == "Lobby"
	local titleTop = if lobby then LOBBY_TITLE_TOP else TITLE_TOP
	if board.title.Position.Y.Scale ~= titleTop then
		board.title.Position = UDim2.fromScale(0, titleTop)
		board.fit()
	end
	if not lobby then
		board.top.Text = ""
		board.count.Text = ""
	end
	if not state or state.Phase == "Idle" then
		board.title.Text = "Play Dungeons"
		board.title.TextColor3 = TITLE_COLOR
		board.sub.TextColor3 = SUB_COLOR
		board.sub.Text = "Step on to create a lobby"
	elseif state.Phase == "Choosing" then
		local left = math.max(0, math.ceil(state.EndsAt - workspace:GetServerTimeNow()))
		board.title.Text = tostring(left)
		board.title.TextColor3 = PAD_CHOOSING_TINT
		board.sub.TextColor3 = PAD_CHOOSING_TINT:Lerp(SUB_COLOR, SUB_GREY)
		board.sub.Text = displayName(state.HostUserId) .. " is setting up a lobby"
	else
		-- "Normal" / "Runegrove Forest" / "Starting in: 16" / "1/2".
		local dungeon = DungeonData[state.DungeonId]
		local left = math.max(0, math.ceil(state.EndsAt - workspace:GetServerTimeNow()))
		board.top.Text = DifficultyData.DisplayName(state.Difficulty)
		board.top.TextColor3 = DIFFICULTY_COLORS[state.Difficulty] or TITLE_COLOR
		board.title.Text = if dungeon then dungeon.displayName else state.DungeonId
		board.title.TextColor3 = TITLE_COLOR
		board.sub.TextColor3 = STARTING_COLOR
		board.sub.Text = if left > 0 then string.format("Starting in: %d", left) else "Starting..."
		board.count.TextColor3 = TITLE_COLOR
		board.count.Text = string.format("%d/%d", #state.Members, state.Squad)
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
	for padId in rings do
		aimRing(padId, states[padId])
	end
	local pad = myPad()
	local key = if pad then ("%d|%s|%s"):format(pad.padId, pad.phase, tostring(pad.isHost)) else ""
	if key ~= myPadKey then
		myPadKey = key
		PlayInterfaceController:SetPad(pad)
	end
end

-- Hides the plates of the players standing on a pad, shows the rest.
local function updatePlates()
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		local onPad = false
		if root and root:IsA("BasePart") then
			local position = root.Position
			for _, top in padTops do
				local flat = Vector2.new(position.X - top.X, position.Z - top.Z).Magnitude
				if flat <= PAD_STAND_STUDS and math.abs(position.Y - top.Y) <= PAD_STAND_HEIGHT then
					onPad = true
					break
				end
			end
		end
		if onPad ~= (platesHidden[player] == true) then
			platesHidden[player] = if onPad then true else nil
			NameplateController:SetHiddenFor(player, PLATE_SOURCE, onPad)
		end
	end
	for player in platesHidden do
		if player.Parent == nil then
			platesHidden[player] = nil
		end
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
		local ringFolder = ignore:WaitForChild(RINGS_FOLDER_NAME, FIND_TIMEOUT_SECONDS)
		for index, model in found do
			local box, size = model:GetBoundingBox()
			padTops[index] = box.Position + Vector3.new(0, size.Y / 2, 0)
			boards[index] = buildBoard(model)
			drawBoard(boards[index], states[index])
			local ring = if ringFolder then findRing(model, ringFolder) else nil
			if ring then
				rings[index] = ring
				aimRing(index, states[index])
			end
		end
		-- The countdown ticks between updates; the rings fade every frame.
		local last = 0
		RunService.Heartbeat:Connect(function()
			stepRings()
			local clock = os.clock()
			if clock - last < 0.2 then
				return
			end
			last = clock
			updatePlates()
			for padId, state in states do
				local board = boards[padId]
				if board and state.Phase ~= "Idle" then
					drawBoard(board, state)
				end
			end
		end)
	end)
end

return PadQueueController
