# Enemy scaling (2026-12-16)

How enemy health and damage are set for every floor ("layer") of every
difficulty, and the gear analysis behind it. Code: `DifficultyData`
(`EXPECTED_PLAYER`, `LAYER_HEALTH`, `LAYER_DAMAGE`, the tiers'
`enemyHealth` / `healthByArchetype` / `enemyDamage`, `FloorMultiplier`).

Internal names are Easy / Normal / Hard; players see Normal / Hard / Nightmare.
The tables below use the player-facing names.

## 1. Why it changed

The 2026-12-15 floor ramp took the old play-tested strengths (Level 1
x1, Level 5 x3, Level 10 x9, Level 20 x15) and stretched them over 30 levels.
The result was lopsided:

| | Levels | Enemy health growth | Player Power growth |
|---|---|---|---|
| Normal (Easy) | 1 to 10 | x9 | x3.4 |
| Hard + Nightmare | 9 to 30 | x2.9 | x2.8 |

Time-to-kill tripled inside the first difficulty and then went flat, and
grunt damage outgrew player health about 2:1 there. Normal floor 3 was a
wall, and Nightmare's floors felt the same as each other.

## 2. What a typical player has at each level

Inputs from the code:

- **Main stat**: `base x (1 + 0.15 x (itemLevel - 1 + upgrades)) x quality x rarity` (computeMainStat).
- **Rarity multipliers**: Common 1.0, Rare 1.1, Epic 1.2, Legendary 1.35, Mythic 1.5.
- **Upgrade caps**: +4 / +5 / +6 / +8 / +10. Maxing one costs about 0.9 / 1.2 / 1.5 / 2.8 / 3.75 runs of income at the item's level (BlacksmithData).
- **Traits**: 0 / 1 / 1 / 2 / 3 lines by rarity, drawn from a pool of 12 stats, so a given line is rarely damage.
- **Health**: 100 base + 5 per level, armor about 42 base for a full set, Health lines, and Defense lines.
- **Weapon base DPS**: about 60 to 76 for non-Mythic weapons (the starter is 60), about 110 to 120 for Mythics.
- **Item level of drops**: from the floor's slice of the tier's range. A player clears the floor tuned for their level, so their best pieces sit about one level behind them.

The assumptions the model makes:

- **Weapon upgrades:** +0 / +1 / +2 / +3 / +3.5 / +4.5 / +5.5 at Levels 1 / 5 / 10 / 15 / 20 / 25 / 30. Gear is replaced every few levels, so upgrades on a single piece stay modest. Armor gets far less, because Gold goes to the weapon first.
- **Rarity:** the equipped multiplier rises from x1.0 to x1.25 as Rares, then Epics, then some Legendaries are kept.
- **Quality:** the best of several rolls sits about 6 to 10% above the seed roll.
- **Traits:** the expected damage lines add +3% / +8% / +15% at Levels 10 / 20 / 30, Health lines +2% / +5% / +10%, and Defense lines +1% / +3% / +6%.
- **Armor:** a new player starts with no armor and fills the set by about Level 6.

Results (`EXPECTED_PLAYER`; the damage and health indexes are relative to Level 1):

| Level | Power | Damage index | Effective health index |
|---|---|---|---|
| 1 | 60 | 1.00 | 1.00 |
| 5 | 121 | 2.04 | 1.71 |
| 10 | 204 | 3.50 | 2.54 |
| 15 | 286 | 5.03 | 3.33 |
| 20 | 374 | 6.73 | 4.19 |
| 25 | 473 | 8.79 | 5.24 |
| 30 | 580 | 11.11 | 6.42 |

Player damage outgrows player health (x11 against x6.4 over 30 levels),
because Item Level, upgrades and rarity all multiply the weapon, while
armor is only part of a player's HP.

## 3. What other games do

The research brief on 2026-12-16 found:

- **Horde and co-op games raise damage, enemy count and attack rate much faster than per-enemy health:**
  - Hades: +20% damage per rank against +15% health.
  - Hades II: +20 / 60 / 100% damage against +10 / 20 / 30% health.
  - Deep Rock Galactic, Hazard 1 to 5: about x5 damage against about x1.7 trash health.
  - Vermintide 2: health x2 / x3 against damage x2 to x10.
- **Tier steps are moderate.** Diablo III Torment adds about +60% health and +45% damage per tier. Dark and Darker adds about +50% / +95% health and +30% / +60% damage.
- **Extra health goes on elites and bosses**, not trash. Deep Rock Galactic elites and Dark and Darker's damage-reduction grades both do this.
- **Don't scale enemies 1:1 with the character.** Diablo IV removed monster levels after "I don't feel stronger" complaints. A fixed curve per tier that gear can outgrow works better.
- **Balance in hits-to-kill**, not raw HP (Obsidian, GDC on The Outer Worlds 2).

## 4. The curve

For each floor, tuned for level L (`RECOMMENDED_BY_FLOOR`):

```
enemy health = damageIndex(L) x LAYER_HEALTH[floor] x skillTreeHealth(L)
               x tier bump (grunt / elite / tank / boss)
enemy damage = 0.75 x healthIndex(L) x LAYER_DAMAGE[floor] x skillTreeDamage(L)
               x tier bump
```

The factors:

- **0.75** is the play-tested Level 1 hit (from 2026-11-01).
- **`LAYER_HEALTH` = 1 / 1.3 / 1.6.** It matches the roughly +30% damage per floor that a run's relics add (4 / 6 / 8 slots, more of them levelled). Per-mob time-to-kill holds through a run, and the floor gets harder through more mobs (5 to 12, then 6 to 14, then 7 to 17 a wave).
- **`LAYER_DAMAGE` = 1 / 1.2 / 1.4.** Deeper floors hit harder.
- **Tier bump at equal gear:**

  | Tier | Grunts | Elites, tanks, minibosses, bosses | Damage |
  |---|---|---|---|
  | Normal | x1 | x1 | x1 |
  | Hard | x1.2 | x1.32 | x1.25 |
  | Nightmare | x1.4 | x1.68 | x1.5 |

  Damage rises faster than grunt health, and the heavies carry the extra health.
- **Skill tree**: `SkillTreeData.MobScale` at the floor's level (before this change it used the middle of the tier's range).

On top of all this, each extra player adds +50% health (unchanged).

Resulting multipliers (verified against the live module in Studio):

| Tier | Floor | Level | Rec. Power | Grunt HP | Heavy / boss HP | Damage | Old HP / damage |
|---|---|---|---|---|---|---|---|
| Normal | 1 | 1 | 60 | x1.00 | x1.00 | x0.75 | x1 / x0.75 |
| Normal | 2 | 5 | 125 | x2.67 | x2.67 | x1.56 | x3 / x2 |
| Normal | 3 | 10 | 200 | x5.68 | x5.68 | x2.74 | x9 / x4 |
| Hard | 1 | 9 | 175 | x3.82 | x4.20 | x2.25 | x7.2 / x3.5 |
| Hard | 2 | 15 | 275 | x8.02 | x8.82 | x3.90 | x11.6 / x4.9 |
| Hard | 3 | 20 | 375 | x13.31 | x14.65 | x5.81 | x15 / x6 |
| Nightmare | 1 | 19 | 350 | x9.15 | x10.97 | x4.75 | x14.3 / x5.8 |
| Nightmare | 2 | 25 | 475 | x16.61 | x19.93 | x7.58 | x17.9 / x7.2 |
| Nightmare | 3 | 30 | 575 | x26.04 | x31.25 | x10.99 | x20.7 / x8.3 |

What a typical player at the tuned level feels, compared with Normal floor 1:

- **Time-to-kill per mob:** about 1.0 on Normal, 1.2 on Hard and 1.4 on Nightmare (grunts). Heavies take a little longer.
- **Hits-to-die:** falls from 1.0 to about 0.45 by Nightmare floor 3. That is about 26 grunt hits at Level 1 and about 11 at the top, in line with the play-tested "about 8 hits on Hard" danger.
- **Unlocking a tier is a step down.** Hard floor 1 (x3.8) is easier than Normal floor 3 (x5.7), and Nightmare floor 1 (x9.2) is easier than Hard floor 3 (x13.3).

## 5. Risks and what to watch in the play-test

- **Relic power is the biggest unknown.** An old Hard play-test at Power about 110 found x6 health "fell too fast" with a full relic build. If late floors melt, raise `LAYER_HEALTH` (try 1 / 1.4 / 1.8) before touching the tiers.
- **Normal floor 3 is much softer than before** (x5.7 against x9). That is deliberate: x9 was the wall. If Normal is too easy, raise its floor 2 and 3 health, not floor 1.
- **Nightmare floor 3 is tougher than before** (x26 against x20.7). Its boss is at x31.
- **Read these analytics:**
  - `FloorSeconds` by floor and difficulty, which should stay level within a tier;
  - `DiedOnFloor`, which should rise with depth and tier;
  - the Power of players who extract against the recommended Power.

  If the typical Power in the data differs from `EXPECTED_PLAYER`, update that table. Both the enemy curve and the recommended Power follow it.
