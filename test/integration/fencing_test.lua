local fio = require('fio')
local t = require('luatest')
local helpers = require('test.helper')

local etcd2_client = require('cartridge.etcd2-client')
local stateboard_client = require('cartridge.stateboard-client')

local g_etcd2 = t.group('integration.fencing.etcd2')
local g_stateboard = t.group('integration.fencing.stateboard')
local g_manual_etcd2 = t.group('integration.fencing.manual_election.etcd2')
local g_manual_stateboard = t.group('integration.fencing.manual_election.stateboard')
-- A separate topology: replicaset B has three instances, so that losing one
-- replica still leaves a quorum for the synchro queue.
local g_synchro_etcd2 = t.group('integration.fencing.manual_election_synchro.etcd2')
local g_synchro_stateboard = t.group('integration.fencing.manual_election_synchro.stateboard')

local manual_env = {
    TARANTOOL_ELECTION_MODE = 'manual',
    TARANTOOL_ELECTION_FENCING_MODE = 'off',
}

local uA = helpers.uuid('a')
local uB = helpers.uuid('b')
local uA1 = helpers.uuid('a', 1, 1)
local uB1 = helpers.uuid('b', 1, 1)
local uB2 = helpers.uuid('b', 2, 2)
local uB3 = helpers.uuid('b', 3, 3)
local A1
local B1
local B2
local B3

local function setup_cluster(g, opts)
    opts = opts or {}

    local servers_b = {
        {alias = 'B1', instance_uuid = uB1, env = {
            TARANTOOL_LOG = fio.pathjoin(g.datadir, 'B1.log'),
        }},
        {alias = 'B2', instance_uuid = uB2},
    }
    if opts.with_third_replica then
        table.insert(servers_b, {alias = 'B3', instance_uuid = uB3})
    end

    g.cluster = helpers.Cluster:new({
        datadir = g.datadir,
        use_vshard = false,
        server_command = helpers.entrypoint('srv_basic'),
        cookie = helpers.random_cookie(),
        env = helpers.merge_env({
            TARANTOOL_SWIM_SUSPECT_TIMEOUT_SECONDS = 0,
            TARANTOOL_SWIM_PROTOCOL_PERIOD_SECONDS = 0.2,
        }, opts.extra_env or {}),
        replicasets = {{
            uuid = uA,
            roles = {},
            servers = {{alias = 'A1', instance_uuid = uA1}},
        }, {
            uuid = uB,
            roles = {},
            servers = servers_b,
        }},
    })

    g.cluster:start()
    A1 = g.cluster:server('A1')
    B1 = g.cluster:server('B1')
    B2 = g.cluster:server('B2')
    B3 = opts.with_third_replica and g.cluster:server('B3') or nil

    g.cluster.main_server:call(
        'package.loaded.cartridge.failover_set_params',
        {{
            failover_timeout = 3,
            fencing_enabled = true,
            fencing_timeout = 2,
            fencing_pause = 1,
        }}
    )
end

local function setup_stateboard_group(g, opts)
    opts = opts or {}

    if opts.require_manual_election then
        t.skip_if(not helpers.tarantool_supports_election_fencing_mode(),
            'Manual election release-1 tests require election_fencing_mode support')
    end

    g.datadir = fio.tempdir()

    fio.mktree(fio.pathjoin(g.datadir, 'stateboard'))
    g.kvpassword = helpers.random_cookie()
    g.state_provider = helpers.Stateboard:new({
        command = helpers.entrypoint('srv_stateboard'),
        workdir = fio.pathjoin(g.datadir, 'stateboard'),
        net_box_port = opts.net_box_port,
        net_box_credentials = {
            user = 'client',
            password = g.kvpassword,
        },
        env = {
            TARANTOOL_LOCK_DELAY = 9000,
            TARANTOOL_PASSWORD = g.kvpassword,
            TARANTOOL_CONSOLE_SOCK = fio.pathjoin(
                g.datadir, 'stateboard', 'console.sock'
            ),
        },
    })
    g.state_provider:start()
    helpers.retrying({}, function()
        g.state_provider:connect_net_box()
    end)

    g.client = stateboard_client.new({
        uri = '127.0.0.1:' .. g.state_provider.net_box_port,
        password = g.state_provider.net_box_credentials.password,
        call_timeout = 1,
    })

    setup_cluster(g, {
        extra_env = opts.extra_env,
        with_third_replica = opts.with_third_replica,
    })

    B1:call('box.schema.sequence.create', {'test'})
    B1:call('package.loaded.cartridge.failover_set_params', {{
        mode = 'stateful',
        state_provider = 'tarantool',
        tarantool_params = {
            uri = '127.0.0.1:' .. g.state_provider.net_box_port,
            password = g.kvpassword,
        },
    }})
end

local function setup_etcd2_group(g, opts)
    opts = opts or {}

    if opts.require_manual_election then
        t.skip_if(not helpers.tarantool_supports_election_fencing_mode(),
            'Manual election release-1 tests require election_fencing_mode support')
    end

    local etcd_path = os.getenv('ETCD_PATH')
    t.skip_if(etcd_path == nil, 'etcd missing')

    g.datadir = fio.tempdir()
    g.state_provider = helpers.Etcd:new({
        workdir = fio.tempdir('/tmp'),
        etcd_path = etcd_path,
        peer_url = opts.peer_url,
        client_url = opts.uri,
    })

    g.state_provider:start()
    g.client = etcd2_client.new({
        prefix = opts.prefix,
        endpoints = {g.state_provider.client_url},
        lock_delay = 5,
        username = '',
        password = '',
        request_timeout = 1,
    })

    setup_cluster(g, {
        extra_env = opts.extra_env,
        with_third_replica = opts.with_third_replica,
    })

    B1:call('box.schema.sequence.create', {'test'})
    t.assert(A1:call(
        'package.loaded.cartridge.failover_set_params',
        {{
            mode = 'stateful',
            state_provider = 'etcd2',
            etcd2_params = {
                prefix = opts.prefix,
                endpoints = {g.state_provider.client_url},
                lock_delay = 5,
            },
        }}
    ))
end

g_stateboard.before_all(function()
    setup_stateboard_group(g_stateboard, {
        net_box_port = 14401,
    })
end)

g_etcd2.before_all(function()
    setup_etcd2_group(g_etcd2, {
        peer_url = 'http://127.0.0.1:17001',
        prefix = 'fencing_test',
        uri = 'http://127.0.0.1:14001',
    })
end)

g_manual_stateboard.before_all(function()
    setup_stateboard_group(g_manual_stateboard, {
        extra_env = manual_env,
        net_box_port = 14411,
        require_manual_election = true,
    })
end)

g_synchro_stateboard.before_all(function()
    setup_stateboard_group(g_synchro_stateboard, {
        extra_env = manual_env,
        net_box_port = 14421,
        require_manual_election = true,
        with_third_replica = true,
    })
end)

g_synchro_etcd2.before_all(function()
    setup_etcd2_group(g_synchro_etcd2, {
        extra_env = manual_env,
        peer_url = 'http://127.0.0.1:17021',
        prefix = 'manual_synchro_fencing_test',
        require_manual_election = true,
        uri = 'http://127.0.0.1:14021',
        with_third_replica = true,
    })
end)

g_manual_etcd2.before_all(function()
    setup_etcd2_group(g_manual_etcd2, {
        extra_env = manual_env,
        peer_url = 'http://127.0.0.1:17011',
        prefix = 'manual_fencing_test',
        require_manual_election = true,
        uri = 'http://127.0.0.1:14011',
    })
end)

local function after_all(g)
    if g.cluster ~= nil then
        g.cluster:stop()
    end

    if g.state_provider ~= nil then
        g.state_provider:stop()

        if g.state_provider.workdir ~= nil then
            fio.rmtree(g.state_provider.workdir)
        end
    end

    if g.datadir ~= nil then
        fio.rmtree(g.datadir)
    end
end

g_etcd2.after_all(function() after_all(g_etcd2) end)
g_stateboard.after_all(function() after_all(g_stateboard) end)
g_manual_etcd2.after_all(function() after_all(g_manual_etcd2) end)
g_manual_stateboard.after_all(function() after_all(g_manual_stateboard) end)
g_synchro_etcd2.after_all(function() after_all(g_synchro_etcd2) end)
g_synchro_stateboard.after_all(function() after_all(g_synchro_stateboard) end)

-- These tests take longer than the etcd lock ttl, so the session may lose
-- the lock in the middle of one. Start every test with a new session.
local function before_each(g)
    g.client:drop_session()
    g.session = g.client:get_session()
    t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
    t.assert(g.session:set_vclockkeeper(uA, uA1))
    t.assert(g.session:set_vclockkeeper(uB, uB1))
    t.assert(g.session:set_leaders({{uA, uA1}, {uB, uB1}}))

    helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(A1), {})
    end)
end

local function before_each_synchro(g)
    before_each(g)
    g.synchro_timeout = B1:eval('return box.cfg.replication_synchro_timeout')
end

local function after_each_synchro(g)
    if g.synchro_timeout ~= nil then
        B1:eval('box.cfg{replication_synchro_timeout = ...}', {g.synchro_timeout})
        g.synchro_timeout = nil
    end
end

g_etcd2.before_each(function() before_each(g_etcd2) end)
g_stateboard.before_each(function() before_each(g_stateboard) end)
g_manual_etcd2.before_each(function() before_each(g_manual_etcd2) end)
g_manual_stateboard.before_each(function() before_each(g_manual_stateboard) end)
g_synchro_etcd2.before_each(function() before_each_synchro(g_synchro_etcd2) end)
g_synchro_stateboard.before_each(function() before_each_synchro(g_synchro_stateboard) end)

g_synchro_etcd2.after_each(after_each_synchro)
g_synchro_stateboard.after_each(after_each_synchro)

local function add(name, fn)
    g_stateboard[name] = fn
    g_etcd2[name] = fn
    g_manual_stateboard[name] = fn
    g_manual_etcd2[name] = fn
end

local q_readonliness = "return box.info.ro"
local q_set_fencing_params = [[
    local cartridge = require('cartridge')
    local pause, timeout = ...

    cartridge.failover_set_params({
        fencing_timeout = timeout,
        fencing_pause = pause,
    })
]]
local q_is_vclockkeeper = [[
    local failover = require('cartridge.failover')
    return failover.is_vclockkeeper()
]]
local q_leadership = [[
    local failover = require('cartridge.failover')
    return failover.get_active_leaders()[...]
]]
local q_synchro_state = [[
    local info = box.info
    local queue = info.synchro ~= nil and info.synchro.queue or {}
    return {
        id = info.id,
        ro_reason = info.ro_reason,
        election_state = info.election ~= nil and info.election.state or nil,
        queue_owner = queue.owner,
        queue_len = queue.len,
    }
]]

add('test_basics', function(g)
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(A1:eval(q_leadership, {uB}), uB1)
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
    end)

    A1:eval(q_set_fencing_params, {0.1, 0.1})
    B1:eval(q_set_fencing_params, {0.1, 0.1})

    -- State provider is unavailable
    g.state_provider:stop()

    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
    end)

    t.assert_equals(A1:eval(q_is_vclockkeeper), false)
    t.assert_equals(A1:eval(q_readonliness), false)
    t.assert_equals(A1:eval(q_leadership, {uA}), uA1)

    -- Replica is down
    B2:stop()

    -- Fencing is triggered, B1 goes read-only
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_is_vclockkeeper), false)
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B1:eval(q_leadership, {uB}), nil)
        -- A1 isn't affected
        t.assert_equals(B1:eval(q_leadership, {uA}), uA1)
    end)

    -- A1 still thinks B1 is a leader
    t.assert_equals(A1:eval(q_leadership, {uB}), uB1)

    -- A1 is a single-instance replicaset and never goes ro
    t.assert_equals(A1:eval(q_leadership, {uA}), uA1)
    t.assert_equals(A1:eval(q_is_vclockkeeper), false)
    t.assert_equals(A1:eval(q_readonliness), false)

    -- Everything is back to normal
    g.state_provider:start()

    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
    end)
    B2:start()
    g.cluster:wait_until_healthy()
end)

local function test_retry_promotion_from_cfg()
    B1:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        local role = require('mymodule-permanent')
        local apply_config, promote = role.apply_config, box.ctl.promote
        local timeout = vars.options.WAITLSN_TIMEOUT
        local calls = {attempts = 0, roles = {}}
        rawset(_G, 'retry_calls', calls)
        role.apply_config = function(conf, opts)
            table.insert(calls.roles, opts.is_master)
            if opts.is_master then
                role.apply_config = apply_config
            end
            return apply_config(conf, opts)
        end
        box.ctl.promote = function()
            calls.attempts = calls.attempts + 1
            if calls.attempts == 1 then
                calls.fencing = vars.fencing_fiber:id()
                calls.count = vars.failover_trigger_cnt
                vars.options.WAITLSN_TIMEOUT = 0.1
                error({code = box.error.NO_ELECTION_QUORUM})
            elseif calls.attempts == 2 then
                vars.failover_suppressed = true
                error({code = box.error.NO_ELECTION_QUORUM})
            end
            vars.options.WAITLSN_TIMEOUT = timeout
            box.ctl.promote = promote
            return promote()
        end
    ]])
    A1:eval(q_set_fencing_params, {0.2, 1})

    -- Let the scheduled task wake up while promotion is suppressed.
    helpers.retrying({}, function()
        t.assert_equals(B1:eval('return retry_calls.attempts'), 2)
    end)
    B1:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        local _, task = next(vars.schedule)
        local csw = task:csw()
        require('luatest.helpers').retrying({}, function()
            assert(task:csw() > csw)
        end)
        vars.failover_suppressed = false
    ]])
    helpers.retrying({}, function()
        t.assert_equals(B1:eval('return retry_calls.roles'), {false, true})
    end)
    local calls = B1:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        local calls = retry_calls
        rawset(_G, 'retry_calls', nil)
        assert(calls.fencing == vars.fencing_fiber:id())
        assert(calls.count == vars.failover_trigger_cnt)
        return calls
    ]])
    t.assert_equals(calls.attempts, 3)
end

g_manual_stateboard.test_retry_promotion_from_cfg = test_retry_promotion_from_cfg
g_manual_etcd2.test_retry_promotion_from_cfg = test_retry_promotion_from_cfg

local function test_appointment_during_cfg(g)
    B1:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        local promote = box.ctl.promote
        box.ctl.promote = function()
            box.ctl.promote = promote
            rawset(_G, 'promoting', true)
            require('luatest.helpers').retrying({}, function()
                assert(next(vars.schedule))
            end)
            rawset(_G, 'appointment_task', next(vars.schedule))
            error({code = box.error.NO_ELECTION_QUORUM})
        end
    ]])
    local config = A1:eval(q_set_fencing_params, {0.3, 1}, {is_async = true})
    helpers.retrying({}, function()
        t.assert(B1:eval("return rawget(_G, 'promoting')"))
    end)
    t.assert(g.session:set_leaders({{uB, uB2}}))
    t.assert(config:wait_result(10))
    helpers.retrying({timeout = 15}, function()
        t.assert_equals(B2:eval(q_readonliness), false)
    end)
    -- The failed cfg promotion must not replace the newer appointment.
    B1:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        assert(next(vars.schedule) == appointment_task)
        assert(next(vars.schedule, appointment_task) == nil)
        rawset(_G, 'promoting', nil)
        rawset(_G, 'appointment_task', nil)
    ]])
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({timeout = 15}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
end

g_manual_stateboard.test_appointment_during_cfg = test_appointment_during_cfg
g_manual_etcd2.test_appointment_during_cfg = test_appointment_during_cfg

-- With election_mode="manual" fencing must also revoke the raft leadership,
-- otherwise the isolated leader keeps an unfrozen synchro queue and rolls its
-- pending tail back as soon as replication_synchro_timeout expires. The new
-- leader's PROMOTE then references already rolled back lsn-s and is rejected
-- with ER_SPLIT_BRAIN (a request mentioning future lsn).
local function add_synchro(name, fn)
    g_synchro_stateboard[name] = fn
    g_synchro_etcd2[name] = fn
end

local function test_fencing_with_pending_write(g, quorum)
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
        t.assert_equals(B1:eval(q_readonliness), false)
    end)

    A1:eval(q_set_fencing_params, {0.1, 0.1})

    local prev_quorum = B1:eval('return box.cfg.replication_synchro_quorum')
    B1:eval([[
        local space = box.schema.space.create('fencing_sync', {
            is_sync = true,
            if_not_exists = true,
        })
        space:create_index('pk', {if_not_exists = true})
        box.cfg{replication_synchro_timeout = 3, replication_synchro_quorum = ...}
    ]], {quorum})

    -- Both replicas are down, the synchro quorum is unreachable,
    -- so the transaction stays pending in the synchro queue
    B2:stop()
    B3:stop()
    local pending = B1:eval("box.space.fencing_sync:replace{1, 'pending'}; return true",
        {}, {is_async = true})
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_synchro_state).queue_len, 1)
    end)

    -- Fencing is triggered
    g.state_provider:stop()
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B1:eval(q_leadership, {uB}), nil)
    end)

    if quorum == 3 then
        -- Two peers cannot form a quorum. The old leader keeps the queue
        -- and rolls the pending transaction back despite being read-only.
        local _, err = pending:wait_result(5)
        t.assert_equals(err.code, box.error.SYNC_QUORUM_TIMEOUT)
        local state = B1:eval(q_synchro_state)
        t.assert_equals(state.election_state, 'leader')
        t.assert_equals(state.queue_owner, state.id)
        t.assert_equals(state.queue_len, 0)
    else
        helpers.retrying({}, function()
            local state = B1:eval(q_synchro_state)
            t.assert_equals(state.election_state, 'follower')
            t.assert_equals(state.ro_reason, 'election')
            -- The queue is still ours until a PROMOTE with a quorum.
            t.assert_equals(state.queue_owner, state.id)
        end)

        -- The frozen queue outlives replication_synchro_timeout
        local timeout = B1:eval('return box.cfg.replication_synchro_timeout')
        pending:wait_result(timeout)
        t.assert_not(pending:is_ready())
        t.assert_equals(B1:eval(q_synchro_state).queue_len, 1)
    end

    B1:eval('box.cfg{replication_synchro_quorum = ...}', {prev_quorum})
    g.state_provider:start()
    if quorum == 2 then
        helpers.retrying({timeout = 30}, function()
            t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
            t.assert_equals(B1:eval(q_readonliness), true)
            t.assert(B1:grep_log('Failed to promote: Not enough peers connected', nil, {
                filename = fio.pathjoin(g.datadir, 'B1.log'),
            }))
        end)
    end
    B2:start()
    B3:start()
    helpers.retrying({timeout = 30}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
    g.cluster:wait_until_healthy()
    if quorum == 2 then
        t.assert_equals(assert(pending:wait_result(5)), {true})
    end
end

add_synchro('test_fencing_freezes_synchro_queue', function(g)
    test_fencing_with_pending_write(g, 2)
end)

add_synchro('test_fencing_without_enough_replicas', function(g)
    test_fencing_with_pending_write(g, 3)
end)

add_synchro('test_reappointment_during_demote', function(g)
    A1:eval(q_set_fencing_params, {0.1, 0.1})
    B1:eval([[
        local fiber = require('fiber')
        local demote, promote = box.ctl.demote, box.ctl.promote
        local gate = fiber.channel(1)
        local calls = {}
        rawset(_G, 'demote_calls', calls)
        rawset(_G, 'demote_gate', gate)
        box.ctl.demote = function()
            table.insert(calls, 'demote')
            if #calls == 1 then
                error('transient demote error')
            end
            assert(gate:get(30))
            demote()
            table.insert(calls, 'demoted')
            box.ctl.demote = demote
        end
        box.ctl.promote = function()
            table.insert(calls, 'promote')
            box.ctl.promote = promote
            return promote()
        end
    ]])
    B3:stop()
    g.state_provider:stop()
    helpers.retrying({timeout = 20}, function()
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B1:eval('return demote_calls'), {'demote', 'demote'})
    end)
    g.state_provider:start()
    helpers.retrying({timeout = 30}, function()
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
    end)
    B1:eval('demote_gate:put(true)')
    helpers.retrying({timeout = 30}, function()
        t.assert_equals(B1:eval('return demote_calls'), {'demote', 'demote', 'demoted', 'promote'})
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
    B1:eval("rawset(_G, 'demote_gate', nil); rawset(_G, 'demote_calls', nil)")
    B3:start()
    g.cluster:wait_until_healthy()
end)

-- An isolated leader must hand the synchro queue over cleanly: replication is
-- broken while the instances are alive, the leadership moves to another
-- instance, and once the replication is back everything has to converge
-- without ER_SPLIT_BRAIN. B3 is unelectable but still counts towards the quorum.
local function test_isolated_leader_hands_over_synchro_queue(g, use_fencing)
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
        t.assert_equals(B1:eval(q_readonliness), false)
    end)

    B1:eval([[
        local space = box.schema.space.create('fencing_sync', {
            is_sync = true,
            if_not_exists = true,
        })
        space:create_index('pk', {if_not_exists = true})
        space:replace{1, 'committed'}
        box.cfg{replication_synchro_timeout = 3}
    ]])

    B1:eval([[assert(require('cartridge.lua-api.topology').set_unelectable_servers({...}))]], {uB3})
    A1:eval(q_set_fencing_params, {0.1, 0.1})

    local replication = B1:eval('return box.cfg.replication')
    local majority = {replication[2], replication[3]}
    local master_socket = fio.pathjoin(g.datadir, 'master.sock')
    local proxy_socket = fio.pathjoin(g.datadir, 'replica.sock')
    local listen = B1:eval('return box.cfg.listen')
    B1:eval('box.cfg{listen = {...}, replication = {}}', {listen, master_socket})
    local block_ack = false
    local proxy = t.replica_proxy:new({
        client_socket_path = proxy_socket,
        server_socket_path = master_socket,
        process_client = {func = function(conn, data)
            if not block_ack then
                conn:forward_to_server(data)
            end
        end},
    })
    t.assert(proxy:start())
    B3:eval('box.cfg{replication = ...}', {majority})
    B2:eval([[
        local majority, socket = ...
        table.insert(majority, assert(require('cartridge.pool').format_uri(socket)))
        box.cfg{replication = majority}
    ]], {majority, proxy_socket})
    local b1_id = B1:eval('return box.info.id')
    helpers.retrying({}, function()
        t.assert_equals(B2:eval('return box.info.replication[...].upstream.status', {b1_id}), 'follow')
    end)

    -- Deliver the row to B2 without letting its ACK reach B1.
    block_ack = true
    local value = use_fencing and 'fenced' or 'isolated'
    local pending = B1:eval('box.space.fencing_sync:replace{2, ...}; return true',
        {value}, {is_async = true})
    helpers.retrying({}, function()
        t.assert_equals(B2:eval(q_synchro_state).queue_len, 1)
        t.assert_equals(B1:eval(q_synchro_state).queue_len, 1)
    end)
    B2:eval('box.cfg{replication = ...}', {majority})
    proxy:stop()
    B1:eval('box.cfg{listen = ...}', {listen})

    if use_fencing then
        B1:eval([[
            local vars = require('cartridge.vars').new('cartridge.failover')
            local client = vars.client
            local membership = require('membership')
            local uri = vars.clusterwide_config:get_readonly('topology').servers[...].uri
            local check_quorum = client.check_quorum
            local get_member = membership.get_member
            client.check_quorum = function() return false end
            membership.get_member = function(member_uri)
                if member_uri ~= uri then
                    return get_member(member_uri)
                end
            end
            rawset(_G, 'restore_fencing_connections', function()
                client.check_quorum = check_quorum
                membership.get_member = get_member
            end)
        ]], {uB2})
        helpers.retrying({}, function()
            t.assert_equals(B1:eval(q_leadership, {uB}), nil)
            t.assert_equals(B1:eval(q_readonliness), true)
        end)
    end

    -- The leadership moves away while B1 is isolated
    t.assert(g.session:set_vclockkeeper(uB, uB2))
    t.assert(g.session:set_leaders({{uB, uB2}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_leadership, {uB}), uB2)
        t.assert_equals(B1:eval(q_readonliness), true)
    end)

    -- The new leader takes over within its own majority
    helpers.retrying({timeout = 30}, function()
        t.assert_equals(B2:eval(q_readonliness), false)
    end)
    B2:eval([[box.space.fencing_sync:replace{3, 'by-new-leader'}]])

    if use_fencing then
        B1:eval('restore_fencing_connections(); restore_fencing_connections = nil')
    end

    -- Keep B1 isolated past its rollback deadline before it sees B2's PROMOTE.
    local timeout = B1:eval('return box.cfg.replication_synchro_timeout')
    pending:wait_result(timeout)

    -- The replication is back
    B1:eval('box.cfg{replication = ...}', {replication})
    B2:eval('box.cfg{replication = ...}', {replication})
    B3:eval('box.cfg{replication = ...}', {replication})

    helpers.retrying({timeout = 30}, function()
        local b2_id = B2:eval(q_synchro_state).id
        local upstream = B1:eval('return box.info.replication[...].upstream', {b2_id})
        t.assert_equals(upstream.status, 'follow', upstream.message)
        local state = B1:eval(q_synchro_state)
        t.assert_equals(state.queue_owner, b2_id)
        t.assert_equals(state.queue_len, 0)
        local rows = B2:eval('return box.space.fencing_sync:select()')
        t.assert_equals(B1:eval('return box.space.fencing_sync:select()'), rows)
        t.assert_equals(B3:eval('return box.space.fencing_sync:select()'), rows)
    end)

    t.assert_equals(assert(pending:wait_result(5)), {true})
    t.assert_equals(B2:eval('return box.space.fencing_sync:get{2}:totable()'), {2, value})

    B2:eval([[assert(require('cartridge.lua-api.topology').set_electable_servers({...}))]], {uB3})

    -- Everything is back to normal
    t.assert(g.session:set_vclockkeeper(uB, uB1))
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({timeout = 30}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
    g.cluster:wait_until_healthy()
end

add_synchro('test_isolated_leader_hands_over_synchro_queue', function(g)
    test_isolated_leader_hands_over_synchro_queue(g, false)
end)

add_synchro('test_fenced_leader_hands_over_synchro_queue', function(g)
    test_isolated_leader_hands_over_synchro_queue(g, true)
end)

add_synchro('test_fencing_timeout_vs_synchro_timeout', function(g)
    -- A1 is a single-instance replicaset, so fencing never runs there.
    local timeout = A1:eval('return box.cfg.replication_synchro_timeout')
    A1:eval('box.cfg{replication_synchro_timeout = 1}')
    local logfile = fio.pathjoin(g.datadir, 'B1.log')
    local function check(synchro_timeout, pause, timeout, expected)
        B1:eval('box.cfg{replication_synchro_timeout = ...}', {synchro_timeout})

        -- Only inspect messages emitted by this configuration change.
        local offset = fio.stat(logfile).size
        A1:eval(q_set_fencing_params, {pause, timeout})
        local bytes = fio.stat(logfile).size - offset
        local warning = B1:grep_log('W> .*needs fencing to actuate', bytes, {filename = logfile})
        t.assert_equals(warning ~= nil, expected)

        helpers.retrying({}, function()
            local issues = helpers.list_cluster_issues(A1)
            if not expected then
                t.assert_equals(issues, {})
                return
            end
            t.assert_equals(#issues, 1)
            t.assert_equals(issues[1].topic, 'failover')
            t.assert_equals(issues[1].level, 'warning')
            t.assert_equals(issues[1].instance_uuid, uB1)
            t.assert_equals(issues[1].replicaset_uuid, uB)
            t.assert_str_contains(issues[1].message, 'needs fencing to actuate')
        end)
    end

    check(2, 0.5, 1.5, true)
    check(4, 1, 2, false)
    check(1, 0.5, 1.5, true)
    -- A direct box.cfg change updates the issue without reapplying failover.
    B1:eval('box.cfg{replication_synchro_timeout = 4}')
    helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(A1), {})
    end)
    check(math.huge, 1, 2, false)
    A1:eval('box.cfg{replication_synchro_timeout = ...}', {timeout})
end)
