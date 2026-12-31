# Country Roads

Roads leave Living Villages villages (and, optionally, Towns settlements) and
head toward other settlements as players travel. They follow the terrain, cross
narrow gaps on plank bridges and end in docks over water, with occasional
roadside buildings beside them. New villages can appear at the end of a road
that stops, and decorative stone masons work at the ends of roads that are still
growing.

- [Original brainstorm](docs/brainstorm.txt)
- [Engineering design](docs/engineering_design.md)

## Requirements

- VoxeLibre (`mcl_core`, `mcl_init`)
- Living Villages (required)
- Towns (optional): adds settlements as road origins and growth targets
- `mobs_mc` (optional): needed for the working masons
- `mcl_walls` (optional)

## Installation

Place this repository in a directory named `country_roads` under Luanti's `mods`
directory, or in a world's `worldmods` directory. Enable `country_roads` in a VoxeLibre
world.

Roads changes terrain and has no rollback. Try it in a disposable world first.

## Settings

| Setting | Default | What it does |
| --- | --- | --- |
| `roads_growth_automatic` | `true` | Roads extend by themselves when a player approaches an open road end. |
| `roads_village_departures` | `true` | Completed Living Villages villages send out two roads when a player first comes near. |
| `roads_outward_automatic` | `true` | Newly completed Towns settlements build up to four outward roads. |
| `roads_local_paths` | `true` | After the main roads, a new town's leftover exits get short local paths to a main road or an outlying building. Only where `roads_outward_automatic` runs. |
| `roads_village_spawn` | `true` | Tries once to build a village near a road end that stopped or ended at a dock. |
| `roads_roadside_buildings` | `true` | Occasional buildings beside newly built plain road legs. |
| `roads_roadside_spacing_min` | `200` | Minimum spacing in nodes between roadside buildings and settlements. |
| `roads_roadside_spacing_max` | `320` | Maximum spacing in nodes between roadside buildings and settlements. |
| `roads_mason_enabled` | `true` | Shows decorative masons at the ends of growing roads. |

## Roadside buildings

With `roads_roadside_buildings` on, a newly built plain road leg can get a small
building beside it. Buildings are kept between the spacing minimum and maximum
from other buildings and settlements. This needs Living Villages.

## Village spawn

With `roads_village_spawn` on (the default), a road that has stopped, or that
ended at a dock, gets one attempt to build a village near its end. The attempt
can fail, and that is fine: the road simply stays as it is. This needs Living
Villages.

## Commands and automation

Commands that change the world require the server privilege.

- `/roads_status` shows the active or most recent outward run or growth
  operation, or the job holding the shared server slot.
- `/roads_cancel` cancels the active outward or growth job and frees the slot.
- `/roads_preview [growth-road-id]` shows your last outward road (or the named
  growth road, including its dock approach) as temporary particles for 30
  seconds. Requests are limited to one every eight seconds.
- `/roads_village [status [village-id]]` shows the departure state of each side of
  a Living Villages village.
- `/roads_village_spawn <growth-road-id> [terminal]` tries once to spawn a
  village near the end of a growth road.
- `/roads_outward_auto [status|on|off]` shows or pauses automatic outward roads
  for new Towns settlements.
- `/roads_outward [all|list|gate <exit-id>|paths]` plans outward roads by hand for the
  four directions, or builds one road from a single gate. `paths` gives each other
  open exit of the nearest town one try at a short two-block-wide local path (path
  blocks on level ground, cobble stairs and slabs where it climbs) that joins one of
  the town's built main roads or ends beside an outlying building (a seeded coin flip
  picks which first, the other is the fallback). A path never grows and never counts
  as a main road.
- `/roads_grow` manages growth from a built outward road: `adopt <outward-op-id>`
  registers it for growth; `extend`, `status`, `cancel`, `retry`, `retire` and
  `inspect <road-id>` act on a growth road. `extend` and `retry` may generate
  terrain and build one segment. They only run when you ask.

Only one road job can hold the server slot at a time. Before writing, Roads
checks terrain and protection again. If construction fails partway, the command
reports the partial work. Each plan is limited to 10,000 writes and 50,000
inspected nodes; these are tuning points, not timing guarantees.

### Automatic growth

When `roads_growth_automatic` is on, the server checks connected players about
once per second. A player who was more than 56 nodes away from an open road end
and then comes within 48 nodes of it starts one growth cycle for that end.
Blocked (`stopped`) ends are not retried automatically; use `/roads_grow retry`.
The queue and arming state are kept in memory and are lost on restart.
`/roads_grow status <road-id>` explains whether a road is queued, waiting for a
player, or blocked. A road that is first noticed within 56 nodes of a new end
must be left and re-approached before it grows automatically.

Completed outward roads are registered for growth after their checks pass, the
same checks as `/roads_grow adopt`. Older verified roads are registered slowly
in the background. `/roads_status` shows registration as pending, registered,
disabled, or blocked with a reason.

### Masons

When `roads_mason_enabled` is on, a decorative stone mason appears at the open
end of a growing road while a connected player is within 64 nodes horizontally
and 32 vertically. It faces the road's preferred direction, taps and puffs dust,
and disappears when the road stops, is retired, or is connected. Masons are not
saved, cannot be interacted with, and need the `mobs_mc` villager model. Without
it they are disabled. They only read growth state and do not affect growth.

## Development

`mod.conf` declares the mod and its dependencies. `init.lua` connects Luanti to
the pure Lua planning modules under `src/`. Run the unit suite with
`lua5.1 tests/run.lua`. GitHub Actions runs the same suite on pushes to `main`.

## License

Code is GPL-3.0-or-later; see [LICENSE](LICENSE). Media (`schematics/` and
`textures/`) is CC-BY-SA-4.0; see [LICENSE-media.md](LICENSE-media.md). For the
attribution of the schematics, see
[schematics/roadside/NOTICE.md](schematics/roadside/NOTICE.md).
