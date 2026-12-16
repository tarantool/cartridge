local fio = require('fio')
local uuid = require('uuid')
local fiber = require('fiber')
local socket = require('socket')
local utils = require('cartridge.utils')
local stateboard_client = require('cartridge.stateboard-client')
local t = require('luatest')
local g = t.group()

local helpers = require('test.helper')

g.before_each(function()
    g.datadir = fio.tempdir()
    local password = helpers.random_cookie()

    fio.mktree(fio.pathjoin(g.datadir, 'stateboard'))
    g.stateboard = helpers.Stateboard:new({
        command = helpers.entrypoint('srv_stateboard'),
        workdir = fio.pathjoin(g.datadir),
        net_box_port = 13301,
        net_box_credentials = {
            user = 'client',
            password = password,
        },
        env = {
            TARANTOOL_PASSWORD = password,
            TARANTOOL_LOCK_DELAY = 40,
            TARANTOOL_CONSOLE_SOCK = fio.pathjoin(g.datadir, 'console.sock'),
            NOTIFY_SOCKET = fio.pathjoin(g.datadir, 'notify.sock'),
            TARANTOOL_PID_FILE = 'stateboard.pid',
            TARANTOOL_CUSTOM_PROC_TITLE = 'stateboard-proc-title',
        },
    })

    local notify_socket = socket('AF_UNIX', 'SOCK_DGRAM', 0)
    t.assert(notify_socket, 'Can not create socket')
    t.assert(
        notify_socket:bind('unix/', g.stateboard.env.NOTIFY_SOCKET),
        notify_socket:error()
    )

    g.stateboard:start()

    t.helpers.retrying({}, function()
        t.assert(notify_socket:readable(1), "Socket isn't readable")
        t.assert_str_matches(notify_socket:recv(), 'READY=1')
    end)

    helpers.retrying({}, function()
        g.stateboard:connect_net_box()
    end)
end)

g.after_each(function()
    g.stateboard:stop()
    fio.rmtree(g.datadir)
end)

local function create_client(srv)
    return stateboard_client.new({
        uri = 'localhost:' .. srv.net_box_port,
        password = srv.net_box_credentials.password,
        call_timeout = 1,
    })
end

function g.test_locks()
    local c1 = create_client(g.stateboard):get_session()
    local c2 = create_client(g.stateboard):get_session()
    local kid = uuid.str()

    t.assert_equals(
        c1:acquire_lock({uuid = kid, uri = 'localhost:9'}),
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

    c1:drop()
    c1:drop() -- it should be idempotent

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

function g.test_reconcile_appointments_requires_lock()
    local coordinator = create_client(g.stateboard):get_session()
    t.assert(coordinator:acquire_lock({uuid = uuid.str(), uri = 'localhost:9'}))
    t.assert(coordinator:set_leaders({{'A', 'a1'}}, {force = true}))

    local ret, err = g.stateboard:call('reconcile_appointments', {{}, {a1 = true}})
    t.assert_equals(ret, nil)
    t.assert_equals(err, 'You are not holding the lock')
    t.assert_equals(coordinator:get_leaders(), {A = 'a1'})
    t.assert_equals(coordinator:get_vclockkeeper('A').instance_uuid, 'a1')

    local _, err = coordinator.connection:call('reconcile_appointments', {{}, {a1 = true}})
    t.assert_equals(err, nil)
    t.assert_equals(coordinator:get_leaders(), {})
    t.assert_equals(coordinator:get_vclockkeeper('A'), nil)
end

function g.test_appointments()
    local c = create_client(g.stateboard):get_session()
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
    t.assert_equals(err.class_name, 'NetboxCallError')
    if helpers.tarantool_version_ge('2.8.0') then
        t.assert_str_matches(err.err, '"localhost:13301": Duplicate key exists' ..
            ' in unique index "ordinal" in space "leader_audit".*')
    else
        t.assert_str_matches(err.err, "\"localhost:13301\": Duplicate key exists" ..
            " in unique index 'ordinal' in space 'leader_audit'.*")
    end

    t.assert_equals(c:get_appointment('A'), appointment)
    t.assert(c:set_leaders({{'A', 'a2'}}, {force = true}))
    t.assert_equals(c:get_vclockkeeper('A'), {
        replicaset_uuid = 'A',
        instance_uuid = 'a2',
    })
end

function g.test_longpolling()
    local c1 = create_client(g.stateboard):get_session()
    local kid = uuid.str()
    t.assert_equals(
        c1:acquire_lock({uuid = kid, uri = 'localhost:9'}),
        true
    )

    local client = create_client(g.stateboard)
    local function async_longpoll()
        local chan = fiber.channel(1)
        fiber.new(function()
            local ret, err = client:longpoll(0.2)
            chan:put({ret, err})
        end)
        return chan
    end

    -- Initial longpoll is instant even if there's no data yet
    local chan = async_longpoll()
    t.assert_equals(chan:get(0.1), {{}})

    -- Subsequent requests wait fairly
    local chan = async_longpoll()
    t.assert_equals(chan:get(0.05), nil) -- no data in channel yet
    t.assert_equals(chan:get(0.2), {{}}) -- data recieved

    -- New appointments arrive before the longpolling request
    -- Stateboard replies immediately
    c1:set_leaders({{'A', 'a1'}, {'B', 'b1'}})
    t.assert_equals(client:longpoll(0), {A = 'a1', B = 'b1'})

    -- The longpolling request arrives before new appointments
    -- Stateboard replies as soon as it gets new appointments
    local chan = async_longpoll()
    t.assert_equals(chan:get(0.05), nil)
    c1:set_leaders({{'A', 'a2'}})
    t.assert_equals(chan:get(0.1), {{A = 'a2'}})

    -- Stateboard client shouldn't miss appointments.
    -- See https://github.com/tarantool/cartridge/issues/1375
    c1:set_leaders({{'A', 'a3'}})
    g.stateboard.process:kill('STOP')
    local ok, err = client:longpoll(0)
    t.assert_equals(ok, nil)
    t.assert(helpers.is_timeout_error(err.err))

    g.stateboard.process:kill('CONT')
    c1:set_leaders({{'B', 'b3'}})
    t.assert_equals(client:longpoll(0), {A = 'a3', B = 'b3'})
    -- Before the fix it used to fail saying
    -- expected: {A = "a3", B = "b3"}
    -- actual: {B = "b3"}
end

g.after_test('test_longpolling', function()
    g.stateboard.process:kill('CONT')
end)

function g.test_passwd()
    local new_password = helpers.random_cookie()

    g.stateboard:stop()
    g.stateboard.env.TARANTOOL_PASSWORD = new_password
    g.stateboard.net_box_credentials.password = new_password
    g.stateboard:start()
    helpers.retrying({}, function()
        g.stateboard:connect_net_box()
    end)

    t.assert_equals(create_client(g.stateboard):get_session():get_lock_delay(), 40)
end

function g.test_outage()
    -- Test case:
    -- 1. Coordinator C1 acquires a lock and freezes;
    -- 2. Lock delay expires and stateboard allows C2 to acquire it again;
    -- 3. C2 writes some decisions and releases a lock;
    -- 4. C1 comes back;
    -- Goal: C1 must be informed on his outage

    g.stateboard:stop()
    g.stateboard.env.TARANTOOL_LOCK_DELAY = '0'
    g.stateboard:start()
    helpers.retrying({}, function()
        g.stateboard:connect_net_box()
    end)

    local payload = {uuid = uuid.str(), uri = 'localhost:9'}

    local c1 = create_client(g.stateboard):get_session()
    t.assert_equals(
        {c1:acquire_lock(payload)},
        {true}
    )
    t.assert_equals(
        -- C1 can renew expired lock if it wasn't stolen yet
        {c1:acquire_lock(payload)},
        {true}
    )

    local ok, err = c1:set_leaders({{'A', 'a1'}}, {force = true})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'SessionError',
        err = 'You are not holding the lock'
    })
    t.assert_equals(c1:get_leaders(), {})

    local c2 = create_client(g.stateboard):get_session()
    t.assert_equals(
        {c2:acquire_lock(payload)},
        {true}
    )
    c2:drop()

    -- C1 can't renew lock after it was stolen by C2
    local ok, err = c1:acquire_lock(payload)
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'SessionError',
        err = 'The lock was stolen'
    })

    local ok, err = c1:set_leaders({})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'SessionError',
        err = 'You are not holding the lock'
    })
end

function g.test_client_session()
    -- get_session always returns alive one
    local client = create_client(g.stateboard)
    local session = client:get_session()
    t.assert_equals(session:is_alive(), true)
    t.assert_is(client:get_session(), session)

    local ok = session:acquire_lock({uuid = 'uuid', uri = 'uri'})
    t.assert_equals(ok, true)
    t.assert_equals(session:is_alive(), true)
    t.assert_equals(session:is_locked(), true)
    t.assert_is(client:get_session(), session)

    -- get_session creates new session if old one is dead
    g.stateboard:stop()
    t.helpers.retrying({}, function()
        t.assert_covers(session.connection, {
            state = 'error',
            error = 'Peer closed'
        })
    end)

    local ok, err = session:get_leaders()
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'NetboxCallError',
        err = '"localhost:13301": Peer closed',
    })
    t.assert_is_not(client:get_session(), session)

    -- session looses lock if connection is interrupded
    t.assert_equals(session:is_alive(), false)
    t.assert_equals(session:is_locked(), false)
end

function g.test_client_drop_session()
    local client = create_client(g.stateboard)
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
        class_name = 'NetboxCallError',
        err = '"localhost:13301": Connection closed',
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

function g.test_stateboard_console()
    local s = socket.tcp_connect(
        'unix/', g.stateboard.env.TARANTOOL_CONSOLE_SOCK
    )
    t.assert(s)
    local greeting = s:read('\n')
    t.assert(greeting)
    t.assert_str_matches(greeting:strip(), 'Tarantool.*%(Lua console%)')
end

function g.test_box_options()
    local pid_file = fio.pathjoin(
        g.stateboard.workdir,
        g.stateboard.env.TARANTOOL_PID_FILE
    )

    local pid, err = utils.file_read(pid_file)
    t.assert_equals(err, nil)
    t.assert_equals(pid, tostring(g.stateboard.process.pid))

    local ps = io.popen('ps -o args= -p ' .. pid)
    t.assert_str_matches(ps:read('*all'):strip(),
        'tarantool .+ <running>: stateboard%-proc%-title'
    )
end

function g.test_bootstrap_after_coordinator()
    local owner = create_client(g.stateboard):get_session()
    local peer = create_client(g.stateboard):get_session()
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

function g.test_concurrent_activation()
    local c1 = create_client(g.stateboard):get_session()
    local c2 = create_client(g.stateboard):get_session()
    local appointment = t.assert(c1:get_appointment('A'))
    local replies = fiber.channel(2)
    for i, session in ipairs({c1, c2}) do
        fiber.create(function()
            local ok, err = session:activate('A', 'a1', appointment, {i})
            replies:put({ok = ok, err = err, value = i})
        end)
    end
    local first = t.assert(replies:get(3))
    local second = t.assert(replies:get(3))
    local winner, loser = first, second
    if not first.ok then
        winner, loser = second, first
    end
    t.assert_equals(winner.ok, true)
    t.assert_equals(loser.ok, nil)
    t.assert_equals(loser.err.err, 'Vclockkeeper changed between calls')
    t.assert_equals(c1:get_vclockkeeper('A').vclock, {winner.value})
end

function g.test_reconcile_expelled_instances()
    local owner = create_client(g.stateboard):get_session()
    local peer = create_client(g.stateboard):get_session()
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
    local owner = create_client(g.stateboard):get_session()
    local client = create_client(g.stateboard)
    t.assert(owner:acquire_lock({uuid = uuid.str(), uri = 'localhost:9'}))
    t.assert(owner:set_leaders({{'A', 'a1'}}, {force = true}))
    local leaders, err, revisions = client:longpoll(0)
    t.assert_equals(err, nil)
    t.assert_equals(leaders, {A = 'a1'})
    t.assert_equals(revisions.A, owner:get_appointment('A').revision)
    local old_revision = revisions.A

    t.assert(owner:set_leaders({{'A', 'a2'}}, {force = true}))
    t.assert(owner:set_leaders({{'A', 'a1'}}))
    -- Stateboard coalesces both intermediate appointments into one response.
    local leaders, err, revisions = client:longpoll(0)
    t.assert_equals(err, nil)
    t.assert_equals(leaders, {A = 'a1'})
    t.assert_not_equals(revisions.A, old_revision)
    t.assert_equals(revisions.A, owner:get_appointment('A').revision)

    t.assert(owner:reconcile_appointments({}, {a1 = true}))
    local leaders, err, revisions = client:longpoll(0)
    t.assert_equals(err, nil)
    t.assert_equals(leaders, {})
    t.assert_equals(revisions.A, owner:get_appointment('A').revision)
end

function g.test_vclockkeeper()
    local session = create_client(g.stateboard):get_session()
    t.assert_equals(session:get_leaders(), {})
    t.assert_equals(session.set_vclockkeeper, nil)
    t.assert_error_msg_contains('set_vclockkeeper', session.connection.call,
        session.connection, 'set_vclockkeeper', {'A', 'a1'})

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
