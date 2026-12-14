--!strict
--[[
	Module: Boss.lua
	Description: Boss mob — a Miniboss (aggressive cadence + no-ragdoll death)
	that ALSO does HP-threshold phase changes. Phases are the only thing this
	class adds on top of Miniboss.

	--- PHASE MODEL ---

	A boss can have up to 2 phase changes, fired at HP thresholds (66% then
	33% by default). How many are ACTIVE this run is resolved per-boss:
	  * data.phaseCount = <number>      → that many, regardless of difficulty
	    (unique fixed-phase bosses).
	  * data.phaseCount = "difficulty"  → look up DIFFICULTY_PHASE_COUNT
	    (or omit phaseCount entirely; this is the default).
	A boss with no `phases` table (or 0 active) just behaves as a Miniboss.

	Each phase entry lives in MobData[name].phases[i]:
	    {
	        healthThreshold = 0.66,   -- optional; defaults to PHASE_THRESHOLDS[i]
	        cutsceneDuration = 3,     -- optional; EncounterService default if nil
	        onPhaseStart = function(mob: Model) ... end,  -- VFX / anim / HP
	        genericAttacks = { <MobData generic attack>, ... },  -- added to pool
	        uniqueAttacks  = { { attackRange, run }, ... },         -- added to pool
	    }

	On a threshold crossing the boss: cancels any in-flight cast
	(_interruptAttack), hands the cutscene staging to
	EncounterService:PlayPhaseCutscene (freeze everything, instakill adds, lock
	+ invuln players, boss invulnerable), and at the cutscene beat injects the
	phase's new attacks into the live pool (_addAttacks) + runs onPhaseStart.
	One phase runs at a time.

	--- SUMMONS (2026-12-14, the extraction run) ---

	MobData[name].summonOnFloors[floor] = { thresholds, count, perPlayer }:
	on that floor of the run the boss calls `count` adds (+`perPlayer` for
	every player past the first) of the floor's mob pool around itself at
	each HP threshold, without a cutscene. The Runic Executioner is the
	floor 2 boss's stand-in this way until that boss's own art lands.
]]

local Players = game:GetService("Players")

local ServerScriptService = game:GetService("ServerScriptService")

local EncounterService = require(ServerScriptService.Services.EncounterService)
local DungeonService = require(ServerScriptService.Services.DungeonService)
local Miniboss = require(script.Parent.Miniboss)

local Boss = setmetatable({}, Miniboss)
Boss.__index = Boss

-- HP fractions at which phase changes fire, in order. A boss with N active
-- phases uses the first N (phase 1 at 66%, phase 2 at 33%). A phase entry can
-- override its own cutoff via healthThreshold.
local PHASE_THRESHOLDS = { 0.66, 0.33 }

-- Resolves how many of the boss's declared phases are active this run: the
-- boss's own phaseCount when it sets one, else the run's difficulty tier
-- (DifficultyData bossPhases: Easy none, Normal 1, Hard and up 2).
local function resolvePhaseCount(data, tierPhases: number): number
	local phases = data.phases or {}
	local declared = data.phaseCount
	if type(declared) == "number" then
		return math.clamp(declared, 0, #phases)
	end
	return math.min(tierPhases, #phases)
end

function Boss.new(model: Model)
	local self = Miniboss.new(model)
	setmetatable(self, Boss)

	-- Resolve which phases are active for this run (boss config + difficulty).
	local tierPhases = if DungeonService then DungeonService:GetDifficultyScale().bossPhases else 0
	local count = resolvePhaseCount(self._data, tierPhases)

	self._activePhases = {}
	for i = 1, count do
		local config = self._data.phases[i]
		table.insert(self._activePhases, {
			threshold = config.healthThreshold or PHASE_THRESHOLDS[i] or 0,
			config = config,
			triggered = false,
		})
	end

	-- Set by _runPhase so Miniboss:_afterAttack doesn't re-chase mid-cutscene.
	self._phasing = false

	-- This floor's summons, if the boss has any here.
	local summons = self._data.summonOnFloors
	local floor = if DungeonService then DungeonService:GetFloor() else 1
	self._summon = if type(summons) == "table" then summons[floor] else nil
	self._summonsDone = 0

	return self
end

-- The floor's summons: every threshold the boss has dropped to calls a
-- pack, once. MobSpawnService requires the mob classes, so it is reached at
-- call time.
function Boss:_checkSummons()
	local summon = self._summon
	if not summon or self._humanoid.Health <= 0 or self._humanoid.MaxHealth <= 0 then
		return
	end
	local ratio = self._humanoid.Health / self._humanoid.MaxHealth
	local thresholds = summon.thresholds or {}
	while self._summonsDone < #thresholds and ratio <= thresholds[self._summonsDone + 1] do
		self._summonsDone += 1
		local dungeon = DungeonService and DungeonService:GetActiveDungeon()
		local room = nil
		if dungeon then
			for _, candidate in dungeon.rooms do
				if candidate.roomType == "Boss" then
					room = candidate
				end
			end
		end
		local root = self._model.PrimaryPart
		if room and root then
			local count = (summon.count or 3) + (summon.perPlayer or 0) * math.max(#Players:GetPlayers() - 1, 0)
			local spawner = (require :: any)(ServerScriptService.Services.MobSpawnService)
			task.spawn(function()
				spawner:SpawnMobsAt(room, root.Position, count)
			end)
		end
	end
end

function Boss:Start()
	Miniboss.Start(self) -- inherits MobBase.Start

	if self._summon then
		self._janitor:Add(self._humanoid.HealthChanged:Connect(function()
			self:_checkSummons()
		end))
	end

	if #self._activePhases == 0 then
		return -- no phases this run → pure Miniboss behavior
	end

	-- Watch own HP for threshold crossings. Janitor-managed → cleaned on death.
	self._janitor:Add(self._humanoid.HealthChanged:Connect(function()
		self:_checkPhases()
	end))

	-- Catch a threshold already crossed before the watch connected (the watch
	-- only fires on CHANGE; HealthChanged wouldn't fire for an already-low boss).
	self:_checkPhases()
end

-- Fires the lowest-index un-triggered phase whose HP threshold we've dropped
-- to. One phase at a time (guarded by _phasing). A hit that crosses BOTH
-- thresholds triggers phase 1 now; phase 2 is re-checked when phase 1 ends.
function Boss:_checkPhases()
	if self._phasing or self._humanoid.Health <= 0 then
		return
	end
	local maxHealth = self._humanoid.MaxHealth
	if maxHealth <= 0 then
		return
	end
	local ratio = self._humanoid.Health / maxHealth
	for _, phase in ipairs(self._activePhases) do
		if not phase.triggered and ratio <= phase.threshold then
			phase.triggered = true
			self._phasing = true
			task.spawn(function()
				self:_runPhase(phase)
			end)
			return
		end
	end
end

-- Runs one phase change. Cancels the boss's current cast, hands cutscene
-- staging to EncounterService (freeze, instakill adds, lock + invuln), and
-- injects the phase's new attacks + VFX/anim/HP at the cutscene beat. Then
-- un-freezes, resumes Chase, and re-checks for a second already-crossed
-- threshold.
function Boss:_runPhase(phase)
	self:_interruptAttack()

	local config = phase.config
	local function applyPhaseContent()
		self:_addAttacks(config.genericAttacks, config.uniqueAttacks)
		if config.onPhaseStart then
			config.onPhaseStart(self._model)
		end
	end

	if EncounterService then
		EncounterService:PlayPhaseCutscene(self._model, {
			duration = config.cutsceneDuration, -- nil → EncounterService default
			onCutsceneBeat = applyPhaseContent,
		})
	else
		-- Defensive: no EncounterService (e.g. isolated test) — still apply
		-- the mechanical change without the cinematic.
		applyPhaseContent()
	end

	self._phasing = false
	if self._humanoid.Health > 0 then
		self:_enterChase()
	end
	-- Catch a second threshold that was already crossed before this phase ran.
	self:_checkPhases()
end

return Boss
