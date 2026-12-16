local fio = require('fio')
local t = require('luatest')
local helpers = require('test.helper')

local etcd2_client = require('cartridge.etcd2-client')
local stateboard_client = require('cartridge.stateboard-client')

local g_etcd2 = t.group('integration.switchover.etcd2')
local g_stateboard = t.group('integration.switchover.stateboard')
local g_stateboard_vshard = t.group('integration.switchover.vshard.stateboard')
local g_manual_etcd2 = t.group('integration.switchover.manual_election.etcd2')
local g_manual_stateboard = t.group('integration.switchover.manual_election.stateboard')
local g_manual_quorum_etcd2 = t.group('integration.switchover.manual_election_quorum.etcd2')
local g_manual_quorum_stateboard = t.group('integration.switchover.manual_election_quorum.stateboard')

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
    local b_servers = {
        {alias = 'B1', instance_uuid = uB1},
        {alias = 'B2', instance_uuid = uB2},
    }

    if opts.with_b3 then
        table.insert(b_servers, {alias = 'B3', instance_uuid = uB3})
    end

    g.cluster = helpers.Cluster:new({
        datadir = g.datadir,
        use_vshard = opts.with_vshard or false,
        server_command = helpers.entrypoint('srv_basic'),
        cookie = helpers.random_cookie(),
        env = helpers.merge_env({}, opts.extra_env or {}),
        replicasets = {{
            uuid = uA,
            roles = opts.with_vshard and {'vshard-router'} or {},
            servers = {{alias = 'A1', instance_uuid = uA1}},
        }, {
            uuid = uB,
            roles = opts.with_vshard and {'vshard-storage'} or {},
            servers = b_servers,
        }},
    })

    g.cluster:start()
    A1 = g.cluster:server('A1')
    B1 = g.cluster:server('B1')
    B2 = g.cluster:server('B2')
    B3 = opts.with_b3 and g.cluster:server('B3') or nil
end

local function setup_stateboard_group(g, opts)
    opts = opts or {}

    if opts.require_manual_election then
        t.skip_if(not helpers.tarantool_supports_election_fencing_mode(),
            'Manual election release-1 tests require election_fencing_mode support')
    end

    g.is_etcd2 = false
    g.with_vshard = opts.with_vshard
    g.datadir = fio.tempdir()

    fio.mktree(fio.pathjoin(g.datadir, 'stateboard'))
    g.kvpassword = helpers.random_cookie()
    g.state_provider = helpers.Stateboard:new({
        command = helpers.entrypoint('srv_stateboard'),
        workdir = fio.pathjoin(g.datadir, 'stateboard'),
        net_box_port = opts.net_box_port or 14401,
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
        with_b3 = opts.with_b3,
        with_vshard = opts.with_vshard,
    })

    B1:call('box.schema.sequence.create', {'test'})
    B1:call('package.loaded.cartridge.failover_set_params', {{
        mode = 'stateful',
        state_provider = 'tarantool',
        tarantool_params = {
            uri = g.state_provider.net_box_uri,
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

    g.is_etcd2 = true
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
        lock_delay = opts.lock_delay,
        username = '',
        password = '',
        request_timeout = 1,
    })

    setup_cluster(g, {
        extra_env = opts.extra_env,
        with_b3 = opts.with_b3,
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
                lock_delay = opts.lock_delay,
            },
        }}
    ))
end

local function after_all(g)
    g.cluster:stop()
    g.state_provider:stop()
    fio.rmtree(g.state_provider.workdir)
    fio.rmtree(g.datadir)
end

local function before_each(g)
    g.session = g.client:get_session()
    helpers.retrying({}, function()
        t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
    end)
    t.assert(g.session:set_leaders({{uA, uA1}, {uB, uB1}}, {force = true}))

    helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(A1), {})
    end)
end

local function after_each(g)
    for _, srv in pairs(g.cluster.servers) do
        srv.process:kill('CONT')
    end
    g.client:drop_session()
end

local regular_groups = {g_stateboard, g_etcd2}
local manual_groups = {g_manual_stateboard, g_manual_etcd2}
local manual_quorum_groups = {
    g_manual_quorum_stateboard,
    g_manual_quorum_etcd2,
}

local group_setups = {
    {
        group = g_stateboard_vshard,
        setup = setup_stateboard_group,
        opts = {net_box_port = 14421, with_vshard = true},
    },
    {
        group = g_stateboard,
        setup = setup_stateboard_group,
    },
    {
        group = g_etcd2,
        setup = setup_etcd2_group,
        opts = {
            lock_delay = 5,
            peer_url = 'http://127.0.0.1:17001',
            prefix = 'switchover_test',
            uri = 'http://127.0.0.1:14001',
        },
    },
    {
        group = g_manual_stateboard,
        setup = setup_stateboard_group,
        opts = {
            extra_env = manual_env,
            require_manual_election = true,
        },
    },
    {
        group = g_manual_quorum_stateboard,
        setup = setup_stateboard_group,
        opts = {
            extra_env = manual_env,
            net_box_port = 14411,
            require_manual_election = true,
            with_b3 = true,
        },
    },
    {
        group = g_manual_etcd2,
        setup = setup_etcd2_group,
        opts = {
            extra_env = manual_env,
            lock_delay = 5,
            peer_url = 'http://127.0.0.1:17011',
            prefix = 'switchover_manual_test',
            require_manual_election = true,
            uri = 'http://127.0.0.1:14011',
        },
    },
    {
        group = g_manual_quorum_etcd2,
        setup = setup_etcd2_group,
        opts = {
            extra_env = manual_env,
            lock_delay = 5,
            peer_url = 'http://127.0.0.1:17012',
            prefix = 'switchover_manual_quorum_test',
            require_manual_election = true,
            uri = 'http://127.0.0.1:14012',
            with_b3 = true,
        },
    },
}

for i = 1, #group_setups do
    local cfg = group_setups[i]

    cfg.group.before_all(function()
        cfg.setup(cfg.group, cfg.opts)
    end)

    cfg.group.after_all(function()
        after_all(cfg.group)
    end)

    cfg.group.before_each(function()
        before_each(cfg.group)
    end)

    cfg.group.after_each(function()
        after_each(cfg.group)
    end)
end

local q_readonliness = "return box.info.ro"
local q_set_wait_lsn_timeout = [[
    local vars = require('cartridge.vars').new('cartridge.failover')
    vars.options.WAITLSN_TIMEOUT = ...
]]
local q_is_vclockkeeper = [[
    local failover = require('cartridge.failover')
    return failover.is_vclockkeeper()
]]
local q_leadership = [[
    local failover = require('cartridge.failover')
    return failover.get_active_leaders()[...]
]]

local function register_test(groups, name, fn)
    for i = 1, #groups do
        groups[i][name] = fn
    end
end

local function add(name, fn)
    register_test(regular_groups, name, fn)
    register_test(manual_groups, name, fn)
end

local function add_without_manual(name, fn)
    register_test(regular_groups, name, fn)
end

local function add_with_manual_quorum(name, fn, quorum_fn)
    add_without_manual(name, fn)
    register_test(manual_quorum_groups, name, quorum_fn)
end

function g_etcd2.test_caches_appointment_without_leader()
    B2:exec(function(replicaset_uuid)
        local vars = require('cartridge.vars').new('cartridge.failover')
        vars.cache.active_leaders[replicaset_uuid] = nil
    end, {uA})

    t.assert(g_etcd2.session:set_leaders({{uA}}))
    local ok, err = pcall(helpers.retrying, {}, function()
        t.assert_equals(B2:exec(function(replicaset_uuid)
            local leader = require('cartridge.failover').get_active_leaders()[replicaset_uuid]
            return leader and leader == nil
        end, {uA}), true)
    end)
    t.assert(g_etcd2.session:set_leaders({{uA, uA1}}, {force = true}))
    t.assert(ok, err)
end

add('test_2pc_forceful', function(g)
    -- Testing scenario:
    -- 1. Promote B1 as a leader
    -- 2. An attempt to constitute_oneself fails
    -- 3. Trigger apply_config
    -- 4. An attempt to constitute_oneself still fails
    -- 5. Manually set B1 as vclockkeeper
    -- 6. Expect it to become rw

    -- Prevent wait_lsn from accomplishing successfully
    t.assert(g.session:set_leaders({{uB, 'nobody'}}, {force = true}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_leadership, {uB}), 'nobody')
    end)

    t.assert_equals(B1:eval(q_readonliness), true)
    t.assert_equals(B1:eval(q_is_vclockkeeper), false)

    -- Promote B1
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
    end)
    t.assert_equals(B1:eval(q_readonliness), true)
    t.assert_equals(B1:eval(q_is_vclockkeeper), false)

    A1:eval(q_set_wait_lsn_timeout, {0.1})

    -- Trigger apply_config
    -- An attempt to constitute_oneself fails
    local ok, err = B1:eval([[
        local confapplier = require('cartridge.confapplier')
        local active_config = confapplier.get_active_config()
        require('log').warn('Triggering apply_config')
        return confapplier.apply_config(active_config)
    ]])

    -- Applying configuration succeeds
    t.assert_equals({ok, err}, {true, nil})

    -- But B1 still waits LSN from "nobody" (forever)
    t.assert_equals(B1:eval(q_readonliness), true)
    t.assert_equals(B1:eval(q_is_vclockkeeper), false)
    t.assert_items_equals(
        helpers.list_cluster_issues(B1),
        {{
            level = "warning",
            topic = "switchover",
            instance_uuid = uB1,
            replicaset_uuid = uB,
            message = "Consistency on " .. B1.advertise_uri ..
                " (B1) isn't reached yet",
        }}
    )

    -- Manually set B1 as vclockkeeper
    t.assert(g.session:set_leaders({{uB, uB1}}, {force = true}))

    -- Expect it to become rw
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
    end)
end)

local function test_2pc_during_wait_lsn(g, paused)
    local candidate = B2
    if paused then
        -- Make the topology's first instance a candidate for switchover.
        t.assert(g.session:set_leaders({{uB, uB2}}))
        helpers.retrying({}, function()
            t.assert_equals(B1:eval(q_readonliness), true)
            t.assert_equals(B2:eval(q_readonliness), false)
        end)
        g.client:drop_session()
        g.session = g.client:get_session()
        helpers.retrying({}, function()
            t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
        end)
        candidate = B1
    end
    candidate:exec(function()
        local fiber = require('fiber')
        local utils = require('cartridge.utils')
        local wait_lsn = utils.wait_lsn
        local release = fiber.channel(1)
        _G.test_failover.wait_lsn_release = release
        _G.test_failover.wait_lsn_restore = wait_lsn
        utils.wait_lsn = function(...)
            utils.wait_lsn = wait_lsn
            _G.test_failover.wait_lsn_fiber = fiber.self()
            release:get(10)
            return wait_lsn(...)
        end
    end)

    local ok, err = pcall(function()
        t.assert(g.session:set_leaders({{uB, candidate.instance_uuid}}))
        helpers.retrying({}, function()
            t.assert(candidate:eval('return _G.test_failover.wait_lsn_fiber ~= nil'))
        end)
        local q_state = [[return require('cartridge.confapplier').get_state()]]
        helpers.retrying({}, function()
            t.assert_equals(A1:eval(q_state), 'RolesConfigured')
            t.assert_equals(B1:eval(q_state), 'RolesConfigured')
            t.assert_equals(B2:eval(q_state), 'RolesConfigured')
        end)
        if paused then
            candidate:call('__cartridge_failover_pause')
        end
        t.assert(A1:call('package.loaded.cartridge.failover_set_params', {{mode = 'disabled'}}))
        t.assert_equals(B1:eval('return box.cfg.read_only'), false)
        t.assert_equals(candidate:eval(q_leadership, {uB}), uB1)
        helpers.retrying({}, function()
            t.assert_equals(B1:eval(q_readonliness), false)
            t.assert_equals(B2:eval(q_readonliness), true)
            local status = candidate:eval('return _G.test_failover.wait_lsn_fiber:status()')
            t.assert_equals(status, 'dead')
        end)
    end)
    candidate:exec(function()
        _G.__cartridge_failover_resume()
        require('cartridge.utils').wait_lsn = _G.test_failover.wait_lsn_restore
        _G.test_failover.wait_lsn_release:put(true, 0)
        _G.test_failover.wait_lsn_release = nil
        _G.test_failover.wait_lsn_restore = nil
        _G.test_failover.wait_lsn_fiber = nil
    end)

    -- Restore the original appointment before reenabling stateful failover.
    g.client:drop_session()
    g.session = g.client:get_session()
    helpers.retrying({}, function()
        t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
    end)
    t.assert(g.session:set_leaders({{uB, uB1}}, {force = true}))
    local params = A1:call('package.loaded.cartridge.failover_get_params')
    if params.mode == 'disabled' then
        t.assert(A1:call('package.loaded.cartridge.failover_set_params', {{mode = 'stateful'}}))
    end
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B2:eval(q_readonliness), true)
    end)
    t.assert(ok, err)
end

add_without_manual('test_2pc_during_wait_lsn', function(g)
    test_2pc_during_wait_lsn(g, false)
end)

add_without_manual('test_disable_during_paused_activation', function(g)
    test_2pc_during_wait_lsn(g, true)
end)

local function test_promotion_forceful(g, opts)
    opts = opts or {}

   -- Scenario:
    -- 1. B1 is a leader and a vclockkeeper
    -- 2. B2 gets promoted but can't accomplish wait_lsn
    -- 3. B2 becomes a vclockkeeper through a force promotion

    B2:eval(q_set_wait_lsn_timeout, {0.2})
    t.assert_equals(B2:eval(q_leadership, {uB}), uB1)
    t.assert_equals(B2:eval(q_readonliness), true)

    -- Prevent wait_lsn from accomplishing successfully
    B1.process:kill('STOP')

    t.assert(g.session:set_leaders({{uB, uB2}}))
    t.assert_error_msg_equals("timed out",
        function() B2:call('box.ctl.wait_rw', {0.1}) end
    )

    -- B2 stucks on wait_lsn
    t.assert_equals(B2:eval(q_leadership, {uB}), uB2)
    t.assert_equals(B2:eval(q_readonliness), true)
    t.assert_equals(B2:eval(q_is_vclockkeeper), false)
        t.assert_covers(g.session:get_vclockkeeper(uB), {
        replicaset_uuid = uB,
        instance_uuid = uB1,
    })

    -- Manually set B2 as vclockkeeper
    t.assert(g.session:set_leaders({{uB, uB2}}, {force = true}))

    -- Expect it to become rw
    helpers.retrying({}, function()
        t.assert_equals(B2:eval(q_readonliness), false)
        t.assert_equals(B2:eval(q_is_vclockkeeper), true)
        if opts.expect_b3 then
            t.assert_equals(B3:eval(q_readonliness), true)
        end
    end)

    -- Revert all hacks in fixtures
    B1.process:kill('CONT')
    helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(A1), {})
    end)
end

add_with_manual_quorum('test_promotion_forceful',
    test_promotion_forceful,
    function(g)
        test_promotion_forceful(g, {expect_b3 = true})
    end
)

add('test_promotion_abortion', function(g)
    -- Scenario:
    -- 1. B1 is a leader and a vclockkeeper
    -- 2. B2 gets promoted but can't accomplish wait_lsn
    -- 3. B1 is promoted back

    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
        t.assert_equals(B2:eval(q_is_vclockkeeper), false)
    end)

    -- Protect B2 from becoming rw
    helpers.protect_from_rw(B2)

    -- Prevent wait_lsn from accomplishing successfully
    B2:eval([[
        _r = box.cfg.replication
        box.cfg({replication = {}})
    ]])
    helpers.retrying({}, function()
        B1:call('box.sequence.test:next')
    end)

    -- Promote B2
    t.assert(g.session:set_leaders({{uB, uB2}}))
    t.assert_error_msg_equals("timed out",
        function() B2:call('box.ctl.wait_rw', {0.2}) end
    )

    t.assert_equals(B1:eval(q_leadership, {uB}), uB2)
    t.assert_equals(B2:eval(q_leadership, {uB}), uB2)
    t.assert_equals(B1:eval(q_readonliness), true)
    t.assert_equals(B2:eval(q_readonliness), true)
    t.assert_equals(B1:eval(q_is_vclockkeeper), false)
    t.assert_equals(B1:eval(q_is_vclockkeeper), false)
    t.assert_covers(g.session:get_vclockkeeper(uB), {
        replicaset_uuid = uB,
        instance_uuid = uB1,
    })
    t.assert_items_equals(
        helpers.list_cluster_issues(A1),
        {{
            level = "warning",
            topic = "switchover",
            instance_uuid = uB2,
            replicaset_uuid = uB,
            message = "Consistency on " .. B2.advertise_uri ..
                " (B2) isn't reached yet",
        }, {
            level = "critical",
            topic = "replication",
            instance_uuid = uB2,
            replicaset_uuid = uB,
            message = "Replication" ..
                " from " .. B1.advertise_uri .. " (B1)" ..
                " to " .. B2.advertise_uri .. " (B2) isn't running",
        }}
    )
    t.assert_items_equals(
        helpers.get_suggestions(A1).restart_replication,
        {{uuid = uB2}}
    )

    -- Revert B1 leadership
    t.assert(g.session:set_leaders({{uB, uB1}}))

    -- Expect it to become rw
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B2:eval(q_readonliness), true)
    end)

    -- Revert all hacks in fixtures
    B2:eval('box.cfg({replication = _r})')
    t.assert_error_msg_equals("timed out",
        function() B2:call('box.ctl.wait_rw', {0.2}) end
    )

    helpers.unprotect(B2)
end)

add('test_promotion_late', function(g)
    -- Scenario:
    -- 1. B1 is a leader and a vclockkeeper
    -- 2. B2 gets promoted but can't accomplish wait_lsn
    -- 3. wait_lsn succeeds and B2 finally becomes a vclockkeeper
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
        t.assert_equals(B2:eval(q_is_vclockkeeper), false)
    end)

    -- Prevent wait_lsn from accomplishing successfully
    B2:eval([[
        _r = box.cfg.replication
        box.cfg({replication = {}})
    ]])
    helpers.retrying({}, function()
        B1:call('box.sequence.test:next')
    end)

    -- Promote B2
    t.assert(g.session:set_leaders({{uB, uB2}}))
    t.assert_error_msg_equals("timed out",
        function() B2:call('box.ctl.wait_rw', {0.1}) end
    )

    t.assert_equals(B1:eval(q_leadership, {uB}), uB2)
    t.assert_equals(B2:eval(q_leadership, {uB}), uB2)
    t.assert_equals(B1:eval(q_readonliness), true)
    t.assert_equals(B2:eval(q_readonliness), true)
    t.assert_covers(g.session:get_vclockkeeper(uB), {
        replicaset_uuid = uB,
        instance_uuid = uB1,
    })
    t.assert_items_equals(
        helpers.list_cluster_issues(A1),
        {{
            level = "warning",
            topic = "switchover",
            instance_uuid = uB2,
            replicaset_uuid = uB,
            message = "Consistency on " .. B2.advertise_uri ..
                " (B2) isn't reached yet",
        }, {
            level = "critical",
            topic = "replication",
            instance_uuid = uB2,
            replicaset_uuid = uB,
            message = "Replication" ..
                " from " .. B1.advertise_uri .. " (B1)" ..
                " to " .. B2.advertise_uri .. " (B2) isn't running",
        }}
    )

    -- Repair replication
    B2:eval('box.cfg({replication = _r})')

    -- Expect it to become rw
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B2:eval(q_readonliness), false)
    end)
end)

add('test_get_lsn_waits_for_activation', function(g)
    B2:exec(function()
        local fiber = require('fiber')
        local reached = fiber.channel(1)
        local resume = fiber.channel(1)

        if box.cfg.election_mode == 'manual' then
            local promote = box.ctl.promote
            rawset(box.ctl, 'promote', function(...)
                rawset(box.ctl, 'promote', promote)
                reached:put(true)
                assert(resume:get(10))
                return promote(...)
            end)
        else
            local session = require('cartridge.vars').new('cartridge.failover').client:get_session()
            local activate = session.activate
            session.activate = function(self, ...)
                local ok, err = activate(self, ...)
                if ok then
                    self.activate = activate
                    reached:put(true)
                    assert(resume:get(10))
                end
                return ok, err
            end
        end
        _G.test_failover.activation_reached = reached
        _G.test_failover.resume_activation = resume
    end)

    t.assert(g.session:set_leaders({{uB, uB2}}))
    local reached = B2:exec(function()
        local reached = _G.test_failover.activation_reached
        _G.test_failover.activation_reached = nil
        return reached:get(5)
    end)
    t.assert(reached)
    t.assert_equals(g.session:get_vclockkeeper(uB).instance_uuid, uB2)
    t.assert_equals(B2:eval(q_readonliness), true)

    local ok, err = pcall(B2.call, B2, '__cartridge_failover_get_lsn', {0.1})
    B2:exec(function()
        local resume = _G.test_failover.resume_activation
        _G.test_failover.resume_activation = nil
        resume:put(true)
    end)
    t.assert_equals(ok, false, err)
    helpers.retrying({}, function()
        t.assert_equals(B2:eval(q_readonliness), false)
    end)

    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
end)

register_test(manual_quorum_groups, 'test_switch_from_keeper_with_unready_queue', function(g)
    B2:exec(function()
        local promote = box.ctl.promote
        rawset(box.ctl, 'promote', function()
            rawset(box.ctl, 'promote', promote)
            promote()
            local synchro = box.info.synchro
            rawset(synchro.queue, 'term', 0)
            rawset(box.info, 'synchro', synchro)
        end)
    end)

    local ok, err = pcall(function()
        t.assert(g.session:set_leaders({{uB, uB2}}))
        helpers.retrying({}, function()
            t.assert(B2:eval([[return rawget(box.info, 'synchro') ~= nil]]))
            t.assert_equals(g.session:get_vclockkeeper(uB).instance_uuid, uB2)
            t.assert_equals(B2:eval(q_readonliness), true)
        end)

        -- A consistent nomination keeps B2 as keeper until B1 obtains its LSN.
        t.assert(g.session:set_leaders({{uB, uB1}}))
        helpers.retrying({}, function()
            t.assert_equals(B1:eval(q_readonliness), false)
            t.assert_equals(B2:eval(q_readonliness), true)
            t.assert_equals(g.session:get_vclockkeeper(uB).instance_uuid, uB1)
        end)
    end)
    B2:exec(function() rawset(box.info, 'synchro', nil) end)
    t.assert(ok, err)
end)

register_test(manual_groups, 'test_retired_leader_keeps_queue_without_independent_quorum', function(g)
    helpers.retrying({}, function() t.assert_equals(B1:eval(q_readonliness), false) end)
    local quorum = B1:eval('return box.cfg.replication_synchro_quorum')
    B1:eval('box.cfg({replication_synchro_quorum = 2})')

    local ok, err = pcall(function()
        t.assert(g.session:set_leaders({{uB, 'nobody'}}))
        helpers.retrying({}, function()
            t.assert_equals(B1:eval(q_leadership, {uB}), 'nobody')
            t.assert_equals(B1:eval(q_readonliness), true)
            t.assert_equals(B1:eval([[return box.info.election.state]]), 'leader')
            t.assert_equals(B1:eval([[return box.info.synchro.queue.owner == box.info.id]]), true)
        end)
    end)

    B1:eval('box.cfg({replication_synchro_quorum = ...})', {quorum})
    t.assert(g.session:set_leaders({{uB, uB1}}))
    t.assert(ok, err)
end)

register_test(manual_groups, 'test_activation_waits_for_synchro_queue', function(g)
    B2:exec(function()
        local promote = box.ctl.promote
        rawset(box.ctl, 'promote', function()
            rawset(box.ctl, 'promote', promote)
            promote()
            local synchro = box.info.synchro
            rawset(synchro.queue, 'term', 0)
            rawset(box.info, 'synchro', synchro)
        end)
    end)

    local ok, err = pcall(function()
        t.assert(g.session:set_leaders({{uB, uB2}}))
        helpers.retrying({}, function()
            t.assert(B2:eval([[return rawget(box.info, 'synchro') ~= nil]]))
        end)
        t.assert_equals(B2:eval('return box.cfg.read_only'), true)
        t.assert_equals(B2:exec(function()
            local failover = require('cartridge.failover')
            local vshard_utils = require('cartridge.vshard-utils')
            return {
                is_rw = failover.is_rw(),
                is_leader = failover.is_leader(),
                vshard_ro = vshard_utils.get_vshard_config('default', {vshard = {}}).read_only,
            }
        end), {is_rw = false, is_leader = false, vshard_ro = true})

        local reported, lsn = pcall(B2.call, B2, '__cartridge_failover_get_lsn', {0.1})
        t.assert_equals(reported, false, lsn)
    end)
    B2:exec(function() rawset(box.info, 'synchro', nil) end)
    t.assert(ok, err)

    helpers.retrying({}, function()
        t.assert_equals(B2:eval(q_readonliness), false)
    end)
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
end)

add('test_activation_rejects_delayed_reply', function(g)
    B2:exec(function()
        local fiber = require('fiber')
        local client = require('cartridge.vars').new('cartridge.failover').client
        local session = client:get_session()
        local activate = session.activate
        local promote = box.ctl.promote
        _G.test_failover.promote_calls = 0
        if promote ~= nil then
            rawset(box.ctl, 'promote', function(...)
                _G.test_failover.promote_calls = _G.test_failover.promote_calls + 1
                return promote(...)
            end)
        end
        local longpoll = client.longpoll
        local reached, resume, watch = fiber.channel(2), fiber.channel(2), fiber.channel(1)
        local hold_watch, count = false, 0
        client.longpoll = function(self, ...)
            local leaders, err, revisions = longpoll(self, ...)
            if hold_watch then
                assert(watch:get(10), 'Watch was not resumed')
            end
            return leaders, err, revisions
        end
        session.activate = function(self, rs, instance, appointment, vclock)
            assert(box.cfg.read_only)
            hold_watch = true
            local ok, err = activate(self, rs, instance, appointment, vclock)
            if ok and count < 2 then
                count = count + 1
                reached:put(appointment.revision)
                assert(resume:get(10), 'Activation was not resumed')
            end
            return ok, err
        end
        _G.test_failover.activation_reached = reached
        _G.test_failover.resume_activation = resume
        _G.test_failover.restore_activation = function()
            hold_watch = false
            client.longpoll = longpoll
            session.activate = activate
            rawset(box.ctl, 'promote', promote)
            _G.test_failover.promote_calls = nil
            watch:put(true, 0)
            resume:put(true, 0)
            resume:put(true, 0)
            _G.test_failover.activation_reached = nil
            _G.test_failover.resume_activation = nil
        end
    end)

    local ok, err = pcall(function()
        t.assert(g.session:set_leaders({{uB, uB2}}))
        local first = t.assert(g.session:get_appointment(uB))
        t.assert_equals(B2:eval('return _G.test_failover.activation_reached:get(5)'), first.revision)

        t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
        t.assert(g.session:set_leaders({{uB, uB1}}, {force = true}))
        t.assert(g.session:set_leaders({{uB, uB2}}))
        local second = t.assert(g.session:get_appointment(uB))
        t.assert_not_equals(first.revision, second.revision)
        B2:exec(function() _G.test_failover.resume_activation:put(true) end)

        -- The watch is held back; only a fresh provider read can detect ABA.
        t.assert_equals(B2:eval('return _G.test_failover.activation_reached:get(5)'), second.revision)
        t.assert_equals(B2:eval('return box.cfg.read_only'), true)
        t.assert_equals(B2:eval('return _G.test_failover.promote_calls'), 0)
    end)
    B2:exec(function()
        _G.test_failover.restore_activation()
        _G.test_failover.restore_activation = nil
    end)
    t.assert(ok, err)

    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B2:eval(q_readonliness), false)
    end)
    t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
end)

add('test_activation_rejects_expelled_appointment', function(g)
    B2:exec(function()
        local session = require('cartridge.vars').new('cartridge.failover').client:get_session()
        local activate, get_appointment = session.activate, session.get_appointment
        local restored = false
        _G.test_failover.expel_checks = 0
        session.activate = function(self, ...)
            local ok, err = activate(self, ...)
            if ok and not restored then
                self.activate = activate
                self.get_appointment = function(self, ...)
                    local appointment, err = get_appointment(self, ...)
                    if appointment ~= nil and not restored then
                        appointment.expelled = true
                        _G.test_failover.expel_checks = _G.test_failover.expel_checks + 1
                    end
                    return appointment, err
                end
            end
            return ok, err
        end
        _G.test_failover.restore_activation = function()
            restored = true
            session.activate = activate
            session.get_appointment = get_appointment
            _G.test_failover.expel_checks = nil
        end
    end)

    local ok, err = pcall(function()
        t.assert(g.session:set_leaders({{uB, uB2}}))
        helpers.retrying({timeout = 15}, function()
            -- The first read rejects completion, the second rejects a retry.
            t.assert(B2:eval('return _G.test_failover.expel_checks >= 2'))
        end)
        t.assert_equals(B2:eval('return box.cfg.read_only'), true)
        t.assert_equals(B2:eval(q_is_vclockkeeper), false)
    end)
    B2:exec(function()
        _G.test_failover.restore_activation()
        _G.test_failover.restore_activation = nil
    end)
    t.assert(ok, err)
    helpers.retrying({timeout = 15}, function()
        t.assert_equals(B2:eval(q_readonliness), false)
    end)
    g.client:drop_session()
    g.session = g.client:get_session()
    t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
end)

register_test(manual_groups, 'test_activation_rechecks_reappointed_leader', function(g)
    B2:exec(function()
        local session = require('cartridge.vars').new('cartridge.failover').client:get_session()
        local activate = session.activate
        session.activate = function(self, rs, instance, appointment, vclock)
            assert(box.cfg.read_only)
            local ok, err = activate(self, rs, instance, appointment, vclock)
            if ok then
                _G.test_failover.activated_revision = appointment.revision
            end
            return ok, err
        end

        local promote = box.ctl.promote
        rawset(box.ctl, 'promote', function()
            rawset(box.ctl, 'promote', promote)
            promote()
            local synchro = box.info.synchro
            rawset(synchro.queue, 'term', 0)
            rawset(box.info, 'synchro', synchro)
        end)
        _G.test_failover.restore_activation = function()
            session.activate = activate
            rawset(box.ctl, 'promote', promote)
            rawset(box.info, 'synchro', nil)
            _G.test_failover.activated_revision = nil
        end
    end)

    local ok, err = pcall(function()
        t.assert(g.session:set_leaders({{uB, uB2}}))
        local first = t.assert(g.session:get_appointment(uB))
        helpers.retrying({}, function()
            t.assert(B2:eval([[return rawget(box.info, 'synchro') ~= nil]]))
            t.assert_equals(B2:eval('return _G.test_failover.activated_revision'), first.revision)
        end)

        -- Reappoint the same UUID while the queue is pending. The leader map
        -- is unchanged, but the activation belongs to an obsolete revision.
        t.assert(g.session:set_leaders({{uB, uB2}}))
        local second = t.assert(g.session:get_appointment(uB))
        t.assert_not_equals(second.revision, first.revision)
        B2:exec(function() rawset(box.info, 'synchro', nil) end)

        helpers.retrying({}, function()
            t.assert_equals(B2:eval(q_readonliness), false)
            t.assert_equals(B2:eval('return _G.test_failover.activated_revision'), second.revision)
        end)
    end)
    B2:exec(function()
        _G.test_failover.restore_activation()
        _G.test_failover.restore_activation = nil
    end)
    t.assert(ok, err)

    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
end)

register_test(manual_groups, 'test_failed_promotion_keeps_read_only', function(g)
    B2:exec(function()
        local promote = box.ctl.promote
        rawset(box.ctl, 'promote', function()
            rawset(box.ctl, 'promote', promote)
            error('Promotion failed', 0)
        end)
    end)
    t.assert(g.session:set_leaders({{uB, uB2}}))

    helpers.retrying({}, function()
        t.assert_equals(g.session:get_vclockkeeper(uB).instance_uuid, uB2)
        t.assert_equals(B2:eval(q_is_vclockkeeper), false)
    end)
    t.assert_equals(B2:eval('return box.cfg.read_only'), true)
    B2:call('box.ctl.promote')
    t.assert_equals(B2:eval(q_readonliness), true)

    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
end)

register_test(manual_groups, 'test_promotion_retries_after_quorum_loss', function(g)
    B2:exec(function()
        local promote = box.ctl.promote
        rawset(box.ctl, 'promote', function()
            rawset(box.ctl, 'promote', promote)
            box.error(box.error.NO_ELECTION_QUORUM, 1, 2)
        end)
    end)

    t.assert(g.session:set_leaders({{uB, uB2}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B2:eval(q_readonliness), false)
    end)

    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
end)

register_test(manual_groups, 'test_promotion_retries_after_interference', function(g)
    B2:exec(function()
        local promote = box.ctl.promote
        local attempts = 0
        rawset(box.ctl, 'promote', function()
            attempts = attempts + 1
            if attempts <= 3 then
                box.error(box.error.INTERFERING_PROMOTE, 1)
            end
            rawset(box.ctl, 'promote', promote)
            return promote()
        end)
    end)

    t.assert(g.session:set_leaders({{uB, uB2}}))
    helpers.retrying({timeout = 15}, function()
        t.assert_equals(B2:eval(q_readonliness), false)
    end)
end)

register_test(manual_groups, 'test_single_instance_promotion_retries_after_quorum_loss', function(g)
    t.assert(g.session:set_leaders({{uA, 'nobody'}}))
    helpers.retrying({}, function()
        t.assert_equals(A1:eval(q_leadership, {uA}), 'nobody')
        t.assert_equals(A1:eval(q_readonliness), true)
    end)

    A1:exec(function()
        local vars = require('cartridge.vars').new('cartridge.failover')
        assert(not vars.consistency_needed)
        box.ctl.demote()
        local promote = box.ctl.promote
        rawset(box.ctl, 'promote', function()
            rawset(box.ctl, 'promote', promote)
            assert(vars.activation_fiber_id == nil)
            _G.test_failover.single_promotion_failed = true
            box.error(box.error.NO_ELECTION_QUORUM, 1, 2)
        end)
    end)

    t.assert(g.session:set_leaders({{uA, uA1}}))
    helpers.retrying({}, function()
        t.assert_equals(A1:eval('return _G.test_failover.single_promotion_failed'), true)
        t.assert_equals(A1:eval(q_readonliness), false)
    end)
    A1:exec(function() _G.test_failover.single_promotion_failed = nil end)
end)

add('test_vclockkeeper_caching', function(g)
    -- Scenario:
    -- 1. B1 is a vclockkeeper
    -- 2. A2 (non-existant) gets promoted
    -- 3. B1 successfully longpolls new appointments
    -- 4. But B1 is unable to get info about vclockkeeper
    -- 5. apply_config is still triggered

    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
    end)

    B1:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        _get_appointment_backup = vars.client.session.get_appointment
        vars.client.session.get_appointment = function()
            error('Banned', 0)
        end
    ]])

    -- Monkeypatch apply_config to count reconfiguration events
    B1:eval('loadstring(...)()', {
        string.dump(function()
            local myrole = require('mymodule-permanent')

            rawset(_G, 'config_incarnation', 0)
            myrole._apply_config_backup = myrole.apply_config
            myrole.apply_config = function(conf, opts)
                _G.config_incarnation = _G.config_incarnation + 1
                return myrole._apply_config_backup(conf, opts)
            end
        end)
    })

    t.assert_equals(B1:eval('return config_incarnation'), 0)

    t.assert(g.session:set_leaders({{uA, 'someone-else'}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_leadership, {uA}), 'someone-else')
    end)

    t.assert_equals(B1:eval('return config_incarnation'), 1)

    -- Revert all hacks in fixtures
    B1:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        vars.client.session.get_appointment = _get_appointment_backup
    ]])
end)

local function transform_vclock(vclock)
    local vclock_data = {}
    for k, v in pairs(vclock) do
        vclock_data[tonumber(k)] = v
    end
    return vclock_data
end

local function assert_vclock_le(lhs, rhs)
    for id, lsn in pairs(lhs) do
        if id ~= 0 then
            t.assert_le(lsn, rhs[id] or 0)
        end
    end
end

local function test_empty_provider_keeps_current_leader(g)
    -- B2 is the current leader, despite B1 being first in topology.
    t.assert(g.session:set_leaders({{uB, uB2}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B2:eval(q_readonliness), false)
    end)

    g.client:drop_session()
    g.state_provider:stop()
    fio.rmtree(g.state_provider.workdir)
    g.state_provider:start()
    helpers.retrying({}, function()
        g.state_provider:connect_net_box()
    end)
    g.session = g.client:get_session()
    t.assert_equals(g.session:get_leaders(), {})

    helpers.retrying({}, function()
        t.assert_equals(B1:eval([[return require('cartridge.confapplier').get_state()]]),
            'RolesConfigured')
    end)
    B1:exec(function()
        local confapplier = require('cartridge.confapplier')
        assert(confapplier.apply_config(confapplier.get_active_config()))
    end)
    t.assert_equals(B1:eval(q_leadership, {uB}), uB2)
    t.assert_equals(B1:eval(q_readonliness), true)
    t.assert_equals(B2:eval(q_readonliness), false)
    t.assert_equals(g.session:get_vclockkeeper(uB), nil)

    -- A recovered instance has no cached appointment. It must not create
    -- a keeper merely because it is first in topology either.
    g.client:drop_session()
    B1:stop()
    if g.with_vshard then
        B1.env.TEST_VSHARD_RO_GUARD = '1'
    end
    B1:start()
    B1.env.TEST_VSHARD_RO_GUARD = nil
    g.session = g.client:get_session()
    helpers.retrying({timeout = 15}, function()
        t.assert_equals(B1:eval([[return require('cartridge.confapplier').get_state()]]),
            'RolesConfigured')
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B2:eval(q_readonliness), false)
        t.assert_equals(g.session:get_vclockkeeper(uB), nil)
    end)

    if g.with_vshard then
        local calls, opened = B1:eval('return _G.test_failover.vshard_cfg_calls, _G.test_failover.vshard_opened_rw')
        t.assert_gt(calls, 0)
        t.assert_equals(opened, false)
    end

    -- Restore the existing leader first, then use consistent switchover.
    t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
    t.assert(g.session:set_leaders({{uA, uA1}, {uB, uB2}}, {force = true}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), true)
        t.assert_equals(B2:eval(q_readonliness), false)
    end)
    t.assert(g.session:acquire_lock({uuid = 'test-uuid', uri = 'test'}))
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B2:eval(q_readonliness), true)
    end)
end
add_without_manual('test_empty_provider_keeps_current_leader', test_empty_provider_keeps_current_leader)
g_stateboard_vshard.test_empty_provider_keeps_current_leader = test_empty_provider_keeps_current_leader

local function test_reapply_during_provider_outage(g)
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
        t.assert_equals(B1:eval(q_readonliness), false)
    end)
    g.client:drop_session()
    g.state_provider:stop()
    local ok, err = pcall(function()
        B1:exec(function()
            local confapplier = require('cartridge.confapplier')
            assert(confapplier.wish_state('RolesConfigured') == 'RolesConfigured')
            local mt = getmetatable(box.cfg)
            local call = mt.__call
            local closed = false
            mt.__call = function(self, opts)
                closed = closed or opts.read_only == true
                return call(self, opts)
            end
            local ok, result, err = pcall(confapplier.apply_config, confapplier.get_active_config())
            mt.__call = call
            assert(ok and result, err or result)
            assert(not closed, 'Reconfiguration closed an active writer')
        end)
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B2:eval(q_readonliness), true)
    end)
    g.state_provider:start()
    helpers.retrying({}, function() g.state_provider:connect_net_box() end)
    g.session = g.client:get_session()
    t.assert(ok, err)
end

g_stateboard.test_reapply_during_provider_outage = test_reapply_during_provider_outage
g_stateboard_vshard.test_reapply_during_provider_outage = test_reapply_during_provider_outage

add('test_enabling', function(g)
    -- Scenario:
    -- 1. State provider goes down
    -- 2. Reenable failover
    -- 3. B1 is stuck on fetching first appointments, but remains writable
    -- 4. State provider returns
    -- 5. B1 persists his vclock
    -- 6. Enable failover-coordinator role, it shouldn't spoil vclock value

    A1:eval(q_set_wait_lsn_timeout, {0.2})
    B1:eval(q_set_wait_lsn_timeout, {0.2})

    -- State provider is unavailable
    g.state_provider:stop()
    g.session:drop()

    -- Turn it off and on again
    local q_set_failover_params = [[
        local cartridge = require("cartridge")
        return cartridge.failover_set_params(...)
    ]]
    A1:eval(q_set_failover_params, {{mode = 'disabled'}})
    A1:eval(q_set_failover_params, {{mode = 'stateful'}})

    -- Constituting oneself fails, but it remains writable
    t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
    local manual = B1:eval('return box.cfg.election_mode') == 'manual'
    t.assert_equals(B1:eval('return box.cfg.read_only'), false)
    if not manual then
        t.assert_equals(B1:eval(q_readonliness), false)
    end
    t.assert_equals(B1:eval(q_is_vclockkeeper), false)
    if helpers.tarantool_version_ge('2.10.0') then
        local issues = helpers.list_cluster_issues(A1)
        t.assert_str_matches(issues[1].message, "Can't obtain failover coordinator:.*")
        t.assert_equals(issues[1].level, "warning")
        t.assert_str_matches(issues[2].message, "Failover is stuck on.*")
        t.assert_str_matches(issues[3].message, "Failover is stuck on.*")
        t.assert_str_matches(issues[4].message, "Failover is stuck on.*")
        t.assert_str_matches(issues[5].message, "Consistency on .* isn't reached yet")
    else
        t.assert_items_include(
            helpers.list_cluster_issues(A1),
            {{
                level = "warning",
                topic = "failover",
                instance_uuid = box.NULL,
                replicaset_uuid = box.NULL,
                message = "Can't obtain failover coordinator: " ..(
                    g.is_etcd2 and
                    g.state_provider.client_url .. "/v2/members:" ..
                    " Couldn't connect to server" or
                    "State provider unavailable"),
            }, {
                level = "warning",
                topic = "failover",
                instance_uuid = uA1,
                replicaset_uuid = box.NULL  ,
                message = "Failover is stuck on " .. A1.advertise_uri ..
                    " (A1): Error fetching first appointments: " ..(
                    g.is_etcd2 and
                    g.state_provider.client_url .. "/v2/members:" ..
                    " Couldn't connect to server" or
                    string.format('%q: Connection refused', g.state_provider.net_box_uri)),
            }, {
                level = "warning",
                topic = "switchover",
                instance_uuid = uB1,
                replicaset_uuid = uB,
                message = "Consistency on " .. B1.advertise_uri .. " (B1)" ..
                    " isn't reached yet",
            }}
        )
    end

    -- Repair state provider (empty)
    local before_recovery = B1:eval('return box.info.vclock')
    fio.rmtree(g.state_provider.workdir)
    g.state_provider:start()
    helpers.retrying({}, function()
        g.state_provider:connect_net_box()
    end)
    g.session = g.client:get_session()

    -- B1 becomes a legitimate vclockkeeper
    t.assert_equals(g.session:get_leaders(), {})
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
    end)

    t.assert_equals(g.session:get_leaders(), {})
    local vclockkeeper_data = g.session:get_vclockkeeper(uB)
    local vclock = B1:eval('return box.info.vclock')

    t.assert_equals({
        replicaset_uuid = vclockkeeper_data.replicaset_uuid,
        instance_uuid = vclockkeeper_data.instance_uuid,
    }, {
        replicaset_uuid = uB,
        instance_uuid = uB1,
    })

    -- Promotion can advance the local vclock after activate() persists it.
    -- The persisted snapshot must not lose any replicated transactions.
    local saved = transform_vclock(vclockkeeper_data.vclock)
    assert_vclock_le(before_recovery, saved)
    assert_vclock_le(saved, vclock)

    -- Enable coordinator
    A1:eval(
        [[require("cartridge").admin_edit_topology(...)]],
        {{replicasets = {{uuid = uA, roles = {'failover-coordinator'}}}}}
    )

    -- Coordinator promotes B1, but shouldn't spoil vclock
    helpers.retrying({}, function()
        t.assert_covers(g.session:get_leaders(), {[uB] = uB1})
    end)

    local current_keeper = t.assert(g.session:get_vclockkeeper(uB))
    t.assert_equals(current_keeper.instance_uuid, vclockkeeper_data.instance_uuid)
    local current_vclock = transform_vclock(current_keeper.vclock)
    for id, lsn in pairs(transform_vclock(vclockkeeper_data.vclock)) do
        t.assert_ge(current_vclock[id] or 0, lsn)
    end
    -- Everything is fine now
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
        t.assert_equals(helpers.list_cluster_issues(A1), {})
    end)

    -- Revert all hacks in fixtures
    A1:eval(
        [[require("cartridge").admin_edit_topology(...)]],
        {{replicasets = {{uuid = uA, roles = {}}}}}
    )
    helpers.retrying({}, function()
        t.assert_equals(g.session:get_coordinator(), box.NULL)
    end)
end)

add('test_activation_rejects_replaced_appointment', function(g)
    local session = g.session
    local rs = helpers.uuid('c')
    t.assert(session:set_leaders({{rs, 'a1'}}, {force = true}))
    local appointment = t.assert(session:get_appointment(rs))

    for _, leader in ipairs({'a2', 'a1'}) do
        t.assert(session:set_leaders({{rs, leader}}))
        local current = t.assert(session:get_appointment(rs))
        t.assert_equals(current.keeper_revision, appointment.keeper_revision)

        local ok, err = session:activate(rs, 'a1', appointment, {10})
        t.assert_equals(ok, nil)
        t.assert_equals(err.err, 'Appointment changed')
    end
    t.assert(session:reconcile_appointments({}, {a1 = true}))
end)

add('test_api', function(g)
    local function wait_for_coordinator()
        helpers.retrying({}, function()
            t.assert(A1:exec(function()
                local client = require('cartridge.vars').new('cartridge.roles.coordinator').client
                local session = client and client.session
                return session ~= nil and session.ctx ~= nil and session:is_locked()
            end))
        end)
    end

    -- Keep the target read-only until a forced promotion commits.
    t.assert(g.session:set_leaders({{uB, 'nobody'}}, {force = true}))
    t.assert(g.session:set_leaders({{uB, uB1}}))

    -- Enable coordinator
    g.client:drop_session()
    g.session = g.client:get_session()
    t.assert_equals(g.session:get_coordinator(), box.NULL)
    local wait_lsn_timeout = 0.2
    A1:eval(q_set_wait_lsn_timeout, {wait_lsn_timeout})
    B2:eval(q_set_wait_lsn_timeout, {wait_lsn_timeout})
    helpers.protect_from_rw(B2)

    A1:eval(
        [[require("cartridge").admin_edit_topology(...)]],
        {{replicasets = {{uuid = uA, roles = {'failover-coordinator'}}}}}
    )
    wait_for_coordinator()

    local query = [[
        mutation(
            $replicaset_uuid: String!
            $instance_uuid: String!
            $force: Boolean
        ) {
        cluster {
            failover_promote(
                replicaset_uuid: $replicaset_uuid
                instance_uuid: $instance_uuid
                force_inconsistency: $force
            )
        }
    }]]

    A1:eval([[
        local vars = require('cartridge.vars').new('cartridge.roles.coordinator')
        local session = vars.client.session
        local set_leaders = session.set_leaders
        session.set_leaders = function(self, _, opts)
            self.set_leaders = set_leaders
            assert(opts.force)
            return nil, require('errors').new('ArtificialError', 'Boo')
        end
    ]])
    helpers.retrying({}, function()
        t.assert_error_msg_equals(
            '"localhost:13301": Boo',
            A1.graphql, A1, {
                query = query,
                variables = {
                    replicaset_uuid = uB,
                    instance_uuid = uB2,
                    force = true,
                },
            }
        )
    end)

    t.assert_equals(g.session:get_leaders()[uB], uB1)
    t.assert_equals(g.session:get_vclockkeeper(uB).instance_uuid, 'nobody')
    t.assert_equals(B2:eval(q_readonliness), true)

    wait_for_coordinator()

    -- Consistent promotion fails because the keeper is still "nobody"
    t.assert_error_msg_equals(
        '"localhost:13303": timed out',
        A1.graphql, A1, {
            query = query,
            variables = {
                replicaset_uuid = uB,
                instance_uuid = uB2,
            },
        }
    )

    helpers.retrying({}, function()
        t.assert_equals(B2:eval(q_leadership, {uB}), uB2)
    end)
    t.assert_equals(B2:eval(q_is_vclockkeeper), false)
    t.assert_equals(
        helpers.list_cluster_issues(A1),
        {{
            level = "warning",
            topic = "switchover",
            instance_uuid = uB2,
            replicaset_uuid = uB,
            message = "Consistency on " .. B2.advertise_uri ..
                " (B2) isn't reached yet",
        }}
    )

    -- Now force inconsistency
    helpers.unprotect(B2)
    local before_promotion = B2:eval('return box.info.vclock')
    helpers.retrying({}, function()
        local resp = A1:graphql({
            query = query,
            variables = {
                replicaset_uuid = uB,
                instance_uuid = uB2,
                force = true,
            }
        })
        t.assert_type(resp['data'], 'table')
        t.assert_equals(resp.data, {cluster = {failover_promote = true}})
    end)
    helpers.retrying({}, function()
        t.assert_equals(B2:eval(q_is_vclockkeeper), true)
    end)
    t.assert_equals(helpers.list_cluster_issues(A1), {})
    local keeper = t.assert(g.session:get_vclockkeeper(uB))
    t.assert_equals(keeper.replicaset_uuid, uB)
    t.assert_equals(keeper.instance_uuid, uB2)
    local saved = transform_vclock(keeper.vclock)
    assert_vclock_le(before_promotion, saved)
    assert_vclock_le(saved, B2:eval('return box.info.vclock'))

    -- Revert all hacks in fixtures
    helpers.retrying({}, function()
        A1:exec(function(...)
            require("cartridge").admin_edit_topology(...)
        end, {{replicasets = {{uuid = uA, roles = {}}}}})
        t.assert_equals(g.session:get_coordinator(), box.NULL)
    end)
end)

add_without_manual('test_all_rw', function(g)
    -- Replicasets with all_rw flag shouldn't fail on box.ctl.wait_ro().

    -- Make sure that B1 is a leader
    t.assert(g.session:set_leaders({{uB, uB1}}))
    helpers.retrying({}, function()
        t.assert_equals(A1:eval(q_leadership, {uB}), uB1)
        t.assert_equals(B1:eval(q_leadership, {uB}), uB1)
    end)

    -- Leader is rw, replica is ro
    helpers.retrying({}, function()
        t.assert_equals(B1:eval(q_is_vclockkeeper), true)
        t.assert_equals(B1:eval(q_readonliness), false)
        t.assert_equals(B2:eval(q_readonliness), true)
    end)
    local function set_all_rw(yesno)
        A1:eval(
            'require("cartridge").admin_edit_topology(...)',
            {{replicasets = {{uuid = uB, all_rw = yesno}}}}
        )
    end

    -- B: all_rw = true
    set_all_rw(true)
    t.assert_equals(B1:eval(q_is_vclockkeeper), false)
    t.assert_equals(B1:eval(q_readonliness), false)
    t.assert_equals(B2:eval(q_readonliness), false)

    -- Promote B1 (inconsistently)
    -- wait_ro is doomed to fail, but it won't be executed
    t.assert(g.session:set_leaders({{uB, uB2}}))
    helpers.retrying({}, function()
        t.assert_equals(B2:eval(q_leadership, {uB}), uB2)
    end)

    t.assert_equals(helpers.list_cluster_issues(A1), {})

    -- Revert all hacks in fixtures
    set_all_rw(false)
end)

add('test_alone_instance', function(g)
    -- Single-instance replicaset doesn't need consistency.

    t.assert_equals(A1:eval(q_readonliness), false)
    t.assert_equals(A1:eval(q_is_vclockkeeper), false)
    t.assert_equals(A1:eval(q_leadership, {uA}), uA1)
    t.assert_equals(g.session:get_vclockkeeper(uA), {
        replicaset_uuid = uA,
        instance_uuid = uA1,
        vclock = nil,
    })
end)

