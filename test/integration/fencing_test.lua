local fio = require('fio')
local t = require('luatest')
local helpers = require('test.helper')

local etcd2_client = require('cartridge.etcd2-client')
local stateboard_client = require('cartridge.stateboard-client')

local g_etcd2 = t.group('integration.fencing.etcd2')
local g_stateboard = t.group('integration.fencing.stateboard')
local g_manual_etcd2 = t.group('integration.fencing.manual_election.etcd2')
local g_manual_stateboard = t.group('integration.fencing.manual_election.stateboard')

local manual_env = {
    TARANTOOL_ELECTION_MODE = 'manual',
    TARANTOOL_ELECTION_FENCING_MODE = 'off',
}

local uA = helpers.uuid('a')
local uB = helpers.uuid('b')
local uA1 = helpers.uuid('a', 1, 1)
local uB1 = helpers.uuid('b', 1, 1)
local uB2 = helpers.uuid('b', 2, 2)
local A1
local B1
local B2

local function setup_cluster(g, opts)
    opts = opts or {}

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
            servers = {
                {alias = 'B1', instance_uuid = uB1},
                {alias = 'B2', instance_uuid = uB2},
            },
        }},
    })

    g.cluster:start()
    A1 = g.cluster:server('A1')
    B1 = g.cluster:server('B1')
    B2 = g.cluster:server('B2')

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

g_etcd2.before_each(function() before_each(g_etcd2) end)
g_stateboard.before_each(function() before_each(g_stateboard) end)
g_manual_etcd2.before_each(function() before_each(g_manual_etcd2) end)
g_manual_stateboard.before_each(function() before_each(g_manual_stateboard) end)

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
