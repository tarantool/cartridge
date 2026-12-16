--- Gather information regarding instances leadership.
--
-- Failover can operate in two modes:
--
-- * In `disabled` mode the leader is the first server configured in
--   `topology.replicasets[].master` array.
-- * In `eventual` mode the leader isn't elected consistently.
--   Instead, every instance in cluster thinks the leader is the
--   first **healthy** server in replicaset, while instance health is
--   determined according to membership status (the SWIM protocol).
-- * In `stateful` mode leaders appointments are polled from the
--   external storage. (**Added** in v2.0.2-2)
--
-- This module behavior depends on the instance state.
--
-- From the very beginning it reports `is_rw() == false`,
-- `is_leader() == false`, `get_active_leaders() == {}`.
--
-- The module is configured when the instance enters `ConfiguringRoles`
-- state for the first time. From that moment it reports actual values
-- according to the mode set in clusterwide config.
--
-- (**Added** in v1.2.0-17)
--
-- @module cartridge.failover
-- @local

local log = require('log')
local json = require('json')
local fiber = require('fiber')
local clock = require('clock')
local checks = require('checks')
local errors = require('errors')
local membership = require('membership')

local vars = require('cartridge.vars').new('cartridge.failover')
local pool = require('cartridge.pool')
local utils = require('cartridge.utils')
local topology = require('cartridge.topology')
local service_registry = require('cartridge.service-registry')
local cluster_cookie = require('cartridge.cluster-cookie')
local stateboard_client = require('cartridge.stateboard-client')
local etcd2_client = require('cartridge.etcd2-client')
local raft_failover = require('cartridge.failover.raft')
local leader_autoreturn = require('cartridge.failover.leader_autoreturn')
local manual_election_mode = require('cartridge.failover.manual_election_mode')
local argparse = require('cartridge.argparse')
local sync_spaces = require('cartridge.sync-spaces')

local FailoverError = errors.new_class('FailoverError')
local SwitchoverError = errors.new_class('SwitchoverError')
local ApplyConfigError = errors.new_class('ApplyConfigError')
local ValidateConfigError = errors.new_class('ValidateConfigError')
local StateProviderError = errors.new_class('StateProviderError')
local SetOptionsError = errors.new_class('SetOptionsError')

vars:new('mode')
vars:new('all_roles')
vars:new('instance_uuid')
vars:new('replicaset_uuid')
vars:new('membership_notification', membership.subscribe())
vars:new('consistency_needed', false)
-- True when the appointed leader must call box.ctl.promote()
-- to become the actual Tarantool leader.
vars:new('promote_for_leader_required', false)
vars:new('clusterwide_config')
vars:new('failover_fiber')
vars:new('failover_err')
vars:new('cookie_check_err', nil)
vars:new('enable_synchro_mode', false)
vars:new('disable_raft_on_small_clusters', true)
vars:new('schedule', {})
-- Keep the keeper's LSN private until the activation fiber finishes promotion.
vars:new('activation_fiber_id')
vars:new('activation_finished', fiber.cond())
-- Also cover the interval between retries, when no activation RPC is in flight.
vars:new('activation_pending', false)
vars:new('client')
vars:new('cache', {
    active_leaders = {--[[ [replicaset_uuid] = leader_uuid ]]},
    is_vclockkeeper = false,
    is_leader = false,
    is_rw = false,
})
vars:new('fencing_fiber')
do
    local defaults = topology.get_failover_params()
    vars:new('fencing_enabled', defaults.fencing_enabled)
    vars:new('fencing_timeout', defaults.fencing_timeout)
    vars:new('fencing_pause', defaults.fencing_pause)
end
vars:new('options', {
    WAITLSN_PAUSE = 0.2,
    WAITLSN_TIMEOUT = 3, -- One may treat it as WAIT_CONSISTENCY_TIMEOUT
    LONGPOLL_TIMEOUT = 30,
    NETBOX_CALL_TIMEOUT = 1,
})
vars:new('failover_paused', false)

-- suppressing vars
vars:new('failover_suppressed', false)
vars:new('failover_trigger_cnt', 0)
vars:new('suppress_threshold', math.huge)
vars:new('suppress_timeout', math.huge)
vars:new('suppress_fiber', nil)


local function clear_activation_marker()
    if vars.activation_fiber_id == fiber.id() then
        vars.activation_fiber_id = nil
        vars.activation_finished:broadcast()
    end
end

local function set_activation_pending(is_pending)
    if is_pending == vars.activation_pending then
        return
    end
    vars.activation_pending = is_pending
    if not is_pending then
        vars.activation_finished:broadcast()
    end
end

local function reset_local_leadership_state()
    vars.cache.appointment_revision = nil
    vars.cache.is_vclockkeeper = false
    vars.cache.is_leader = false
    vars.cache.is_rw = false
end

local function is_activation_in_progress()
    return vars.activation_fiber_id ~= nil or vars.activation_pending
end

local function with_activation_cleanup(fn, ...)
    local ok, result, err = pcall(fn, ...)
    clear_activation_marker()
    if not ok then
        error(result, 0)
    end
    return result, err
end

function _G.__cartridge_failover_get_lsn(timeout)
    local deadline = fiber.clock() + (timeout or math.huge)
    while true do
        box.ctl.wait_ro(math.max(0, deadline - fiber.clock()))
        -- A keeper can still be read-only while its activation is in flight.
        if not is_activation_in_progress() then
            local box_info = box.info
            return {id = box_info.id, lsn = box_info.lsn}
        end
        if not vars.activation_finished:wait(math.max(0, deadline - fiber.clock())) then
            box.error(box.error.TIMEOUT)
        end
    end
end

function _G.__cartridge_failover_wait_rw(timeout)
    return errors.pcall('WaitRwError', box.ctl.wait_rw, timeout)
end

function _G.__cartridge_failover_pause()
    vars.failover_paused = true
end

function _G.__cartridge_failover_resume()
    vars.failover_paused = false
end

function _G.__cartridge_failover_rolling_upgrade_status()
    local confapplier = require('cartridge.confapplier')
    if vars.mode ~= 'disabled' or confapplier.get_state() ~= 'RolesConfigured' then
        return nil, FailoverError:new('Instance is not ready in disabled failover mode')
    end
    if box.cfg.election_mode ~= nil and box.cfg.election_mode ~= 'off' then
        return nil, FailoverError:new('Tarantool elections must be off during the upgrade')
    end

    return {
        instance_uuid = vars.instance_uuid,
        leader = vars.cache.active_leaders[vars.replicaset_uuid],
        read_only = box.info.ro,
    }
end

local reconfigure_all -- function implemented below

--- Cancel all pending reconfigure_all tasks.
-- @function schedule_clear
-- @local
local function schedule_clear()
    for id, task in pairs(vars.schedule) do
        if task:status() == 'dead' then
            vars.schedule[id] = nil
        elseif not task.storage.is_busy then
            vars.schedule[id] = nil
            task:cancel()
        -- else
            -- preserve busy tasks
        end
    end
end

--- Schedule new reconfigure_all task.
-- @function schedule_add
-- @local
local function schedule_add()
    schedule_clear()
    local task = fiber.new(with_activation_cleanup, reconfigure_all, vars.cache.active_leaders)
    local id = task:id()
    task:name('cartridge.failover.task')
    vars.schedule[id] = task
    return id
end

--- Generate appointments according to clusterwide configuration.
-- Used in 'disabled' failover mode.
-- @function _get_appointments_disabled_mode
-- @local
local function _get_appointments_disabled_mode(topology_cfg)
    checks('table')
    local replicasets = assert(topology_cfg.replicasets)

    local appointments = {}

    for replicaset_uuid, _ in pairs(replicasets) do
        local leaders = topology.get_leaders_order(
            topology_cfg, replicaset_uuid, nil, {only_enabled = true}
        )
        appointments[replicaset_uuid] = leaders[1]
    end

    return appointments
end

--- Generate appointments according to membership status.
-- Used in 'eventual' failover mode.
-- @function _get_appointments_eventual_mode
-- @local
local function _get_appointments_eventual_mode(topology_cfg)
    checks('table')
    local replicasets = assert(topology_cfg.replicasets)

    local appointments = {}

    for replicaset_uuid, _ in pairs(replicasets) do
        local leaders = topology.get_leaders_order(
            topology_cfg, replicaset_uuid, nil, {only_enabled = true}
        )

        for _, instance_uuid in ipairs(leaders) do
            local server = topology_cfg.servers[instance_uuid]
            local member = membership.get_member(server.uri)

            if member ~= nil
            and (member.status == 'alive' or member.status == 'suspect')
            and member.payload.uuid == instance_uuid
            and (
                member.payload.state == 'ConfiguringRoles' or
                member.payload.state == 'RolesConfigured'
            ) then
                appointments[replicaset_uuid] = instance_uuid
                break
            end
        end

        if appointments[replicaset_uuid] == nil then
            appointments[replicaset_uuid] = leaders[1]
        end
    end

    return appointments
end

--- Get appointments from external storage.
-- Used in 'stateful' failover mode.
-- @function _get_appointments_stateful_mode
-- @local
local function _get_appointments_stateful_mode(client, timeout)
    checks('stateboard_client|etcd2_client', 'number')
    return client:longpoll(timeout)
end

local function _get_replicaset_alias_by_replicaset_uuid(replicaset_uuid)
    local topology_cfg = vars.clusterwide_config:get_readonly('topology')
    local replicaset_map = assert(topology_cfg.replicasets)
    local replicaset = replicaset_map[replicaset_uuid]

    if replicaset ~= nil and replicaset.alias ~= nil then
        return replicaset.alias
    end
end

local function describe(uuid)
    local topology_cfg = vars.clusterwide_config:get_readonly('topology')
    local servers = assert(topology_cfg.servers)

    if uuid == vars.instance_uuid then
        return string.format('%s (me)', uuid)
    elseif servers[uuid] ~= nil then
        return string.format('%s (%q)', uuid, servers[uuid].uri)
    else
        return uuid
    end
end

--- Accept new appointments.
--
-- Get appointments wherever they come from and put them into cache.
-- Cached active_leaders table is never modified, but overriden by it's
-- modified copy (if necessary).
--
-- @function accept_appointments
-- @local
-- @tparam {[string]=string} replicaset_uuid to leader_uuid map
-- @treturn boolean Whether leadership map has changed
local function accept_appointments(appointments, revisions)
    checks('table', '?table')
    local topology_cfg = vars.clusterwide_config:get_readonly('topology')
    local replicasets = assert(topology_cfg.replicasets)

    local active_leaders = table.copy(vars.cache.active_leaders)

    -- Merge new appointments
    for replicaset_uuid, leader_uuid in pairs(appointments) do
        active_leaders[replicaset_uuid] = leader_uuid
    end

    for replicaset_uuid in pairs(revisions or {}) do
        if appointments[replicaset_uuid] == nil then
            active_leaders[replicaset_uuid] = box.NULL
        end
    end

    -- Remove replicasets that aren't listed in topology
    for replicaset_uuid, _ in pairs(active_leaders) do
        if replicasets[replicaset_uuid] == nil then
            active_leaders[replicaset_uuid] = nil
        end
    end

    local revision = revisions and revisions[vars.replicaset_uuid]
    if revision ~= nil then
        vars.cache.bootstrap_allowed = nil
    end
    local reactivation = false
    if revision ~= nil and revision ~= vars.cache.observed_revision then
        vars.cache.observed_revision = revision
        -- A -> B -> A may be coalesced into a single notification.
        reactivation = vars.consistency_needed
            and active_leaders[vars.replicaset_uuid] == vars.instance_uuid
            and vars.cache.appointment_revision ~= revision
    end
    local changed = reactivation

    for replicaset_uuid, leader_uuid in pairs(active_leaders) do
        local current_leader = vars.cache.active_leaders[replicaset_uuid]
        -- box.NULL is truthy and compares equal to nil.
        if current_leader and current_leader == leader_uuid then
            goto continue
        end

        changed = true

        local replicaset_alias = _get_replicaset_alias_by_replicaset_uuid(replicaset_uuid)
        log.info('Replicaset %s%s%s: new leader %s, previous leader %s',
            replicaset_uuid,
            replicaset_alias ~= nil and '(' .. replicaset_alias .. ')' or '',
            replicaset_uuid == vars.replicaset_uuid and ' (me)' or '',
            describe(leader_uuid),
            describe(current_leader)
        )

        ::continue::
    end

    if not changed then
        for replicaset_uuid in pairs(vars.cache.active_leaders) do
            if not active_leaders[replicaset_uuid] then
                changed = true
                break
            end
        end
    end

    if changed then
        local replicaset_uuid = vars.replicaset_uuid
        local old_leader = vars.cache.active_leaders[replicaset_uuid] or false
        local new_leader = active_leaders[replicaset_uuid] or false
        local local_change = old_leader ~= new_leader
        if local_change then
            vars.cache.bootstrap_allowed = nil
        end
        if reactivation or (local_change and (vars.consistency_needed or vars.promote_for_leader_required)) then
            reset_local_leadership_state()
            set_activation_pending(true)
        end
        vars.cache.active_leaders = active_leaders
        membership.set_payload('leader_uuid', active_leaders[vars.replicaset_uuid])
    end

    return changed
end

-- Missing provider entries do not override an already known leader. On a
-- cold start the topology candidate may look up its provisional keeper, but
-- only a fresh bootstrap or a known writable leader may create one.
local function apply_appointment_fallback(
    topology_cfg, appointments, revisions, bootstrap_leader, appointments_available
)
    local replicaset_uuid = vars.replicaset_uuid
    if appointments[replicaset_uuid] or (revisions and revisions[replicaset_uuid] ~= nil) then
        vars.cache.bootstrap_allowed = nil
        return
    end

    local current_leader = vars.cache.active_leaders[replicaset_uuid]
    local can_recover_keeper = current_leader == vars.instance_uuid and vars.cache.is_leader
        and vars.cache.is_rw and not box.cfg.read_only and not is_activation_in_progress()
    local missing_appointment = not current_leader
    if missing_appointment and (appointments_available or bootstrap_leader) then
        local leaders_order = topology.get_leaders_order(topology_cfg, replicaset_uuid, nil, {only_enabled = true})
        appointments[replicaset_uuid] = leaders_order[1]
    end
    return can_recover_keeper or (missing_appointment and bootstrap_leader)
end

local function apply_config(mod)
    checks('?table')
    if mod == nil then
        return true
    end

    if type(mod.apply_config) ~= 'function' then
        return true
    end

    local conf = vars.clusterwide_config:get_readonly()
    if type(mod.validate_config) == 'function' then
        local ok, err = ValidateConfigError:pcall(
            mod.validate_config, conf, conf
        )
        if not ok then
            err = err or ValidateConfigError:new(
                'validate_config() returned %s', ok
            )
            return nil, err
        end
    end

    return ApplyConfigError:pcall(
        mod.apply_config, conf, {
            is_master = vars.cache.is_leader and not is_activation_in_progress(),
        }
    )
end

local function before_apply_config(mod)
    checks('?table')
    if mod == nil then
        return true
    end

    local conf = vars.clusterwide_config:get_readonly()

    if type(mod.before_apply_config) == 'function' then
        local ok, err = ApplyConfigError:pcall(mod.before_apply_config, conf)
        if not ok then
            log.error('Role %q before_apply_config in failover failed: %s', mod.role_name, err and err.err or err)
        end
    end
end

local function on_apply_config(mod, state)
    checks('?table', 'string')
    if mod == nil then
        return true
    end

    local conf = vars.clusterwide_config:get_readonly()

    if type(mod.on_apply_config) == 'function' then
        local ok, err = ApplyConfigError:pcall(mod.on_apply_config, conf, state)
        if not ok then
            log.error('Role %q on_apply_config in failover failed: %s', mod.role_name, err and err.err or err)
        end
    end
end

--- Perform the fencing healthcheck.
--
-- Fencing is actuated when the instance disconnects from both
-- the state provider and a replica, i.e. the check returns false.
--
-- @function fencing_check
-- @local
-- @treturn boolean true / false
local function fencing_healthcheck()
    -- If state provider is available then
    -- there is no need to actuate fencing yet
    if assert(vars.client):check_quorum() then
        return true
    else
        log.warn('Quorum NOT OK, checking replicas...')
    end

    local topology_cfg = vars.clusterwide_config:get_readonly('topology')

    -- Otherwise check connectivity with replicas
    local leaders_order = topology.get_leaders_order(
        topology_cfg, vars.replicaset_uuid, nil, {only_enabled = true}
    )
    for _, instance_uuid in ipairs(leaders_order) do
        local server = assert(topology_cfg.servers[instance_uuid])

        local member = membership.get_member(server.uri)

        if member ~= nil
        and (member.status == 'alive')
        and (member.payload.uuid == instance_uuid)
        then
            goto continue
        end

        log.warn(
            'State provider lacks the quorum' ..
            ' and replica (%s) is unavailable', server.uri
        )
        do return false end

        ::continue::
    end

    return true
end

local function fencing_watch()
    log.info(
        'Fencing enabled (step %s, timeout %s)',
        vars.fencing_pause, vars.fencing_timeout
    )

    if not (vars.fencing_timeout >= vars.fencing_pause) then
        log.warn('Fencing timeout should be >= pause')
    end

    local deadline = fiber.clock() + vars.fencing_timeout
    repeat
        fiber.sleep(vars.fencing_pause)

        if fencing_healthcheck() then
            -- postpone the fencing actuation
            deadline = fiber.clock() + vars.fencing_timeout
        end
    until fiber.clock() > deadline

    if vars.cache.active_leaders[vars.replicaset_uuid] ~= vars.instance_uuid then
        return
    end

    if not accept_appointments({[vars.replicaset_uuid] = box.NULL}) then
        log.error('Assertion failed. Was fencing actuated twice?')
        return
    end

    local id = schedule_add()
    log.warn('Fencing actuated, reapply scheduled (fiber %d)', id)
end

local function fencing_cancel()
    if vars.fencing_fiber == nil then
        return
    end
    if vars.fencing_fiber:status() ~= 'dead' then
        vars.fencing_fiber:cancel()
    end
    vars.fencing_fiber = nil
end

local function fencing_start()
    if vars.fencing_fiber ~= nil and vars.fencing_fiber:status() ~= 'dead' then
        return
    end

    vars.fencing_fiber = fiber.new(fencing_watch)
    vars.fencing_fiber:name('cartridge.fencing')
end

local SYNCHRO_PROMOTE_RETRY_ATTEMPTS = 3
local SYNCHRO_PROMOTE_RETRY_DELAY = 1

local function owns_appointment()
    local session = vars.client:get_session()
    local appointment, err = session:get_appointment(vars.replicaset_uuid)
    fiber.testcancel()
    if appointment == nil then
        return nil, err
    end
    if appointment.expelled or appointment.revision ~= vars.cache.appointment_revision
    or (appointment.revision ~= nil and appointment.instance_uuid ~= vars.instance_uuid) then
        return false
    end
    local keeper = appointment.vclockkeeper
    return keeper ~= nil and keeper.instance_uuid == vars.instance_uuid
end

-- Check before every potentially yielding promotion and again before RW.
local function check_activation(active_leaders)
    if active_leaders ~= vars.cache.active_leaders then
        return false, 'appointment changed'
    end
    if vars.consistency_needed then
        local owns, err = owns_appointment()
        if active_leaders ~= vars.cache.active_leaders then
            return false, 'appointment changed'
        end
        if owns == nil then
            return false, ('cannot verify appointment (%s)'):format(err or 'state provider unavailable')
        elseif owns == false then
            reset_local_leadership_state()
            return false, 'appointment or vclockkeeper changed'
        end
    end
    if vars.failover_paused then
        return false, 'failover is paused'
    elseif vars.failover_suppressed then
        return false, 'failover is suppressed'
    end
    return true
end

local function synchro_promote(active_leaders)
    local ok, err
    for attempt = 1, SYNCHRO_PROMOTE_RETRY_ATTEMPTS do
        if vars.enable_synchro_mode ~= true
        or vars.mode ~= 'stateful'
        or not vars.promote_for_leader_required
        or not vars.cache.is_leader
        or vars.failover_paused
        or vars.failover_suppressed
        or box.ctl.promote == nil
        then
            return true
        end

        local ready, reason = check_activation(active_leaders)
        if not ready then
            return false, reason
        end
        log.info('Attempting box.ctl.promote()')

        ok, err = pcall(box.ctl.promote)
        -- Retry only if interfering promote happened
        if ok or not err or err.code ~= box.error.INTERFERING_PROMOTE then
            break
        end

        -- No need to sleep after last failed attempt
        if attempt < SYNCHRO_PROMOTE_RETRY_ATTEMPTS then
            log.warn('Failed to promote (will retry): %s.', err)
            fiber.sleep(SYNCHRO_PROMOTE_RETRY_DELAY)

            local cancel_ok, cancel_err = pcall(fiber.testcancel)
            if cancel_ok ~= true then
                log.error('Fiber was cancelled in synchro_promote')
                return nil, cancel_err
            end
        end
    end

    if ok ~= true then
        log.error('Failed to promote: %s', err or 'unknown')
        return nil, err
    end

    fiber.testcancel()
    return true
end

local function is_retryable_election_error(err)
    return err ~= nil and err.code ~= nil
        and (err.code == box.error.NO_ELECTION_QUORUM or err.code == box.error.INTERFERING_PROMOTE)
end

local function is_synchro_queue_ready()
    local box_info = box.info
    local election = box_info.election
    local queue = box_info.synchro.queue
    return election.state == 'leader' and queue.owner == box_info.id
        and queue.term == election.term and not queue.busy
end

local function synchro_demote()
    local box_info = box.info
    if box_info.synchro ~= nil
    and box_info.synchro.queue ~= nil
    and box_info.synchro.queue.owner ~= 0
    and box_info.synchro.queue.owner == box_info.id
    and box.ctl.demote ~= nil then
        log.info('Attempting box.ctl.demote()')

        local ok, err = pcall(box.ctl.demote)
        if ok ~= true then
            log.error('Failed to demote: %s', err or 'unknown')
            return err
        end
        ok, err = pcall(fiber.testcancel)
        if ok ~= true then
            log.error('Fiber was cancelled in synchro_demote')
            return err
        end
    end
end

local function demote_on_leadership_loss()
    if box.info.election.state == 'follower' then
        return false
    end

    local topology_cfg = vars.clusterwide_config:get_readonly('topology')
    local replicas = topology.get_leaders_order(
        topology_cfg, vars.replicaset_uuid, nil,
        {only_enabled = true, only_electable = false}
    )
    local remaining = #replicas
    if utils.table_find(replicas, vars.instance_uuid) then
        remaining = remaining - 1
    end
    if remaining < box.info.synchro.quorum then
        -- With no independent quorum, let the old owner drain or time out
        -- its queue instead of freezing it until a new leader can take over.
        return false
    end

    if is_synchro_queue_ready() then
        synchro_demote()
    end
    return box.info.election.state ~= 'follower'
end

local function set_read_only_for_activation(active_leaders)
    set_activation_pending(true)
    if not box.cfg.read_only then
        box.cfg({read_only = true})
    end
    return active_leaders == vars.cache.active_leaders
end

-- Return false while activation is pending, or nil and an error on failure.
local function prepare_writability(active_leaders, manual)
    local activating = (vars.consistency_needed or manual)
        and (vars.activation_fiber_id == fiber.id()
            or vars.activation_pending
            or (vars.consistency_needed and box.cfg.read_only)
            or (manual and not is_synchro_queue_ready()))

    if activating then
        if not set_read_only_for_activation(active_leaders) then
            return false, 'appointment changed'
        elseif vars.failover_paused then
            return false, 'failover is paused'
        elseif vars.failover_suppressed then
            return false, 'failover is suppressed'
        end
    end

    -- An active leader normally already owns the synchronous queue.
    -- Do not make unrelated role reconfiguration depend on the provider.
    local promote = activating or not vars.consistency_needed
    if not promote and vars.enable_synchro_mode then
        local info = box.info
        local queue = info.synchro and info.synchro.queue
        promote = queue ~= nil and queue.owner ~= info.id
    end
    if promote and (not manual or box.info.election.state ~= 'leader') then
        local ok, ready, reason = pcall(synchro_promote, active_leaders)
        if active_leaders ~= vars.cache.active_leaders then
            return false, 'appointment changed'
        end
        if not ok then
            ready, reason = nil, ready
        end
        if ready == false
        and (activating or not vars.cache.is_rw or box.cfg.read_only)
        then
            set_read_only_for_activation(active_leaders)
            return false, reason
        end
        if ready == nil then
            reset_local_leadership_state()
            if not set_read_only_for_activation(active_leaders) then
                return false, 'appointment changed'
            elseif is_retryable_election_error(reason) then
                return false, tostring(reason)
            end
            set_activation_pending(false)
            return nil, reason
        end
    end

    if activating then
        if manual and not is_synchro_queue_ready() then
            return false, 'waiting for the synchronous queue in the current term'
        end
        local ready, reason = check_activation(active_leaders)
        if not ready then
            return false, reason
        elseif manual and not is_synchro_queue_ready() then
            return false, 'waiting for the synchronous queue in the current term'
        end
    end

    return true
end

local function apply_writability(active_leaders)
    if active_leaders ~= vars.cache.active_leaders then
        return false, 'appointment changed'
    end

    local appointed = active_leaders[vars.replicaset_uuid] == vars.instance_uuid
    local manual = vars.mode == 'stateful'
        and vars.enable_synchro_mode
        and vars.promote_for_leader_required
        and box.cfg.election_mode == 'manual'
    local writable = vars.cache.is_rw

    if vars.consistency_needed and appointed and not vars.cache.is_vclockkeeper then
        set_read_only_for_activation(active_leaders)
        return false, 'waiting to become vclockkeeper'
    end

    if writable then
        local ready, reason = prepare_writability(active_leaders, manual)
        if not ready then
            return ready, reason
        end
    end

    if manual and not appointed then
        set_activation_pending(true)
    end
    box.cfg({read_only = not writable})
    if active_leaders ~= vars.cache.active_leaders then
        if writable then
            box.cfg({read_only = true})
        end
        return false, 'appointment changed'
    end
    if not appointed then
        fencing_cancel()
        if active_leaders ~= vars.cache.active_leaders then
            return false, 'appointment changed'
        end
        -- A retired RO keeper can hand out its LSN while waiting to step down.
        -- Its successor needs that LSN before it can take over the queue.
        set_activation_pending(false)
        if manual and demote_on_leadership_loss() then
            return false, 'waiting for the old leader to step down'
        end
        if active_leaders ~= vars.cache.active_leaders then
            return false, 'appointment changed'
        end
    elseif manual and writable and box.info.ro then
        set_activation_pending(true)
        return false, 'Tarantool is still read-only after promotion'
    end

    set_activation_pending(false)
    clear_activation_marker()
    return true
end

local function needs_activation(active_leaders)
    return vars.consistency_needed and not vars.cache.is_vclockkeeper
        and active_leaders[vars.replicaset_uuid] == vars.instance_uuid
end

local function read_appointment_for_activation(active_leaders)
    if active_leaders ~= vars.cache.active_leaders then
        return nil, SwitchoverError:new('Appointment changed')
    end
    if not needs_activation(active_leaders) then
        return nil
    end

    local session = assert(vars.client):get_session()
    if session == nil or not session:is_alive() then
        return nil, StateProviderError:new('State provider unavailable')
    end

    -- WARNING: implicit yield
    local appointment, err = session:get_appointment(vars.replicaset_uuid)
    fiber.testcancel()
    if appointment == nil then
        return nil, SwitchoverError:new(err)
    elseif active_leaders ~= vars.cache.active_leaders then
        return nil, SwitchoverError:new('Appointment changed')
    end
    return {session = session, appointment = appointment}
end

-- Only the local part of preparation needs exclusive access to role config.
local function prepare_oneself(active_leaders, activation, err)
    if active_leaders ~= vars.cache.active_leaders then
        return nil, SwitchoverError:new('Appointment changed')
    end
    local topology_cfg = vars.clusterwide_config:get_readonly('topology')

    if active_leaders[vars.replicaset_uuid] ~= vars.instance_uuid then
        reset_local_leadership_state()
        vars.cache.is_rw = topology_cfg.replicasets[vars.replicaset_uuid].all_rw
        return nil
    end

    if not vars.consistency_needed then
        vars.cache.appointment_revision = nil
        vars.cache.is_vclockkeeper = false
        vars.cache.is_leader = true
        vars.cache.is_rw = true
        return nil
    elseif vars.cache.is_vclockkeeper then
        return nil
    end

    if activation == nil then
        return nil, err or SwitchoverError:new('Appointment changed')
    end
    local appointment = activation.appointment
    if appointment.expelled or appointment.revision ~= nil then
        vars.cache.bootstrap_allowed = nil
    end
    if appointment.expelled
    or (appointment.revision ~= nil and appointment.instance_uuid ~= vars.instance_uuid) then
        reset_local_leadership_state()
        set_read_only_for_activation(active_leaders)
        return nil, SwitchoverError:new('Appointment changed')
    end

    local vclockkeeper = appointment.vclockkeeper
    if appointment.revision == nil then
        -- A recovered replica cannot infer leadership from an empty provider.
        if vclockkeeper == nil and not vars.cache.bootstrap_allowed then
            reset_local_leadership_state()
            set_read_only_for_activation(active_leaders)
            return nil, SwitchoverError:new('No appointment or bootstrap keeper')
        elseif vclockkeeper ~= nil and vclockkeeper.instance_uuid ~= vars.instance_uuid then
            vars.cache.bootstrap_allowed = nil
            reset_local_leadership_state()
            set_read_only_for_activation(active_leaders)
            return nil, SwitchoverError:new('Vclockkeeper changed between calls')
        end
    end
    if not set_read_only_for_activation(active_leaders) then
        return nil, SwitchoverError:new('Appointment changed')
    end
    if vclockkeeper ~= nil and vclockkeeper.instance_uuid ~= vars.instance_uuid then
        local srv = topology_cfg.servers[vclockkeeper.instance_uuid]
        if srv == nil or topology.expelled(vclockkeeper.instance_uuid, srv) then
            return nil, SwitchoverError:new('Alien vclockkeeper %q', vclockkeeper.instance_uuid)
        end
        activation.keeper_uri = srv.uri
    end
    return activation
end

-- This may wait for a remote leader and replication. It must not hold
-- ConfiguringRoles in a background failover task.
local function wait_for_vclockkeeper_lsn(activation, deadline)
    if activation.keeper_uri == nil then
        return true
    end

    local timeout = deadline - fiber.clock()
    -- WARNING: implicit yield
    local vclockkeeper_info, err = errors.netbox_call(
        pool.connect(activation.keeper_uri, {wait_connected = false}),
        -- get_lsn timeout may be negative. It's ok.
        '__cartridge_failover_get_lsn', {timeout - vars.options.NETBOX_CALL_TIMEOUT},
        -- wake up strictly before the deadline.
        {timeout = timeout}
    )
    fiber.testcancel()

    if vclockkeeper_info == nil then
        return nil, SwitchoverError:new(err)
    end

    -- Wait async replication to arrive
    -- WARNING: implicit yield
    local timeout = deadline - fiber.clock()
    local ok = utils.wait_lsn(
        vclockkeeper_info.id,
        vclockkeeper_info.lsn,
        vars.options.WAITLSN_PAUSE,
        timeout
    )
    fiber.testcancel()
    if not ok then
        return nil, SwitchoverError:new(
            "Can't catch up with the vclockkeeper"
        )
    end
    return true
end

local function activate_oneself(active_leaders, activation)
    if active_leaders ~= vars.cache.active_leaders then
        return nil, SwitchoverError:new('Appointment changed')
    end
    local appointment = activation.appointment
    local vclock = box.info.vclock
    vars.activation_fiber_id = fiber.id()

    -- WARNING: implicit yield
    local ok, err = activation.session:activate(
        vars.replicaset_uuid, vars.instance_uuid, appointment, vclock
    )
    fiber.testcancel()

    if ok == nil then
        clear_activation_marker()
        return nil, SwitchoverError:new(err)
    elseif active_leaders ~= vars.cache.active_leaders then
        clear_activation_marker()
        return nil, SwitchoverError:new('Appointment changed')
    end

    vars.cache.bootstrap_allowed = nil
    vars.cache.appointment_revision = appointment.revision
    vars.cache.is_vclockkeeper = true
    vars.cache.is_leader = true
    vars.cache.is_rw = true

    log.info('Vclock persisted: %s. Consistent switchover succeeded',
        json.encode(setmetatable(vclock, {_serialize = 'sequence'}))
    )

    return true
end

-- Initial config already owns ConfiguringRoles.
local function constitute_oneself(active_leaders, opts)
    checks('table', {timeout = 'number'})
    if active_leaders ~= vars.cache.active_leaders then
        return nil, SwitchoverError:new('Appointment changed')
    end
    local deadline = fiber.clock() + opts.timeout
    if needs_activation(active_leaders) and vars.activation_pending
    and not set_read_only_for_activation(active_leaders) then
        return nil, SwitchoverError:new('Appointment changed')
    end
    local activation, err = read_appointment_for_activation(active_leaders)
    activation, err = prepare_oneself(active_leaders, activation, err)
    if err ~= nil then
        return nil, err
    elseif activation == nil then
        return true
    end
    local ok, err = wait_for_vclockkeeper_lsn(activation, deadline)
    if not ok then
        return nil, err
    end
    return activate_oneself(active_leaders, activation)
end

local function wait_roles_configured(confapplier, active_leaders)
    if active_leaders ~= vars.cache.active_leaders then
        return false
    end
    -- WARNING: implicit yield
    local state = confapplier.wish_state('RolesConfigured', math.huge)
    fiber.testcancel()
    if active_leaders ~= vars.cache.active_leaders then
        return false
    elseif state ~= 'RolesConfigured' then
        log.info('Skipping failover step - state is %s', state)
        return false
    end
    return true
end

local function begin_role_config(confapplier)
    fiber.self().storage.is_busy = true
    confapplier.set_state('ConfiguringRoles')
end

local function end_role_config(confapplier)
    confapplier.set_state('RolesConfigured')
    fiber.self().storage.is_busy = false
end

function reconfigure_all(active_leaders)
    local confapplier = require('cartridge.confapplier')
    local retrying = false
    local last_pending_reason
::start_over::

    if not wait_roles_configured(confapplier, active_leaders) then
        return
    end

    local apply_total_start = fiber.clock()
    local deadline = apply_total_start + vars.options.WAITLSN_TIMEOUT
    -- Revoking an old activation may require a local RO transition before
    -- any provider request. Do not hold role state across the request.
    if needs_activation(active_leaders) and vars.activation_pending and not box.cfg.read_only then
        begin_role_config(confapplier)
        local ok, err = FailoverError:pcall(set_read_only_for_activation, active_leaders)
        end_role_config(confapplier)
        if not ok then
            if err ~= nil then
                log.warn('Unable to close writability: %s', err)
            end
            return
        end
    end

    local activation, consistency_err = FailoverError:pcall(read_appointment_for_activation, active_leaders)
    if not wait_roles_configured(confapplier, active_leaders) then
        return
    end
    begin_role_config(confapplier)
    activation, consistency_err = FailoverError:pcall(prepare_oneself,
        active_leaders, activation, consistency_err)
    if activation ~= nil and activation.keeper_uri ~= nil then
        end_role_config(confapplier)
        local ok, err = FailoverError:pcall(wait_for_vclockkeeper_lsn, activation, deadline)
        if not wait_roles_configured(confapplier, active_leaders) then
            return
        end
        begin_role_config(confapplier)
        if not ok then
            activation, consistency_err = nil, err
        end
    end

    local pending_reason, retry_delay
    local ok, err = FailoverError:pcall(function()
        if activation ~= nil then
            local _, err = activate_oneself(active_leaders, activation)
            consistency_err = err
        end
        fiber.testcancel()
        if consistency_err ~= nil then
            log.info("Consistency isn't reached yet: %s", consistency_err.err)
            retry_delay = math.max(0, deadline - fiber.clock())
            return true
        end

        if vars.fencing_enabled and vars.cache.is_leader and vars.consistency_needed then
            fencing_start()
        end

        if not retrying then
            vars.failover_trigger_cnt = vars.failover_trigger_cnt + 1
        end
        local ready, reason = apply_writability(active_leaders)
        if ready == nil then
            error(reason)
        elseif ready == false then
            pending_reason = reason
            retry_delay = SYNCHRO_PROMOTE_RETRY_DELAY
            return true
        end

        local state = 'RolesConfigured'

        for _, role_name in ipairs(vars.all_roles) do
            local mod = service_registry.get(role_name)
            before_apply_config(mod)
        end

        for _, role_name in ipairs(vars.all_roles) do
            local mod = service_registry.get(role_name)
            log.info('Applying "%s" role config from failover', role_name)
            local start_time = clock.monotonic()
            local _, err = apply_config(mod)
            if err then
                log.error('Role %q failover failed', mod.role_name)
                log.error('%s', err)
                log.info('Failed to apply "%s" role config from failover in %.6f sec',
                    role_name, clock.monotonic() - start_time)
                state = 'OperationError'
            else
                log.info('Successfully applied "%s" role config from failover in %.6f sec',
                    role_name, clock.monotonic() - start_time)
            end
        end

        for _, role_name in ipairs(vars.all_roles) do
            local mod = service_registry.get(role_name)
            on_apply_config(mod, state)
        end

        return true
    end)

    local apply_total_elapsed = fiber.clock() - apply_total_start
    if pending_reason ~= nil then
        if pending_reason ~= last_pending_reason then
            log.info('Failover pending: %s', pending_reason)
        end
    elseif ok then
        if retry_delay == nil then
            log.info('Failover step finished in %.6f sec', apply_total_elapsed)
        end
    else
        log.warn('Failover step failed after %.6f sec: %s', apply_total_elapsed, err)
    end
    end_role_config(confapplier)

    if retry_delay == nil then
        return
    end

    clear_activation_marker()
    repeat
        fiber.sleep(retry_delay)
        retry_delay = SYNCHRO_PROMOTE_RETRY_DELAY
        fiber.testcancel()
        if active_leaders ~= vars.cache.active_leaders then
            return
        end
    until active_leaders[vars.replicaset_uuid] ~= vars.instance_uuid
        or (not vars.failover_paused and not vars.failover_suppressed)
    last_pending_reason = pending_reason
    retrying = retrying or pending_reason ~= nil
    goto start_over
end

--- Lock failover if failover suppressing is on.
-- @function check_suppressing_lock
-- @local
local function check_suppressing_lock()
    while true do
        vars.failover_trigger_cnt = 0
        fiber.sleep(vars.suppress_timeout or math.huge)
        if vars.failover_suppressed == false then
            if vars.failover_trigger_cnt > vars.suppress_threshold then
                vars.failover_suppressed = true
            end
        elseif vars.failover_suppressed == true then
            vars.failover_suppressed = false
        end
    end
end

local function suppressing_cancel()
    if vars.suppress_fiber == nil then
        return
    end
    if vars.suppress_fiber:status() ~= 'dead' then
        vars.suppress_fiber:cancel()
    end
    vars.suppress_fiber = nil
end

--- Repeatedly fetch new appointments and reconfigure roles.
--
-- @function failover_loop
-- @local
local function failover_loop(args)
    checks({
        get_appointments = 'function',
    })
    while true do
        -- WARNING: implicit yield
        local result, err = FailoverError:pcall(function()
            local appointments, err, revisions = args.get_appointments()
            if appointments == nil then
                return nil, err
            end
            return {appointments = appointments, revisions = revisions}
        end)
        fiber.testcancel()

        local csw1 = utils.fiber_csw()

        if result == nil then
            log.warn('Appointments error: %s', err.err)
            vars.failover_err = FailoverError:new(
                "Error fetching appointments: %s", err.err
            )
            goto continue
        end

        vars.failover_err = nil

        if vars.failover_paused == true then
            log.warn("Failover is paused, appointments don't apply")
            goto continue
        end

        if vars.failover_suppressed == true then
            log.warn("Failover is suppressed, appointments don't apply")
            goto continue
        end

        -- A provisional vclockkeeper can exist without an appointment.
        if vars.mode == 'stateful' then
            local topology_cfg = vars.clusterwide_config:get_readonly('topology')
            apply_appointment_fallback(topology_cfg, result.appointments, result.revisions, false, true)
        end

        if accept_appointments(result.appointments, result.revisions) then
            local id = schedule_add()
            log.info(
                'Failover triggered, reapply' ..
                ' scheduled (fiber %d)', id
            )
        end

        ::continue::
        local csw2 = utils.fiber_csw()
        assert(csw1 == csw2, 'Unexpected yield')
    end
end

------------------------------------------------------------------------

--- Check if syncrho spaces supported in current failover mode.
-- @function is_sync_spaces_supported
-- @local
-- @treturn boolean true / false
local function is_sync_spaces_supported()
    return vars.mode == 'raft'
    or vars.mode == 'disabled'
    or (vars.mode == 'stateful' and vars.enable_synchro_mode)
end

local function validate_manual_election_mode_config(topology_cfg, failover_cfg)
    if box.cfg.election_mode ~= 'manual' then
        return
    end

    if failover_cfg.mode ~= 'stateful' then
        log.error(
            'election_mode="manual" is supported only with stateful failover; ' ..
            'current failover mode is %q. ' ..
            'Re-enable stateful failover, then switch election_mode back to "off"' ..
            ' using failover.switch_to_off_election_mode().',
            tostring(failover_cfg.mode)
        )
    end

    local replicaset = topology_cfg.replicasets[vars.replicaset_uuid]
    if replicaset ~= nil and replicaset.all_rw then
        log.error(
            'Stateful failover with election_mode="manual" is not supported with ALL_RW replicasets'
        )
    end

    if box.cfg.election_fencing_mode ~= 'off' then
        log.error(
            'Stateful failover with election_mode="manual" should use election_fencing_mode="off"; got %s',
            tostring(box.cfg.election_fencing_mode)
        )
    end
end

--- Initialize the failover module.
-- @function cfg
-- @local
local function cfg(clusterwide_config, opts)
    checks('ClusterwideConfig', '?table')
    if opts == nil then
        opts = {}
    end

    local old_client = vars.client
    if vars.client then
        vars.client:drop_session()
        vars.client = nil
    end

    suppressing_cancel()
    if opts.enable_failover_suppressing then
        local opts = argparse.get_opts{
            failover_suppress_threshold = 'number',
            failover_suppress_timeout = 'number',
        }
        vars.suppress_threshold = opts.failover_suppress_threshold or math.huge
        vars.suppress_timeout = opts.failover_suppress_timeout or math.huge
        vars.suppress_fiber = fiber.new(check_suppressing_lock)
        vars.suppress_fiber:name('cartridge.suppress_failover')
    end

    vars.enable_synchro_mode = opts.enable_synchro_mode

    if opts.disable_raft_on_small_clusters ~= nil then
        vars.disable_raft_on_small_clusters = opts.disable_raft_on_small_clusters
    end

    fencing_cancel()
    leader_autoreturn.cancel()
    schedule_clear()
    assert(next(vars.schedule) == nil)

    if vars.failover_fiber ~= nil then
        if vars.failover_fiber:status() ~= 'dead' then
            vars.failover_fiber:cancel()
        end
        vars.failover_fiber = nil
    end

    vars.failover_err = nil

    local confapplier = require('cartridge.confapplier')
    vars.replicaset_uuid = confapplier.get_replicaset_uuid()
    vars.instance_uuid = confapplier.get_instance_uuid()
    vars.all_roles = require('cartridge.roles').get_all_roles()

    vars.clusterwide_config = clusterwide_config
    local topology_cfg = clusterwide_config:get_readonly('topology')
    local failover_cfg = topology.get_failover_params(topology_cfg)
    if box.cfg.election_mode == 'manual' then
        validate_manual_election_mode_config(topology_cfg, failover_cfg)
    end
    local first_appointments, first_revisions, bootstrap_allowed
    if failover_cfg.mode ~= 'stateful' then
        vars.cache.bootstrap_allowed = nil
    end
    vars.cache.observed_revision = nil

    -- disable raft if it was enabled
    if vars.mode == 'raft' and failover_cfg.mode ~= 'raft' then
        local err = raft_failover.disable()
        if err ~= nil then
            ApplyConfigError:new(
                'Unable to disable Raft failover: %q',
                err
            )
        end
    end

    if vars.mode == 'stateful' and failover_cfg.mode ~= 'stateful' and failover_cfg.mode ~= 'raft' then
        local err = synchro_demote()
        if err ~= nil then
            ApplyConfigError:new(
                'Unable to demote: %q',
                err
            )
        end
    end

    if failover_cfg.mode == 'disabled' then
        log.info('Failover disabled')
        vars.fencing_enabled = false
        vars.consistency_needed = false
        vars.promote_for_leader_required = false
        first_appointments = _get_appointments_disabled_mode(topology_cfg)

    elseif failover_cfg.mode == 'eventual' then
        log.info('Eventual failover enabled')
        vars.fencing_enabled = false
        vars.consistency_needed = false
        vars.promote_for_leader_required = false
        first_appointments = _get_appointments_eventual_mode(topology_cfg)

        vars.failover_fiber = fiber.new(failover_loop, {
            get_appointments = function()
                vars.membership_notification:wait()
                return _get_appointments_eventual_mode(topology_cfg)
            end,
        })
        vars.failover_fiber:name('cartridge.eventual-failover')

    elseif failover_cfg.mode == 'stateful' then
        local replicaset_uuid = vars.replicaset_uuid
        if topology_cfg.replicasets[replicaset_uuid].all_rw then
            -- Replicasets with all_rw flag imply that
            -- consistent switchover isn't necessary
            vars.consistency_needed = false
            vars.promote_for_leader_required = false
            local err = synchro_demote()
            if err ~= nil then
                ApplyConfigError:new(
                    'Unable to demote: %q',
                    err
                )
            end

        elseif #topology.get_leaders_order(topology_cfg, replicaset_uuid, nil) == 1 then
            -- Replicaset consists of a single server
            -- consistent switchover isn't necessary
            vars.consistency_needed = false
            vars.promote_for_leader_required = box.cfg.election_mode == 'manual'
            if not vars.promote_for_leader_required then
                local err = synchro_demote()
                if err ~= nil then
                    ApplyConfigError:new(
                        'Unable to demote: %q',
                        err
                    )
                end
            end
        else
            vars.consistency_needed = true
            vars.promote_for_leader_required = true
        end

        if failover_cfg.state_provider == 'tarantool' then
            local params = assert(failover_cfg.tarantool_params)
            vars.client = stateboard_client.new({
                uri = assert(params.uri),
                password = params.password,
                call_timeout = vars.options.NETBOX_CALL_TIMEOUT,
            })

            log.info(
                'Stateful failover enabled with stateboard at %s',
                params.uri
            )
        elseif failover_cfg.state_provider == 'etcd2' then
            local params = assert(failover_cfg.etcd2_params)
            vars.client = etcd2_client.new({
                endpoints = params.endpoints,
                prefix = params.prefix,
                username = params.username,
                password = params.password,
                lock_delay = params.lock_delay,
                request_timeout = vars.options.NETBOX_CALL_TIMEOUT,
            })

            log.info(
                'Stateful failover enabled with etcd-v2 at %s',
                table.concat(params.endpoints, ', ')
            )
        else
            return nil, ApplyConfigError:new(
                'Unknown failover state provider %q',
                failover_cfg.state_provider
            )
        end

        if old_client == nil or old_client.state_provider ~= vars.client.state_provider
        or not utils.deepcmp(old_client.cfg, vars.client.cfg) then
            vars.cache.is_vclockkeeper = false
            vars.cache.appointment_revision = nil
        end

        vars.fencing_enabled = failover_cfg.fencing_enabled
        vars.fencing_timeout = failover_cfg.fencing_timeout
        vars.fencing_pause = failover_cfg.fencing_pause

        -- WARNING: implicit yield
        vars.cookie_check_err = nil
        if vars.cache.is_leader and failover_cfg.check_cookie_hash ~= false
        and package.loaded['cartridge.service-registry'].get('failover-coordinator') ~= nil then
            local ok, err = vars.client:set_identification_string(cluster_cookie.get_cookie_hash())
            if not ok then
                vars.cookie_check_err = err
                log.error(err)
            end
        end

        -- WARNING: implicit yield
        local appointments, err, revisions = _get_appointments_stateful_mode(vars.client, 0)
        if appointments == nil then
            log.warn('Failed to get first appointments: %s', err)
            vars.failover_err = FailoverError:new(
                "Error fetching first appointments: %s", err.err
            )
            first_appointments = {}
        else
            first_appointments = appointments
            first_revisions = revisions
        end

        -- gh-2375: a new replicaset must bootstrap without a coordinator.
        bootstrap_allowed = apply_appointment_fallback(topology_cfg, first_appointments,
            first_revisions, opts.bootstrap_leader, appointments ~= nil)

        vars.failover_fiber = fiber.new(failover_loop, {
            get_appointments = function()
                return _get_appointments_stateful_mode(vars.client,
                    vars.options.LONGPOLL_TIMEOUT
                )
            end,
        })
        vars.failover_fiber:name('cartridge.stateful-failover')

        leader_autoreturn.cfg(failover_cfg, topology_cfg)

    elseif failover_cfg.mode == 'raft' then
        local ok, err = ApplyConfigError:pcall(raft_failover.check_version)
        if not ok then
            return nil, err
        end

        if topology_cfg.replicasets[vars.replicaset_uuid].all_rw then
            return nil, ApplyConfigError:new("Raft failover can't be enabled with ALL_RW replicasets")
        end
        vars.fencing_enabled = false
        vars.consistency_needed = false
        vars.promote_for_leader_required = false

        -- Raft failover can be enabled only on replicasets of 3 or more instances
        if vars.disable_raft_on_small_clusters
        and #topology.get_leaders_order(
            topology_cfg, vars.replicaset_uuid, nil, {only_electable = false, only_enabled = true}) < 3
        then
            log.warn('Not enough instances to enable Raft failover')
            raft_failover.disable()
        else
            local ok, err = ApplyConfigError:pcall(raft_failover.cfg)
            if not ok then
                return nil, err
            end
            log.info('Raft failover enabled')
        end

        first_appointments = raft_failover.get_appointments(topology_cfg)
        vars.failover_fiber = fiber.new(failover_loop, {
            get_appointments = function()
                vars.membership_notification:wait()
                return raft_failover.get_appointments(topology_cfg)
            end,
        })
        vars.failover_fiber:name('cartridge.raft-failover')
    else
        return nil, ApplyConfigError:new(
            'Unknown failover mode %q',
            failover_cfg.mode
        )
    end

    require("membership.options").SUSPECT_TIMEOUT_SECONDS =
        failover_cfg.failover_timeout

    accept_appointments(first_appointments, first_revisions)
    if bootstrap_allowed and vars.cache.active_leaders[vars.replicaset_uuid] == vars.instance_uuid then
        vars.cache.bootstrap_allowed = true
    end

    local active_leaders = vars.cache.active_leaders
    local ok, err = constitute_oneself(active_leaders, {
        timeout = vars.options.WAITLSN_TIMEOUT
    })
    if ok == nil then
        log.warn("Error reaching consistency: %s", err)
        if next(vars.schedule) == nil then
            local id = schedule_add()
            log.info(
                'Consistency not reached, another' ..
                ' attempt scheduled (fiber %d)', id
            )
        end
    end

    if vars.fencing_enabled
    and vars.cache.is_leader
    and vars.consistency_needed
    then
        fencing_start()
    end

    vars.mode = failover_cfg.mode
    local ready
    if ok == nil and vars.cache.is_rw and not box.cfg.read_only
    and not vars.activation_pending
    and active_leaders == vars.cache.active_leaders
    then
        -- Preserve the existing write setting while the provider is unavailable.
        ready = true
    else
        ready, err = apply_writability(active_leaders)
    end
    if ready == nil then
        return nil, ApplyConfigError:new(
            'Unable to promote: %q',
            err
        )
    end
    if ready == false and next(vars.schedule) == nil then
        schedule_add()
    end

    local sync_spaces_list = sync_spaces.spaces_list_str()
    if sync_spaces_list ~= '' and vars.cache.is_leader
    and not is_sync_spaces_supported() then
        log.warn(
            "Having sync spaces may cause failover errors. " ..
            "Consider to change failover type to stateful and enable synchro_mode or use " ..
            "raft failover mode. Sync spaces: " ..
            sync_spaces_list
        )
    end

    return true
end

--- Get map of replicaset leaders.
-- @function get_active_leaders
-- @local
-- @return {[replicaset_uuid] = instance_uuid,...}
local function get_active_leaders()
    return vars.cache.active_leaders
end

--- Check current instance leadership.
-- @function is_leader
-- @local
-- @treturn boolean true / false
local function is_leader()
    return vars.cache.is_leader and not is_activation_in_progress()
end

--- Check current instance writability.
-- @function is_rw
-- @local
-- @treturn boolean true / false
local function is_rw()
    return vars.cache.is_rw and not is_activation_in_progress()
end

--- Check if current instance has persisted his vclock.
-- @function is_vclockkeeper
-- @local
-- @treturn boolean true / false
local function is_vclockkeeper()
    return vars.cache.is_vclockkeeper
end

--- Check if failover paused on current instance.
-- @function is_paused
-- @local
-- @treturn boolean true / false
local function is_paused()
    return vars.failover_paused
end

--- Check if failover suppressed on current instance.
-- @function failover_suppressed
-- @local
-- @treturn boolean true / false
local function is_suppressed()
    return vars.failover_suppressed
end

--- Check if failover synchro mode enabled.
-- @function is_synchro_mode_enabled
-- @local
-- @treturn boolean true / false
local function is_synchro_mode_enabled()
    return vars.enable_synchro_mode
end

--- Check if current configuration implies consistent switchover.
-- @function consistency_needed
-- @local
-- @treturn boolean true / false
local function consistency_needed()
    return vars.consistency_needed
end

--- Get failover mode.
-- @function mode
-- @local
-- @treturn string
local function mode()
    return vars.mode
end

--- Get current stateful failover coordinator
-- @function get_coordinator
-- @treturn[1] table coordinator
-- @treturn[2] nil
-- @treturn[2] table Error description
local function get_coordinator()
    if vars.client == nil then
        return nil, StateProviderError:new("No state provider configured")
    end

    local session = vars.client.session
    if session == nil or not session:is_alive() then
        return nil, StateProviderError:new('State provider unavailable')
    end

    return session:get_coordinator()
end

local function get_error()
    if vars.failover_fiber ~= nil
    and vars.failover_fiber:status() == 'dead'
    then
        return FailoverError:new('Failover fiber is dead!')
    end

    return vars.failover_err
end

local function check_cookie_hash_error()
    return vars.cookie_check_err
end

--- Wait when promoted instances become vclockkeepers.
--
-- @function wait_consistency
-- @local
-- @tparam {[string]=string,...} replicaset_uuid to leader_uuid mapping
--
-- @treturn[1] boolean true
-- @treturn[2] nil
-- @treturn[2] table Error description
local function wait_consistency(leaders)
    local topology_cfg = vars.clusterwide_config:get_readonly('topology')
    assert(topology_cfg.servers)

    local uri_list = {}
    for _, instance_uuid in pairs(leaders) do
        assert(topology_cfg.servers[instance_uuid])
        table.insert(uri_list, topology_cfg.servers[instance_uuid].uri)
    end

    local timeout = vars.options.WAITLSN_TIMEOUT
    local _, err = pool.map_call(
        '_G.__cartridge_failover_wait_rw', {timeout},
        {
            uri_list = uri_list,
            timeout = timeout + vars.options.NETBOX_CALL_TIMEOUT,
        }
    )

    if err ~= nil then
        log.warn("Waiting consistent switchover didn't succeed: %s", err)
        local _, err = next(err.suberrors)
        return nil, err
    end

    return true
end

--- Set internal failover options.
--
-- Available options are: WAITLSN_PAUSE, WAITLSN_TIMEOUT, LONGPOLL_TIMEOUT, NETBOX_CALL_TIMEOUT
--
-- @function set_options
-- @local
-- @treturn[1] boolean true
-- @treturn[2] nil
-- @treturn[2] table Error description
local function set_options(opts)
    checks('table')
    for k, v in pairs(opts) do
        if vars.options[k] == nil then
            return nil, SetOptionsError:new(('Invalid option %s'):format(k))
        end
        if type(v) ~= "number" then
            return nil, SetOptionsError:new(('Invalid option %s value, expected number'):format(k))
        end
    end
    for k, v in pairs(opts) do
        vars.options[k] = v
    end
    return true
end

return {
    cfg = function(...)
        return with_activation_cleanup(cfg, ...)
    end,
    get_active_leaders = get_active_leaders,
    get_coordinator = get_coordinator,
    get_error = get_error,
    check_cookie_hash_error = check_cookie_hash_error,
    set_options = set_options,

    consistency_needed = consistency_needed,
    is_vclockkeeper = is_vclockkeeper,
    is_leader = is_leader,
    is_rw = is_rw,
    is_paused = is_paused,
    is_suppressed = is_suppressed,
    is_synchro_mode_enabled = is_synchro_mode_enabled,
    mode = mode,
    is_sync_spaces_supported = is_sync_spaces_supported,
    wait_consistency = wait_consistency,
    switch_to_manual_election_mode = manual_election_mode.switch_to_manual_election_mode,
    switch_to_off_election_mode = manual_election_mode.switch_to_off_election_mode,
}
