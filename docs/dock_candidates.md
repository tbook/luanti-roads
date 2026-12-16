# Terminal dock candidate discovery

`src/dock_candidates.lua` provides a read-only, resumable first-stage geometry
search. It does not attach docks to roads, create plans, load mapblocks, or write
nodes. Create one `cycle = new_cycle()` for each growth cycle, and pass that
same token to every `new(terrain, endpoint, outward, access, classify, has_timer, cycle, patch)`
call in that cycle. Discard it when the cycle ends. Call `new` with
an already completed fallback survey's bounds and owner, the lattice endpoint,
and read-only access functions as used by `surface.lua`. The caller must load
already emerged mapblocks in bounded tiles before inspection, using the survey
job scheduling pattern; this module never loads or generates mapblocks. Unloaded
or otherwise unavailable nodes fail closed. `has_timer(pos)` must
return a boolean. Call `job:step(max_work)` from the existing scheduled work
loop until `status` is `succeeded` or `failed`. Each step performs at most that
many work units, including node observations, cached-column lookups and
observation assembly. All jobs in a cycle share a limit of 200,000 node
observations and a column cache. Jobs run sequentially: finish or cancel a job
before starting another with the same token. `job:cancel()` releases the token;
failed or cancelled jobs discard the cache but retain the spent budget. Bounds may change between jobs; a change clears the column cache but retains
the spent budget. The owner, access table, classifier and timer function must
remain the same throughout the cycle, and the caller must not mutate the access functions during it.
Job metrics count that job’s observations, excluding cached reads. An exhausted budget
fails the job rather than presenting a partial result as complete.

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
in favor of X. Sites sort by squared distance, absolute lateral offset, signed
lateral offset, then coordinates. The initial search conservatively requires the
largest possible check rectangle to fit inside the survey bounds. Node reads are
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
