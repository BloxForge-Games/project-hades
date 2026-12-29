--!strict
--[[
	Module: LobbyNPCService.lua
	Description:
	Wires the hub's talk-to NPCs (2026-10-23). The models live under
	workspace.IgnoreInstances.NPCs, authored in Studio by name; this
	service gives each one its dialogue graph, the NPC tag (which the core
	NPC component and the billboard dialogue key off) and a ProximityPrompt
	under its PrimaryPart if the rig ships none.

	  a name containing "valencia" or "scavenger"  -> LobbyMerchant   (her Buy / Sell shop)
	  a name containing "warlic" or "arcane"       -> LobbyArcaneTrainer (the Arcane chests)
	  a name containing "twig" or "salesman"       -> LobbyGearMerchant (opens the Store, no talk)
	  a name containing "yulgar" or "blacksmith"   -> LobbyBlacksmith (the Forge)
	  a name containing "mirelle" or "enchanter"   -> LobbyEnchanter  (Enchant Books)
	Matched by keyword, case-insensitive, so "Twig the Moglin", "Twig the
	Merchant" or "The Merchant" all land on the same graph (an exact-name
	table missed a rename and dropped Twig onto the default graph).

	A model whose name is not in the table is left alone with a warn, so a
	misnamed rig is visible in the log rather than silently mute.

	BOOTHS (2026-12-22): the four shopkeepers (Valencia, Twig, Yulgar,
	Warlic) have no prompt and no talk. Each gets a BOOTH_ATTRIBUTE (its
	keyword) instead, any prompt the rig ships is removed, and the client's
	LobbyBoothController opens their window when the player steps into
	their glowing ring.
]]

--[ Roblox Services ]--

local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--[ Imports ]--

local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local CollisionGroupService = require(ServerScriptService.Submodules.Core.Source.Services.CollisionGroupService)

--[ Constants ]--

local IGNORE_INSTANCES_NAME = "IgnoreInstances"
local NPC_FOLDER_NAME = "NPCs"
local DIALOGUE_GRAPH_ATTRIBUTE = "DialogueGraph"

-- Lower-cased keyword in the model name -> DialogueRegistry module name.
-- First match in order wins.
local GRAPH_BY_KEYWORD: { { keyword: string, graph: string } } = {
	-- First names first (2026-12-20): job words are shared (two Mages).
	-- Module names are kept stable through renames.
	{ keyword = "yulgar", graph = "LobbyBlacksmith" },
	{ keyword = "valencia", graph = "LobbyMerchant" },
	{ keyword = "twig", graph = "LobbyGearMerchant" },
	{ keyword = "warlic", graph = "LobbyArcaneTrainer" },
	-- "twig" holds "rhubarb": Twig is ambient, checked before this list.
	{ keyword = "rhubarb", graph = "LobbyFisherman" },
	{ keyword = "robina", graph = "LobbyHerbalist" },
	{ keyword = "artix", graph = "LobbyAdventurer" },
	{ keyword = "alina", graph = "LobbyPriest" },
	{ keyword = "aria", graph = "LobbyApprentice" },
	{ keyword = "galanoth", graph = "LobbyWarrior" },
	{ keyword = "dage", graph = "LobbyBlademaster" },
	-- Xan (2026-12-20, was Cysero, who is kept for the Wizard Tower).
	{ keyword = "xan", graph = "LobbySorcerer" },
	-- Zhoom (2026-12-20): talkable since he moved to the training yard.
	{ keyword = "zhoom", graph = "LobbyRanger" },
	-- Tomix (2026-12-21): talkable on the west bench; Jaania still barks.
	{ keyword = "tomix", graph = "LobbyTinkerer" },
	-- Mirelle the Enchanter (2026-12-21): puts Enchant Books on gear.
	{ keyword = "mirelle", graph = "LobbyEnchanter" },
	-- Role fallbacks, for a renamed rig.
	{ keyword = "salesman", graph = "LobbyGearMerchant" },
	{ keyword = "arcane", graph = "LobbyArcaneTrainer" },
	{ keyword = "scavenger", graph = "LobbyMerchant" },
	{ keyword = "blacksmith", graph = "LobbyBlacksmith" },
	{ keyword = "enchanter", graph = "LobbyEnchanter" },
}

-- Ambient town folk (2026-12-20): Hans and Twilly (bakers) and Zorbak
-- (carter) in the dining yard only bark (LobbyNpcBarkController). No dialogue and no prompt, but they
-- are still walk-through like every NPC.
-- 2026-12-20: Beleen, Zhoom and Ash ("squire": "ash" alone would match
-- inside other names) sit at the dining tables, bark only.
-- Tomix and Jaania (2026-12-20): the couple on the west bench (Tomix
-- talkable since 2026-12-21, see GRAPH_BY_KEYWORD).
-- The shopkeepers whose ring opens their window (BOOTHS above). Their
-- graphs stay in GRAPH_BY_KEYWORD, unused, in case talk comes back.
local BOOTH_KEYWORDS = { "valencia", "twig", "yulgar", "warlic" }
local BOOTH_ATTRIBUTE = "Booth"

local function boothFor(name: string): string?
	local lowered = string.lower(name)
	for _, keyword in BOOTH_KEYWORDS do
		if string.find(lowered, keyword, 1, true) then
			return keyword
		end
	end
	return nil
end

local AMBIENT_KEYWORDS = { "villager", "hans", "zorbak", "twilly", "beleen", "squire", "jaania" }

local function isAmbient(name: string): boolean
	local lowered = string.lower(name)
	for _, keyword in AMBIENT_KEYWORDS do
		if string.find(lowered, keyword, 1, true) then
			return true
		end
	end
	return false
end

local function graphForName(name: string): string?
	local lowered = string.lower(name)
	for _, entry in GRAPH_BY_KEYWORD do
		if string.find(lowered, entry.keyword, 1, true) then
			return entry.graph
		end
	end
	return nil
end

-- The prompt, when the rig ships none. Roblox's default style: the custom
-- prompt UI the Dungeons chests use lives in that place file, not here.
-- Flip to Custom (with Style = "DefaultCustom") once the Lobby ships it.
local PROMPT_ACTION_TEXT = "Talk"
-- A graph whose prompt does something other than talk (2026-12-22: Twig
-- opens the Store at once), and the prompt's text for it.
local ACTION_TEXT_BY_GRAPH: { [string]: string } = {
	LobbyGearMerchant = "Shop",
}
-- As the placed NPCs' prompts (2026-12-20): 9 studs, and the custom
-- renderer's plain card (StarterPlayerScripts.CustomProximityPrompts).
local PROMPT_MAX_DISTANCE = 9
local PROMPT_CUSTOM_STYLE = "DefaultCustom"

--[ Service ]--

local LobbyNPCService = {
	Name = "LobbyNPCService",
	Dependencies = {} :: { any },
}

--[ Private ]--

local function ensurePrompt(model: Model): ProximityPrompt?
	local existing = model:FindFirstChildWhichIsA("ProximityPrompt", true)
	if existing then
		return existing
	end
	local primary = model.PrimaryPart or (model:FindFirstChild("HumanoidRootPart") :: BasePart?)
	if not primary then
		warn(("[LobbyNPCService] '%s' has no PrimaryPart or HumanoidRootPart -- no prompt made"):format(model.Name))
		return nil
	end
	local prompt = Instance.new("ProximityPrompt")
	prompt.ActionText = PROMPT_ACTION_TEXT
	prompt.ObjectText = model.Name
	prompt.KeyboardKeyCode = Enum.KeyCode.F
	prompt.Exclusivity = Enum.ProximityPromptExclusivity.OnePerButton
	prompt.HoldDuration = 0
	prompt.Style = Enum.ProximityPromptStyle.Custom
	prompt:SetAttribute("Style", PROMPT_CUSTOM_STYLE)
	prompt.RequiresLineOfSight = false
	prompt.MaxActivationDistance = PROMPT_MAX_DISTANCE
	prompt.Parent = primary
	return prompt
end

function LobbyNPCService._wire(_self: typeof(LobbyNPCService), model: Instance)
	if not model:IsA("Model") then
		return
	end
	local ambient = isAmbient(model.Name)
	local booth = boothFor(model.Name)
	local graphName = if ambient or booth then nil else graphForName(model.Name)
	if booth then
		model:SetAttribute(BOOTH_ATTRIBUTE, booth)
		for _, descendant in model:GetDescendants() do
			if descendant:IsA("ProximityPrompt") then
				descendant:Destroy()
			end
		end
	elseif not graphName and not ambient then
		warn(
			("[LobbyNPCService] No dialogue graph for NPC '%s' -- add a keyword to GRAPH_BY_KEYWORD"):format(model.Name)
		)
		return
	end
	-- A rig without a PrimaryPart adorns the billboard to an arbitrary part;
	-- the HumanoidRootPart is the one it should have.
	if not model.PrimaryPart then
		local root = model:FindFirstChild("HumanoidRootPart")
		if root and root:IsA("BasePart") then
			model.PrimaryPart = root
		end
	end
	if graphName then
		model:SetAttribute(DIALOGUE_GRAPH_ATTRIBUTE, graphName)
		local prompt = ensurePrompt(model)
		local actionText = ACTION_TEXT_BY_GRAPH[graphName]
		if prompt and actionText then
			prompt.ActionText = actionText
		end
	end
	-- Walk-through (2026-11-07): players pass through an NPC instead of
	-- bumping it, and a swing's lunge stops short of it (LungeBlocker).
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("BasePart") then
			descendant.CanCollide = false
			-- The Humanoid forces Head / Torso solid; the group lets players pass.
			descendant.CollisionGroup = CollisionGroupService:EnsurePassThrough()
		end
	end
	CollectionService:AddTag(model, TagList.LungeBlocker)
	-- The tag last: the NPC component reads the prompt on Construct.
	if graphName then
		CollectionService:AddTag(model, TagList.NPC)
	end
end

--[ Lifecycle ]--

function LobbyNPCService.Start(self: typeof(LobbyNPCService))
	local ignoreInstances = workspace:FindFirstChild(IGNORE_INSTANCES_NAME)
	local folder = ignoreInstances and ignoreInstances:FindFirstChild(NPC_FOLDER_NAME)
	if not folder then
		warn(
			("[LobbyNPCService] workspace.%s.%s missing -- no hub NPCs wired"):format(
				IGNORE_INSTANCES_NAME,
				NPC_FOLDER_NAME
			)
		)
		return
	end
	for _, model in folder:GetChildren() do
		self:_wire(model)
	end
	folder.ChildAdded:Connect(function(model)
		self:_wire(model)
	end)
end

return LobbyNPCService
