# Road shape layout foundation

`src/road_shapes.lua` provides a pure, bounded candidate layout for integer
raster columns. It prefers a bottom slab on the high side of a rise and uses
an oriented stair where needed. It compares both ends of each shared cardinal
edge, limits the difference to half a node, and can lock columns to full
blocks. Its deterministic greedy choices can fail even when a layout exists;
failure is not proof that no solution exists. It has an explicit work limit.

This module is **not connected to construction**. Roads still use full blocks.
Before activation, integration must validate and persist the chosen nodes and
orientations, protect Towns transitions and existing world nodes, and account
for shaped surfaces in previews, construction and growth. In particular, a
growth seam must authenticate its exact shaped nodes during survey: slabs and
stairs are currently obstacles, and globally treating them as natural ground
would allow roads to overwrite unrelated structures. It must also preserve and
validate those nodes through seam derivation, extension and recovery. Finally,
exercise actual collision and orientation behavior in a disposable VoxeLibre
world; the pure geometry checks alone cannot verify engine nodeboxes.
