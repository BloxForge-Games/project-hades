local ReplicatedStorage = game:GetService("ReplicatedStorage")

local React = require(ReplicatedStorage.Submodules.Core.Packages.React)
local RelicData = require(ReplicatedStorage.Submodules.Core.Shared.Data.RelicData)
local DifficultyData = require(ReplicatedStorage.Submodules.Core.Shared.Data.DifficultyData)
local RelicEntryContainer = require(script.Parent.RelicEntryContainer)

-- THE RELIC CAP (2026-11-24): the tray is one column of COLUMN_SIZE boxes,
-- the most any tier opens (DifficultyData.MaxRelicSlots, seven). Owned
-- relics come first, then EMPTY boxes up to the run's cap
-- (props.relicSlots, the Player's RelicSlots attribute), then LOCKED
-- boxes to the column's end, so a locked box reads as a thing a harder
-- tier opens. A relic past a full column (a debug grant only) still opens
-- another column, drawn whole.
local COLUMN_SIZE = DifficultyData.MaxRelicSlots

-- The boxes and the gaps between them share the height six boxes of 0.14
-- with five gaps of 0.045 took (2026-10-31), in the same proportion, so
-- seven fit the panel that held six: each a little smaller.
local COLUMN_SHARE = 6 * 0.14 + 5 * 0.045
local GAP_PER_BOX = 0.045 / 0.14
local BOX_HEIGHT = COLUMN_SHARE / (COLUMN_SIZE + (COLUMN_SIZE - 1) * GAP_PER_BOX)
local BOX_GAP = BOX_HEIGHT * GAP_PER_BOX

-- One slot box in a column. The wrapper is identical for every slot;
-- only the entry inside changes. The aspect constraint squares it off
-- its height.
local function slotBox(layoutOrder: number, entryProps: { [any]: any })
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

		RelicEntryContainer = React.createElement(RelicEntryContainer, entryProps),
	})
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
	return math.max(1, math.ceil(owned / COLUMN_SIZE))
end

-- Draws the tray's columns, left to right: owned relics in pickup order,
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
		local same = selectedRelic ~= nil and selectedRelic.name == selectedData.name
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
	local relicSlots = math.clamp(props.relicSlots or DifficultyData.DefaultRelicSlots, 0, COLUMN_SIZE)
	-- EMPTY boxes up to the cap: inert (RelicEntryContainer leaves a
	-- countless, handler-less entry non-interactable).
	while #boxes < relicSlots do
		table.insert(boxes, { relicName = "", count = 0 })
	end
	-- LOCKED boxes past it: the padlock, inert too (no click handler).
	while #boxes < columns * COLUMN_SIZE do
		table.insert(boxes, { relicName = "", count = 0, locked = true, slotIndex = #boxes + 1 })
	end

	local columnWidth: number = props.columnWidth or 0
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
			local index = (column - 1) * COLUMN_SIZE + row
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

return {
	Component = RelicListFragment,
	ColumnsFor = columnsFor,
	ColumnSize = COLUMN_SIZE,
}
