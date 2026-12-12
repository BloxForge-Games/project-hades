# AFK Auto-Play (spec, 2026-12-08)

**Status: designed, not built.** Not in the soft launch (about 2026-12-23, scope frozen). AFK v1
ships as the **first post-launch update** and is announced at launch as "coming soon" (in game and
in the experience description), so it gives players a reason to come back.

While the player stays connected, a bot plays their character through a dungeon's Easy floor with
no boss: it attacks, dodges, casts spells and picks relics. It pays a small, capped amount of Gold,
Crystals and gear, and nothing else progresses.

## Why

- **Discovery.** Roblox ranks experiences on concurrent players and session time. A connected AFK
  player counts; an offline one does not. That is why this is auto-play while connected, not an
  offline currency tick.
- **Absent-player retention.** It gives a player with no time to play a reason to log in.
- **Hype.** Players talk about server-wide announcements of rare drops and "while you were away"
  summaries.

Rejected (2026-12-08):

- **Offline Gold tick.** No discovery benefit, because the player is not in a server. It also hands
  out free Power, since Gold is the only upgrade currency (`BlacksmithData`, "GOLD ONLY").
- **Scouting Tokens (Tavern Scoutmaster).** Depends on the Keystone Trial and Ascension, neither of
  which exists for the beta, and serves only Nightmare players.
- **A separate wave arena.** Replaced by the dungeon's own rooms: it reuses the generator, relic
  offers and events instead of building new content.
- **Bosses and minibosses in AFK runs.** A bot beating bosses cheapens the "I beat it" moment,
  bosses are the hardest thing for a bot to play, and boss rewards stay exclusive to real runs.

## AFK v1

| Piece | v1 rule |
|---|---|
| **Mode** | Solo only. |
| **Where** | One AFK option per unlocked dungeon, in the queue. |
| **Run** | That dungeon's normal **Easy** floor with the **boss segment removed**, repeated. Elites stay. |
| **Difficulty** | Easy, flat. No difficulty climb inside the run. |
| **Bot** | Sends the real inputs, so every combat rule and server check is unchanged. Moves room to room through the gates, attacks the nearest threat, dodges a mob's attack wind-up, casts spells off cooldown, backs off at low health. |
| **Relics** | Picked by the bot at once (`RelicOfferService._autoPick` already exists; it waits out the 30 s timer today). Run-only, as always. |
| **Events** | Combat and loot events only. Events built on a player's choice or a risk (cursed choices, trade-off shrines) are skipped until the bot has logic for each. |
| **Pay** | **10% of an Easy run's Gold and 10% of its Crystals**, spread across the floor's combat rooms and **banked per room**. An Easy run pays 125 Gold and 50 Crystals, so a full AFK run is about 12 Gold and 5 Crystals. |
| **Death** | Ends the run. Only the current room's pay is lost (everything before it is banked). The next run starts automatically. |
| **Daily cap** | **3 hours** of AFK play a day (server UTC day, counter on the profile). After the cap the bot stops and the player returns to the hub. |
| **Gear** | Up to **5 pieces a day**, from that dungeon's loot pool, on the AFK rarity table (below). **Tradeable** (see Trading). |
| **Online only** | No offline income. |

### AFK rarity table

AFK has its own table: Easy normally drops no Epics, and AFK should still be able to drop
anything, at worse odds than a real run.

| Rarity | AFK weight | Real Hard run (for comparison) | At 5 drops a day |
|---|---|---|---|
| Common | 55 | 30 | |
| Uncommon | 28 | 20 | |
| Rare | 11.7 | 30 | about 1 every 2 days |
| Epic | 5 | 20 | about 1 every 4 days |
| Legendary | 0.25 | 0.5 | about 1 every 80 days |
| Mythic | set after the Mythic worktree merges, below the real-run Mythic rate | | |

**Item level.** Common to Rare drop at Easy's item level. Epic and above drop at the item level of
the player's highest unlocked difficulty, so a chase drop is worth equipping.

### What AFK does not progress

The server skips all of these for an AFK run. Every check reads **one `afk` flag on the run**, so a
missed listener cannot leak progress, and each skipped system gets a test that an AFK run leaves it
unchanged.

| System | Why it is off |
|---|---|
| **EXP** | Levels give skill points and open the difficulty tiers (`minPlayerLevel`: Normal 5, Hard 10, Nightmare 15). At 20% of an Easy run's ~200 EXP, a capped day (~22 runs) would pay ~880 EXP and reach Level 20 (12,160 EXP, `ExperienceService`) in about two weeks without playing. EXP is earned only by playing. |
| **Quests** | Quest stats (`QuestData.Stats`: Kills, Runs, Dodges, Relics, CoinPickups...) would be finished by the bot, and quests pay Gold and EXP. |
| **Dungeon Mastery** | Mastery XP comes from clears (`DungeonProgressService`), and its milestones pay titles, cosmetics, mounts, Gold and Crystals. |
| **Gear Codex** | The Codex records what was found by playing. |
| **Run records** | No clear, no Keystone, no `RunHistory` row, no unlock of the next rank. |
| **Achievements** | No achievement or badge system exists yet. When one is built, AFK runs do not count. |
| **Onboarding funnel** | AFK never logs onboarding steps (First Relic, Reached Boss, Cleared Floor 1, Finished Run). AFK has its own funnel. |

### Hype in v1

- **Server-wide announcement** for every Legendary and Mythic AFK drop, in chat and as a hub
  banner.
- **"While you were away" summary** when AFK ends: rooms cleared, kills, Gold, Crystals, then the
  day's gear revealed one piece at a time.

### Trading

Decided 2026-12-08: AFK gear is **tradeable** like any gear, and **all trading opens at Level 20**
(`TradeData.MIN_LEVEL`, 10 today; the hub menu lock, trade list and `levelUnlocks` notice all read
it). AFK pays no EXP, so every alt account must be levelled to 20 by real play (about 33 runs,
roughly 5 hours) before its AFK gear can move. Gold and Crystals cannot be traded
(`CURRENCY_TRADABLE = false`). Alt accounts farming AFK gear is an accepted risk: players can
already bot real runs with external programs, which pays more than the AFK cap.

### Analytics

- An AFK session tag on `AnalyticsService`, so playtime and session numbers can be read with and
  without AFK.
- A separate **AFK funnel** (steps to design), and an AFK run event (rooms, death or cap, pay).

## Economy check (v1)

Numbers from the code, 2026-12-08: an Easy run pays 125 Gold and 50 Crystals and takes about
8 minutes; an Arcane chest costs 50 Crystals; Crystal packs run 49 R$ = 50 up to 999 R$ = 1,500.

| | Per day at the cap (estimate) | Compared with |
|---|---|---|
| Gold | about 275 (22 runs at ~12) | an hour of real Easy play is about 940; a Nightmare run is 1,000 |
| Crystals | about 110 (about 2 Arcane chests) | an hour of real Easy play is about 375 |
| Gear | 5 pieces | a real run drops about 4 |

Faster characters fit more runs into the 3 hours. Room pacing (wave timers plus walking) sets the
fastest possible run; measure it with Nightmare gear in testing and keep the best case near 3x a
fresh character's daily pay.

## Build scope (v1)

New:

- `AutoPlayController` (client): moving between rooms, targeting, dodging wind-ups, spells, low
  health retreat, instant relic pick.
- `AfkRunService` (server): starts AFK runs, pays per room, enforces the daily cap and the gear
  cap, owns the `afk` run flag, refuses AFK pay outside AFK runs.
- AFK rarity table and item level rule (`DropService` / data).
- The "while you were away" summary UI and the drop announcement.

Changed:

- `MatchmakingService` and the queue UI: the AFK option per unlocked dungeon.
- `RunFlowService` / `DungeonService`: an Easy floor without the boss segment.
- `DataTemplate`: AFK daily counters (time used, gear dropped; new keys, Reconcile backfills them;
  shared hotspot, coordinate the edit).
- `TradeData.MIN_LEVEL`: 10 -> 20.
- Skip in AFK runs: `ExperienceService` / `ExpRewardService`, `QuestTrackingService`,
  `DungeonProgressService` (clears, Mastery, Keystone, unlocks), `GearCodexService`, the
  `RunHistory` row, onboarding funnel steps.
- `AnalyticsService`: AFK tag, AFK funnel, AFK run event.

Reused as-is: the combat stack, the dungeon generator, relic offers, combat and loot events,
reserved dungeon servers.

## Open questions

1. **Idle disconnect.** How Roblox's 20-minute idle disconnect treats a bot that sends no real
   input, and whether a reconnect flow is needed.
2. **Wind-up visibility.** Whether mob attack wind-ups reach the client clearly enough to dodge.
3. **Speed floor.** The fastest real AFK run with Nightmare gear, measured in testing.
4. **AFK funnel steps.**
5. **Mythic rate**, after the Mythic merge.

## Roadmap after v1

Agreed in brainstorming on 2026-12-08, in this order. None of it is in v1.

1. **Co-op AFK.** A party queues AFK together; each player keeps their own pay and caps.
   - Daily time cap 3h / 3h15 / 3h30 / 3h45 (solo / duo / trio / quad).
   - AFK friend bonus +10% per friend (+10 / +20 / +30%). The normal-run friend bonus stays a flat
     +15% (`FriendBonusData`).
   - Gear cap 5 / 10 / 15 / 20 a day.
   - Party can only pick a dungeon every member has unlocked; a dead character spectates; a
     disconnected character finishes the run.
2. **AFK tokens and the token store.** 5 / 10 / 15 / 20 tokens per run by party size, no cap, paid
   after the Gold and Crystal cap too (keeps players connected). Untradeable. The store sells
   cosmetics only: titles, emotes, idle poses, weapon skins, armor dyes, trails, kill and death
   effects, nameplate frames. **No gamepasses** for AFK income; store cosmetics may also be sold for
   Robux.
3. **Difficulty climb and depth.** Rooms keep coming and get harder (stats and Normal / Hard mob
   types by depth) until the bot dies; deepest-room leaderboards (solo and party) and record
   announcements. Shows off the bot's dodges and spells in deep rooms.
4. **Leaver replacement.** When a player leaves a real party run, the bot takes over their slot
   until the floor ends.
5. **Borrowing a friend's character.** A short party can bring an offline friend's character as a
   bot; the owner earns a capped Gold and Crystal payout and sees it in their summary. Easy and
   Normal only at first.
