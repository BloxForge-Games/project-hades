# First-join tutorial (design draft, 2026-12-12)

Status: **design only, nothing built.** Decided with the user on 2026-12-12; open points at the end.
The full version ships even if it pushes the soft launch (user's call, 2026-12-12).

## Decisions so far

| Topic | Decision |
|---|---|
| Where | A special **Tutorial dungeon in the Dungeons place**, one fixed hand-built layout (not the generator). Reuses combat, relics, bosses, cutscenes, the landing. |
| When | A player's **first join** (no completed tutorial on the profile) is sent there from the Lobby, the teleport hidden behind the opening cutscene. |
| Story | **In-engine cutscenes** (camera moves, staged characters, like the boss intros), every one skippable. |
| Companion | **Freed mid-tutorial.** The first half is alone; she is sealed partway in, the player breaks the seal, she bonds and guides the rest. |
| Teaching | **Signs**: the device's key/button icon next to 2-3 words ("Dodge", "Attack"). No text walls, no pop-up windows. |
| Bosses | **One empowered mob mid-way** (teaches dodging) and **one short boss** at the end. No miniboss. |
| Scope | Full version, story cutscenes and custom art included. |

## Flow, beat by beat

Target length: about 5 to 7 minutes for a new player, cutscenes included.

1. **Opening cutscene (Lobby, ~15 s, skippable).** How the player got here. Draft: the player
   is on the floating town's edge at night; the Ancient Spire's cyan light flares below the
   clouds, the ground cracks and they fall. The cutscene runs while the teleport happens, so the
   loading screen is part of the story rather than a wait.
2. **Landing (Tutorial dungeon).** The existing floor-start fall into the first room. Alone, no
   companion.
3. **Room 1, movement and attack.** Floor signs: "Move" (WASD / stick / thumbstick), "Attack".
   Two or three weak grunts, one at a time.
4. **Room 2, dodge.** A "Dodge" sign right before an enemy with a slow, clearly telegraphed
   (red highlight) attack. Dodging through it is the lesson.
5. **Room 3, the seal (companion cutscene, ~10-15 s).** A sealed crystal / relic in the middle
   of the room. Breaking it (attacks, so the lesson repeats) plays the cutscene: the seal
   shatters, she appears, looks the player over, bonds to their shoulder. First line in her
   voice ("Eee hee. You're stuck with me now."). From here her normal bark lines run.
6. **Room 4, spell.** "Cast a spell" sign; the player has one starter spell for the tutorial.
   Mana and cooldown are shown, not explained.
7. **First relic pick.** A relic offer of 2-3 relics with VISIBLE effects (lightning, fire,
   extra shots), not quiet stat lines. She says relics only last for this run. No other relic
   explanation.
8. **Empowered mob.** One big version of a known mob with a slow telegraphed attack and more
   health. Practices dodging under a little pressure.
9. **Boss (intro cutscene from the existing system).** A short single-phase fight; low health,
   forgiving damage. Drops the player's first real gear piece.
10. **Exit cutscene (~10-15 s).** The relics visibly fade off the player as they leave (shows
    "relics are per run" without words), the camera pulls up out of the dungeon to the
    floating town, and the player lands in the Lobby.
11. **Lobby hand-off.** The guide wisp leads to the Blacksmith ("equip your new gear"), then to
    the Keystone Portal for the first real run. Existing GuideBeamController.

## Rules

- **Cannot fail.** If the player is downed, she revives them after a short beat with a line;
  this also shows that reviving exists. No lives lost, no run failure.
- **Solo only.** A party invite or a friend joining does not pull the new player out; friends
  join after the tutorial.
- **Once per account,** saved on the profile when finished. A player who leaves mid-way
  restarts it on next join (or resumes at the last checkpoint room; see open points).
- **Skip:** a "Skip tutorial" option for players who want it (alts, returning players on a new
  account). Skipping still gives the companion and the starter gear.
- **Rewards:** the boss's gear piece, plus a small Gold amount so the first Blacksmith visit can
  afford an upgrade.

## Signs

- **On the floor or the back wall, never on a camera-facing wall** (those fade out when they hide
  the player, taking the sign with them, and the camera is top-down).
- Show the right icon for the device (InputPlatformController: keyboard, gamepad, touch) and
  swap live if the player switches device.
- Light up when the player is near; dim once the action has been done.

## Analytics

New onboarding funnel steps before the existing "Queued": tutorial started, companion freed,
first relic, boss killed, tutorial finished, skipped. AnalyticsService's funnel needs a version
bump and remap like the 2026-12-07 one.

## What it needs

**Art and animation (artists):**
- The tutorial map: about 5 rooms plus the boss arena. Can start from Runegrove rooms.
- The opening scene's staging on the floating town edge.
- The sealed companion (crystal or relic) and its shatter effect.
- Companion animations for the bond cutscene.
- Floor-sign plates and the device button icons.
- The exit pull-up shot to the town.

**Code (no art needed to start):**
- First-join routing in the Lobby, and the cutscene that covers the teleport.
- A Tutorial entry in DungeonData with a fixed room list instead of the generator.
- The sign component.
- The tutorial state on the profile: a DataTemplate field plus a migration step. This touches
  shared hotspots, so coordinate with the lobby branch.
- No-fail revive rules, the scripted relic offer, the empowered mob and the boss tuning.
- Companion spawn gated on the tutorial step.
- The relic fade on exit.
- The funnel steps above.

## Open points

1. **Her name.** She has none yet. The bond cutscene is where she would say it.
2. **The story itself:** why the player falls, what the Spire is, what sealed her. The draft
   above is a placeholder.
3. **Which boss:** the Runegrove boss scaled down, or a tutorial-only boss.
4. **Resume or restart** when a player leaves mid-tutorial.
5. **Starter spell:** which one, and whether it stays after the tutorial.
6. **Existing players:** whether they get the tutorial (probably not; they already have a
   companion) or can replay it from a menu.
