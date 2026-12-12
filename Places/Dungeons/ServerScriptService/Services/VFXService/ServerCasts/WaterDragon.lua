--!strict
--[[
	Water Dragon, server side (PROTOTYPE, 2026-11-07).

	After `riseSeconds` (the dragon rearing up over the caster, the
	client's) the dragon's head runs straight down the caster's facing at
	`dragonSpeed` and EXPLODES ON IMPACT (2026-11-29; it washed down the
	whole lane before, hitting each mob once and carrying it along): on the
	first mob within half the hitbox (the lane's width) of its path, on a
	wall, or at `travelDistance`. The explosion hits every mob within
	`explosionRadius` for the spell's damage and throws it `knockbackStuds`
	out from the centre, and breaks what is in reach (VFXService's shared
	hitbox).

	The marker (workspace.IgnoreInstances.ArcaneSpells, "WaterDragonMarker")
	tells every client where it ended (VFXController WaterDragon): OwnerId
	says whose, StartedAt is the server time this cast began (the clients
	run their dragon on that clock, a little behind, so it never passes the
	impact before they hear of it), and BurstAt is the impact, set once it
	happens. ONE attribute carries the impact (2026-11-30): it was the
	marker's Position read when a Phase attribute turned, two values that
	can reach a client a frame apart, which put the explosion back at the
	caster.

	THE HEAD ONLY (2026-11-30): a mob is hit when the head REACHES it, at
	its near edge. Any mob in the lane behind the head counted before, so
	one that walked in (or was knocked in) after the head had gone by set
	the explosion off far behind the dragon.

	IT CARRIES (later on 2026-11-30, the user's call): the head no longer
	stops at the first mob. Each mob it reaches takes `passDamage`, once,
	and is CARRIED with it to the end of the run (MobSimService:Carry at
	the dragon's own speed: one timed leg every client plays smoothly), so
	the whole lane arrives in the explosion, which is only where the run
	ENDS: on a wall or at `travelDistance`. It breaks what it passes over.
	A mob that cannot be carried (mid-attack, an encounter enemy) is
	shoved `passKnockbackStuds` down the lane instead.
	AN EMPTY RUN GOES FURTHER (2026-12-08): until the head reaches a mob
	it runs on to `emptyTravelDistance` (54, 20% past the 45). The first
	mob it reaches brings the end back to `travelDistance` (or to where
	the head is, when that is already past it). The carry always ends at
	`travelDistance`.
	A mob a Rasenshuriken vortex holds (its VortexHeldUntil) is NOT
	carried: the vortex pulls it back every tick, and the two fought. It
	takes the pass damage and stays. A mob the dragon brings INTO a vortex
	is caught by it on its next tick.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ArcaneData = require(ReplicatedStorage.Submodules.Core.Shared.Data.ArcaneData)
local ArcaneNames = require(ReplicatedStorage.Submodules.Core.Shared.Enums.ArcaneNames)
local GameClock = require(ReplicatedStorage.Submodules.Core.Shared.GameClock)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)
local IgnoreListService = require(ServerScriptService.Submodules.Core.Source.Services.IgnoreListService)
local Blitz = require(ReplicatedStorage.Submodules.Core.Shared.Blitz)
local isEncounterEnemy = require(ReplicatedStorage.Submodules.Core.Shared.Functions.Mob.isEncounterEnemy)

local SPELL = ArcaneNames["Water Dragon"]
local STEP_SECONDS = 0.03
-- How long the marker lingers after the burst, for the clients to read it.
local BURST_LINGER = 1
-- A mob the head goes through is pushed from this far behind it, so the
-- shove is straight down the lane.
local PASS_PUSH_FROM_STUDS = 4
-- The lane's breakables are hit every this many studs of the run.
local LANE_BREAK_STUDS = 3
-- A mob this close to the end of the run is not worth a carry.
local CARRY_MIN_STUDS = 1
-- Set on a mob by a Rasenshuriken vortex that holds it (server time).
local VORTEX_HELD_ATTRIBUTE = "VortexHeldUntil"
-- Set on a mob by MobSimService:Carry: the server time its carry ends.
local CARRIED_UNTIL_ATTRIBUTE = "CarriedUntil"
-- THE CARRY IS RETRIED (2026-12-01: it did not take every mob along). One
-- Carry at the moment the head arrived missed a mob mid-attack, and was cut
-- short (to 75%, 50% or 25% of the way, or to nothing) by anything standing
-- further down the lane, such as a pot the dragon had not yet broken. Every
-- mob the head has taken that is not being carried is now tried again every
-- CARRY_RETRY_SECONDS for the rest of the run, at a speed that catches the
-- head up (at most CARRY_CATCH_UP times the dragon's), up to
-- CARRY_RETRY_MAX times. A mob that has left the lane's width by more than
-- CARRY_LANE_SLACK is let go.
local CARRY_RETRY_SECONDS = 0.1
local CARRY_RETRY_MAX = 10
-- 2.5 at first: with the rule below a retried mob is never far behind.
local CARRY_CATCH_UP = 1.5
-- A retry only takes a mob still WITH the head: within this many studs
-- behind it. A mob mid-attack as the head arrived (super armor: it cannot be
-- carried) used to be fetched the moment its attack ended, from wherever
-- the dragon had left it, and whipped to the end of the lane at 2.5 times
-- the dragon's speed: it read as the mob teleporting after its attack
-- (2026-12-02). It takes the pass hit and stays now.
local CARRY_RETRY_BEHIND_STUDS = 5
local CARRY_LANE_SLACK = 3

type Mob = { model: Model, root: BasePart }

local function livingMobs(): { Mob }
	local result = {}
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local folder = ignore and ignore:FindFirstChild("Mobs")
	if not folder then
		return result
	end
	for _, model in folder:GetChildren() do
		if not model:IsA("Model") then
			continue
		end
		local humanoid = model:FindFirstChildOfClass("Humanoid")
		local root = model:FindFirstChild("HumanoidRootPart")
		if humanoid and humanoid.Health > 0 and root and root:IsA("BasePart") then
			table.insert(result, { model = model, root = root })
		end
	end
	return result
end

local function flat(vector: Vector3): Vector3
	return Vector3.new(vector.X, 0, vector.Z)
end

local function wallParams(): RaycastParams
	local params = RaycastParams.new()
	local ignore = workspace:FindFirstChild("IgnoreInstances")
	local map = ignore and ignore:FindFirstChild("Map")
	local rooms = map and map:FindFirstChild("DungeonRooms")
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = if rooms then { rooms } else {}
	return params
end

return function(vfxService: any, player: Player, cframe: CFrame)
	local data = ArcaneData[SPELL]
	local origin = cframe.Position
	local look = flat(cframe.LookVector)
	look = if look.Magnitude > 0.01 then look.Unit else Vector3.zAxis
	-- The lane with a mob in it, and the longer one it runs while empty.
	local hitRun = data.travelDistance or 40
	local total = math.max(data.emptyTravelDistance or hitRun, hitRun)
	local speed = math.max(data.dragonSpeed or 60, 1)
	local halfWidth = (data.hitboxSize and data.hitboxSize.X or 6) / 2
	local explosionRadius = data.explosionRadius or 10

	local folderParent = workspace:FindFirstChild("IgnoreInstances")
	local folder = folderParent and folderParent:FindFirstChild("ArcaneSpells") or folderParent or workspace
	local marker = Instance.new("Part")
	marker.Name = "WaterDragonMarker"
	marker.Size = Vector3.one
	marker.Transparency = 1
	marker.Anchored = true
	marker.CanCollide = false
	marker.CanQuery = false
	marker.CanTouch = false
	marker.CFrame = CFrame.lookAt(origin, origin + look)
	marker:SetAttribute("OwnerId", player.UserId)
	marker:SetAttribute("Phase", "Flying")
	marker:SetAttribute("StartedAt", workspace:GetServerTimeNow())
	marker.Parent = folder

	task.spawn(function()
		-- THE RUN: to a wall or the lane's end, through every mob on the way.
		local params = wallParams()
		local travelled = 0
		local passCard = table.clone(data)
		passCard.damage = data.passDamage or 0
		passCard.knockbackStuds = data.passKnockbackStuds or 0
		-- The same hit with no push, for a mob that is carried instead.
		local carryCard = table.clone(passCard)
		carryCard.knockbackStuds = 0
		local mobSim = Blitz.OptionalService("MobSimService")
		-- Where the run will end, known up front so a mob can be carried
		-- there in one leg: the first wall down the lane, or its length
		-- (the run with a mob in it).
		local runEnd = hitRun
		local ahead = workspace:Raycast(origin, look * hitRun, params)
		if ahead then
			runEnd = math.max(flat(ahead.Position - origin).Magnitude - 1, 0)
		end
		-- A BOSS OR MINIBOSS STOPS IT (2026-12-01): the dragon bursts on
		-- its near side instead of passing through a body it cannot
		-- move. One standing in the lane as the run begins also shortens
		-- the carry, so the mobs swept up are set down at it.
		for _, mob in livingMobs() do
			if isEncounterEnemy(mob.model) then
				local offset = flat(mob.root.Position - origin)
				local along = offset:Dot(look)
				local radius = mob.root.Size.X / 2
				if along > 0 and (offset - look * along).Magnitude - radius <= halfWidth then
					runEnd = math.min(runEnd, math.max(along - radius, 0))
				end
			end
		end
		local passed: { [Model]: boolean } = {}
		-- Every mob the head has taken, for the carry's retries.
		local swept: { { mob: Mob, tries: number, nextTry: number } } = {}
		local brokeAt = -LANE_BREAK_STUDS
		-- One registry for the whole cast: a pot the lane broke is not hit
		-- again by the explosion.
		local registry = vfxService._playerDetectedPartsRegistry[player.UserId]
		if registry then
			registry[SPELL] = nil
		end
		-- Nothing is hit until the head, which rises riseBehindStuds behind
		-- the caster, has come forward to them (2026-11-30).
		local wait = (data.riseSeconds or 0) + math.max(data.riseBehindStuds or 0, 0) / speed
		if wait > 0 then
			GameClock.Wait(wait)
		end
		local last = GameClock.Now()
		while travelled < total and player.Parent do
			GameClock.Wait(STEP_SECONDS)
			local now = GameClock.Now()
			local step = math.min(speed * (now - last), total - travelled)
			last = now
			local wall = workspace:Raycast(origin + look * travelled, look * step, params)
			if wall then
				travelled = math.max(travelled + flat(wall.Position - (origin + look * travelled)).Magnitude - 1, 0)
				break
			end
			local before = travelled
			travelled += step
			-- Where a boss or miniboss stopped the head in this step.
			local stoppedAt: number? = nil
			-- Every mob the head reached in this step: one whose near edge
			-- it has come to and whose far edge it has not left behind. Each
			-- is hit and shoved on down the lane, once. A mob that enters
			-- the lane behind the head is not hit.
			for _, mob in livingMobs() do
				if passed[mob.model] then
					continue
				end
				local offset = flat(mob.root.Position - origin)
				local along = offset:Dot(look)
				local radius = mob.root.Size.X / 2
				if along + radius < before - 1 or along - radius > travelled then
					continue
				end
				if (offset - look * along).Magnitude - radius <= halfWidth then
					if isEncounterEnemy(mob.model) then
						-- Not hit here: the explosion, at its near side, is
						-- its hit.
						local at = math.clamp(along - radius, before, travelled)
						stoppedAt = if stoppedAt then math.min(stoppedAt, at) else at
						continue
					end
					passed[mob.model] = true
					-- It has hit something: the run ends at the shorter lane.
					total = math.max(math.min(total, hitRun), travelled)
					local heldUntil = mob.model:GetAttribute(VORTEX_HELD_ATTRIBUTE)
					local inVortex = type(heldUntil) == "number" and GameClock.Now() < heldUntil
					-- Carried to the end of the run, at the dragon's pace.
					local carried = false
					local remaining = runEnd - along
					if mobSim and not inVortex and remaining > CARRY_MIN_STUDS then
						carried = mobSim:Carry(mob.model, look, remaining, speed)
					end
					-- From just behind it, so a shove is down the lane.
					local from = CFrame.new(mob.root.Position - look * PASS_PUSH_FROM_STUDS)
					local card = if carried or inVortex then carryCard else passCard
					-- Not the spell's impact (false): that is the explosion at the
					-- end of the run, where a Frost Zone goes.
					vfxService:_spellHit(mob.model, from, player, SPELL, card, false)
					table.insert(swept, { mob = mob, tries = 0, nextTry = now + CARRY_RETRY_SECONDS })
				end
			end
			-- The mobs already taken that are not riding along: tried again
			-- (see CARRY_RETRY_SECONDS).
			if mobSim then
				local secondsLeft = math.max((runEnd - travelled) / speed, 0.05)
				for _, entry in swept do
					local model = entry.mob.model
					local root = entry.mob.root
					if entry.tries >= CARRY_RETRY_MAX or now < entry.nextTry or not model.Parent or not root.Parent then
						continue
					end
					local carriedUntil = model:GetAttribute(CARRIED_UNTIL_ATTRIBUTE)
					if type(carriedUntil) == "number" and now < carriedUntil then
						continue
					end
					local heldUntil = model:GetAttribute(VORTEX_HELD_ATTRIBUTE)
					if type(heldUntil) == "number" and now < heldUntil then
						continue
					end
					local offset = flat(root.Position - origin)
					local along = offset:Dot(look)
					local remaining = runEnd - along
					local aside = (offset - look * along).Magnitude - root.Size.X / 2
					-- Ahead of the head it waits for it; at the end it is home.
					if remaining <= CARRY_MIN_STUDS or along > travelled or aside > halfWidth + CARRY_LANE_SLACK then
						continue
					end
					-- LEFT BEHIND: the head has gone on without it (a mob that was
					-- mid-attack as it passed). It is let go for good, never
					-- fetched later (see CARRY_RETRY_BEHIND_STUDS).
					if travelled - along > CARRY_RETRY_BEHIND_STUDS then
						entry.tries = CARRY_RETRY_MAX
						continue
					end
					entry.nextTry = now + CARRY_RETRY_SECONDS
					local catchUp = math.clamp(remaining / secondsLeft, speed, speed * CARRY_CATCH_UP)
					if mobSim:Carry(model, look, remaining, catchUp) then
						entry.tries += 1
					end
				end
			end
			if stoppedAt then
				travelled = stoppedAt
				break
			end
			-- What it passes over breaks (VFXService's shared hitbox; the
			-- mobs are hit above, so its mob callback does nothing).
			if travelled - brokeAt >= LANE_BREAK_STUDS then
				brokeAt = travelled
				vfxService:CreateHitbox(
					SPELL,
					player,
					CFrame.new(origin + look * travelled),
					TagList.Zombie,
					IgnoreListService:GetWeaponIgnoreList(),
					function(_model: Model) end,
					halfWidth,
					true
				)
			end
		end
		if not player.Parent then
			marker:Destroy()
			return
		end

		-- THE EXPLOSION
		local center = origin + look * travelled
		marker.CFrame = CFrame.lookAt(center, center + look)
		marker:SetAttribute("BurstAt", center)
		marker:SetAttribute("Phase", "Burst")
		for _, mob in livingMobs() do
			local gap = flat(mob.root.Position - center).Magnitude - mob.root.Size.X / 2
			if gap <= explosionRadius then
				vfxService:_spellHit(mob.model, CFrame.new(center), player, SPELL, data)
			end
		end
		-- The breakables: VFXService's shared hitbox owns them. The mobs were
		-- just hit above, so its mob callback does nothing. (The registry
		-- was cleared when the run began.)
		vfxService:CreateHitbox(
			SPELL,
			player,
			CFrame.new(center),
			TagList.Zombie,
			IgnoreListService:GetWeaponIgnoreList(),
			function(_model: Model) end,
			explosionRadius,
			true
		)
		GameClock.Debris(marker, BURST_LINGER)
	end)
end
