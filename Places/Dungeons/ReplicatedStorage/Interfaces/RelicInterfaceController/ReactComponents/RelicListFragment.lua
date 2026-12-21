local ReplicatedStorage = game:GetService("ReplicatedStorage")

local React = require(ReplicatedStorage.Submodules.Core.Packages.React)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local RelicEntryContainer = require(script.Parent.RelicEntryContainer)
local getItemImageId = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Inventory.getItemImageId)

-- THE TRAY IS A GRID, TWO ACROSS AND FOUR DOWN (2026-12-15: the relic
-- cap and the bag are 4 / 6 / 8 by floor; three down for a cap of six on
-- 2026-12-14, four down for the 5-8 tier caps from 2026-12-04, one column
-- of seven before). It holds the most either tab opens (MaxRelicSlots /
-- MaxBagSlots, eight), COLUMN_SIZE boxes down
-- each column. Boxes are filled ACROSS, row by
-- row: owned relics in pickup order, then EMPTY boxes up to the run's cap
-- (props.relicSlots, the Player's RelicSlots attribute), then LOCKED
-- boxes to the grid's end, so a locked box reads as a thing a harder tier
-- opens. A relic past a full grid (a debug grant only) opens another
-- column, drawn whole.
local COLUMN_SIZE = 4
local MIN_COLUMNS =
	math.max(math.ceil(math.max(DifficultyData.MaxRelicSlots, DifficultyData.MaxBagSlots) / COLUMN_SIZE), 1)

-- One box's side and the gap between boxes, as shares of the SCREEN'S
-- HEIGHT, down a column and across a row alike, so the grid is square.
-- (A box was 0.07 of the screen's height in the single column.) The
-- Container sizes the list and the panel from the same numbers.
local BOX_SIDE = 0.08
local BOX_SPACING = 0.018
-- The gap ACROSS a row is wider (2026-12-04: at the same 0.018 the two
-- columns read as touching, each box's outline eating into it).
local BOX_SPACING_X = 0.03
-- The list's share of the screen's height, and a box and a gap as shares
-- of that list (what the column frames below are laid out in).
local LIST_HEIGHT = COLUMN_SIZE * BOX_SIDE + (COLUMN_SIZE - 1) * BOX_SPACING
local BOX_HEIGHT = BOX_SIDE / LIST_HEIGHT
local BOX_GAP = BOX_SPACING / LIST_HEIGHT

-- One slot box in a column. The wrapper is identical for every slot;
-- only the entry inside changes. The aspect constraint squares it off
-- its height. No entry: the space is kept, empty (the Bag tab's boxes
-- past its size).
local function slotBox(layoutOrder: number, entryProps: { [any]: any }?)
	return React.createElement("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromScale(1, BOX_HEIGHT),
		BackgroundTransparency = 1,
		LayoutOrder = layoutOrder,
	}, {
		UIAspectRatioConstraint = React.createElement("UIAspectRatioConstraint", {
			AspectRatio = 1,
		}),

		RelicEntryContainer = if entryProps then React.createElement(RelicEntryContainer, entryProps) else nil,
	})
end

-- Lays `boxes` out in `columns` columns of COLUMN_SIZE, filled ACROSS.
local function columnsOf(boxes: { { [any]: any } }, columns: number, columnWidth: number)
	local fragment = {}
	for column = 1, columns do
		local children: { [string]: any } = {
			UIListLayout = React.createElement("UIListLayout", {
				SortOrder = Enum.SortOrder.LayoutOrder,
				FillDirection = Enum.FillDirection.Vertical,
				HorizontalAlignment = Enum.HorizontalAlignment.Center,
				VerticalAlignment = Enum.VerticalAlignment.Center,
				Padding = UDim.new(BOX_GAP, 0),
			}),
		}
		for row = 1, COLUMN_SIZE do
			-- Across first: row 1 is boxes 1 .. columns, row 2 the next.
			local index = (row - 1) * columns + column
			children["Slot" .. index] = slotBox(row, boxes[index])
		end
		fragment["Column" .. column] = React.createElement("Frame", {
			BackgroundTransparency = 1,
			LayoutOrder = column,
			Size = if columnWidth > 0 then UDim2.new(0, columnWidth, 1, 0) else UDim2.fromScale(1, 1),
		}, children)
	end
	return fragment
end

-- How many columns `relicData` fills (one at least). Counts only names
-- RelicData knows, exactly as the boxes below are drawn.
local function columnsFor(relicData: any): number
	local owned = 0
	if relicData ~= nil then
		for _, relicName in relicData.list do
			if RelicData[relicName] then
				owned += 1
			end
		end
	end
	return math.max(MIN_COLUMNS, math.ceil(owned / COLUMN_SIZE))
end

-- A LOCKED box's click (2026-12-15, the user's call, as before
-- 2026-12-14): it selects the box so the card says why it is locked, and
-- unselects it when it is already selected. `kind` is "Relics" or "Bag".
local function lockedClick(kind: string, selected: { [any]: any }?, setSelected: (any) -> ())
	return function(data: { [any]: any })
		local same = selected ~= nil and selected.locked == true and selected.slotIndex == data.slotIndex
		setSelected(if same then nil else { locked = true, slotIndex = data.slotIndex, kind = kind })
	end
end

-- Draws the tray's columns, left to right; the boxes fill ACROSS (box 2
-- is beside box 1, box 3 under it): owned relics in pickup order,
-- then EMPTY boxes up to the cap, then LOCKED ones. props.columnWidth is
-- one column's width in pixels (the Container sizes the panel from the
-- same number); 0 before the screen is measured, when the one column
-- fills the list frame instead.
local function RelicListFragment(props: any)
	local relicData = props.relicData
	local selectedRelic = props.selectedRelic
	-- A click on the box that is ALREADY selected unselects it (the
	-- description card retracts); any other box selects.
	local setSelectedRelic = props.setSelectedRelic
	local function toggleSelected(selectedData: { [any]: any })
		local same = selectedRelic ~= nil and selectedRelic.locked ~= true and selectedRelic.name == selectedData.name
		setSelectedRelic(if same then nil else selectedData)
	end

	local boxes: { { [any]: any } } = {}
	if relicData ~= nil then
		for _, relicName in relicData.list do
			local relicInfo = RelicData[relicName]
			if relicInfo then
				table.insert(boxes, {
					relicInfo = relicInfo,
					relicName = relicName,
					count = relicData.hashmap[relicName] or 0,
					selectedRelic = selectedRelic,

					onClick = toggleSelected,
					onHover = props.onHover,
				})
			end
		end
	end
	local columns = columnsFor(relicData)
	local relicSlots = math.clamp(props.relicSlots or DifficultyData.DefaultRelicSlots, 0, columns * COLUMN_SIZE)
	-- EMPTY boxes up to the cap: inert (RelicEntryContainer leaves a
	-- countless, handler-less entry non-interactable).
	while #boxes < relicSlots do
		table.insert(boxes, { relicName = "", count = 0 })
	end
	-- LOCKED boxes past it: the padlock; a click says why (lockedClick).
	local onLocked = lockedClick("Relics", selectedRelic, setSelectedRelic)
	while #boxes < columns * COLUMN_SIZE do
		table.insert(boxes, {
			relicName = "",
			count = 0,
			locked = true,
			slotIndex = #boxes + 1,
			selectedRelic = selectedRelic,
			onClick = onLocked,
		})
	end

	return columnsOf(boxes, columns, props.columnWidth or 0)
end

-- THE BAG TAB (2026-12-08): the Run Bag's gear in the same grid, `bagSize`
-- open boxes (the carried pieces in pickup order, then empty ones; the
-- run's floor sets it), then LOCKED boxes to the grid's end, as the
-- relics do. props.bagItems are the escrow entries
-- ({ gearType, armorSlot?, item }); a box's selection is
-- { name = uuid, count = 1, gear = entry }.
local function BagListFragment(props: any)
	local selected = props.selectedRelic
	local setSelected = props.setSelectedRelic
	local boxes: { { [any]: any } } = {}
	for _, entry in props.bagItems or {} do
		local item = type(entry) == "table" and entry.item
		if type(item) == "table" and type(item.uuid) == "string" then
			table.insert(boxes, {
				relicName = item.uuid,
				count = 1,
				item = { image = getItemImageId(item.name), rarity = item.rarity },
				selectedRelic = selected,
				onClick = function()
					local same = selected ~= nil and selected.name == item.uuid
					setSelected(if same then nil else { name = item.uuid, count = 1, gear = entry })
				end,
			})
		end
	end
	local total = MIN_COLUMNS * COLUMN_SIZE
	local open = math.clamp(props.bagSize or DifficultyData.DefaultBagSlots, 0, total)
	while #boxes < open do
		table.insert(boxes, { relicName = "", count = 0 })
	end
	local onLocked = lockedClick("Bag", selected, setSelected)
	while #boxes < total do
		table.insert(boxes, {
			relicName = "",
			count = 0,
			locked = true,
			slotIndex = #boxes + 1,
			selectedRelic = selected,
			onClick = onLocked,
		})
	end
	return columnsOf(boxes, MIN_COLUMNS, props.columnWidth or 0)
end

return {
	Component = RelicListFragment,
	BagComponent = BagListFragment,
	ColumnsFor = columnsFor,
	ColumnSize = COLUMN_SIZE,
	-- Shares of the screen's height (see BOX_SIDE).
	BoxSide = BOX_SIDE,
	BoxSpacing = BOX_SPACING,
	BoxSpacingX = BOX_SPACING_X,
	ListHeight = LIST_HEIGHT,
}
