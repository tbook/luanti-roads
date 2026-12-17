# Roads

A Luanti mod exploring terrain-aware country roads for VoxeLibre, with future
connections between Towns and Living Villages settlements.

## Status

This repository contains an early route planner for VoxeLibre. Server-privileged
players can select two endpoints and request a terrain survey and route plan.
Planning may generate terrain in a bounded region. An owner can build a ready
plan as a plain cobblestone road after terrain and protection are rechecked.

The first milestone will survey a bounded region between two manually selected
endpoints, find a route balancing distance, slope, turns, and earthworks, and
preview or build it using plain blocks. Bridges, tunnels, automatic destinations,
and settlement integration are later extensions.

- [Original brainstorm](docs/brainstorm.txt)
- [Engineering design](docs/engineering_design.md)

## Installation

Place this repository in a directory named `roads` under Luanti's `mods`
directory, or in a world's `worldmods` directory. Enable `roads` in a VoxeLibre
world. The mod depends on VoxeLibre's `mcl_core` and `mcl_init`; Towns and Living
Villages are not required.

## Commands

All commands require the server privilege. Use `/roads_start` at the first
endpoint, travel to the destination, then use `/roads_plan`. Check progress and
the selected endpoints, natural landings, and any connector lengths with
`/roads_status`; `/roads_cancel` cancels active work or releases a completed,
unbuilt plan. `/roads_preview` shows the route and any preserved Towns walking
path and paved transition in separate colors to its owner for 30 seconds. Preview requests are limited
to one every eight seconds. Only one
survey or ready plan can hold the server slot at a time. Use `/roads_build` to
construct your ready plan. The mod checks terrain and protection again before
writing; if construction is interrupted by an error, it reports partial work.
Construction currently permits up to 10,000 writes and 50,000 inspected nodes
per plan. These initial limits are tuning points, not latency guarantees; larger
plans must be shortened. Construction changes terrain and has no automatic
rollback; use a disposable world while playtesting.

Server-privileged `/roads_grow` manages growth from a built outward road:
`adopt <outward-op-id>` records it for growth, and `extend`, `status`, `cancel`,
`retry`, `retire` or `inspect <road-id>` act on the growth road. Extending or
retrying may generate terrain and builds one segment; these commands are always explicit.
When the optional Towns mod publishes completed settlements, a cycle steers toward
a compatible published exit and, once it is in range, can build a verified arrival
onto it; the road is only reported connected after its walking path is re-checked.
When Living Villages publishes a bell, growth can also approach its village and
finish beside a clear walking surface. The selected village's published building
bounds are excluded from its arrival. Other construction relies on the normal
terrain, protection and pre-write checks; village discovery is not a global
reservation of every building. Bell-published villages can still have buildings
whose placement never completes. See `docs/village_arrival.md`.

### Village departures (enabled by default)

Setting `roads_village_departures` (boolean, default `true`) lets a completed Living
Villages village originate roads when a player explores within 48 nodes of its bell:
two roads leave in opposite directions along one axis, and a road arriving from
another settlement counts as one of the two. They are ordinary outward roads that growth
extends. A side with no clear natural ground at the village edge is reported as
`blocked_departure` and not forced. Existing villages are backfilled when a player
first nears them. `/roads_village [status [village-id]]` shows each side. With the
setting off, nothing departs and incoming roads are not capped. See
`docs/road_growth_design.md` (#113).

### Automatic outward roads for new towns (disabled by default)

Setting `roads_outward_automatic` (boolean, default `false`) lets Roads detect a
newly completed Towns settlement near a player and build up to four outward roads,
one intended to grow north (`+z`), east, south and west, one at a time. Each starts
from a gate facing its direction or, outside the walls, turns from a perpendicular one;
minor exits (postern, opening) may be used, and a direction that cannot be served is
reported with a reason (two attempts per direction). Existing towns are never
backfilled. See
`docs/roads_outward.md` section 8. `/roads_outward_auto [status|on|off]` shows
state and pauses it. `/roads_outward [all|list|gate <exit-id>]` does the same four-direction
planning by hand; `gate <id>` builds a road from one extra major gate.

### Automatic growth (enabled by default)

Setting `roads_growth_automatic` (boolean, default `true`) lets a growth road
extend by itself when a player approaches its open endpoint. Set it to `false`
to disable. With the setting off there is
no sampling and nothing calls `extend` automatically; `/roads_grow` is unchanged.

When enabled, completed outward roads are registered for growth after their
verified seeds and seams pass the same checks as `/roads_grow adopt`. This also
backfills older verified, unadopted seeds without rebuilding roads: the server
examines at most one registry entry per second and retries failures on later
passes. `/roads_status` reports registration as pending, registered, disabled,
or blocked with a reason. Legacy roads without verified seeds and interrupted or
uncertain construction are not promoted. A changed or unavailable seam must be
resolved before registration; manual adoption remains available.
For roads built automatically or before a restart, `/roads_outward list` shows
nearby reserved gate operation IDs; `/roads_outward status <operation-id>`
inspects one, and `/roads_outward status <settlement-id>` inspects the latest.

When on, the server samples connected players about once per second. A player
who has been seen more than 56 horizontal nodes from an open endpoint (or more
than 16 nodes vertically away) and then comes within 48 nodes supplies one approach.
Players first seen close to an endpoint, after a login, or after a long teleport
do not. Each endpoint revision needs its own approach. Approaches queue (at most 16
endpoints, expiring after 30 seconds, with duplicates coalesced) and start when the
shared server slot is free; a planning or outward job that holds the slot is never
cancelled. Blocked (`stopped`) endpoints are never retried automatically: use
`/roads_grow retry`. Arming and the queue are session-only and are lost on restart.
`/roads_grow status <road-id>` explains whether automatic growth is enabled, queued,
waiting for a player, or blocked. During a cycle it also reports elapsed time by stage;
these in-memory timings are lost when the cycle ends. Earlier activation gives more
lead time but cannot guarantee completion before a player reaches the end, especially
when terrain or the shared server slot delays work. If the player is first observed
within 56 nodes of a newly published endpoint, they must leave that radius and
approach again before it can grow automatically.

## Development

`mod.conf` declares the mod and dependencies; `init.lua` wires the Luanti
adapters to the pure Lua planning modules under `src/`. Run the unit suite with
`lua5.1 tests/run.lua`. GitHub Actions runs the same suite for pull requests and
pushes to `main`.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
