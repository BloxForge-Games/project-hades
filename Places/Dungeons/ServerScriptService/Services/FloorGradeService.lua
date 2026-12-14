--!strict
--[[
	Module: FloorGradeService.lua
	Description:
	Each floor of the extraction run has its own look (2026-12-14): the
	floor's colour grade (DungeonData floors[n].grade, through
	dungeonContent.FloorContent) on one ColorCorrectionEffect in Lighting,
	tweened in as the floor is ready. Floor 1 authors none, so the place's
	own lighting shows untouched. The single writer of Lighting.FloorGrade.
]]

local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local TweenService = game:GetService("TweenService")

local DungeonService = require(ServerScriptService.Services.DungeonService)
local dungeonContent = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Dungeon.dungeonContent)

local FloorGradeService = {
	Name = "FloorGradeService",
	Dependencies = { DungeonService } :: { any },
}

local EFFECT_NAME = "FloorGrade"
local TWEEN_INFO = TweenInfo.new(1.5, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
-- The grade's resting values: no change to the picture.
local NEUTRAL = {
	TintColor = Color3.new(1, 1, 1),
	Brightness = 0,
	Contrast = 0,
	Saturation = 0,
}

local function effect(): ColorCorrectionEffect
	local existing = Lighting:FindFirstChild(EFFECT_NAME)
	if existing and existing:IsA("ColorCorrectionEffect") then
		return existing
	end
	local created = Instance.new("ColorCorrectionEffect")
	created.Name = EFFECT_NAME
	created.Parent = Lighting
	return created
end

function FloorGradeService._apply(_self: typeof(FloorGradeService))
	local dungeon = DungeonService:GetActiveDungeon()
	local content = dungeon and dungeonContent.FloorContent(dungeon.id, DungeonService:GetFloor())
	local grade = content and content.grade
	local goal: { [string]: any } = {}
	for key: string, value: any in NEUTRAL :: { [string]: any } do
		goal[key] = if grade and grade[key] ~= nil then grade[key] else value
	end
	TweenService:Create(effect(), TWEEN_INFO, goal):Play()
end

function FloorGradeService.Start(self: typeof(FloorGradeService))
	DungeonService.Signals.OnFloorReady:Connect(function()
		self:_apply()
	end)
end

return FloorGradeService
