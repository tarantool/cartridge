local log = require('log')
local fio = require('fio')
local clock = require('clock')
local fiber = require('fiber')
local checks = require('checks')
local console = require('console')
local argparse = require('cartridge.argparse')

local LOCK_DELAY
local function get_lock_delay()
    return LOCK_DELAY
end

local notification = fiber.cond()
local lock = {
    coordinator = nil,
    session_id = 0,
    session_expiry = 0,
}

local function acquire_lock(lock_args)
    checks({
        uuid = 'string',
        uri = 'string',
    })

    if box.session.id() ~= lock.session_id
    and box.session.storage.lock_acquired then
        -- lock was stolen while the session was inactive
        return nil, 'The lock was stolen'
    end

    local now = clock.monotonic()

    if box.session.id() ~= lock.session_id
    and box.session.exists(lock.session_id)
    and now < lock.session_expiry then
        -- lock is in another session
        return false
    end

    lock.session_id = box.session.id()
    lock.session_expiry = now + LOCK_DELAY
    box.session.storage.lock_acquired = true

    if lock.coordinator == nil
    or lock.coordinator.uuid ~= lock_args.uuid
    or lock.coordinator.uri ~= lock_args.uri
    then
        lock.coordinator = lock_args
        box.space.coordinator_audit:insert(
            {nil, fiber.time(), lock_args.uuid, lock_args.uri}
        )
        log.info(
            'Long live the coordinator %q (%s)!',
            lock_args.uri, lock_args.uuid
        )
    end

    return true
end

local function owns_lock()
    return lock.session_id == box.session.id()
        and clock.monotonic() < lock.session_expiry
end

local function set_leaders_impl(leaders)
    checks('table')

    if not owns_lock() then
        return nil, 'You are not holding the lock'
    end

    for _, leader in ipairs(leaders) do
        if box.space.expelled_instance:get(leader[2]) ~= nil then
            return nil, 'Appointment changed'
        end
    end
    local ordinal = box.sequence.leader_audit:next()
    for _, leader in ipairs(leaders) do
        local replicaset_uuid, instance_uuid = unpack(leader)
        box.space.leader:replace({replicaset_uuid, instance_uuid, ordinal})
        box.space.leader_audit:insert({
            ordinal, fiber.time(), replicaset_uuid, instance_uuid
        })
    end
    box.on_commit(function()
        notification:broadcast()
        for _, leader in ipairs(leaders) do
            log.info('Replicaset %s: new leader %s', leader[1], leader[2])
        end
    end)

    return true
end

local function set_leaders(...)
    return box.atomic(set_leaders_impl, ...)
end

local function get_leaders()
    local ret = {}
    for _, v in box.space.leader:pairs() do
        if v.instance_uuid ~= nil then
            ret[v.replicaset_uuid] = v.instance_uuid
        end
    end

    return ret
end

local function longpoll(timeout, after_ordinal)
    checks('?number', '?number')
    if timeout == nil then
        timeout = 1
    end
    if after_ordinal == nil then
        after_ordinal = box.session.storage.ordinal
    end

    local latest_audit = box.space.leader_audit.index.ordinal:max()
    local latest_ordinal = latest_audit and latest_audit.ordinal or 0

    if after_ordinal == nil or after_ordinal < 0 then
        local ret = _G.get_leaders()
        ret.revisions = {}
        for _, leader in box.space.leader:pairs() do
            ret.revisions[leader.replicaset_uuid] = leader.ordinal or 0
        end
        ret.ordinal = latest_ordinal
        box.session.storage.ordinal = latest_ordinal
        return ret
    elseif after_ordinal > latest_ordinal then
        error('Invalid request (after_ordinal > latest_ordinal)', 0)
    elseif after_ordinal == latest_ordinal then
        notification:wait(timeout)
    -- elseif after_ordinal < latest_ordinal then
        -- respond immediately
    end

    local ret = {ordinal = after_ordinal, revisions = {}}
    -- get everything > after_ordinal
    for _, v in box.space.leader_audit:pairs({after_ordinal}, {iterator = 'GT'}) do
        ret[v.replicaset_uuid] = v.instance_uuid ~= nil and v.instance_uuid or nil
        ret.revisions[v.replicaset_uuid] = v.ordinal
        ret.ordinal = v.ordinal
        box.session.storage.ordinal = v.ordinal
    end
    return ret
end

local function get_coordinator()
    if lock ~= nil
    and box.session.exists(lock.session_id)
    and clock.monotonic() < lock.session_expiry then
        return lock.coordinator
    end
end

local function store_vclockkeeper(replicaset_uuid, instance_uuid, vclock)
    local audit = box.space.vclockkeeper_audit:insert({nil, fiber.time(),
        replicaset_uuid, instance_uuid, vclock
    })

    box.space.vclockkeeper:replace({replicaset_uuid, instance_uuid, audit.ordinal, vclock})

    box.on_commit(function()
        log.info('Replicaset %s: new vclockkeeper %s%s',
            replicaset_uuid, instance_uuid,
            vclock == nil and ' (forceful)' or ''
        )
    end)
end

local function force_appoint_leaders_impl(leaders)
    local ok, err = set_leaders_impl(leaders)
    if ok == nil then
        return nil, err
    end

    for _, leader in ipairs(leaders) do
        local replicaset_uuid, instance_uuid = unpack(leader)
        local keeper = box.space.vclockkeeper:get(replicaset_uuid)
        if keeper == nil or keeper.instance_uuid ~= instance_uuid then
            store_vclockkeeper(replicaset_uuid, instance_uuid)
        end
    end
    return true
end

local function force_appoint_leaders(...)
    return box.atomic(force_appoint_leaders_impl, ...)
end

local function clear_appointment(replicaset_uuid)
    local ordinal = box.sequence.leader_audit:next()
    box.space.leader:replace({replicaset_uuid, box.NULL, ordinal})
    box.space.leader_audit:insert({ordinal, fiber.time(), replicaset_uuid, box.NULL})
    box.on_commit(function()
        notification:broadcast()
        log.info('Replicaset %s: appointment removed', replicaset_uuid)
    end)
end

-- Commit expulsion markers and leaderless revisions together so a late
-- activation cannot recreate an obsolete appointment.
local function reconcile_appointments_impl(replicasets, expelled, leaderless)
    checks('table', 'table', '?table')
    if not owns_lock() then
        return nil, 'You are not holding the lock'
    end
    for instance_uuid in pairs(expelled) do
        if box.space.expelled_instance:get(instance_uuid) == nil then
            box.space.expelled_instance:insert({instance_uuid})
        end
    end
    local removed = {}
    for _, space in ipairs({box.space.leader, box.space.vclockkeeper}) do
        for _, tuple in space:pairs() do
            if not replicasets[tuple.replicaset_uuid] and expelled[tuple.instance_uuid] then
                removed[tuple.replicaset_uuid] = true
            end
        end
    end
    for replicaset_uuid in pairs(removed) do
        clear_appointment(replicaset_uuid)
        box.space.vclockkeeper:delete(replicaset_uuid)
    end
    for replicaset_uuid in pairs(leaderless or {}) do
        local leader = box.space.leader:get(replicaset_uuid)
        if leader == nil or leader.instance_uuid ~= nil then
            clear_appointment(replicaset_uuid)
        end
    end
    return true
end

local function reconcile_appointments(...)
    return box.atomic(reconcile_appointments_impl, ...)
end

local function get_vclockkeeper(replicaset_uuid)
    local vclockkeeper = box.space.vclockkeeper:get({replicaset_uuid})
    if vclockkeeper ~= nil then
        vclockkeeper = vclockkeeper:tomap({names_only = true})
    end
    return vclockkeeper
end

local function get_appointment(replicaset_uuid)
    checks('string')
    -- Both reads run in the same memtx TX thread without a yield.
    local leader = box.space.leader:get(replicaset_uuid)
    local keeper = get_vclockkeeper(replicaset_uuid)
    local instance_uuid = leader and leader.instance_uuid
    local candidate = instance_uuid or (keeper and keeper.instance_uuid)
    local expelled = candidate ~= nil and box.space.expelled_instance:get(candidate) ~= nil
    return {
        instance_uuid = instance_uuid,
        expelled = expelled or nil,
        revision = leader and (leader.ordinal or 0),
        vclockkeeper = keeper,
        keeper_revision = keeper and keeper.ordinal or 0,
    }
end

local function activate_impl(replicaset_uuid, instance_uuid, revision, keeper_revision, vclock)
    checks('string', 'string', '?number', 'number', 'table')
    if box.space.expelled_instance:get(instance_uuid) ~= nil then
        return nil, 'Appointment changed'
    end
    local leader = box.space.leader:get(replicaset_uuid)
    local keeper = box.space.vclockkeeper:get(replicaset_uuid)
    if revision == nil then
        if leader ~= nil then
            return nil, 'Appointment changed'
        end
        if keeper ~= nil and keeper.instance_uuid ~= instance_uuid then
            return nil, 'Vclockkeeper changed between calls'
        end
    elseif leader == nil or leader.instance_uuid ~= instance_uuid or (leader.ordinal or 0) ~= revision then
        return nil, 'Appointment changed'
    end
    if keeper_revision ~= (keeper and keeper.ordinal or 0) then
        return nil, 'Vclockkeeper changed between calls'
    end

    store_vclockkeeper(replicaset_uuid, instance_uuid, vclock)
    return true
end

local function activate(...)
    return box.atomic(activate_impl, ...)
end

local function set_identification_string(new, prev)
    local id_str = box.space.identification_string:get('identification_string')
    if id_str == nil then
        return box.space.identification_string:insert({'identification_string', new})
    elseif id_str.id_value == new then
        return id_str
    elseif id_str.id_value == prev then
        return box.space.identification_string:replace({'identification_string', new})
    else
        error("Someone else already uses this stateboard", 0)
    end
end

local function cfg()
    local opts, err = argparse.get_opts({
        listen = 'string',
        workdir = 'string',
        password = 'string',
        lock_delay = 'number',
        console_sock = 'string'
    })

    if err ~= nil then
        error('Configuration error: ' .. tostring(err), 0)
    end

    LOCK_DELAY = opts.lock_delay or 10
    if LOCK_DELAY == nil then
        error("Invalid TARANTOOL_LOCK_DELAY value", 0)
    end

    if opts.workdir == nil then
        error('"workdir" must be specified', 0)
    end

    local ok, err = fio.mktree(opts.workdir)
    if not ok then
        error(err, 0)
    end

    local box_opts, err = argparse.get_box_opts()
    if err ~= nil then
        error('Box configuration error: ' .. tostring(err), 0)
    end

    -- listen will be enabled when all spaces are set up
    box_opts.listen = nil
    box_opts.work_dir = opts.workdir

    box.cfg(box_opts)

    if opts.console_sock ~= nil then
        local sock = console.listen('unix/:' .. opts.console_sock)
        local unix_port = sock:name().port
        if #unix_port < #opts.console_sock then
            sock:close()
            fio.unlink(unix_port)
            error('Too long console_sock exceeds UNIX_PATH_MAX limit')
        end
    end

    ------------------------------------------------------------------------

    rawset(_G, 'get_lock_delay', get_lock_delay)
    rawset(_G, 'acquire_lock', acquire_lock)
    rawset(_G, 'set_leaders', set_leaders)
    rawset(_G, 'force_appoint_leaders', force_appoint_leaders)
    rawset(_G, 'activate', activate)
    rawset(_G, 'get_appointment', get_appointment)
    rawset(_G, 'get_leaders', get_leaders)
    rawset(_G, 'longpoll', longpoll)
    rawset(_G, 'get_coordinator', get_coordinator)
    rawset(_G, 'get_vclockkeeper', get_vclockkeeper)
    rawset(_G, 'reconcile_appointments', reconcile_appointments)
    rawset(_G, 'set_identification_string', set_identification_string)

    ------------------------------------------------------------------------
    box.schema.user.create('client', { if_not_exists = true })
    box.schema.user.passwd('client', opts.password)

    ------------------------------------------------------------------------
    box.schema.func.create('get_coordinator', { if_not_exists = true })
    box.schema.func.create('get_lock_delay', { if_not_exists = true })
    box.schema.func.create('acquire_lock', { if_not_exists = true })
    box.schema.func.create('set_leaders', { if_not_exists = true })
    box.schema.func.create('force_appoint_leaders', { if_not_exists = true })
    box.schema.func.create('activate', { if_not_exists = true })
    box.schema.func.create('get_appointment', { if_not_exists = true })
    box.schema.func.create('get_leaders', { if_not_exists = true })
    box.schema.func.create('longpoll', { if_not_exists = true })
    box.schema.func.drop('set_vclockkeeper', { if_exists = true })
    box.schema.func.create('get_vclockkeeper', { if_not_exists = true })
    box.schema.func.drop('delete_replicasets', { if_exists = true })
    box.schema.func.create('reconcile_appointments', { if_not_exists = true })
    box.schema.func.create('set_identification_string', { if_not_exists = true })

    ------------------------------------------------------------------------
    box.schema.sequence.create('coordinator_audit', {
        if_not_exists = true
    })
    box.schema.space.create('coordinator_audit', {
        format = {
            { name = 'ordinal', type = 'unsigned', is_nullable = false },
            { name = 'time', type = 'number', is_nullable = false },
            { name = 'uuid', type = 'string', is_nullable = false },
            { name = 'uri', type = 'string', is_nullable = false },
        },
        if_not_exists = true,
    })

    box.space.coordinator_audit:create_index('ordinal', {
        unique = true,
        type = 'TREE',
        parts = { { field = 'ordinal', type = 'unsigned' } },
        sequence = 'coordinator_audit',
        if_not_exists = true,
    })

    ------------------------------------------------------------------------
    box.schema.sequence.create('leader_audit', {
        if_not_exists = true
    })
    box.schema.space.create('leader_audit', {if_not_exists = true})
    box.space.leader_audit:format({
        { name = 'ordinal', type = 'unsigned', is_nullable = false },
        { name = 'time', type = 'number', is_nullable = false },
        { name = 'replicaset_uuid', type = 'string', is_nullable = false },
        { name = 'instance_uuid', type = 'string', is_nullable = true },
    })

    box.space.leader_audit:create_index('ordinal', {
        unique = true,
        type = 'TREE',
        parts = {
            { field = 'ordinal', type = 'unsigned' },
            { field = 'replicaset_uuid', type = 'string' },
        },
        if_not_exists = true,
    })

    ------------------------------------------------------------------------
    box.schema.space.create('leader', {if_not_exists = true})
    box.space.leader:format({
        { name = 'replicaset_uuid', type = 'string', is_nullable = false },
        { name = 'instance_uuid', type = 'string', is_nullable = true },
        { name = 'ordinal', type = 'unsigned', is_nullable = true },
    })

    box.space.leader:create_index('replicaset_uuid', {
        unique = true,
        type = 'TREE',
        parts = { { field = 'replicaset_uuid', type = 'string' } },
        if_not_exists = true,
    })

    ------------------------------------------------------------------------
    box.schema.sequence.create('vclockkeeper_audit', {
        if_not_exists = true
    })
    box.schema.space.create('vclockkeeper_audit', {
        format = {
            { name = 'ordinal', type = 'unsigned', is_nullable = false },
            { name = 'time', type = 'number', is_nullable = false },
            { name = 'replicaset_uuid', type = 'string', is_nullable = false },
            { name = 'instance_uuid', type = 'string', is_nullable = false },
            { name = 'vclock', type = 'any', is_nullable = true },
        },
        if_not_exists = true,
    })

    box.space.vclockkeeper_audit:create_index('ordinal', {
        unique = true,
        type = 'TREE',
        parts = { { field = 'ordinal', type = 'unsigned' } },
        sequence = 'vclockkeeper_audit',
        if_not_exists = true,
    })

    ------------------------------------------------------------------------
    box.schema.space.create('vclockkeeper', {
        format = {
            { name = 'replicaset_uuid', type = 'string', is_nullable = false },
            { name = 'instance_uuid', type = 'string', is_nullable = false },
            { name = 'ordinal', type = 'unsigned', is_nullable = false },
            { name = 'vclock', type = 'any', is_nullable = true },
        },
        if_not_exists = true,
    })

    box.space.vclockkeeper:create_index('replicaset_uuid', {
        unique = true,
        type = 'TREE',
        parts = { { field = 'replicaset_uuid', type = 'string' } },
        if_not_exists = true,
    })

    ------------------------------------------------------------------------
    box.schema.space.create('expelled_instance', {
        format = {{name = 'instance_uuid', type = 'string'}},
        if_not_exists = true,
    })
    box.space.expelled_instance:create_index('instance_uuid', {
        parts = {{field = 'instance_uuid', type = 'string'}},
        if_not_exists = true,
    })

    ------------------------------------------------------------------------
    box.schema.space.create('identification_string', {
        format = {
            { name = 'id_name', type = 'string', is_nullable = false },
            { name = 'id_value', type = 'string', is_nullable = false },
        },
        if_not_exists = true,
    })

    box.space.identification_string:create_index('identification_string', {
        unique = true,
        type = 'TREE',
        parts = { { field = 'id_name', type = 'string' } },
        if_not_exists = true,
    })

    ------------------------------------------------------------------------

    box.schema.user.grant('client', 'read,write', 'space', 'coordinator_audit', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'space', 'leader_audit', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'space', 'leader', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'space', 'expelled_instance', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'space', 'vclockkeeper', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'space', 'vclockkeeper_audit', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'space', 'identification_string', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'sequence', 'coordinator_audit', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'sequence', 'leader_audit', { if_not_exists = true })
    box.schema.user.grant('client', 'read,write', 'sequence', 'vclockkeeper_audit', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'get_coordinator', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'get_lock_delay', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'acquire_lock', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'set_leaders', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'force_appoint_leaders', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'activate', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'get_appointment', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'get_leaders', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'get_vclockkeeper', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'longpoll', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'reconcile_appointments', { if_not_exists = true })
    box.schema.user.grant('client', 'execute', 'function', 'set_identification_string', { if_not_exists = true })

    -- Enable listen port only after all spaces are set up
    box.cfg({ listen = opts.listen })

    -- Emulate support for NOTIFY_SOCKET in old tarantool.
    -- NOTIFY_SOCKET is fully supported in >= 2.2.2
    local tnt_version = string.split(_TARANTOOL, '.')
    local tnt_major = tonumber(tnt_version[1])
    local tnt_minor = tonumber(tnt_version[2])
    local tnt_patch = tonumber(tnt_version[3]:split('-')[1])
    if (tnt_major < 2) or (tnt_major == 2 and tnt_minor < 2) or
            (tnt_major == 2 and tnt_minor == 2 and tnt_patch < 2) then
        local notify_socket = os.getenv('NOTIFY_SOCKET')
        if notify_socket then
            local socket = require('socket')
            local sock = assert(socket('AF_UNIX', 'SOCK_DGRAM', 0), 'Can not create socket')
            sock:sendto('unix/', notify_socket, 'READY=1')
        end
    end
end

return {
    cfg = cfg,
}
