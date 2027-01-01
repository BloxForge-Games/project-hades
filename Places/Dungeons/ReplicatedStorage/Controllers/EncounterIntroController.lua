--!strict
--[[
     Module: EncounterIntroController.lua
     Description:
     Client-side cinematic runner for the miniboss / final boss reveal. The
     server (EncounterService) drives the timeline by firing three signals;
     this controller translates each one into the right local UI / character /
     camera changes. All visual sub-systems already exist — this is just glue.

     Signal sequence (server-driven):
       1. EncounterIntroFade { phase = "in", duration }
          → fade screen to black (ScreenFadeInterfaceController), lock controls
       2. EncounterIntroFade { phase = "out", duration }
          → server has already teleported the player + spawned the mob;
            cinematic bars are up, fade back from black.
       3. EncounterIntroWalk { targetPosition }
          → Humanoid:MoveTo(targetPosition). The target is computed on the
            server in world space (from the teleport position) so we don't
            read the client's local HRP — that read would race the
            just-replicated teleport CFrame and could resolve to the OLD
            position, sending the player walking backward. The server's
            authoritative timer (ENCOUNTER_INTRO_WALK_UP_DURATION) determines
            when the next phase fires; the walk just needs to roughly fit
            in that window.
          (Server then fires IsometricCameraService.OnCameraTargetChanged to
           sweep the camera onto the mob — handled by IsometricCameraController.)
       4. EncounterIntroEnd
          → re-enable controls, drop CutscenePlaying, lower the cinematic bars.

     Control locking strategy:
       - PlayerModule:GetControls():Disable()  → blocks WASD + mobile thumbstick
                                                 input. Player can't walk on their
                                                 own, but Humanoid:MoveTo still
                                                 drives them since it bypasses the
                                                 ControlScript entirely.
       - Humanoid:Move(Vector3.zero)           → clears any residual MoveDirection
                                                 carried over from pre-cinematic
                                                 input (Disable() halts ControlScript
                                                 updates but doesn't zero the move
                                                 vector — without this the player
                                                 drifts through the cinematic).
       - Humanoid.AutoRotate = true            → AimController normally pins this
                                                 to false every frame so the
                                                 character can face the mouse. Once
                                                 AimController early-returns (it sees
                                                 CutscenePlaying) it stops touching
                                                 the property — but the LAST value
                                                 it wrote (false) sticks. Forcing it
                                                 back to true lets Humanoid:MoveTo
                                                 rotate the character toward the
                                                 walk target.
       - Attributes.CutscenePlaying = true     → blocks aim / general / arcane
                                                 actions via PlayerStateController.

     WalkSpeed / JumpPower are intentionally left untouched: the cinematic walk
     uses Humanoid:MoveTo, which respects the player's normal WalkSpeed. Zeroing
     it would freeze them in place.

     Note: we deliberately do NOT call IsometricCameraController:Pause(). The
     server drives the camera via IsometricCameraService.OnCameraTargetChanged /
     OnCameraTargetReset (which uses the camera library's own setOriginPart),
     and pausing the camera would fight that mechanism. Q / E rotation during
     the intro is mildly janky but acceptable; can be locked via
     ContextActionService later if it becomes a polish issue.

     Why client-side walk: player Characters have network ownership on the
     client, so Humanoid:MoveTo from the server would get overridden by client
     physics. Driving the walk locally is both standard and ping-responsive;
     the server's task.wait keeps the cinematic clock authoritative.
]]

--[ Roblox Services ]--

local CaptureService = game:GetService("CaptureService")
local CollectionService = game:GetService("CollectionService")
local ContentProvider = game:GetService("ContentProvider")
local Debris = game:GetService("Debris")
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")
local TweenService = game:GetService("TweenService")

--[ Imports ]--

local ScreenFadeInterfaceController =
	require(ReplicatedStorage.Submodules.Core.Source.Interfaces.ScreenFadeInterfaceController)
local CinematicInterfaceController =
	require(ReplicatedStorage.Submodules.Core.Source.Interfaces.CinematicInterfaceController)
local CutsceneController = require(ReplicatedStorage.Controllers.CutsceneController)
local DungeonNetwork = require(ReplicatedStorage.Submodules.Core.Source.Network.Dungeon)
local Attributes = require(ReplicatedStorage.Submodules.Core.Shared.Enums.Attributes)
local TagList = require(ReplicatedStorage.Submodules.Core.Shared.Enums.TagList)

--[ Controller ]--

local EncounterIntroController = {
	Name = "EncounterIntroController",
	Dependencies = { ScreenFadeInterfaceController, CinematicInterfaceController, CutsceneController } :: { any },
}

--[ Properties ]--

-- Cached PlayerModule:GetControls() handle. Resolved lazily on first lock to
-- avoid taking a require dependency on PlayerScripts at controller boot.
EncounterIntroController._playerControls = nil :: any

--[ The kill ]--

-- A BOSS'S DEATH (2026-12-26, the user's picks: more of a payoff, fantasy
-- and anime rather than confetti). On EncounterDefeated, over the
-- server's own slow-motion beat:
--   1. THE FINAL BLOW: the colour drains out of the world for a moment
--      and one hair-thin white line is DRAWN across the whole screen
--      through the boss, tip first, the way a cut is drawn in anime. It
--      hangs for a beat, flares and is gone as the colour comes back.
--      Then THE SCREEN SPLITS along the cut (KILL_SPLIT_*): its two
--      halves slide apart and fade away.
--   2. THE TITLE, KILL_TITLE_DELAY later: a gold rule fades in and
--      draws outward from the middle; his name, small, fades in above
--      it; then "VANQUISHED" in the quest gold below it, both in
--      wide-spaced capitals. It holds and fades.
-- PLAIN ON PURPOSE (redone later that day, the user's call: the first
-- pass's dark band, gradients, strokes and stamp read as generated): no
-- plate, no stroke, no gradient, only type, a rule and a soft shadow.
-- All on the real clock (TweenService), so the slow-motion does not
-- stretch it. The grade is this controller's own ColorCorrectionEffect.
local KILL_GUI_NAME = "EncounterKill"
local KILL_GRADE_NAME = "EncounterKillGrade"
local KILL_DISPLAY_ORDER = 60
local KILL_GOLD = Color3.fromRGB(255, 205, 90)
local KILL_NAME_COLOR = Color3.fromRGB(225, 225, 225)
-- The user's pick (2026-12-26; a stock slash, 6241709963, at first).
local KILL_SLASH_SOUND_ID = "rbxassetid://130317074796316"
local KILL_SLASH_SOUND_VOLUME = 0.9
-- The cut: its angle, its width in pixels, how fast it is drawn, how
-- long it hangs, and how it leaves (wider and gone).
local KILL_SLASH_DEGREES = -22
-- 9 px, tapered to nothing at both tips, and hung longer (2026-12-27:
-- at 3 px for 0.22 s the user did not see it at all).
local KILL_SLASH_PIXELS = 9
local KILL_SLASH_FLARE_PIXELS = 30
local KILL_SLASH_DRAW = TweenInfo.new(0.09, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
local KILL_SLASH_HANG = 0.4
local KILL_SLASH_TAPER = NumberSequence.new({
	NumberSequenceKeypoint.new(0, 1),
	NumberSequenceKeypoint.new(0.3, 0),
	NumberSequenceKeypoint.new(0.7, 0),
	NumberSequenceKeypoint.new(1, 1),
})
local KILL_SLASH_OUT = TweenInfo.new(0.28, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
-- The drained world: in at once, back slowly.
local KILL_GRADE_IN = TweenInfo.new(0.05, Enum.EasingStyle.Linear)
local KILL_GRADE_OUT = TweenInfo.new(0.6, Enum.EasingStyle.Sine, Enum.EasingDirection.Out)
local KILL_GRADE_SATURATION = -1
local KILL_GRADE_CONTRAST = 0.3
local KILL_FLASH_TRANSPARENCY = 0.7
-- 1.0 since 2026-12-27 (the user's call: the title a bit earlier; 1.7
-- with the split, so it came in as the two halves faded away, 1.1 before
-- that). It now starts while the halves are still drifting apart.
local KILL_TITLE_DELAY = 1.0
-- THE SPLIT (2026-12-27, the user's ask: the cut should split the screen
-- itself, as an anime's does, each half sliding its own way). A picture
-- of the screen is taken as the cut is drawn (CaptureService) and shown
-- as two panels, one each side of the cut's line; when the line flares
-- they SNAP apart along it (SPLIT_SNAP), drift a little further
-- (SPLIT_DRIFT) over black, and fade away to the live game. The panels
-- are CanvasGroups, which clip what is in them even when turned; a plain
-- frame does not. No picture in time (KILL_SPLIT_WAIT_SECONDS past the
-- flare), no split: the cut alone, as before.
local KILL_SPLIT_WAIT_SECONDS = 0.35
-- How long the cut holds off so the picture is taken without it.
local KILL_SPLIT_HEAD_START = 0.06
-- How far each half slides along the cut, as a share of the screen's
-- width, and how far it pulls away from the cut (the black gap).
local KILL_SPLIT_SLIDE_SHARE = 0.055
local KILL_SPLIT_DRIFT_SHARE = 0.02
local KILL_SPLIT_GAP_SHARE = 0.006
local KILL_SPLIT_SNAP = TweenInfo.new(0.16, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)
local KILL_SPLIT_DRIFT = TweenInfo.new(0.75, Enum.EasingStyle.Linear)
local KILL_SPLIT_OUT = TweenInfo.new(0.35, Enum.EasingStyle.Sine, Enum.EasingDirection.Out)
-- In order (the user's call, later on 2026-12-26): the rule fades in and
-- draws outward from the middle, then his name fades in slowly, then
-- "VANQUISHED" does. The rule is KILL_RULE_PIXELS thick (1 at first).
local KILL_RULE_PIXELS = 3
local KILL_RULE_WIDTH = 0.46
local KILL_RULE_TRANSPARENCY = 0.1
local KILL_RULE_IN = TweenInfo.new(0.6, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)
local KILL_NAME_AFTER = 0.45
local KILL_WORD_AFTER = 1.15
local KILL_TEXT_IN = TweenInfo.new(0.9, Enum.EasingStyle.Sine, Enum.EasingDirection.Out)
local KILL_TITLE_HOLD = 2
local KILL_TITLE_OUT = TweenInfo.new(0.9, Enum.EasingStyle.Sine, Enum.EasingDirection.In)
local KILL_TITLE_WORD = "VANQUISHED"
local KILL_SHADOW_TRANSPARENCY = 0.55

local function killSound(soundId: string, volume: number)
	local sound = Instance.new("Sound")
	sound.SoundId = soundId
	sound.Volume = volume
	sound.Parent = SoundService
	sound:Play()
	Debris:AddItem(sound, 8)
end

local function killGui(): ScreenGui?
	local playerGui = Players.LocalPlayer:FindFirstChildOfClass("PlayerGui")
	if not playerGui then
		return nil
	end
	local old = playerGui:FindFirstChild(KILL_GUI_NAME)
	if old then
		old:Destroy()
	end
	local gui = Instance.new("ScreenGui")
	gui.Name = KILL_GUI_NAME
	gui.IgnoreGuiInset = true
	gui.ResetOnSpawn = false
	gui.DisplayOrder = KILL_DISPLAY_ORDER
	gui.Parent = playerGui
	return gui
end

-- Capitals with a space between every letter (and a wider one between
-- words): the title's wide tracking, which a TextLabel has no setting for.
local function tracked(text: string): string
	local words = {}
	for word in string.gmatch(string.upper(text), "%S+") do
		local letters = {}
		for _, code in utf8.codes(word) do
			table.insert(letters, utf8.char(code))
		end
		table.insert(words, table.concat(letters, " "))
	end
	return table.concat(words, "    ")
end

-- `point` turned by `degrees` the way a GuiObject's Rotation turns it
-- (clockwise on screen).
local function turned(point: Vector2, degrees: number): Vector2
	local angle = math.rad(degrees)
	local cos, sin = math.cos(angle), math.sin(angle)
	return Vector2.new(point.X * cos - point.Y * sin, point.X * sin + point.Y * cos)
end

-- The split (see KILL_SPLIT_*): `image`, a picture of the screen, as two
-- panels either side of the cut through `at`, sliding apart along it.
local function playKillSplit(gui: ScreenGui, image: string, at: Vector2, viewport: Vector2)
	local side = (viewport.X + viewport.Y) * 1.2
	local along = turned(Vector2.xAxis, KILL_SLASH_DEGREES)
	local across = turned(Vector2.yAxis, KILL_SLASH_DEGREES)

	local backdrop = Instance.new("Frame")
	backdrop.Size = UDim2.fromScale(1, 1)
	backdrop.BackgroundColor3 = Color3.new(0, 0, 0)
	backdrop.BorderSizePixel = 0
	backdrop.ZIndex = -2
	backdrop.Parent = gui

	local slide = viewport.X * KILL_SPLIT_SLIDE_SHARE
	local drift = viewport.X * KILL_SPLIT_DRIFT_SHARE
	local gap = viewport.X * KILL_SPLIT_GAP_SHARE
	-- -1: the half above the cut; 1: the half below it.
	for _, sign in { -1, 1 } do
		-- A square panel whose edge lies along the cut: its centre is half
		-- its side off the cut, on its own half's side.
		local center = at + across * (sign * side / 2)
		local panel = Instance.new("CanvasGroup")
		panel.AnchorPoint = Vector2.new(0.5, 0.5)
		panel.Position = UDim2.fromOffset(center.X, center.Y)
		panel.Size = UDim2.fromOffset(side, side)
		panel.Rotation = KILL_SLASH_DEGREES
		panel.BackgroundTransparency = 1
		panel.BorderSizePixel = 0
		panel.ZIndex = -1
		panel.Parent = gui
		-- The picture, turned back upright and put where the screen is.
		local offset = turned(viewport / 2 - center, -KILL_SLASH_DEGREES)
		local picture = Instance.new("ImageLabel")
		picture.AnchorPoint = Vector2.new(0.5, 0.5)
		picture.Position = UDim2.new(0.5, offset.X, 0.5, offset.Y)
		picture.Size = UDim2.fromOffset(viewport.X, viewport.Y)
		picture.Rotation = -KILL_SLASH_DEGREES
		picture.BackgroundTransparency = 1
		picture.BorderSizePixel = 0
		picture.Image = image
		picture.Parent = panel

		-- The half above slides one way along the cut, the half below the
		-- other, each pulling a little off the cut.
		local function target(distance: number): UDim2
			local to = center - along * (sign * distance) + across * (sign * gap)
			return UDim2.fromOffset(to.X, to.Y)
		end
		TweenService:Create(panel, KILL_SPLIT_SNAP, { Position = target(slide) }):Play()
		task.delay(KILL_SPLIT_SNAP.Time, function()
			TweenService:Create(panel, KILL_SPLIT_DRIFT, { Position = target(slide + drift) }):Play()
		end)
		task.delay(KILL_SPLIT_SNAP.Time + KILL_SPLIT_DRIFT.Time - KILL_SPLIT_OUT.Time, function()
			TweenService:Create(panel, KILL_SPLIT_OUT, { GroupTransparency = 1 }):Play()
		end)
		Debris:AddItem(panel, KILL_SPLIT_SNAP.Time + KILL_SPLIT_DRIFT.Time + 0.1)
	end
	task.delay(KILL_SPLIT_SNAP.Time + KILL_SPLIT_DRIFT.Time - KILL_SPLIT_OUT.Time, function()
		TweenService:Create(backdrop, KILL_SPLIT_OUT, { BackgroundTransparency = 1 }):Play()
	end)
	Debris:AddItem(backdrop, KILL_SPLIT_SNAP.Time + KILL_SPLIT_DRIFT.Time + 0.1)
end

local function playKillSlash(gui: ScreenGui, mob: Model?)
	local camera = workspace.CurrentCamera
	local viewport = if camera then camera.ViewportSize else Vector2.new(1920, 1080)
	-- Through him, where he is on screen (the middle when he is off it).
	local at = Vector2.new(viewport.X * 0.5, viewport.Y * 0.45)
	local root = mob and (mob:FindFirstChild("HumanoidRootPart") or mob.PrimaryPart)
	if camera and root and root:IsA("BasePart") then
		local point, onScreen = camera:WorldToViewportPoint(root.Position)
		if onScreen then
			at = Vector2.new(point.X, point.Y)
		end
	end

	-- The colour drains out of the world.
	local old = Lighting:FindFirstChild(KILL_GRADE_NAME)
	if old then
		old:Destroy()
	end
	local grade = Instance.new("ColorCorrectionEffect")
	grade.Name = KILL_GRADE_NAME
	grade.Parent = Lighting
	TweenService:Create(grade, KILL_GRADE_IN, {
		Saturation = KILL_GRADE_SATURATION,
		Contrast = KILL_GRADE_CONTRAST,
	}):Play()

	-- The screen's picture for the split, asked for now and ready a few
	-- frames on. THE CUT IS NEVER HIDDEN FOR IT (2026-12-27: this gui was
	-- put away from CaptureBegan to CaptureEnded, and with no CaptureEnded
	-- the whole cut went unseen). The cut waits KILL_SPLIT_HEAD_START for
	-- the picture to be taken first; a picture taken later than that has
	-- the cut in it, which only whitens the two halves' edges.
	local picture: string? = nil
	pcall(function()
		CaptureService:CaptureScreenshot(function(contentId: string)
			picture = contentId
		end)
	end)
	task.wait(KILL_SPLIT_HEAD_START)
	if not gui.Parent then
		return
	end

	-- The cut. A rotated holder as long as the screen's diagonal and then
	-- some, centred on him; the line inside it grows from one end, so it
	-- is drawn across rather than appearing.
	local length = (viewport.X + viewport.Y) * 1.2
	local holder = Instance.new("Frame")
	holder.AnchorPoint = Vector2.new(0.5, 0.5)
	holder.Position = UDim2.fromOffset(at.X, at.Y)
	holder.Size = UDim2.fromOffset(length, KILL_SLASH_FLARE_PIXELS)
	holder.Rotation = KILL_SLASH_DEGREES
	holder.BackgroundTransparency = 1
	holder.Parent = gui
	local line = Instance.new("Frame")
	line.AnchorPoint = Vector2.new(0, 0.5)
	line.Position = UDim2.fromScale(0, 0.5)
	line.Size = UDim2.new(0, 0, 0, KILL_SLASH_PIXELS)
	line.BackgroundColor3 = Color3.new(1, 1, 1)
	line.BorderSizePixel = 0
	line.Parent = holder
	-- Its tips thin away to nothing, as a blade's cut does.
	local taper = Instance.new("UIGradient")
	taper.Transparency = KILL_SLASH_TAPER
	taper.Parent = line

	local flash = Instance.new("Frame")
	flash.Size = UDim2.fromScale(1, 1)
	flash.BackgroundColor3 = Color3.new(1, 1, 1)
	flash.BackgroundTransparency = 1
	flash.BorderSizePixel = 0
	flash.Parent = gui

	killSound(KILL_SLASH_SOUND_ID, KILL_SLASH_SOUND_VOLUME)
	TweenService:Create(line, KILL_SLASH_DRAW, { Size = UDim2.new(1, 0, 0, KILL_SLASH_PIXELS) }):Play()
	task.delay(KILL_SLASH_DRAW.Time, function()
		flash.BackgroundTransparency = KILL_FLASH_TRANSPARENCY
		TweenService:Create(flash, KILL_SLASH_OUT, { BackgroundTransparency = 1 }):Play()
	end)
	task.delay(KILL_SLASH_DRAW.Time + KILL_SLASH_HANG, function()
		-- It flares open along its whole length and is gone.
		line.AnchorPoint = Vector2.new(0.5, 0.5)
		line.Position = UDim2.fromScale(0.5, 0.5)
		TweenService:Create(line, KILL_SLASH_OUT, {
			Size = UDim2.new(1, 0, 0, KILL_SLASH_FLARE_PIXELS),
			BackgroundTransparency = 1,
		}):Play()
		TweenService:Create(grade, KILL_GRADE_OUT, { Saturation = 0, Contrast = 0 }):Play()
		Debris:AddItem(grade, KILL_GRADE_OUT.Time + 0.1)
		Debris:AddItem(holder, KILL_SLASH_OUT.Time + 0.1)
		Debris:AddItem(flash, KILL_SLASH_OUT.Time + 0.1)
		-- And the screen splits along it, once its picture is in.
		local waited = 0
		while not picture and waited < KILL_SPLIT_WAIT_SECONDS do
			waited += task.wait()
		end
		if picture and gui.Parent then
			playKillSplit(gui, picture, at, viewport)
		end
	end)
end

local function playKillTitle(gui: ScreenGui, name: string)
	local holder = Instance.new("Frame")
	holder.AnchorPoint = Vector2.new(0.5, 0.5)
	holder.Position = UDim2.fromScale(0.5, 0.27)
	holder.Size = UDim2.fromScale(0.62, 0.13)
	holder.BackgroundTransparency = 1
	holder.Parent = gui

	-- A line of type with a soft shadow under it (a second label, not a
	-- stroke) so it reads over a bright room. Returns label -> its shown
	-- transparency.
	local function line(text: string, y: number, height: number, color: Color3, font: Enum.Font)
		local shown: { [TextLabel]: number } = {}
		for layer = 1, 2 do
			local shadow = layer == 1
			local label = Instance.new("TextLabel")
			label.AnchorPoint = Vector2.new(0.5, 0)
			label.Position = UDim2.new(0.5, 0, y, if shadow then 2 else 0)
			label.Size = UDim2.fromScale(1, height)
			label.BackgroundTransparency = 1
			label.Font = font
			label.Text = text
			label.TextScaled = true
			label.TextColor3 = if shadow then Color3.new(0, 0, 0) else color
			label.TextTransparency = 1
			label.ZIndex = layer
			label.Parent = holder
			shown[label] = if shadow then KILL_SHADOW_TRANSPARENCY else 0
		end
		return shown
	end
	local nameLine = line(tracked(name), 0, 0.24, KILL_NAME_COLOR, Enum.Font.GothamMedium)
	local wordLine = line(tracked(KILL_TITLE_WORD), 0.42, 0.58, KILL_GOLD, Enum.Font.GothamBold)
	-- The rule: centred, and it grows out to the left and right at once.
	local rule = Instance.new("Frame")
	rule.AnchorPoint = Vector2.new(0.5, 0.5)
	rule.Position = UDim2.fromScale(0.5, 0.33)
	rule.Size = UDim2.new(0, 0, 0, KILL_RULE_PIXELS)
	rule.BackgroundColor3 = KILL_GOLD
	rule.BackgroundTransparency = 1
	rule.BorderSizePixel = 0
	rule.ZIndex = 2
	rule.Parent = holder

	local function fade(lines: { [TextLabel]: number }, info: TweenInfo, out: boolean)
		for label, transparency in lines do
			TweenService:Create(label, info, { TextTransparency = if out then 1 else transparency }):Play()
		end
	end

	-- 1. The rule fades in and draws outward from the middle.
	-- (No sound of its own since 2026-12-27, the user's call: the kill is
	-- the slash's sound and nothing else. A stock stamp, 2674547670,
	-- played here and read as an electric explosion.)
	TweenService:Create(rule, KILL_RULE_IN, {
		Size = UDim2.new(KILL_RULE_WIDTH, 0, 0, KILL_RULE_PIXELS),
		BackgroundTransparency = KILL_RULE_TRANSPARENCY,
	}):Play()
	-- 2. His name fades in, slowly, as the rule finishes.
	task.delay(KILL_NAME_AFTER, function()
		fade(nameLine, KILL_TEXT_IN, false)
	end)
	-- 3. Then "VANQUISHED", as slowly.
	task.delay(KILL_WORD_AFTER, function()
		fade(wordLine, KILL_TEXT_IN, false)
	end)
	-- 4. Held, then all of it fades together.
	task.delay(KILL_WORD_AFTER + KILL_TEXT_IN.Time + KILL_TITLE_HOLD, function()
		TweenService:Create(rule, KILL_TITLE_OUT, { BackgroundTransparency = 1 }):Play()
		fade(nameLine, KILL_TITLE_OUT, true)
		fade(wordLine, KILL_TITLE_OUT, true)
		Debris:AddItem(gui, KILL_TITLE_OUT.Time + 0.2)
	end)
end

local function playKill(name: string, mob: Model?)
	local gui = killGui()
	if not gui then
		return
	end
	playKillSlash(gui, mob)
	task.delay(KILL_TITLE_DELAY, function()
		if gui.Parent then
			playKillTitle(gui, name)
		end
	end)
end

--[ Private Functions ]--

function EncounterIntroController._getHumanoid(_self: typeof(EncounterIntroController)): Humanoid?
	local character = Players.LocalPlayer.Character
	if not character then
		return nil
	end
	return character:FindFirstChildOfClass("Humanoid")
end

-- Lazy-loads PlayerModule:GetControls(). Returns nil if the module isn't ready
-- yet (e.g. cinematic fires before PlayerScripts streams in) — callers no-op.
function EncounterIntroController._getPlayerControls(self: typeof(EncounterIntroController))
	if self._playerControls then
		return self._playerControls
	end
	local playerScripts = Players.LocalPlayer:FindFirstChild("PlayerScripts")
	if not playerScripts then
		return nil
	end
	local playerModuleScript = playerScripts:FindFirstChild("PlayerModule")
	if not playerModuleScript then
		return nil
	end
	local ok, playerModule = pcall(require, playerModuleScript)
	if not ok or not playerModule then
		return nil
	end
	self._playerControls = playerModule:GetControls()
	return self._playerControls
end

-- Locks player input: disables the ControlScript, zeroes residual movement,
-- forces AutoRotate on (AimController leaves it false), marks the cutscene
-- attribute, raises the cinematic bars. WalkSpeed / JumpPower are left
-- untouched so the upcoming Humanoid:MoveTo walk-up can actually move the
-- character. Idempotent.
--
-- Also cancels any in-flight ability cutscene (Susanoo / Domain Expansion)
-- via CutsceneController:CancelActiveAbility, which bundles the camera-tween
-- cancel + the wind-up-animation stop into a single call. The whitelist of
-- ability animation names lives in CutsceneController as the single source
-- of truth — shared with LifeController's death sequence.
--
-- Order matters: we set CutscenePlaying=true FIRST so that when the cancelled
-- cutscene's PlayCutscene resumes and checks ownership, it sees the lock as
-- externally owned and skips its own release. CancelActiveAbility's
-- preserveLock=true is belt-and-suspenders for the case where the cutscene
-- was already mid-Play when we lock.
function EncounterIntroController._lockControls(self: typeof(EncounterIntroController))
	self._stageLocked = true
	local character = Players.LocalPlayer.Character
	local humanoid = self:_getHumanoid()
	if not character then
		return
	end

	local controls = self:_getPlayerControls()
	if controls then
		controls:Disable()
	end

	if humanoid then
		humanoid:Move(Vector3.zero, false)
		humanoid.AutoRotate = true
	end

	-- Claim the cutscene lock BEFORE cancelling any active ability cutscene,
	-- so PlayCutscene's externallyOwned check sees us as the owner and won't
	-- release on its way out.
	character:SetAttribute(Attributes.CutscenePlaying, true)

	if CutsceneController then
		CutsceneController:CancelActiveAbility(true)
	end

	if CinematicInterfaceController then
		CinematicInterfaceController.Signals.OnCinematicStart:Fire()
	end
end

-- Reverses _lockControls. Safe to call from any state.
function EncounterIntroController._unlockControls(self: typeof(EncounterIntroController))
	self._stageLocked = false
	local character = Players.LocalPlayer.Character

	local controls = self:_getPlayerControls()
	if controls then
		controls:Enable()
	end

	if character then
		character:SetAttribute(Attributes.CutscenePlaying, false)
	end

	if CinematicInterfaceController then
		CinematicInterfaceController.Signals.OnCinematicEnd:Fire()
	end
end

-- True while ANY encounter cutscene (intro / outro / boss phase
-- change) holds the control lock. EventController's dialogue teardown
-- checks this: the encounter's teleport is what CLOSES an open event
-- dialogue, and that teardown must HAND OVER the lock instead of
-- releasing it — otherwise the player roams the boss intro freely.
function EncounterIntroController.IsStageLocked(self: typeof(EncounterIntroController)): boolean
	return self._stageLocked == true
end

-- Walks the character to an absolute world-space target.
function EncounterIntroController._runWalkUp(self: typeof(EncounterIntroController), targetPosition: Vector3)
	local humanoid = self:_getHumanoid()
	if not humanoid then
		return
	end
	humanoid:MoveTo(targetPosition)
end

--[ Lifecycle ]--

--[ The queue pad's ring ]--

-- A boss queue pad's ring (TagList.EncounterPadRing, dressed by
-- EncounterService._dressLobbyPad) has its particles emitted HERE, one at
-- a time: each from a random point of the rim, the wait to the next one
-- random (exponential), exactly as LobbyNpcAuraController does its rings.
-- A steady Rate from fixed points read as a row of evenly spaced jets.
local function stepPadRings(deltaTime: number)
	for _, ring in CollectionService:GetTagged(TagList.EncounterPadRing) do
		local radius = ring:GetAttribute("RimRadius")
		if type(radius) ~= "number" or not ring:IsDescendantOf(workspace) then
			continue
		end
		for _, emitter in ring:GetDescendants() do
			local rate = emitter:IsA("ParticleEmitter") and emitter:GetAttribute("EmitRate")
			local point = emitter.Parent
			if type(rate) ~= "number" or rate <= 0 or not (point and point:IsA("Attachment")) then
				continue
			end
			-- How long until this emitter's next particle, kept on it
			-- (this client's own copy of the attribute).
			local due = (emitter:GetAttribute("EmitDue") or 0) - deltaTime
			local budget = 8
			while due <= 0 and budget > 0 do
				budget -= 1
				local angle = math.random() * math.pi * 2
				point.Position = Vector3.new(math.cos(angle), 0, math.sin(angle)) * radius
				emitter:Emit(1)
				due += -math.log(1 - math.random()) / rate
			end
			emitter:SetAttribute("EmitDue", math.max(due, 0))
		end
	end
end

function EncounterIntroController.Start(self: typeof(EncounterIntroController))
	RunService.Heartbeat:Connect(stepPadRings)
	DungeonNetwork.EncounterIntroFade.On(function(payload: { Phase: string, Duration: number })
		if not ScreenFadeInterfaceController then
			return
		end
		if payload.Phase == "in" then
			self:_lockControls()
			ScreenFadeInterfaceController.Signals.FadeIn:Fire(payload.Duration)
		elseif payload.Phase == "out" then
			ScreenFadeInterfaceController.Signals.FadeOut:Fire(payload.Duration)
		end
	end)

	DungeonNetwork.EncounterIntroWalk.On(function(targetPosition: Vector3)
		self:_runWalkUp(targetPosition)
	end)

	DungeonNetwork.EncounterIntroEnd.On(function()
		self:_unlockControls()
	end)

	-- Cinematic OUTRO (mob defeated). No screen fade — _lockControls raises
	-- the bars + locks controls + cancels in-flight dashes / ability cutscenes
	-- (identical to the intro's lock), and the server pans the camera onto the
	-- dead mob via IsometricCameraService directly. _unlockControls on
	-- EncounterOutroEnd lowers the bars + restores controls once the camera
	-- has returned to the player.
	-- The death cutscene (off and back on, 2026-12-24, the user's calls;
	-- EncounterService ENCOUNTER_OUTRO_CUTSCENE): the players are held
	-- while the camera goes to the dying mob and back.
	DungeonNetwork.EncounterOutroStart.On(function()
		self:_lockControls()
	end)

	DungeonNetwork.EncounterOutroEnd.On(function()
		self:_unlockControls()
	end)

	-- The kill's slash and title card (see "The kill").
	DungeonNetwork.EncounterDefeated.On(function(payload)
		playKill(payload.Name, payload.Mob)
	end)
	-- Its sound, loaded ahead so it does not play late.
	task.spawn(function()
		local sounds = {}
		for _, soundId in { KILL_SLASH_SOUND_ID } do
			local sound = Instance.new("Sound")
			sound.SoundId = soundId
			table.insert(sounds, sound)
		end
		pcall(ContentProvider.PreloadAsync, ContentProvider, sounds)
		for _, sound in sounds do
			sound:Destroy()
		end
	end)

	-- Boss PHASE-CHANGE cutscene (mid-fight at HP thresholds). Identical
	-- client treatment to the outro: _lockControls raises the bars + locks
	-- controls + cancels in-flight dashes / ability cutscenes, and the server
	-- pans the camera onto the transforming boss via IsometricCameraService.
	-- _unlockControls on EncounterPhaseEnd restores everything.
	DungeonNetwork.EncounterPhaseStart.On(function()
		self:_lockControls()
	end)

	DungeonNetwork.EncounterPhaseEnd.On(function()
		self:_unlockControls()
	end)
end

return EncounterIntroController
