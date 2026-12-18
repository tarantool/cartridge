local log = require('log')
local fiber = require('fiber')
local checks = require('checks')
local errors = require('errors')
local membership = require('membership')

local vars = require('cartridge.vars').new('cartridge.roles.coordinator')
local utils = require('cartridge.utils')
local topology = require('cartridge.topology')
local confapplier = require('cartridge.confapplier')
local stateboard_client = require('cartridge.stateboard-client')
local etcd2_client = require('cartridge.etcd2-client')

local AppointmentError = errors.new_class('AppointmentError')
local CoordinatorError = errors.new_class('CoordinatorError')

vars:new('membership_notification', membership.subscribe())
vars:new('connect_fiber', nil)
vars:new('topology_cfg', nil)
vars:new('client', nil)
vars:new('pending_appointments_cleanup', {})
vars:new('options', {
    RECONNECT_PERIOD = 5,
    IMMUNITY_TIMEOUT = 15,
    NETBOX_CALL_TIMEOUT = 1,
})

-- The healthcheck function is put into vars for easier
-- monkeypatching and further extending.
vars:new('healthcheck', function(_, instance_uuid)
    checks('table', 'string')
    assert(vars.topology_cfg ~= nil)
    assert(vars.topology_cfg.servers ~= nil)

    local server = vars.topology_cfg.servers[instance_uuid]
    if server == nil then
        return false, 'not in topology'
    elseif topology.disabled(instance_uuid, server) then
        return false, 'disabled'
    end

    local healthy, reason = topology.member_is_healthy(server.uri, instance_uuid)
    return healthy == true, reason
end)

local DECISION_REASONS = {
    IMMUNITY_NOT_EXPIRED = 'immunity_not_expired',
    CURRENT_LEADER_HEALTHY = 'current_leader_healthy',
    FIRST_APPOINTMENT = 'first_appointment',
    NEW_LEADER_SELECTED = 'new_leader_selected',
    NO_ELECTABLE_INSTANCES = 'no_electable_instances',
    NO_HEALTHY_CANDIDATES = 'no_healthy_candidates',
}

local CHECKED_NONE = 0
local CHECKED_FIRST = 1

local function pack_decision(leader_uuid)
    checks('string')
    return {
        leader = leader_uuid,
        immunity = fiber.clock() + vars.options.IMMUNITY_TIMEOUT,
        -- decision is immune if fiber.clock() < immunity
    }
end

local function _get_replicaset_alias_by_replicaset_uuid(replicaset_uuid)
    local replicaset_map = assert(vars.topology_cfg.replicasets)
    local replicaset = replicaset_map[replicaset_uuid]

    if replicaset ~= nil and replicaset.alias ~= nil then
        return replicaset.alias
    end
end

local function describe(uuid)
    local servers = assert(vars.topology_cfg.servers)
    local srv = servers[uuid]

    if srv ~= nil then
        local uri = srv.uri
        local alias

        local member = membership.get_member(uri)
        if member ~= nil and member.payload ~= nil and member.payload.alias ~= nil then
            alias = member.payload.alias
        end

        if alias ~= nil and uri ~= nil then
            return string.format('%s (%s, %q)', uuid, alias, uri)
        elseif uri ~= nil then
            return string.format('%s (%q)', uuid, uri)
        end
    end

    return uuid
end

--- Make leader election decision for a replicaset.
--
-- This function evaluates the current leader and available candidates,
-- taking into account immunity timeout and health status.
--
-- @function make_decision
-- @local
-- @tparam table members Membership snapshot
-- @tparam table decisions Last committed decisions
-- @tparam string replicaset_uuid UUID of the replicaset
--
-- @treturn[1] table decision The decision table with `leader` and `immunity` fields
-- @treturn[1] table info Metadata about the decision:
--   - info.reason (string): One of:
--       * DECISION_REASONS.IMMUNITY_NOT_EXPIRED
--       * DECISION_REASONS.CURRENT_LEADER_HEALTHY
--       * DECISION_REASONS.FIRST_APPOINTMENT
--       * DECISION_REASONS.NEW_LEADER_SELECTED
--       * DECISION_REASONS.NO_ELECTABLE_INSTANCES
--       * DECISION_REASONS.NO_HEALTHY_CANDIDATES
--   - info.checked (number): Number of candidates actually checked
--   - info.rejected (optional string): Rejection reasons when no candidate is healthy
--
-- @treturn[2] nil
-- @treturn[2] table info Same as above
local function make_decision(members, decisions, replicaset_uuid)
    checks('table', 'table', 'string')

    local current_decision = decisions[replicaset_uuid]
    if current_decision ~= nil then
        local current_leader_uuid = current_decision.leader
        local current_leader = vars.topology_cfg.servers[current_leader_uuid]
        if topology.electable(current_leader_uuid, current_leader)
            and vars.healthcheck(members, current_leader_uuid) then
            return nil, {
                reason = DECISION_REASONS.CURRENT_LEADER_HEALTHY,
                checked = CHECKED_NONE,
            }
        elseif fiber.clock() < current_decision.immunity then
            return nil, {
                reason = DECISION_REASONS.IMMUNITY_NOT_EXPIRED,
                checked = CHECKED_NONE,
            }
        end
    end

    local candidates = topology.get_leaders_order(
        vars.topology_cfg, replicaset_uuid
    )
    if candidates[1] == nil then
        return nil, {
            reason = DECISION_REASONS.NO_ELECTABLE_INSTANCES,
            checked = CHECKED_NONE,
        }
    end

    if current_decision == nil then
        -- This is a case when new replicaset is created.
        -- First appointment is always made according to `topology_cfg`
        -- without regard to the healthcheck
        local decision = pack_decision(candidates[1])
        return decision, {
            reason = DECISION_REASONS.FIRST_APPOINTMENT,
            checked = CHECKED_FIRST,
        }
    end

    local checked_count = 0
    local rejected = {}
    for _, instance_uuid in ipairs(candidates) do
        checked_count = checked_count + 1
        local healthy, reason = vars.healthcheck(members, instance_uuid)
        if healthy then
            local decision = pack_decision(instance_uuid)
            return decision, {
                reason = DECISION_REASONS.NEW_LEADER_SELECTED,
                checked = checked_count,
            }
        end
        table.insert(rejected, string.format('%s: %s', instance_uuid, reason or 'unknown'))
    end

    return nil, {
        reason = DECISION_REASONS.NO_HEALTHY_CANDIDATES,
        checked = checked_count,
        rejected = table.concat(rejected, '; '),
    }
end

local function with_appointments_lock(session, fn, ...)
    local lock = session.ctx.appointments_lock
    lock:put(true)
    local result, err = CoordinatorError:pcall(fn, session, ...)
    lock:get()
    return result, err
end

local function reconcile_appointments(session, topology_cfg)
    local ctx = session.ctx
    if ctx.reconciled_topology == topology_cfg then
        return true
    end

    local candidates = table.copy(vars.pending_appointments_cleanup)
    for replicaset_uuid in pairs(ctx.decisions) do
        if topology_cfg.replicasets[replicaset_uuid] ~= nil then
            candidates[replicaset_uuid] = true
        end
    end

    local obsolete = {}
    for replicaset_uuid in pairs(candidates) do
        if topology_cfg.replicasets[replicaset_uuid] == nil
        or #topology.get_leaders_order(topology_cfg, replicaset_uuid) == 0 then
            table.insert(obsolete, replicaset_uuid)
        end
    end

    if #obsolete > 0 then
        log.info('Removing replicasets from state provider: %s', table.concat(obsolete, ', '))
        local ok, err = session:delete_replicasets(obsolete)
        if not ok then
            return nil, err
        end
        for _, replicaset_uuid in ipairs(obsolete) do
            ctx.decisions[replicaset_uuid] = nil
        end
    end

    if vars.topology_cfg == topology_cfg then
        vars.pending_appointments_cleanup = {}
    end
    ctx.reconciled_topology = topology_cfg
    return true
end

local function publish_decisions(session)
    if not session:is_locked() then
        return nil, CoordinatorError:new('No active coordinator session')
    end

    local topology_cfg = vars.topology_cfg
    local ok, err = reconcile_appointments(session, topology_cfg)
    if not ok then
        return nil, err
    end
    if topology_cfg ~= vars.topology_cfg then
        return fiber.clock()
    end

    local ctx = session.ctx
    log.info('Making decisions')
    local members = membership.members()

    local updates = {}
    local decisions = {}
    for replicaset_uuid, replicaset in pairs(topology_cfg.replicasets) do
        local prev = ctx.decisions[replicaset_uuid]
        local decision, info = make_decision(members, ctx.decisions, replicaset_uuid)
        local prev_leader_uuid = prev ~= nil and prev.leader ~= nil and prev.leader or 'none'

        if decision ~= nil then
            table.insert(updates, {replicaset_uuid, decision.leader})
            decisions[replicaset_uuid] = decision
            log.warn(
                'Replicaset %s%s: proposing leader %s, previous leader %s (reason=%s, checked=%d)',
                replicaset_uuid,
                replicaset.alias ~= nil and '(' .. replicaset.alias .. ')' or '',
                describe(decision.leader),
                describe(prev_leader_uuid),
                info.reason,
                info.checked
            )
        elseif info.reason ~= DECISION_REASONS.CURRENT_LEADER_HEALTHY then
            log.warn(
                'Replicaset %s%s: no appointment made (reason=%s, checked=%d)%s',
                replicaset_uuid,
                replicaset.alias ~= nil and '(' .. replicaset.alias .. ')' or '',
                info.reason,
                info.checked,
                info.rejected and ' rejected=[' .. info.rejected .. ']' or ''
            )
        end
    end

    local now = fiber.clock()
    if next(updates) ~= nil then
        for _, update in ipairs(updates) do
            session:set_vclockkeeper(update[1], update[2], nil)
        end

        local ok, err = session:set_leaders(updates)
        if ok == nil then
            return nil, err
        end
        for replicaset_uuid, decision in pairs(decisions) do
            ctx.decisions[replicaset_uuid] = decision
        end
        log.info('Committed %d automatic appointments', #updates)
    end
    return now
end

local function control_loop(session)
    checks('stateboard_session|etcd2_session')
    local ctx = assert(session.ctx)

    while true do
        local topology_cfg = vars.topology_cfg
        local now, err = with_appointments_lock(session, publish_decisions)
        if now == nil then
            fiber.testcancel()
            log.error('%s', err)
            return
        end

        -- A topology update can broadcast while a provider call is in flight.
        if topology_cfg == vars.topology_cfg then
            local next_moment = math.huge
            for _, decision in pairs(ctx.decisions) do
                if (decision.immunity >= now)
                and (decision.immunity < next_moment)
                then
                    next_moment = decision.immunity
                end
            end

            assert(next_moment >= now)
            log.info('Wait membership notifications')
            vars.membership_notification:wait(next_moment - now)
        end
        fiber.testcancel()
    end
end

local function take_control(client)
    checks('stateboard_client|etcd2_client')

    local lock_args = {
        uuid = confapplier.get_instance_uuid(),
        uri = confapplier.get_advertise_uri(),
    }

    local session = client:get_session()
    assert(not session:is_locked())
    assert(session.ctx == nil)

    local lock_delay, err = session:get_lock_delay()
    if lock_delay == nil then
        return nil, err
    end

    while true do
        local ok, err = session:acquire_lock(lock_args)
        if ok == nil then
            return nil, err
        end

        if not ok then
            fiber.sleep(lock_delay/2)
        else
            break
        end
    end

    local leaders, err = session:get_leaders()
    if leaders == nil then
        return nil, err
    end

    local ctx = {
        decisions = {},
        appointments_lock = fiber.channel(1),
    }
    for replicaset_uuid, leader_uuid in pairs(leaders) do
        ctx.decisions[replicaset_uuid] = pack_decision(leader_uuid)
    end
    session.ctx = ctx

    log.info('Lock acquired')
    --------------------------------------------------------------------
    local control_fiber = fiber.new(control_loop, session)
    control_fiber:name('failover-coordinate')

    -- Warning: fragile code.
    -- The goal: perform garbage collection when the fiber is cancelled
    repeat
        if not pcall(fiber.sleep, lock_delay/2) then
            break
        end

        if fiber.status(control_fiber) == 'dead'
        or not session:acquire_lock(lock_args)
        then
            break
        end
    until not pcall(fiber.testcancel)

    session:drop()
    pcall(fiber.cancel, control_fiber)

    log.info('Lock released')
    return true
end

local function take_control_loop(client)
    checks('stateboard_client|etcd2_client')

    while true do
        local t1 = fiber.clock()
        local ok, err = CoordinatorError:pcall(take_control, client)
        fiber.testcancel()
        local t2 = fiber.clock()

        if ok == nil then
            log.error('%s', type(err) == 'table' and err.err or err)
        end

        if ok ~= true then
            fiber.sleep(t1 + vars.options.RECONNECT_PERIOD - t2)
        end
    end
end

local function stop()
    if vars.connect_fiber ~= nil then
        pcall(fiber.cancel, vars.connect_fiber)
        vars.connect_fiber = nil
    end

    if vars.client ~= nil then
        vars.client:drop_session()
        vars.client = nil
    end
    vars.pending_appointments_cleanup = {}
end

local function apply_config(conf, _)
    local old_topology = vars.topology_cfg
    local old_client = vars.client
    vars.topology_cfg = conf.topology
    local failover_cfg = topology.get_failover_params(conf.topology)

    if failover_cfg.mode ~= 'stateful' then
        stop()
        return true
    end

    if failover_cfg.state_provider == 'tarantool' then
        local params = assert(failover_cfg.tarantool_params)
        local client_cfg = {
            uri = params.uri,
            password = params.password,
            call_timeout = vars.options.NETBOX_CALL_TIMEOUT,
        }

        if vars.client == nil
        or vars.client.state_provider ~= 'tarantool'
        or not utils.deepcmp(vars.client.cfg, client_cfg)
        then
            stop()
            vars.client = stateboard_client.new(client_cfg)

            log.info(
                'Starting failover coordinator' ..
                ' with external storage (stateboard) at %s',
                client_cfg.uri
            )
        end
    elseif failover_cfg.state_provider == 'etcd2' then
        local params = assert(failover_cfg.etcd2_params)
        local client_cfg = {
            endpoints = params.endpoints,
            prefix = params.prefix,
            username = params.username,
            password = params.password,
            lock_delay = params.lock_delay,
            request_timeout = vars.options.NETBOX_CALL_TIMEOUT,
        }

        if vars.client == nil
        or vars.client.state_provider ~= 'etcd2'
        or not utils.deepcmp(vars.client.cfg, client_cfg)
        then
            stop()
            vars.client = etcd2_client.new(client_cfg)
        end
    else
        local err = string.format(
            'assertion failed! unknown state_provider %s',
            failover_cfg.state_provider
        )
        error(err)
    end

    if vars.connect_fiber == nil
    or vars.connect_fiber:status() == 'dead'
    then
        if vars.connect_fiber ~= nil then
            log.warn('Failover coordinator fiber was dead, restarting')
        end
        vars.connect_fiber = fiber.new(take_control_loop, vars.client)
        vars.connect_fiber:name('failover-take-control')
    end

    if old_client == vars.client and old_topology ~= nil then
        for replicaset_uuid in pairs(old_topology.replicasets) do
            local replicaset = conf.topology.replicasets[replicaset_uuid]
            if replicaset == nil or replicaset.master == nil or #replicaset.master == 0 then
                vars.pending_appointments_cleanup[replicaset_uuid] = true
            end
        end
    end
    vars.membership_notification:broadcast()
    return true
end

--- Manually set leaders.
--
-- @function appoint_leaders
-- @tparam {[string]=string,...} replicaset_uuid to leader_uuid mapping
--
-- @treturn[1] boolean true
-- @treturn[2] nil
-- @treturn[2] table Error description
local function appoint_leaders_impl(session, leaders)
    local servers = vars.topology_cfg.servers
    local replicasets = vars.topology_cfg.replicasets

    local uri_list, err = utils.appoint_leaders_check(leaders, servers, replicasets)
    if uri_list == nil then
        return nil, err
    end

    if vars.client == nil then
        return nil, AppointmentError:new("No state provider configured")
    end

    if session == nil
    or session.ctx == nil
    or not session:is_locked()
    then
        return nil, AppointmentError:new("No active coordinator session")
    end

    local updates = {}
    for replicaset_uuid, leader_uuid in pairs(leaders) do
        if servers[leader_uuid].electable == false then
            return nil, AppointmentError:new("Cannot appoint non-electable instance")
        end

        local prev = session.ctx.decisions[replicaset_uuid]
        local prev_leader_uuid = prev ~= nil and prev.leader ~= nil and prev.leader or 'none'

        local replicaset_alias = _get_replicaset_alias_by_replicaset_uuid(replicaset_uuid)
        log.info(
            'Replicaset %s%s: proposing leader %s, previous leader %s (manual)',
            replicaset_uuid,
            replicaset_alias ~= nil and '(' .. replicaset_alias .. ')' or '',
            describe(leader_uuid),
            describe(prev_leader_uuid)
        )

        table.insert(updates, {replicaset_uuid, leader_uuid})
    end

    local ok, err = session:set_leaders(updates)
    vars.membership_notification:broadcast()
    if ok == nil then
        session:drop()
        return nil, AppointmentError:new(
            type(err) == 'table' and err.err or err
        )
    end

    for _, update in ipairs(updates) do
        session.ctx.decisions[update[1]] = pack_decision(update[2])
    end
    log.info('Committed %d manual appointments', #updates)
    return true
end

local function appoint_leaders(leaders)
    checks('table')

    local session = vars.client and vars.client.session
    if session == nil or session.ctx == nil then
        return appoint_leaders_impl(session, leaders)
    end
    return with_appointments_lock(session, appoint_leaders_impl, leaders)
end

return {
    role_name = 'failover-coordinator',
    apply_config = apply_config,
    stop = stop,

    -- rpc
    appoint_leaders = appoint_leaders,
}
