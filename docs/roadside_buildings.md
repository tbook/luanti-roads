# Roadside buildings in TownsWorkshop

TownsWorkshop is now the canonical source for the roadside sample buildings.
The Creative world is **not** canonical; do not re-import from it. Further
edits (tidying, moves) happen in TownsWorkshop, and exports read from there.

History: the three buildings were first copied into TownsWorkshop by the
import in #215 (`tools/workshop_import/apply.py` in the Towns repo, specification
`tools/roadside_workshop/import.json`). The user then tidied them by hand (#216).
The table below is the state measured for the export in #217, not the import
positions. The Creative world is not used again.

## Export (#217)

The exporter is the Towns tool `tools/workshop_export/export.py` (Towns repo). Run
it from a Towns checkout with the building list in this repo. Use absolute paths:
the exporter resolves `--buildings` and `--output` against the current directory.
Close the TownsWorkshop world first (the exporter refuses an open world). The
exporter reads a consistent read-only snapshot and never writes to the workshop.

```sh
python3 <towns>/tools/workshop_export/export.py \
  --world "$HOME/Library/Application Support/minetest/worlds/TownsWorkshop" \
  --buildings <roads>/tools/roadside_workshop/buildings.json \
  --output <roads>/schematics/roadside/workshop \
  --path-prefix schematics/roadside/workshop/ \
  --port 30217
```

Do not pass `--validate`; it is Towns-only. Add `--only inn` (and so on) to
re-export one building; other records in `workshop/manifest.json` are kept.

Outputs in `schematics/roadside/workshop/`: `.mts`, `.lua` and `catalog.lua`
for each building, plus `manifest.json`. `init.lua` merges `workshop/catalog.lua`
with the hand-written `schematics/roadside/catalog.lua` (hut and farm). The
hand-written catalog is unchanged. Licence: `schematics/roadside/NOTICE.md`.

`tools/roadside_workshop/buildings.json` lists the boxes. Each entry sets
`floor_y` (the ground row, workshop y = 8 for all three), `scan_min`/`scan_max`
(a survey box that must not reach a neighbour or the Roman buildings at x < 436),
`rotation`, `entrance` (the bottom door half, in workshop coordinates), and the
extra keys `class`, `weight` and `resident_beds`, which the exporter copies into
the catalog. The inn also has a fixed `capture_min`/`capture_max`, with `ground_y`
equal to the capture minimum y, because it has two floor levels.

## Catalog entries

Canonical offsets are relative to the exported min corner (`source_min`), after
the export rotation. `ground_offset` is 0 for all three. Sizes and entrances come
from `workshop/catalog.lua`; the `resident_beds` offsets are bed bottoms.

| id | class, weight | size (x, y, z) | rotation | entrance (canonical) | workshop capture (min to max) | resident_beds (canonical) |
| --- | --- | --- | --- | --- | --- | --- |
| `inn` | tavern, 2 | 11 x 9 x 18 | 0 | (2, 2, 2), door faces -Z | (440, 8, 500) to (450, 16, 517) | (6, 4, 13): cyan bed bottom (446, 12, 513) |
| `wayside_hut` | hut, 3 | 6 x 6 x 7 | 0 | (2, 1, 1), door faces -Z | (470, 8, 500) to (475, 13, 506) | none (`{}`) |
| `garrison_tower` | garrison, 1 | 8 x 9 x 8 | 180 | (2, 1, 0), door faces -Z | (490, 8, 500) to (497, 16, 507) | (6, 4, 5), (4, 4, 5), (6, 4, 2) |

Workshop door positions (bottom half): inn (442, 10, 502), hut (472, 9, 501),
tower (495, 9, 507). The inn's second door at (445, 12, 514) is not used.

Survey boxes (`scan_min` to `scan_max`): inn (437, 8, 497) to (453, 22, 520);
hut (466, 8, 496) to (480, 18, 510); tower (486, 8, 496) to (500, 20, 512).
Nothing above the ground row sits inside them apart from the building itself.

Resident beds: the inn's bed is the cyan one over the stable. The garrison tower's
four brown beds are at workshop (491, 12, 502), (493, 12, 502), (491, 12, 505) and
(493, 12, 505); the last is left out, so the tower has three residents. The hut's
white bed is not a resident.

## Engine check (#217)

`tools/roadside_place_trial` places all five catalog entries (hand-written and
workshop) at 0, 90, 180 and 270 degrees and checks, for every new entry:

- the door bottom and top halves are where the rotated entrance says, with a solid
  floor under the door and clear air on the outside of the front face (passable);
- each resident bed is a bed bottom;
- each chest has its visible chest entity;
- each fence gate toggles to `mcl_fences:fence_gate_open` and back;
- every node in the placed box is a registered node.

The hand-written hut keeps its #194 door table check. The trial result is
`ROADSIDE_PLACE_DONE all_ok=true`. Door offsets (bottom half, relative to the placed
min corner) at rotations 0, 90, 180 and 270 all passed:

- inn: (2, 2, 2), (2, 2, 8), (8, 2, 15), (15, 2, 2);
- garrison tower: (2, 1, 0), (0, 1, 5), (5, 1, 7), (7, 1, 2);
- wayside hut: (2, 1, 1), (1, 1, 3), (3, 1, 5), (5, 1, 2).

The inn's chest is visible at all four rotations, and its two gates toggle at all four.
The garrison tower has no chest or gate.

## Staging result (#215, historical)

Stage validation passed before the import: 3 buildings, 2698 cells, 1407 non-air
nodes, 0 node mismatches, 0 inventory mismatches, 24 metadata nodes, and no
unexpected mapblock changes. The Creative world and its import-time copies are not
used any more.

## Notes on the tidied builds

- The old inn door table row (442, 11, 502) is the top half of the door. The
  bottom half, the entrance, is at (442, 10, 502).
- The old hut box (470, 8, 500) to (475, 13, 506) is still correct; the hut is
  6 x 6 x 7.
- The inn's ground row holds a single water source at (446, 8, 515), inside the
  stable side of the capture box. It is exported as it is. Check whether it is
  wanted.
- The inn has two silver beds on its upper floor, at (444, 13, 503)/(444, 13, 504)
  and (444, 13, 506)/(444, 13, 507). They are exported as ordinary beds and are not residents.
- The well next to the tower is not in the survey boxes; none was found there.
