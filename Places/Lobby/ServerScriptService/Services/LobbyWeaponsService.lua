--!strict
--[[
	Module: LobbyWeaponsService.lua
	Description:
	Switches GUNS off in the hub. Every character that spawns here gets
	Attributes.RangedWeaponsDisabled = true: the core ProjectileWeapon
	refuses to start a shot loop while it is set -- except for a bow, which
	is exempt and fires here (2026-11-05). Melee is LEFT ALONE
	(2026-10-24) -- swinging a sword in the hub is harmless and reads as
	alive, where a bullet has nothing to hit and carries into the NPCs and
	the queue.

	Weapons still equip, weld and animate idle / run as normal; only the
	shot is gated. A dummies / training zone can hand ranged combat back by
	clearing the attribute on the characters inside it (SetRangedEnabled
	below), or switch combat off wholesale with SetWeaponsEnabled, without
	any of the combat code moving.

	GROUND COVER ARROWS HIT (2026-12-21). The town's sand patches ("moss")
	and leaf piles are decoration with CanQuery off, so shots (swept
	against queryable parts only, ProjectileCastService) flew through
	them and landed on the ground underneath, the impact hidden under the
	patch: the arrow seemed to vanish. They are made queryable here
	(still not collidable, so nothing walks into them, and creature
	ground rays, which respect CanCollide, still ignore them). Grass
	cards and bushes stay see-through to shots on purpose.
]]

--[ Roblox Services ]--

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

--[ Imports ]--

local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)

--[ Constants ]--

-- Map parts shots should land on (see the header): exact names, and
-- name prefixes.
local SHOT_SURFACE_NAMES = { moss = true }
local SHOT_SURFACE_PREFIXES = { "Leaves_Pile" }

local function isShotSurface(part: BasePart): boolean
	if SHOT_SURFACE_NAMES[part.Name] then
		return true
	end
	for _, prefix in SHOT_SURFACE_PREFIXES do
		if string.sub(part.Name, 1, #prefix) == prefix then
			return true
		end
	end
	return false
end

-- Makes the map's ground cover queryable (see the header).
local function letShotsLand()
	local ignore = workspace:WaitForChild("IgnoreInstances", 30)
	local map = ignore and ignore:WaitForChild("Map", 30)
	if not map then
		return
	end
	for _, part in map:GetDescendants() do
		if part:IsA("BasePart") and not part.CanQuery and part.Transparency < 1 and isShotSurface(part) then
			part.CanQuery = true
		end
	end
end

--[ Service ]--

local LobbyWeaponsService = {
	Name = "LobbyWeaponsService",
	Dependencies = {} :: { any },
}

--[ Public ]--

-- Flips ALL combat for one character -- melee included. Not used on spawn
-- any more; kept for a zone that wants the hub's old no-combat rule.
function LobbyWeaponsService.SetWeaponsEnabled(_self: typeof(LobbyWeaponsService), character: Model, enabled: boolean)
	character:SetAttribute(Attributes.WeaponsDisabled, if enabled then nil else true)
end

-- Flips RANGED combat for one character. `enabled = true` clears the
-- attribute (a shooting range's entry), `false` re-stamps it (its exit /
-- the spawn default).
function LobbyWeaponsService.SetRangedEnabled(_self: typeof(LobbyWeaponsService), character: Model, enabled: boolean)
	character:SetAttribute(Attributes.RangedWeaponsDisabled, if enabled then nil else true)
end

--[ Lifecycle ]--

function LobbyWeaponsService.Start(self: typeof(LobbyWeaponsService))
	task.spawn(letShotsLand)
	-- Ranged off, melee on. SetWeaponsEnabled(true) is called explicitly
	-- rather than left implicit: a character that walked out of a zone
	-- holding the all-combat flag would otherwise keep it across a respawn.
	local function arm(character: Model)
		self:SetWeaponsEnabled(character, true)
		self:SetRangedEnabled(character, false)
	end

	local function onPlayer(player: Player)
		if player.Character then
			arm(player.Character)
		end
		player.CharacterAdded:Connect(arm)
	end
	for _, player in Players:GetPlayers() do
		onPlayer(player)
	end
	Players.PlayerAdded:Connect(onPlayer)
end

return LobbyWeaponsService
