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

- **Three difficulties:** Easy (Lv 1-5), Normal (5-10), Hard (10-15). Nightmare
  is retired: a profile migration maps its saved progress to Hard, and its
  content (Sword in the Stone, the bosses' Nightmare attack overlays, the
  Mythic gear-chest odds) moves to Hard. Emberforge unlocks at 15, Frostveil
  at 30.
- **Every difficulty is 3 floors.** A floor is 3 combat rooms, 1 event, then
  the floor boss. No miniboss room and no miniboss portal.
- **Bosses:** F1 Runic Executioner, F2 a summoner (stand-in until its art
  lands: the Executioner with a summon phase), F3 the Nine Tailed Beast.
- **Difficulty** sets the level band, mob behaviour (wind-ups, elites, affixes),
  the bosses' attack sets, the event pool and the loot (rarity and the
  difficulty's signature weapons). **Depth** is the risk a player picks.

## The crossroads (after every floor boss)

- The boss room opens the **Exit Portal** and the **Descend pad**. Each player
  chooses alone: walk into the portal (or press Extract) to bank everything and
  leave; stand on the pad (or press Descend) to go down.
- A 60 s timer. When it ends, anyone alive who chose nothing **extracts** (the
  safe default). The descenders go down; the dungeon rescales to them.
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

- The cap grows by floor: **4 / 5 / 6**, the same on every difficulty.
- **Relics cannot be dropped.** At the cap an offer still shows, but taking it
  needs a free slot first.
- **Shrine of Unbinding** (new event): remove one relic, paid in Max HP or Max
  Mana.
- No tree lock or tree weighting.

## Loot

- Gear per player from each floor boss chest: **1 / 2 / 3** (F1 / F2 / F3), the
  rarity floor rising each floor. The 0.25% mob drop stays.
- Each difficulty has signature weapons that only drop there; the Mythics drop
  only on Hard F3.
- Chest Gold and Crystals stay back-loaded across the floors (FLOOR_SHARES).

## HUD and lobby

- In the run: a floor tracker (Floor 1 / 3), an AT RISK widget (bag items, run
  Gold, run Crystals), a floor title card on landing, per-floor lighting.
- Lobby: the risk line on the difficulty cards, a one-time explainer, a Play
  Again button that re-queues the last run.

## Phase 3

- First-clear rewards per difficulty and depth.
- Leaderboards: a lobby window (OrderedDataStore, keyed by UserId): F3
  extractions per difficulty, plus the player's own best.
- Analytics: the share descending past F1 and F2, deaths per floor, retention
  of deep vs early extractors.
