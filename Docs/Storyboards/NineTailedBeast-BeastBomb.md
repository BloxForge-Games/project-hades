# Storyboard: The Nine Tailed Beast, Beast Bomb

The boss's room-wide charged blast, written as the brief for the animator
and the VFX artist. In code it is the **Spirit Orb**
(`MobService.RunSpiritOrb`, `MobData` `SPIRIT_ORB`).

It is our own move with its own look, not a copy of any anime attack:
- **The orb is spun from the nine tails**, not formed in the mouth.
- **It is thrown down onto the arena's centre**, not fired as a beam.

In play, the whole floor is the hit and only the green Runic Safezones are
safe. This replaces the older Spirit Orb storyboard, in which he charged at
the centre and drove the orb into the floor at his feet.

## Layout (top-down, a 100 × 100 stud boss arena)

```
 +--------------------------------------------------+
 |                                                  |
 |      (S)                               (S)       |   (S) = Runic Safezone, green,
 |                                                  |         7 to 11 studs radius,
 |                        X  <- blast lands here    |         one per player (random)
 |                        ^     (arena centre)      |
 |                        |  ~11 studs              |
 |                        O  <- orb, 10 studs up    |
 |                        |  8 studs                |
 |                        B  <- the Beast, facing   |
 |                        |     the centre          |
 |                        |  ~26 studs              |
 +-----------------[ EXIT GATE ]--------------------+
```

- He stands 26 studs in from the boss room's exit gate, facing the centre.
  In the current arenas that is about 19 studs from the centre.
- The orb hangs 8 studs in front of him and 10 studs above his root.
- On release, it flies on a straight, accelerating line down to the centre
  of the floor.

## Timing (fixed by gameplay; the animation fits it)

T = 0 is the moment he reappears by the gate. The charge sound's explosion
is the hit, so **the impact must land at T = 5.00 s**.

| T (s) | Beat | Source in code |
|---|---|---|
| −0.25 to 0 | Vanishes where he was | `SPIRIT_ORB_FADE_SECONDS` |
| 0 to 0.25 | Fades in by the gate, landing burst and dust | `MIST_LANDING_VFX`, `MIST_DUST_VFX` |
| 0 | Red floor circle, safe zones and "Get to the Runic Safezone!" all start; the charge sound starts | `MobTelegraph` |
| 0 to 4.55 | Charge: the orb grows from 1 to 7 studs (linear) in front of him | `SPIRIT_ORB_START_STUDS`, `_FULL_STUDS` |
| 4.55 | **Release**: the orb leaves its spot | `SPIRIT_ORB_FLIGHT_SECONDS` = 0.45 |
| 4.55 to 5.00 | Flight to the centre, easing in (slow, then fast) | Quad In tween |
| 5.00 | **Impact** at the centre: blast, dust ring, camera shake | `Ninetails/SpiritBomb`, `GroundDust`, `SpiritBlast` |
| 5.00 to 5.44 | Hit-freeze: the game runs at 8% for 0.14 s, then eases back over 0.3 s | `SPIRIT_ORB_FREEZE_*` |
| after | Recovery, then he fights on | `recoveryDuration` |
| any time | Killed mid-charge: the orb shrinks to nothing in 0.35 s with no blast | `SPIRIT_ORB_CANCEL_SECONDS` |

He can be hit through the whole charge (he is never invulnerable). His
charge pose must read as **open and committed**: no shielding behind his
tails.

## Palette

| Use | Colour |
|---|---|
| Orb core | white-hot `255, 235, 220` |
| Orb shell | crimson `220, 30, 40` (today's placeholder is pale blue `150, 210, 255`, `SPIRIT_ORB_COLOR`) |
| Orb rim, tail threads, embers | ember orange `255, 110, 40` |
| Rune rings round the orb | gold `255, 170, 0` (the relic gold) |
| Blast | `255, 55, 45` (`SPIRIT_ORB_BLAST_TINT`, already in) |
| Safe zones | stay green, the only cool colour on screen |

No black, blue or purple in the orb. The read is red against the green safe
zones.

## Panels

The game camera is high and follows the player, so **every beat must read
from above**: silhouettes, floor shapes and the orb's size matter more than
faces. The shot notes are for a trailer cut.

### 1. Vanish (T −0.25)
- **Shot:** wide, three-quarter from above, on wherever he was fighting.
- **Pose:** he crouches and flicks all nine tails up.
- **VFX:** the existing Mist dust and vanish burst (the miniboss's Mist
  Ambush look).
- **Sound:** the existing mist jump sounds.

### 2. Arrive by the gate (T 0 to 0.25)
- **Shot:** top-down on the arena, with the gate at the bottom of frame.
- **Action:** he fades in, lands facing the centre, and the Mist landing
  burst and dust kick up round his feet.
- **Floor, same frame:** the red circle starts swelling outwards, the green
  safe zones pop in, and the warning text shows.
- **Animation `BeastBombLand`:** a heavy landing that settles into a wide,
  braced stance.

### 3. The tails reach forward (T 0.25 to 1.0)
- **Shot:** low and behind him, looking past his shoulder at the centre
  (trailer).
- **Pose:** the nine tails sweep up and arch **forward over his head**, and
  their tips meet at one point 8 studs in front of him and 10 up.
- **VFX:**
  - A pin of white light where the tips meet: the orb at 1 stud.
  - One thin ember thread from each tail tip into it (nine Beams).

### 4. Spinning the orb (T 1.0 to 3.5)
- **Shot:** wide, top-down.
- **Animation loop A `BeastBombChargeLoop`, 1.0 s:**
  - Body low, forelegs braced wide, head forward and up at the orb.
  - The tails slowly turn round the orb like spokes, as if winding it, and
    each pass makes the orb pulse.
- **VFX:**
  - Embers lift off the floor round him and stream into the orb (the
    `ChargeParticles` floor stream, recoloured).
  - The orb grows steadily: a crimson shell round a white core (the
    `ChargeBomb` stream, recoloured).
  - Two thin gold rune rings orbit it in opposite directions.
- **World:** every client's contrast turns inside out and a low rumble
  builds (`CameraShakeController`, already in).
- **At T 2.5, a one-off `BeastBombBrace`:** he digs his claws in, the tails
  wind tighter, and the orb jumps a little in size. This marks the halfway
  point.

### 5. Overcharge (T 3.5 to 4.3)
- **Shot:** close on the orb, his eyes lit from below (trailer).
- **VFX:**
  - The orb is close to 7 studs and its surface boils.
  - The rune rings speed up and close in on it.
  - The nine threads go from orange to white.
  - Short red arcs crackle from the orb to the floor under it.
- **Animation loop B `BeastBombStrainLoop`, 0.5 s:** the winding turns into
  a shudder. He leans back from the orb as if holding something too heavy.
- **Read:** anyone still outside a zone should feel late. Nothing new
  appears after this panel.

### 6. The throw (T 4.3 to 4.55; release at 4.55)
- **Animation `BeastBombThrow`, about 0.7 s, with a keyframe named
  `Release` at 0.25 s:**
  - **4.30, wind-up:** he rears onto his hind legs, and all nine tails pull
    back behind him like a drawn bow. The orb hangs alone for a moment.
  - **4.55, release:** the tails whip forward over his head together and he
    drives both forepaws down. The orb launches down towards the centre.
- **VFX at release:**
  - The nine threads snap.
  - A short gold shock ring pops at the orb's old spot.
  - The orb leaves a crimson streak behind it.

### 7. Flight (T 4.55 to 5.00)
- **Shot:** top-down. The orb streaks from in front of him to the centre,
  speeding up all the way.
- **VFX:** a trail on the orb, with its core going white as it nears the
  floor.
- **Animation:** the rest of `BeastBombThrow`, with his forepaws on the
  ground, head low, watching it land.

### 8. Impact (T 5.00)
- **The hit, on the sound's explosion:**
  - The existing `Ninetails/SpiritBomb` blast at the centre, tinted red,
    plus the large `GroundDust` ring.
  - The red floor flashes white for 0.1 s.
  - The `SpiritBlast` camera shake and the 0.14 s hit-freeze.
- **Shot:** top-down. A red shock ring races from the centre to the walls
  and flows round the green zones, which glow brighter for one beat.
- **New, optional:** a red scorch decal at the centre that fades over
  about 3 s.

### 9. Aftermath (T 5.0 to recovery end)
- **Animation `BeastBombRecover`, about 0.6 s:**
  - He stays low on his forepaws, panting, tails slack and dragging. This
    is the players' window to punish him.
  - He shakes it off and goes back to idle.
- **VFX:** embers drift down over the room; the charge streams' last
  particles die out over about 3 s (`SPIRIT_ORB_CHARGE_LINGER_SECONDS`).

### Cancel: killed mid-charge
- The threads snap, the tails drop, and the orb shrinks away in 0.35 s with
  a hiss.
- No blast plays. He plays his usual death.

## What to build

**Animations** (for the boss rig; he still uses the zombie placeholders):

| Name | Kind | Length | Notes |
|---|---|---|---|
| `BeastBombLand` | one-off | about 0.25 s | the landing by the gate into the braced stance |
| `BeastBombChargeLoop` | loop A | 1.0 s | tails arched forward, winding the orb |
| `BeastBombBrace` | one-off | about 0.3 s | plays at T 2.5 |
| `BeastBombStrainLoop` | loop B | 0.5 s | T 3.5 to 4.3 |
| `BeastBombThrow` | one-off | about 0.7 s | starts at T 4.3; keyframe **`Release` at 0.25 s** (lands on T 4.55) |
| `BeastBombRecover` | one-off | about 0.6 s | panting, then back to idle |

His tail tips need named attachments (`TailTip1` to `TailTip9`) for the
thread Beams.

**VFX** (in `ReplicatedStorage.GameAssets.VFX.Ninetails`):
- Recolour `ChargeParticles` (floor stream) and `ChargeBomb` (orb stream) to
  the palette above.
- A real orb model to replace the placeholder Neon ball: crimson shell,
  white core and the two gold rune rings. It must grow cleanly from 1 to 7
  studs.
- The nine tail threads (Beams, tail tips to the orb).
- The overcharge arcs.
- The release ring and the orb's flight trail.
- Optional: the scorch decal.
- `SpiritBomb` (the blast) and `GroundDust` stay; the blast is already
  tinted red.

**Code** (once the animations and VFX exist):
- Play the tracks on the timeline above inside `RunSpiritOrb`, and start
  the throw so its `Release` keyframe lands on the orb's launch.
- Swap the placeholder ball for the orb model and add the trail.
- The timing, damage, safe zones and his position stay as they are.
