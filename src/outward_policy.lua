-- SPDX-License-Identifier: GPL-3.0-or-later
-- Selection and seeded target policy for /roads_outward. Pure: the caller
-- supplies the requester position, the completed Towns settlements, the
-- normalized exits and the service's eligibility answers. Nothing here starts
-- work, touches the service lifecycle, or uses the global random state.
local policy = {}

policy.VERSION = 1
policy.RADIUS = 512            -- settlement search radius, horizontal nodes
policy.MAX_SETTLEMENTS = 32    -- Towns API v1 returns at most this many records
policy.MIN_DISTANCE = 64       -- candidate distance from the outward planning landing
policy.MAX_DISTANCE = 128
policy.MAX_ANGLE = 45          -- degrees either side of the exit's outward direction
policy.TURN_MIN_ANGLE = 45     -- turn sector: degrees from the exit's direction toward the assigned one
policy.TURN_MAX_ANGLE = 80
policy.MAX_COUNT = 4           -- candidates per request
policy.MAX_SEPARATION = 192    -- requested and resolved endpoint separation limit
policy.MAX_COORDINATE = 31000
local LANDING_SLACK = 11       -- resolved start may move 8 along and 3 across from the nominal landing
local SNAP_SLACK = 3           -- resolved goal snaps at most 3 nodes from the target
local DRAW_LIMIT = 64          -- bounded generator draws per request
local WARMUP = 8               -- discarded generator draws
local MODULUS = 2147483647     -- Park-Miller minimal standard generator (2^31 - 1)
local MULTIPLIER = 16807       -- products stay below 2^53, so doubles are exact

local function err(code, reason, extra)
    local result = extra or {}
    result.code = code; result.reason = reason
    return nil, result
end

local function integer(n) return type(n) == "number" and n == math.floor(n) and math.abs(n) <= policy.MAX_COORDINATE end
local function finite(n) return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge end

-- A local generator seeded from the request identity only. It never reads or
-- writes math.random, so other code's random sequence is unaffected.
local function generator(text)
    local h = 0
    for i = 1, #text do h = (h * 31 + text:byte(i)) % MODULUS end
    local state = h % (MODULUS - 1) + 1
    local function unit()
        state = (state * MULTIPLIER) % MODULUS
        return state / MODULUS
    end
    for _ = 1, WARMUP do unit() end
    return unit
end

local function squared(dx, dz) return dx * dx + dz * dz end

-- Requested separation (anchor to target) and a conservative bound on the
-- resolved separation: the resolved start lies within LANDING_SLACK of the
-- nominal landing and the resolved goal within SNAP_SLACK of the target.
function policy.within_separation(anchor, nominal, target)
    local requested2 = squared(target.x - anchor.x, target.z - anchor.z)
    if requested2 > policy.MAX_SEPARATION * policy.MAX_SEPARATION then return false end
    local to_nominal = math.sqrt(squared(target.x - nominal.x, target.z - nominal.z))
    return to_nominal + LANDING_SLACK + SNAP_SLACK <= policy.MAX_SEPARATION
end

-- Integer candidate check. The nominal landing and target are integers, so
-- the distance and angle tests are exact. Returns true, or false and the
-- rejection reason: "outside_bounds" (distance, angle, coordinate or
-- separation), "in_settlement" or "too_far" (separation limit). A turn (the
-- assigned unit vector `turn`) uses the float sector test instead.
local function acceptable(desc, nominal, t, turn)
    local vx, vz = t.x - nominal.x, t.z - nominal.z
    local d = desc.direction
    if turn then
        local angle = math.deg(math.atan2(vx * turn.x + vz * turn.z, vx * d.x + vz * d.z))
        if angle < policy.TURN_MIN_ANGLE or angle > policy.TURN_MAX_ANGLE then return false, "outside_bounds" end
    else
        local dot = vx * d.x + vz * d.z
        if dot <= 0 or 2 * dot * dot < squared(vx, vz) then return false, "outside_bounds" end -- within 45 degrees
    end
    local d2 = squared(vx, vz)
    if d2 < policy.MIN_DISTANCE * policy.MIN_DISTANCE or d2 > policy.MAX_DISTANCE * policy.MAX_DISTANCE then return false, "outside_bounds" end
    for _, r in ipairs(desc.footprint or {}) do
        if t.x >= r.x1 and t.x <= r.x2 and t.z >= r.z1 and t.z <= r.z2 then return false, "in_settlement" end
    end
    if not integer(t.x) or not integer(t.z) then return false, "outside_bounds" end
    if not policy.within_separation(desc.anchor, nominal, t) then return false, "too_far" end
    return true
end

-- The planning landing: the first node the connector may resolve to, one step
-- beyond the built exit's length, on the lateral centre of its columns.
local function nominal_landing(desc)
    local d = desc.direction
    local lateral = {x = -d.z, z = d.x}
    local centre = math.floor((desc.offsets.min + desc.offsets.max) / 2 + 0.5)
    return {x = desc.anchor.x + (desc.length + 1) * d.x + centre * lateral.x,
        z = desc.anchor.z + (desc.length + 1) * d.z + centre * lateral.z}
end

-- The mapgen seed is kept as its decimal text, exactly as Luanti reports it.
-- It is never parsed as a double (64-bit seeds exceed 2^53). A number is only
-- accepted when it is an integer that a double holds exactly.
local SEED_MAX_LENGTH = 64
local function seed_text(seed)
    if type(seed) == "number" then
        if seed == math.floor(seed) and math.abs(seed) <= 2 ^ 53 then return string.format("%.0f", seed) end
        return nil
    end
    if type(seed) ~= "string" or seed == "" or #seed > SEED_MAX_LENGTH or seed:find("|", 1, true) then return nil end
    return seed
end

-- Why a nearby settlement was skipped at settlement level, as a phrase that
-- follows the settlement id. Exit-scoped states never reach this table: the
-- settlement-level query does not report them (they surface as no_usable_exit).
local BLOCKED_REASON = {
    reserved = "is reserved for outward roads",
    active = "already has an outward road in progress",
    unreadable = "has an unreadable outward record and is not usable",
}

-- Towns publishes no major/minor flag on an exit, only its provenance
-- (`source`; see towns/docs/roads_integration.md). Roads derives "major gate"
-- from it here and nowhere else: a gatehouse approach or an unwalled town's
-- street ramp is major; a postern or a bare wall opening is minor. Revise this
-- table to change which exits receive outward roads.
local MAJOR_SOURCES = {wall_gatehouse = true, street = true}
local MINOR_SOURCES = {wall_postern = true, wall_opening = true}
function policy.is_major_exit(source)
    return MAJOR_SOURCES[source] == true
end

-- The exits of one settlement that an outward road may start from, in stable
-- exit-id order. Pure and read-only; nothing is started or reserved.
-- input = {settlement = record, exit(settlement, exit_id) -> descriptor | nil,
--   err, eligibility(settlement_id, exit_id) -> state, detail}
-- Returns {eligible = {{exit_id, descriptor}...}, skipped = {{settlement_id,
-- exit_id, state, reason?, source?}...}, published = n}. skipped states:
-- "unsupported" (Towns or the connector cannot use the exit), "minor" (not a
-- major gate), or the service's own state ("reserved", "active", "claimed",
-- "unreadable", ...). A built, partial or uncertain road on one exit only
-- skips that exit.
function policy.exits(input)
    if type(input) ~= "table" or type(input.settlement) ~= "table" or type(input.settlement.id) ~= "string"
        or type(input.exit) ~= "function" or type(input.eligibility) ~= "function" then
        return err("invalid_request", "a settlement, exit lookup and eligibility lookup are required")
    end
    local settlement = input.settlement
    local ids, seen = {}, {}
    for _, e in ipairs(settlement.exits or {}) do
        if type(e) == "table" and type(e.id) == "string" and not seen[e.id] then
            seen[e.id] = true; ids[#ids + 1] = e.id
        end
    end
    table.sort(ids)
    local result = {eligible = {}, skipped = {}, published = #ids}
    -- Optional `exit_id` names the single exit to consider: the others are not
    -- listed, and a minor exit (postern, opening) is allowed. Automatic
    -- cardinal roads choose the exit themselves (src/outward_cardinal.lua).
    local only = input.exit_id
    if only ~= nil and type(only) ~= "string" then return err("invalid_request", "exit_id must be a string") end
    for _, id in ipairs(ids) do
      if only == nil or id == only then
        local desc, why = input.exit(settlement, id)
        if not desc then
            result.skipped[#result.skipped + 1] = {settlement_id = settlement.id, exit_id = id,
                state = "unsupported", reason = type(why) == "table" and why.reason or nil}
        elseif not policy.is_major_exit(desc.source) and not (only and MINOR_SOURCES[desc.source]) then
            local _, detail = input.eligibility(settlement.id, id)
            result.skipped[#result.skipped + 1] = {settlement_id = settlement.id, exit_id = id,
                state = "minor", source = desc.source, reason = "not a major gate, source " .. tostring(desc.source),
                op_state = type(detail) == "table" and detail.state or nil,
                op_id = type(detail) == "table" and detail.op_id or nil}
        else
            local state, detail = input.eligibility(settlement.id, id)
            if state == "open" then
                result.eligible[#result.eligible + 1] = {exit_id = id, descriptor = desc}
            else
                result.skipped[#result.skipped + 1] = {settlement_id = settlement.id, exit_id = id,
                    state = tostring(state), source = desc.source,
                    op_state = type(detail) == "table" and detail.state or nil,
                    op_id = type(detail) == "table" and detail.op_id or nil}
            end
        end
      end
    end
    return result
end

local function by_identity(a, b)
    if a.d2 ~= b.d2 then return a.d2 < b.d2 end
    return a.id < b.id
end

local CARDINAL = {N = {x = 0, z = 1}, E = {x = 1, z = 0}, S = {x = 0, z = -1}, W = {x = -1, z = 0}}

local function cardinal_letter(v)
    for letter, c in pairs(CARDINAL) do
        if c.x == v.x and c.z == v.z then return letter end
    end
    return nil
end

-- input = {
--   requester = {x, z},          -- horizontal feet position
--   world_seed = string|integer, -- the world's mapgen seed
--   settlements = {record...},   -- completed, validated Towns records (any order)
--   exit(settlement, exit_id) -> descriptor | nil, err   -- towns adapter
--   eligibility(settlement_id, exit_id?) -> state, detail  -- service
--   count = 1..4 (optional, default 4)
--   exit_id = string (optional): consider only this exit, which may be a minor one
--   assigned = {x, z} cardinal unit vector (optional; nil means the exit's own
--              direction): N=(0,1), E=(1,0), S=(0,-1), W=(-1,0)
-- }
-- Returns {settlement_id, exit_id, settlement_distance, descriptor, nominal,
-- candidates, policy} or nil, {code, reason, ...}. Never clamps: a target that
-- breaks a bound is dropped, and no bound is relaxed. An assigned direction
-- opposite the exit's facing is refused ("opposite_direction").
function policy.select(input)
    if type(input) ~= "table" then return err("invalid_request", "a selection request is required") end
    local q = input.requester
    if type(q) ~= "table" or not finite(q.x) or not finite(q.z) then
        return err("invalid_request", "a horizontal requester position is required")
    end
    local seed = seed_text(input.world_seed)
    if not seed then
        return err("invalid_request", "the world seed is required: a non-empty string of at most 64 characters without '|'")
    end
    if type(input.settlements) ~= "table" then return err("invalid_request", "settlements are required") end
    if type(input.exit) ~= "function" or type(input.eligibility) ~= "function" then
        return err("invalid_request", "exit and eligibility lookups are required")
    end
    local count = input.count == nil and policy.MAX_COUNT or input.count
    if not integer(count) or count < 1 or count > policy.MAX_COUNT then
        return err("invalid_request", "between 1 and " .. policy.MAX_COUNT .. " targets may be requested", {limit = policy.MAX_COUNT, observed = count})
    end
    if input.assigned ~= nil and (type(input.assigned) ~= "table" or cardinal_letter(input.assigned) == nil) then
        return err("invalid_request", "assigned must be a cardinal unit vector {x, z}: N=(0,1), E=(1,0), S=(0,-1), W=(-1,0)")
    end

    -- Nearest first, then by stable id. Duplicate ids are ignored.
    local ranked, seen = {}, {}
    for _, s in ipairs(input.settlements) do
        local c = type(s) == "table" and s.center
        if type(s) == "table" and type(s.id) == "string" and s.id ~= "" and not seen[s.id]
            and type(c) == "table" and integer(c.x) and integer(c.z) then
            local d2 = squared(c.x - q.x, c.z - q.z)
            if d2 <= policy.RADIUS * policy.RADIUS then
                seen[s.id] = true
                ranked[#ranked + 1] = {d2 = d2, id = s.id, record = s}
            end
        end
    end
    table.sort(ranked, by_identity)
    -- Towns currently caps nearby results at 32. Keep the pure policy bounded
    -- too if a caller supplies a larger list, retaining the nearest records.
    while #ranked > policy.MAX_SETTLEMENTS do ranked[#ranked] = nil end

    local blocked, open = {}, {}
    for _, entry in ipairs(ranked) do
        local state = input.eligibility(entry.id)
        if state == "open" then
            open[#open + 1] = entry
        else
            blocked[#blocked + 1] = {settlement_id = entry.id, state = tostring(state),
                reason = BLOCKED_REASON[state] or "is not usable"}
        end
    end
    if #open == 0 then
        if #ranked == 0 then
            return err("no_eligible_settlement", "no completed settlement within " .. policy.RADIUS .. " nodes",
                {considered = 0, blocked = blocked, radius = policy.RADIUS})
        end
        return err("no_eligible_settlement", "no completed settlement within " .. policy.RADIUS
            .. " nodes is open for an outward road: " .. #ranked .. " found, none open",
            {considered = #ranked, blocked = blocked, radius = policy.RADIUS})
    end

    -- Try each open settlement nearest-first. The nearest one with a usable
    -- exit wins; ties and exits are stable by identity. Towns' result cap bounds
    -- settlement lookups and the service eligibility checks above.
    local chosen, descriptor, exit_id, skipped, no_exits
    skipped, no_exits = {}, {}
    for _, entry in ipairs(open) do
        local listed, listed_why = policy.exits({settlement = entry.record, exit = input.exit,
            eligibility = input.eligibility, exit_id = input.exit_id})
        if not listed then return nil, listed_why end
        if listed.published == 0 then
            no_exits[#no_exits + 1] = {settlement_id = entry.id, reason = "has no published exits"}
        end
        for _, item in ipairs(listed.skipped) do skipped[#skipped + 1] = item end
        if listed.eligible[1] then
            chosen, descriptor, exit_id = entry, listed.eligible[1].descriptor, listed.eligible[1].exit_id
            break
        end
    end
    if not chosen then
        return err("no_usable_exit", "no open settlement within " .. policy.RADIUS
            .. " nodes has an eligible major gate: " .. #open .. " open settlement(s) checked",
            {settlement_id = open[1].id, skipped = skipped, no_exits = no_exits,
                blocked = blocked, considered = #ranked})
    end

    local d = descriptor.direction
    -- The assigned direction: aligned (default) keeps the exit's own sector;
    -- a perpendicular assignment is a turn; the opposite is refused.
    if not cardinal_letter(d) then return err("invalid_request", "the exit's direction is not cardinal") end
    local a = input.assigned or {x = d.x, z = d.z}
    a = {x = a.x, z = a.z}
    local relation, turn, seed_suffix = "aligned", nil, ""
    if a.x == -d.x and a.z == -d.z then
        return err("opposite_direction", "the assigned direction " .. cardinal_letter(a) .. " is opposite the exit's facing",
            {settlement_id = chosen.id, exit_id = exit_id, assigned = a})
    elseif not (a.x == d.x and a.z == d.z) then
        relation, turn = "turn", a
        seed_suffix = "|turn:" .. cardinal_letter(a)
    end

    local nominal = nominal_landing(descriptor)
    local unit = generator(seed .. "|" .. chosen.id .. "|" .. exit_id .. "|" .. policy.VERSION .. seed_suffix)
    local lateral = {x = -d.z, z = d.x}
    local targets, draws = {}, 0
    local rejected = {outside_bounds = 0, in_settlement = 0, too_far = 0, duplicate = 0}
    while #targets < count and draws < DRAW_LIMIT do
        draws = draws + 1
        local distance = policy.MIN_DISTANCE + unit() * (policy.MAX_DISTANCE - policy.MIN_DISTANCE)
        local ux, uz
        if turn then
            local angle = (policy.TURN_MIN_ANGLE + unit() * (policy.TURN_MAX_ANGLE - policy.TURN_MIN_ANGLE)) * math.pi / 180
            ux = math.cos(angle) * d.x + math.sin(angle) * turn.x
            uz = math.cos(angle) * d.z + math.sin(angle) * turn.z
        else
            local angle = (unit() * 2 - 1) * policy.MAX_ANGLE * math.pi / 180
            ux = math.cos(angle) * d.x + math.sin(angle) * lateral.x
            uz = math.cos(angle) * d.z + math.sin(angle) * lateral.z
        end
        local t = {x = math.floor(nominal.x + distance * ux + 0.5), z = math.floor(nominal.z + distance * uz + 0.5)}
        local duplicate = false
        for _, existing in ipairs(targets) do
            if existing.x == t.x and existing.z == t.z then duplicate = true end
        end
        if duplicate then
            rejected.duplicate = rejected.duplicate + 1
        else
            local ok, why = acceptable(descriptor, nominal, t, turn)
            if ok then targets[#targets + 1] = t else rejected[why] = rejected[why] + 1 end
        end
    end
    if #targets == 0 then
        return err("no_target", "no seeded target within " .. policy.MIN_DISTANCE .. "-" .. policy.MAX_DISTANCE
            .. " nodes of the exit's landing satisfied the bounds (" .. draws .. " draws: "
            .. rejected.outside_bounds .. " outside bounds, " .. rejected.in_settlement .. " inside the source settlement, "
            .. rejected.too_far .. " too far, " .. rejected.duplicate .. " duplicate)",
            {settlement_id = chosen.id, exit_id = exit_id, draws = draws, rejected = rejected})
    end

    local settlement_distance = math.sqrt(chosen.d2)
    return {settlement_id = chosen.id, exit_id = exit_id, settlement_distance = settlement_distance,
        descriptor = descriptor, nominal = nominal, candidates = targets,
        policy = {version = policy.VERSION, seed = seed, radius = policy.RADIUS,
            requester = {x = q.x, z = q.z}, settlement_distance = settlement_distance,
            direction = {x = d.x, z = d.z}, nominal = {x = nominal.x, z = nominal.z},
            distance_range = {policy.MIN_DISTANCE, policy.MAX_DISTANCE}, max_angle = policy.MAX_ANGLE,
            assigned = {x = a.x, z = a.z}, relation = relation,
            turn_angle_range = {policy.TURN_MIN_ANGLE, policy.TURN_MAX_ANGLE},
            draws = draws, count = #targets}}
end

return policy
