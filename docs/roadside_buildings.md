# Roadside buildings in TownsWorkshop

TownsWorkshop is now the canonical source for the roadside sample buildings.
The Creative world is **not** canonical; do not re-import from it. Further
edits (tidying, moves) happen in TownsWorkshop, and exports read from there.

Import: #215, via `tools/workshop_import/apply.py` (towns repo, #536).
Specification: `tools/roadside_workshop/import.json`.
Backup of TownsWorkshop before the import: `worlds/TownsWorkshop-backup-before-roadside-import`, later moved to `/tmp/townsworkshop-backups/` at the user's request (temporary; cleared on reboot).

## Buildings

Boxes are inclusive. Each box's bottom row (source min y) sits on workshop row y = 8,
so the box's min corner is at the origin. Nothing was rotated.

| Building | Workshop box (min to max) | Origin | Door (workshop coordinates) |
| --- | --- | --- | --- |
| Inn with stable (one building) | (440, 8, 500) to (450, 17, 516) | (440, 8, 500) | lower door (442, 11, 502); second door (445, 12, 514) |
| Wayside hut | (470, 8, 500) to (475, 13, 506) | (470, 8, 500) | (472, 9, 501) |
| Garrison tower | (490, 8, 500) to (497, 16, 507) | (490, 8, 500) | (495, 9, 507), faces +Z |

Teleport points used by the import: inn (445, 10, 495), hut (473, 10, 495),
tower (494, 10, 495).

Key blocks (workshop coordinates):

- Inn: jukebox (442, 11, 505); furnace (442, 11, 507); chest (448, 12, 515);
  one cyan bed bottom (446, 12, 513). The box also holds a silver bed pair whose
  position was not recorded.
- Hut: one white bed pair (position not recorded); no villager.
- Garrison tower: jukebox (496, 9, 504) for the quartermaster; fletching table
  (491, 9, 504); four brown bed bottoms at (491, 12, 502), (491, 12, 505),
  (493, 12, 502), (493, 12, 505).

The well next to the tower is left out, as agreed.

## Staging result

Stage validation passed before apply: 3 buildings, 2698 cells, 1407 non-air nodes,
0 node mismatches, 0 inventory mismatches, 24 metadata nodes, 0 substitutes,
outside-cell hash unchanged, and no unexpected mapblock changes.

## Tidy-up checklist (#216, user task)

- Inn and stable: remove the orange cliff inside the box, re-ground row 0, and
  rebuild the steps up to the loft door on flat ground.
- Hut: fill the terracotta under the floor row.
- Garrison tower: keep the jukebox and fletching table. Optionally add a
  grindstone or blast furnace for a third soldier job (weaponsmith or armorer).
- Check whether the datum (box bottom at y = 8) leaves any building floating or
  sunk, and move it by hand if so. This was not checked visually.
- Note any moved doors or beds, then tell the coordinator the builds are ready
  for export.
