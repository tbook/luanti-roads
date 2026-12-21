# Terminal dock candidate discovery

`src/dock_candidates.lua` provides a read-only, resumable first-stage geometry
search. It does not attach docks to roads, create plans, load mapblocks, or write
nodes. Create one `cycle = new_cycle()` for each growth cycle, and pass that
same token to every `new(terrain, endpoint, outward, access, classify, has_timer, cycle, patch)`
call in that cycle. Discard it when the cycle ends. Call `new` with
an already completed fallback survey (`terrain` with `bounds`, `owner` and
`get_column`), the lattice endpoint, and read-only access functions as used by
`surface.lua`. The caller must load already emerged mapblocks in bounded tiles
before inspection, using the survey job scheduling pattern; this module never
loads or generates mapblocks. Unloaded or otherwise unavailable nodes fail
closed. `has_timer(pos)` must return a boolean. Call `job:step(max_work)` from
the existing scheduled work loop until `status` is `succeeded` or `failed`.
Each step performs at most that many work units, including live node
observations, survey column lookups, cached-column lookups, flood and boat
steps, and observation assembly. All jobs in a cycle share a limit of 200,000
live node observations and a column cache. Jobs run sequentially: finish or
cancel a job before starting another with the same token. `job:cancel()`
releases the token; failed or cancelled jobs discard the cache but retain the
spent budget. Bounds may change between jobs; a change clears the column cache
but retains the spent budget. The owner, access table, classifier and timer
function must remain the same throughout the cycle, and the caller must not
mutate the access functions during it. Job metrics count that job's
observations, excluding cached reads.

## Search stages

Each lattice position goes through these stages. Only the last reads live nodes.

1. **Survey prefilter.** `terrain.get_column` rejects a site cheaply. Water is a
   column with status `water` whose first blocker is `mcl_core:water_source`;
   land is a column with status `ok` and the surface band the live land rule
   needs. A masked, outside, unknown or otherwise unexpected column rejects the
   site. The survey never approves a site: every column of a surviving site is
   read live. Each uncached lookup costs one work unit, because the survey copies
   the column it returns.
2. **Boat water.** The deck, first water row and open-water rectangle must lead
   to open water. Starting two rows past the dock tip, a walk over 4-connected
   cells whose whole 3x3 neighbourhood is surveyed source water at the dock's
   water level must reach 32 nodes of straight-line horizontal distance. It
   fails after visiting 1,500 cells or running out of cells. This rejects ponds
   and channels that are only one to two nodes wide. It uses survey data only,
   applies to every existing shape (ordinary and direct), and is not rechecked
   at build, since nothing is written there.
3. **Reachability order.** A flood over the surveyed four-node lattice from the
   road end (45 degrees per step, grade at most 1:4, never directly backwards,
   at most 8 nodes behind the end, never beyond 96 nodes) finds landings that
   can be entered along the dock heading. Landings that the flood does not reach
   need a long loop and are tried last, in their original order. The flood only
   orders sites; it never makes one qualify and never rejects one. The direct
   version 2 candidate always comes first.
4. **Live verification.** The remaining sites are read live, each column from the
   top of the bounds down to one node below the water level, stopping at the
   first bad node. The checks are unchanged: exact node names, metadata, timer,
   protection, support, air up to the top of the bounds and natural light 15 at
   the top. Any nil, error or unknown fails closed. Candidate `observations`
   cover those columns only and still satisfy `dock_geometry.evidence`.

## Limits and metrics

The cycle limit of 200,000 live observations, three results and 256 sites is
unchanged. The 256-site limit counts only sites read live (`metrics.sites`).
`metrics.considered` counts lattice positions examined, `survey_rejected` those
the prefilter rejected, `boat_rejected` those the boat rule rejected, and
`deferred` those tried late. If the budget runs out after at least one
candidate was found, the job succeeds with those candidates, `job.truncated` and
`metrics.truncated` are true. With none found it fails with `observation_budget`
as before. Growth records `considered`, live-read `sites`, `boat_rejected`,
`deferred` and `truncated` in the dock diagnostics and shows them in
`/roads_grow status`.

Every rejected site is counted by reason in `metrics.reasons`: `outside` (the rectangle leaves the
survey), `no_water`, `frozen` (water whose first blocker is `mcl_core:ice`; ice is not dockable
water), `water_level`, `landing` (the landing is not dry natural ground, usually because the
site itself is water), `shore` (a shore row is neither water nor land), `narrow_water` (no open
rectangle of water). Growth sums them over the dock phase (`dock.reasons`). When no candidate
works growth may repeat discovery from a seam further back, with the same cycle token; see
`road_growth_design.md`, Shore docks (#181).

Ordinary shore candidates are version 1 data. The landing is row zero; direction points
from land toward water, and `arrival_heading` uses planner heading indices. The
three-wide deck occupies rows zero through `length - 1` inclusive. All rows from
`first_water_row` through `first_water_row + 13` and sides -4 through +4 were
checked for exposed still water. `observations` records exact node identities,
metadata, timer and protection state for checked columns; later composition
must independently revalidate them and apply all normal overlap, resource and
construction safeguards. Candidate qualification does not prove the planner can
route to the landing. Growth routes to candidates in order and constructs only
after composing a supported approach and dock. No discovery result alone
authorizes construction.

`src/dock_geometry.lua` supplies a separate pure `footprints(candidate)` helper
for version 1 and version 2 geometry. It checks fixed dimensions, material, elevation,
direction, arrival heading and coordinate limits, then derives deck positions
and broad-water positions. It does not validate observations, terrain,
protection, joins or construction.
The separate `evidence(candidate, bounds, classify)` helper independently
checks the candidate's required land, transition, water and open-air nodes and
returns a bounded subset of exact expectations and top-of-window light check
positions. It rejects missing or unsafe observations and a falsely reported
first water row. Construction preflight rechecks the returned expectations and
natural light and independently validates the approach, join, writes, and total
resource limits.

Candidates use the source endpoint's four-node lattice. Direction chooses the
largest component of the preferred outward vector, breaking equal magnitudes
in favor of X. Sites sort (before the reachability order above) by squared distance, absolute lateral offset, signed
lateral offset, then coordinates. The initial search conservatively requires the
largest possible check rectangle to fit inside the survey bounds. Live node reads are
memoized by column within a cycle; unknown values fail closed. Outdoor exposure
requires full daylight at the top of the surveyed window. Oak planks use
`mcl_core:wood`.

A verified cardinal road seam may also offer a version 2 direct candidate before
ordinary shore candidates. Its direction follows the current seam heading; the
ordinary search continues to use the preferred outward vector. The road's
three-wide cap at row 1 must consist of preserved full cobble. The deck starts
at row 2 and is level with the road or one block higher; it never writes the
seam. Direct candidates accept a slanted shore: the first three-wide water row
is 2 through 4, and the nine-wide, fourteen-long open-water rectangle may begin
up to two rows later. Every intervening column beneath the deck must still be
exposed source water with clear headroom. The separately validated seam join,
exact observations, daylight, overlap and write checks apply at construction.

In a disposable Testlandia copy, a retry at road endpoint (347, 1, 181)
completed a direct port with tip (359, 2, 181) and 33 writes. The shoreline
needed the broad-water rectangle to begin two rows after the first three-wide
water row. The live world was not modified.
