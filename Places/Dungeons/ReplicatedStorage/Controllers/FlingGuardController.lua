--!strict
--[[
	Module: FlingGuardController.lua
	Description:
	PLAYERS ARE NEVER FLUNG (2026-12-08, the user's call: a Sentinel's
	Shield Bash threw a player up over the walls into another room). The
	local character's physics is this client's, so every frame its root's
	velocity is held inside what the game ever gives it on purpose:

	  * UP: no more than MAX_UP_SPEED. Players cannot jump (JumpPower 0);
	    the only launch is a ragdoll hit's 25 studs a second
	    (DamageService RAGDOLL_VELOCITY), kept.
	  * ACROSS: no more than MAX_FLAT_SPEED, well over the fastest dodge
	    (the Hoverboard's with the Astral Cloak, under 120) and any push.

	Both follow the game clock's scale (a slowed world moves slower). An
	anchored root, a jetpack or a mount is left alone. Falling is never
	touched.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)

--[ Constants ]--

local MAX_UP_SPEED = 30
local MAX_FLAT_SPEED = 150

--[ Controller ]--

local FlingGuardController = {
	Name = "FlingGuardController",
}

local function guard()
	local character = Players.LocalPlayer.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not character or not root or not root:IsA("BasePart") or root.Anchored then
		return
	end
	if character:GetAttribute(Attributes.OnJetpack) == true or character:GetAttribute(Attributes.Mounted) == true then
		return
	end
	local scale = GameClock.Scale()
	local maxUp = MAX_UP_SPEED * scale
	local maxFlat = MAX_FLAT_SPEED * scale
	local velocity = root.AssemblyLinearVelocity
	local flat = Vector3.new(velocity.X, 0, velocity.Z)
	local up = velocity.Y
	local changed = false
	if up > maxUp then
		up = maxUp
		changed = true
	end
	if flat.Magnitude > maxFlat then
		flat = flat.Unit * maxFlat
		changed = true
	end
	if changed then
		root.AssemblyLinearVelocity = Vector3.new(flat.X, up, flat.Z)
	end
end

function FlingGuardController.Start(_self: typeof(FlingGuardController))
	-- After the physics step, so whatever it did is caught before the next.
	RunService.PostSimulation:Connect(guard)
end

return FlingGuardController
