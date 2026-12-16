local log = require('log')
local fio = require('fio')
local t = require('luatest')
local helpers = require('test.helper')

local etcd2_client = require('cartridge.etcd2-client')
local stateboard_client = require('cartridge.stateboard-client')

local g_etcd2 = t.group('integration.failover_stateful.etcd2')
local g_stateboard = t.group('integration.failover_stateful.stateboard')
local g_manual_multi_etcd2 = t.group('integration.failover_stateful.manual_election_multi.etcd2')
local g_manual_multi_stateboard = t.group('integration.failover_stateful.manual_election_multi.stateboard')

local manual_env = {
    TARANTOOL_ELECTION_MODE = 'manual',
    TARANTOOL_ELECTION_FENCING_MODE = 'off',
}

local storage_uuid = helpers.uuid('b')
local S1; local storage_1_uuid = helpers.uuid('b', 'b', 1)
local S2; local storage_2_uuid = helpers.uuid('b', 'b', 2)
local S3; local storage_3_uuid = helpers.uuid('b', 'b', 3)

local router_uuid = helpers.uuid('a')
local R1; local router_1_uuid = helpers.uuid('a', 'a', 1)

local function setup_cluster(g, opts)
    opts = opts or {}

    g.cluster = helpers.Cluster:new({
        datadir = g.datadir,
        use_vshard = true,
        server_command = helpers.entrypoint('srv_basic'),
        cookie = helpers.random_cookie(),
        env = helpers.merge_env({
            TARANTOOL_SWIM_PROTOCOL_PERIOD_SECONDS = 0.2,
        }, opts.env or {}),
        replicasets = {
            {
                alias = 'router',
                uuid = router_uuid,
                roles = {'vshard-router', 'failover-coordinator'},
                servers = {
                    {alias = 'router', instance_uuid = router_1_uuid},
                },
            },
            {
                alias = 'storage',
                uuid = storage_uuid,
                roles = {'vshard-router', 'vshard-storage'},
                servers = {
                    {alias = 'storage-1', instance_uuid = storage_1_uuid},
                    {alias = 'storage-2', instance_uuid = storage_2_uuid},
                    {alias = 'storage-3', instance_uuid = storage_3_uuid},
                },
            },
        },
    })

    R1 = g.cluster:server('router')
    S1 = g.cluster:server('storage-1')
    S2 = g.cluster:server('storage-2')
    S3 = g.cluster:server('storage-3')

    g.cluster:start()
    R1:eval([[
        local vars = require('cartridge.vars').new('cartridge.roles.coordinator')
        vars.options.IMMUNITY_TIMEOUT = 1
        vars.options.RECONNECT_PERIOD = 1
        require('log').info('Coordinator options updated')
    ]])

    g.cluster.main_server:call(
        'package.loaded.cartridge.failover_set_params',
        {{failover_timeout = 0}}
    )
end

local function setup_stateboard_group(g, opts)
    opts = opts or {}

    if opts.require_manual_election then
        t.skip_if(not helpers.tarantool_supports_election_fencing_mode(),
            'Manual election release-1 tests require election_fencing_mode support')
    end

    g.datadir = fio.tempdir()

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
            TARANTOOL_LOCK_DELAY = 2,
            TARANTOOL_PASSWORD = g.kvpassword,
        },
    })

    g.state_provider:start()
    g.client = stateboard_client.new({
        uri = 'localhost:' .. g.state_provider.net_box_port,
        password = g.kvpassword,
        call_timeout = 1,
    })

    setup_cluster(g, {env = opts.extra_env})

    t.assert(g.cluster.main_server:call(
        'package.loaded.cartridge.failover_set_params',
        {{
            mode = 'stateful',
            state_provider = 'tarantool',
            tarantool_params = {
                uri = g.state_provider.net_box_uri,
                password = g.kvpassword,
            },
        }}
    ))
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
        endpoints = {opts.uri},
        lock_delay = 3,
        username = '',
        password = '',
        request_timeout = 1,
    })

    setup_cluster(g, {env = opts.extra_env})

    t.assert(g.cluster.main_server:call(
        'package.loaded.cartridge.failover_set_params',
        {{
            mode = 'stateful',
            state_provider = 'etcd2',
            etcd2_params = {
                prefix = opts.prefix,
                endpoints = {opts.uri},
                lock_delay = 3,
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
        prefix = 'failover_stateful_test',
        peer_url = 'http://127.0.0.1:17001',
        uri = 'http://127.0.0.1:14001',
    })
end)

g_manual_multi_stateboard.before_all(function()
    setup_stateboard_group(g_manual_multi_stateboard, {
        extra_env = manual_env,
        net_box_port = 14421,
        require_manual_election = true,
    })
end)

g_manual_multi_etcd2.before_all(function()
    setup_etcd2_group(g_manual_multi_etcd2, {
        extra_env = manual_env,
        prefix = 'failover_stateful_manual_multi_test',
        peer_url = 'http://127.0.0.1:17021',
        require_manual_election = true,
        uri = 'http://127.0.0.1:14021',
    })
end)

local function after_all(g)
    g.cluster:stop()
    g.state_provider:stop()
    fio.rmtree(g.state_provider.workdir)
    fio.rmtree(g.datadir)
end
g_stateboard.after_all(function() after_all(g_stateboard) end)
g_etcd2.after_all(function() after_all(g_etcd2) end)
g_manual_multi_stateboard.after_all(function() after_all(g_manual_multi_stateboard) end)
g_manual_multi_etcd2.after_all(function() after_all(g_manual_multi_etcd2) end)

local function before_each(g)
    helpers.retrying({}, function()
        t.assert_equals(
            g.client:get_session():get_coordinator(),
            {
                uri = R1.advertise_uri,
                uuid = R1.instance_uuid,
            }
        )
        t.assert_equals(
            g.client:get_session():get_leaders(),
            {
                [router_uuid] = router_1_uuid,
                [storage_uuid] = storage_1_uuid,
            }
        )
    end)
    g.cluster:wait_until_healthy()
end
g_stateboard.before_each(function() before_each(g_stateboard) end)
g_etcd2.before_each(function() before_each(g_etcd2) end)
g_manual_multi_stateboard.before_each(function() before_each(g_manual_multi_stateboard) end)
g_manual_multi_etcd2.before_each(function() before_each(g_manual_multi_etcd2) end)

local q_leadership = string.format([[
    local failover = require('cartridge.failover')
    return failover.get_active_leaders()[%q]
]], storage_uuid)
local q_readonliness = [[
    return box.info.ro
]]

local function add(name, fn)
    g_stateboard[name] = fn
    g_etcd2[name] = fn
    g_manual_multi_stateboard[name] = fn
    g_manual_multi_etcd2[name] = fn
end

local function after_each(g)
    g.cluster:wait_until_healthy(g.cluster.main_server)
    helpers.retrying({}, function()
        local ok, err = R1:eval([[
            local cartridge = require('cartridge')
            local coordinator = cartridge.service_get('failover-coordinator')
            return coordinator.appoint_leaders(...)
        ]], {{[storage_uuid] = storage_1_uuid}})
        t.assert_equals({ok, err}, {true, nil})
    end)

    helpers.retrying({}, function()
        t.assert_equals(R1:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S1:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S2:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S3:eval(q_leadership), storage_1_uuid)
    end)
end
g_stateboard.after_each(function() after_each(g_stateboard) end)
g_etcd2.after_each(function() after_each(g_etcd2) end)
g_manual_multi_stateboard.after_each(function() after_each(g_manual_multi_stateboard) end)
g_manual_multi_etcd2.after_each(function() after_each(g_manual_multi_etcd2) end)

add('test_state_provider_restart', function(g)
    g.state_provider:stop()

    helpers.retrying({}, function()
        local res, err = R1:eval([[
            return require('cartridge.failover').get_coordinator()
        ]])
        t.assert_not(res)
        t.assert_covers(err, {
            class_name = 'StateProviderError',
            err = 'State provider unavailable'
        })

        t.assert_items_include(helpers.list_cluster_issues(R1), {{
            level = 'warning',
            topic = 'failover',
            message = "Can't obtain failover coordinator:" ..
                " State provider unavailable",
            instance_uuid = box.NULL,
            replicaset_uuid = box.NULL,
        }})
    end)

    fio.rmtree(g.state_provider.workdir)
    g.state_provider:start()

    helpers.retrying({}, function()
        t.assert_covers(
            g.client:get_session():get_leaders(),
            {[storage_uuid] = storage_1_uuid}
        )
    end)

    helpers.retrying({}, function()
        t.assert_equals(
            R1:eval("return require('cartridge.failover').get_coordinator()"), {
                uri = 'localhost:13301',
                uuid = 'aaaaaaaa-aaaa-0000-0000-000000000001'
            }
        )
        t.assert_equals(helpers.list_cluster_issues(R1), {})
    end)

    helpers.retrying({}, function()
        -- A restored appointment is visible before the leader can write.
        local appointment, err = g.client:get_session():get_appointment(storage_uuid)
        t.assert(appointment, err)
        t.assert_equals(appointment.instance_uuid, storage_1_uuid)
        t.assert_covers(appointment.vclockkeeper, {instance_uuid = storage_1_uuid})

        t.assert_equals(R1:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S1:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S2:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S3:eval(q_leadership), storage_1_uuid)

        t.assert_equals(S1:eval(q_readonliness), false)
        t.assert_equals(S2:eval(q_readonliness), true)
        t.assert_equals(S3:eval(q_readonliness), true)
    end)
end)

add('test_coordinator_restart', function(g)
    R1:eval([[
        local cartridge = require('cartridge')
        local coordinator = cartridge.service_get('failover-coordinator')
        return coordinator.stop()
    ]])

    helpers.retrying({}, function()
        t.assert_equals(g.client:get_session():get_coordinator(), nil)
    end)

    R1:eval([[
        local confapplier = require('cartridge.confapplier')
        local state = confapplier.wish_state('RolesConfigured')
        assert(state == 'RolesConfigured', state)
        return confapplier.apply_config(confapplier.get_active_config())
    ]])

    helpers.retrying({}, function()
        t.assert_equals(
            g.client:get_session():get_coordinator(),
            {
                uri = R1.advertise_uri,
                uuid = R1.instance_uuid,
            }
        )
        t.assert_equals(helpers.list_cluster_issues(R1), {})
    end)
end)

add('test_manual_appointment_after_automatic_decision', function(g)
    local appointments = R1:exec(function(rs, old_leader, automatic_leader, manual_leader)
        local fiber = require('fiber')
        local coordinator = require('cartridge').service_get('failover-coordinator')
        local vars = require('cartridge.vars').new('cartridge.roles.coordinator')
        local session = vars.client.session
        local healthcheck = vars.healthcheck
        local set_leaders = session.set_leaders

        local paused = fiber.channel(1)
        local resume = fiber.channel(1)
        local published = fiber.channel(2)
        local order = {}

        session.set_leaders = function(self, updates, opts)
            for _, update in ipairs(updates) do
                if update[1] == rs then
                    if update[2] == automatic_leader then
                        assert(opts.force)
                        paused:put(true)
                        assert(resume:get(5), 'Automatic appointment was not resumed')
                    end
                    table.insert(order, update[2])
                    local ok, err = set_leaders(self, updates, opts)
                    published:put({ok, err}, 0)
                    return ok, err
                end
            end
            return set_leaders(self, updates, opts)
        end

        vars.healthcheck = function(members, uuid)
            return uuid ~= old_leader and healthcheck(members, uuid)
        end

        local ok, err = pcall(function()
            vars.membership_notification:broadcast()
            assert(paused:get(5), 'Automatic appointment did not pause')

            local manual = fiber.channel(1)
            fiber.create(function()
                manual:put({coordinator.appoint_leaders({[rs] = manual_leader})}, 0)
            end)
            resume:put(true)

            local result = assert(manual:get(5), 'Manual appointment did not finish')
            assert(result[1], result[2])
            for _ = 1, 2 do
                local result = assert(published:get(5), 'Appointment was not published')
                assert(result[1], result[2])
            end
        end)

        vars.healthcheck = healthcheck
        session.set_leaders = set_leaders
        assert(ok, err)
        return order
    end, {storage_uuid, storage_1_uuid, storage_2_uuid, storage_3_uuid})

    t.assert_equals(appointments, {storage_2_uuid, storage_3_uuid})
    t.assert_equals(g.client:get_session():get_leaders()[storage_uuid], storage_3_uuid)
end)

add('test_concurrent_forced_promotion', function()
    local state = R1:exec(function(rs, forced_leader, next_leader)
        local fiber = require('fiber')
        local cartridge = require('cartridge')
        local vars = require('cartridge.vars')
        local coordinator = vars.new('cartridge.roles.coordinator').client.session
        local set_leaders = coordinator.set_leaders
        local paused = fiber.channel(1)
        local resume = fiber.channel(1)
        local reset = fiber.channel(1)
        local promoted = fiber.channel(1)
        coordinator.set_leaders = function(self, updates, opts)
            if opts.force and updates[1][1] == rs and updates[1][2] == forced_leader then
                paused:put(true, 0)
                assert(resume:get(10))
                local ok, err = set_leaders(self, updates, opts)
                reset:put({ok, err}, 0)
                return ok, err
            end
            return set_leaders(self, updates, opts)
        end

        local first = fiber.create(cartridge.failover_promote, {
            [rs] = forced_leader,
        }, {force_inconsistency = true})

        local ok, result = pcall(function()
            assert(paused:get(5))
            fiber.create(function()
                promoted:put({cartridge.failover_promote({[rs] = next_leader})})
            end)
            local deadline = fiber.clock() + 5
            while promoted:is_empty() and not coordinator.ctx.appointments_lock:has_writers() do
                assert(fiber.clock() < deadline)
                fiber.sleep(0.01)
            end

            resume:put(true, 0)
            local reply = assert(promoted:get(10))
            assert(reply[1], reply[2])
            local reply = assert(reset:get(5))
            assert(reply[1], reply[2])
            return {
                leader = coordinator:get_leaders()[rs],
                keeper = coordinator:get_vclockkeeper(rs).instance_uuid,
            }
        end)
        resume:put(true, 0)
        coordinator.set_leaders = set_leaders
        if first:status() ~= 'dead' then
            first:cancel()
        end
        assert(ok, result)
        return result
    end, {storage_uuid, storage_2_uuid, storage_3_uuid})

    helpers.retrying({}, function()
        t.assert_equals(S1:eval(q_readonliness), true)
        t.assert_equals(S2:eval(q_readonliness), true)
        t.assert_equals(S3:eval(q_readonliness), false)
    end)

    t.assert(R1:call('package.loaded.cartridge.failover_promote', {
        {[storage_uuid] = storage_1_uuid}, {force_inconsistency = true},
    }))
    t.assert_equals(state, {leader = storage_3_uuid, keeper = storage_3_uuid})
end)

add('test_leader_restart', function(g)
    -----------------------------------------------------
    g.client:longpoll(0)
    S1:stop()
    helpers.retrying({}, function()
        t.assert_covers(
            g.client:longpoll(3),
            {[storage_uuid] = storage_2_uuid}
        )
    end)

    helpers.retrying({}, function()
        t.assert_equals(R1:eval(q_leadership), storage_2_uuid)
        t.assert_equals(S2:eval(q_leadership), storage_2_uuid)
        t.assert_equals(S3:eval(q_leadership), storage_2_uuid)
    end)

    helpers.retrying({timeout = 20}, function()
        t.assert_equals(R1:eval(q_readonliness), false)
        t.assert_equals(S2:eval(q_readonliness), false)
        t.assert_equals(S3:eval(q_readonliness), true)
    end)

    -----------------------------------------------------
    -- After old s1 recovers it doesn't take leadership
    S1:start()
    helpers.protect_from_rw(S1)

    g.cluster:wait_until_healthy(g.cluster.main_server)

    t.assert_equals(R1:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S1:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S2:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S3:eval(q_leadership), storage_2_uuid)

    t.assert_equals(R1:eval(q_readonliness), false)
    t.assert_equals(S1:eval(q_readonliness), true)
    t.assert_equals(S2:eval(q_readonliness), false)
    t.assert_equals(S3:eval(q_readonliness), true)

    -----------------------------------------------------
    -- And even applying config doesn't change leadership
    g.cluster.main_server:graphql({
        query = [[
            mutation(
                $uuid: String!
                $master_uuid: [String!]!
            ) {
                edit_replicaset(
                    uuid: $uuid
                    master: $master_uuid
                )
            }
        ]],
        variables = {
            uuid = storage_uuid,
            master_uuid = {storage_1_uuid, storage_2_uuid, storage_3_uuid},
        },
    })

    t.assert_equals(R1:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S1:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S2:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S3:eval(q_leadership), storage_2_uuid)

    helpers.unprotect(S1)
end)

add('test_leader_in_operation_error', function(g)
    g.client:longpoll(0)

    -- Wait for any failover reconfiguration before imitating OperationError.
    S1:exec(function()
        local confapplier = require('cartridge.confapplier')
        local state = confapplier.wish_state('RolesConfigured')
        assert(state == 'RolesConfigured', state)
        confapplier.set_state('ConfiguringRoles')
        confapplier.set_state('OperationError')
    end)

    helpers.retrying({}, function()
        t.assert_covers(
            g.client:longpoll(3),
            {[storage_uuid] = storage_2_uuid}
        )
    end)

    helpers.retrying({}, function()
        t.assert_equals(R1:eval(q_leadership), storage_2_uuid)
        t.assert_equals(S2:eval(q_leadership), storage_2_uuid)
        t.assert_equals(S3:eval(q_leadership), storage_2_uuid)
    end)

    helpers.retrying({}, function()
        t.assert_equals(R1:eval(q_readonliness), false)
        t.assert_equals(S2:eval(q_readonliness), false)
        t.assert_equals(S3:eval(q_readonliness), true)
    end)

    -- Since instance is in OperationError, we shoud force reapply config
    g.cluster.main_server:graphql({
        query = [[
            mutation ($uuids: [String!]) {
                cluster { config_force_reapply(uuids: $uuids) }
            }
        ]],
        variables = {uuids = {
            S1.instance_uuid,
        }}
    })

    helpers.protect_from_rw(S1)

    g.cluster:wait_until_healthy(g.cluster.main_server)

    t.assert_equals(R1:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S1:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S2:eval(q_leadership), storage_2_uuid)
    t.assert_equals(S3:eval(q_leadership), storage_2_uuid)

    t.assert_equals(R1:eval(q_readonliness), false)
    t.assert_equals(S1:eval(q_readonliness), true)
    t.assert_equals(S2:eval(q_readonliness), false)
    t.assert_equals(S3:eval(q_readonliness), true)

    helpers.unprotect(S1)
end)

local q_promote = [[
    return require('cartridge').failover_promote(...)
]]

add('test_leader_promote', function(g)
    helpers.retrying({}, function()
        t.assert(g.client:get_session():get_coordinator())
    end)

    -------------------------------------------------------

    local resp = S1:graphql({
        query = [[
        mutation(
                $replicaset_uuid: String!
                $instance_uuid: String!
            ) {
            cluster {
                failover_promote(
                    replicaset_uuid: $replicaset_uuid
                    instance_uuid: $instance_uuid
                )
            }
        }]],
        variables = {
            replicaset_uuid = storage_uuid,
            instance_uuid = storage_2_uuid,
        }
    })
    t.assert_type(resp['data'], 'table')
    t.assert_equals(resp['data']['cluster']['failover_promote'], true)

    helpers.retrying({}, function()
        t.assert_equals(R1:eval(q_leadership), storage_2_uuid)
        t.assert_equals(S1:eval(q_leadership), storage_2_uuid)
        t.assert_equals(S2:eval(q_leadership), storage_2_uuid)
        t.assert_equals(S3:eval(q_leadership), storage_2_uuid)
    end)

    S2:stop()
    log.info('------------------------------------------------------')
    helpers.retrying({}, function()
        t.assert(g.client:get_session():get_coordinator())
        t.assert_equals(R1:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S1:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S3:eval(q_leadership), storage_1_uuid)
    end)

    S2:start()
    helpers.retrying({}, function()
        t.assert_equals(S2:eval(q_leadership), storage_1_uuid)
    end)

    -------------------------------------------------------

    local ok, err = S1:eval(q_promote, {{[storage_uuid] = 'invalid_uuid'}})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'AppointmentError',
        err = [["localhost:13301": Server "invalid_uuid" doesn't exist]],
    })

    local ok, err = S1:eval(q_promote, {{['invalid_uuid'] = storage_1_uuid}})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'AppointmentError',
        err = [["localhost:13301": Replicaset "invalid_uuid" doesn't exist]],
    })

    local ok, err = S1:eval(q_promote, {{[router_uuid] = storage_1_uuid}})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'AppointmentError',
        err = string.format(
            [["localhost:13301": Server %q doesn't belong to replicaset %q]],
            storage_1_uuid, router_uuid
        ),
    })

    -------------------------------------------------------

    g.state_provider:stop()
    helpers.retrying({}, function()
        local ok, err = S1:eval(q_promote, {{[router_uuid] = storage_1_uuid}})
        t.assert_equals(ok, nil)
        t.assert_covers(err, {
            class_name = 'StateProviderError',
            err = 'State provider unavailable',
        })
    end)

    g.state_provider:start()
    helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(S1), {})
    end)
    -------------------------------------------------------

    R1:stop()

    helpers.retrying({}, function()
        t.assert_equals(g.client:get_session():get_coordinator(), nil)
    end)

    local ok, err = S1:eval(q_promote, {{[router_uuid] = storage_1_uuid}})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'PromoteLeaderError',
        err = 'There is no active coordinator',
    })

    R1:start()
end)

add('test_all_instances_unelectable', function(g)
    local instances = {storage_1_uuid, storage_2_uuid, storage_3_uuid}
    local function set_electable(electable)
        local fn = electable and 'set_electable_servers' or 'set_unelectable_servers'
        t.assert(R1:eval([[
            local fn, instances = ...
            assert(require('cartridge.lua-api.topology')[fn](instances))
            return true
        ]], {fn, instances}))
    end

    helpers.retrying({}, function() t.assert_equals(S1:eval(q_readonliness), false) end)
    local session = g.client:get_session()
    local old = t.assert(session:get_appointment(storage_uuid))
    set_electable(false)
    local revision
    local function assert_leaderless()
        local appointment = t.assert(session:get_appointment(storage_uuid))
        t.assert_equals(appointment.instance_uuid, nil)
        t.assert_not_equals(appointment.revision, old.revision)
        t.assert_equals(appointment.vclockkeeper.instance_uuid, storage_1_uuid)
        t.assert_equals(appointment.keeper_revision, old.keeper_revision)
        t.assert_equals(S1:eval(q_leadership), nil)
        t.assert_equals(S1:eval(q_readonliness), true)
        revision = revision or appointment.revision
        t.assert_equals(appointment.revision, revision)
    end

    local ok, err = pcall(function()
        helpers.retrying({}, assert_leaderless)
        R1:restart()
        helpers.retrying({}, function()
            t.assert_equals(t.assert(session:get_coordinator()).uuid, router_1_uuid)
            assert_leaderless()
        end)
    end)
    set_electable(true)
    t.assert(ok, err)
    helpers.retrying({}, function()
        t.assert_equals(S1:eval(q_leadership), storage_1_uuid)
        t.assert_equals(S1:eval(q_readonliness), false)
    end)
end)

add('test_leaderless', function(g)
    g.state_provider:stop()
    -- restart both router (which is a failover coordinator)
    -- and storage-1 (which is a leader among storages)
    for _, s in pairs({'router', 'storage-1'}) do
        g.cluster:server(s):stop()
        g.cluster:server(s):start()
    end

    -----------------------------------------------------
    -- Check that replicaset without leaders can exist
    g.cluster:wait_until_healthy(g.cluster.main_server)
    t.assert_equals(R1:eval(q_leadership), box.NULL)
    t.assert_equals(S1:eval(q_leadership), box.NULL)
    t.assert_equals(S2:eval(q_leadership), storage_1_uuid)
    t.assert_equals(S3:eval(q_leadership), storage_1_uuid)

    t.assert_equals(R1:eval(q_readonliness), true)
    t.assert_equals(S1:eval(q_readonliness), true)
    t.assert_equals(S2:eval(q_readonliness), true)
    t.assert_equals(S3:eval(q_readonliness), true)

    local ret, err = R1:call(
        'package.loaded.vshard.router.callrw',
        {1, 'box.space.test:insert', {{1, 'one'}}}
    )
    t.assert_equals(ret, nil)
    t.assert_covers(err, {
        name = "MISSING_MASTER",
        type = "ShardingError",
        replicaset = storage_uuid,
        message = "Master is not configured for replicaset " .. storage_uuid,
    })

    t.assert_items_equals(
        R1:graphql({
            query = [[{
                replicasets {
                    uuid
                    master { uuid }
                    active_master { uuid }
                }
            }]]
        }).data.replicasets,
        {{
            uuid = router_uuid,
            master = {uuid = 'void'},
            active_master = {uuid = 'void'},
        }, {
            uuid = storage_uuid,
            master = {uuid = 'void'},
            active_master = {uuid = 'void'},
        }}
    )

    -----------------------------------------------------
    -- Check cluster repairs

    g.state_provider:start()
    local q_waitrw = 'return {pcall(box.ctl.wait_rw, 3)}'

    t.assert_equals(R1:eval(q_waitrw), {true})
    t.assert_equals(S1:eval(q_waitrw), {true})

    t.assert_equals(R1:eval(q_leadership), storage_1_uuid)
    t.assert_equals(S1:eval(q_leadership), storage_1_uuid)
    t.assert_equals(S2:eval(q_leadership), storage_1_uuid)
    t.assert_equals(S3:eval(q_leadership), storage_1_uuid)

    t.assert_equals(R1:eval(q_readonliness), false)
    t.assert_equals(S1:eval(q_readonliness), false)
    t.assert_equals(S2:eval(q_readonliness), true)
    t.assert_equals(S3:eval(q_readonliness), true)
    t.helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(R1), {})
    end)
end)

add('test_issues', function(g)
    -- kill coordinator
    R1:eval([[
        local cartridge = require('cartridge')
        local coordinator = cartridge.service_get('failover-coordinator')
        coordinator.stop()
    ]])
    -- kill failover fiber on storage
    S3:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        vars.client:drop_session()
        vars.failover_fiber:cancel()
    ]])

    helpers.retrying({}, function()
        t.assert_items_equals(helpers.list_cluster_issues(R1), {{
            level = 'warning',
            topic = 'failover',
            message = "There is no active failover coordinator",
            replicaset_uuid = box.NULL,
            instance_uuid = box.NULL,
        }, {
            level = 'warning',
            topic = 'failover',
            message = "Failover is stuck on " .. S3.advertise_uri ..
                " (storage-3): Failover fiber is dead!",
            replicaset_uuid = box.NULL,
            instance_uuid = storage_3_uuid,
        }})
    end)

    -- Trigger apply_config
    g.cluster.main_server:graphql({
        query = [[
            mutation ($uuids: [String!]) {
                cluster { config_force_reapply(uuids: $uuids) }
            }
        ]],
        variables = {uuids = {
            R1.instance_uuid,
            S3.instance_uuid,
        }}
    })

    helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(S1), {})
    end)
end)

add('test_force_promote_timeout', function(g)
    -- Failover may sleep waiting for a vclockkeeper. If an old vclockkeeper
    -- was stopped and the current instance was promoted consistently, it'll
    -- attempt to get old vclockkeepers info and subsequently fail. However,
    -- it should react fast enough to the change of the vclockkeeper
    -- (e.g. `force_inconsistency = true`).
    --
    -- ## Before the patch

    --                            reconfigure_all():
    -- [------ 4 sec ------]        constitute_oneself():
    -- |                              get_vsckockkeeper
    -- [===================]          get_lsn
    --
    -- 0----1----2----3----4----5---- (t)
    --                   ^
    --   [---- 3 sec ----]        promote({force_inconsistency = true}):
    --   |                          get_coordinator (~0 sec)
    --   |                          force_inconsistency (~0 sec)
    --   [===============]          wait_rw (3 sec)
    --                   X          "WaitRwError: timed out"
    --
    -- In the example above the vclockkeeper is unresponsive. Before the fix,
    -- it would wait for ~7 seconds before fetching the correct vclockkeeper.
    -- However, if during this wait user initiates inconsistent promotion with
    -- a timeout of 3 seconds, `wait_rw` will fail with this timeout.
    -- That's why `constitute_oneself + fiber_sleep` should have the same
    -- period/timeout as `wait_rw`, which is `WAITLSN_TIMEOUT=3`.
    --
    -- ## After the patch (change get_lsn timeout calculation)
    --
    --                            reconfigure_all():
    --
    -- [---- 3 sec ---]             constitute_oneself():
    -- []                             get_vsckockkeeper (~0 sec)
    --  [=============]               get_lsn (till the deadline)
    --
    --                [-]           constitute_oneself()
    --                []              get_vsckockkeeper (~0 sec)
    --                 []             activate (~0 sec)
    --                  ^             become rw
    --
    -- 0----1----2----3----4----5---- (t)
    --
    --   [---- 3 sec ----]        promote({force_inconsistency = true}):
    --   |                          get_coordinator (~0 sec)
    --   |                          force_inconsistency (~0 sec)
    --   [===============]          wait_rw (3 sec)
    --                  ^           "ok"
    --
    -- When `constitute_oneself + fiber_sleep` has a 3s period the gap when
    -- instance deals with two different vclockkeepers is less than 3s. As a
    -- result, `wait_rw` won't fail anymore since `constitute_oneself` gets
    -- the actual vclockkeeper and sets instance to rw.

    S1.process:kill('STOP')

    -- Speed up the test
    S2:eval([[
        local vars = require('cartridge.vars').new('cartridge.failover')
        vars.options.WAITLSN_TIMEOUT = 0.5
    ]])

    helpers.retrying({}, function()
        local res, err = S2:call('package.loaded.cartridge.failover_promote', {
            {[g.cluster.replicasets[2].uuid] = S2.instance_uuid},
            {force_inconsistency = false}
        })

        t.assert_equals(res, nil)
        t.assert_equals(err.str, 'WaitRwError: \"localhost:13303\": timed out')
    end)

    require('fiber').sleep(1) -- NETBOX_CALL_TIMEOUT

    helpers.retrying({}, function()
        local res, err = S2:call('package.loaded.cartridge.failover_promote', {
            {[g.cluster.replicasets[2].uuid] = S2.instance_uuid},
            {force_inconsistency = true}
        })

        t.assert_equals(err, nil)
        t.assert_equals(res, true)
    end)
    S1.process:kill('CONT')
end)

add('test_invalid_params', function(g)
    local _, err = g.cluster.main_server:call(
        'package.loaded.cartridge.failover_set_params',
        {{
            mode = 'stateful',
            state_provider = 'etcd3',
            etcd2_params = {
                prefix = 'failover_stateful_test',
                endpoints = {},
                lock_delay = 3,
            },
        }}
    )
    t.assert_str_contains(err.err, 'unknown state_provider "etcd3"')
    t.assert_equals(g.cluster.main_server:exec(function()
        return require('cartridge.confapplier').get_state()
    end), 'RolesConfigured')
end)

local function get_status()
    return S1:graphql({
        query = [[{
            cluster {
                failover_state_provider_status {
                    uri
                    status
                }
            }
        }]],
    })
end

local test_cases = {
    [g_stateboard] = "localhost:14401",
    [g_etcd2] = "http://127.0.0.1:14001",
    [g_manual_multi_stateboard] = "localhost:14421",
    [g_manual_multi_etcd2] = "http://127.0.0.1:14021",
}
for group, uri in pairs(test_cases) do
    group.test_get_state_provider_status = function(g)
        helpers.retrying({}, function()
            t.assert(g.client:get_session():get_coordinator())
        end)

        local resp = get_status()
        t.assert_equals(resp['data']['cluster']['failover_state_provider_status'][1]['uri'], uri)
        t.assert_equals(resp['data']['cluster']['failover_state_provider_status'][1]['status'], true)

        -- stop state provider
        g.state_provider:stop()

        local resp = get_status()
        t.assert_equals(resp['data']['cluster']['failover_state_provider_status'][1]['uri'], uri)
        t.assert_equals(resp['data']['cluster']['failover_state_provider_status'][1]['status'], false)
        g.state_provider:start()
    end
end

add('test_disable', function(g)
    t.assert_equals(g.client:get_session():get_leaders(),
    {
        [router_uuid] = router_1_uuid,
        [storage_uuid] = storage_1_uuid,
    })

    g.cluster.main_server:exec(function(uuid)
        require('cartridge.lua-api.topology').disable_servers({uuid})
    end, {storage_1_uuid})

    t.helpers.retrying({timeout = 20}, function()
        t.assert_equals(g.client:get_session():get_leaders(),
        {
            [router_uuid] = router_1_uuid,
            [storage_uuid] = storage_2_uuid,
        })
    end)

    g.cluster.main_server:exec(function(uuid)
        require('cartridge.lua-api.topology').enable_servers({uuid})
    end, {storage_1_uuid})
end)

local g_manual_stateboard = t.group('integration.failover_stateful.manual_election.stateboard')
local g_manual_etcd2 = t.group('integration.failover_stateful.manual_election.etcd2')

local manual_storage_uuid = helpers.uuid('d')
local manual_storage_1_uuid = helpers.uuid('d', 'd', 1)

local function setup_manual_cluster(g, opts)
    local cluster_opts = {
        datadir = g.datadir,
        server_command = helpers.entrypoint('srv_basic'),
        cookie = helpers.random_cookie(),
        env = helpers.merge_env({}, manual_env),
        replicasets = {
            {
                alias = 'storage',
                uuid = manual_storage_uuid,
                roles = {'failover-coordinator'},
                servers = {
                    {alias = 'storage', instance_uuid = manual_storage_1_uuid},
                },
            },
        },
    }

    for key, value in pairs(opts or {}) do
        if key == 'env' then
            cluster_opts.env = helpers.merge_env(cluster_opts.env or {}, value or {})
        else
            cluster_opts[key] = value
        end
    end

    g.cluster = helpers.Cluster:new(cluster_opts)
    g.cluster:start()
end

local function cleanup_manual_group(g)
    if g.cluster ~= nil then
        g.cluster:stop()
    end

    if g.state_provider ~= nil then
        g.state_provider:stop()
        fio.rmtree(g.state_provider.workdir)
    end

    if g.datadir ~= nil then
        fio.rmtree(g.datadir)
    end
end

g_manual_stateboard.before_all(function()
    t.skip_if(not helpers.tarantool_supports_election_fencing_mode(),
        'Manual election release-1 tests require election_fencing_mode support')

    local g = g_manual_stateboard
    g.datadir = fio.tempdir()

    setup_manual_cluster(g, {
        failover = 'stateful',
        stateboard_entrypoint = helpers.entrypoint('srv_stateboard'),
    })
end)

g_manual_stateboard.after_all(function()
    cleanup_manual_group(g_manual_stateboard)
end)

g_manual_etcd2.before_all(function()
    t.skip_if(not helpers.tarantool_supports_election_fencing_mode(),
        'Manual election release-1 tests require election_fencing_mode support')

    local etcd_path = os.getenv('ETCD_PATH')
    t.skip_if(etcd_path == nil, 'etcd missing')

    local g = g_manual_etcd2
    local uri = 'http://127.0.0.1:14011'

    g.datadir = fio.tempdir()
    g.state_provider = helpers.Etcd:new({
        workdir = fio.tempdir('/tmp'),
        etcd_path = etcd_path,
        peer_url = 'http://127.0.0.1:17011',
        client_url = uri,
    })

    g.state_provider:start()
    setup_manual_cluster(g)

    t.assert(g.cluster.main_server:call(
        'package.loaded.cartridge.failover_set_params',
        {{
            mode = 'stateful',
            state_provider = 'etcd2',
            etcd2_params = {
                prefix = 'failover_stateful_manual_election_test',
                endpoints = {uri},
                lock_delay = 3,
            },
        }}
    ))
end)

g_manual_etcd2.after_all(function()
    cleanup_manual_group(g_manual_etcd2)
end)

local function assert_manual_single_instance_is_promoted(g)
    helpers.retrying({timeout = 20}, function()
        local state = g.cluster.main_server:exec(function()
            local failover = require('cartridge.failover')
            local synchro = box.info.synchro or {}
            local queue = synchro.queue or {}

            return {
                healthy = require('cartridge').is_healthy(),
                election_mode = box.cfg.election_mode or 'off',
                is_leader = failover.is_leader(),
                is_ro = box.info.ro,
                synchro_owner = queue.owner,
                id = box.info.id,
            }
        end)

        t.assert_equals(state.healthy, true)
        t.assert_equals(state.election_mode, 'manual')
        t.assert_equals(state.is_leader, true)
        t.assert_equals(state.is_ro, false)
        t.assert_equals(state.synchro_owner, state.id)
    end)
end

local function add_manual_test(name, fn)
    g_manual_stateboard[name] = fn
    g_manual_etcd2[name] = fn
end

add_manual_test('test_single_instance_is_promoted', function(g)
    assert_manual_single_instance_is_promoted(g)
end)
