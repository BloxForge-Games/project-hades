# First-join tutorial (design, 2026-12-22)

Status: **design only, nothing built.** Rewritten on 2026-12-22 for the extraction game
(`Docs/Extraction.md`); the 2026-12-12 draft predates it. The full version ships even if it
delays the launch (the user's call, 2026-12-12).

## Decisions

| Topic | Decision |
|---|---|
| Where | A special **Tutorial dungeon in the Dungeons place**: one fixed, hand-built layout (not the generator). It reuses combat, relics, the run bag, the boss intro, the exit portal and the landing. |
| When | A player's **first join** (no tutorial finished on the profile) is sent there from the Lobby. The teleport is hidden behind the opening cutscene. |
| Story | **In-engine cutscenes** (camera moves and staged characters, like the boss intros) for the player's own story, and a **painted-mural Prologue** for the myth of Eternia (proposed 2026-12-22). Every one is skippable. Shots and image prompts: `Docs/Storyboards/Tutorial-Cutscenes.md`. |
| Companion | **Lumi** (named 2026-12-22; the placeholder was Navi). **Freed mid-tutorial**: the first rooms are played alone. |
| Teaching | **Signs**: the device's key or button icon next to 2-3 words ("Dodge", "Attack"). No text walls, no pop-up windows. |
| Bosses | **One empowered mob** mid-way (dodging under pressure) and **a scaled-down Runic Executioner** at the end (the user's pick, 2026-12-22: no new art, and it previews floor 1's boss). |
| What it teaches | Moving, attacking, dodging, spells, relics, **the run bag and its stakes**, **extracting** (and that Descend exists). |

## Lumi's story

When the goddess Eternia vanished, her relics scattered across Etheria and grew the five
elemental dungeons. **Lumi is a spark of Eternia's light that was left behind**, sealed inside a
humming crystal under Runegrove. She remembers nothing, not even her name at first, but she can
feel relics, because every relic is a piece of Eternia.

The long arc: **each Elemental Keystone brings back one of her memories**, and all five lead to
the Realm Gate. Her early lines should be curious and a little lost. She knows things she
can't explain ("I remember this much...").

The tutorial pays off Valencia's line about rocks that hum: Lumi's crystal is one.

## Flow, beat by beat

Target length: about 5 to 7 minutes for a new player, cutscenes included.

1. **Opening cutscene (Lobby, ~15 s, skippable).** Dusk at the edge of Runegrove. The player
   follows a strange humming light between the trees. The ground gives way and they fall into
   the dark. The teleport happens during this, so the loading screen is part of the story rather
   than a wait.
2. **Landing.** The usual floor-start fall into the first room. Alone, no companion.
3. **Room 1: move and attack.** Floor signs "Move" and "Attack". Two or three weak grunts, one
   at a time.
4. **Room 2: dodge.** A "Dodge" sign just before one enemy with a slow, clearly telegraphed
   attack (red warning). Dodging through it is the lesson.
5. **Room 3: the seal (Lumi's cutscene, ~10-15 s).** A humming crystal in the middle of the
   room. Breaking it with attacks (so the lesson repeats) plays the cutscene: the crystal
   shatters, a small light drifts out, looks the player over, and remembers just one thing,
   her name. First line: "...Lumi. I think I'm Lumi." She bonds to the player, and her usual
   barks start from here.
6. **Room 4: spells.** Lumi gives the player their first spell ("I remember this much...").
   That is the in-story reason players have spells. A "Cast" sign; mana and cooldown are
   shown, not explained. The spell stays after the tutorial.
7. **First relic.** A relic machine offering 2-3 relics with VISIBLE effects (lightning, fire,
   extra shots), not quiet stat lines. Lumi: "These are *hers*... I can feel it. They won't
   last once you leave."
8. **The run bag.** A small chest drops a gear piece into the run bag (its stats read "???"
   until it is banked, as usual). Lumi: "If you fall down here, it stays down here." This is the
   first taste of the stakes.
9. **Empowered mob.** A big version of a known enemy, with a slow telegraphed attack and more
   health, to practise dodging under a little pressure.
10. **Boss: the Runic Executioner, scaled down.** The existing intro cutscene, one phase, low
    health and forgiving damage. Its chest drops the player's first real gear piece into the bag.
11. **Extraction.** The Exit Portal opens, and so does the Descend pad, but the pad is sealed
    ("Not yet. We're not ready."). That shows the choice exists without letting the player go
    deeper. The player extracts: the bag **banks** with a clear "Banked!" moment (the "???"
    stats reveal), and the relics visibly fade off them.
12. **Arrival in Hazelwoods (the hub hand-off).** Lumi's guide beam leads them in turn to:
    - Yulgar's booth (equip and upgrade the new gear),
    - Valencia's booth (buy and sell),
    - the quest board,
    - the dungeon pads, for the first real run.

## Rules

- **Can't fail.** If the player goes down, Lumi revives them after a short beat, then warns:
  "I can only do that here. Out there, you get one chance." That teaches the 1-life rule
  without a text box. No run failure and no lost bag in the tutorial.
- **Solo only.** A party invite or a friend joining does not pull the new player out; friends
  join after the tutorial.
- **Once per account,** saved on the profile when finished.
- **Skip:** a "Skip tutorial" option (alts, players who know the genre). Skipping still gives
  Lumi, the starter spell, the starter gear and the boss's gear piece.
- **Existing players** skip it automatically: they already have the companion.
- **Rewards:** the boss's gear piece, plus a small Gold amount so the first Blacksmith visit can
  afford an upgrade.

## Signs

- **On the floor or the back wall, never on a camera-facing wall** (those fade out when they hide
  the player, taking the sign with them, and the camera is top-down).
- Show the right icon for the device (InputPlatformController: keyboard, gamepad, touch), and
  swap live if the player switches device.
- Light up when the player is near; dim once the action has been done.

## Analytics

New onboarding funnel steps before the existing "Queued": tutorial started, Lumi freed, first
relic, first bag item, boss killed, extracted, tutorial finished, skipped. AnalyticsService's
funnel needs a version bump and remap, like the 2026-12-07 one.

## What it needs

**Art and animation (artists):**
- The tutorial map: about 4 rooms plus the boss arena. Runegrove rooms are a good base.
- The opening shot at Runegrove's edge (dusk, the humming light, the fall).
- Lumi's crystal and its shatter effect.
- Lumi's appearance animation for the bond cutscene.
- Floor-sign plates and the device button icons.

**Code (no art needed to start):**
- First-join routing in the Lobby, and the cutscene that covers the teleport.
- A Tutorial entry in DungeonData with a fixed room list instead of the generator.
- The sign component.
- The tutorial state on the profile: a DataTemplate field plus a migration step. These are
  shared hotspots, so coordinate first.
- The no-fail revive, the scripted relic offer and chest, the empowered mob, the scaled-down
  Executioner, and the sealed Descend pad.
- Lumi's spawn gated on the tutorial step; her tutorial lines.
- The "Banked!" moment and the relic fade on extraction.
- The hub hand-off guide (GuideBeamController) through the booths, the board and the pads.
- The funnel steps above.

## Open points

1. **Resume or restart** when a player leaves mid-tutorial (restart is simpler; the tutorial is
   short).
2. **Which starter spell.**
3. **Her look:** a light, a small spirit creature, or a fairy-like figure. It decides her art.
