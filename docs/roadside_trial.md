# Roadside terraform trial (#192, part of #170)

Engine trial of Living Villages' public terrain API (`living_villages.terrain.volume` /
`.terraform`) next to road nodes, and of stock-schematic rotation. Run with
`python3 -I tools/roadside_trial/run.py` (see `tools/roadside_trial/README.md`). Disposable
VoxeLibre world, flat mapgen with hand-written terrain, 2026-12-22.

## Setup

- Road strips 3 wide and 20 long, at y = 0 (ground level): cobble, `slab_cobble`, `stair_cobble`
  (param2 varied), `mcl_mud:mud_bricks`, a plank deck (`mcl_core:wood`) over a 4-deep water gap, and a
  cobble road with a `mcl_walls:cobble` marker on its shoulder.
- Four bands: flat or sloped ground (rising 1 per 3 nodes starting at the road edge), each
  unprotected or protected. Protected means one rectangle per road row (`z0 == z1`, full strip
  length, margin 1), as in the design.
- Per strip and per setback (5, 3, 1 free nodes between road edge and the hut footprint) one
  `small_house` pad (9x8x9) is terraformed. That is 6 kinds x 3 setbacks x 4 bands = 72 pads.
  Setback 5 is the design value; 3 and 1 were added to find where grading reaches the road.
- Before and after each terraform, name and param2 of every node in the strip columns
  (y -6..6) is compared.

## Results

**Protected road columns: byte-identical in all 36 protected pads** (flat and sloped, all six
strip kinds, setbacks 5, 3 and 1). Terraform returned `ok` every time with no unloaded blocks.

**Unprotected, setback 5 (the design value): nothing happened to any road kind**, flat or
sloped. Grading wrote about 5 nodes from the footprint edge but did not reach the road.
(Flat ground gives LV nothing to do; `changed = 0`, so the flat bands prove little by themselves.)

**Unprotected mud brick** is where LV does touch the road, once the pad is close:

| setback | sloped band, mud brick | other kinds |
| --- | --- | --- |
| 5 | untouched | untouched |
| 3 | 13 nodes above the road changed (air -> `dirt_with_grass`) | untouched |
| 1 | 86 nodes changed: 45 grass + 41 dirt placed on and above the strip | untouched |

Mud brick is not replaced or removed. It is **buried**: LV treats it as ground (as the design
says) and raises the column to meet the slope, so the road ends up under dirt. Cobble, slab, stair,
plank deck and wall marker were never changed, even unprotected, at any setback (LV's
`is_ground_content = false` rule holds). Note this was only seen where the terrain slopes up from the
road. A mud-brick road with a downhill cut beside it was not tried and may be cut or replaced.
So protection is needed for mud brick, and for the embankment fill that the road's own columns
may sit in (not tested here, since the test strips sit on natural ground).

## Rotation -> facing (`core.place_schematic(pos, path, rot, nil, true)`)

Hut size x 9, y 9, z 8 ( entrance door at offset x4, y2, z2). `facing` is the
side of the footprint nearest the door, in world axes.

| rotation | footprint x by z | door offset | door param2 | entrance faces |
| --- | --- | --- | --- | --- |
| 0 | 9 x 8 | (4, 2, 2) | 2 | -Z |
| 90 | 8 x 9 | (2, 2, 4) | 3 | -X |
| 180 | 9 x 8 | (4, 2, 5) | 0 | +Z |
| 270 | 8 x 9 | (5, 2, 4) | 1 | +X |

This agrees with the design: road at -Z -> 0, -X -> 90, +Z -> 180, +X -> 270. For 90 and 270
the x and z extents swap and `pos` stays the minimum corner of the rotated footprint, so the
Towns `rotate_offset` and size swap logic applies unchanged.

## Timings (headless server, this machine)

- `terraform` for one hut pad: 19-47 ms on flat unprotected ground (nothing to grade), 65-160 ms
  on flat ground with protected rectangles, 70-120 ms (sometimes 160) on sloped ground, protected or
  not. A typical figure is about 100 ms. `volume` is under 1 ms.
- `place_schematic` for the hut: 0.4 ms for rotations 90-270 and 2.9 ms for the first (cold) call.
- Emerging the `volume` box: 0 ms when already loaded, 40-170 ms otherwise (here the box was
  mostly generated already or flat and cheap; real terrain will be slower).

So one terraform plus one placement is roughly 0.1 s of synchronous server time. That fits a
single write step.

## Things that bear on the design

1. **The `volume` box is large.** For a 9x8x9 hut at y = 0 it was x/z about 80 wide and
   y -64..79 (144 tall), i.e. roughly 5 x 9 x 5 mapblocks, because it includes LV's +/-48 node
   ground inspection and tree reach rounded out to mapblocks. The design's "at most 3 emerges"
   per job needs the box to be loaded in one `emerge_area` of this size, not three small
   ones. In a real world that is a lot of emerged mapblocks near the road for each building,
   though they are the same blocks the road survey and neighbouring buildings mostly touch.
2. `terrain.volume` needs an integer `pos.y` or `surface_y`; the service must have the ground y before
   asking, so the candidate scan has to read ground itself first.
3. Unprotected mud brick is buried rather than removed (above), so any protected rectangle
   construction must include it. Protected rows were per z row with margin 1 and worked, and
   cost a little more time than unprotected on flat ground.
4. Engine mod security blocks `place_schematic` from a path outside the mod directories, so the
   roads catalog must live inside the roads mod (as the design already says), not be read from Towns.
5. Not tested: trees, non-natural ground such as existing buildings near the pad, real mapgen
   terrain, a road that runs through the pad's yard (the service rejects that earlier), a
   mud-brick road with a downhill cut next to it, and the hut's vertical placement offset
   (`pos.y` was set to the ground y; its floor level was not verified).

# End-to-end trial with real growth (#198)

Run with `python3 tools/growth_trial/run.py --luanti ... --scenario roadside --mg-name flat|v7` (see the growth
trial README). The real growth service builds consecutive 96-node legs over the map generator's terrain, the real
roadside service (init.lua wiring, copied into the trial) is queued from `on_segment_built`, spacing 40-60.
Towns and players are absent. Both phases passed, 2026-12-22.

## Results

| world | legs | buildings | road nodes compared | restart replay |
| --- | --- | --- | --- | --- |
| flat (ground y 0) | 8 | 8 (6 huts, 2 farms) | 18000 unchanged | 8 offers, 8 `skipped: site`, 0 placed |
| v7 hills, seed 198 | 8 | 8 (6 huts, 2 farms) | 18630 unchanged | 8 offers, 8 `skipped: site`, 0 placed |

- Log line per building: `[roads] roadside placed hut at 268,0,-15 for growth:v1:roadside:a/+x:200:0#1:s2:r1` (flat).
- The road columns (centerline +/-1, y -4..+5 around the road) beside each leg were identical after the roadside
  step, for every leg, whether a building was placed or not.
- Every following `extend` verified the seam and the road reached x 1016 (phase 1) and 1112 (after restart), where
  `inspect` said `matches_intended` and the buildings were unchanged.
- After restart every site read `placed` in mod storage; re-offering all legs placed nothing.

## Skip reasons (real terrain)

Extra v7 hill worlds (seeds 7 and 21, up to 12 cycles; the road itself stopped at a planner limit or the trial's
survey area in each, so these only tally legs that were built):

| outcome | count |
| --- | --- |
| placed | 11 (seed 7: 6 in 10 legs; seed 21: 5 in 5 legs) |
| `skipped: road_overlap` (all 6 candidates) | 1 (seed 7, a leg that bent 28 nodes sideways) |
| `skipped: not a plain road leg` (track or bridge leg) | 2 (seed 7) |
| `skipped: non_plain_road` | 1 (seed 7, road columns near the site were not plain road, e.g. stairs or slabs) |

Combined with the 16 legs above, 27 of 31 plain-terrain legs got a building (87%). Only one site search failed on
geometry (a bending leg); no `slope`, `water`, `protected` or `emerge timeout` skip reached the log (rejected candidates are only logged when a whole leg is skipped). With spacing 200-320 in
the real settings far fewer legs would be offered a building (the spacing gate, not the terrain, is the limit).

## Not covered / limits

- Default v7 mountains at seed 198 put the road outside the trial's y band (-32..31), so mountain terrain was not
  tried. Trees are off (`nodecorations`). Water level is -30, so no shore or lake cases.
- The service is wired in the trial, not through `init.lua`'s instance; the two copies share the code but the wiring
  is only checked by reading.
- Replay after restart is a re-offer of each leg, not a real crash; the store conversion of `building` to `uncertain` is
  covered by the pure store tests only.

## Residents check for the workshop buildings (#218)

`python3 -I tools/roadside_service_trial/run.py --residents --port 30218` (3 game days, `time_speed` 360, so a day is 4 real
minutes; about 12 minutes in all). The real service places the inn, the wayside hut and the garrison tower one at a time
(forced catalog entry) beside three scripted roads 300 nodes apart on flat ground. Then game time runs and villagers, bed
meta and job claims are sampled every 5 seconds. Result, 2026-12-22: all expectations met.

| building | villagers at the end | beds (meta) | job claims |
| --- | --- | --- | --- |
| inn | 1 (the one over the stable bed) | its bed holds that villager's id; the 2 other beds `roads:guest` | the villager became keeper of the jukebox 0.17 game days after placement (profession butcher, `keeper=true`) |
| wayside hut | 0 | its one bed `roads:guest` | none (no job nodes) |
| garrison tower | 3 adults, no children | 3 beds hold the 3 villagers' ids, the 4th is `roads:guest` | one villager became keeper of the jukebox at 0.17 days (quartermaster); another became a fletcher at the fletching table at 0.19 days; the third stayed unemployed |

- No birth happened in 3 game days anywhere; every `roads:guest` was intact at the end and the villager counts never
  changed.
- Iron golem: none within 60 nodes of the tower in the logged snapshots (every 0.25 game days). Not investigated further (whether the summon was
  even eligible is unknown).

Limits and caveats:

- A headless server has no player, and VoxeLibre suspends every mob without a player in range
  (`mcl_mobs` `check_suspend`). The first run therefore showed villagers frozen in state `gowp`, with no claims at all.
  The trial now makes `player_in_active_range` always true and forceloads the building areas; this is trial-only and
  changes nothing in roads, Living Villages or VoxeLibre.
- Time runs 5 times faster than the default `time_speed` 72, so villagers get fewer real seconds per game day and
  claims within a day are a conservative result.
- Births need two parents and a free bed; the tower had both adults and a reserved spare, but the run does not prove
  mates were within range, only that none occurred.
