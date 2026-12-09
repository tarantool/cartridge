local checks = require('checks')
local errors = require('errors')
local fiber = require('fiber')
local fio = require('fio')
local json = require('json')
local log = require('log')

local ClientError = errors.new_class('ClientError')
local SessionError = errors.new_class('SessionError')

local function is_alive(session)
    return not session.closed
end

local function is_locked(session)
    return session.lock_revision ~= nil
end

local function call_driver(session, method, ...)
    local response, err = SessionError:pcall(session.connection[method], session.connection, ...)
    if err ~= nil and not errors.is_error_object(err) then
        -- errors:pcall preserves the SDK's error objects as-is.
        local cause = err
        err = SessionError:new('%s', cause)
        if session.etcd_errors.ack(cause) then
            err.etcd_code = cause.code
        end
    end
    return response, err
end

local function request(session, method, ...)
    if not session:is_alive() then
        return nil, SessionError:new('Session is dropped')
    end
    local response, err = call_driver(session, method, ...)
    if not session:is_alive() then
        return nil, SessionError:new('Session is dropped')
    end
    return response, err
end

local function get_key(session, key)
    local response, err = request(session, 'range', key)
    if response == nil then
        return nil, err
    end
    return response.kvs[1]
end

local function revoke_lease(session)
    local id = session.lease_id
    session.lease_id = nil
    if id ~= nil then
        local _, err = call_driver(session, 'leaserevoke', id)
        if err ~= nil and err.etcd_code ~= session.etcd_errors.NOT_FOUND then
            -- The lease still expires when its TTL elapses.
            log.warn('Failed to revoke etcd lease %s: %s', tostring(id), err)
        end
    end
end

local function drop(session)
    if session:is_alive() then
        session.closed = true
        session.lock_revision = nil
        revoke_lease(session)
        local _, err = call_driver(session, 'close', 0)
        if err ~= nil then
            log.warn('Failed to close etcd connection: %s', err)
        end
    end
    return true
end

local function lock_stolen(session)
    session:drop()
    return nil, SessionError:new('The lock was stolen')
end

local function renew_lock(session)
    local lease, err = request(session, 'leasekeepalive', session.lease_id)
    if err ~= nil then
        if err.etcd_code == session.etcd_errors.NOT_FOUND
        or err.etcd_code == session.etcd_errors.FAILED_PRECONDITION
        then
            return lock_stolen(session)
        end
        session:drop()
        return nil, err
    end
    if lease == nil or lease.TTL <= 0 then
        return lock_stolen(session)
    end
    local lock, err = get_key(session, session.lock_key)
    if err ~= nil then
        session:drop()
        return nil, err
    end
    if lock == nil or lock.mod_revision ~= session.lock_revision then
        return lock_stolen(session)
    end
    return true
end

local function acquire_lock(session, lock_args)
    checks('etcd3_session', {uuid = 'string', uri = 'string'})

    if not session:is_alive() then
        return nil, SessionError:new('Session is dead')
    end
    if session:is_locked() then
        return renew_lock(session)
    end

    local lease, err = request(session, 'leasegrant', session.lock_delay)
    if lease == nil then
        return nil, err
    end
    session.lease_id = lease.ID

    local txn = session.txn.new()
    txn:cmp(session.lock_key, session.txn.EQUAL, {version = 0})
    txn:put_on_success(session.lock_key, json.encode(lock_args), {lease = lease.ID})
    txn:range_on_success(session.leaders_key)
    local response, err = request(session, 'txn', txn)
    if response == nil then
        session:drop()
        return nil, err
    end
    if not response.succeeded then
        revoke_lease(session)
        return false
    end

    local kv = response.responses[2].response_range.kvs[1]
    local leaders, err = SessionError:pcall(json.decode, kv and kv.value or '{}')
    if leaders == nil then
        session:drop()
        return nil, err
    end
    session.leaders = leaders
    session.leaders_revision = kv and kv.mod_revision or 0
    session.lock_revision = response.header.revision
    return true
end

local function get_lock_delay(session)
    return session.lock_delay
end

local function guard_lock(session, txn)
    txn:cmp(session.lock_key, session.txn.EQUAL, {mod_revision = session.lock_revision})
    txn:range_on_failure(session.lock_key)
end

local function check_lock(session, response)
    local lock = response.responses[1].response_range.kvs[1]
    return lock ~= nil and lock.mod_revision == session.lock_revision
end

local function keeper_key(session, replicaset_uuid)
    return fio.pathjoin(session.prefix, 'vclockkeeper', replicaset_uuid)
end

local function write_leaders(session, updates, replicasets)
    if not session:is_locked() then
        return nil, SessionError:new('You are not holding the lock')
    end
    local leaders = {}
    for _, entry in ipairs(updates) do
        local replicaset_uuid, leader_uuid = unpack(entry)
        if leaders[replicaset_uuid] ~= nil then
            return nil, SessionError:new('Duplicate key in updates')
        end
        leaders[replicaset_uuid] = leader_uuid
    end
    for replicaset_uuid, leader_uuid in pairs(session.leaders) do
        if leaders[replicaset_uuid] == nil then
            leaders[replicaset_uuid] = leader_uuid
        end
    end
    for _, replicaset_uuid in ipairs(replicasets) do
        leaders[replicaset_uuid] = nil
    end

    local txn = session.txn.new()
    guard_lock(session, txn)
    txn:cmp(session.leaders_key, session.txn.EQUAL, {mod_revision = session.leaders_revision})
    txn:put_on_success(session.leaders_key, json.encode(leaders))
    for _, replicaset_uuid in ipairs(replicasets) do
        txn:deleterange_on_success(keeper_key(session, replicaset_uuid))
    end

    local response, err = request(session, 'txn', txn)
    if response == nil then
        return nil, err
    end
    if not response.succeeded then
        if not check_lock(session, response) then
            return lock_stolen(session)
        end
        return nil, SessionError:new('Leaders changed between calls')
    end
    session.leaders = leaders
    session.leaders_revision = response.header.revision
    return true
end

local function update_leaders(session, updates, replicasets)
    session.leaders_mutex:put(true)
    local ok, err = SessionError:pcall(write_leaders, session, updates, replicasets)
    session.leaders_mutex:get()
    return ok, err
end

local function set_leaders(session, updates)
    checks('etcd3_session', 'table')
    return update_leaders(session, updates, {})
end

local function delete_replicasets(session, replicasets)
    checks('etcd3_session', 'table')
    return update_leaders(session, {}, replicasets)
end

local function get_leaders(session)
    if session:is_locked() then
        return session.leaders
    end
    local kv, err = get_key(session, session.leaders_key)
    if err ~= nil then
        return nil, err
    end
    return SessionError:pcall(json.decode, kv and kv.value or '{}')
end

local function get_coordinator(session)
    if not session:is_alive() then
        return nil
    end
    local lock, err = get_key(session, session.lock_key)
    if lock == nil then
        return nil, err
    end
    return SessionError:pcall(json.decode, lock.value)
end

local function get_vclockkeeper(session, replicaset_uuid)
    checks('etcd3_session', 'string')

    local kv, err = get_key(session, keeper_key(session, replicaset_uuid))
    if kv == nil then
        return nil, err, 0
    end
    local keeper, err = SessionError:pcall(json.decode, kv.value)
    if keeper == nil then
        return nil, err
    end
    keeper.replicaset_uuid = replicaset_uuid
    return keeper, nil, kv.mod_revision
end

local function set_vclockkeeper(session, replicaset_uuid, instance_uuid, vclock, skip_error_on_change, revision)
    checks('etcd3_session', 'string', 'string', '?table', '?boolean', '?number|cdata')

    if revision == nil then
        local keeper, err, current_revision = get_vclockkeeper(session, replicaset_uuid)
        if err ~= nil then
            return nil, err
        end
        if keeper ~= nil and keeper.instance_uuid == instance_uuid and vclock == nil then
            return true
        end
        revision = current_revision
    end

    local key = keeper_key(session, replicaset_uuid)
    local locked = session:is_locked()
    local txn = session.txn.new()
    if locked then
        guard_lock(session, txn)
    end
    txn:cmp(key, session.txn.EQUAL, {mod_revision = revision})
    txn:put_on_success(key, json.encode({
        instance_uuid = instance_uuid,
        vclock = vclock and setmetatable(table.copy(vclock), {_serialize = 'sequence'}),
    }))

    local response, err = request(session, 'txn', txn)
    if response == nil then
        return nil, err
    end
    if response.succeeded then
        return true
    end
    if locked and not check_lock(session, response) then
        return lock_stolen(session)
    end

    local err = SessionError:new('Vclockkeeper changed between calls')
    err.vclockkeeper_changed = true
    if skip_error_on_change then
        log.error('%s', err)
        return true
    end
    return nil, err
end

local session_mt = {
    __type = 'etcd3_session',
    __index = {
        is_alive = is_alive,
        is_locked = is_locked,
        get_lock_delay = get_lock_delay,
        acquire_lock = acquire_lock,
        set_leaders = set_leaders,
        delete_replicasets = delete_replicasets,
        get_leaders = get_leaders,
        get_coordinator = get_coordinator,
        get_vclockkeeper = get_vclockkeeper,
        set_vclockkeeper = set_vclockkeeper,
        drop = drop,
    },
}

local function get_session(client)
    if client.session ~= nil and client.session:is_alive() then
        return client.session
    end

    local cfg = client.cfg
    local opts = {
        endpoints = cfg.endpoints,
        http_client = {request = {
            timeout = cfg.request_timeout,
            -- Disable HTTP keep-alive to avoid stalling etcd watch creation.
            headers = {Connection = 'close', Expect = '', ['Content-Type'] = 'application/json'},
        }},
        watchers = {reconnect_timeout = 0, reconnect_max_attempts = 1},
    }
    if cfg.username ~= '' then
        opts.name = cfg.username
        opts.password = cfg.password
    end
    local connection, err = ClientError:pcall(client.driver.new, opts)
    if connection == nil then
        return nil, err
    end
    local prefix = fio.pathjoin('/', cfg.prefix)
    client.session = setmetatable({
        connection = connection,
        prefix = prefix,
        lock_delay = cfg.lock_delay,
        request_timeout = cfg.request_timeout,
        lock_key = fio.pathjoin(prefix, 'lock'),
        leaders_key = fio.pathjoin(prefix, 'leaders'),
        leaders_mutex = fiber.channel(1),
        txn = client.txn,
        etcd_errors = client.etcd_errors,
    }, session_mt)
    return client.session
end

local function drop_session(client)
    local session = client.session
    client.session = nil
    if session ~= nil then
        session:drop()
    end
end

local function read_appointments(session)
    local response, err = request(session, 'range', session.leaders_key)
    if response == nil then
        return nil, err
    end
    local kv = response.kvs[1]
    session.watch_revision = response.header.revision + 1
    return ClientError:pcall(json.decode, kv and kv.value or '{}')
end

local function create_watch(session)
    local result = fiber.channel(1)
    local worker = fiber.new(function()
        local response, err = request(session, 'watchcreate', session.leaders_key, {
            start_revision = session.watch_revision,
        })
        result:put({response = response, err = err}, 0)
    end)
    local reply, err = ClientError:pcall(result.get, result, session.request_timeout)
    if reply == nil then
        if worker:status() ~= 'dead' then
            worker:cancel()
        end
        return nil, err or ClientError:new('Timed out creating etcd watch')
    end
    return reply.response, reply.err
end

local function wait_appointments(session, timeout)
    if session.watch_revision == nil then
        return read_appointments(session)
    end
    if session.watch_id == nil then
        local watcher, err = create_watch(session)
        if watcher == nil then
            return nil, err
        end
        session.watch_id = watcher.watch_id
    end

    local response, err = request(session, 'watchwait', session.watch_id, timeout)
    if err ~= nil then
        return nil, err
    end
    if response == nil then
        return {}
    end
    if response.compact_revision ~= 0 then
        session.watch_id = nil
        session.watch_revision = nil
        return read_appointments(session)
    end
    if response.canceled then
        return nil, ClientError:new('Watch canceled: %s', response.cancel_reason)
    end
    local event = response.events[#response.events]
    if event == nil or event.type == 'DELETE' then
        return {}
    end
    return ClientError:pcall(json.decode, event.kv.value)
end

-- Keep the state providers' longpoll interface over a persistent etcd watch.
local function longpoll(client, timeout)
    checks('etcd3_client', 'number')

    local retry_at = fiber.clock() + math.min(timeout, client.cfg.request_timeout)
    local session, err = client:get_session()
    if session ~= nil then
        local appointments
        appointments, err = wait_appointments(session, timeout)
        if appointments ~= nil then
            return appointments
        end
        session:drop()
    end
    if timeout > 0 then
        fiber.sleep(math.max(0, retry_at - fiber.clock()))
    end
    return nil, err
end

local function check_quorum(client)
    local session, err = client:get_session()
    if session == nil then
        return false, err
    end
    local response, err = request(session, 'range', session.lock_key)
    return response ~= nil, err
end

local function set_identification_string(client, new, prev)
    checks('etcd3_client', 'string', '?string')

    local session, err = client:get_session()
    if session == nil then
        return nil, err
    end
    local key = fio.pathjoin(session.prefix, 'identification_str')
    local txn = session.txn.new()
    txn:cmp(key, session.txn.EQUAL, prev == nil and {version = 0} or {value = prev})
    txn:put_on_success(key, new)
    txn:range_on_failure(key)
    local response, err = request(session, 'txn', txn)
    if response == nil then
        return nil, err
    end
    if response.succeeded then
        return true
    end
    if prev ~= nil then
        return nil, SessionError:new('Identification string changed between calls')
    end
    local kv = response.responses[1].response_range.kvs[1]
    if kv ~= nil and kv.value == new then
        return true
    end
    return nil, SessionError:new('Prefix %s already used by another Cartridge cluster', client.cfg.prefix)
end

local client_mt = {
    __type = 'etcd3_client',
    __index = {
        get_session = get_session,
        drop_session = drop_session,
        longpoll = longpoll,
        check_quorum = check_quorum,
        set_identification_string = set_identification_string,
    },
}

local function is_available()
    local ok, driver = pcall(require, 'etcd-client')
    if not ok then
        return false, driver
    end
    return true
end

local function new(cfg)
    checks({
        prefix = 'string',
        lock_delay = 'number',
        endpoints = 'table',
        username = 'string',
        password = 'string',
        request_timeout = 'number',
    })

    local ok, driver = pcall(require, 'etcd-client')
    if not ok then
        return nil, ClientError:new('etcd3 requires the etcd-client rock: %s', driver)
    end
    local txn, err = ClientError:pcall(require, 'etcd-client.txn')
    if txn == nil then
        return nil, err
    end
    local etcd_errors, err = ClientError:pcall(require, 'etcd-client.error.etcd')
    if etcd_errors == nil then
        return nil, err
    end
    return setmetatable({
        state_provider = 'etcd3',
        cfg = table.deepcopy(cfg),
        driver = driver,
        txn = txn,
        etcd_errors = etcd_errors,
    }, client_mt)
end

return {
    new = new,
    is_available = is_available,
}
