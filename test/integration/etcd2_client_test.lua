local t = require('luatest')
local g = t.group()

local fio = require('fio')
local uuid = require('uuid')
local json = require('json')
local fiber = require('fiber')
local etcd2 = require('cartridge.etcd2')
local httpc = require('http.client')
local digest = require('digest')
local etcd2_client = require('cartridge.etcd2-client')

local helpers = require('test.helper')

local URI = 'http://127.0.0.1:14001'

local function create_client(username, password)
    return etcd2_client.new({
        prefix = 'etcd2_client_test',
        lock_delay = g.lock_delay,
        endpoints = {URI},
        username = username or '',
        password = password or '',
        request_timeout = 1,
    })
end

g.before_each(function()
    local etcd_path = os.getenv('ETCD_PATH')
    t.skip_if(etcd_path == nil, 'etcd missing')

    -- Etcd has a specific feature: upon restart it preallocates
    -- WAL file with 64MB size, and it can't be configured.
    -- See https://github.com/etcd-io/etcd/issues/9422
    --
    -- Our Gitlab CI uses tmpfs at `/dev/shm` as TMPDIR.
    -- It's size is also limited, in our case the same 64MB.
    -- As a result, restarting etcd fails with an error:
    -- C | etcdserver: open wal error: no space left on device
    --
    -- As a workaround we start etcd with workdir in `/tmp` and
    -- ignore TMPDIR setting
    g.datadir = fio.tempdir('/tmp')

    g.etcd_a = helpers.Etcd:new({
        name = 'a',
        workdir = g.datadir .. '/a',
        etcd_path = etcd_path,
        peer_url = 'http://127.0.0.1:17001',
        client_url = URI,
        env = {
            ETCD_INITIAL_ADVERTISE_PEER_URLS = 'http://127.0.0.1:17001',
            ETCD_INITIAL_CLUSTER = 'a=http://127.0.0.1:17001',
        }
    })
    g.etcd_a:start()

    local resp = httpc.post(URI ..'/v2/members',
        json.encode({peerURLs = {'http://127.0.0.1:17002'}}),
        {headers = {['Content-Type'] = 'application/json'}}
    )
    t.assert(resp.status == 201, resp.body)

    g.etcd_b = helpers.Etcd:new({
        name = 'b',
        workdir = g.datadir .. '/b',
        etcd_path = etcd_path,
        peer_url = 'http://127.0.0.1:17002',
        client_url = 'http://127.0.0.1:14002',
        env = {
            ETCD_INITIAL_ADVERTISE_PEER_URLS = 'http://127.0.0.1:17002',
            ETCD_INITIAL_CLUSTER_STATE = 'existing',
            ETCD_INITIAL_CLUSTER =
                'a=http://127.0.0.1:17001,' ..
                'b=http://127.0.0.1:17002',
        }
    })
    g.etcd_b:start()

    g.lock_delay = 40
end)

g.after_each(function()
    g.etcd_a:stop()
    g.etcd_b:stop()
    fio.rmtree(g.datadir)
end)

function g.test_locks()
    local c1 = create_client():get_session()
    local c2 = create_client():get_session()
    local kid = uuid.str()

    t.assert_equals(
        c1:acquire_lock({uuid = kid, uri ='localhost:9'}),
        true
    )
    t.assert_equals(
        c1:get_coordinator(),
        {uuid = kid, uri = 'localhost:9'}
    )

    t.assert_equals(
        c2:acquire_lock({uuid = uuid.str(), uri = 'localhost:11'}),
        false
    )

    local ok, err = c2:set_leaders({{'A', 'a1'}})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'SessionError',
        err = 'You are not holding the lock'
    })

    t.assert_equals(
        c2:get_coordinator(),
        {uuid = kid, uri = 'localhost:9'}
    )

    t.assert(c1:drop(), true)

    local kid = uuid.str()
    helpers.retrying({}, function()
        t.assert_equals({c2:get_coordinator()}, {nil})
    end)

    t.assert_equals(
        c2:acquire_lock({uuid = kid, uri = 'localhost:11'}),
        true
    )
    t.assert_equals(
        c2:get_coordinator(),
        {uuid = kid, uri = 'localhost:11'}
    )
end

function g.test_appointments()
    local c = create_client():get_session()
    local kid = uuid.str()
    t.assert_equals(
        c:acquire_lock({uuid = kid, uri = 'localhost:9'}),
        true
    )

    t.assert_equals(
        c:set_leaders({{'A', 'a1'}, {'B', 'b1'}}),
        true
    )

    t.assert_equals(
        c:get_leaders(),
        {A = 'a1', B = 'b1'}
    )

    local appointment = t.assert(c:get_appointment('A'))
    t.assert(c:activate('A', 'a1', appointment, {10}))
    t.assert(c:set_leaders({{'A', 'a2'}}))
    local appointment = c:get_appointment('A')

    local ok, err = c:set_leaders({{'A', 'a2'}, {'A', 'a3'}}, {force = true})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'SessionError',
        err = 'Duplicate key in updates'
    })
    t.assert_equals(c:get_appointment('A'), appointment)

    t.assert(c:set_leaders({{'A', 'a2'}}, {force = true}))
    t.assert_equals(c:get_vclockkeeper('A'), {
        replicaset_uuid = 'A',
        instance_uuid = 'a2',
    })

    local peer = create_client():get_session()
    local appointment = t.assert(peer:get_appointment('B'))
    local request = c.connection.request
    c.connection.request = function(self, method, key, ...)
        if method == 'PUT' and key == '/v1/leaders' then
            self.request = request
            t.assert(peer:activate('B', 'b1', appointment, {20}))
        end
        return request(self, method, key, ...)
    end

    t.assert(c:set_leaders({{'A', 'a1'}}, {force = true}))
    t.assert_equals(c:get_leaders(), {A = 'a1', B = 'b1'})
    t.assert_equals(c:get_vclockkeeper('B').vclock, {20})
end

function g.test_longpolling()
    local c1 = create_client():get_session()
    local kid = uuid.str()
    t.assert_equals(
        c1:acquire_lock({uuid = kid, uri = 'localhost:9'}),
        true
    )
    c1:set_leaders({{'A', 'a1'}, {'B', 'b1'}})

    local client = create_client()
    local function async_longpoll()
        local chan = fiber.channel(1)
        fiber.new(function()
            local ret, err = client:longpoll(0.2)
            chan:put({ret, err})
        end)
        return chan
    end

    t.assert_equals(client:longpoll(0.5), {A = 'a1', B = 'b1'})

    local chan = async_longpoll()
    t.assert(c1:set_leaders({{'A', 'a2'}}), true)
    t.assert_equals(chan:get(0.2), {{A = 'a2', B = 'b1'}})

    local chan = async_longpoll()
    -- there is no data in channel
    t.assert_equals(chan:get(0.1), nil)

    -- data recieved
    t.assert_equals(chan:get(0.2), {{}})
end

function g.test_event_cleared()
    local httpc = httpc.new({max_connections = 100})
    local function set_leader(instance_uuid, revision)
        local state = {
            version = 1,
            replicasets = {A = {instance_uuid = instance_uuid, revision = revision}},
        }
        local resp = httpc:put(
            URI .. '/v2/keys/etcd2_client_test/v1/leaders',
            'value=' .. json.encode(state)
        )
        t.assert_covers(resp, {reason = "Ok"})
    end

    local client1 = create_client()
    local client2 = create_client()

    set_leader('a1', 1)
    t.assert_equals(client1:longpoll(0.2), {A = 'a1'})
    t.assert_equals(client2:longpoll(0.2), {A = 'a1'})

    -- Cause the error "The event in requested index is outdated and
    -- cleared" by inserting 1000 values. The number 1000 is hardcoded
    -- in the etcd source code:
    -- https://github.com/etcd-io/etcd/blob/master/server/etcdserver/api/v2store/store.go#L101
    -- See also: https://github.com/etcd-io/etcd/issues/925#issuecomment-51722404
    local fiber_map = {}
    for i = 1, 100 do
        local fiber_object = fiber.new(function()
            for _ = 1, 11 do
                httpc:put(URI .. '/v2/keys/foo?value=bar')
            end
        end)
        fiber_object:set_joinable(true)
        fiber_map[i] = fiber_object
    end

    for _, fiber_object in ipairs(fiber_map) do
        fiber_object:join()
    end

    -- Self-test. We check the behavior of
    local resp = httpc:get(URI .. '/v2/keys/foo' ..
        '?wait=true&waitIndex=' .. (client1.session.longpoll_index + 1)
    )
    t.assert_covers(resp, {status = 400})
    t.assert_covers(json.decode(resp.body),
        {errorCode = etcd2.EcodeEventIndexCleared}
    )

    --  ----s---|-------
    --       ^         ^
    -- In case of cleared history long-polling algorithm will return
    -- old leaders even if they haven't changed
    t.assert_equals(client1:longpoll(0.1), {A = 'a1'})

    --  ----s---|----x--
    --       ^         ^
    set_leader('a2', 2)
    t.assert_equals(client2:longpoll(0.1), {A = 'a2'})

    -- Check that longpoll_index is updated despite leaders aren't modified
    local old_index = client2.session.longpoll_index
    httpc:put(URI .. '/v2/keys/foo?value=buzz')
    t.assert_equals(client2:longpoll(0.5), {})
    t.assert_equals(client2.session.longpoll_index, old_index + 1)
end

function g.test_client_drop_session()
    local client = create_client()
    local session = client:get_session()
    t.assert_equals(session:is_alive(), true)
    t.assert_is(client:get_session(), session)

    local ok = session:acquire_lock({uuid = 'uuid', uri = 'uri'})
    t.assert_equals(ok, true)
    t.assert_equals(session:is_alive(), true)
    t.assert_equals(session:is_locked(), true)
    t.assert_is(client:get_session(), session)

    client:drop_session()

    local ok, err = session:get_leaders()
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'SessionError',
        err = 'Session is dropped',
    })

    -- dropping session releases lock and make it dead
    t.assert_equals(session:is_alive(), false)
    t.assert_equals(session:is_locked(), false)

    -- dropping session is idempotent
    client:drop_session()
    t.assert_equals(session:is_alive(), false)
    t.assert_equals(session:is_locked(), false)

    t.assert_is_not(client:get_session(), session)
end

function g.test_stale_session_drop()
    local c1 = create_client():get_session()
    local c2 = create_client():get_session()
    local next_coordinator = {uuid = uuid.str(), uri = 'localhost:11'}

    t.assert(c1:acquire_lock({uuid = uuid.str(), uri = 'localhost:9'}))
    t.assert(c2.connection:request('DELETE', '/lock'))
    t.assert(c2:acquire_lock(next_coordinator))

    t.assert(c1:drop())
    t.assert_equals(c2:get_coordinator(), next_coordinator)
    t.assert(c2:acquire_lock(next_coordinator))
end

function g.test_outage()
    local payload = {uuid = uuid.str(), uri = 'localhost:9'}
    local c1 = create_client():get_session()
    local c2 = create_client():get_session()

    t.assert(c1:acquire_lock(payload))
    t.assert(c1:acquire_lock(payload))
    t.assert(c1:set_leaders({{'A', 'a1'}}, {force = true}))

    local request = c1.connection.request
    c1.connection.request = function(self, method, key, ...)
        if method == 'PUT' and key == '/v1/leaders' then
            self.request = request
            t.assert(c2.connection:request('DELETE', '/lock'))

            local ok, err = c1:set_leaders({{'A', 'a2'}}, {force = true})
            t.assert_equals(ok, nil)
            t.assert_equals(err.err, 'You are not holding the lock')

            t.assert(c2:acquire_lock(payload))
            t.assert(c2:set_leaders({{'A', 'a3'}}, {force = true}))
        end
        return request(self, method, key, ...)
    end

    local ok, err = c1:set_leaders({{'A', 'a2'}}, {force = true})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'You are not holding the lock')
    t.assert_equals(c2:get_leaders(), {A = 'a3'})
    t.assert_equals(c2:get_vclockkeeper('A').instance_uuid, 'a3')

    local ok, err = c1:acquire_lock(payload)
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'The lock was stolen')
end

function g.test_claim_retains_write_committed_before_new_epoch()
    local old = create_client():get_session()
    local new = create_client():get_session()
    local old_request = old.connection.request
    local new_request = new.connection.request

    t.assert(old:acquire_lock({uuid = uuid.str(), uri = 'localhost:9'}))
    t.assert(old:set_leaders({{'A', 'a1'}}, {force = true}))
    old.connection.request = function(self, method, key, args, ...)
        if method ~= 'PUT' or key ~= '/v1/leaders' then
            return old_request(self, method, key, args, ...)
        end
        self.request = old_request
        t.assert(new.connection:request('DELETE', '/lock'))
        local committed
        new.connection.request = function(conn, new_method, new_key, ...)
            if new_method == 'PUT' and new_key == key then
                conn.request = new_request
                -- /lock already belongs to new, but its epoch is not installed yet.
                committed = t.assert(old_request(self, method, key, args))
            end
            return new_request(conn, new_method, new_key, ...)
        end
        t.assert(new:acquire_lock({uuid = uuid.str(), uri = 'localhost:11'}))
        return committed
    end

    t.assert(old:set_leaders({{'A', 'a2'}}, {force = true}))
    t.assert_equals(new:get_leaders(), {A = 'a2'})
    t.assert_equals(new:get_vclockkeeper('A').instance_uuid, 'a2')
end

function g.test_client_session()
    -- get_session always returns alive one
    local client = create_client()
    local session = client:get_session()
    t.assert_equals(session:is_alive(), true)
    t.assert_is(client:get_session(), session)

    local ok = session:acquire_lock({uuid = 'uuid', uri = 'uri'})
    t.assert_equals(ok, true)
    t.assert_equals(session:is_alive(), true)
    t.assert_equals(session:is_locked(), true)
    t.assert_is(client:get_session(), session)

    -- get_session creates new session if old one is dead
    httpc.delete(URI .. '/v2/keys/etcd2_client_test/lock')

    t.helpers.retrying({}, function()
        t.assert_equals(
            session:acquire_lock({uuid = 'uuid', uri = 'uri'}),
            nil
        )
    end)

    local ok, err = session:get_leaders()
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'SessionError',
        err = 'Session is dropped',
    })
    t.assert_is_not(client:get_session(), session)

    -- session looses lock if connection is interrupded
    t.assert_equals(session:is_alive(), false)
    t.assert_equals(session:is_locked(), false)
end

function g.test_authentication()
    local password = digest.urandom(6):hex()
    local credentials = "root:" .. password
    local http_auth = "Basic " .. digest.base64_encode(credentials)

    helpers.retrying({}, function()
        -- Without retrying it fails sometimes with an error message:
        -- "Not capable of accessing auth feature during rolling upgrades"
        local resp = httpc.put(URI .. '/v2/auth/users/root', json.encode({
            user = 'root',
            password = password,
        }))
        t.assert(resp.status == 201, resp.body)
    end)

    local resp = httpc.put(URI .. '/v2/auth/enable')
    t.assert(resp.status == 200, resp.body)
    local resp = httpc.put(URI .. '/v2/auth/roles/guest', json.encode({
        role = 'guest',
        revoke = {kv = {
            read = {'/*'},
            write = {'/*'},
        }},
    }), {
        verbose = true,
        headers = {['Authorization'] = http_auth},
    })
    t.assert(resp.status == 200, resp.body)

    local payload = {uuid = uuid.str(), uri = 'localhost:9'}

    local c1 = create_client():get_session()
    local c2 = create_client('root', 'fraud'):get_session()
    local c3 = create_client('root', password):get_session()

    -- C1 isn't authorized
    local ok, err = c1:acquire_lock(payload)
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'EtcdError',
        err = 'The request requires user authentication' ..
            ' (110): Insufficient credentials',
    })

    local ok, err = c2:acquire_lock(payload)
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'EtcdError',
        err = 'The request requires user authentication' ..
            ' (110): Insufficient credentials',
    })

    local ok, err = c3:acquire_lock(payload)
    t.assert_equals({ok, err}, {true, nil})
end

function g.test_vclockkeeper_read_error()
    local session = create_client():get_session()
    session:drop()

    local keeper, err = session:get_vclockkeeper('A')
    t.assert_equals(keeper, nil)
    t.assert_str_contains(err.err, 'Connection closed')
end

function g.test_migrate_vclockkeepers()
    local payload = {uuid = uuid.str(), uri = 'localhost:9'}
    local session = create_client():get_session()
    local connection = session.connection
    local legacy = t.assert(connection:request('PUT', '/leaders', {
        value = json.encode({A = 'a2'}),
    }))
    t.assert(connection:request('PUT', '/vclockkeeper/A', {
        value = json.encode({instance_uuid = 'a1', vclock = {10}}),
    }))
    t.assert(connection:request('PUT', '/vclockkeeper/B', {
        value = json.encode({instance_uuid = 'b1'}),
    }))
    t.assert(connection:request('PUT', '/identification_str', {value = 'cluster-id'}))

    local observer = create_client()
    t.assert_equals(observer:longpoll(0), {})
    local appointment, err = observer:get_session():get_appointment('A')
    t.assert_equals(appointment, nil)
    t.assert_equals(err.err, 'Failover state has not been migrated')

    t.assert(session:acquire_lock(payload))
    t.assert_equals(observer:longpoll(0.5), {A = 'a2'})
    t.assert_equals(session:get_leaders(), {A = 'a2'})
    t.assert_equals(session:get_vclockkeeper('B').instance_uuid, 'b1')
    local appointment = t.assert(session:get_appointment('A'))
    t.assert_equals(appointment.revision, legacy.node.modifiedIndex)
    t.assert_equals(appointment.vclockkeeper.vclock, {10})
    local ident = t.assert(connection:request('GET', '/identification_str'))
    t.assert_equals(ident.node.value, 'cluster-id')

    t.assert(session:activate('A', 'a2', appointment, {20}))
    t.assert(session:set_leaders({{'A', 'a3'}}))
    local retained = t.assert(connection:request('GET', '/leaders'))
    t.assert_equals(retained.node.modifiedIndex, legacy.node.modifiedIndex)
    t.assert_equals(json.decode(retained.node.value), {A = 'a2'})
    session:drop()

    local session = create_client():get_session()
    t.assert(session:acquire_lock(payload))
    t.assert_equals(session:get_leaders(), {A = 'a3'})
    t.assert_equals(session:get_vclockkeeper('A'), {
        replicaset_uuid = 'A',
        instance_uuid = 'a2',
        vclock = {20},
    })
end

function g.test_bootstrap_legacy_keeper_without_appointment()
    local client = create_client()
    local session = client:get_session()
    t.assert(session.connection:request('PUT', '/vclockkeeper/A', {
        value = json.encode({instance_uuid = 'a1', vclock = {10}}),
    }))
    local leaders, err = client:longpoll(0)
    t.assert_equals(err, nil)
    t.assert_equals(leaders, {})
    local appointment = t.assert(session:get_appointment('A'))
    t.assert_equals(appointment.revision, nil)
    t.assert_equals(appointment.vclockkeeper.instance_uuid, 'a1')
    local ok, err = session:activate('A', 'a2', appointment, {20})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Vclockkeeper changed between calls')
    t.assert(session:activate('A', 'a1', appointment, {11}))
    t.assert_equals(session:get_vclockkeeper('A').vclock, {11})
end

function g.test_bootstrap_after_coordinator()
    local owner = create_client():get_session()
    local peer = create_client():get_session()
    t.assert(owner:acquire_lock({uuid = uuid.str(), uri = 'localhost:9'}))
    t.assert(owner:set_leaders({{'A', 'a1'}}, {force = true}))

    local unused = t.assert(peer:get_appointment('B'))
    t.assert_equals(unused.revision, nil)
    t.assert(peer:activate('B', 'b1', unused, {10}))
    local ok, err = peer:activate('B', 'b1', unused, {11})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Vclockkeeper changed between calls')
    local provisional = t.assert(peer:get_appointment('B'))
    t.assert_equals(provisional.revision, nil)
    t.assert_equals(provisional.vclockkeeper.instance_uuid, 'b1')
    local ok, err = peer:activate('B', 'b2', provisional, {20})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Vclockkeeper changed between calls')
    t.assert_equals(peer:get_leaders(), {A = 'a1'})

    t.assert(owner:set_leaders({{'B', 'b1'}}, {force = true}))
    t.assert_equals(peer:get_vclockkeeper('B').vclock, {10})
    local ok, err = peer:activate('B', 'b1', provisional, {30})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Appointment changed')
    t.assert(owner:reconcile_appointments({A = true}, {b1 = true}))
    for _, snapshot in ipairs({unused, provisional, t.assert(peer:get_appointment('B'))}) do
        local ok, err = peer:activate('B', 'b1', snapshot, {40})
        t.assert_equals(ok, nil)
        t.assert_equals(err.err, 'Appointment changed')
    end
    t.assert_equals(peer:get_vclockkeeper('B'), nil)
    t.assert_equals(peer:get_leaders(), {A = 'a1'})
end

function g.test_reconcile_expelled_instances()
    local owner = create_client():get_session()
    local peer = create_client():get_session()
    t.assert(owner:acquire_lock({uuid = uuid.str(), uri = 'localhost:9'}))
    local absent = t.assert(peer:get_appointment('A'))
    local provisional = t.assert(peer:get_appointment('B'))
    t.assert(peer:activate('B', 'b1', provisional, {10}))
    t.assert(owner:set_leaders({{'C', 'c1'}, {'D', 'd1'}}, {force = true}))
    t.assert(peer:activate('E', 'e1', peer:get_appointment('E'), {10}))

    -- A was removed before its first write; B has only a provisional keeper.
    -- C is still in topology and D belongs to an unrelated topology.
    t.assert(owner:reconcile_appointments({C = true, E = true}, {a1 = true, b1 = true, c1 = true, e1 = true}))
    for _, snapshot in ipairs({absent, t.assert(peer:get_appointment('A'))}) do
        local ok, err = peer:activate('A', 'a1', snapshot, {20})
        t.assert_equals(ok, nil)
        t.assert_equals(err.err, 'Appointment changed')
    end
    t.assert_equals(peer:get_vclockkeeper('A'), nil)
    t.assert_equals(peer:get_vclockkeeper('B'), nil)
    t.assert_equals(peer:get_leaders(), {C = 'c1', D = 'd1'})
    t.assert_equals(peer:get_vclockkeeper('D').instance_uuid, 'd1')
    local appointment = t.assert(peer:get_appointment('C'))
    t.assert_equals(appointment.expelled, true)
    t.assert_equals(peer:get_appointment('E').expelled, true)
    -- A consistent successor can still use the old keeper's clock.
    t.assert(owner:set_leaders({{'C', 'c2'}}))
    local successor = t.assert(peer:get_appointment('C'))
    t.assert_equals(successor.expelled, nil)
    t.assert_equals(successor.vclockkeeper.instance_uuid, 'c1')
    t.assert(peer:activate('C', 'c2', successor, {20}))
    local ok, err = peer:activate('C', 'c1', appointment, {20})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Appointment changed')

    -- The same replicaset UUID may be reused with a new instance UUID.
    t.assert(peer:activate('A', 'a2', peer:get_appointment('A'), {30}))
    t.assert(owner:set_leaders({{'B', 'b2'}}, {force = true}))
    local ok, err = owner:set_leaders({{'D', 'd2'}, {'A', 'a1'}}, {force = true})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Appointment changed')
    t.assert_equals(peer:get_leaders(), {B = 'b2', C = 'c2', D = 'd1'})
    local ok, err = peer:reconcile_appointments({}, {d1 = true})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'You are not holding the lock')
end

function g.test_longpoll_appointment_revision()
    local owner = create_client():get_session()
    local client = create_client()
    t.assert(owner:acquire_lock({uuid = uuid.str(), uri = 'localhost:9'}))
    t.assert(owner:set_leaders({{'A', 'a1'}}, {force = true}))
    local leaders, err, revisions = client:longpoll(0)
    t.assert_equals(err, nil)
    t.assert_equals(leaders, {A = 'a1'})
    t.assert_equals(revisions.A, owner:get_appointment('A').revision)
    local old_revision = revisions.A

    t.assert(owner:set_leaders({{'A', 'a2'}}, {force = true}))
    t.assert(owner:set_leaders({{'A', 'a1'}}))
    -- Simulate a reconnect / a watch whose intermediate event was missed.
    client:drop_session()
    local leaders, err, revisions = client:longpoll(0)
    t.assert_equals(err, nil)
    t.assert_equals(leaders, {A = 'a1'})
    t.assert_not_equals(revisions.A, old_revision)
    t.assert_equals(revisions.A, owner:get_appointment('A').revision)

    t.assert(owner:reconcile_appointments({}, {a1 = true}))
    local leaders, err, revisions = client:longpoll(2)
    t.assert_equals(err, nil)
    t.assert_equals(leaders, {})
    t.assert_equals(revisions.A, owner:get_appointment('A').revision)
end

function g.test_vclockkeeper()
    local session = create_client():get_session()
    t.assert_equals(session:get_leaders(), {})
    t.assert_equals(session.set_vclockkeeper, nil)

    t.assert(session:activate('A', 'a1', session:get_appointment('A'), {10}))
    local ok, err = session:activate('A', 'a2', session:get_appointment('A'), {20})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Vclockkeeper changed between calls')

    t.assert(session:acquire_lock({uuid = uuid.str(), uri = 'localhost:9'}))
    t.assert(session:set_leaders({{'A', 'a1'}}, {force = true}))
    t.assert_equals(session:get_vclockkeeper('A'), {
        replicaset_uuid = 'A',
        instance_uuid = 'a1',
        vclock = {10},
    })

    local appointment = t.assert(session:get_appointment('A'))
    t.assert(session:activate('A', 'a1', appointment, {101}))
    local ok, err = session:activate('A', 'a1', appointment, {102})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Vclockkeeper changed between calls')
    t.assert_equals(session:get_vclockkeeper('A').vclock, {101})

    t.assert(session:reconcile_appointments({}, {a1 = true}))
    local ok, err = session:activate('A', 'a1', session:get_appointment('A'), {103})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Appointment changed')
    t.assert_equals(session:get_vclockkeeper('A'), nil)
end

function g.test_quorum()
    local client = create_client()
    t.assert_equals(client:check_quorum(), true)

    g.etcd_b.process:kill('STOP')
    t.assert_equals(client:check_quorum(), false)

    g.etcd_a.process:kill('STOP')
    t.assert_equals(client:check_quorum(), false)

    g.etcd_b.process:kill('CONT')
    t.assert_equals(client:check_quorum(), false)

    g.etcd_a.process:kill('CONT')
    t.helpers.retrying({}, function()
        t.assert_equals(client:check_quorum(), true)
    end)
end


function g.test_promote_after_close()
    local client = etcd2_client.new({
        prefix = 'etcd2_client_test',
        lock_delay = g.lock_delay,
        endpoints = {g.etcd_b.client_url, URI},
        username = '',
        password = '',
        request_timeout = 1,
    })
    local connection = client:get_session().connection
    t.assert(connection:request('PUT', '/lock', {value = true}))
    t.assert_equals(#connection.endpoints, 2)

    local old_request = httpc.request
    rawset(httpc, 'request', function()
        connection:close()
        return {reason = 'Artificial error'}
    end)
    local ok, response, err = pcall(connection.request, connection, 'GET', '/lock')
    rawset(httpc, 'request', old_request)

    t.assert(ok, response)
    t.assert_equals(response, nil)
    t.assert_str_contains(err.err, 'Artificial error')
end

function g.test_get_request_with_implicit_quorum()
    local client = create_client()
    local session = client:get_session()
    session.eidx = 1
    g.etcd_b.process:kill('STOP') -- etcd lack of quorum

    local resp, err = session.connection:request('GET', '/some_key', {quorum=false})
    t.assert_equals(resp, nil)
    t.assert_equals(err.etcd_code, 100)

    client:drop_session()
    session = client:get_session()

    resp, err = session.connection:request('GET', '/some_key', {quorum=true})
    t.assert_equals(resp, nil)
    t.assert_equals(err.etcd_code, nil)
    t.assert_equals(err.http_code, 408)

    client:drop_session()
    session = client:get_session()

    resp, err = session.connection:request('GET', '/some_key')
    t.assert_equals(resp, nil)
    t.assert_equals(err.etcd_code, nil)
    t.assert_equals(err.http_code, 408)
end

function g.test_round_robin_on_etcd_nodes()
    local client = create_client()
    local session = client:get_session()
    local eidx1 = session.connection.eidx
    session.connection:request('GET', '/some_key', {quorum=false})
    local eidx2 = session.connection.eidx
    t.assert_not_equals(eidx1, eidx2)
end

function g.test_longpolling_lack_of_quorum()
    local c1 = create_client():get_session()
    local kid = uuid.str()
    t.assert_equals(
        c1:acquire_lock({uuid = kid, uri = 'localhost:9'}),
        true
    )
    c1:set_leaders({{'A', 'a1'}, {'B', 'b1'}})

    local client = create_client()
    local function async_longpoll()
        local chan = fiber.channel(1)
        fiber.new(function()
            local ret, err = client:longpoll(0.2)
            chan:put({ret, err})
        end)
        return chan
    end

    t.assert_equals(client:longpoll(0.2), {A = 'a1', B = 'b1'})

    local chan = async_longpoll()
    t.assert(c1:set_leaders({{'A', 'a2'}}), true)

    t.assert_equals(chan:get(0.2), {{A = 'a2', B = 'b1'}})

    t.assert(c1:set_leaders({{'B', 'b2'}}), true)

    g.etcd_b.process:kill('STOP') -- etcd lack of quorum

    local chan = async_longpoll()
    t.assert_equals(chan:get(0.4), {{A = 'a2', B = 'b2'}})
end
