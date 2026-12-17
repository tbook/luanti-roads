-- SPDX-License-Identifier: GPL-3.0-or-later
-- Owns the server-wide road job slot. Outward roads, growth cycles and village
-- departures each hold it while they survey, search and build, so at most one
-- of them touches the world at a time. There is no queue: a second holder is
-- refused with `busy`.
local jobs = {}

local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for k, v in pairs(value) do result[k] = copy(v) end
    return result
end
local function error_result(code, reason, extra)
    local result = extra or {}; result.code = code; result.reason = reason; return result
end

function jobs.new()
    local self = {active = nil}

    -- A holder occupies the global slot. holder = {kind, cancel(actor),
    -- status()}; the returned token is passed back to release.
    function self:hold(holder)
        if type(holder) ~= "table" or type(holder.cancel) ~= "function" or type(holder.status) ~= "function" then
            return nil, error_result("invalid_config", "slot holder is incomplete")
        end
        if self.active then return nil, error_result("busy", "another road job owns the server slot") end
        local token = {external = true, holder = holder, state = "holding"}
        self.active = token
        return token
    end

    function self:release(token)
        if token and self.active == token then self.active = nil; return true end
        return false
    end

    -- Cancellation is the holder's own business; it releases the slot itself.
    function self:cancel(actor)
        local record = self.active
        if not record then return nil, error_result("no_plan", "there is no active road job") end
        return record.holder.cancel(actor)
    end

    function self:status(owner)
        local slot
        if self.active then
            local ok, info = pcall(self.active.holder.status)
            slot = ok and type(info) == "table" and copy(info) or {}
            slot.kind = slot.kind or self.active.holder.kind
        end
        return {state = "idle", owner = owner, slot = slot}
    end
    return self
end

return jobs
