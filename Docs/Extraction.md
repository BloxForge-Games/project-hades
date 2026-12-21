# Extraction (2026-12-14)

**Status:** approved and in progress on `feature/lobbybranch`. Built in 3 phases,
a commit after each, the PRs at the end.

## Why

The run used to pay out whatever happened. Extraction makes depth a choice:
after every floor boss each player cashes out or goes deeper, and a death loses
everything found in the run. It sets the game apart from dungeon games whose
runs always pay, and gives the hardcore and older audience a real stake. Most
of the machinery already existed and had been shelved (multi-floor runs, the
descend pad, per-floor mob pools, the run bag and its spill on death).

## The run

- **Three difficulties in 10-level bands (2026-12-15, the user's call):**
  Easy (Lv 1-10), Normal (10-20), Hard (20-30); the level cap is 30 (20
  before) on a +15 EXP step (+30). **Hard is the main difficulty**: about
  half the EXP to the cap (Easy ~16%, Normal ~34%). **Players see them as
  Normal / Hard / Nightmare** (DifficultyData.DisplayName, 2026-12-15); the
  ids stay Easy / Normal / Hard, which key saved data and leaderboards.
  Difficulties differ in enemy stats, boss moves and loot, not in build
  size. It has the bosses'
  harder attacks, the Spirit Orb's 7-stud zones, the Mythics and the gear
  chest's Mythic gate. Nightmare was retired on 2026-12-14 (Migrations v14
  mapped saved Nightmare progress to Hard); it came back for a day on
  2026-12-15 and was removed again. Emberforge unlocks at 30, Frostveil at 45 (placeholder spacing; 15 / 30
  before).
- **3 floors on every difficulty, each tuned for a higher level
  (2026-12-15, the user's call, after the genre survey in
  `reports/Difficulty and floor structure.md`; Easy 1 / Normal 2 / Hard 3
  floors was tried before and after).** Floors are depth, difficulty is
  intensity. A floor is 3 combat rooms, 1 event, then the floor boss.
  - **Levels per floor** (RECOMMENDED_BY_FLOOR): Easy 1 / 5 / 10, Normal
    9 / 15 / 20, Hard 19 / 25 / 30. Recommended Power is the TYPICAL
    player's at that level (2026-12-16): 60 / 125 / 200, 175 / 275 / 375,
    350 / 475 / 575 (100 -> 675 before, which assumed no upgrades or
    rarity and sat over the starter's 60 at Level 1). A new difficulty's
    floor 1 sits a level below the last one's floor 3: unlocking is a step
    down in danger and up in loot.
  - **The enemy curve (2026-12-16, `Docs/EnemyScaling.md`)** replaced the
    hand-set floor ramp, which grew enemy health x9 across Easy and only
    x2.9 across Normal and Hard. Enemies now match what a typical player
    of the floor's level hits for and soaks (EXPECTED_PLAYER), times a
    floor bump (health x1 / x1.3 / x1.6 for the relics a run gains, damage
    x1 / x1.2 / x1.4) and a tier bump at equal gear (grunts x1 / x1.2 /
    x1.4, elites, tanks and bosses x1 / x1.32 / x1.68, damage x1 / x1.25 /
    x1.5). Grunt health / damage by floor: Easy x1 / x0.75, x2.7 / x1.6,
    x5.7 / x2.7; Normal x3.8 / x2.3, x8 / x3.9, x13.3 / x5.8; Hard
    x9.2 / x4.8, x16.6 / x7.6, x26 / x11. Time-to-kill stays near flat;
    danger rises through hits and the mob count. The skill tree's share
    rides in the curve at the floor's level (the tier's middle before).
  - **Relic slots and the Run Bag grow with every floor beaten:** 4 / 6 / 8
    on floors 1 / 2 / 3, every difficulty (2026-12-15). A bag piece shows
    its level, quality stars (percent hidden) and traits; its Damage /
    Health reads "???" until banked, as the old run inventory did.
  - **The tier sets the loot ceiling:** gear rarity
    rises less by floor, so a tier's floor 3 drops no better than the next
    tier's floor 1; gear Item Level rolls in the
    floor's slice of the tier's range (Easy floor 1: Lv 1-4).
  - **The lobby card** shows one level range and Power per difficulty and
    the floor count; the boss room's pad reads "Descend to Next Floor".
  - **Unlocks:** a difficulty opens at its Level OR after a full clear of
    the one below (dungeonProgress.getPlayableRank; both were needed
    before). The leader's unlocks count for the whole party.
  - **Teaching:** until a player's first extraction, the Spirit Companion
    explains extract against descend when the Exit Portal's prompt shows.
  - **Play-test data:** FloorSeconds (time per floor and outcome),
    Extracted, Descended and DiedOnFloor by floor and difficulty.
- **Bosses:** F1 Runic Executioner, F2 the **Runic Puppeteer** (2026-12-16,
  on the Executioner's rig recoloured until his art lands), F3 the Nine
  Tailed Beast. The Puppeteer (reworked 2026-12-20) is a ranged summoner
  who backs off between moves: Senbon Storm (a cone welded to him, 5 / 6 /
  7 volleys as he turns), Hidden Blade (up close), Summon (floor mobs out
  of red rune signs, up to 15 alive), Chakra Pulse (waves of rings out from
  him) and Puppet Clones (copies that fire the Senbon Storm with him; one
  hit pops one). His gimmick, **Puppet Theater**: at 66% and 33% health he
  goes immune at the arena's centre and 2-5 puppets (one more than the
  party) drop in on red chains; kill them all to make him hittable again.
  Test any boss with `/fightboss executioner | puppeteer | ninetails`.
- **Difficulty** sets the level band, mob behaviour (wind-ups, elites, affixes),
  the bosses' attack sets, the event pool and the loot (rarity and the
  difficulty's signature weapons). **Depth** is the risk a player picks.

## The crossroads (after every floor boss)

- The boss room's buried **Exit Portal rises** out of the floor and the
  **Descend pad** appears. No panel (removed 2026-12-14). Each player chooses
  alone: use the portal's Extract prompt to bank everything and leave; stand on
  the pad to go down.
- The countdown shows the next floor's recommended Level ("Recommended
  Lv 5"; the player's own is not shown), coloured by the player's level:
  green at or over it, orange up to 2 levels under, red further under
  (2026-12-20, the user's call), so nobody descends blind. The only way
  out stays the floor boss's portal; a mid-floor escape and a secure bag
  slot were offered and not taken.
- A 60 s timer (3 s once everyone still here is on the pad). When it ends,
  everyone alive who has not extracted **goes down with the party** (changed
  2026-12-14; undecided extracted before). The dungeon rescales to them.
- The final floor has only the Exit Portal (RUN COMPLETE).

## Stakes

- **Extract:** the run bag, the run's Gold and Crystals, and (Hard F3 only) the
  Keystone bank.
- **Death or disconnect:** the bag spills as public drops (teammates may carry
  it), the run's Gold, Crystals and Keystone are lost. Kept: equipped gear,
  EXP, quest and mastery progress, relic unlocks.
- **Paid revive:** 399 R$, once per run, in the downed window only.
- **Fully dead:** a DEFEATED summary with the loss recap, then Return to Lobby
  or Spectate (Return to Lobby stays on the spectate screen).

## Relics

- The cap is **6** from the start, on every floor and difficulty, and the run
  bag holds **6** the same way: no locked slots (2026-12-14; both grew
  4 / 5 / 6 by floor earlier that day). The tray is a 2 x 3 grid.
- **Relics cannot be dropped.** At the cap an offer still shows, but taking it
  needs a free slot first.
- **Shrine of Unbinding** (new event): remove one relic, paid in Max HP or Max
  Mana.
- No tree lock or tree weighting.

## Loot

- Gear per player from each floor boss chest: **1 / 2 / 3** (F1 / F2 / F3), and
  at least 2 from a run's last floor, the rarity
  floor rising each floor. The 0.25% mob drop stays.
- Each difficulty has signature weapons that only drop there; the Mythics drop
  only on Hard F3.
- Chest Gold and Crystals stay back-loaded across the floors (FLOOR_SHARES).

## HUD and lobby

- In the run: a floor title card on landing (fades in and out near the top), per-floor
  lighting. No floor tracker or AT RISK widget (removed 2026-12-14).
- Lobby: the risk line on the difficulty cards, a one-time explainer, a Play
  Again button that re-queues the last run.

## Phase 3

- First-clear rewards per difficulty and depth (one purse per floor of the
  difficulty; the last floor's pays Crystals and grants the title).
- Leaderboards: a lobby window (OrderedDataStore, keyed by UserId): full-run
  extractions (from the difficulty's last floor) per difficulty, plus the
  player's own best.
- Analytics: the share descending past F1 and F2, deaths per floor, retention
  of deep vs early extractors.
