# Project Hades: Game Design (condensed)

Condensed from the full GDD as of 2026-09-25, redirected on 2026-10-31. This is the **design
target**, not a description of the code. Where the code differs, the code is behind the design
unless a decision below says otherwise. For how the code is built, read `REFACTOR-2026-09.md` and
`bfg-core/Docs/Architecture.md`.

Isometric top-down **action RPG dungeon crawler with a run loop**, for roughly ages 9 to 18+.
Progression like Dungeon Quest and Minecraft Dungeons: permanent gear is the game, a run is the
content loop, and relics are the per-run spice. Combat feel from Hades. Players climb the Arcane
Spire, a living celestial megastructure, one **Realm** at a time.

**Design freeze (2026-10-31).** The decisions in this document are frozen for 30 days after the
first external play-test. Exceptions: bugs, and problems the test shows. New systems wait.

## Three systems, three roles

| System | Lifetime | Role |
|---|---|---|
| Gear | Permanent | All of the player's numbers: damage, health, later secondary stats. The chase. |
| Arcane | Permanent | Collectible active spells, 2 equipped, ranked by duplicates. The burst. |
| Relics | One run | Visible effects that change how a run plays. Never a stat. |

Robux can speed up progress: Gold and Crystal packs, the Epic-or-better spell chest, race spins, boosts (Gold, Crystals, EXP, Luck) and Gear Chest refreshes all touch power, directly or through upgrades. Robux never buys a relic or anything inside a run. (2026-12-13; until then this line read "Nothing the player buys with Robux changes a combat number", which the store had outgrown.)

## Power and Level

Two numbers, two jobs, shown together ("Lv 14 · Power 820").

| | Level | Power |
|---|---|---|
| What it is | Account XP, earned mostly from quests and the daily login | Strength of what is equipped right now |
| Measures | How much you have played | How hard you hit |
| Gates | Unlocks only: relic slots, Mastery, dungeon tiers, Arcane slots, the gear level you can equip | Nothing hard. The tier-select warning only |
| Changes when | A run ends | You equip, upgrade or swap anything |

- **Power = the equipped weapon's damage per second at its type's base cadence** (the higher of
  melee and ranged). A 50-damage sword at 1.2 swings a second is 60; a 20-damage gun at 4 shots a
  second is 80. Spell rank is not in the number.
- Tier select shows a recommended Power per difficulty with a warning below it, never a lock.
- **Level never multiplies damage.** Power never unlocks anything.
- **EXP from coming back and from playing (2026-12-13).** The 5 daily and 3 weekly quests and the
  daily login reward (a fifth of a level every day, on all seven days of the streak) plus runs;
  from level 5 a run pays three quarters of its EXP (a fifth from 2026-12-12; below 5 it pays in
  full, so a first session still reaches Normal). One quest unit is 20% of a level (15% for a day,
  25% before). The level curve is 100 + 30 per level (7,030 EXP to level 20; +60 before). At 3 runs
  a day with the quests done, level 15 (Nightmare) lands on about day 4 and level 20 on day 5
  (1 run a day: day 11; 6 runs a day: day 3). It was day 11 at 3 runs a day on 2026-12-12. Mastery's EXP rewards are cut with run EXP. Kill EXP is no longer rounded
  per kill, so Hard grunts pay their 1.5x (they paid 2 before, Hard earning ~93% of Nightmare).

## Realms and dungeons

- Each Realm has **5 standalone dungeons**, one per element: **Earth, Blaze, Ice, Poison, Storm**.
  Dungeons have their own names, not the element's.
- Realm 1 (names updated 2026-09-25; these supersede the full GDD's):

| Dungeon | Element | Place id |
|---|---|---|
| Realm 1 Hub (Lobby) | none | 104900904749892 |
| Runegrove Forest | Earth | 139780156059811 |
| Emberforge Mines | Blaze | 116703877182196 |
| Frostveil Castle | Ice | 91639163066308 |
| Blightroot Swamp | Poison | 111154414672179 |
| Stormcrest Mountains | Storm | 73538227657906 |

- Every dungeon is its own place running the same Dungeons codebase.
- Each dungeon is **independently queueable** from the Hub's Keystone Portal.
- Difficulties per dungeon, unlocked in order and tracked per dungeon:
  **Easy, Normal, Hard, Nightmare.** (Ascension was cut on 2026-10-30.) Easy is the tutorial,
  Normal is moderate, Hard and Nightmare are meant to kill under-geared players. Nightmare stays
  in; the Power warning is its gate.
  - Clearing **Hard** grants that dungeon's permanent **Keystone**.
- **Keystone Trial:** owning all 5 Keystones unlocks it. All five dungeons chained into one
  continuous run with the relic build carried across. Failure resets the Trial; success completes
  the Realm and opens the **Realm Gate** to the next Realm.

## A normal run

Enter one dungeon, procedural encounters, pick relics, boss, loot, return to Hub. The relic build
resets afterwards. **2 / 3 / 4 / 4 gear pieces** a run on Easy / Normal / Hard / Nightmare (2026-12-13; 2 / 2 / 3 / 3 the day before), plus a 0.25% chance per mob.

- **Easy 1 / Normal 2 / Hard 3 floors (2026-12-23, the user's call: the bosses are shown gradually,
  one new floor and boss with each difficulty; Docs/Extraction.md)**, each floor tuned for a higher level:
  Easy levels 1-5 (floor 1 at Lv 1), Normal 5-15 (Lv 5 / 10), Hard 15-30 (Lv 15 / 22 / 30), level cap 30,
  shown as **Easy / Normal / Hard** again (Normal / Hard / Nightmare from 2026-12-15). Hard is the main
  difficulty. A difficulty opens at its **level only** (Normal 5, Hard 15; its level or a full clear of the
  one below from 2026-12-15). Chest Gold and Crystals pay more per floor on harder difficulties (run totals
  about x1 / x2.4 / x4.3, Hard's unchanged). On the last floor of an Easy or Normal run the boss room's gate
  stays chained, with an "Inspect" prompt and a short line on why; on Hard's floor 3, the dungeon's deepest,
  there is no gate, only the exit portal. (Three floors on every difficulty from 2026-12-15 to 12-23, Levels
  1-10 / 10-20 / 20-30.) Relic slots and Run Bag 4 / 6 / 8 by floor; enemy health and damage follow the typical
  player's gear at each floor's level, plus a floor and a tier bump, damage rising faster than health
  (2026-12-16, Docs/EnemyScaling.md); Nightmare removed. 3 combat rooms, 1 event and a
  floor boss each; before the last floor no portal rises and the Descend pad is the way down, with no extracting (2026-12-25, the user's call: the run just keeps going; a player extracted or descended at a portal there before), and only the last floor's portal leaves with the loot (the Descend countdown showed the next floor's
  recommended Level, "Recommended Lv 5+", from 2026-12-20 until 2026-12-25, when it was removed: the user's call). The Blessing Shrine at the start of layers 2 and 3 offers three gifts, one per player per floor: Pray (heal), Wish (Coins) or Meditate (Arcane Crystals: 20% / 30% / 40% of the tier's chest Crystals by layer; since 2026-12-25). (Below is the
  one-floor history.) A run was **one floor on every tier** (several floors made runs too long). Combat rooms by
  tier: Easy 3, Normal 4, Hard 5, Nightmare 5, with the miniboss after the middle one and the
  boss last. Every combat room rolls **two or three waves** (2026-11-19; two before, three past the
  miniboss on Nightmare only), and **its mob total is the two-wave amount either way**, split
  over the waves it rolled (**44 / 68 / 92 / 92 mobs solo since 2026-11-19**, Nightmare was 116; +35% for hordes: the ladder is 5 / 7 / 10 / 12 a wave of a two-wave room and +3 a wave per extra player; 32 / 50 / 68 / 86 before). **Up to 10 / 15 / 20 / 25 are alive at once for 1 to 4 players** (8 to 14 earlier on 2026-11-19, 6 to 9 before). One event sits on a random door before the boss, **never the first door** (2026-11-19: a run opens on a fight), and a
  second rolls at 50% on another door, never back to back (for example C E C M E C B).
- **Event rooms lead the player (2026-11-19).** The hub's guide path (golden wisps) runs from the
  player to the event, and to the exit gate once that player is done with it or the door has
  opened. The Spirit Companion says what the room is and what to do in it on the way in, and
  points at the door afterwards. The door's timer is **30 s** from the first player walking in
  (25 before). **Combat rooms nudge with the same path:** it appears only for a player who has
  left their next step untouched for **10 s**. That step is their vending machine after a clear
  then the exit gate 10 s after they opened it; a doorway
  inside a Combat room once that half's mobs are dead; and any open gate. No guide path, here
  or in the hub, shows while the player is within 7 studs of what it points at. The path reads
  only the map as ground (spell effects, mobs and drops neither lift nor block it), and a wisp
  flies at one steady speed, the first 60 studs of a longer path.
- **Melee feel (2026-11-19):** a swing lunges 2 studs (4 before) and knocks a regular mob back
  2.5 / 3 / 4 studs for Daggers / Sword / Greatsword (1.5 / 2 / 2.5 before), so a hit moves the
  mob further than the swing moves the player. An arrow pushes 1.5 studs (none before). A mob's health bar flashes white on every hit and
  the health just lost drains away as a pale strip.
- **Reward feel (2026-11-19):** coins and crystals tick when they reach the player, each tick a
  step higher up a scale while pickups keep coming (it resets after 1 s without one), and drops
  taken together stream in one after another. A coin, Arcane Crystal or Health / Mana orb flying
  into the player draws a thin, bright, tapering streak in its own colour (2026-12-08). **Clearing a combat room pulls every coin and
  crystal on the floor to each player from any distance** (orbs stay where they fell). A player's
  own weapon takedown gives their camera a small jolt, a bigger one for an Elite, Miniboss or Boss.
- **Going down (2026-11-20):** a player out of lives ragdolls and is knocked a little way from
  whatever killed them (no death animation), and lies there as a ragdoll for the revive window.
  The screen reads **Game Over** ("Eternal Damnation" until 2026-12-08), and its bar counts the
  revive window down from 20 s (15 s before).
  The paid revive stands them up where they lie. There is no teammate revive.
  **A held revive prompt (2026-12-10):** a game cannot close a purchase prompt, so while a
  player's revive prompt is open (and, once bought, until the purchase lands) their bar waits at
  zero and the death, the wipe, the results screen and the teleport wait with it, up to 60 s;
  closing the prompt unbought ends the wait at once.
- **Revive landing (2026-12-08).** After the revive's heal pulse and burst the player steers a
  green 12-stud landing circle with WASD or the thumbstick for up to 4 s, then falls in on it; a
  click, tap or gamepad A drops them at once. It goes anywhere there is floor (no room bounds); only its start is
  fixed. The circle is an enemy hitbox circle drawn green, its faint base and outline with no
  countdown fill, gliding after the input, and flashes white at the impact; the body is hidden for everyone until the drop. The
  landing deals 90 × the gear factor (Power over the starter's, about three starter sword hits)
  to everything in the circle, slides mobs out of it twice as far as the player's melee weapon
  pushes (minibosses and bosses take the damage only) and breaks breakables. The aim starts
  where they fell, in that room, unless they were fully dead and a living teammate has reached a
  later room: then it starts at the centre of the party's newest room. The camera stays at its
  usual height over the circle. The fall (the floor-start drop exactly, its animation and effects,
  at the same speed; the animation's still opening hold plays out during the aim) starts the
  moment the aim ends, onto the circle, which stays until the impact; the controls come
  back 0.5 s after the drop's usual end. The circle's edge is dark green; at the impact it flashes white and fades, as a mob's hit does. Mobs may target the player
  from the impact, and the player is invulnerable for 3 s from it.
- **No minimap in dungeons** (off again 2026-11-19; the hub keeps its baked map).
- **One fixed camera view (2026-12-12).** Players can no longer turn the camera (Q / E and the
  mobile swipe are gone); everyone shares the default corner, the camera on the +X / +Z side.
  Walls stay full height and fade when they hide the player (camera-facing wall cutting was
  tried on 2026-12-13 and reverted).
- **Economy per run** (solo, Runegrove): kill EXP is scaled so a run pays what it always did
  (grunt EXP x 1.98 / 2.56 / 2.84 / 2.25 since the 2026-11-19 mob count; 2.72 / 3.48 / 3.84 / 3.03 before). **A run pays 157 / 325 / 640 / 1274 coins** (150 / 300 /
  600 / 1200 from 2026-11-02 until the 2026-11-04 gear cut): the reward chests 82 / 175 / 340 / 674
  (40% miniboss chest / 60% boss chest), grunt
  drops 50 / 100 / 200 / 400 and the treasure chests 25 / 50 / 100 / 200. Breaking every pot adds
  up to +20% of that on top. **Crystals are 50 / 100 / 150 / 200** from the two chests, and
  breaking every crystal vein adds up to +20% on top. Prices did not move with the raise: the
  Blacksmith, gear chests, quests and treasure chests stay anchored on the old take below
  (125 / 250 / 500 / 1000, coins 52 / 125 / 270 / 589 plus gear sales); **gear drops only from the
  miniboss (1) and the boss chest (1 / 2 / 3 / 4), 2 / 3 / 4 / 5 pieces a run** (2026-11-04: treasure
  chests, the Coffin and corrupted grunts no longer drop gear, and the reward chests' coins rose
  7 / 25 / 40 / 74 to cover the lost sales; 2026-11-14 play-test lever: a treasure chest pays one
  piece 10% of the time per player, about +0.15 to +0.3 pieces a run, which the Gold ladder below
  does not count); expected gear sales are 73 / 125 / 230 / 411 Gold, so a run's
  Gold take is 125 / 250 / 500 / 1000 and Blacksmith prices follow (Gold halved and Crystals
  doubled on 2026-11-01, then the take set to that clean ladder after the first play-test;
  prices are shares of the take, so they move with it).
  **2026-12-12, gear much harder to get:** the boss chest drops 1 / 1 / 2 / 2, so **a run is
  2 / 2 / 3 / 3 pieces**, and the drop odds are rarer (table under Gear). Expected sales fell to
  68 / 72 / 132 / 195 and the reward chests' coins rose to 87 / 228 / 438 / 890 to cover them, so
  a run pays **162 / 378 / 738 / 1,490 coins** and the take behind the gear chests, quests and
  treasure chests is still 125 / 250 / 500 / 1,000. **The Blacksmith no longer uses that take:**
  its prices (and, until 2026-12-21, trait rerolls) are built on what a run really pays, coins plus sales,
  ~230 / 450 / 870 / 1,685, so every upgrade costs the runs the design names (it was ~45% fewer
  since the 2026-11-02 raise).
  **2026-12-13:** the miniboss + boss chests drop **1+1 / 1+2 / 2+2 / 2+2, so a run is 2 / 3 / 4 / 4
  pieces**, and **any mob has a 0.25% chance to drop a piece** for each player who helped kill it
  (tier rarity odds; about +0.1 / 0.17 / 0.23 / 0.23 pieces a solo run, not counted in the Gold
  ladder). Expected sales rose to 68 / 108 / 176 / 260 and the chest coins fell to 87 / 192 / 394 /
  825 to match, so a run pays 162 / 342 / 694 / 1,425 coins and the real take (coins plus sales)
  is unchanged.
- **Trading** (2026-11-02, hub only; Shared/Data/TradeData, Lobby TradeService): the Trading
  tab lists the server's players; a request (20 s) opens a trade window for both, the bag on the
  left and both offers on the right. Up to 6 weapons or armour pieces a side (never spells,
  equipped or favourited gear), plus Gold and Arcane Crystals; 5% of all Gold and Crystals sent is lost to a trading fee, taken from what the receiver gets (send 100, receive 95), so passing currency back and forth drains it.
  Level 10+ only. Any offer change clears both Ready marks; both Ready unlocks Confirm after 3 s;
  both Confirmed swaps everything in one server step that re-checks both bags, wallets and bag
  space first, or cancels and moves nothing. Bags, the forge, Valencia and the queue are locked
  mid-trade; a player leaving, cancelling or idling 5 minutes ends it. Both profiles log the trade
  (TradeLog) under one id.
- **Gold sinks:** Blacksmith upgrades (0.9375 of a run for a Common up to 3.75 runs for a Legendary, +25% then +50% on 2026-11-02;
  50% of it back on a sale) and **Valencia's gear chests** (2026-11-02; Shared/Data/GearChestData).
  One chest per dungeon, the Arcane chests' window and roulette with gear in them: one piece of
  that dungeon's gear, rolled like a drop, at the tier the player has cleared there ("Power 300
  Chest (Lvl 10-15)"), for half that tier's run Gold (Easy a flat 100, since half a run sold back for more). The odds are exactly the dungeon's own drops at that tier (the drop weights table under Gear, rarer since 2026-12-12). The Luck line raises everything above Rare. Since 2026-11-02 the Gold chest rolls the dungeon's own drop odds at its tier (above), capped at 3 Gold rolls per player, all back half an hour after the last one is used (offline too); "Refresh!" refills them for 25 Robux. No pity since 2026-12-13 (it guaranteed a Legendary or better every 10th open, which undid the rarer drops). A run still pays
  2 or 3 pieces plus its Gold, so running stays the way to gear up. The Imbue, gear-line rerolls and
  Artix's hourly shelves all left the same day.
- **The event pool opens by tier:** Easy has the Healing Fountain, the Forge and the **Greater Shrine**
  (an event room since 2026-11-13: one free Greater Blessing per player) and the **Mimic Vault**
  (2026-11-13: three shared chests, any player opens any; two burst 5% of the run's coins and of its
  chest crystals for every living player, one is a **mimic**, a punishment that pays nothing: a
  corrupted pack of 4 + 1 per player, and the door stays shut until it is dead. The vault seals,
  unopened chests going dead, once anyone steps past its exit) and the **Wheel of Fortune**
  (2026-11-13; **one spin for the whole party since 2026-11-19, like the Coffin: whoever talks to
  the clown first spins and every living player takes the result**; WheelOfFortuneData: seven slices, about 16% of the weight bad:
  Gold 5% of run coins, Crystals 10%, Heal 50%, a relic hand, a JACKPOT Epic+ hand with 15%
  coins, and the bad -25% HP, Lose Relic (one random non-Cursed relic) and Ambush (a corrupted
  pack of 3 + 1 per player, door held)) and the **Memory Shrine** (2026-11-13; MemoryShrineService,
  Slay the Spire's Match and Keep: each player plays their own board once, 6 pairs (4 relics, Gold
  for 8% of the run's coins, and one Cursed relic), every face shown for 2.5 s, then 3 misses
  allowed; a found pair is kept at once, the Cursed pair included). **The Memory Shrine is out of the pool** (2026-11-18: its code stays,
  no tier rolls it; the Wheel of Fortune left with it and came back 2026-11-19). **Mimics are
  removed from the game (2026-11-19):** the Mimic Vault's code is deleted and a treasure chest
  never turns on the party. Normal and Hard
  add the Coffin, the Cursed Shrine and the **Merchant Shop**; Nightmare adds the Sword in the Stone.
  The Merchant (2026-11-13) sells 5 relics for **Max HP or Max Mana for the rest of the run**
  (each stand rolls one, HP 70% / Mana 30%): Rare 15%, Epic 20%, Legendary 25%, never past 75%
  of either paid in total. He is **the Soul Broker**, a necromancer, and buys nothing: relics are
  never sold, only dropped (anyone may pick a drop up, under the relic cap).
- The exit portal rises after the boss. Chest rewards all land on that one floor.
- **Relic picks** come from the vending machines and the Cursed Shrine; the pick count and a
  Legendary pity are open tuning after the first test.
- **Relic cap: 4 / 6 / 8** distinct relics on floors 1 / 2 / 3, every difficulty (2026-12-15; 6 on every floor and tier
  from 2026-12-14; 4 / 5 / 6 by floor earlier that day; 5 / 6 / 7 / 8 on Easy / Normal / Hard / Nightmare from 2026-12-04; 4 / 5 / 6 / 7 from 2026-11-24, none from 2026-11-12). The machines (one per cleared combat room; the free starter machine on landing was removed 2026-12-14, so a run starts with no relic) deal 4 / 5 / 6 / 6, so
  every tier has a spare slot for an event's relic, and Nightmare two. At the cap every relic source refuses (vending machine, Cursed
  Shrine, Sword in the Stone, a relic card, a floor pickup) with "Reached Maximum Relics!" and costs
  nothing; the player drops a relic from the tray to make room. A relic dropped from the tray can be
  picked up by anyone under the same cap (the 3-per-run Blessing limit is gone).
- **Run Bag (2026-12-08; gear banked at pickup from 2026-10-31).** Gear picked up in a run rides
  the Run Bag, 4 / 6 / 8 pieces on floors 1 / 2 / 3, like the relic cap (2026-12-15; 6 on every floor and tier
  from 2026-12-14; 4 / 5 / 6 by floor earlier that day, by tier 5 / 6 / 7 / 8 before; the Bag tab is a 2 x 3 grid); past that a pickup is refused
  ("Run bag full!") and the drop stays on the floor. The bag banks into the inventory only on the walk-out through the exit
  portal (or a leave or death after the clear); its gear cannot be equipped meanwhile. It is the
  Bag tab of the C relic tray (Relics | Bag), where a piece can be dropped. A relic or gear piece
  that comes in unseen puts a "!" on the C button and on its tab.
- **Death, wipe or leaving before the clear ends the run.** Lives: 1 on every tier. When the
  revive bar runs out (fully dead) the whole Run Bag spills round the body as public drops,
  Minecraft-style: a teammate can carry them out (into their own bag) or the player after a
  paid revive. A downed player keeps the bag; a leaver spills it where they stood. The run's Gold
  and Arcane Crystals still bank in full on every path. Gems no longer drop (no sink without the Merchant); grunts
  drop Gold in their place, which stays until the next combat room like Gems did. The dungeon HUD
  (bottom right) shows only this run's Gold and Crystals since 2026-12-14 (banked plus the run's gains before).

## Statuses

Five enemy statuses, one per tree, plus the player's Shield. Weapon enchantments open them (a
15 / 20 / 25% chance per hit by tier, from the weapon that carries the enchantment, +10% per
relic of that status's tree up to 50%) and each tree's relics apply
their own. Same status refreshes duration, different statuses coexist. Burn and Poison stack per
player (two players each keep their own tick on one enemy); within one player nothing stacks
except Death Venom.

| Status | Effect | Notes |
|---|---|---|
| Burn | 25% of Power per second for 5s | DoT. Black Flame (Flame Ronin Katana) doubles it. |
| Chill | 30% slow for 5s | Control. |
| Poison | 15% of Power per second for 5s, target deals 10% less | DoT plus Weaken (10% on 2026-10-31, 15% since 2026-11-01). Death Venom (Skeletal Scythe) stacks to 3. |
| Shock | +10% damage taken for 5s | **The only damage-increasing status.** Coil Shocked (Coil Gun) is +10% (+20% until 2026-12-22), plus +20% Crit Chance for the Coil Gun's owner against it. Vulnerability total capped at +30%. |
| Fractured | The enemy shatters on death: 50% chance (40% until 2026-11-28) to drop a Health or Mana Orb | Earth's status (2026-11-01), shown with the Stonebound aura rig on the enemy. Health or Mana on a coin flip. No tick, no slow. |
| Shield | Shield worth x% of max health | On the player. Blocks damage before health. |

- **DoTs scale off Power, never off the hit that applied them**, so a gun, a sword and a spell set
  the same Burn and a bigger weapon means a bigger Burn. Bosses take the same Burn as grunts.
  The Corrosion enchantment multiplies every tick (+6 / 12 / 18% Status Damage per weapon by tier).
- Every status lasts 5s; a reapply refreshes the timer. Melted (Burning + Poisoned) makes DoTs
  tick twice as fast. Petrified (Medusa, shelved) is a stun on the same 5s.
  Neither increases damage taken.
- **Crit** is 5% base (10% for a day from 2026-11-01, back to 5% on 2026-11-02), 1.75x damage. The Critical Hit Chance gear line
  rolls 3 to 7 points per piece (25 at most from lines) and Stormcharged adds 10 per weapon. Every
  tree has a guaranteed crit somewhere (the Bo Staff's rhythm, the Katana's dodge, the Horn's
  strike on crits), so the Critical Damage line is worth chasing.

## Relics

**Relic text is short everywhere (2026-11-19).** The card, the tray and the codex show one short
line with no percentages, damage figures or durations ("Every 3rd Melee swing fires a Flame Wave
that Burns."); play-testers found the full lines too long. The numbers are kept beside each relic
in RelicData as `detail` (the old full line, not shown) and `runtimeDetailCallback`, and the
tables below still list the full effect.

**Relic slots.** The tray is a grid two boxes across and four down (2026-12-04; one column of seven
from 2026-11-24), filled across row by row, in a panel fitted to it; the ones past the run's
cap wear a padlock. Each filled box wears its element tree's emblem.

**72 live relics since 2026-12-25** (24 Common, 21 Rare, 14 Epic, 6 Legendary, 7 Cursed; Gravity Coil went Common to Rare on 2026-12-26): nine per
element tree (3 Common, 3 Rare, 2 Epic, 1 Legendary), 20 Balance and 7 Cursed (Fluffy Unicorn was
retired the same day: the skill tree's Giant Slayer node does its job). 55 of them are the
effect relics below; 18 are the QUIET relics (their own section, after the Cursed table). The
history of the count: five per element (Blaze, Frost, Venom, Storm, Earth: 2 Rare, 2 Epic,
1 Legendary), 18 Balance (12 Rare, 5 Epic, 1 Legendary) and 7 Cursed (46 and 14 until the four plain
stat Rares came back, 2026-11-30). Everything else in
`RelicData` is `retired`: shelved, never rolled, sold, forged or audited, its code dormant, kept
for a later rotation. Duos are shelved too until the pool is tested.

**Rules**

- A relic is never a percentage on the player. No +% damage, crit, speed, mana or reduction.
  The exceptions are Cursed relics (a big number with a cost), the two Balance utility coils and,
  since 2026-11-30, four plain Balance stat Rares (Cheezburger, Linked Sword, Silver Ninja Star,
  Wizard Orb).
- **Quiet relics (2026-12-25) are the one family of plain numbers**, and each is CONDITIONAL: it
  multiplies or conditions something the build already does (a status on the enemy, a Shield, a
  Critical Hit, a distance) and never adds flat points. No model, projectile or effect of its own.
- **Triggered relics scale off the hit** that fired them (Flame Wave 75% of the swing, Volleyball
  250% of the shot). **Passive relics and DoTs scale off Power.** Each damage relic is budgeted
  at about +20% of gear DPS.
- **NC / C.** Four relics per tree are **NC** (no condition). One is **C**, offered only once the
  player holds any relic of that tree, so no one is locked out of a tree on pick one.
- **Roll (2026-12-04): a rarity (Common 45 / Rare 20 / Epic 27 / Legendary 8, set to the tier sizes so one Common is 3% of a roll, one Rare 2.9%, one Epic 1.8%, one Legendary 1.3%; 25 / 35 / 30 / 10 for a few hours first), then uniformly
  among EVERY offerable relic of that rarity. No tree is drawn and nothing leans toward a tree:
  relics are random at all times.** (Until then a tree was picked first, one ticket each, and the
  rarity rolled inside it at Rare 60 / Epic 30 / Legendary 10; a quarter ticket for a tree you
  held went 2026-11-08.) Cursed come only from the Cursed Shrine. The offers, the
  Shop and the vending machines use one eligibility check (`IsRelicRollEligible`). A vending
  machine hand is whatever the roll gives (2026-12-04; from 2026-11-01 it always held at least
  one plain Balance card, swapped in when none rolled).
- Statuses open from weapon enchantments (15 / 20 / 25% per hit by tier from the weapon that carries one) and from
  each tree's own relics. The 2026-10-31 "chance to apply" openers (Ye Olde Fire Breath Potion,
  Static Shock Sheep, Zombie Axe) are shelved (the Sheep came back 2026-12-07 as a dodge relic); each tree's Rare enabler now does something on a
  rhythm or a trigger and applies the status for certain. Relic bursts (pumpkins, Shatter,
  strikes, the Volleyball) ride the universal lane: Power-scaled, no weapon or arcane lines, no
  enchantment, no crit; Shock and Abyss still multiply them.
- **Lanes.** Blaze's enabler is melee, Venom's is ranged, Frost's is spells, Earth's is any
  weapon, and Storm's is the Dodge (the mobility tree since 2026-11-28; a second spell tree
  before), so every weapon style has a home tree and Storm fits any of them. (Corrected
  2026-11-27: this line had Frost as ranged and Venom as spells, the reverse of the live relics.)
- **Gear stats on relics:** a relic may condition or multiply a stat ("every 5th hit is a crit",
  "double against Chilled"), never add flat points to it. Flat numbers belong on gear.
- Card text is the source of truth for the number.

**Blaze** (Burn)

| Relic | Rarity | C? | Effect |
|---|---|---|---|
| Flaming Bo Staff | Rare | NC | Every 2.5s, your next Melee swing erupts around you: a guaranteed Critical Strike on every enemy within 9 studs that Burns (3s and 7 studs until 2026-12-04). (A timed buff since 2026-11-30: ready 3s after the last eruption whatever you swing meanwhile, a whiff spends it, and the first swing with the relic erupts. A swing after 2s without one for a day before that; every 4th swing before that; every 5th / 4th / 3rd hit by weapon before 2026-11-05.) |
| Dragon's Flame Sword | Common | NC | Every 3rd Melee swing, on every weapon (corrected 2026-11-28: this row said 4th / 3rd / 2nd by weapon), fires a Flame Wave that deals 75% of the swing's damage and Burns. The wave flies 36 studs at 44 studs a second (28 at 55 until 2026-11-26). |
| Trick Or Trap | Epic | NC | Melee Takedowns drop 1-3 Explosive Pumpkins that deal damage and Burn. |
| Phoenix Pet | Rare | NC | **Vaulted 2026-12-07, the day it came in; renamed from Phoenix so the crit eruption below keeps that name.** **The Blaze pet (2026-12-07).** A Phoenix follows you. When your Melee hits an enemy, it bursts into flames (once every 3s), dealing 80% of the hit to every enemy within 10 studs of it and Burning them. (Built from flat cards of the relic's art: each wing five jointed feather wedges, the body a chain of chest, belly, tail and tail tip. It flies laid forward, head up and tail streaming behind, beating its wings down and up, its body and tail rippling after the beat, banking into turns, and facing the way you face. It is drawn 1.4x the relic's size. The burst goes off around you: the Bo Staff's fire particles, a ring of rising flame columns and a swirl on the floor, all pushed to flame orange.) |
| Phoenix (Ghost Dragon until 2026-12-08) | Rare (since 2026-12-08; Epic from the evening of 2026-12-07, Rare for its first hours) | NC | Every 1s, deal 3 x relic level damage (10 until 2026-12-08) to enemies within its aura (about 6.7 studs, as far as the aura draws; 12.5 until 2026-12-08) and Burn them. Its aura is the PhoenixParticle ring on the floor under you, on the Ghost Dragon rig (held under you and level, so it never turns with you), at 82.5% of its authored size and slowed to 45% speed, spinning at about a quarter of its authored rate, full the moment it appears (2026-12-08; before that a flame-orange aura with a fire ring on each tick that hit). Phoenix icon and model. (Back from the vault 2026-12-07 in the Phoenix's place, unlocked from the start; a Balance Epic with a purple aura and no Burn before.) |
| Berserker's Claymore (named Phoenix 2026-11-05 to 2026-12-08) | Epic (again since 2026-12-08; Rare for a day from 2026-12-07) | NC | Your Critical Strikes erupt in flames, hitting nearby enemies (nearest 3, 7 studs) 3 times, 0.2 s apart, for 35% of the hit each (one hit of 100% until 2026-11-26). |
| Flame Ronin Katana | Legendary | C | Your Burn becomes Black Flame. Critically striking burned enemies detonates the flames. (Black Flame is Burn at +40% damage: 35% of Power a second for 5 s, against Burn's 25%; double, 50%, until 2026-11-28. The detonation deals the remaining Black Flame at once and ends it. Since 2026-11-26 it is an explosion: every other enemy within 7 studs takes 50% of that, with a small camera shake. Since 2026-11-27 each enemy can be detonated once a second and the blast no longer spreads Black Flame.) |

**Frost** (Chill)

| Relic | Rarity | C? | Effect |
|---|---|---|---|
| Frozen Blue Ice Crossbow | Rare | NC | Every 3rd Ranged shot (corrected 2026-11-28: this row said 4th) fires an Ice Arrow that deals Arcane Damage and Chills (it also restored 5% of your Mana on a hit until 2026-12-08). (Shots counted, hit or miss, since 2026-11-04: the arrow fires with the shot, straight along its aim like a bullet, and hits the first mob in its path. Power-scaled, 10 per factor, since 2026-11-02.) |
| Ice Breaker | Rare | C | Chilling a Chilled enemy Shatters them for damage. |
| Korblox Spell Book | Common | NC | Takedowns by your Arcane Damage burst into an Ice Nova that deals damage (Power-scaled, 15 a level, since 2026-12-08; it only Chilled before) and Chills every enemy within 15 studs (13 until 2026-12-08, 10 until the Nova grew on 2026-12-07) and restores 5% of your Maximum Mana. (2026-12-07, a Rare for its first day; the takedown counts when your last hit on the enemy was Arcane. The Nova is the Icy Arctic Fowl's icicle impact at 2x, with a small ring of ground dust.) (Vaulted for an hour on 2026-12-07, then back.) |
| Ice Dragon Slayer | Epic | NC | A Frost Dragon follows you, firing icy blasts every 2.5s (1.5s until 2026-11-30; the extra blast with each Spell left 2026-11-05). They deal Arcane Damage and Chill, the same to every enemy (the bonus on Chilled enemies, +50% then double, left 2026-12-03). |
| Icy Arctic Fowl | Epic | NC | Enemies hit by your Spells are struck by a homing ice shard for damage. Chilled enemies take double damage. Hidden: one shard per enemy per second and at most 4 shards a second in all; the shard bursts on the first enemy it touches. |
| Staff of Azure Ever Ice | Legendary | NC | Your Spells leave a Frost Zone that Chills and damages everything inside (10 x relic level a second; 15 until 2026-12-26, the gear-chase nerf). (Where the spell lands, since 2026-12-04: a blast's centre, the projectile's point of impact, the vortex, the Water Dragon's explosion; on the first enemy hit before. One a cast, only if the cast hit something.) (14.4 studs of radius, about 29 across, since 2026-12-04; 12 from 2026-12-03; 13.8 from 2026-11-28; 5 s, Chills every 2 s.) |

**Venom** (Poison)

| Relic | Rarity | C? | Effect |
|---|---|---|---|
| Korblox Evil Eye | Common | NC | Every 3rd Ranged shot deals +50% more damage and Poisons. |
| Witches Brew | Rare | NC | Every 4s (5s until 2026-12-04), your next Ranged shot lobs a Brewed Potion that bursts for damage and leaves a Poison puddle. (The burst deals the damage; the puddle only Poisons. A timed buff since 2026-11-30: ready 5s after the last bottle whatever you fire meanwhile, a miss spends it, and the first shot with the relic throws one. Every 4th shot before that, hit or miss, since 2026-11-04. A high tumbling lob onto the enemy the shot was aimed at since 2026-11-27; it bursts for damage in 7 studs where it lands. Corrected 2026-11-28: this row said every 5th and a straight shot.) |
| Mechatronic Spider | Epic | NC | (Since 2026-12-26 the enemy the shot struck takes one arrow's damage and Poison at once, so it works on a lone enemy or a boss.) Every 3rd Ranged shot (4th until 2026-12-08) bursts where it lands, hit or miss, into 8 arrows (a spider's legs; 6 until 2026-12-08) that fly out in all directions: real shots since 2026-12-07, the Travelers Bow's arrow in poison green (full size since 2026-12-08, half size the day before), lobbed like the bow's own shot to come down on the floor 35 studs out at the bow's speed and drop, passing through the enemy they burst from. Off a wall or the floor the burst starts 2 studs out from the face it struck (a little higher), so a wall hit sends them out too (they all ended on the wall before). (18 studs flat before 2026-12-07.) Each deals 40% of the shot's damage (50% until 2026-12-08) to the first enemy it meets and Poisons it; a burst hits each enemy once (since 2026-12-08), so a second arrow into the same enemy does nothing. Its glint shows on the gun when the next shot sets it off. (2026-12-07; first every 4th hit into 5 arrows, and Poisonous Butterfly's before that, every 5th hit; the Spider's old 40% extra random Status left.) (Vaulted for an hour on 2026-12-07, then back.) |
| Foul Poison Fowl | Rare | NC | Takedowns leave a 5s Poison Cloud that deals damage, up to 5 clouds at once (twice as big from Poisoned enemies until 2026-12-08) (3s and 3 until 2026-12-03). |
| Skeletal Scythe | Epic | NC | Your Weapon hits, melee or ranged, have a 30% chance to Poison (corrected 2026-11-28: this row said Ranged only). Your Poison becomes Death Venom, which stacks up to 3 times. (Venom's ranged opener since 2026-11-05, melee from 2026-11-01; Zombie Bomb is the tree's one C relic.) |
| Zombie Bomb | Legendary | C | A Rot Eye follows you. Your Ranged hits on Poisoned enemies make it fire lasers at up to 3 Poisoned enemies for damage (25 x relic level; 35 until 2026-12-26, the gear-chase nerf), Poisoning nearby enemies; +50% per Death Venom stack past the first. (Venom's payoff since 2026-11-27: one eye over your shoulder; the enemy you hit and the nearest Poisoned ones within 30 studs of it, each enemy at most once a second, 6-stud Poison splash.) |

**Storm** (Shock, the mobility tree since 2026-11-28)

Every Storm relic answers a Dodge: the dodge itself (Hoverboard, Horn, Static Shock Sheep) or the next hit after it
(Katana, Sword). Before 2026-11-28 the tree mixed a Perfect Dodge, plain melee hits and any-hit
chances.

| Relic | Rarity | C? | Effect |
|---|---|---|---|
| Katana | Rare | NC | After a Dodge, your next Weapon attack deals +50% more damage and Shocks. (Melee or bow, never a Spell, since 2026-12-25; the prime never lapses, it waits for the attack; every target hit within 0.6 s of the first. A Perfect Dodge's guaranteed spell crit, for 5 s, until 2026-11-28.) |
| Static Shock Sheep | Rare | NC | A Perfect Dodge sets off a blast around you that deals 40 x relic level damage (20 until 2026-12-26; its own crit roll) and Shocks every enemy within 8 studs (6 until 2026-12-08; the blast is still drawn 6 studs wide, the hit reaching a little past it). No Mana and no Dodge refund. The violet lightning web goes off where you stand and stays there, with a few small white lightning arcs flicking out and a ring of pale violet ground dust under it, out to the blast's edge (larger since 2026-12-08, and only the dust's floor rings: its debris sprays streamed off to one side). The web lasts 1.8x its authored time and is drawn at 80% size, with its own blast sound (2026-12-08). (2026-12-07; earlier that day a dodge through enemies Shocked them and refunded the Dodge, then a Perfect Dodge refunded it and gave Mana, then an 8-stud Shock blast with Mana.) (Vaulted for an hour on 2026-12-07, then back.) |
| Sparkle Time Hoverboard | Common | NC | Your Dodge becomes a lightning dash that deals damage and Shocks enemies you pass through. |
| Deluxe Coil Gun | Epic | C | Your Shocks become Coil Shocked: you gain +20% Crit Chance against them (the card no longer prints the +10% damage taken: that is Shock's own number, which Coil Shocked keeps). (+20% damage taken and no crit until 2026-12-22.) |
| Lightning Bolt Sword | Epic | NC | After a Perfect Dodge, your next weapon hit is a guaranteed Crit and chains lightning (bolts 30 per level; 15 until 2026-12-26, 18 until 2026-12-22, when the crit came in) through up to 6 nearby enemies, dealing damage and Shocking them. (Primed until the hit, with no time limit, melee or gun; a glint shows on both weapons until one of them sets it off. A 30% chance per Melee hit through 3 enemies, at any time, until 2026-11-28.) |
| Lightning Horn of the Heavens | Legendary | NC | When in combat, your Dodges leave a trail of 4 Lightning strikes that deal damage (18 x relic level each; 30 until 2026-12-26, the gear-chase nerf) and Shock nearby enemies. (In combat: a living enemy within 40 studs of the dodge; 4 strikes since 2026-12-25, 3 before; the strikes land 0.12 s apart, start to landing. A chance per hit by source, 40% melee / 30% ranged / 60% spell, and every Critical Strike, until 2026-11-28.) |

**Earth** (Fracture, the sustain tree since 2026-11-01)

Earth's status Fractures the enemy and the kill drops an Orb; the cards apply Fracture and spend
the Orbs. Healing never scales with damage dealt: every heal is an Orb or a rate-capped number, so
a damage build cannot turn Earth into immortality. Baseline orbs stepped back the same day (grunts
5% Health / 5% Mana, pots 10% / 10%; each Health Orb heals 5% since 2026-12-26, 10% from 2026-11-02; a Mana Orb restores 10%) so Earth is the tree that turns kills into orbs. Teddy Trap
turns Health Orbs off, so Earth plus Teddy is a dead pair by design.

| Relic | Rarity | C? | Effect |
|---|---|---|---|
| Golden Steampunk Gloves | Rare | NC | Every 3rd Melee hit sends out a Shockwave that damages and Fractures nearby enemies, knocking them back 1.5 times as far as the melee weapon does (2 times until 2026-12-27; card reworded 2026-12-27, the knockback left to the detail line; 20 x relic level; 30 until 2026-12-26). (10 studs, just ahead of you; Power-scaled; one count per swing that hits, however many enemies it hit, since 2026-12-25; the weapon glows Earth's orange once two have landed; the push is double your melee weapon's. Since 2026-12-25; a swing that hit 3+ enemies from 2026-11-29, every 3rd swing before, and two other triggers were tried on 2026-11-28. The ground-slam swing animation no longer plays, since the swing cannot be known in advance.) |
| Earth Protection Orb | Common | NC | Orbs you pick up when your Mana and Health are full are preserved (up to 5). They are used when needed. (Stored when the matching bar is full; spent one a second, Health first, until the bar is full again, 90% for both until 2026-11-28; stored orbs never expire and survive a respawn; nobody else can take them. The orb floats into its slot with no pickup burst; the ring uses the drop's own model.) |
| Leland the Lolturtle | Rare | C | Health Orbs restore +100% more Maximum Health (10% for the base 5%; a banked orb and an ally's shared orb count for whoever is healed). (An orb relic since 2026-12-27: before, takedowns of Fractured enemies restored 1% of Max Health and 1% of Maximum Mana. Offered once you can Fracture. Space Sandwich's effect from 2026-12-07, vaulted for an hour that day, then back; it went to Leland on 2026-12-08 and the Sandwich was retired.) |
| Bundle of TNT | Epic | C | Collecting an Orb grants a +10% Shield for 5s (7% until 2026-12-03). When your Shield breaks or expires, it explodes, dealing damage and Fracturing nearby enemies. (40 x relic level damage since 2026-12-26, 25 before. Your WHOLE Shield since 2026-12-26: stacked Shields are one Shield and go off once, when the last of it is gone; each Shield on you from 2026-12-25, its own orb Shield only before. At most one blast every 3 s.) |
| Earth Summoning Horn | Epic | NC | Collecting an Orb grants you a +5% Shield for 5s. Players within 15 studs gain the Shield and the Orb's full restore (50% from 2026-11-26 to 2026-12-03); a ring shows the range. (The damage shockwave left 2026-11-08; allies took the full restore and no Shield until 2026-11-26.) |
| Golem's Hammer | Legendary | NC | In combat the earth quakes around you every 3 s, Fracturing enemies and granting you and allies inside it a Shield of 5% Max Health for 5 s. Using an Orb sets off another quake at once. (3 s, 14 studs and the Shield since 2026-12-25, the user's call: a support Legendary; every 4 s and 12 studs before, 5 s until 2026-11-28; Fractured enemies take 1.5x from the quake (double until 2026-12-26, the gear-chase nerf); at most one Orb quake a second. Orbs restored +50% until 2026-11-27.) |

**Balance** (all NC; the sixth element, the plain cards: called Neutral until 2026-12-23)

| Relic | Rarity | Effect |
|---|---|---|
| Gravity Coil | Rare | Gain +1 Dodge stack. (Rare again since 2026-12-26; Common from 2026-12-04.) |
| Newtrat's Tuskinator | Common | Your Ranged Weapon fires 15% faster. (25% until 2026-12-26; +15 Ammo Capacity and 35% faster reloads before ammo left, 2026-11-05.) |
| Pot Of Gold | Common | Gain +50% Coins, and auto-collect all nearby Coins and Crystals (Crystals since 2026-12-03). |
| Fuse Bomb | Common | On Takedown, drop a Fuse Bomb dealing damage. |
| Cheezburger | Common | Gain +25% Maximum Health. (+20% until 2026-12-01. Back 2026-11-30; a Barrier on being hit, in Earth, when shelved.) |
| Linked Sword | Common | Gain +20% Weapon Damage. (+15% until 2026-12-01. Back 2026-11-30; +20% and a Burn extension, in Blaze, when shelved.) |
| Silver Ninja Star | Common | Gain +15% Critical Hit Chance. (+10% until 2026-12-01. Back 2026-11-30; with +30% Critical Damage while Stormcharged, in Storm, when shelved.) |
| Wizard Orb | Common | Gain +20% Arcane Damage. (+30% until 2026-12-26; +25% until 2026-12-01. Back 2026-11-30; +25% and a Frostburst mana discount, in Frost, when shelved.) |
| Speed Coil | Common | Gain +8 Movement Speed. |
| Experimental Jetpack | Rare | Perfect Dodges grant an invulnerable Jetpack for 2s. |
| Summer Fireworks | Rare | Every 3s, launch 3 Fireworks that deal damage. |
| Super Stomp Boots | Common | Your Dodge ends with a Ground Stomp that deals damage. |
| Korblox Mage Staff | Epic | Every 3rd Arcane Spell you cast costs no Mana and has 50% less cooldown. (Half the cooldown since 2026-12-26; the free cast reset it before.) |
| Midnight Sword | Rare | Each Weapon hit restores 2% of your Maximum Mana. (The once-per-swing limit is not shown on the card, only in its detail. Epic until 2026-12-08; 3% until later that day. Once per melee swing however many enemies it hits, by the swing itself rather than a 0.1 s latch; once per gun shot.) |
| Volleyball | Epic | Every 3rd Ranged shot spikes a Volleyball for 100% of the shot's damage. (Shots counted, hit or miss, since 2026-11-04: the ball flies with the shot, straight along its aim, and hits the first mob in its path. A share of the gun's damage since 2026-11-02; 2x Power before.) |
| Magenta Paintball Gun | Rare | Every 2nd Ranged shot fires a Paintball that deals +50% of the shot's damage as Arcane Damage. (+75% until 2026-12-26. Epic until 2026-12-08. Every 4th shot at 100% until 2026-11-28; the Paint status left it on 2026-11-05.) |
| Portable Justice | Epic | Your Weapon Damage has a 20% chance to Jail enemies for 3s; minibosses and bosses cannot be Jailed (all damage rolled it, at 15%, until 2026-12-03). |
| Ban Hammer | Legendary | Enemies below 20% health (5% for Bosses) are executed by a falling Ban Hammer, dealing damage to nearby enemies. |

**Cursed** (Cursed Shrine only)

| Relic | Effect |
|---|---|
| Double-Bladed Scythe | Deal +100% Weapon Damage, but your Arcane deals no damage. |
| Dragon Lantern | Gain +200% Coins, but lose Coins collected this run every time you take damage (5% of the run's average coins per hit; banked Gold is never touched since 2026-11-08). (The Gold readout showed "total (this run)" while held until 2026-12-14; it shows only the run's Gold now.) |
| Forbidden Box | Deal +100% Arcane Damage, but your Weapon deals 50% less. |
| Slateskin Potion | Gain +35% Damage Reduction, but lose 1 Dodge stack. |
| Sword of Eternal Abyss | Deal +50% damage, but you can't apply Statuses. |
| Pinata | Critical Hits have a 35% chance to burst Coins out of an enemy, but lose 50% of your Critical Strike damage. (Live: this doc listed it as shelved until 2026-11-28.) |
| Teddy Trap | Gain 5% Lifesteal, but Health Orbs don't heal you and you take double damage. |

**Shelved (`retired = true`, models and code kept):** every aura opener and "while <aura>" relic,
every flat +% relic (but the four brought back 2026-11-30), the five Duos, and the Balance Legendaries Holiday Ham,
Mystical Staff of Cyan, Glorious Sword, Neon Rainbow Phoenix, and the two lane converters Orinthian
Blaster 3777 and Sword of the Epicredness (redundant without auras) and Regeneration Coil (its job
is the Orb Potency line). Korblox Mage Staff and Newtrat's Tuskinator returned as Balance cards and
Midnight Sword is new, all 2026-10-31. On 2026-11-01 the three "chance to apply" openers (Ye Olde
Fire Breath Potion, Static Shock Sheep, Zombie Axe) and the Shield Earth cards (Robloxian Battle
Shield, Golden Steampunk Gloves, Spartan Sword and Shield) joined the shelf, and Flaming Bo Staff,
Katana, Korblox Evil Eye, War Rocks, Earth Protection Orb and Earth Summoning Horn came back with
new cards.

### Quiet relics (2026-12-25)

Seventeen relics with no effect of their own: a conditional number that rewards the tree's playstyle
(Blaze melee, Venom ranged, Frost spells, Earth shields and Defense, Storm Critical Hits). Three per
tree (2 Common, 1 Rare) and two Balance (Fluffy Unicorn, +20% to Minibosses and Bosses, was a third
until it was retired the same day). The tree ones are C (offered once the player holds a relic
of that tree); the Balance ones are always offered. (All 17 were unlocked from the start until the unlock split of 2026-12-25, see Relic unlocks.) A card that
adds to a number the game already has states the sum in brackets: "(for a total of 20%)". Each is
budgeted at about +20% in its own lane while its condition holds.

| Tree | Relic | Rarity | Effect |
|---|---|---|---|
| Blaze | Fire Breathing Dragon Friend | Common | Your Melee hits deal +25% more damage to Burning enemies. |
| Blaze | Ye Olde Fire Breath Potion | Common | Gain +50% Melee Swing Speed while a Burning enemy is within 15 studs. (+15% until 2026-12-27, the user's call; well over the +20% damage budget.) |
| Blaze | Flaming Mace | Rare | Your Burn deals +25% more damage and can Critically Strike (each tick rolls your Critical Hit Chance and deals your Critical Damage). |
| Venom | Murder Knife | Common | Your Ranged shots deal +25% more damage to Poisoned enemies. |
| Venom | Hyperlaser Gun | Common | Your Ranged shots deal +20% more damage to enemies more than 20 studs away. |
| Venom | Noxious Chocolate | Rare | Poisoned enemies deal an additional 20% less damage (for a total of 30%; bosses too). |
| Frost | Frozen Flail | Common | Your Spells deal +25% more damage to Chilled enemies. |
| Frost | Blizzard Wand | Common | A Spell that hits a Chilled enemy refunds 25% of its Mana cost (once a cast). |
| Frost | Ice Cream | Rare | Takedowns of Chilled enemies cut your remaining Spell cooldowns by 15%. (Nothing against a lone boss, as any takedown relic; the user's call, 2026-12-25.) |
| Earth | Rolling Pin | Common | Deal +20% more damage while you have a Shield. |
| Earth | Riot Shield | Common | Fractured enemies are +25% more likely to drop an Orb (for a total of 75%). |
| Earth | War Rocks | Rare | Deal +1% more damage for every 2% Defense you have (Defense is the Damage Reduction stat: Protection armor, traits, skill tree, Stonebound enchantment, shrine; capped at 75%). The card shows the current amount in brackets. |
| Storm | Shuriken of the Crescent Moon | Common | Critical Hits on Shocked enemies deal +50% more Critical Damage. |
| Storm | Lightning Wand | Common | Your Critical Hits Shock. |
| Storm | Lightning Orb | Rare | Your Shock makes enemies take +10% more damage (for a total of 20%). |
| Balance | Overseer's Battleaxe | Rare | Deal +7.5% more damage for each different Status on the enemy. |
| Balance | Astral Cloak Of Transportation | Epic | Dodging heals 30% of the damage you took in the last 2s. |

### Relic unlocks

Since 2026-12-25 (the user's design) the 72 relics split three ways. The lists are in
`RelicUnlockData`.

- **Start (38):** 5 per element tree (enough for a working build on their own), 10 Balance and 3
  Cursed. No Legendary.
- **By level (17):** one per player level from 2 to 18. Every element's Legendary is here, one every
  three levels: Lightning Horn 4, Golem's Hammer 7, Flame Ronin Katana 10, Staff of Azure Ever Ice 13,
  Zombie Bomb 16. The Codex shows "Unlocks at Lv X", a toast announces it and the run summary lists it.
- **By achievement (17):** per element one strong relic and one unusual one, 4 Balance and 3 Cursed.
  The Codex shows the achievement and a progress bar on the locked relic; a toast announces the unlock.
  Counts are lifetime unless they say "in one run" (then the best run counts). Numbers are first
  guesses, to tune from play.

| Relic | Achievement |
|---|---|
| Flaming Mace | Defeat 150 Burning enemies |
| Trick Or Trap | Defeat 10 Burning enemies with weapon hits in one run |
| Icy Arctic Fowl | Hit Chilled enemies with Spells 300 times |
| Ice Cream | Cast 40 Spells in one run |
| Deluxe Coil Gun | Land 200 Critical Hits on Shocked enemies |
| Lightning Orb | Shock enemies 300 times |
| Foul Poison Fowl | Defeat 150 Poisoned enemies |
| Noxious Chocolate | Defeat a Boss or Miniboss while it is Poisoned |
| Earth Summoning Horn | Collect 200 Orbs |
| War Rocks | Defeat a Boss or Miniboss with 40% Defense or more |
| Astral Cloak Of Transportation | Land 50 Perfect Dodges |
| Korblox Mage Staff | Cast 500 Spells |
| Portable Justice | Defeat 75 Corrupted enemies |
| Ban Hammer | Defeat 20 Bosses or Minibosses |
| Pinata | Strike a bargain at a Cursed Shrine |
| Sword of Eternal Abyss | Clear a run holding 2 Cursed relics |
| Teddy Trap | Defeat a Boss or Miniboss holding 3 Cursed relics |

Each player is offered only what they have unlocked themselves, in co-op too. `/unlockrelics all`
unlocks everything; `/unlockrelics reset` goes back to the start pool. (Before: 53 at the start and
19 by level, 2026-12-07 to 2026-12-25; level only from 2026-11-08.)

## Endless Tower (game mode, 2026-12-27)

A mode of a dungeon, picked on the Play screen and at a queue pad under
its difficulties. It opens at Level 15 (the queue's leader; everyone on a
pad). Built and statically checked, not yet play-tested; every number is
a placeholder in `TowerData`.

- **Stage.** One small generated floor: the Start room and the boss
  arena. A stage is five tower floors: four waves, then the boss.
- **Lever.** Nothing spawns until someone pulls the lever in the arena.
  Each pull starts the next floor; the fifth starts the boss. (The lever
  is built from parts; it needs art.)
- **Relics.** Every cleared wave drops a relic machine for each living
  player. The relic cap is lifted for the run.
- **Banking.** Beating a stage's boss raises the exit portal and the
  Descend pad as usual. Descending banks everything found so far, so a
  wipe loses only what was found since the last boss. Extracting ends
  the run with everything.
- **Scaling.** Stages climb the dungeon's own ladder: Hard floors 1 to 3
  (as players see it), then Nightmare floors 1 to 3, so the enemy curve,
  drop pool, item levels, rarity and boss follow the stage. Floors 26 to
  30 are Nightmare's last floor (Mythics can drop). Past floor 30 that
  rung repeats with enemies +15% health and +10% damage a stage and
  pickups +10% a stage.
- **Record.** The deepest floor beaten is saved (`TowerBestFloor`) and
  shown on the Play screen. No leaderboard yet.

## Roguelite mode (future)

The 2026-10-31 relic cut shelved 57 relics to make the gear-first game. They are not deleted: every
one keeps its data row with `retired = true`, its gimmick code where it had one, and its model in
Studio, and the aura system that half of them keyed off is dormant rather than removed. A separate
**Roguelite** mode could bring them back as-is: longer runs, no gear chase, a big relic pool with
auras, duos and the percentage relics, picked from the same vending machines. The card text below is
what each said when it was shelved, so the design is recoverable without digging through history.

| Tree | Rarity | Relic | Card at the time |
|---|---|---|---|
| Blaze | Rare | Faux Firebrand | While Enflamed, gain +25% Weapon Damage. |
| Blaze | Rare | Red Hyperlaser Gun | Ranged Weapon Damage has +25% chance to Burn, and deals +20% damage to Burning enemies. |
| Blaze | Epic | Phoenix Dash (was Phoenix) | Your Dodge leaves a 4s fire trail that Burns and deals damage per second. |
| Blaze | Epic | Red Laser Scythe | Gain +30% Melee Weapon Damage. While Enflamed, swing 25% faster. |
| Blaze | Duo | HEX Spitter | While Enflamed and Stormcharged, Critical Hits burst in a plasma nova dealing 60% of the hit to nearby enemies, Burning and Shocking them. |
| Frost | Rare | Frostbrand | While Frostburst, gain +25% Arcane Damage. |
| Frost | Rare | Korblox Spell Book | Arcane Damage has a 20% chance to grant Frostburst. |
| Frost | Epic | Blue Laser Scythe | While Frostburst, your Melee Weapon Damage becomes Arcane Damage and gains +30%. |
| Frost | Duo | Korblox Ice Claws | Your Barriers become an ice shell. When your last one ends, it shatters outward for Arcane Damage and Chills nearby enemies (once every 3s). |
| Venom | Rare | Zombie Axe | Your damage has a chance to apply Poison. (shelved 2026-11-01) |
| Venom | Rare | Overseer's Short Sword | While Blighted, gain +25% chance to apply your Elemental Statuses. |
| Venom | Rare | Poison Picnic | While Blighted, applying any Status also applies Poison. |
| Venom | Rare | Poisonous Butterfly | Deal +25% damage to Poisoned enemies. |
| Venom | Epic | Mechatronic Spider | Each Status you apply has a 40% chance to also apply another random Status. (back 2026-12-07 with the poison arrows) |
| Venom | Duo | Fire Breathing Friend | Enemies both Burning and Poisoned are Melted, taking +40% damage from all sources. |
| Storm | Rare | Ninja Whip | While Stormcharged, Critical Hits apply Shock. |
| Storm | Rare | Throwing Bolts | Gain +10% Critical Hit Chance against Shocked enemies. |
| Storm | Rare | Static Shock Sheep | Your damage has a chance to apply Shock. (shelved 2026-11-01) |
| Storm | Epic | Rubber Chicken Launcher | Ranged Critical Hits stick a static charge on the enemy. After 1.5s it detonates for 100% of the hit and Shocks nearby enemies. |
| Earth | Rare | Robloxian Battle Shield | Casting an Arcane Spell gives you a +10% Shield. (shelved 2026-11-01) |
| Earth | Rare | Space Sandwich | Takedowns of Fractured enemies restore 1% of your Max Health and 1% of your Maximum Mana. (retired 2026-12-08, the effect went to Leland the Lolturtle; a Stonebound Barrier before 2026-12-07. Leland's old effect, +20% Damage Reduction on your Stonebound, left with the swap.) |
| Earth | Rare | Stonefist Gauntlet | While Stonebound, your Damage Reduction is added to your damage too (+30%, more with Leland). |
| Earth | Epic | Spartan Sword and Shield | You gain 2 shields that circle around you, dealing damage and granting you +5% Shields. (shelved 2026-11-01) |
| Earth | Duo | Medusa Head | While Stonebound, your Poison Petrifies enemies for 4s: they are slowed 75% and take +25% damage from all sources. |
| Balance | Rare | Regeneration Coil | Health Orbs heal you 50% more, and heal nearby allies too. |
| Balance | Epic | Ghost Dragon | Every 1s, deal damage to nearby enemies. (back 2026-12-07 as a Blaze Rare, see the Blaze table) |
| Balance | Epic | Orinthian Blaster 3777 | Ranged Weapon Damage becomes Arcane Damage. |
| Balance | Epic | Sword of the Epicredness | Spells deal Weapon Damage instead. |
| Balance | Legendary | Glorious Sword | Deal 40% more Melee Weapon Damage and gain 8 studs of Melee Range. |
| Balance | Legendary | Holiday Ham | Gain +50% max health and +50% healing from all sources, and grow bigger. |
| Balance | Legendary | Mystical Staff of Cyan | Deal 40% more Arcane Damage. Spells create a large 10s Sigil giving anyone inside +25% Arcane Damage. |
| Balance | Legendary | Neon Rainbow Phoenix | Gain +25% chance to apply any Status on all damage. |
| Balance | Cursed | Flaming Orb of Divine Pain | Double the base effects of your Auras, but take +50% more damage while an Aura is active. |
| Balance | Cursed | Pinata | Critical Hits have a 35% chance to burst Coins out of an enemy, but lose 50% of your Critical Strike damage. |

## Auras

**Auras are cosmetics.** No relic grants or reads one any more (2026-10-31); `AuraService` and its
five rigs (Enflamed, Frostburst, Blighted, Stormcharged, Stonebound) stay in the codebase, dormant,
until the Wardrobe wears them. They will play on the character in the Hub and the dungeon and
change no number. The base aura of each
element unlocks from that element's Mastery or a Nightmare clear with its weapon; colour and
particle variants sell for Robux and rank up on duplicates like Arcane. A purchased aura never
changes a combat number.

## Gear

**Slots:** 1 Melee, 1 Ranged, Helmet, Chestplate, Greaves, plus 2 Arcane slots.

**Rarity (2026-12-04): one ladder for gear, spells and relics: Common, Rare, Epic, Legendary.**
**Mythic** sits over it for gear alone: a dungeon's individually designed uniques, which exist only at
Mythic (red) and are never rolled on a standard piece. Cursed stays a relic-only kind (red again since 2026-12-08, deep violet 2026-12-04..08; relics run Common to Legendary plus Cursed, gear Common to Mythic).
Uncommon is gone from gear, spells and relics (races keep their own ladder).

Gear was renamed in place, number for number: what was Uncommon / Rare / Epic / Legendary is now
Rare / Epic / Legendary / Mythic. **A line elsewhere in this document written before 2026-12-04 that
names a gear tier uses the OLD name** unless it says otherwise. Player data was reset with the rename
(a new profile store), so no saved gear carries an old name.

| Rarity | Stat multiplier | Max upgrade | Bonus stat lines | Enchantment chance |
|---|---|---|---|---|
| Common | x1.0 | +4 | 0 | 0 |
| Rare | x1.1 | +5 | 1 | 0 |
| Epic | x1.2 | +6 | 1 | 20% |
| Legendary | x1.35 | +8 | 2 | 20% |
| Mythic | x1.5 | +10 | 3 | 20% |

Drop weights by difficulty (the Gear Chest rolls the same odds at its tier):

| | Common | Rare | Epic | Legendary | Mythic |
|---|---|---|---|---|---|
| Easy | 70 | 25 | 5 | - | - |
| Normal | 57 | 30 | 12 | 1 | - |
| Hard | 46 | 30 | 20 | 3 | 1 |
| Nightmare | - | 45 | 48 | 5 | 2 |

Since 2026-12-12 (rarer; before: Easy 60 / 30 / 10, Normal 45 / 30 / 20 / 5, Hard 30 / 20 / 30 / 20
/ 0.5, Nightmare 15 / 50 / 35 / 1). Each row sums to 100, so a weight is a percent per piece: a
Mythic is 1% a piece on Hard and 2% on Nightmare, no pity; Legendary is 1 / 3 / 5% on Normal / Hard /
Nightmare (3 / 5 / 10 for a day). Per run that is about 0.02 / 0.09 / 0.15 Legendaries and a Mythic in 3% / 6% of Hard / Nightmare runs.

Each upgrade counts as one Item Level (+15% of base), so a +2 Level 1 item
beats a Level 2 one of the same quality.

- **Item Level:** set by the dungeon and difficulty the item dropped from.
- **Quality:** a permanent 50 to 100 roll on every weapon and armor piece, high values increasingly
  rare. Affects only the primary stat: 50 is ×0.85, 100 is ×1.25. It is the chase, on every
  difficulty.
- **Weapons:** one stat, Damage = f(Item Level, Rarity, Quality, Upgrade). Power is this number
  at the type's cadence.
  - Melee handling, fixed per named weapon: Attack Speed, Melee Range, Mobility.
  - Ranged handling, fixed per named weapon: Fire Rate, Reload Speed, Mobility.
  - Light, Medium, Heavy archetypes; different weapons are sidegrades, not strict upgrades.
- **Armor:** one stat, Health, plus a **2-piece set bonus** (below; per-piece armor enchantments until 2026-12-25). Pieces
  belong to named armor sets, and 2 pieces of one set turn its bonus on (set bonuses were removed
  2026-11-13 and came back 2026-12-25).
- **Per-dungeon loot pool:** 6 melee, 6 ranged, 6 armor sets (18 pieces), 2 Mythic uniques.
  - Easy mostly Common; Normal better Rare; Hard makes Rare and Epic common and allows Legendary;
    Nightmare is the same pool with much better high-rarity odds. No Nightmare-exclusive gear.
  - **Runegrove as built (2026-11-14):** 10 weapons (2 swords, 2 daggers, 2 greatswords, 4 bows) and
    9 armor pieces; the starters (Steel Sword, Travelers Bow) do not drop here. **By tier:** Easy
    drops Mithiril Sword, Bluesteel Quickblades, Bluesteel Greatsword, Hunters Bow and Spiked Iron
    Bow; Normal adds Blacksteel Blade, Platinum Reavers, Gutrender Edge, Willowbark Bow and Feral
    Greenwood Bow; Hard and Nightmare drop all ten plus the uniques. Weapons of one type share that
    type's stars, and each leans a little inside them (2026-12-26: under a star on any row, paid
    for on another, damage moved with swing speed so DPS is unchanged; outliers a whole star off
    their type are backlog; the detailed stats show half stars). **One medium, one light, one
    heavy a difficulty, each 15% more DPS than the one below (2026-12-26, superseding the tier
    list above):** the first difficulty (shown as Normal) drops 33 Mithiril (nimble), 35 Platinum
    (reach), 47 Gutrender (brute); the second (Hard) 42 Blacksteel (weighty), 38 Quickblades
    (quickest), 51 Bluesteel Greatsword (long blade); the third (Nightmare) is to be made (about
    45 sword / 45 daggers / 58 greatsword) and borrows the second's three until then. Steel is
    the 30 starter; bows
    35 Travelers / 37 Hunters / 39 Spiked Iron / 41 Willowbark / 43 Feral; the uniques are 55
    Runestorm (110 DPS), 47 Runeshade (100), 72 Runeforge (120). **The guns left the game the same day** (a saved gun
    becomes a Travelers Bow; the bag's tab reads "Bows"). Every weapon a tier drops is equally likely: they share
    the weight the first 4 had (`weaponPoolWeight` 80 against armor's 225), so a drop is a weapon
    26% of the time and any one weapon 5.2% on Easy, 2.6% from Normal up. 3 Mythic uniques (Runeforge Greataxe, Runeshade
    Reavers, Runestorm Claymore) split the Legendary roll evenly (Hard 0.5%, Nightmare 1% of a
    drop). The Stormforge Breaker no longer drops (the Runeforge Greataxe is the same axe).
- **Skill tree** (2026-12-02; character stats from 2026-11-19, "No character stats, ever" until
  then). See "Skill tree" below.

### Skill tree

Built 2026-12-02 as four branches (Might, Sorcery, Vigor, Fortune); reworked 2026-12-16 into six
ELEMENT branches named and coloured like the relic trees, in a full-screen constellation; reshaped
2026-12-25 into the eight-node branch below (the user's design). Untested in play and untuned.
`Shared/Data/SkillTreeData` holds every node and number; `StatPointService` is the one writer of
`profile.SkillTree`; the Skill Tree opens from the hub menu.

Every branch is a root, two paths of two nodes, a side node off each path's second node, and a
capstone that opens from either path's second node. Stat nodes are three ranks (numbers below are at
full rank), the capstone included: 12 points at the shortest to fill a capstone, 24 for a whole
branch. A capstone carries BOTH paths' stats (path A's number and path B's) and is stronger than a
path node. EXP is not in the tree (2026-12-25: it is worth nothing at the level cap).

| Element | Root | Path A, then its side node | Path B, then its side node | Capstone (3 ranks) |
|---|---|---|---|---|
| Blaze | Sharpened Edge: +10% Melee Damage | Heavy Blows +7.5% Melee Damage; Pyre Heart +10% Melee Damage; side Coup de Grace: +15% Melee Damage to enemies below 50% Health | Quick Strikes +7.5% Swing Speed; Long Reach +2 studs; side Giant Slayer: +10% damage to Minibosses and Bosses | Inferno: +10% Melee Damage, +7.5% Swing Speed |
| Venom | Steady Aim: +10% Ranged Damage | Deadeye +7.5% Ranged Damage; Hunter's Focus +10% Ranged Damage; side Headhunter: +15% Ranged Damage to Corrupted enemies | Quickdraw +10% Fire Rate; Light Step: 25% less slowdown while firing; side Longbow: +15% Bow Range | Marksman: +10% Ranged Damage, +7.5% Fire Rate |
| Frost | Attunement: +10% Arcane Damage | Arcane Might +5% Arcane Damage, 10% Mana Cost Reduction; Overflowing Power +10% Arcane Damage; side Clear Focus: +15% Arcane Damage while above 50% Mana | Clear Mind +10% Cooldown Reduction; Deep Reserves +10% Mana Regen, +10% Mana from Orbs; side Wellspring: +10% Mana Regen | Archmage: +10% Arcane Damage, +7.5% Cooldown Reduction |
| Storm | Fleet Foot: +7.5% Movement Speed | Keen Eye +5% Crit Chance; Deep Wounds +2.5% Crit Chance, +15% Crit Damage; side Killer Instinct: +25% Crit Damage to enemies above 75% Health | Tailwind +15% Dodge Recharge; Slipstream +15% Dodge Distance, +2.5% Movement Speed; side Lightning Reflexes: +60% Perfect Dodge window | Tempest: +7.5% Crit Chance, +15% Dodge Recharge |
| Earth | Vitality: +20% Max Health | Stoneskin +5% Defense; Bulwark +5% Defense, +5% Max Health; side Unbreakable: +15% Defense while below 30% Health | Mending +20% Orb Healing; Deep Roots +10% Max Health, +10% Orb Healing; side Second Wind: regain 1% Max Health a second after 5 s out of combat | Mountain: +5% Defense, +15% Orb Healing |
| Balance | Coin Purse: +20% Gold | Plunder +10% Gold, +10% Arcane Crystals; Crystal Vein +15% Arcane Crystals; side Treasure Hunter: 10% chance boss chest gear is one rarity higher (up to Legendary) | Rabbit's Foot +5% Luck; Lucky Charm +5% Luck; side Blessed: +15% chance of rarer relic offers | Prosperity: +10% Gold, +5% Luck |

- **Boring on purpose (2026-12-25):** the nodes are plain stats; path A is the branch's main
  number, path B its utility, the side nodes conditional. Crit lives in Storm only. Giant Slayer
  brought Boss Damage back into the tree, and the Fluffy Unicorn relic was retired for it.
- **No crowns (2026-12-25, the user's call):** the tree is stats alone; relics are the build and
  carry every rule. Permanent power stays small and predictable. Rule crowns were built and
  dropped the same day as too strong (Executioner, Second Chance, Unshakable, Patron; Multishot
  and Echo Cast were never built), and Last Stand left with them. Each branch ends in a
  three-rank stat capstone. Multishot is free again to be a bow enchantment. Nothing on the tree is sealed.
- **Out of combat** (Second Wind) means no hit dealt or taken for 5 s.
- **Perfect Dodge window** (Lightning Reflexes) is the dodge's invulnerable window, 0.325 s, so
  the node lengthens the invulnerability too (0.52 s at full rank).
- **Points:** one per player level, 100 at most, so about three branches fill. Respec: one
  **Respec Token** (see Materials) hands every point back, in the hub, after a confirm box; Gold
  no longer resets the tree (2 Gold a point until 2026-12-21). Points are spent in the hub only.
- **Stats:** most nodes feed the gear stat keys the traits and races already use, added after the
  trait caps. New for the tree: Fire Rate, Bow Range, less slowdown while firing, Melee Swing
  Speed, Dodge Recharge, Dodge Distance, Perfect Dodge window and Melee Reach (stamped as the
  player's stat attributes), and the conditional nodes read by `DamageService`. Frost's tree Cooldown Reduction is 17.5% with the capstone.
- **The window:** a full-screen starfield with a rune star in the middle (the points left).
  Drag to pan, scroll to zoom toward the cursor (+/- and Centre buttons for touch), the tree
  leans with the mouse and the sky moves in parallax. Lines fill when a star is full; spending
  pops the star and a crown's first point bursts. A side panel shows the picked star with TRAIN
  (+1) and MAX.
- **Balance:** mobs pay for it (`SkillTreeData.MobScale`, carried over from the four stats and
  not yet matched to the new nodes). Known risk: swapping into Balance to farm.
- **Saved data:** `profile.SkillTree = { [nodeId] = rank }`. Migrations v15 and v17 (2026-12-25, the
  eight-node shape) emptied every saved tree: every point came back to spend, free.
- **Level cap:** designed for level 100; the cap is 30 for now, so 29 points: a whole branch
  (24) and a root and two points elsewhere, or two capstones by their shortest lines (24).
- **Still needed:** painted node art, a play-test, MobScale retune.

### Enchantment tiers

Every enchantment, weapon or armor, has three **tiers: I, II, III** (2026-11-13). The UI prints the
tier after the name ("Enflamed II") and the item panel, its hover tooltip, the gear chest card and
the trade card show that tier's real numbers in one short line, numbers first, for example
"+6% weapon damage. 20% chance to Burn." or "-5% damage taken." Whenever an enchantment is
rolled, its tier is rolled too: **I 60%, II 30%, III 10%**. The tier is stored on the item
(`enchantmentTier`); an item from before tiers reads as tier I, so no save was rewritten.

**No particles for now** (2026-11-13): no enchantment, weapon or armor, shows a visual on the
item. The weapon looks authored in Studio stay in GameAssets behind one switch
(WeaponEnchantFXController ENCHANTMENT_PARTICLES_ENABLED) so they can come back.

### Enchant Books (enchantment scrolls)

Players see them as **Enchant Books** since 2026-12-21 ("Enflamed II Book"); the code and the save
still say scroll (`EnchantmentScrolls`). What changed that day, overriding the older lines below:

- **Carried, not kept on pickup.** A book picked up in a run goes in the Run Bag (it takes no bag
  slot) and is banked on extraction like gear. On a death or a leave it spills as a public drop
  that a teammate can carry out.
- **Mirelle the Enchanter** (a new Lobby NPC, rig "Mirelle the Enchanter") applies them, free:
  pick a piece of gear, then a book that fits it (weapon books on weapons, armor books on armor).
  A book REPLACES the piece's enchantment after a confirm box ("The old enchantment is lost");
  the same enchantment at the same tier is refused.
- The bag's tab is **Materials** (it was Enchants); it lists the materials, then the books.

Gear **never drops enchanted** (2026-11-14). An enchantment arrives as a **scroll**: one of the ten
enchantments (five weapon; the five armor ones no longer drop or apply since 2026-12-25, when set bonuses replaced them) at one tier, named like "Enflamed II Scroll". The roll is
uniform over the ten, then the tier by TICKETS PER RELIC since 2026-12-08: a Common relic 100, a Rare 64, an Epic 52, a Legendary 30 (37 and 20 until 2026-12-25), each tier's weight being its tickets times its count of active relics (so 54 / 27 / 15 / 4 Common / Rare / Epic / Legendary with 26 / 20 / 14 / 6 since the quiet relics, 2026-12-25; 50 / 30 / 16 / 4 with 15 / 14 / 13 / 6 before, and a tier change never upsets a single card's odds; 40 / 20 / 10 / 5 for an hour that day, 45 / 20 / 27 / 8 from 2026-12-04; 60 / 30 / 10 with no Common before). **55 live relics since 2026-12-07: each element tree has 6 (1 Common, 2 Rare, 2 Epic, 1 Legendary), plus 18 Balance and 7 Cursed. Each tree's second relic of that day starts unlocked: Ghost Dragon (Blaze, back from the vault in the Phoenix Pet's place; renamed Phoenix 2026-12-08), Korblox Spell Book (Frost's Common, the Frozen Blue Ice Crossbow going to Rare), Mechatronic Spider (Venom's second Epic, Foul Poison Fowl going to Rare), Static Shock Sheep and Space Sandwich (Leland the Lolturtle in the Sandwich's place since 2026-12-08).** (The Phoenix went back to the vault that evening; the other four were vaulted with it for an hour.) 15 Commons: ten in Balance and one per element tree (Dragon's Flame Sword, Korblox Spell Book, Sparkle Time Hoverboard, Korblox Evil Eye, Earth Protection Orb). A Common relic's sparkle, on the floor and floating by its holder, is the Common tan. Sources, each rolled per player from that
player's own chest: **Boss chest** always 1, **Miniboss chest** 35%, **Coffin chest** 25%,
**treasure chest** 10%. In the world a scroll is a neon block in its
enchantment's colour, owned and picked up like a gear drop, and it is kept the moment it is picked
up (profile `EnchantmentScrolls`, a map of counts). The bag's **Enchants** tab shows owned scrolls as tiles, one per stack with its count and "Tier 1 / 2 / 3", in the tier's rarity colour (Rare, Epic, Legendary); selecting one shows its name, tier, effect, what it applies to and how many are owned on the detail pane. Picking one up shows no toast.
Applying one is Mirelle's job since 2026-12-21 (above).

### Materials

Account materials, kept in the bag's **Materials** tab with the Enchant Books (2026-12-21, profile
`Materials`, `MaterialData`). **No dungeon drops:** they come only from quests, the daily login
reward and special events. Every number here is untuned.

- **Trait Shard:** needed for every trait reroll at the forge (Gold alone no longer does it):
  1 / 2 / 3 / 5 shards for Rare / Epic / Legendary / Mythic, plus Gold by the item's level. Every quest pays 1 to 3 (half a shard per quest
  unit, at least one); the daily reward pays 2 / 3 / 3 on days 2 / 4 / 6.
- **Respec Token:** one resets the skill tree, the only way to. Every profile starts with one
  (existing players got one too); every day 7 of the daily streak pays one; a Robux product is
  wired but off until its Developer Product exists (`MaterialService.RESPEC_TOKEN_PRODUCT_ID`).
- Chest Keys were considered and dropped: gear chests are going, and Arcane chests are too cheap
  for a key to matter.

### Weapon enchantments

One per weapon: a stat plus an opener, hidden from the weapon's Damage and from Power. The **stat
is always on** while the weapon is equipped in either hand slot, whichever weapon is drawn, and
the two slots **add**: two Enflamed III weapons are +18% Weapon Damage. The **opener** fires only
from the weapon that lands the hit and does not stack: the tier's chance per hit, +10% per relic
held from that status's tree (up to 50%), times the gun's proc coefficient, plus the Status Chance
line. Spells have no enchantment opener; their statuses come from relics. The stored ids keep the
2026-10-31 names (Frostburst, Blight); the UI prints the new ones.

| Enchantment | Stat per weapon (I / II / III) | Opener (I / II / III) |
|---|---|---|
| Enflamed | +3 / 6 / 9% Weapon Damage | 15 / 20 / 25% Burn |
| Frostbite (id Frostburst) | +5 / 9 / 13% Arcane Damage | 15 / 20 / 25% Chill |
| Stormcharged | +3 / 6 / 9 Critical Chance | 15 / 20 / 25% Shock |
| Corrosion (id Blight) | +6 / 12 / 18% Status Damage (every Burn, Poison, Black Flame and Death Venom tick) | 15 / 20 / 25% Poison |
| Stonebound | 4 / 7 / 10% Damage Reduction | 15 / 20 / 25% Fracture |

- **Roll on drop (removed 2026-11-14, see Enchantment scrolls):** Rare, Epic and Legendary weapons each had a flat 20% chance (2026-11-05);
  Common and Uncommon never. Which one is uniform over the pool: Enflamed, Frostbite,
  Stormcharged, Corrosion, Stonebound; then the tier.
- An enchantment is what the weapon dropped with: the Blacksmith's Imbue left on 2026-11-02.
- Looter is gone. Saved Looter weapons became unenchanted (profile v4).

### Armor set bonuses (2026-12-25)

Set bonuses are back and REPLACE the per-piece armor enchantments below. Wearing **2 pieces** of one named
set turns its bonus on: one flat number, whatever the pieces' rarity or level. With three armor slots, one
set is active at a time and the third slot is free to mix. Data: `ArmorSetBonusData`; summed by
`ArmorEnchantmentService`, so the combat and economy consumers are unchanged.

| Set | 2-piece bonus |
|---|---|
| Enforcer Armor | Take 10% less damage (counts as Defense, inside the 75% cap). |
| Adventurers Tunic | +10% Gold and EXP. |
| Ruinseeker Armor | +10% Weapon and Arcane Damage. |

Armor enchantments still stored on a piece are ignored and hidden, armor scrolls no longer drop and cannot
be applied (ones already owned stay in the bag), and there is no profile migration. Fortune has no set.

### Armor enchantments (replaced 2026-12-25, kept for the record)

Replaced the armor set bonuses (2026-11-13). Each armor piece (helmet, chestplate, greaves) carries
its own. Until 2026-11-14 a piece rolled one when it dropped or came out of a gear chest (Rare and
up, 20%); now they come from scrolls (Enchantment scrolls, above). Armor enchantments have **no status opener**. The
same enchantment on several worn pieces **stacks**: three Protection III pieces are -21% damage
taken. Weapons never roll an armor enchantment and armor never rolls a weapon one.

| Enchantment | Per worn piece (I / II / III) |
|---|---|
| Explorer | +3 / 5 / 7% Coins and EXP |
| Protection | -3 / 5 / 7% damage taken (inside the 75% total reduction cap) |
| Weapon Mastery | +3 / 5 / 7% Weapon Damage |
| Arcane Mastery | +3 / 5 / 7% Arcane (spell) Damage |
| Fortune | relic rarity: +4 / 7 / 10 points Epic and +1 / 2 / 3 points Legendary, taken from Rare |

Fortune applies to every relic rolled for the wearer (vending machines, chest and event offers,
the Merchant's shelf, the Wheel), once, in the central relic roll. Its points are a share of the
odds table, never past what Rare holds, so no weight goes negative; a forced-rarity roll (the
Forge) is unchanged.

- **Test commands:** `/enchant <name | random | clear> [1-3]` on the primary weapon (hub and
  dungeon); `/armorenchant <name | random | clear> [1-3]` on every worn armor piece (dungeon);
  `/bonusstat <StatKey percent | roll | clear>`; `/weapon <name | list>` adds any weapon to the bag (dungeon); `/allgear [player | all] [rarity] [level]` adds one of every weapon and armor piece to a bag (both places); `/allspells [player | all]` adds every castable spell not yet owned (both places); `/scroll <name | random> [1-3]` drops that
  enchantment scroll at your feet (dungeon); `/gear` in the hub hands out an always enchanted
  weapon or armor piece at a rolled tier. A named enchantment without a tier is tier I; `random`
  rolls the tier unless one is given.

### Gear traits (gear lines, bonus stats)

Players see these as **Traits** (2026-11-14); "line" below and in the code is the same thing.
Secondary stats rolled into a weapon or armor piece. Like enchantments they never touch the shown
Damage / Health or Power; they change the hit, the heal or the cooldown. Spells roll none. Relics
never add a percentage to the player, so lines are the only flat stats in the game.

- **One pool (2026-11-02).** Every stat rolls on every piece, weapon or armor. Every line is
  yours while the piece is worn, Weapon Damage included (it belonged to the hitting weapon
  before).
- **Count by rarity:** Common 0, Rare 1, Epic 1, Legendary 2, Mythic 3 (renamed 2026-12-04). A full Legendary set is
  15 lines over 5 pieces; mid-game is 5 to 8.
- **Levels (2026-11-14):** every trait has three levels with fixed values: I is the range's low
  end, II its midpoint (whole percent), III its high end, shown as "+14% Critical Damage II".
  A roll is I 60% / II 30% / III 10%, the enchantments' odds, independent of Quality. Never two
  of the same stat on one item; the same stat on different items sums, up to its cap. Items
  saved before levels read, show and count as their nearest level (no data rewrite).
- **Reroll:** the Blacksmith rerolls ONE trait at a time into a new random stat and level for
  **Trait Shards plus Gold** (2026-12-21; see Materials): 1 / 2 / 3 / 5 shards for Rare / Epic /
  Legendary / Mythic, plus 5% of a run's Gold at the item's level whatever its rarity (about
  12 / 23 / 44 / 84 Gold at the four difficulties' levels), flat however often. (It was Gold only
  before, with a rarity factor.) The other traits stay; the new stat is never one the item already has.
  Untested balance lever.
- **Caps are about four top rolls.** Five pieces are worn, so a stat can sit on five items; the
  fifth copy is wasted, so a set that chases one stat on every piece is no better than one that
  spreads. At the caps a pure-offence set is about +80% damage on grunts and +150% on bosses, a
  pure-defence set about +60% effective health: a little under one tier, so lines decide how
  comfortable a tier feels while Power still gates it. (The Blacksmith's line reroll left on
  2026-11-02 and returned as the trait reroll above on 2026-11-14.)

| Line | Range | Cap | Reads |
|---|---|---|---|
| Weapon Damage | +3 to 8% | 30% | every weapon hit |
| Arcane Damage | +3 to 8% | 30% | spells |
| Critical Hit Chance | +3 to 7 pts | 25 pts | on the 10 base |
| Critical Damage | +8 to 20% | 60% | on the 1.75x base |
| Boss Damage | +5 to 12% | 40% | hits on the floor's miniboss or boss |
| Health | +4 to 8% | 30% | max health |
| Damage Reduction | +2 to 5% | 20% | every hit taken |
| Movement Speed | +2 to 5% | 15% | base walkspeed |
| Cooldown Reduction | +3 to 8% | 30% | spell cooldowns |
| Mana Regen | +5 to 15% | 60% | the passive tick |
| Luck | +5 to 15% | 60% | every rarity above Common is that much more likely on gear drops |
| Fortune | +5 to 15% | 60% | run Gold (Coins), never Crystals |

Every reduction together (Slateskin, Stonebound, lines, Protection armor, shrine) caps at 75% of a hit.
Status Chance, Mana Cost Reduction, Orb Potency, Gold Find and Dodge Recovery left the pool
(2026-11-01 and 11-02); saved lines with those keys are ignored.

- **Post-launch, after the first test:**
  - **A Staff weapon type** whose mana-free bolt deals Arcane Damage, so a mage's Power is their
    staff. Only if testers ask to be a pure mage; Minecraft Dungeons never did this.

## Economy and the Blacksmith

- Currencies on the profile, never inventory items: **Gold**, **Arcane Crystals** (was Forge Ore)
  and **Gems** (in-run only).
- **Gold buys Power:** Blacksmith upgrades cost Gold only. The old Ore share is folded into the
  Gold price so runs-to-max per tier is unchanged. Prices are runs-to-max times what a run of the
  item's tier really pays (coins plus gear sales; since 2026-12-12, see A normal run). Early upgrades are guaranteed; failure, if any,
  never destroys or downgrades.
- **Arcane Crystals buy spells:** Arcane Chests are priced in Crystals, and Crystals can be fed
  straight into an owned spell as rank XP at a worse rate than the chest's expected value.
  Crystals come from ore veins, chests, bosses and higher difficulties.
- Selling gear refunds 50% of its Gold upgrade spend. Sales pay Gold only.
- Run income per tier (coins 150 / 300 / 600 / 1,200 across chests, grunt drops and treasure
  chests, gear sales on top; Crystals 50 / 100 / 150 / 200) with pots and crystal veins each up to
  a 20% bonus on top.
- Breakables (barricades, crystal veins): an arrow or bullet counts as one hit, the same as a melee
  swing (2026-12-05; half a hit before, so twice the shots). A spell breaks a barricade outright.

## Arcane

- Permanently owned active spells; **2 equipped** before a dungeon.
- **10 spells per dungeon: 4 Common, 3 Rare, 2 Epic, 1 Legendary** (2026-12-04; 5 Rare, 4 Epic, 1 Legendary before, no Commons). Runegrove: Wind Bomb, Fire Blast, Chidori, Mystical Palm (Common); Lightning Shatter, Shadow Clone Barrage (Rare); Rasenshuriken, Water Dragon (Epic); Susanoo Armor (Legendary): 9 in the chest since 2026-12-08, one Rare short. The player's Water Dragon runs 45 studs, or 54 when it reaches no enemy (2026-12-08; the first enemy it reaches brings the end back to 45). Eight Trigrams Rotation (Rare) left the chest that day until its VFX is redone; Divergent Fist and Hollow Purple stay out of the chest too. The Crystal chest rolls 55 / 30 / 14 / 1; a duplicate gives 90 / 60 / 100 / 500 XP and a Rank costs 50 / 60 / 75 / 100 times the current Rank (Common 50 / Rare 75 XP a duplicate until 2026-12-13: a given Rare maxed in ~247 pulls and a Common in ~335; now a Common maxes first, ~190 pulls, then a Rare ~300, an Epic ~500, the Legendary ~1,000). **Domain Expansion (Frostveil) is the first Mythic spell** (2026-12-13), outside the 4 / 3 / 2 / 1 chest split: 60 Mana / 45 s / 18 slashes of 50 (900) to everything in its domain. Fixed rarity and identity per spell. **Balance pass, 2026-12-04 (Mana / cooldown / damage at Rank 1; the pool is 100 Mana, back at 2 a second):** Wind Bomb 25 / 5 s / 150; Fire Blast 20 / 5 s / 125; Chidori 25 / 5 s / 180 (150); Mystical Palm 35 / 25 s / heals up to 32% max health; Eight Trigrams Rotation 25 / 12 s / 90 and reflects for 90 (75); Lightning Shatter 30 (25) / 7 s / 3 x 100; Shadow Clone Barrage 30 / 12 s / 30 hits of 8 (6); Rasenshuriken 35 / 9 s (7) / 6 x 25 + 200 (6 x 20 + 180); Water Dragon 35 / 10 s / 60 passing + 200 (180); Susanoo Armor 50 / 35 s / up to 5 x 200 at half damage taken, up for 20 s (a debug 8.9 s until 2026-12-13, which left time for about one smash). Every free-cast test value is gone from the ten. **2026-12-08:** Water Dragon's cast is 1.15 s (0.85), its dragon rising 0.3 s longer before it dives; it and Mystical Palm play the hand-seal jutsu sound Fire Blast, Lightning Shatter and Shadow Clone Barrage play (so does the Runic Executioner's dragon wind-up, once per wind-up); Mystical Palm's nature ambience is half as loud and its lotus Pulse goes off 0.25 s sooner.
- Power = base values + internal coefficient + source dungeon's tier + Arcane Rank.
  **Player level never scales Arcane damage.** Spell rank scales spells and nothing else; it is
  not part of the player's Power number.
- **Arcane Chests**, one per dungeon, sold by the **Arcane Trainer** in the Hub: standard for
  Arcane Crystals, premium for Robux (Runegrove 25) that is always Epic or better (Epic 90 /
  Legendary 10). Each gives one spell from that dungeon's pool.
- Reveal: chest opens, an **Arcane Scroll** themed to the dungeon floats out and unrolls, the spell is
  added to the **Arcane Index** at Rank 1.
- Duplicates give Arcane XP to that exact spell (Common 90 / Rare 60 / Epic 100 / Legendary 500 a
  copy); **Rank cap 10**. Rank 1 deals base damage and each Rank after adds 50% (Rank 10 is x5.5). Rank 1
  to 2 costs Common 50 / Rare 60 / Epic 75 / Legendary 100 XP, each later step that times the current Rank.
- **Rarity damage bonus** (2026-12-13): lower rarities max sooner, so a spell's rarity multiplies its
  damage at every Rank: Common +0%, Rare +5%, Epic +10%, Legendary +15%, Mythic +20%.
- A duplicate of a max-rank spell **refunds 75% of the chest's price**. (Arcane Dust was cut on
  2026-10-30.)
- Post-launch: high ranks gain a perk beyond numbers (an extra projectile, a longer zone, a shorter
  cooldown), as Minecraft Dungeons does with artifact rarity.

## Dungeon Mastery

- **Dungeon Mastery**, per dungeon, levels 1 to 30, never resets. XP from clears, bosses,
  difficulty, elites, challenges, Keystone Trial. Rewards are only Gold, EXP, Arcane Crystals
  (every third level), titles, aura cosmetics and other cosmetics (milestones at 5, 10, 15, 20,
  25, and a title plus mount at 30; a milestone pays both Gold and EXP). A level pays at most two
  currencies: a milestone on a Crystals level pays Gold and Crystals. **Never combat power or
  drop rate.**
- **Wardrobe** (hub menu, 2026-10-31; built, its button held back until the cosmetics are ready
  to show): every cosmetic the player owns, a tab per kind (Titles,
  Banners, Cloaks, Mounts; armor, weapon and aura skins later), one worn per kind. Banners and
  cloaks are worn on the back in both places; a mount is summoned in the hub (M, or the Wardrobe's
  button) and carries the player faster. The three Runegrove pieces are placeholder models.

## Hub (Lobby place)

Each Realm has a Hub town; Realm 1's is a floating settlement above the clouds. Points of interest:
Merchant (sell), Blacksmith (upgrade), Arcane Trainer (chests), Guildhall (guilds), Travelling
Salesman (rotating cosmetics), Realm Gate, and the **Keystone Portal** as the central landmark and
main dungeon queue.

## Slow motion

A server-wide time scale for cinematic beats (2026-11-01). Everyone in the server shares it, the
triggering player included. Two beats ship with it: the kill that clears a Combat room (a quarter
speed for 0.35 s and 0.25 s back to normal, about 0.65 s in all since 2026-11-19 (it was 0.8 s
held, about 1.2 s); the vending machines drop during it) and an encounter death (a
quarter speed for 1.5 s on the Boss, 1 s on a Miniboss, through the body's fall; the chest drops
once time is back). `TimeScaleService:Slow(scale, holdSeconds)` fires one from anywhere on the
server; `/slowmo <scale> [seconds]` for testing.

What slows: everything on the game clock (`Shared/GameClock`): the mob sim and legacy mob AI,
attack wind-ups and recoveries, hitbox telegraphs, statuses and shields, cooldowns, projectiles,
the dodge, relic gimmicks, drops and relic FX movers; and on every client, animation tracks,
particle emitters, gravity and the player's walk and jump. Sounds keep their pitch; the mix is
muffled (highs and mids down) for the beat instead, the way films do it. Not slowed: beams and
trails (no time scale in the engine), physics velocities already in flight, TweenService tweens
started before the beat (gameplay tweens use `GameClock.Tween`), the camera, UI, and real-time
windows (the revive timer, offers, gate countdowns).


## Enemies (Runegrove direction)

Stonehorn Boar (melee), Rootfang Wolf (fast melee), Thornshot Shaman (ranged), Runebark Sentinel
(tank), Briarhorn Caribou (support and healer). Readable silhouettes, stone, wood and foliage,
restrained glowing runes.

**Layer bosses:** Layer 1 the Runic Executioner, Layer 2 the Runic Executioner again with red leaves (2026-12-25: the Puppeteer is unfinished and out of the rotation until it is done; its notes below stay for when it returns), before that the **Runic Puppeteer** (2026-12-16;
reworked 2026-12-20 into a ranged summoner who backs off to 15-25 studs between moves), Layer 3
the Nine Tailed Beast. Hard and Nightmare add moves to the other two. **The Puppeteer's kit
(2026-12-20), every move on every difficulty, harder higher up:** his gimmick, **Puppet Theater**, at
66% and 33% health: he vanishes to the arena's centre, immune ("Invulnerable!" on hits) and
channelling (a red stream round him), and puppets drop in (one more than the party, 2 to 5; 600
health, +50% damage, no flinch), each on a red chain from the exit gate's chain VFX; a chain snaps as
its puppet falls, and when the last falls he can be hit again (no timer). **Senbon Storm**: a 70
degree, 28-stud cone welded to his front, 5 / 6 / 7 volleys while he turns to track the nearest
player. **Hidden Blade**: a 10 x 14 box in front of him, twice a boss hit, up close. **Summon**: a red
rune sign (the Mystical Staff's sigil) near each player and a floor mob fades in on it, 2 + one per
player a cast (5 at most), 6 + 3 per player alive (15 at most). **Chakra Pulse**: 3 / 4 / 5 waves of
rings rolling out 25 studs from him. **Puppet Clones**: 2 / 2 / 3 copies of him appear either side of
his target and all fire the Senbon Storm with him; one hit pops a copy. (Before: the Puppet Guard at
90 / 60 / 30%, the Thread Lash, Needle Fan, Wire Snap, Tangle Snare and Needle Spiral.)
**The Runebark Executioner (2026-12-22):** the Runic Executioner is on his final skinned rig and
animations (off the old R6 rig). **Intro:** his cleaver starts planted in the floor; his entrance
plays 1 s into the camera's pan onto him, with its own sound (9067394653), and a sound as he tosses his cleaver (113000389487934) and as he
catches it (120830608643228) (it played off screen before), the camera holding until it ends,
as he drags the blade up, pulls it free and catches it.
**Cleave:** always all three swings (2 to 4 on Nightmare before): the first quicker (wind-ups
1 s and 0.8 s; the second was 0.55 s, 1.5 times as fast as authored, until the same day: it looked
off), each follow-up carrying the animation on and turning him onto his target over 0.2 s (he
snapped round before), the third an overhead slam (1.23 s wind-up) that lands 8 studs ahead in a
12-stud-radius circle for 1.5x the Cleave's damage, with a crater (Lightning Shatter's ground
fracture, two rings of plates out to 12 studs that stay up 3 s); its burst is the sweeps' slash
turned on end, a vertical arc in front of him, and it plays his Pounce Stomp's ground smash with the
swing sound. All three swings' slashes are 20% bigger (scale 1.632, 1.36 before); his blade sticks in the floor for a natural opening
(he keeps his super armor). **Pounce Stomp:** he lands 8 studs short of his target so his blade comes down on them: the
circle (14.4 studs in radius: 11 before, 18 earlier on 2026-12-22), the 22-stud crater and the ground smash (louder, 0.9) are
where the blade lands, not under him. **The slam** shakes every camera (Medium) and its ground smash
plays at 0.9. **Turning (2026-12-22):** he turns onto his target over 0.45 s as an attack starts
and 0.3 s between swings, eased, never snapping, his idle playing under every attack so he never
shows his bind pose. A light, brief shake (BossLaugh) runs as he laughs in his intro, which starts
0.6 s into the camera's pan (1 s before); the toss and catch sounds play 0.5 s before their markers,
at volume 1.2. Every mob animation is fetched by each client at join, and his death holds on its
last frame instead of fading out first. **Later on 2026-12-22:** his turns are drawn by every client
(announced on the mob, eased each render frame; server-written and physics turns both juddered),
his turn to face you after the intro included; the slam hits for 2x a sweep and both the
slam and the Pounce Stomp push 8 studs (the Sentinel's Shield Bash); the Pounce Stomp's crater is
12 studs, the slam's (22 scattered its debris); he chases after 60% of his moves for 3 to 5 s
(40%, 2 to 3.5 s before) and his cooldowns count from a move's end, so he walks in between Water
Dragons; a miniboss's or boss's highlight is occluded (drawn through the floor, it showed his
buried cleaver), and they get no behind-a-wall layer (occluded, it tinted the visible body white).
"/noattacks" (Studio) toggles every mob's attacks off, so they only chase. "/skills" opens the skill tree in Studio, in either place. **His craters (same day,
rebuilt):** Lightning Shatter's square floor plates (rising out of the floor and sliding outwards,
then shrinking back into it after 3 s), laid as a crater: an even ring at the rim, each plate seated
on the floor below it with its inner edge raised, a smaller inner ring and a couple of strays past
the rim. 10 studs across the radius for both craters (12 before; scattered at random, some
floating, at first).
**Pounce Stomp's leap and landing (2026-12-23):** his arc's height scales with the leap, 9 studs
for a 30-stud leap, from 3 for a hop onto a player beside him up to 13 across the room (9 at any
length before), and every player's camera takes a heavy (Large) shake as he lands.
**Pounce Stomp's look:** his Cleave slam's downward slash, 20% bigger, 0.15 s before he lands,
where the leap puts him (the Nine Tailed Beast's stomp before; it first played back where he
jumped from, since the leap is drawn by the clients). **His run's arms (same day):** re-posed on
every client over the artist's clip (MobData runPose): the left elbow held well out from his
side (the upper arm raised out), looser, the fist pushed out and closed round (knuckles curled
more, middle joints less, held still), the right elbow out and the arm back so the cleaver leans
across his back over his shoulder, kept in his hand; it fades with the run, so his moves play as authored. The craters' debris sits on the
boss room's floor (it searched the terrain only and found none before). **Death:** he
drops to one knee, pinned where he fell (he sank into the floor before), holds the last frame and
dissolves 5 s after he dies over 1.5 s, as other mobs' bodies do (7 s, then 2 s, before; 2026-12-22). **No ground dust on him at all** (the user's call,
2026-12-22), so his attacks read: the craters are debris alone. **Every move plays out:** each swing and the Pounce Stomp play to the end of their
animation and blend into idle over 0.3 s, and he waits for that before he runs or attacks again.
**Blending (same day, as the players' weapons do):** his idle loops under everything and is never
stopped or restarted; his run fades in and out over it in 0.25 s and his moves fade over both, so
his bind pose (a T-pose for a frame as a Cleave started) never shows. **His slam's wind-up** is
bigger: as the cleaver goes over his head before the third Cleave he leans back and reaches further
up and back (eased in and out before the blade lands; the slam itself is the clip's). **His
craters:** the Pounce Stomp's is wider (18 studs to the slam's 14; 13 and 10 before 2026-12-22,
when they looked small): a chunky rim of big slabs buckled up 30-45 degrees, and five chunks
thrown on a real arc that bounce once, then slide and roll to a stop, each with a soft white
streak as wide as the rock and the floor's own texture (shockwave rims keep the smaller plates).
His hit flinch plays only while he stands (it is skipped on the run and cut when he sets off;
Movement priority, under every move; it played over his run before, 2026-12-22); their plates never take the
colour of an invisible part (a room's yellow PrimaryPart coloured one), and they settle back into
the floor over 1.1 s, sliding down, shrinking to half and fading, instead of shrinking away in
0.5 s. **With everyone down or dead** a miniboss or boss stands where he is instead of roaming.
**A player's death marker is a grave again** (2026-12-22, the user's call): a stylized headstone
(Tripo) rises out of the floor where they fell, their name over it up close; the soul wisp is gone.

**Enemies in a boss fight (2026-12-26):** 5 s after a boss's or miniboss's fight goes live (its intro over), and every 60 s after that, a small group of the floor's own enemies, at their normal strength for the difficulty, spawns at the room's own SpawnPoints attachments, the way a combat room's enemies do (every boss and miniboss room has six): 2 solo, +1 per extra player, 5 at most. A new group only tops the last one back up to that size. He does not cast it and his moves go on. They drop Orbs and count as Takedowns, so takedown relics work in boss fights, but roll no gear, and they go when he dies; none spawn once he is dead. (On a clock since later on 2026-12-26, the user's call; at 75 / 50 / 25% of his health before. The old timed miniboss waves were emptied 2026-12-04 for pulling the fight off the boss.)

**A boss's death (2026-12-26):** on the killing blow the colour drains out of the world for a moment and one hair-thin white line is drawn across the whole screen through the boss, hangs a beat, flares and is gone. Then the screen itself splits along the cut (2026-12-27): a picture of the screen, as two panels either side of the line, snaps apart along it over black, drifts and fades back to the live game. About 1.0 s after the blow a gold rule fades in and draws outward from the middle, his name fades in slowly above it, then "VANQUISHED" in the quest gold below it: wide-spaced capitals, a soft shadow, no plate, stroke or gradient (the first pass had them and read as generated). It holds about 2 s and fades. The kill has one sound, the slash's; the title is silent. Bosses and minibosses alike. No confetti.

**The start barricade's ward (2026-12-26):** the floor's first barricade cannot be broken, behind a pale force field, until the party is in. A normal run: until every player the run was made for has landed, or 25 s after the first one did, with a billboard reading "Waiting for Players (2/4)...(18)". The first-run tutorial: until every player has taken their first relic from the starter vending machine, no clock. Later floors wait only for the players alive and still in the run.

**The Executioner's opener (2026-12-26):** both Executioners start a Water Dragon the moment the intro releases them, whatever the roll and the chase say (he stood about 2 s first).

**A fallen boss's body:** it starts to dissolve 0.15 s after the death cutscene's camera leaves it, during the pan back to the player (2026-12-25). It stayed through the whole cutscene and 1 s more for part of 2026-12-27; put back the same day, because the longer hold showed the last frame's bent sword wrist.

**Ban Hammer's drop (2026-12-27):** the falling hammer carries none of its display model's Legendary particles; on landing it squashes, rebounds past its height and settles (a damped wobble over 0.5 s), then fades out eased over 0.6 s.

**The boss queue pad's ring (2026-12-27):** the pad before a boss or miniboss room wears the Lobby queue pads' ring (GameAssets.VFX.AuraRing_Pad: rays, floor glow, the same two particles), scaled so its rim sits exactly on the pad's 5-stud edge. Washed out later that day: a pale lilac disc, mostly see-through, under a slightly deeper lilac ring whose glow is boosted and whose particles are three times the Lobby's rate and bigger. When the countdown ends for a fight the pad stays until the screen has faded to black.

**Codex monsters (2026-12-26):** a monster is listed, and its "New Monster Discovered!" toast shown, on the player's first takedown of it, not on the first hit; until then it reads "???".

Runic Executioner, Hard and up (2026-11-02): **Never invulnerable in a fight (2026-12-04):** a miniboss or a boss can be hit through every move, Tidal Requiem and the Spirit Orb included (both made him untargetable before); killed mid-move, the move is called off at once and nothing already warned goes off (the Spirit Orb shrinks away, its safe zones and the turned contrast fade). Only cutscenes (the intro, a phase change) and the moment he is vanished for Mist Ambush still shield him. A mob's white attack highlight now stays on through hits and heals (their red or green flash is not drawn over it). **Tidal Requiem** (2026-12-03: each wave warned for 1.4 s, 2 s before, with a 0.3 s breather, and its dragons 15% faster), three times a fight, as his health first falls to 75%, 50% and 25%, never sooner than 15 s after the last one ended (2026-12-05: a threshold crossed mid-move waits instead of chaining) (on a clock until 2026-12-02: an opener 2 to 5 s in, then every 25 to 35 s; the Water Shark Barrage left the game the same day, so Nightmare has the same moves as Hard, each harder: the Cleave is 2 to 4 sweeps, the Water Dragon Bullet runs 15 studs further, the Ambush circle is 35 studs across against 25 and the Tidal dragons fly 20% faster). **Boar and Wolf (2026-12-02):** the placeholder zombies "Walker" and "PotHead" are now the **Boar** and the **Wolf**, on their own skinned rigs and animations (idle, run, hit, spawn, death; the Boar plays its charge animation for the whole attack, the Wolf pounces and bites as it lands). They die with their death animation and no ragdoll. Saved Codex entries carried over (migration 10). **Boar (was Walker; 2026-12-02, mob rework):** its swing is now a boar charge, 22.4 studs in 0.7 s (32 studs a second) after a 0.75 s wind-up, and the mob itself is the hitbox. **Wolf (was PotHead):** its double slash is now a pounce: a 7.5-stud-radius circle opens on its target, it leaps onto it over the last 0.5 s of a 1 s wind-up and bites everyone inside. **Healer (2026-12-08):** now a caribou, its own model and animations, the same fight: it plays its Heal on a cast at its allies and its Swipe on a cast at a player. It heals first: while an ally near it is hurt it walks to them and heals; with nobody to heal it drops its square (10 x 10, 8 x 8 before) on the player and circles them between casts like the Shaman, breaking off the moment an ally is hurt (no more 35% roll to hit the player with allies hurt). The Sentinel and the Shaman (7.9 studs) were shrunk 15% the same day; the Sentinel was made 20% bigger again on 2026-12-09 (10.4 studs, 8.7 before). **Sentinel (was the Robombie; 2026-12-08, its own sword-and-shield model and animations, the same fight):** two attacks, standing still for both: a Sword Slam (8 x 16.2 strip ahead, 18 long until 2026-12-10; since that day a straight overhead chop to the floor with a 4.5-stud lunge and a sword 20% longer, picked two times in three since that day, 25% more damage, 1.3 s wind-up) at range, and a Shield Bash (14 x 10 box in front, a 3-stud lunge since 2026-12-10, shoves the player 8 studs back without a ragdoll, 0.9 s wind-up), picked at random each attack wherever the target stands. **Nine Tailed Beast (2026-12-02, the final boss; no model or animations yet, effects on the Claw Swipe, Pounce Stomp, Tail Barrage and Spirit Orb since 2026-12-03):** Easy has the Claw Swipe (three 22 x 16 boxes in front of him since 2026-12-03; two 120-degree, 18-stud cones before: left to right, right to left, left to right), the Orb Spiral (2026-12-03, in place of the Orb Volley and, before it, the Tail Sweep: he charges for 2.5 s, then throws 45 of the Shaman's orbs one every 0.05 s, each 22.5 degrees round from the last, about 2.8 turns in 2.25 s with each turn starting 7.5 degrees further on (2026-12-05; 60 orbs 18 degrees apart in three turns, each turn 6 degrees on, before); an orb flies until it meets a wall, at the Shaman's 15 studs/s with no lane drawn, hits anyone it reaches and deals half his damage) and the Pounce Stomp (he leaps onto an 11-stud-radius circle on a distant player); Normal adds the Tail Barrage (nine 6.5-stud circles under the players, one every 0.45 s); **the ladder moved the evening of 2026-12-03: the Orb Spiral is Hard and up (not Easy), and the Closing Rings are Nightmare only, so Easy has the Claw Swipe and the Mist Ambush alone.** **2026-12-04: the Closing Rings are on EVERY difficulty (four bands; five on Nightmare until 2026-12-05, four on every tier since), so Easy has the Claw Swipe, the Mist Ambush and the Closing Rings.** Hard added the Closing Rings until then (2026-12-03: four 9-stud bands about him, a disc under him and then each band outside the last, one going off every 0.6 s, 1.1 s after its warning); Nightmare adds no move (a fourth swipe, twelve barrage circles, a third turn of the spiral, 60 orbs (80 before 2026-12-05); a fifth ring until 2026-12-05). His gimmick on every difficulty is the **Spirit Orb**, at 75%, 50% and 25% health: he goes to the centre untargetable (leaving and landing with the Runic Executioner's jump and landing effects and sounds), charges (particles on the floor round him and a placeholder orb growing over him; on every screen the world's contrast turns inside out to -2 as it builds, under a low rumble, and snaps back behind a white flash and the strongest shake in the game as the orb goes off on the floor at his feet), the whole floor fills as a hit, and safe zones appear only then (he then stands spent for 2.5 s, hittable again; and a hit on any invulnerable enemy shows the attacker "Invulnerable!" over it), one per player (green; each carries the usual orange location marker, pulsing softly, for the whole charge, with an arrow at the screen edge when it is out of view). Outside one a player takes 40% of max health on Easy, 70% on Normal, and dies on Hard and Nightmare; the charge is 5 s on every difficulty (2026-12-03, to match its sound, whose explosion is 5 s in; 5.5 / 5 / 4.5 / 3.5 s before) and the zone radius 11 / 10 / 9 / 7. **Between attacks (2026-12-02):** a regular mob with a target no longer wanders off after an attack. It circles the target well inside its own attack range (55% to 80% of it; the Shaman (was the Wizard; 2026-12-08, its own staff-carrying model and animations, the same fight), range 50, as if it were 25), facing it, at 45% of its walk speed, drifting in and out and never standing still, then attacks from where it stands when its rest is up. The Healer still flees. **Attack turns (2026-12-19, every difficulty):** at most 2 regular mobs attack one player at a time with melee, and 2 with ranged attacks; the rest circle just outside the fight (95% to 125% of the reach the circling above uses), facing the player, and step in as a turn frees. A turn held 5 s without an attack lapses. The Healer never waits. **Flank and cut off (2026-12-19):** a melee mob that takes its turn within 25 studs first walks round (in at most 1.2 s) to the player's most open side, away from the other attackers and towards the player's sides and back, before it attacks; a chasing mob further than 8 studs out aims where a running player will be (up to 0.8 s and 12 studs ahead), not where they stand. **Old R6 rigs (2026-12-19, while the artist reworks them):** the Shaman, the Healer and the Nine Tailed Beast (and the Runic Executioner until 2026-12-22, now on his Runebark rig) spawn on their old R6 rigs with the zombie's animations (and ragdoll on death) until each is switched back to its new rig (MobData USE_NEW_RIG); the Boar, the Wolf and the Sentinel keep their new rigs. **Spacing:** mobs do not collide with each other; a mob never picks a spot another mob stands on or is heading to (1 stud clear between bodies), and one left standing inside another steps out. **Spawn:** a mob holds still for 1.5 s after spawning. **Boss attack picks (2026-12-02):** a miniboss or boss that has committed to an attack and not fired it within 2.5 s drops it, leaves it out of the roll for 3 s and picks again. The Nine Tailed Beast's Tail Sweep fires from 14 studs (11 before). **Encounter adds (2026-12-04):** none. A miniboss fight and a boss fight are the encounter alone on every difficulty (both had small mobs trickling in on every tier until 2026-12-02; then both only on Nightmare; on 2026-12-03 the miniboss fight alone, on every tier). **Hit pushes (2026-12-02):** every mob melee or body hit shoves the player back on their feet: 4 studs from every mob, and 8 from the Sentinel's Shield Bash; projectiles and the miniboss's dragons do not push, and a pushed player cannot be pushed again for 0.5 s. **Players are never flung (2026-12-08):** a push gives way to a wall, and a player never rises faster than 30 studs/s or moves faster than 150 studs/s across. **Move swap (2026-12-03):** the Runic Executioner and the Nine Tailed Beast traded the Hidden Mist Ambush and the Pounce Stomp, with their hitboxes and effects; when each mob fires its move and what it hits for did not change. Read "Mist Ambush" for the Executioner below as the Pounce Stomp (an 11-stud-radius circle on the farthest player, he leaps onto it), and "Pounce Stomp" for the Beast as the Mist Ambush (he vanishes, a 25-stud circle, 35 on Nightmare, follows the target and he drops onto it). **Mixing moves (2026-12-03):** a miniboss or boss never throws the same picked move twice running when anything else can be thrown, and the ranged moves (the Water Dragon Bullet, the Orb Volley, the Mist Ambush) have no minimum distance any more, so a player standing close gets them as well as the melee. The Executioner's Pounce Stomp reaches as far as his dragon (45 studs, 60 on Nightmare) and carries the Mist Ambush's sounds. **Runic Executioner pacing (2026-12-02):** the Mist Ambush comes 12 to 20 s apart with no quick repeat (2026-12-03; 5 to 14 s with a quick repeat one time in four before), and he throws the Water Dragon Bullet from 8 studs out (15 before). After two attacks in five he holds his ranged moves for 2 to 3.5 s and chases instead. He leaps to
the arena's centre, untargetable, and the floor splits into 10-stud lanes; Water Dragon strips
sweep the odd lanes, then the even, then the odd (1.4 s first flash, then 1 s apart), 8 base
damage a hit. (2026-12-08: each of his dragons, these and his Water Dragon Bullet, raises the
player's Water Dragon cast aura round him, sized to him and in his dragons' red: since later that day it rises as his
wind-up starts and fades 0.2 s after the dragon is let go, one aura however many dragons the move lets go. In the
Tidal Requiem it loops, rising again and again, for the whole move, and fades once the move ends or he dies.)

Tier scaling (2026-11-02): one health ladder for every mob, ×1 / 3 / 9 / 15 (Easy, Normal, Hard,
Nightmare), on base rows grunt 175, Elite / Support 210, Tank 285, Miniboss 1250, Boss 2500. The
per-archetype swing-count ladder of that morning was replaced after Hard and Nightmare played too
soft; with a tier-matched Common sword at median quality, grunt / elite / tank now take about
5 / 6 / 8 swings on Easy, 9 / 11 / 15 on Normal, 19 / 22 / 30 on Hard and 24 / 28 / 38 on
Nightmare. Damage ×0.75 / 2 / 4 / 6 by tier; base
hits grunts 5, Tank 6, Miniboss Cleave 8 / Ambush 9 / Water Dragon 10 / Shark Barrage 10. All from the first
play-test, 2026-11-01: Hard with a Level 1 sword +4 cleared easily, grunt hits barely registered,
the Miniboss and Boss felt right. Hard grunt now 1800 HP and a ~25 hit; a ~200 HP player dies in
~8 grunt hits. The survival sim reruns next.

## Art and production

- Locked direction: **Painterly Arcane Fantasy**. Stylised, painterly, on light Roblox-friendly
  geometry. Every environment layers the Ancient Spire (pale stone, aged gold, cyan arcane energy),
  Nature, and a medieval Civilization layer. Technology reads as ancient magic, never cyberpunk.
- Rooms: gameplay shape first, then a landmark readable from the isometric camera, then decoration.
- Scale through systems and reuse: weapon classes, rigs, animations, modular environments, VFX
  frameworks, procedural layouts, the relic system.

## Roadmap to the first test

1. Currencies: Forge Ore becomes Arcane Crystals; upgrades Gold-only; chests priced in Crystals;
   direct-feed; migration.
2. Power: computed, stamped, shown on nameplate and tier select; warning gate; relic scaling reads
   Power instead of player level.
3. Death keeps gear.
4. Relic refactor: the 45 above, NC/C gating, tree-first roll, every proc and DoT on Power;
   auras dormant until the Wardrobe wears them. (Done 2026-10-31; Duos shelved.)
5. Mob re-solve against the new damage composition. (First-order ×0.8 done 2026-10-31.)
6. External play-test: 10 to 20 players, half on phones, no explanations. Then the 30-day freeze.

After the test: gear secondary lines, Staff weapon type, aura variants for Robux, rank perks,
the shelved relics as a rotation.

## Open design points

- The GDD's Arcane Chest section still says eight spells split Common 3, Rare 2, Epic 2,
  Legendary 1. The rest of the GDD says 10 spells, 5 Rare, 4 Epic, 1 Legendary, no Commons. The
  5/4/1 split is assumed; Runegrove's authored pool is still work in progress.
- Gold is the currency name everywhere (the code's old Coins was renamed 2026-09-25).
- Unresolved tuning: failure chances on late upgrades; the exact Crystal price of an Arcane Chest
  and the direct-feed rate; Earth's numbers once Nightmare is tested.
- Explicitly postponed: Fate Cards.
- AFK auto-play v1 is the first post-launch update (2026-12-08): while the player stays connected,
  a bot plays a dungeon's Easy floor with no boss for a capped share of Gold, Crystals and gear,
  and nothing else progresses. Spec: `Docs/AfkAutoPlay.md`.

### 2026-12-27 changes (relic tray, queue pad ring, start barricade, markers)

- **Relic tray buttons.** Selecting a relic shows no button ("Bound" and a masked "???" before). An event that acts on a relic shows its one action while its session is open (the Forge's Reforge, the Shrine's Unbind). A Bag piece keeps its Drop. Relics are never dropped.
- **Boss queue pad ring.** Its sparkles and flares are emitted by each client one at a time, at random points of the rim and at random intervals, as the Lobby's rings are (fixed points on a steady rate before).
- **Start barricade.** The force-field box is gone. It wears the exit gate's own hold look: the same dark highlight and the same billboard text colours as a gate waiting for players (a pale blue-white highlight and text for part of the day). Tutorial text: "Claim a Relic first" with one to three dots counting up. Normal runs keep "Waiting for Players (n/m)...(s)".
- **Markers.** In a normal run the next-gate marker is hidden until the start barricade's ward lifts (everyone landed, or the 25 s clock). In the tutorial the marker sits on the vending machine to claim from and on the Arcane Crystal to break, in the next-gate marker's place; the guide trail leads to the same target.
- **Runic Executioner.** His Cleave's second sweep lands 0.1 s earlier (wind-up 0.9 s, the swing scaled with it).

### 2026-12-28 changes (revive)

- **Revive landing hit.** It now hits bosses and every mob (the shared "enemies in radius" sweep skipped any enemy whose body sits in a nested model; this also fixes the relic blasts that use the same sweep: Zombie Bomb, Lightning Horn, Bundle of TNT, Golem's Hammer). Its push is 3x the melee weapon's knockback (2x before); bosses still take the damage and not the push.
- **Invulnerable highlight.** Stronger white fill (transparency 0.15, was 0.35) and the local player's pulses.
- **Death screen.** Under the Revive button: "You can only revive once per dungeon".
- **Queue pads.** The boss queue and the next-layer queue wear the Lobby queue pads' blue (ring 70, 165, 255, the Lobby's own; a paler, fainter blue disc under it). Purple before.
