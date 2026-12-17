-- SPDX-License-Identifier: GPL-3.0-or-later
-- Privileged chat-command adapters; all state and work live in src/jobs.lua.
local commands={}

local function fmt_point(p)
    if type(p)~="table" then return "unknown" end
    return string.format("(%.1f, %.1f, %.1f)",p.x,p.y,p.z)
end
local function path_length(path,previous)
    local length=0
    for _,p in ipairs(path or {}) do
        if previous then
            local dx,dy,dz=p.x-previous.x,p.y-previous.y,p.z-previous.z
            length=length+math.sqrt(dx*dx+dy*dy+dz*dz)
        end
        previous=p
    end
    return length
end
local function summary(status)
    local state=status.state or "idle"
    if state=="idle" then return "No road plan is active." end
    local lines={"Road plan "..state.."."}
    if status.error then
        lines[#lines+1]=tostring(status.error.code)..": "..tostring(status.error.reason)
    end
    local e=status.endpoints
    if e then
        for _,key in ipairs({"start","goal"}) do
            local endpoint=e[key]
            local label=key=="start" and "Start" or "Goal"
            lines[#lines+1]=label.." selected "..fmt_point(endpoint.requested)..", natural landing "..fmt_point(endpoint.resolved).."."
            local c=endpoint.connector
            if c then
                local dx=endpoint.resolved.x-endpoint.requested.x
                local dy=endpoint.resolved.y+0.5-endpoint.requested.y
                local dz=endpoint.resolved.z-endpoint.requested.z
                local displacement=math.sqrt(dx*dx+dy*dy+dz*dz)
                local path=c.path or {}; local transition=c.transition or {}
                local preserved_length=path_length(path)
                local transition_length=path_length(transition.path,path[#path])
                lines[#lines+1]=string.format("%s connector: %.1f nodes displacement, %.1f nodes preserved path, %.1f nodes transition.",
                    label,displacement,preserved_length,transition_length)
            end
        end
    elseif status.requested_endpoints then
        lines[#lines+1]="Start requested "..fmt_point(status.requested_endpoints.start)..", not yet resolved."
        lines[#lines+1]="Goal requested "..fmt_point(status.requested_endpoints.goal)..", not yet resolved."
    end
    local sm=status.survey_metrics
    if sm then lines[#lines+1]=string.format("Survey: %d/%d chunks, %d columns, %d tiles.",
        sm.chunks_completed or 0,sm.chunks_total or 0,sm.columns_completed or 0,sm.tiles_completed or 0) end
    local pm=status.search_metrics
    if pm then lines[#lines+1]=string.format("Search: %d expansions, %d states.",pm.expansions or 0,pm.states or 0) end
    local search_error = status.error and status.error.code
    if (search_error=="bounded_no_route" or search_error=="expansion_budget"
        or search_error=="state_budget" or search_error=="heap_budget")
        and pm and type(pm.rejections)=="table" then
        local rejected={}
        for code,count in pairs(pm.rejections) do
            if type(code)=="string" and type(count)=="number" and count>0 then
                rejected[#rejected+1]={code=code,count=count}
            end
        end
        table.sort(rejected,function(a,b)
            if a.count~=b.count then return a.count>b.count end
            return a.code<b.code
        end)
        local details={}
        for i=1,math.min(3,#rejected) do
            details[#details+1]=rejected[i].code.." "..rejected[i].count
        end
        if #details>0 then lines[#lines+1]="Most common rejected edges: "..table.concat(details,", ").."." end
    end
    if status.build_metrics then
        lines[#lines+1]=string.format("Construction: %d writes, %.3f seconds synchronous pause.",
            status.build_metrics.writes or 0,status.build_metrics.pause_seconds or 0)
    end
    if status.metrics then
        lines[#lines+1]=string.format("Route: cost %.1f, length %.1f, max grade %.3f, cuts %d, fills %d.",
            status.cost or 0,status.metrics.length or 0,status.metrics.max_grade or 0,
            status.metrics.cut_count or 0,status.metrics.fill_count or 0)
    end
    return table.concat(lines," ")
end

local function fmt_target(t)
    if type(t)~="table" or type(t.x)~="number" or type(t.z)~="number" then return "unknown" end
    return string.format("(%d, %d)",t.x,t.z)
end
local HEADING_VECTORS={{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
local WAYPOINT_STRIDE,MAX_WAYPOINTS=16,8

-- Indices of a bounded sample: start, every WAYPOINT_STRIDE-th node, end. When
-- that is still too many, MAX_WAYPOINTS evenly spaced nodes span the route.
local function waypoint_indices(n)
    if n<1 then return {} end
    local picks={}
    for i=1,n,WAYPOINT_STRIDE do picks[#picks+1]=i end
    if picks[#picks]~=n then picks[#picks+1]=n end
    if #picks<=MAX_WAYPOINTS then return picks end
    local even={}
    for j=0,MAX_WAYPOINTS-1 do even[#even+1]=1+math.floor(j*(n-1)/(MAX_WAYPOINTS-1)+0.5) end
    return even
end

local function outward_route(s)
    local r=s.road
    if type(r)~="table" or type(r.centerline)~="table" or #r.centerline==0 then return nil end
    return r.centerline,r.endpoints
end

-- One precise failure as text. Every sentence ends with a full stop.
local function failure(e)
    local parts={tostring(e.code)..": "..tostring(e.reason)}
    if e.limit~=nil then parts[#parts+1]="(limit "..tostring(e.limit)..", observed "..tostring(e.observed)..")" end
    if e.position then parts[#parts+1]="at "..fmt_point(e.position) end
    local text=table.concat(parts," ")
    if text:sub(-1)~="." then text=text.."." end
    for _,b in ipairs(type(e.blocked)=="table" and e.blocked or {}) do
        text=text.." "..tostring(b.settlement_id).." "..(b.reason or ("is "..tostring(b.state))).."."
    end
    for _,s in ipairs(type(e.skipped)=="table" and e.skipped or {}) do
        text=text..(s.settlement_id and (" Settlement "..tostring(s.settlement_id).." exit ") or " Exit ")
            ..tostring(s.exit_id).." is "..tostring(s.state)
            ..((s.reason or s.op_state) and (" ("..tostring(s.reason or ("outward road "..tostring(s.op_state)))..")") or "").."."
    end
    for _,s in ipairs(type(e.no_exits)=="table" and e.no_exits or {}) do
        text=text.." Settlement "..tostring(s.settlement_id).." "..tostring(s.reason or "has no usable exits").."."
    end
    return text
end

-- Presentation of an outward-road service summary (see src/outward.lua status).
function commands.outward_summary(s)
    if type(s)~="table" then return "No outward road is active or recorded for this settlement." end
    local head="Outward road "..tostring(s.op_id)..": "..tostring(s.state)
    if s.active then head=head..", stage "..tostring(s.stage) end
    local lines={head.."."}
    lines[#lines+1]=string.format("Settlement %s, exit %s, requested by %s.",
        tostring(s.settlement_id),tostring(s.exit_id),tostring(s.requester))
    if type(s.candidates)=="table" and #s.candidates>0 then
        local targets={}
        for i,t in ipairs(s.candidates) do targets[i]=fmt_target(t) end
        lines[#lines+1]="Targets "..table.concat(targets,", ")..(s.current_target and (", trying "..fmt_target(s.current_target)) or "").."."
    end
    for _,a in ipairs(type(s.attempts)=="table" and s.attempts or {}) do
        lines[#lines+1]=string.format("Attempt %d to %s: %s%s.",a.index or 0,fmt_target(a.target),
            tostring(a.outcome),a.reason and (" - "..tostring(a.reason)) or "")
    end
    local r=s.road
    if r then
        local m=r.metrics or {}
        lines[#lines+1]=string.format("Road to %s, resolved %s, terminal %s: length %.1f, ascent %d, descent %d, max grade %.3f, turns %d, cuts %d, fills %d, %d writes.",
            fmt_target(r.requested_target),fmt_target(r.resolved_target),fmt_target(r.terminal),
            m.length or 0,m.ascent or 0,m.descent or 0,m.max_grade or 0,m.turns or 0,m.cuts or 0,m.fills or 0,r.write_count or 0)
    end
    local a=s.aggregate
    if type(a)=="table" and (a.chunks or 0)>0 then
        lines[#lines+1]=string.format("Aggregate: %d chunks (%d requests), %d expansions, survey %.1f s, search %.1f s, longest slice %.3f s, peak states %d, peak heap %d.",
            a.chunks or 0,a.chunk_requests or 0,a.expansions or 0,a.survey_seconds or 0,a.search_seconds or 0,
            a.longest_slice or 0,a.peak_states or 0,a.peak_heap_entries or 0)
    elseif type(a)=="table" and (a.expansions or 0)>0 then
        lines[#lines+1]=string.format("Aggregate: %d expansions, search %.1f s, peak states %d.",
            a.expansions or 0,a.search_seconds or 0,a.peak_states or 0)
    end
    if type(a)=="table" and a.limit_reached then
        lines[#lines+1]="Shared "..tostring(a.limit_reached).." budget reached (limit "..tostring(a.limit)..", observed "..tostring(a.observed)..")."
    end
    if r and type(r.centerline)=="table" and #r.centerline>0 then
        local line=r.centerline
        local pts={}
        for _,i in ipairs(waypoint_indices(#line)) do pts[#pts+1]=fmt_point(line[i]) end
        local hv=HEADING_VECTORS[(tonumber(r.terminal_heading) or 0)+1] or {0,0}
        lines[#lines+1]=string.format("Route geometry: landing %s, outward (%d, %d); %d centreline nodes, waypoints %s; terminal %s, heading %s toward (%d, %d).",
            fmt_point(r.landing),(r.outward or {}).x or 0,(r.outward or {}).z or 0,#line,table.concat(pts,", "),
            fmt_point(r.terminal),tostring(r.terminal_heading),hv[1],hv[2])
    end
    if s.writes then lines[#lines+1]="Writes: "..tostring(s.writes).."." end
    if s.build then
        lines[#lines+1]=string.format("Construction: %d writes, %.3f seconds synchronous pause.",s.build.writes or 0,s.build.pause_seconds or 0)
    end
    if s.error then lines[#lines+1]="Error "..failure(s.error) end
    if s.cancelled_by then lines[#lines+1]="Cancelled by "..tostring(s.cancelled_by).."." end
    if s.persisted==false then lines[#lines+1]="Warning: the record could not be saved and may not survive a restart." end
    return table.concat(lines," ")
end

-- Growth command family (/roads_grow). Its text is bounded: the service keeps
-- only the latest attempts and every list shown here is capped.
local GROW_PREFIX="growth:v1:"
local GROW_ACTIONS={adopt=true,extend=true,status=true,cancel=true,retry=true,retire=true,inspect=true}
local GROW_USAGE="Usage: /roads_grow adopt <outward-op-id> | extend|status|cancel|retry|retire|inspect <road-id>."
local GROW_ITEMS=4

local function growth_target(t)
    if t.kind=="destination" then
        return "destination "..tostring(t.approach_id).." ("..tostring(t.mode)..")"
    end
    return tostring(t.length).." node fallback"
end

-- Scan, selection and rejection lines of a growth summary.
function commands.growth_destination_lines(s)
    local lines={}
    local scan=s.scan
    if type(scan)~="table" then
        lines[1]="Destinations: no scan is recorded yet."
        return lines
    end
    if scan.status=="disabled" then
        lines[1]="Destinations: scan disabled (no destination provider is installed); growth targets the preferred direction only."
    else
        local names={}
        for _,kind in ipairs({"town","village","road"}) do
            if scan.providers and scan.providers[kind] then names[#names+1]=kind.."="..tostring(scan.providers[kind]) end
        end
        lines[1]=string.format("Destinations: scan %s (%s); %d descriptors inspected.",tostring(scan.status),
            table.concat(names,", "),tonumber(scan.inspected) or 0)
    end
    local candidates=type(s.candidates)=="table" and s.candidates or {}
    if #candidates==0 then
        lines[#lines+1]="Selected: none; directional fallback (96 then 64 nodes) is attempted."
    else
        for i,c in ipairs(candidates) do
            lines[#lines+1]=string.format("%s: %s %s approach %s, %s attachment, %s nodes away%s.",i==1 and "Selected" or "Next candidate",
                tostring(c.kind),tostring(c.id),tostring(c.approach_id),tostring(c.mode),tostring(c.distance),
                c.mode=="waypoint" and " (waypoint: partial progress only)" or "")
        end
        lines[#lines+1]="Directional fallback (96 then 64 nodes) follows if no destination attempt succeeds."
    end
    local rejected=type(s.rejected)=="table" and s.rejected or {}
    local total=tonumber(scan.rejected_total) or #rejected
    for i=1,math.min(#rejected,GROW_ITEMS) do
        lines[#lines+1]="Rejected "..tostring(rejected[i].kind).." approach "..tostring(rejected[i].approach_id)..": "..tostring(rejected[i].reason).."."
    end
    if total>math.min(#rejected,GROW_ITEMS) then lines[#lines+1]=(total-math.min(#rejected,GROW_ITEMS)).." more rejected destinations are not listed." end
    return lines
end

-- Automatic-growth lines from the proximity scheduler's facts for this road
-- (src/growth_scheduler.lua status). Absent facts add nothing.
local function automatic_lines(s,auto)
    if type(auto)~="table" then return {} end
    local lines={}
    if auto.enabled then
        lines[#lines+1]="Automatic growth is enabled: an approach within 48 nodes of an open endpoint queues one extension."
    else
        lines[#lines+1]="Automatic growth is disabled (roads_growth_automatic is false); only extend and retry grow this road."
    end
    local q=type(auto.queued)=="table" and auto.queued or nil
    if q then
        lines[#lines+1]=string.format("Queued for automatic growth: position %d of %d, waiting %d s, expires in %d s.",
            tonumber(q.position) or 0,tonumber(q.of) or 0,tonumber(q.age) or 0,tonumber(q.expires_in) or 0)
    elseif auto.enabled and s.state=="open" and s.activation=="needs_departure" then
        lines[#lines+1]=string.format("Waiting for a player: approach within 48 nodes after being seen beyond 56 (%d armed nearby). Arming is session-only.",
            tonumber(auto.armed) or 0)
    end
    if auto.slot_busy and q then lines[#lines+1]="The server slot is busy; queued growth waits for it and is not cancelled." end
    if s.state=="stopped" then
        lines[#lines+1]="Blocked: automatic growth never retries a stopped road; use retry after reviewing the reason."
    end
    return lines
end

-- Presentation of a growth-service summary (see src/growth.lua status). auto is
-- the optional proximity scheduler status for this road.
function commands.growth_summary(s,auto)
    if type(s)~="table" then return "No growth road is recorded for this identifier." end
    local hv=HEADING_VECTORS[(tonumber(s.local_heading) or 0)+1] or {0,0}
    local pv=s.preferred or {}
    local src=s.source or {}
    local segments=tonumber(s.segments) or 0
    local lines={string.format("Growth road %s: %s, revision %s, endpoint %s, %d %s.",
        tostring(s.road_id),tostring(s.state),tostring(s.revision),fmt_point(s.endpoint),segments,segments==1 and "segment" or "segments")}
    lines[#lines+1]=string.format("Local heading %s toward (%d, %d); preferred outward (%d, %d) from settlement %s exit %s, outward operation %s.",
        tostring(s.local_heading),hv[1],hv[2],pv.x or 0,pv.z or 0,tostring(src.settlement_id),tostring(src.exit_id),tostring(s.origin_op_id))
    if s.active then
        lines[#lines+1]="Current cycle: stage "..tostring(s.stage)..(s.pending and (", segment "..tostring(s.pending.segment_id)) or "").."."
        if type(s.timings)=="table" then
            local parts={}
            for _,stage in ipairs({"planning","surveying","searching","durability_wait","building","preflight","composing","waiting_towns","resolving","saving"}) do
                if s.timings[stage] then parts[#parts+1]=string.format("%s %.1fs",stage,s.timings[stage]) end
            end
            lines[#lines+1]="Cycle time by stage: "..table.concat(parts,", " ).."."
        end
    elseif s.pending then
        lines[#lines+1]="Unfinished segment "..tostring(s.pending.segment_id)..": "..tostring(s.pending.state)..", writes "..tostring(s.pending.writes).."."
    elseif s.last_segment_id then
        lines[#lines+1]="Last segment "..tostring(s.last_segment_id).."."
    end
    for _,line in ipairs(commands.growth_destination_lines(s)) do lines[#lines+1]=line end
    local dock=type(s.dock)=="table" and s.dock or nil
    if dock then
        lines[#lines+1]=string.format("Dock fallback: %s; %d sites, %d qualified, %d rejected, %d observations; %d of %d search expansions remain%s.",
            dock.ran and "ran" or "not run", dock.sites or 0, dock.qualified or 0, dock.rejected or 0,
            dock.observations or 0, dock.remaining_expansions or 0, 12000,
            dock.reason and ("; "..dock.reason) or "")
        for _,r in ipairs(dock.routes or {}) do
            lines[#lines+1]="Dock landing "..fmt_point(r.landing)..": "..tostring(r.code)
                ..(r.reason and (" - "..r.reason) or "").." ("..tostring(r.expansions or 0).." expansions)."
        end
        if dock.tip then lines[#lines+1]="Dock landing "..fmt_point(dock.landing)..", tip "..fmt_point(dock.tip).."." end
    end
    local attempts=type(s.attempts)=="table" and s.attempts or {}
    for i=math.max(1,#attempts-GROW_ITEMS+1),#attempts do
        local a=attempts[i]
        local targets={}
        for _,t in ipairs(type(a.targets)=="table" and a.targets or {}) do
            targets[#targets+1]=growth_target(t).." "..tostring(t.outcome)..(t.reason and (" - "..tostring(t.reason)) or "")
        end
        lines[#lines+1]=string.format("Attempt on %s from revision %s: %s%s%s; %d chunks, %d expansions.",
            tostring(a.segment_id),tostring(a.from_revision),tostring(a.outcome),a.result and (" ("..tostring(a.result)..")") or "",
            (#targets>0 and ("; "..table.concat(targets,"; ")) or "")
                ..(a.reason and ("; "..tostring(a.code or "failure")..": "..tostring(a.reason)) or ""),
            a.chunks or 0,a.expansions or 0)
    end
    local b=type(s.budgets)=="table" and s.budgets or {}
    lines[#lines+1]=string.format("Limits per cycle: %s chunks (%s for destinations, %s reserved for fallback), %s expansions (%s per destination attempt, %s reserved for fallback), %s attempts%s.",
        tostring(b.chunks),tostring(b.destination_chunks),tostring(b.reserved_chunks),tostring(b.expansions),
        tostring(b.destination_expansions),tostring(b.reserved_expansions),tostring(b.attempts),
        s.active and string.format(" (used %d chunks, %d expansions)",b.used_chunks or 0,b.used_expansions or 0) or "")
    if s.stop then
        lines[#lines+1]=(s.state=="stopped" and "Blocked: " or "Stop: ")..failure(s.stop)
        local attempted={}
        for _,e in ipairs(type(s.stop.attempted)=="table" and s.stop.attempted or {}) do
            attempted[#attempted+1]=growth_target(e).." "..tostring(e.outcome)
        end
        if #attempted>0 then lines[#lines+1]="Attempted: "..table.concat(attempted,"; ").."." end
    end
    if s.connected then
        local how=s.connected.junction=="t" and " by a T junction" or s.connected.junction=="end" and " end to end" or ""
        lines[#lines+1]=string.format("Connected to %s %s%s (approach %s).",tostring(s.connected.kind),tostring(s.connected.id),how,tostring(s.connected.approach_id))
    end
    if s.retired then lines[#lines+1]=string.format("Retired by %s; was %s.",tostring(s.retired.by),tostring(s.retired.was)) end
    for _,line in ipairs(automatic_lines(s,auto)) do lines[#lines+1]=line end
    if s.explanation then lines[#lines+1]=s.explanation end
    lines[#lines+1]="Seam: not compared here; /roads_grow inspect compares the intended seam with the world. Adopt, extend and retry refuse an edited seam."
    return table.concat(lines," ")
end

-- Presentation of a growth inspect report: the summary plus the world comparison.
function commands.growth_inspect(r)
    if type(r)~="table" then return "No growth report is available." end
    local lines={commands.growth_summary(r)}
    local w=type(r.world)=="table" and r.world or {}
    if w.status=="unknown" then
        lines[#lines+1]="World: unknown"..(w.reason and (" ("..tostring(w.reason)..")") or "").."."
    else
        lines[#lines+1]="World: "..tostring(w.status).." against the "..tostring(w.intended)..(w.segment_id and (" of "..tostring(w.segment_id)) or "").."."
        local c=w.comparison
        if type(c)=="table" then
            lines[#lines+1]=string.format("Checked %d preserved nodes: %d differ or are unreadable%s.",
                c.checked or 0,c.mismatched or 0,c.loaded and "" or "; the seam mapblocks were not loaded")
            local samples=type(c.samples)=="table" and c.samples or {}
            for i=1,math.min(#samples,GROW_ITEMS) do
                local x=samples[i]
                lines[#lines+1]="Node "..fmt_point(x).." expected "..tostring(x.expected)..": "..tostring(x.reason).."."
            end
        end
    end
    local a=type(r.world)=="table" and r.world.attachment or nil
    if type(a)=="table" then
        lines[#lines+1]=string.format("Attachment: checked %d exit and transition nodes: %d differ or are unreadable (%s). "
            .."Inspection only compares; the walking path is not re-walked and nothing is promoted or repaired.",
            a.checked or 0,a.mismatched or 0,a.matches and "matches the intended geometry" or "mismatch")
        local samples=type(a.samples)=="table" and a.samples or {}
        for i=1,math.min(#samples,GROW_ITEMS) do
            local x=samples[i]
            lines[#lines+1]="Attachment node "..fmt_point(x).." expected "..tostring(x.expected)..": "..tostring(x.reason).."."
        end
    end
    local counts,order={},{}
    for _,seg in ipairs(type(r.segments_state)=="table" and r.segments_state or {}) do
        local state=tostring(seg.state)
        if not counts[state] then counts[state]=0; order[#order+1]=state end
        counts[state]=counts[state]+1
    end
    table.sort(order)
    local parts={}
    for _,state in ipairs(order) do parts[#parts+1]=counts[state].." "..state end
    if #parts>0 then lines[#lines+1]="Segments by state: "..table.concat(parts,", ").."." end
    -- Reservations of this road: exit, endpoint and road-join interval claims.
    local claim_counts,claim_order={}, {}
    for _,claim in ipairs(type(r.claims)=="table" and r.claims or {}) do
        local label=tostring(claim.kind).." "..tostring(claim.state)
        if not claim_counts[label] then claim_counts[label]=0; claim_order[#claim_order+1]=label end
        claim_counts[label]=claim_counts[label]+1
    end
    table.sort(claim_order)
    local claim_parts={}
    for _,label in ipairs(claim_order) do claim_parts[#claim_parts+1]=claim_counts[label].." "..label end
    if #claim_parts>0 then
        local total=tonumber(r.claims_total) or #r.claims
        lines[#lines+1]="Claims held by this road: "..total.." ("..table.concat(claim_parts,", ")..(total>#r.claims and "; first "..#r.claims.." shown" or "").."). Uncertain claims are never released automatically."
    end
    if r.note then lines[#lines+1]=r.note end
    return table.concat(lines," ")
end

-- Presentation of the village departure state (src/village_departures_auto.lua status).
local function side_text(letter,side)
    local text=letter..": "
    if side.attempts==0 then return text.."not started" end
    if side.outcome=="built" then return text.."built ("..tostring(side.op_id)..")" end
    if side.outcome then
        return text..side.outcome..(side.code and (" ("..side.code..")") or "")..(side.reason and (" - "..side.reason) or "")
    end
    return text..(side.live or "started")..(side.op_id and (" ("..side.op_id..")") or "")
end
local function village_text(id,v)
    local parts={}
    for _,letter in ipairs({"N","E","S","W"}) do
        if v.sides[letter] then parts[#parts+1]=side_text(letter,v.sides[letter]) end
    end
    return "Village "..tostring(id)..(v.axis and (" axis "..v.axis) or "")..": "..(#parts>0 and table.concat(parts,"; ") or "no side started").."."
end
function commands.village_summary(s)
    if type(s)~="table" then return "Village departures are not available." end
    local state=s.unreadable and ("DISABLED, stored state unreadable: "..tostring(s.unreadable))
        or (s.setting and "enabled" or "disabled by the roads_village_departures setting")
    local lines={string.format("Village departures: %s. %d village(s) recorded, %d queued.",state,s.villages or 0,s.queued or 0)}
    if s.current then lines[#lines+1]="In progress: village "..tostring(s.current.id).." side "..tostring(s.current.letter).."." end
    if s.last_error then lines[#lines+1]="Last problem: "..tostring(s.last_error.code)..": "..tostring(s.last_error.reason).."." end
    if s.id then
        if s.village then lines[#lines+1]=village_text(s.id,s.village)
        else lines[#lines+1]="Village "..s.id..": no departure has been started." end
        if s.used then lines[#lines+1]="Roads using this village: "..s.used.." of 2 (incoming arrivals count)." end
    end
    for _,e in ipairs(s.list or {}) do lines[#lines+1]=village_text(e.id,e.village) end
    return table.concat(lines," ")
end

-- Presentation of the automatic outward-start state (src/outward_auto.lua status).
function commands.auto_summary(s)
    if type(s)~="table" then return "Automatic outward roads are not available." end
    local lines={}
    local state=s.unreadable and ("DISABLED, stored state unreadable: "..tostring(s.unreadable))
        or (s.enabled and "enabled")
        or (not s.setting and "disabled by the roads_outward_automatic setting")
        or (s.paused and "paused by an administrator")
        or "waiting for Towns completion tracking"
    lines[#lines+1]="Automatic outward roads for new towns: "..state..string.format(
        ". Seen %d/%d settlements, %d/%d pending, %d accepted this session, %d deferred for capacity, %d poll errors.",
        s.seen or 0,s.max_seen or 0,s.pending or 0,s.max_pending or 0,s.accepted or 0,s.deferred_full or 0,s.poll_errors or 0)
    if s.completion_floor ~= nil then
        lines[#lines+1]="Towns completion floor "..s.completion_floor..", last head "..tostring(s.completion_head).."."
    end
    for _,e in ipairs(s.pending_list or {}) do
        lines[#lines+1]=string.format("Pending %s: %d gate(s) started%s.",tostring(e.settlement_id),e.starts or 0,
            e.chained and ", waits for a player within 128 nodes" or "")
    end
    if s.current then
        lines[#lines+1]="In progress: settlement "..tostring(s.current.settlement_id).." exit "..tostring(s.current.exit_id).."."
    end
    local l=s.last
    if l then
        lines[#lines+1]="Last: settlement "..tostring(l.settlement_id)..", "..tostring(l.outcome)
            ..(l.exit_id and (", exit "..tostring(l.exit_id)) or "")..(l.state and (", "..tostring(l.state)) or "")
            ..(l.code and (" ("..tostring(l.code)..")") or "").."."
    end
    if l and type(l.directions)=="table" then
        for _,L in ipairs({"N","E","S","W"}) do
            local d=l.directions[L]
            if type(d)=="table" then
                lines[#lines+1]=L..": "..tostring(d.status)..(d.exit_id and (" by "..tostring(d.exit_id)..(d.relation and (" ("..tostring(d.relation)..")") or "")) or "")
                    ..((d.code and d.code~=d.status) and (" ["..tostring(d.code).."]") or "")
                    ..(d.attempts and (", "..tostring(d.attempts).." attempt(s)") or "")..(d.reason and (" - "..tostring(d.reason)) or "")..""
            end
        end
    end
    if s.last_error then
        lines[#lines+1]="Last problem: "..tostring(s.last_error.code)..": "..tostring(s.last_error.reason).."."
    end
    return table.concat(lines," ")
end

-- outward (optional) = {service, towns, policy, seed=function() -> string, auto=automatic starts (optional)};
-- without it /roads_outward is not registered and status/cancel stay manual.
-- growth (optional) = {service}; without it /roads_grow is not registered.
function commands.register(engine,controller,surface,world_config,preview_renderer,outward,growth,village)
    if type(engine)~="table" or type(engine.register_chatcommand)~="function"
        or type(controller)~="table" or type(surface)~="table"
        or type(surface.player_feet)~="function" or type(world_config)~="function" then
        return nil,"command dependencies are incomplete"
    end
    if outward~=nil and (type(outward)~="table" or type(outward.service)~="table"
        or type(outward.towns)~="table" or type(outward.policy)~="table" or type(outward.seed)~="function"
        or (outward.cardinal~=nil and type(outward.cardinal)~="table")) then
        return nil,"outward command dependencies are incomplete"
    end
    if growth~=nil and (type(growth)~="table" or type(growth.service)~="table") then
        return nil,"growth command dependencies are incomplete"
    end
    if village~=nil and (type(village)~="table" or type(village.auto)~="table") then
        return nil,"village departure command dependencies are incomplete"
    end
    -- Settlement each player last requested, so /roads_status can report it after the run ends (memory only).
    local last_outward={}
    local outward_run, last_runs
    last_runs={}
    local CARDINAL_ORDER={"N","E","S","W"}
    local CARDINAL_VECTOR={N={x=0,z=1},E={x=1,z=0},S={x=0,z=-1},W={x=-1,z=0}}
    -- "code: reason" for a service or policy error, nil when there is none.
    local function error_text(e)
        if e==nil then return nil end
        if type(e)~="table" then return tostring(e) end
        if e.reason==nil then return e.code~=nil and tostring(e.code) or nil end
        return (e.code and (tostring(e.code)..": ") or "")..tostring(e.reason)
    end
    -- One cardinal direction of a plan (outward_cardinal.plan directions[L]).
    local function direction_text(L,r)
        if not r then return L..": not planned." end
        if r.status=="assigned" then return L..": planned from exit "..r.exit_id.." ("..r.relation..")." end
        if r.exit_id then return L..": "..r.status.." by exit "..r.exit_id.."." end
        return L..": unavailable ("..tostring(r.code)..") - "..tostring(r.reason).."."
    end
    local function run_summary(run)
        local head=run.mode=="gate" and ("; "..(#run.gates-run.index).." gate(s) remaining.") or "."
        local lines={"Outward run for settlement "..run.settlement_id..": "..run.state..head}
        if run.error then lines[#lines+1]="Planning stopped: "..(error_text(run.error) or "unknown").."." end
        for _,result in ipairs(run.results) do
            lines[#lines+1]="Gate "..result.exit_id..": "..result.state..(result.op_id and (" ("..result.op_id..")") or "")..(result.reason and (" - "..result.reason) or "")
                ..(result.direction and (" (direction "..result.direction..")") or "").."."
        end
        if run.current then lines[#lines+1]="Current gate "..run.current.exit_id.." ("..run.current.op_id..")." end
        if run.mode~="gate" and run.directions then
            for _,L in ipairs(CARDINAL_ORDER) do lines[#lines+1]=direction_text(L,run.directions[L]) end
        end
        return table.concat(lines," ")
    end
    local function player(name)
        local p=engine.get_player_by_name(name)
        if not p then return nil,"This command requires an online player." end
        local feet=surface.player_feet(p)
        if not feet then return nil,"Could not read your player position." end
        return feet
    end
    local function register(name,description,func,params)
        engine.register_chatcommand(name,{params=params or "",description=description,privs={server=true},func=func})
    end
    register("roads_start","Select your first road endpoint",function(name)
        local feet,err=player(name); if not feet then return false,err end
        local selected,why=controller:start_endpoint(name,feet)
        if not selected then return false,why.reason end
        return true,"First endpoint selected at "..fmt_point(selected)..". Travel to the destination and use /roads_plan."
    end)
    register("roads_plan","Plan a route to your current position; surveying can generate new terrain",function(name)
        local feet,err=player(name); if not feet then return false,err end
        local ok,config,config_error=pcall(world_config)
        if not ok or not config then return false,(config_error and config_error.reason) or tostring(config or config_error) end
        local id,why=controller:plan(name,feet,config)
        if not id then return false,tostring(why.code)..": "..tostring(why.reason) end
        return true,"Road planning job "..id.." started. Surveying can generate new terrain; use /roads_status to check progress."
    end)
    local function outward_status(s)
                local result=commands.outward_summary(s)
                if outward.registration and not s.active then
                    local reg=outward.registration:status(s.op_id,s)
                    result=result.." Automatic growth registration: "..reg.state
                        ..(reg.road_id and (" ("..reg.road_id..")") or "")
                        ..(reg.error and (" ("..tostring(reg.error.code or "unavailable")..": "..tostring(reg.error.reason)..")") or "").."."
                end
                return result
    end
    register("roads_status","Show your road planning status, or the outward road status",function(name)
        local manual=controller:status(name)
        if outward then
            if outward_run then
                local active=outward.service:status()
                return true,run_summary(outward_run)..(active and (" "..outward_status(active)) or "")
            end
            local active=outward.service:status()
            if active then return true,outward_status(active) end
            local last_run=last_runs[name]
            if manual.state=="idle" and last_run then
                local latest=last_run.last_op and outward.service:operation(last_run.last_op)
                return true,run_summary(last_run)..(latest and (" "..outward_status(latest)) or "")
            end
            local settlement=last_outward[name]
            if manual.state=="idle" and settlement then
                local latest=outward.service:status(settlement)
                if latest then return true,outward_status(latest) end
            end
        end
        return true,summary(manual)
    end)
    register("roads_cancel","Cancel your road planning job, discard its unbuilt plan, or cancel an active outward road",function(name)
        if outward and outward_run then
            local run=outward_run
            outward_run=nil; run.state="cancelled"; last_runs[run.requester]=run
            local ok,err=outward.service:cancel(name)
            if not ok then return false,failure(err) end
            local op=run.current and outward.service:operation(run.current.op_id)
            if op then run.results[#run.results+1]={exit_id=run.current.exit_id,direction=run.current.direction,op_id=op.op_id,state=op.state,reason=op.error and op.error.reason}; run.last_op=op.op_id end
            run.current=nil
            return true,"Outward road cancelled and its server slot released. "..run_summary(run)
        end
        if outward and outward.service:status() then
            local ok,err=outward.service:cancel(name)
            if not ok then return false,failure(err) end
            return true,"Outward road cancelled and its server slot released."
        end
        local ok,err=controller:cancel(name)
        if not ok then return false,err.reason end
        return true,"Road planning cancelled and its server slot released."
    end)
    if outward and outward.auto then
        engine.register_chatcommand("roads_outward_auto",{params="[status|on|off]",
            description="Show, pause (off) or resume (on) automatic outward roads for newly completed towns. Off drops what was observed so later enabling never backfills.",
            privs={server=true},
            func=function(name,param)
                local action=tostring(param or ""):match("^%s*(%S*)%s*$")
                if action=="" then action="status" end
                if action~="status" and action~="on" and action~="off" then
                    return false,"invalid_request: usage /roads_outward_auto [status|on|off]"
                end
                if action~="status" then
                    local ok,why=outward.auto:set_paused(action=="off")
                    if not ok then return false,failure(why) end
                end
                return true,commands.auto_summary(outward.auto:status())
            end})
    end
    if outward then
        engine.register_chatcommand("roads_outward",{params="[all|list|gate <exit-id>|status <operation-or-settlement-id>]", privs={server=true},
            description="Build outward roads for the nearest settlement's major gates, planned for north, east, south and west (a gate may turn toward its direction). This may generate terrain and automatically builds roads; no endpoint selection or build step is needed. 'list' shows the plan; 'gate <exit-id>' attempts that gate facing its own direction.",
            func=function(name,param)
            param=tostring(param or ""):match("^%s*(.-)%s*$")
            local mode,id=param:match("^(%S+)%s+(%S+)$")
            if param=="" or param=="all" then mode="all"
            elseif param=="list" then mode="list"
            elseif mode=="status" and id then
                local op=id:find('/',1,true) and outward.service:operation(id) or outward.service:status(id)
                if not op then return false,"unavailable: no readable outward operation for "..id.."." end
                return true,outward_status(op)
            elseif mode~="gate" or not id then return false,"invalid_request: usage /roads_outward [all|list|gate <exit-id>|status <operation-or-settlement-id>]." end
            if not outward.cardinal then return false,"unavailable: the four-direction road planner is not loaded." end
            local feet,err=player(name); if not feet then return false,err end
            local service=outward.service
            if outward_run then return false,"busy: an outward run is active. Use /roads_status or /roads_cancel." end
            local active=service:status()
            if active then return false,"busy: outward road "..tostring(active.op_id).." is "..tostring(active.stage or active.state)..". Use /roads_status or /roads_cancel." end
            local seed=outward.seed()
            if not ((type(seed)=="string" and seed~="") or type(seed)=="number") then return false,"unavailable: the world seed could not be read" end
            local settlements,why=outward.towns:nearby({x=feet.x,z=feet.z},outward.policy.RADIUS)
            if not settlements then return false,failure(why) end
            local function select_for(records, wanted, assigned)
                return outward.policy.select({requester=feet,world_seed=seed,settlements=records,
                    exit_id=wanted,assigned=assigned,
                    exit=function(s,e) return outward.towns:exit(s,e) end,
                    eligibility=function(s,e)
                        if e and wanted and e~=wanted then return "not_selected" end
                        return service:eligibility(s,e)
                    end})
            end
            local planner=outward.cardinal
            -- The four-direction plan for one settlement, built from the Towns exits and the
            -- service's current eligibility and served directions. `attempts` counts this run's
            -- attempts per direction; `excluded` holds exits whose attempt already failed in
            -- this run. Nothing is written here.
            local function plan_for(record,attempts,excluded)
                local ids,seen={},{}
                for _,e in ipairs(record.exits or {}) do
                    if type(e)=="table" and type(e.id)=="string" and not seen[e.id] then seen[e.id]=true; ids[#ids+1]=e.id end
                end
                table.sort(ids)
                local exits,states,operations={},{},{}
                for _,exit_id in ipairs(ids) do
                    local desc,why=outward.towns:exit(record,exit_id)
                    if not desc then
                        exits[#exits+1]={id=exit_id,unsupported=type(why)=="table" and why.reason or "unsupported exit"}
                    else
                        exits[#exits+1]={id=exit_id,source=desc.source,direction=desc.direction,anchor=desc.anchor}
                    end
                    local state=service:eligibility(record.id,exit_id)
                    if state=="open" then
                        if excluded and excluded[exit_id] then states[exit_id]="tried" end
                    elseif state=="reserved" then
                        operations[#operations+1]={id="",exit_id=exit_id,status="built"}
                    elseif state=="active" or state=="claimed" then
                        states[exit_id]=state
                    else
                        states[exit_id]="unreadable"
                    end
                end
                local served,why=service:served(record.id)
                if not served then return nil,why end
                for _,L in ipairs(CARDINAL_ORDER) do
                    local s=served[L]
                    if s then
                        operations[#operations+1]={id=s.op_id,exit_id=s.exit_id,assigned=L,
                            status=s.status=="uncertain" and "interrupted" or "built"}
                    end
                end
                return planner.plan({center=record.center,exits=exits,states=states,
                    operations=operations,attempts=attempts or {}})
            end
            -- List the nearest settlement even when every direction is already served;
            -- all chooses the nearest settlement with a direction available to start.
            local function planned_settlement(records)
                local ranked={}
                for _,r in ipairs(records) do
                    if type(r)=="table" and type(r.id)=="string" and type(r.center)=="table" then
                        local dx,dz=r.center.x-feet.x,r.center.z-feet.z
                        if dx*dx+dz*dz<=outward.policy.RADIUS*outward.policy.RADIUS then ranked[#ranked+1]={r=r,d2=dx*dx+dz*dz} end
                    end
                end
                table.sort(ranked,function(a,b)
                    if a.d2~=b.d2 then return a.d2<b.d2 end
                    return a.r.id<b.r.id
                end)
                if mode=="list" and ranked[1] then return ranked[1].r end
                local first_error
                for _,entry in ipairs(ranked) do
                    if service:eligibility(entry.r.id)=="open" then
                        local plan,why=plan_for(entry.r,{})
                        if plan and plan.order[1] then return entry.r end
                        if not plan then first_error=first_error or why end
                    end
                end
                return nil,first_error
            end
            local settlement,sid,plan_problem
            if mode=="gate" then
                local chosen,choice_error=select_for(settlements)
                sid=chosen and chosen.settlement_id or choice_error and choice_error.settlement_id
                if not sid or (not chosen and choice_error.code~="no_target" and choice_error.code~="no_usable_exit") then return false,failure(choice_error) end
                for _,s in ipairs(settlements) do if s.id==sid then settlement=s; break end end
                if not settlement then return false,failure(choice_error) end
            else
                settlement,plan_problem=planned_settlement(settlements)
                if not settlement then
                    if plan_problem then return false,failure(plan_problem) end
                    local chosen,why=select_for(settlements)
                    if chosen or not why then return false,"no_usable_exit: no open settlement has a direction that can start a road." end
                    return false,failure(why)
                end
                sid=settlement.id
            end
            local listed=outward.policy.exits({settlement=settlement,
                exit=function(s,e) return outward.towns:exit(s,e) end,
                eligibility=function(s,e) return service:eligibility(s,e) end})
            if #listed.eligible+#listed.skipped>64 then return false,"limit: settlement has more than 64 exits." end
            if mode=="list" then
                local lines={"Settlement "..sid.." gates:"}
                for _,e in ipairs(listed.eligible) do lines[#lines+1]=e.exit_id.." (open)" end
                for _,e in ipairs(listed.skipped) do lines[#lines+1]=e.exit_id.." ("..e.state..(e.reason and ": "..e.reason or e.op_state and ": "..e.op_state or "")..(e.op_id and ", operation "..e.op_id or "")..")" end
                if listed.published==0 then lines[#lines+1]="no published exits" end
                local plan,plan_error=plan_for(settlement,{})
                if plan then
                    lines[#lines+1]="Plan:"
                    for _,L in ipairs(CARDINAL_ORDER) do lines[#lines+1]=direction_text(L,plan.directions[L]) end
                else
                    lines[#lines+1]="Plan unavailable: "..(error_text(plan_error) or "unknown").."."
                end
                return true,table.concat(lines," ")
            end
            local gates={}
            if mode=="gate" then
                for _,e in ipairs(listed.eligible) do if e.exit_id==id then gates[#gates+1]=e.exit_id end end
                if #gates==0 then
                    for _,e in ipairs(listed.skipped) do if e.exit_id==id then return false,"unavailable: gate "..id.." is "..e.state..(e.reason and (": "..e.reason) or e.op_state and (": "..e.op_state) or "").."." end end
                    return false,"invalid_request: gate "..id.." is not published by settlement "..sid.."; use /roads_outward list."
                end
            end
            local run={requester=name,settlement_id=sid,mode=mode,gates=gates,index=0,results={},
                attempts={},tried={},state="running"}
            outward_run=run; last_runs[name]=run; last_outward[name]=sid
            local advance
            -- An exit whose attempt failed is not offered again in this run (to any direction).
            local function mark_tried(item)
                run.tried[item.exit_id]=true
            end
            local function completed(result)
                if outward_run~=run or not run.current or result.op_id~=run.current.op_id then return end
                local item=run.current
                run.results[#run.results+1]={exit_id=item.exit_id,direction=item.direction,op_id=result.op_id,
                    state=result.state,reason=error_text(result.error)}
                run.last_op=result.op_id; run.current=nil
                mark_tried(item)
                if result.state=="cancelled" then
                    run.state="cancelled"; outward_run=nil
                    if engine.chat_send_player then engine.chat_send_player(name,"[roads] "..run_summary(run)) end
                    return
                end
                advance()
            end
            -- The next attempt: {exit_id, direction, assigned} or nil when the run is over.
            -- The plan's first direction (aligned before turns, then N, E, S, W) is attempted.
            -- Its per-direction reasons are kept in run.directions for the summary.
            local function next_attempt()
                if run.mode=="gate" then
                    if run.index>=#run.gates then return nil end
                    run.index=run.index+1
                    return {exit_id=run.gates[run.index]}
                end
                local fresh,problem=outward.towns:settlement(sid)
                if not fresh then return nil,problem end
                local plan,plan_error=plan_for(fresh,run.attempts,run.tried)
                if not plan then return nil,plan_error end
                run.directions=plan.directions
                local a=plan.order[1]
                if not a then return nil end
                return {exit_id=plan.directions[a.direction].exit_id,direction=a.direction,assigned=CARDINAL_VECTOR[a.direction]}
            end
            advance=function()
                while outward_run==run do
                    local item,problem=next_attempt()
                    if not item then
                        run.error=problem
                        run.index=run.mode=="gate" and #run.gates or run.index
                        run.state="complete"; outward_run=nil
                        if engine.chat_send_player then engine.chat_send_player(name,"[roads] "..run_summary(run)) end
                        return
                    end
                    if item.direction then run.attempts[item.direction]=(run.attempts[item.direction] or 0)+1 end
                    local fresh,fresh_problem=outward.towns:settlement(sid)
                    local current
                    if fresh then current,problem=select_for({fresh},item.exit_id,item.assigned)
                    else problem=fresh_problem end
                    if current then
                        local starting,pending=true,nil
                        local started,start_error=service:start({settlement_id=sid,exit_id=item.exit_id,requester=name,
                            policy=current.policy,candidates=current.candidates,on_done=function(result)
                                if starting then pending=result else completed(result) end
                            end})
                        starting=false
                        if pending then
                            run.current={exit_id=item.exit_id,op_id=pending.op_id,direction=item.direction}
                            completed(pending)
                            return
                        end
                        if started then run.current={exit_id=item.exit_id,op_id=started.op_id,direction=item.direction}; return end
                        problem=start_error
                    end
                    run.results[#run.results+1]={exit_id=item.exit_id,direction=item.direction,state="unavailable",
                        reason=error_text(problem) or "unknown"}
                    mark_tried(item)
                end
            end
            advance()
            if not run.current then return run.last_op~=nil,run_summary(run) end
            local current=run.current
            return true,"Outward road "..current.op_id.." started: settlement "..sid..", exit "..current.exit_id
                ..(current.direction and (", direction "..current.direction) or "")
                ..". It may generate terrain and automatically builds roads; use /roads_status to follow the run. "..run_summary(run)
        end})
    end
    if growth then
        -- Arguments are checked here; the service owns every state decision and
        -- returns its own error codes. Nothing is written for a bad request.
        local service=growth.service
        -- Proximity scheduler facts for one road (optional; read-only).
        local function automatic(road_id)
            if not growth.scheduler then return nil end
            return growth.scheduler:status(road_id)
        end
        local function with_status(text,road_id)
            local s,err=service:status(road_id)
            if not s then return text.." "..failure(err) end
            return text.." "..commands.growth_summary(s,automatic(road_id))
        end
        engine.register_chatcommand("roads_grow",{params="adopt <outward-op-id> | extend|status|cancel|retry|retire|inspect <road-id>",
            description="Adopt a built outward road for growth, or extend, inspect, cancel, retry or retire a growth road. Extending or retrying may generate terrain and builds one segment. Growth is automatic near players unless the roads_growth_automatic setting is false; extend and retry are always explicit.",
            privs={server=true},
            func=function(name,param)
                local words={}
                for word in tostring(param or ""):gmatch("%S+") do words[#words+1]=word end
                local action,id=words[1],words[2]
                if not action then return false,"invalid_request: missing action. "..GROW_USAGE end
                if not GROW_ACTIONS[action] then return false,"invalid_request: unknown action "..action..". "..GROW_USAGE end
                if #words~=2 then return false,"invalid_request: "..action.." takes exactly one argument. "..GROW_USAGE end
                if action=="adopt" then
                    local road_id,err=service:adopt(id,name)
                    if not road_id then return false,failure(err) end
                    return true,with_status("Growth road "..road_id.." is adopted from outward operation "..id..". Adopting it again changes nothing.",road_id)
                end
                if id:sub(1,#GROW_PREFIX)~=GROW_PREFIX then
                    return false,"invalid_request: a growth road id starts with "..GROW_PREFIX..". "..GROW_USAGE
                end
                if action=="extend" then
                    local cycle,err=service:extend(id,name)
                    if not cycle then return false,failure(err) end
                    return true,with_status("Growth cycle "..cycle.." started. It may generate terrain and builds at most one segment.",id)
                elseif action=="status" then
                    local s,err=service:status(id)
                    if not s then return false,failure(err) end
                    return true,commands.growth_summary(s,automatic(id))
                elseif action=="cancel" then
                    local ok,err=service:cancel(id,name)
                    if not ok then return false,failure(err) end
                    -- A cancel after the builder entered leaves the road uncertain; do not
                    -- promise anything beyond what the stored state says.
                    local after=service:status(id)
                    local tail=after and after.state=="uncertain" and "Writes are unknown and every reservation is kept."
                        or "No writes were made; the server slot is released."
                    return true,with_status("Growth cycle for "..id.." cancelled by "..name..". "..tail,id)
                elseif action=="retry" then
                    local cycle,err=service:retry(id,name)
                    if not cycle then return false,failure(err) end
                    return true,with_status("Retry started as growth cycle "..cycle..". It may generate terrain and builds at most one segment.",id)
                elseif action=="retire" then
                    local ok,err=service:retire(id,name)
                    if not ok then return false,failure(err) end
                    return true,with_status("Growth road "..id.." is retired; every reservation is kept.",id)
                end
                local report,err=service:inspect(id,name)
                if not report then return false,failure(err) end
                return true,commands.growth_inspect(report)
            end})
    end
    if village then
        engine.register_chatcommand("roads_village",{params="[status [village-id]]",
            description="Show village departures: the two roads that may leave each completed Living Villages village, one per side, and why any side is blocked. Departures start automatically when a player explores near a village unless the roads_village_departures setting is false.",
            privs={server=true},
            func=function(name,param)
                local action,id=tostring(param or ""):match("^%s*(%S*)%s*(%S*)%s*$")
                if action=="" then action="status" end
                if action~="status" then return false,"invalid_request: usage /roads_village [status [village-id]]" end
                return true,commands.village_summary(village.auto:status(id~="" and id or nil))
            end})
    end
    register("roads_build","Build your planned road",function(name)
        if not engine.get_player_by_name(name) then return false,"This command requires an online player." end
        local ok,why=controller:build(name)
        if not ok then return false,tostring(why.code)..": "..tostring(why.reason) end
        return true,"Road construction started; use /roads_status to check progress."
    end)
    if preview_renderer then
        register("roads_preview","Show your route or terminal dock approach as a temporary particle preview",function(name,param)
            if not engine.get_player_by_name(name) then return false,"This command requires an online player." end
            local requested=tostring(param or ""):match("^%s*(.-)%s*$")
            local route,why,endpoints,dock_preview
            if requested~="" then
                if requested:find("%s") then return false,"Usage: /roads_preview [growth-road-id]." end
                if requested:sub(1,#GROW_PREFIX)~=GROW_PREFIX then
                    return false,"A growth road id starts with "..GROW_PREFIX..". Usage: /roads_preview [growth-road-id]."
                end
                if not growth then return false,"Growth preview is unavailable." end
                route,why=growth.service:preview(requested)
                dock_preview=true
            else
                route,why,endpoints=controller:preview_route(name)
                if not route and outward and last_outward[name] then
                    -- No manual plan: show the centreline of this player's last outward road.
                    local latest=outward.service:status(last_outward[name])
                    route,endpoints=outward_route(latest or {})
                end
            end
            if not route then return false,type(why)=="table" and why.reason or tostring(why or "No preview route is available.") end
            local count,preview_error=preview_renderer:show(name,route,endpoints)
            if not count then return false,preview_error.reason end
            return true,string.format("Showing %d temporary %s markers for 30 seconds. Look above the road.",count,
                dock_preview and "combined road and dock approach" or "route")
        end,"[growth-road-id]")
    end
    return true
end

commands.summary=summary
return commands
