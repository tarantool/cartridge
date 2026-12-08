local fio = require('fio')
local json = require('json')
local t = require('luatest')
local helpers = require('test.helper')

local etcd2_client = require('cartridge.etcd2-client')
local stateboard_client = require('cartridge.stateboard-client')

local g_etcd2 = t.group('integration.failover_stateful.etcd2_add_replicaset')
local g_stateboard = t.group('integration.failover_stateful.stateboard_add_replicaset')

local router_uuid = helpers.uuid('a')
local router_1_uuid = helpers.uuid('a', 'a', 1)

local storage1_uuid = helpers.uuid('b')
local storage1_1_uuid = helpers.uuid('b', 'b', 1)
local storage1_2_uuid = helpers.uuid('b', 'b', 2)

local storage2_uuid = helpers.uuid('c')
local storage2_1_uuid = helpers.uuid('c', 'c', 1)
local storage2_2_uuid = helpers.uuid('c', 'c', 2)

local function setup_cluster(g)
    g.cluster = helpers.Cluster:new({
        datadir = g.datadir,
        server_command = helpers.entrypoint('srv_basic'),
        cookie = helpers.random_cookie(),
        env = {
            TARANTOOL_SWIM_PROTOCOL_PERIOD_SECONDS = 0.2,
        },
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
                alias = 'storage-1',
                uuid = storage1_uuid,
                roles = {'vshard-storage'},
                servers = {
                    {alias = 'storage-1-leader', instance_uuid = storage1_1_uuid},
                    {alias = 'storage-1-replica', instance_uuid = storage1_2_uuid},
                },
            },
        },
    })

    g.cluster:start()
end

g_stateboard.before_all(function()
    local g = g_stateboard
    g.datadir = fio.tempdir()

    g.kvpassword = helpers.random_cookie()
    g.state_provider = helpers.Stateboard:new({
        command = helpers.entrypoint('srv_stateboard'),
        workdir = fio.pathjoin(g.datadir, 'stateboard'),
        net_box_port = 14401,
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

    setup_cluster(g)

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
end)

g_etcd2.before_all(function()
    local g = g_etcd2
    local etcd_path = os.getenv('ETCD_PATH')
    t.skip_if(etcd_path == nil, 'etcd missing')

    local URI = 'http://127.0.0.1:14001'
    g.datadir = fio.tempdir()
    g.state_provider = helpers.Etcd:new({
        workdir = fio.tempdir('/tmp'),
        etcd_path = etcd_path,
        peer_url = 'http://127.0.0.1:17001',
        client_url = 'http://127.0.0.1:14001',
    })

    g.state_provider:start()
    g.client = etcd2_client.new({
        prefix = 'failover_add_replicaset_test',
        endpoints = {URI},
        lock_delay = 3,
        username = '',
        password = '',
        request_timeout = 1,
    })

    local connection = g.client:get_session().connection
    t.assert(connection:request('PUT', '/leaders', {
        value = json.encode({[router_uuid] = router_1_uuid, [storage1_uuid] = storage1_1_uuid}),
    }))
    t.assert(connection:request('PUT', '/vclockkeeper/' .. storage1_uuid, {
        value = json.encode({instance_uuid = storage1_1_uuid, vclock = {0}}),
    }))

    setup_cluster(g)

    t.assert(g.cluster.main_server:call(
        'package.loaded.cartridge.failover_set_params',
        {{
            mode = 'stateful',
            state_provider = 'etcd2',
            etcd2_params = {
                prefix = 'failover_add_replicaset_test',
                endpoints = {URI},
                lock_delay = 3,
            },
        }}
    ))
end)

local function after_all(g)
    if g.new_servers then
        for _, srv in ipairs(g.new_servers) do
            srv:stop()
        end
    end
    g.cluster:stop()
    helpers.retrying({}, function()
        g.state_provider:stop()
    end)
    fio.rmtree(g.state_provider.workdir)
    fio.rmtree(g.datadir)
end
g_stateboard.after_all(function() after_all(g_stateboard) end)
g_etcd2.after_all(function() after_all(g_etcd2) end)

local function add(name, fn)
    g_stateboard[name] = fn
    g_etcd2[name] = fn
end

function g_etcd2.test_migrate_vclockkeepers(g)
    local session = g.client:get_session()
    helpers.retrying({}, function()
        local resp = t.assert(session.connection:request('GET', '/v1/leaders'))
        t.assert_equals(json.decode(resp.node.value).version, 1)
        t.assert_equals(session:get_leaders()[storage1_uuid], storage1_1_uuid)
        t.assert_equals(session:get_vclockkeeper(storage1_uuid).instance_uuid, storage1_1_uuid)
        t.assert_equals(g.cluster:server('storage-1-leader'):eval('return box.info.ro'), false)
        t.assert_equals(g.cluster:server('storage-1-replica'):eval('return box.info.ro'), true)
    end)
end

add('test_add_new_replicaset_gets_leader', function(g)
    helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(g.cluster.main_server), {})
    end)

    helpers.retrying({}, function()
        local leaders = g.client:get_session():get_leaders()
        t.assert(leaders[storage1_uuid], 'storage-1 must have a leader')
    end)

    local main = g.cluster.main_server
    local function edit_topology(args)
        main:exec(function(args)
            assert(require('cartridge').admin_edit_topology(args))
        end, {args})
    end

    edit_topology({
        replicasets = {{uuid = router_uuid, roles = {'vshard-router'}}},
    })
    helpers.retrying({}, function()
        t.assert_equals(g.client:get_session():get_coordinator(), nil)
    end)

    local srv1 = helpers.Server:new({
        workdir = fio.pathjoin(g.datadir, 'storage-2-leader'),
        alias = 'storage-2-leader',
        command = helpers.entrypoint('srv_basic'),
        cluster_cookie = g.cluster.cookie,
        instance_uuid = storage2_1_uuid,
        replicaset_uuid = storage2_uuid,
        http_port = 8085,
        advertise_port = 13305,
    })
    local srv2 = helpers.Server:new({
        workdir = fio.pathjoin(g.datadir, 'storage-2-replica'),
        alias = 'storage-2-replica',
        command = helpers.entrypoint('srv_basic'),
        cluster_cookie = g.cluster.cookie,
        instance_uuid = storage2_2_uuid,
        replicaset_uuid = storage2_uuid,
        http_port = 8086,
        advertise_port = 13306,
    })
    g.new_servers = {srv1, srv2}

    srv1:start()
    srv2:start()

    -- Fail the first appointment read during bootstrap. There is no
    -- coordinator to publish a new appointment and wake the replica up.
    srv1:exec(function(provider)
        local module = require('cartridge.' .. provider .. '-client')
        local new = module.new
        module.new = function(...)
            module.new = new
            local client = new(...)
            local session = client:get_session()
            local get_appointment = session.get_appointment
            local activate = session.activate
            session.activate = function(self, ...)
                self.activate = activate
                local ready = _G.test_failover.bootstrap_role_checked
                    and _G.test_failover.bootstrap_hook_checked
                _G.test_failover.bootstrap_activation_overlapped = not ready
                assert(ready, 'Activation overlapped initial role configuration')
                return activate(self, ...)
            end
            session.get_appointment = function(self)
                self.get_appointment = get_appointment
                _G.test_failover.bootstrap_read_failed = true
                return nil, require('errors').new('TestError', 'Injected appointment read error')
            end
            return client
        end
        local roles = require('cartridge.roles')
        local on_apply_config = roles.on_apply_config
        roles.on_apply_config = function(...)
            if not _G.test_failover.bootstrap_read_failed then
                return on_apply_config(...)
            end
            roles.on_apply_config = on_apply_config
            -- The last hook is still part of initial role configuration.
            require('fiber').sleep(0.1)
            assert(box.cfg.read_only)
            local result = on_apply_config(...)
            _G.test_failover.bootstrap_hook_checked = true
            return result
        end
        local storage = require('vshard').storage
        local cfg = storage.cfg
        storage.cfg = function(config, instance_uuid)
            if _G.test_failover.bootstrap_read_failed then
                storage.cfg = cfg
                assert(box.cfg.read_only)
                assert(not config.sharding[box.info.cluster.uuid].replicas[instance_uuid].master)
                -- Give a scheduled failover task a chance to run during cfg.
                require('fiber').sleep(0.1)
                assert(box.cfg.read_only)
                local result = cfg(config, instance_uuid)
                _G.test_failover.bootstrap_role_checked = true
                return result
            end
            return cfg(config, instance_uuid)
        end
    end, {g == g_etcd2 and 'etcd2' or 'stateboard'})

    g.cluster.main_server.net_box:eval([[
        local membership = require('membership')
        local errors = require('errors')
        errors.assert('ProbeError', membership.probe_uri(...))
    ]], {srv1.advertise_uri})

    g.cluster.main_server.net_box:eval([[
        local membership = require('membership')
        local errors = require('errors')
        errors.assert('ProbeError', membership.probe_uri(...))
    ]], {srv2.advertise_uri})

    edit_topology({
        replicasets = {{
            uuid = storage2_uuid,
            roles = {'vshard-storage'},
            failover_priority = {storage2_1_uuid, storage2_2_uuid},
            join_servers = {
                {uri = srv1.advertise_uri, uuid = storage2_1_uuid},
                {uri = srv2.advertise_uri, uuid = storage2_2_uuid},
            },
        }},
    })

    helpers.retrying({timeout = 30}, function()
        srv1:connect_net_box()
    end)
    helpers.retrying({timeout = 30}, function()
        srv2:connect_net_box()
    end)

    helpers.retrying({timeout = 30}, function()
        t.assert_equals(srv1:eval('return box.info.ro'), false,
            'New replicaset leader must be writable')
    end)

    helpers.retrying({timeout = 30}, function()
        t.assert_equals(srv2:eval('return box.info.ro'), true,
            'New replicaset replica must be read-only')
    end)

    helpers.retrying({timeout = 30}, function()
        local state1 = srv1:eval([[
            return require('cartridge.confapplier').get_state()
        ]])
        t.assert_equals(state1, 'RolesConfigured',
            'Leader confapplier must reach RolesConfigured')
    end)

    helpers.retrying({timeout = 30}, function()
        local state2 = srv2:eval([[
            return require('cartridge.confapplier').get_state()
        ]])
        t.assert_equals(state2, 'RolesConfigured',
            'Replica confapplier must reach RolesConfigured')
    end)

    local session = g.client:get_session()
    t.assert_equals(session:get_leaders()[storage2_uuid], nil)
    t.assert_equals(session:get_vclockkeeper(storage2_uuid).instance_uuid, storage2_1_uuid)
    t.assert_equals(srv1:eval('return _G.test_failover.bootstrap_read_failed'), true)
    t.assert_equals(srv1:eval('return _G.test_failover.bootstrap_role_checked'), true)
    t.assert_equals(srv1:eval('return _G.test_failover.bootstrap_hook_checked'), true)
    t.assert_equals(srv1:eval('return _G.test_failover.bootstrap_activation_overlapped'), false)
    t.assert_equals(srv1:eval([[return box.space._bucket ~= nil
        and require('vshard').storage.internal.is_master]]), true)

    -- Recover the provisional keeper after a restart during provider outage.
    g.client:drop_session()
    g.state_provider:stop()
    srv1:stop()
    srv1:start()
    helpers.retrying({timeout = 30}, function()
        t.assert_equals(srv1:eval([[
            return require('cartridge.confapplier').get_state()
        ]]), 'RolesConfigured')
    end)
    t.assert_equals(srv1:eval('return box.info.ro'), true)

    g.state_provider:start()
    helpers.retrying({timeout = 30}, function()
        t.assert_equals(srv1:eval('return box.info.ro'), false)
        local session = g.client:get_session()
        t.assert_equals(session:get_leaders()[storage2_uuid], nil)
        t.assert_equals(session:get_vclockkeeper(storage2_uuid).instance_uuid, storage2_1_uuid)
    end)
    edit_topology({
        replicasets = {{uuid = router_uuid, roles = {'vshard-router', 'failover-coordinator'}}},
    })

    helpers.retrying({timeout = 30}, function()
        local leaders = g.client:get_session():get_leaders()
        t.assert_equals(leaders[storage2_uuid], storage2_1_uuid,
            'State provider must have the correct leader for new replicaset')
    end)

    helpers.retrying({timeout = 30}, function()
        t.assert_equals(helpers.list_cluster_issues(g.cluster.main_server), {})
    end)
end)
