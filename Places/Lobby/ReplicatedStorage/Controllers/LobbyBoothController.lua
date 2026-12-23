--!strict
--[[
	Module: LobbyBoothController.lua
	Description:
	The shopkeepers' booths (2026-12-22): stepping into a shopkeeper's
	glowing ring (LobbyNpcAuraController, RING_RADIUS) opens their window,
	and stepping out closes it. No prompt and no talk; LobbyNPCService
	marks the four with the Booth attribute (their keyword).

	  valencia  her shop, Buy / Sell tabs (ShopTabsInterface)
	  twig      the Store (StoreInterfaceController)
	  yulgar    the Forge (BlacksmithInterfaceController)
	  warlic    the Arcane chests (ArcaneChestInterfaceController)

	A booth opens once per visit: close its window inside the ring and it
	stays shut until the player steps out and back in. Leaving closes only
	the window this booth opened. Nothing opens while the player is dead,
	in a cutscene or talking to an NPC. Client-only.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

--[ Imports ]--

local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)

--[ Module ]--

local LobbyBoothController = {
	Name = "LobbyBoothController",
}

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local NPC_FOLDER_NAME = "NPCs"
local BOOTH_ATTRIBUTE = "Booth"
-- Measured flat from the ring's centre to the player's root. The rim line
-- is at 8.5 (LobbyNpcAuraController.RING_RADIUS) and its glow spreads
-- past it, and a character's feet reach about a stud beyond its root, so
-- 10 opens the moment a foot touches the ring (2026-12-22, the user's
-- call: 8.5 needed a step inside). Leaving needs EXIT_MARGIN more, so
-- standing on the rim does not flicker the window.
local ENTER_STUDS = 10
local EXIT_MARGIN = 1.5
local RINGS_FOLDER_NAME = "AuraRings"
local RING_PREFIX = "AuraRing_"
-- Taller than this above or below the NPC is not in the ring (a balcony).
local MAX_HEIGHT = 8
local CHECK_SECONDS = 0.15

-- Each booth's window controllers: the first is opened; all of them are
-- closed on leaving (Valencia's two tabs are two windows).
local WINDOWS: { [string]: { string } } = {
	valencia = { "ShopTabsInterface", "GearShopInterfaceController", "MerchantInterfaceController" },
	twig = { "StoreInterfaceController" },
	yulgar = { "BlacksmithInterfaceController" },
	warlic = { "ArcaneChestInterfaceController" },
}

--[ State ]--

type Booth = {
	model: Model,
	keyword: string,
	-- The ring's centre (its baked Emitters part), else the NPC's pivot.
	centre: Vector3,
	inside: boolean,
	-- This booth opened a window that may still be up.
	opened: boolean,
}

local booths: { Booth } = {}

--[ Private ]--

local function canOpen(character: Model): boolean
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	return humanoid ~= nil
		and humanoid.Health > 0
		and character:GetAttribute(Attributes.CutscenePlaying) ~= true
		and character:GetAttribute(Attributes.TalkingToNPC) ~= true
end

local function open(booth: Booth)
	local names = WINDOWS[booth.keyword]
	local controller = names and Blitz.OptionalController(names[1])
	if controller then
		controller:Open()
		booth.opened = true
	end
end

local function close(booth: Booth)
	booth.opened = false
	local names = WINDOWS[booth.keyword]
	if not names then
		return
	end
	for _, name in names do
		local controller = Blitz.OptionalController(name)
		if controller and controller.Close and controller._visible ~= false then
			controller:Close()
		end
	end
end

local function track(model: Instance)
	if not model:IsA("Model") then
		return
	end
	local keyword = model:GetAttribute(BOOTH_ATTRIBUTE)
	if typeof(keyword) ~= "string" or not WINDOWS[keyword] then
		return
	end
	for _, booth in booths do
		if booth.model == model then
			return
		end
	end
	local centre = model:GetPivot().Position
	local ignore = workspace:FindFirstChild(IGNORE_INSTANCES_NAME)
	local rings = ignore and ignore:FindFirstChild(RINGS_FOLDER_NAME)
	local ring = rings and rings:FindFirstChild(RING_PREFIX .. model.Name)
	local emitters = ring and ring:FindFirstChild("Emitters")
	if emitters and emitters:IsA("BasePart") then
		-- At the floor's height under the NPC, so the level check holds.
		centre = Vector3.new(emitters.Position.X, centre.Y, emitters.Position.Z)
	end
	table.insert(booths, { model = model, keyword = keyword, centre = centre, inside = false, opened = false })
end

local function check()
	local character = Players.LocalPlayer.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not character or not root or not root:IsA("BasePart") then
		return
	end
	local position = root.Position
	for _, booth in booths do
		local centre = booth.centre
		local flat = Vector2.new(position.X - centre.X, position.Z - centre.Z).Magnitude
		local level = math.abs(position.Y - centre.Y) <= MAX_HEIGHT
		if not booth.inside and level and flat <= ENTER_STUDS then
			booth.inside = true
			if canOpen(character) then
				open(booth)
			end
		elseif booth.inside and (not level or flat > ENTER_STUDS + EXIT_MARGIN) then
			booth.inside = false
			if booth.opened then
				close(booth)
			end
		end
	end
end

--[ Lifecycle ]--

function LobbyBoothController.Start(_self: typeof(LobbyBoothController))
	task.spawn(function()
		local ignore = workspace:WaitForChild(IGNORE_INSTANCES_NAME, 10)
		local folder = ignore and ignore:WaitForChild(NPC_FOLDER_NAME, 10)
		if not folder then
			return
		end
		-- The server sets the attribute; a model may stream in before it.
		local function watch(child: Instance)
			track(child)
			child:GetAttributeChangedSignal(BOOTH_ATTRIBUTE):Connect(function()
				track(child)
			end)
		end
		folder.ChildAdded:Connect(watch)
		folder.ChildRemoved:Connect(function(child: Instance)
			for index, booth in booths do
				if booth.model == child then
					table.remove(booths, index)
					break
				end
			end
		end)
		for _, child in folder:GetChildren() do
			watch(child)
		end
	end)
	local elapsed = 0
	RunService.Heartbeat:Connect(function(dt: number)
		elapsed += dt
		if elapsed >= CHECK_SECONDS then
			elapsed = 0
			check()
		end
	end)
end

return LobbyBoothController
