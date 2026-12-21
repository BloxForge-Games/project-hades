--!strict
--[[
     Module: RelicInterfaceController.lua
     Description:
     UI root / React bridge for the C tray. Two tabs since 2026-12-08:
     RELICS (the run's relics) and BAG (the Run Bag: the gear carried this
     run, RunEscrowService, 5 to 8 by tier, banked on the walk-out and spilled
     on a full death). A relic or a gear piece that comes in unseen raises
     a "!" pip on the toolbar's C button and on its tab, cleared once that
     tab is looked at.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")

--[ Imports ]--

local RelicController = require(ReplicatedStorage.Controllers.RelicController)
local InterfaceManagerController =
	require(ReplicatedStorage.Submodules.Core.Source.Controllers.InterfaceManagerController)
local PlayerNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Player)
local RemoteProperty = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Network.RemoteProperty)
local React = require(ReplicatedStorage.Submodules.Core.Packages.React)
local ReactRoblox = require(ReplicatedStorage.Submodules.Core.Packages["React-Roblox"])
local Signal = require(ReplicatedStorage.Submodules.Core.Packages.Signal)
local RelicNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.RelicNames)
local InterfaceScopes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.InterfaceScopes)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local Constants = require(ReplicatedStorage.Submodules.Core.Shared.Data.Constants)

local Container = require(script.ReactComponents.Container)

-- The run's relic cap, stamped on the Player by RelicService. The default
-- is only a pre-stamp fallback: the attribute lands with the relic
-- registry on join, before the tray is ever opened.
local function readRelicSlots(): number
	local slots = Players.LocalPlayer:GetAttribute(Attributes.RelicSlots)
	return if typeof(slots) == "number" then slots else DifficultyData.DefaultRelicSlots
end

-- EventController requires this module at load, so this side reaches it
-- lazily: required on first use, once both modules exist.
local eventControllerLazy: any = nil
local function getEventController(): any
	if eventControllerLazy == nil then
		eventControllerLazy = (require :: any)(ReplicatedStorage.Controllers.EventController)
	end
	return eventControllerLazy
end

local INTERFACE_ID = "RelicInterfaceController"
-- The keyboard toggle (the run inventory's key until 2026-10-31).
local TOGGLE_KEY = Enum.KeyCode.C

export type Tab = "Relics" | "Bag"

-- The run escrow, { items, gems, coins, arcaneCrystals } for the local
-- player: the Bag tab reads `items`.
local EscrowData = RemoteProperty.Client({
	changed = PlayerNetwork.EscrowDataChanged,
	get = PlayerNetwork.GetEscrowData,
})

export type RelicList = {
	[RelicNames.RelicNames]: number,
}

--[ App Component ]--

local RelicInterfaceController = {
	Name = "RelicInterfaceController",
	Dependencies = { RelicController, InterfaceManagerController } :: { any },

	-- Whether the tray is open, by any path (its own toggle, the scope,
	-- the signals). Read through IsOpen.
	_isOpen = false,
	-- The tab the tray shows (the Container reports it).
	_tab = "Relics" :: Tab,
	-- Unseen arrivals per tab (the "!" pips).
	_unseen = { Relics = false, Bag = false } :: { [string]: boolean },
}

-- False while LifeController hides the toggle (downed, dead); the C key
-- refuses to open the tray then, as the hidden button would.
RelicInterfaceController._toggleAllowed = true

RelicInterfaceController.Signals = {
	OnPulseGradient = Signal.new(),
	-- (visible: boolean) — drives the Container's slide-out. This interface
	-- had no visibility API at all before (Visible was hardcoded true and
	-- the panel was only ever toggled by its own button), so registering it
	-- in a scope meant giving it one. Passed DOWN to Container as a prop
	-- rather than required there, which would be a circular require.
	SetVisible = Signal.new(),
	-- (active: boolean) — the Merchant's sell session. True lights the
	-- tray's Sell button; Container flips it false itself whenever the
	-- tray closes, so a session can never outlive the window.
	SetSellMode = Signal.new(),
	-- (active: boolean) — the Forge's reforge session. Same shape as
	-- SetSellMode: true lights the tray's Reforge button, and Container
	-- clears it itself whenever the tray closes.
	SetReforgeMode = Signal.new(),
	-- (open: boolean) -- the tray opened or closed, by any path. The relic
	-- offer (RelicOfferInterfaceController) stops taking card picks while
	-- the tray is open.
	OnVisibilityChanged = Signal.new(),
	-- (visible: boolean) -- shows / hides the tray's TOGGLE button.
	-- LifeController fires false while the local player is downed or dead
	-- and true on revive; hiding it also slides the tray shut, since the
	-- toggle is the way to close it.
	SetToggleVisible = Signal.new(),
	-- (unseen: boolean) -- anything unseen on either tab: the toolbar's C
	-- button pip (ToolBarInterface).
	OnNotificationChanged = Signal.new(),
	-- ({ Relics: boolean, Bag: boolean }) -- the per-tab pips.
	OnUnseenChanged = Signal.new(),
}

function RelicInterfaceController.HasNotification(self: typeof(RelicInterfaceController)): boolean
	return self._unseen.Relics == true or self._unseen.Bag == true
end

-- Marks `tab` unseen (something came in) or seen, and tells the pips.
function RelicInterfaceController._setUnseen(self: typeof(RelicInterfaceController), tab: Tab, unseen: boolean)
	if self._unseen[tab] == unseen then
		return
	end
	local before = self:HasNotification()
	self._unseen = table.clone(self._unseen)
	self._unseen[tab] = unseen
	self.Signals.OnUnseenChanged:Fire(self._unseen)
	local after = self:HasNotification()
	if after ~= before then
		self.Signals.OnNotificationChanged:Fire(after)
	end
end

-- Something came in on `tab`: unseen unless the tray is open on it.
function RelicInterfaceController._noteArrival(self: typeof(RelicInterfaceController), tab: Tab)
	if self._isOpen and self._tab == tab then
		return
	end
	self:_setUnseen(tab, true)
end

function RelicInterfaceController.IsOpen(self: typeof(RelicInterfaceController)): boolean
	return self._isOpen
end

-- Opens or closes the tray: the C key and the toolbar's C button
-- (ToolBarInterface, 2026-10-31) both land here. Opening asks the Windows
-- scope first and is refused while the toggle is disallowed (downed,
-- dead, a cutscene).
function RelicInterfaceController.Toggle(self: typeof(RelicInterfaceController))
	-- The public play-test has no relics (Constants.PLAYTEST_NO_RELICS).
	if Constants.PLAYTEST_NO_RELICS then
		return
	end
	if self._isOpen then
		self.Signals.SetVisible:Fire(false)
		return
	end
	if not self._toggleAllowed or not InterfaceManagerController:RequestOpen(INTERFACE_ID) then
		return
	end
	self.Signals.SetVisible:Fire(true)
end

function RelicInterfaceController._render(_self: typeof(RelicInterfaceController))
	return function()
		local relicData, setRelicData = React.useState(nil :: { hashmap: RelicList, list: { RelicNames.RelicNames } }?)
		local relicSlots, setRelicSlots = React.useState(readRelicSlots())
		local bagItems, setBagItems = React.useState({} :: { any })
		local bagSize, setBagSize = React.useState(DifficultyData.DefaultBagSlots)
		local unseen, setUnseen = React.useState(RelicInterfaceController._unseen)

		React.useEffect(function()
			local conn = RelicInterfaceController.Signals.OnUnseenChanged:Connect(setUnseen)
			return function()
				conn:Disconnect()
			end
		end, {})

		-- The Run Bag, and its arrivals: a count that went UP (the first
		-- snapshot only records, so a rejoin never reads as a pickup).
		React.useEffect(function()
			local lastCount: number? = nil
			return EscrowData:Observe(function(value: any)
				local items = if type(value) == "table" and type(value.items) == "table" then value.items else {}
				setBagItems(items)
				-- The tier's bag size (RunEscrowService `capacity`).
				local capacity = if type(value) == "table" then value.capacity else nil
				setBagSize(if type(capacity) == "number" then capacity else DifficultyData.DefaultBagSlots)
				if lastCount ~= nil and #items > lastCount then
					RelicInterfaceController:_noteArrival("Bag")
				end
				lastCount = #items
			end)
		end, {})

		-- Re-render the tray whenever the server moves the cap (a new run's
		-- tier), so the locked boxes follow it live.
		React.useEffect(function()
			local conn = Players.LocalPlayer:GetAttributeChangedSignal(Attributes.RelicSlots):Connect(function()
				setRelicSlots(readRelicSlots())
			end)
			-- Catch a stamp that landed between the initial read and the connect.
			setRelicSlots(readRelicSlots())

			return function()
				conn:Disconnect()
			end
		end, {})

		React.useEffect(function()
			local onRelicUpdateConn
			local lastCount: number? = nil

			onRelicUpdateConn = RelicController.Signals.OnRelicsUpdated:Connect(
				function(userId: number, hashmap: RelicList, list: { RelicNames.RelicNames })
					if userId == Players.LocalPlayer.UserId then
						setRelicData({ hashmap = hashmap, list = list })
						-- A relic came in (the first update only records).
						if lastCount ~= nil and #list > lastCount then
							RelicInterfaceController:_noteArrival("Relics")
						end
						lastCount = #list
					end
				end
			)

			return function()
				onRelicUpdateConn:Disconnect()
			end
		end, {})

		-- ScreenInsets = DeviceSafeInsets replaces the old IgnoreGuiInset +
		-- ClipToDeviceSafeArea pair: the tray lays out against the device's
		-- safe area (notches / rounded corners) rather than the raw viewport.
		return React.createElement("ScreenGui", {
			ResetOnSpawn = false,
			Name = INTERFACE_ID,
			ScreenInsets = Enum.ScreenInsets.DeviceSafeInsets,
			ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
			-- Above the relic offer overlay (RelicOfferInterfaceController,
			-- 50), so the tray opens in front of the cards mid-offer: read
			-- your relics, or drop one to free a slot for a pick.
			DisplayOrder = 60,
		}, {
			Container = React.createElement(Container, {
				Visible = true,

				relicData = relicData,
				relicSlots = relicSlots,
				bagItems = bagItems,
				bagSize = bagSize,
				unseen = unseen,
				-- The tab on screen: looking at it clears its pip.
				onTabShown = function(tab: Tab)
					RelicInterfaceController._tab = tab
					RelicInterfaceController:_setUnseen(tab, false)
				end,
				-- The Bag tab's Drop: the piece lands by the player.
				onDropGear = function(uuid: string): boolean
					return PlayerNetwork.DropRunItem.Invoke(uuid)
				end,
				setVisibleSignal = RelicInterfaceController.Signals.SetVisible,
				toggleVisibleSignal = RelicInterfaceController.Signals.SetToggleVisible,
				sellModeSignal = RelicInterfaceController.Signals.SetSellMode,
				reforgeModeSignal = RelicInterfaceController.Signals.SetReforgeMode,

				-- Server round-trips for the tray's action row.
				-- Routed through EventController rather than straight to the
				-- service: the controller counts sales for the merchant's
				-- post-sale dialogue (sold vs browsed-and-left lines).
				onSellRelic = function(relicName: string): number
					return getEventController():SellRelicViaMerchant(relicName)
				end,
				onSellModeEnded = function()
					getEventController():OnSellUIClosed()
				end,
				-- The Forge's anvil. Returns true once the swap landed; the
				-- controller closes the tray and advances the dialogue itself.
				onReforgeRelic = function(relicName: string): boolean
					return getEventController():ReforgeRelicViaForge(relicName)
				end,
				onReforgeModeEnded = function()
					getEventController():OnReforgeUIClosed()
				end,
				onBlockedAction = function()
					getEventController():ShowBlockedActionNotification()
				end,
				onVisibilityChanged = function(open: boolean)
					if RelicInterfaceController._isOpen == open then
						return
					end
					RelicInterfaceController._isOpen = open
					RelicInterfaceController.Signals.OnVisibilityChanged:Fire(open)
				end,
			}),
		})
	end
end

--[ Lifecycle ]--

function RelicInterfaceController.Init(self: typeof(RelicInterfaceController))
	-- Windows scope, NON-restoring: closing the scope slides the tray shut,
	-- but reopening the scope must not slide it back out — it only unlocks
	-- the tray's own toggle button.
	InterfaceManagerController:Register(INTERFACE_ID, {
		scope = InterfaceScopes.Windows,
		restoreOnScopeOpen = false,
		onClose = function()
			-- The Container tweens its position off this state, so a scope
			-- close slides out exactly like pressing the tray's toggle.
			RelicInterfaceController.Signals.SetVisible:Fire(false)
		end,
	})

	local root = ReactRoblox.createRoot(Instance.new("Folder"))
	root:render(ReactRoblox.createPortal(React.createElement(self:_render()), Players.LocalPlayer.PlayerGui))
end

function RelicInterfaceController.Start(self: typeof(RelicInterfaceController))
	self.Signals.SetToggleVisible:Connect(function(visible: boolean)
		self._toggleAllowed = visible
		if not visible then
			self.Signals.SetVisible:Fire(false)
		end
	end)

	-- C toggles the tray (2026-10-31; it opened the run inventory until
	-- gear started banking at pickup). The toolbar's C button is the same
	-- call.
	UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
		if processed or input.KeyCode ~= TOGGLE_KEY then
			return
		end
		self:Toggle()
	end)

	-- The Merchant's "sell relics" option: force the tray open with the
	-- Sell button lit. Closing the tray (any path) ends the session.
	getEventController().Signals.OnSellModeRequested:Connect(function()
		self.Signals.SetVisible:Fire(true)
		self.Signals.SetSellMode:Fire(true)
	end)

	-- The Forge's "Reforge" option: same force-open, Reforge lit instead.
	-- The Shrine of Unbinding rides it with its own label (2026-12-14).
	getEventController().Signals.OnReforgeModeRequested:Connect(function(label: string?)
		self.Signals.SetVisible:Fire(true)
		self.Signals.SetReforgeMode:Fire(true, label)
	end)
end

return RelicInterfaceController
