# Arrival at Living Villages (#114)

Living Villages publishes a record once the bell is placed (API version 1:
`id`, `revision`, `bell`, `extent`, `buildings` with inclusive bounds including
supports and clearance). Buildings may still be pending or never complete; the
record stays eligible. A record without exactly one `belltower`, with malformed
bounds, or with an id mismatch is ineligible (`ineligible_village`); an absent
or other-version API is `village_unavailable` / `village_unsupported`, and
manual Roads and Towns behaviour is unaffected.

Layers: `src/village_adapter.lua` validates producer records (read only);
`src/village_destinations.lua` ranks nothing itself (general ranking is
unchanged) and implements the destination attachment; terrain routing,
planning and construction are the existing growth services.

## Spatial arrival rule

Far from the village the bell position only steers (distant waypoints avoid
every published building bound). In the final approach, `endpoint` builds a
bounded, deterministic candidate list:

1. For up to 21 buildings (evenly sampled), take the middle of each side at
   1, 3 and 6 nodes outside the building bounds: at most 252 candidates.
2. Discard candidates inside any building bound or farther than 8 nodes beyond
   the published `extent`.
3. Sort by squared distance to the bell, ties by x then z.
4. Snap each to the road grid (4 nodes from the cycle start); reject the snap
   if it moves more than two nodes on either axis or lands inside a building.
5. The first candidate whose column is surveyed and clear (natural, supported,
   three nodes of unprotected air headroom) and has an adjacent clear unprotected walking patch two nodes away at
   the same level wins.

Only such an endpoint can be a successful arrival, so an obstacle or building
away from the village never counts; failure is `blocked_destination` and the
existing alternative/fallback behaviour applies. `verify` re-reads the record
and nodes after construction, and `guard` rechecks record revision, walking
patch, protection and building bounds before any write. The claim
`village:<id>/arrival:<x>:<y>:<z>` is per arrival, so several roads may reach
one village; the existing footprint masking keeps a later road off an arrival
that is built or pending, so an arrival is never duplicated.
