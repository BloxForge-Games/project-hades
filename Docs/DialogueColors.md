# Dialogue colour key

NPC dialogue colours a few words so the important ones stand out. It uses
the same four colours as the relic cards (`RelicData.lua` descriptions), and
each colour always means the same kind of thing. Dialogue text is HyperText
markup: `<color=r,g,b>word</color>`.

| Colour | RGB | Means | Examples |
|---|---|---|---|
| Gold | `255,170,0` | Things you go to, get or use: the dungeons, items, gear, shops' goods | dungeons, relics, Keystones, weapons, armour, Arcane Chests, treasure chests, gold |
| Blue | `108,196,255` | Magic and lore: named powers, places and ideas of the world | Eternia, Realm Gate, Blaze, Frost, Earth, Poison, Storm, spells, stronger (an upgrade effect) |
| Red | `255,92,92` | Danger: what fights or hurts you | Guardians, monsters |
| Green | `85,255,127` | Numbers that matter | five, three, twice |

Rules:

- Colour a term the first time it appears in a line, not every time.
- At most three coloured terms in one line; most lines have one or none.
- Never colour NPC names, the village (Hazelwoods), reply options, or whole
  phrases. Colour the noun itself ("the <gold>dungeons</gold>", not "the
  dungeons down there").
- Barks (the bubbles over NPCs' heads) stay plain text.
- A new kind of term gets a row here first, then goes into dialogue.
