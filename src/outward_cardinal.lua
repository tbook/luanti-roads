-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure cardinal assignment for automatic initial outward roads (#74, T1). The
-- caller supplies the settlement centre, its normalized exits (or why each is
-- unsupported), the state of each exit, the operations that already reserve or
-- interrupted exits, and attempts already made per direction. The result says,
-- for N, E, S and W, which exit (if any) should start that direction's road, and
-- why a direction is not served. Nothing here reads the world or storage, starts
-- work, or touches lifecycle state.
--
-- Directions: N=(0,+1), E=(+1,0), S=(0,-1), W=(-1,0); +z is north, as in
-- towns_adapter.lua and connectors.lua. An exit "aligned" with D faces D; a
-- "turn" exit is perpendicular to D; an "opposite" exit is never used.
local cardinal = {}

cardinal.VERSION = 1
cardinal.ORDER = {"N", "E", "S", "W"}
cardinal.MAX_ATTEMPTS = 2       -- attempts per direction before it is unavailable
cardinal.MAX_CANDIDATES = 4     -- candidates kept per direction

local VECTOR = {N = {x = 0, z = 1}, E = {x = 1, z = 0}, S = {x = 0, z = -1}, W = {x = -1, z = 0}}
local MAJOR = {wall_gatehouse = true, street = true}
local MINOR = {wall_postern = true, wall_opening = true}
local STATES = {open = true, tried = true, claimed = true, active = true, unreadable = true}
local BLOCKING = {claimed = true, active = true, unreadable = true}
local RESERVING = {built = true, partial = true, building = true}
local NO_KEY = {2, 0, 0, ""}    -- sorts after every real candidate key

local function err(code, reason)
    return nil, {code = code, reason = reason}
end

local function integer(n) return type(n) == "number" and n == math.floor(n) and math.abs(n) <= 31000 end
local function text(s) return type(s) == "string" and s ~= "" end

local function letter_of(v)
    if type(v) ~= "table" then return nil end
    for _, L in ipairs(cardinal.ORDER) do
        if v.x == VECTOR[L].x and v.z == VECTOR[L].z then return L end
    end
    return nil
end

local function relation(dir, L)
    local d = VECTOR[L]
    if dir.x == d.x and dir.z == d.z then return "aligned" end
    if dir.x == -d.x and dir.z == -d.z then return "opposite" end
    return "turn"
end

-- Keys are equal length; index 4 is always the exit id (a string), the rest are numbers.
local function less(a, b)
    for i = 1, #a do
        if a[i] ~= b[i] then return a[i] < b[i] end
    end
    return false
end

-- Aligned: major before minor, then nearest the centre line across the road.
-- Turn: furthest forward along D first, then major before minor. Exit id last.
local function candidate(exit, L, rel, center)
    local d = VECTOR[L]
    local dx, dz = exit.anchor.x - center.x, exit.anchor.z - center.z
    local major = MAJOR[exit.source] and 0 or 1
    if rel == "aligned" then
        local lateral = math.abs(dx * (-d.z) + dz * d.x)
        return {exit = exit, relation = rel, key = {0, major, lateral, exit.id}, deficit = 0}
    end
    local proj = dx * d.x + dz * d.z
    return {exit = exit, relation = rel, key = {1, -proj, major, exit.id}, deficit = -proj}
end

function cardinal.plan(input)
    if type(input) ~= "table" then return err("invalid_input", "input must be a table") end
    local center = input.center
    if type(center) ~= "table" or not integer(center.x) or not integer(center.z) then
        return err("invalid_input", "settlement centre needs integer x and z")
    end
    if type(input.exits) ~= "table" then return err("invalid_input", "exits must be a list") end
    local states = input.states or {}
    local attempts = input.attempts or {}
    local operations = input.operations or {}

    -- Normalize exits. Unknown sources are unsupported, as are exits the caller rejected.
    local exits, unsupported, by_id, seen = {}, {}, {}, {}
    for _, e in ipairs(input.exits) do
        if type(e) ~= "table" or not text(e.id) then return err("invalid_input", "exit id is required") end
        if seen[e.id] then return err("invalid_input", "duplicate exit id " .. e.id) end
        seen[e.id] = true
        local reason = e.unsupported
        if reason == nil and not (MAJOR[e.source] or MINOR[e.source]) then reason = "unknown exit source" end
        if reason ~= nil then
            if not text(reason) then return err("invalid_input", "unsupported reason must be text") end
            unsupported[#unsupported + 1] = {id = e.id, reason = reason}
        else
            if letter_of(e.direction) == nil then
                return err("invalid_input", "supported exit direction must be a cardinal unit vector")
            end
            if type(e.anchor) ~= "table" or not integer(e.anchor.x) or not integer(e.anchor.z) then
                return err("invalid_input", "supported exit anchor needs integer x and z")
            end
            local exit = {id = e.id, source = e.source,
                dir = {x = e.direction.x, z = e.direction.z},
                anchor = {x = e.anchor.x, z = e.anchor.z}}
            exits[#exits + 1] = exit
            by_id[e.id] = exit
        end
    end
    table.sort(exits, function(a, b) return a.id < b.id end)
    table.sort(unsupported, function(a, b) return a.id < b.id end)

    for id, s in pairs(states) do
        if not STATES[s] then return err("invalid_input", "unknown state for exit " .. tostring(id)) end
    end

    -- Operations. Each op is classified as:
    --   served:    a reserving status (built, partial, building) with a cardinal direction
    --              (assigned if it is a cardinal letter, else source_direction);
    --   uncertain: interrupted with writes_known ~= true and a direction;
    --   bare:      a reserving or uncertain status without any cardinal direction. Its exit
    --              is reserved (excluded from candidacy) but serves no direction;
    --   ignored:   any other status (terminal, unrecognized, or interrupted with known writes).
    -- Several ops on one exit resolve to one winner: served beats uncertain beats bare, then
    -- the smaller tostring(op.id), then the direction letter, then the status. Input order
    -- cannot change the winner because this is a total order over the record fields.
    -- Several exits claiming one direction: served beats uncertain, then the smaller exit id.
    -- The losing exit stays reserved but serves nothing. Within a direction the state is final.
    local RANK = {served = 3, uncertain = 2, bare = 1}
    local function op_before(a, b)
        if a.rank ~= b.rank then return a.rank > b.rank end
        if a.id ~= b.id then return a.id < b.id end
        if a.dir ~= b.dir then return a.dir < b.dir end
        return a.status < b.status
    end
    local winner = {}
    for _, op in ipairs(operations) do
        if type(op) ~= "table" or not text(op.exit_id) then return err("invalid_input", "operation exit id is required") end
        local kind
        if RESERVING[op.status] then
            kind = "served"
        elseif op.status == "interrupted" and op.writes_known ~= true then
            kind = "uncertain"
        end
        if kind then
            local L = (op.assigned ~= nil and VECTOR[op.assigned] ~= nil) and op.assigned or letter_of(op.source_direction)
            if not L then kind = "bare" end
            local c = {kind = kind, rank = RANK[kind], exit_id = op.exit_id, dir = L or "",
                id = tostring(op.id or ""), status = tostring(op.status)}
            if not winner[op.exit_id] or op_before(c, winner[op.exit_id]) then winner[op.exit_id] = c end
        end
    end
    local claims = {}
    for _, c in pairs(winner) do claims[#claims + 1] = c end
    table.sort(claims, function(a, b) return a.exit_id < b.exit_id end)
    local reserved, fixed = {}, {}
    for _, c in ipairs(claims) do
        reserved[c.exit_id] = true
        if c.dir ~= "" then
            local f = fixed[c.dir]
            if not f or c.rank > f.rank then
                fixed[c.dir] = {rank = c.rank, status = c.kind, exit_id = c.exit_id}
            end
        end
    end
    for L, f in pairs(fixed) do
        local e = by_id[f.exit_id]
        f.relation = e and relation(e.dir, L) or nil
    end

    local exhausted = {}
    local pending = {}
    for _, L in ipairs(cardinal.ORDER) do
        local a = attempts[L] or 0
        if not integer(a) or a < 0 then return err("invalid_input", "attempts must be non-negative integers") end
        if not fixed[L] then
            if a >= cardinal.MAX_ATTEMPTS then exhausted[L] = a else pending[#pending + 1] = L end
        end
    end

    -- Candidates per pending direction: open, supported, not opposite, top few by key.
    local options, opposite, blocked, in_use = {}, {}, {}, {}
    for _, L in ipairs(pending) do
        local all = {}
        options[L], opposite[L], blocked[L], in_use[L] = {}, {}, {}, {}
        for _, e in ipairs(exits) do
            local rel = relation(e.dir, L)
            local state = states[e.id]
            if rel == "opposite" then
                opposite[L][#opposite[L] + 1] = e.id
            elseif reserved[e.id] then
                in_use[L][#in_use[L] + 1] = e.id
            elseif BLOCKING[state] then
                blocked[L][#blocked[L] + 1] = e.id
            elseif state == nil or state == "open" then
                all[#all + 1] = candidate(e, L, rel, center)
            end
        end
        table.sort(all, function(a, b) return less(a.key, b.key) end)
        for i = 1, math.min(#all, cardinal.MAX_CANDIDATES) do options[L][i] = all[i] end
    end

    -- Exhaustive search over at most 5^4 combinations, each direction one candidate or none,
    -- exits distinct. Ranking: most served, fewest turns, least turn deficit, then keys in N,E,S,W order.
    local best
    local function better(a, b)
        if a.served ~= b.served then return a.served > b.served end
        if a.turns ~= b.turns then return a.turns < b.turns end
        if a.deficit ~= b.deficit then return a.deficit < b.deficit end
        for _, L in ipairs(pending) do
            if less(a.keys[L], b.keys[L]) then return true end
            if less(b.keys[L], a.keys[L]) then return false end
        end
        return false
    end
    local chosen, used = {}, {}
    local function search(i, served, turns, deficit)
        if i > #pending then
            local keys = {}
            for _, L in ipairs(pending) do keys[L] = chosen[L] and chosen[L].key or NO_KEY end
            local result = {served = served, turns = turns, deficit = deficit, pick = {}, keys = keys}
            for _, L in ipairs(pending) do result.pick[L] = chosen[L] end
            if not best or better(result, best) then best = result end
            return
        end
        local L = pending[i]
        chosen[L] = nil
        search(i + 1, served, turns, deficit)
        for _, c in ipairs(options[L]) do
            if not used[c.exit.id] then
                used[c.exit.id] = true
                chosen[L] = c
                local turn = c.relation == "turn"
                search(i + 1, served + 1, turns + (turn and 1 or 0), deficit + (turn and c.deficit or 0))
                used[c.exit.id] = nil
                chosen[L] = nil
            end
        end
    end
    search(1, 0, 0, 0)

    local owner = {}
    for _, L in ipairs(pending) do
        if best.pick[L] then owner[best.pick[L].exit.id] = L end
    end

    local directions, assigned = {}, {}
    for _, L in ipairs(cardinal.ORDER) do
        local r
        if fixed[L] then
            r = {status = fixed[L].status, exit_id = fixed[L].exit_id,
                relation = fixed[L].relation, code = fixed[L].status}
        elseif exhausted[L] then
            r = {status = "unavailable", code = "attempts_exhausted",
                reason = L .. " has used " .. exhausted[L] .. " attempts"}
        elseif best.pick[L] then
            local c = best.pick[L]
            r = {status = "assigned", exit_id = c.exit.id, relation = c.relation}
            assigned[#assigned + 1] = {direction = L, exit_id = c.exit.id, relation = c.relation}
        else
            local taken = {}
            for _, c in ipairs(options[L]) do
                if owner[c.exit.id] then taken[#taken + 1] = c.exit.id end
            end
            local ids = {}
            for _, u in ipairs(unsupported) do ids[#ids + 1] = u.id end
            if #taken > 0 then
                r = {status = "unavailable", code = "exits_used", exit_ids = taken,
                    reason = "candidate exits were assigned to other directions"}
            elseif #blocked[L] > 0 then
                r = {status = "unavailable", code = "blocked", exit_ids = blocked[L],
                    reason = "usable exits are claimed, active or unreadable"}
            else
                local reason = "no open supported exit faces or turns toward " .. L
                if #in_use[L] > 0 then
                    reason = reason .. "; exits in use by existing road: " .. table.concat(in_use[L], ", ")
                end
                r = {status = "unavailable", code = "no_exit_for_direction", opposite = opposite[L],
                    in_use = in_use[L], unsupported = ids, reason = reason}
            end
        end
        directions[L] = r
    end

    -- Execution order: aligned assignments first, then turns, each in N,E,S,W order.
    local order = {}
    for _, rel in ipairs({"aligned", "turn"}) do
        for _, a in ipairs(assigned) do
            if a.relation == rel then order[#order + 1] = a end
        end
    end

    return {version = cardinal.VERSION, directions = directions, order = order,
        next_direction = order[1] and order[1].direction or nil, unsupported = unsupported}
end

return cardinal
