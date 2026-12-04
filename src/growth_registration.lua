-- Deferred, bounded adoption of verified outward seeds. Registry entries are
-- already bounded by growth_store; examine at most one per second.
local registration = {}
function registration.new(ops)
    local self = {enabled = ops.enabled == true, cursor = 0, failures = {}}
    function self:step()
        if not self.enabled then return end
        local now = ops.now()
        if self.next_at and now < self.next_at then return end
        self.next_at = now + 1
        local ids = ops.store:entry_ids()
        if #ids == 0 then self.cursor = 0; return end
        self.cursor = self.cursor % #ids + 1
        local entry = ops.store:entry(ids[self.cursor])
        if not entry or entry.kind ~= 'seed' or entry.road_id or entry.state ~= 'verified' then return end
        local ok, id, err = pcall(ops.adopt, entry.origin_op_id, 'automatic')
        if ok and id then self.failures[entry.origin_op_id] = nil
        else
            local why = ok and err or {code = 'registration_failed', reason = tostring(id)}
            self.failures[entry.origin_op_id] = why or {code = 'registration_failed', reason = 'registration failed'}
        end
    end
    function self:status(op_id, op)
        local road_id = 'growth:v1:' .. op_id
        if ops.store:road(road_id) then return {state = 'registered', road_id = road_id} end
        if not self.enabled then return {state = 'disabled'} end
        local healthy, health_error = ops.store:health()
        if not healthy then return {state = 'blocked', error = health_error} end
        if op and not op.active then
            if op.persisted == false or op.persist_failed then
                return {state = 'blocked', error = {reason = 'outward record was not durably saved'}}
            end
            if op.state ~= 'built' or op.writes ~= 'all' or type(op.growth) ~= 'table' or op.growth.state ~= 'verified' then
                return {state = 'blocked', error = {reason = 'outward road or growth seed is not verified'}}
            end
            local entry = ops.store:entry(op.growth.seed_id)
            if not entry or entry.kind ~= 'seed' or entry.state ~= 'verified' or entry.origin_op_id ~= op_id then
                return {state = 'blocked', error = {reason = 'durable growth seed is missing or unverified'}}
            end
        end
        local why = self.failures[op_id]
        if why then return {state = 'blocked', error = why} end
        return {state = 'pending'}
    end
    return self
end
return registration
