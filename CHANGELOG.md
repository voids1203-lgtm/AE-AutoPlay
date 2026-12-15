# Update logs

## v1.1 — 2026-12-15
**Added**
- Discord `/resume`: Task Farm session summary (runs, wins, time, player XP, gems, gold, modes) and every drop, sorted by rarity. Counts from when the Task Farm is started.

## v1.0 — 2026-12-15
First numbered version. Version shown in Home and in the menu title.

**Added**
- Discord bot: `/link`, `/status`, `/farm`, `/task`, `/rift`, `/scrap`, `/lobby` (Discord tab > Link key).
- Scrap quest (Tasks > Expedition): Expedition East Town diff 3 until 350 Mechanical Scrap, then back to the main farm.
- Boss Rush: "Continue" option on the vote after each gate.

**Changed**
- Boss Rush: Continue and card pick after 1.5 s (was 3 s).
- Boss Rush: the macro follows the real gate entries and the boss return.
- Boss Rush webhook: one per full run, no longer one per gate.
- Stop everything: needs 2 clicks within 3 s.

**Fixed**
- Rift skipped for the hour: waits 20 s in the lobby for the portals.
- Menu crash on load (empty tabs) when the Scrap quest was on.
