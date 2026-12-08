local fio = require('fio')
local t = require('luatest')
local g = t.group()

local log = require('log')
local utils = require('cartridge.utils')

local helpers = require('test.helper')

g.before_each(function()
    g.cluster = helpers.Cluster:new({
        datadir = fio.tempdir(),
        server_command = helpers.entrypoint('srv_basic'),
        cookie = helpers.random_cookie(),
        replicasets = {{
            uuid = helpers.uuid('a'),
            roles = {'myrole'},
            servers = {{
                alias = 'master',
                instance_uuid = helpers.uuid('a', 'a', 1)
            },
            {
                alias = 'slave',
                instance_uuid = helpers.uuid('a', 'a', 2)
            }},
        }},
    })
    g.cluster:start()

    helpers.retrying({}, function()
        g.cluster.main_server:graphql({query = [[
            mutation { cluster {
                failover_params(
                    mode: "eventual"
                    failover_timeout: 3
                ) { failover_timeout }
            }}
        ]]})
    end)

    log.warn('Failover enabled')

    g.master = g.cluster:server('master')
    g.slave = g.cluster:server('slave')
end)

g.after_each(function()
    g.cluster:stop()
    fio.rmtree(g.cluster.datadir)
end)

local function is_master(srv)
    return srv:eval([[
        return package.loaded['mymodule'].is_master()
    ]])
end

local function get_leader(srv)
    return srv:eval([[
        local failover = require('cartridge.failover')
        return failover.get_active_leaders()[box.info.cluster.uuid]
    ]])
end

local function rpc_get_candidate(srv)
    return srv:eval([[
        local get_candidates = require('cartridge').rpc_get_candidates
        local candidates = get_candidates('myrole', {leader_only = true})
        if #candidates == 0 then
            error('No rpc candidates available', 0)
        end
        return candidates[1]
    ]])
end

local function get_upstream_info(srv)
    local info = srv:graphql({
        query = [[query($uuid: String!) {
            servers(uuid: $uuid) {
                uuid
                boxinfo {replication {replication_info {
                    uuid
                    upstream_status
                    upstream_message
                }}}
            }
        }]],
        variables = {uuid = srv.instance_uuid},
    }).data.servers[1].boxinfo.replication.replication_info

    for _, v in pairs(info) do
        if v.uuid ~= srv.instance_uuid then
            return v
        end
    end
end

function g.test_state_during_on_apply_config()
    local states = g.master:exec(function()
        local confapplier = require('cartridge.confapplier')
        local roles = require('cartridge.roles')
        local fiber = require('fiber')
        local patch_config = require('cartridge').config_patch_clusterwide
        local on_apply_config = roles.on_apply_config
        local states = {}
        roles.on_apply_config = function(conf, state)
            states.before = confapplier.get_state()
            states.result = state
            fiber.yield()
            states.after = confapplier.get_state()
            return on_apply_config(conf, state)
        end

        assert(confapplier.wish_state('RolesConfigured') == 'RolesConfigured')
        local ok, result, err = pcall(patch_config, {test = 'on_apply_config'})
        roles.on_apply_config = on_apply_config
        assert(ok and result, err or result)
        states.final = confapplier.get_state()
        return states
    end)
    t.assert_equals(states, {
        before = 'ConfiguringRoles',
        result = 'RolesConfigured',
        after = 'ConfiguringRoles',
        final = 'RolesConfigured',
    })
end

function g.test_failover()
    local function _ro_map()
        local resp = g.cluster:server('slave'):graphql({query = [[{
            servers { alias boxinfo { general {ro} } }
        }]]})

        local ret = {}
        for _, srv in pairs(resp.data.servers) do
            if srv.boxinfo == nil then
                ret[srv.alias] = box.NULL
            else
                ret[srv.alias] = srv.boxinfo.general.ro
            end
        end

        return ret
    end

    --------------------------------------------------------------------
    t.assert_equals(is_master(g.slave), false)
    t.assert_equals(_ro_map(), {
        master = false,
        slave = true,
    })

    t.helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(g.master), {})
    end)

    --------------------------------------------------------------------
    g.master:stop()

    t.helpers.retrying({}, function()
        t.assert_equals(is_master(g.slave), true)
    end)
    t.assert_equals(_ro_map(), {
        master = box.NULL,
        slave = false,
    })
    t.helpers.retrying({}, function()
        local issues = helpers.list_cluster_issues(g.slave)
        t.assert_covers(issues[1], {
            level = 'critical',
            replicaset_uuid = helpers.uuid('a'),
            instance_uuid = helpers.uuid('a', 'a', 2),
            topic = 'replication',
        })
        t.assert_str_matches(
            issues[1].message,
            'Replication from localhost:13301 %(master%)' ..
            ' to localhost:13302 %(slave%) state "disconnected" .+'
        )
        t.assert_equals(issues[2], nil)
    end)

    --------------------------------------------------------------------
    log.warn('Restarting master')
    g.master:start()

    t.helpers.retrying({}, function()
        t.assert_equals(is_master(g.slave), false)
    end)
    t.assert_equals(is_master(g.master), true)
    t.assert_equals(_ro_map(), {
        master = false,
        slave = true,
    })

    t.helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(g.master), {})
    end)
end

function g.test_confapplier_race()
    -- Sequence of actions:
    --
    -- m|s: prepare_2pc (ok)
    -- m  : Trigger failover
    -- m  : ConfiguringRoles, sleep 0.5
    --   s: apply_2pc (ok)
    -- m  : Don't apply_2pc yet (state is inappropriate)
    -- m  : RolesConfigured
    -- m  : apply_config

    g.master:eval('f, arg = ...; loadstring(f)(arg)', {
        string.dump(function(uri)
            local myrole = require('mymodule')

            -- Monkeypatch validate_config to trigger failover
            myrole._validate_config_backup = myrole.validate_config
            myrole.validate_config = function()
                local member = require('membership').get_member(uri)
                require('membership.events').generate(
                    member.uri,
                    require('membership.options').DEAD,
                    100, -- incarnation, spread false rumor only once
                    member.payload
                )
                return true
            end

            -- Monkeypatch apply_config to be slower
            local slowdown_once = true
            myrole._apply_config_backup = myrole.apply_config
            myrole.apply_config = function()
                if slowdown_once then
                    require('fiber').sleep(0.5)
                    slowdown_once = false
                end
            end
        end),
        g.slave.advertise_uri
    })

    -- Trigger patch_clusterwide
    -- It should succeed
    g.master:graphql({query = [[
        mutation{ cluster{
            config(sections: [{filename: "x.txt", content: "XD"}]) { filename }
        }}
    ]]})
end

function g.test_leader_death()
    -- Sequence of actions:
    --
    -- m|s: prepare_2pc (ok)
    -- m  : ConfiguringRoles, sleep 0.2
    --   s: ConfiguringRoles, sleep 0.5
    -- m  : dies
    --   s: Don't trigger failover yet (state is inappropriate)
    --   s: RolesConfigured
    --   s: Trigger failover

    -- Monkeypatch apply_config on master to faint death
    g.master:eval('loadstring(...)()', {
        string.dump(function()
            local myrole = require('mymodule')
            myrole.apply_config = function()
                require('fiber').sleep(0.2)

                 -- faint death
                local membership = require('membership')
                membership.leave()
                membership.set_payload = function() end

                error("Apply fails sometimes, who'd have thought?", 0)
            end
        end)
    })

    -- Monkeypatch apply_config on slave to be slow
    g.slave:eval('loadstring(...)()', {
        string.dump(function()
            local myrole = require('mymodule')

            myrole._apply_config_backup = myrole.apply_config
            myrole.apply_config = function(conf, opts)
                require('fiber').sleep(0.5)
                require('log').warn('I am %s',
                    opts.is_master and 'leader' or 'looser'
                )
                return myrole._apply_config_backup(conf, opts)
            end
        end)
    })

    -- Trigger patch_clusterwide
    t.assert_error_msg_equals(
        [["localhost:13301": Apply fails sometimes, who'd have thought?]],
        function()
            return g.master:graphql({query = [[
                mutation{ cluster{
                    config(sections: [{filename: "y.txt", content: "XD"}]){ filename }
                }}
            ]]})
        end
    )

    t.helpers.retrying({}, function()
        t.assert_equals(is_master(g.slave), true)
    end)
end

function g.test_blinking_slow()
    -- Sequence of actions:
    --
    -- m  : dies
    --   s: Trigger failover
    --   s: ConfiguringRoles, sleep 0.5
    -- m  : repairs
    --   s: Don't trigger failover yet (state is inappropriate)
    --   s: RolesConfigured
    --   s: Trigger failover

    -- Monkeypatch apply_config on slave to be slow
    g.slave:eval('loadstring(...)()', {
        string.dump(function()
            local myrole = require('mymodule')

            myrole._apply_config_backup = myrole.apply_config
            myrole.apply_config = function(conf, opts)
                require('fiber').sleep(0.5)
                require('log').warn('I am %s',
                    opts.is_master and 'leader' or 'looser'
                )
                return myrole._apply_config_backup(conf, opts)
            end
        end)
    })

    -- Simulate master death
    g.slave:eval('loadstring(...)()', {
        string.dump(function()
            local events = require('membership.events')
            local opts = require('membership.options')
            events.generate('localhost:13301', opts.DEAD)
        end),
    })
    local ok, err = pcall(t.helpers.retrying, {}, function()
        assert(is_master(g.slave) == true)
    end)
    t.xfail_if(not ok, 'Flaky test')
    t.assert(ok, err)
    t.helpers.retrying({}, function()
        t.assert_equals(is_master(g.slave), false)
    end)
end

function g.test_blinking_fast()
    -- Sequence of actions:
    --
    --   s: Protect from becoming rw
    --   s: Fake ConfiguringRoles
    -- m  : dies
    -- m  : repairs
    --   s: RolesConfigured
    --   s: Shouldn't become writable

    helpers.protect_from_rw(g.slave)

    local ok, err = pcall(g.slave.exec, g.slave, function()
        local log = require('log')
        local fiber = require('fiber')
        local myrole = require('mymodule')
        local confapplier = require('cartridge.confapplier')

        -- 1. Make apply_config yield
        myrole._apply_config_backup = myrole.apply_config
        myrole.apply_config = function(conf, opts)
            fiber.sleep(0)
            return myrole._apply_config_backup(conf, opts)
        end

        -- 2. Prevent triggering failover yet
        log.info('Fake set_state -> ConfiguringRoles')
        confapplier.set_state('ConfiguringRoles')

        local opts = require('membership.options')
        local events = require('membership.events')
        local membership = require('membership')
        local m = membership.get_member('localhost:13301')

        -- 3. Produce an event, make failover fiber to wish state
        log.info('Produce false rumor (master death)')
        events.generate(m.uri, opts.DEAD, m.incarnation, m.payload)
        fiber.sleep(0)
        log.info('Produce false rumor (master resurrected)')
        events.generate(m.uri, opts.ALIVE, m.incarnation+1, m.payload)
        fiber.sleep(0)

        log.info('Fake set_state -> RolesConfigured')
        confapplier.set_state('RolesConfigured')

        -- 4. Wait when failover step
        return assert(confapplier.wish_state('ConfiguringRoles') == 'ConfiguringRoles') and
            assert(confapplier.wish_state('RolesConfigured') == 'RolesConfigured')
    end)

    t.xfail_if(not ok, "Don't rely on eventual failover")
    t.assert(ok, err)

    t.assert_error_msg_equals("timed out",
        function() g.slave:call('box.ctl.wait_rw', {1}) end
    )
    helpers.unprotect(g.slave)
end

function g.test_fiber_cancel()
    -- Sequence of actions:
    --
    --   s: Fake ConfiguringRoles
    -- m  : dies
    --   s: Don't trigger failover yet (state is inappropriate)
    --   s: RolesConfigured
    --   s: Reapply config -> restart failover fiber
    --   s: ConfiguringRoles (is_leader = true)
    --   s: RolesConfigured
    -- m  : repairs
    --   s: Trigger failover (is_leader = false)

    local future = g.slave:eval(
        'return pcall(box.ctl.wait_rw)', nil,
        {is_async = true}
    )

    g.slave:eval('loadstring(...)()', {
        string.dump(function()
            local log = require('log')
            local fiber = require('fiber')
            local opts = require('membership.options')
            local events = require('membership.events')
            local confapplier = require('cartridge.confapplier')
            local clusterwide_config = confapplier.get_active_config()
            local myrole = require('mymodule')

            -- 1. Monkeypatch apply_config to be slow
            myrole._apply_config_backup = myrole.apply_config
            myrole.apply_config = function(conf, opts)
                if not pcall(fiber.sleep, 0.5) then
                    log.error('DANGER! Apply_config fiber aborted!')
                    os.exit(-1)
                end
                require('log').warn('I am %s',
                    opts.is_master and 'leader' or 'looser'
                )
                return myrole._apply_config_backup(conf, opts)
            end

            -- 2. Prevent triggering failover yet
            log.info('Fake set_state -> ConfiguringRoles')
            confapplier.set_state('ConfiguringRoles')

            -- 3. Produce an event, make failover fiber to wish state
            log.info('Produce false rumor')
            events.generate('localhost:13301', opts.DEAD)
            fiber.sleep(0)

            log.info('Fake set_state -> RolesConfigured')
            confapplier.set_state('RolesConfigured')

            -- 4. Cancel fiber by reappplying config
            log.info('Reapply config')
            confapplier.validate_config(clusterwide_config)
            confapplier.apply_config(clusterwide_config)
        end)
    })

    t.assert_equals(future:wait_result(5), {true})
    t.helpers.retrying({}, function()
        t.assert_equals(is_master(g.slave), false)
    end)
end


function g.test_leader_recovery()
    -- Old leader shouldn't take its role until recovery is finished
    -- Simulate long recovery by temporarily disabling iproto on a slave
    g.master:stop()
    g.slave:eval("box.cfg({listen = box.NULL})")

    log.info('--------------------------------------------------------')
    g.master:start()
    helpers.wish_state(g.master, 'ConnectingFullmesh')
    helpers.protect_from_rw(g.master)

    t.assert_equals(
        get_upstream_info(g.master),
        {
            uuid = g.slave.instance_uuid,
            upstream_status = box.NULL,
            upstream_message = box.NULL,
        }
    )
    t.assert_covers(
        get_upstream_info(g.slave),
        {
            uuid = g.master.instance_uuid,
            upstream_status = "disconnected",
            -- upstream_message - not checked
        }
    )
    t.assert_error_msg_equals(
        "No rpc candidates available",
        rpc_get_candidate, g.master
    )
    t.assert_equals(rpc_get_candidate(g.slave), g.slave.advertise_uri)
    t.assert_equals(get_leader(g.slave), g.slave.instance_uuid)
    t.assert_equals(is_master(g.slave), true)
    t.assert_equals(is_master(g.master), box.NULL)

    helpers.unprotect(g.master)
    -- Simulate the end of recovery (successfull)
    g.slave:eval("box.cfg({listen = ...})", {g.slave.net_box_port})
    g.cluster:wait_until_healthy(g.slave)

    t.assert_equals(
        get_upstream_info(g.master),
        {
            uuid = g.slave.instance_uuid,
            upstream_status = "follow",
            upstream_message = box.NULL,
        }
    )
    t.assert_equals(
        get_upstream_info(g.slave),
        {
            uuid = g.master.instance_uuid,
            upstream_status = "follow",
            upstream_message = box.NULL,
        }
    )
    t.assert_equals(rpc_get_candidate(g.slave), g.master.advertise_uri)
    t.assert_equals(get_leader(g.slave), g.master.instance_uuid)
    t.assert_equals(get_leader(g.master), g.master.instance_uuid)
    t.assert_equals(is_master(g.slave), false)
    t.assert_equals(is_master(g.master), true)
end

function g.test_orphan_connect_timeout()
    -- If the master can't connect to the slave in
    -- <TARANTOOL_REPLICATION_CONNECT_TIMEOUT> seconds
    -- it stays in ConnectingFullmesh state until it reconnects

    g.master:stop()
    g.slave:stop()

    log.info('--------------------------------------------------------')
    g.master.env['TARANTOOL_REPLICATION_CONNECT_TIMEOUT'] = 1
    g.master:start()
    helpers.wish_state(g.master, 'ConnectingFullmesh')
    t.assert_equals(
        g.master:graphql({
            query = [[ { servers {uuid message} } ]]
        }).data.servers,
        {{
            uuid = g.master.instance_uuid,
            message = "ConnectingFullmesh",
        }, {
            uuid = g.slave.instance_uuid,
            message = "",
        }}
    )
    helpers.wish_state(g.master, 'ConnectingFullmesh')

    local issues = helpers.list_cluster_issues(g.master)
    table.sort(issues, function(a, b) return a.topic < b.topic end)
    t.helpers.retrying({}, function()
        t.assert_equals(issues, {{
            level = 'critical',
            replicaset_uuid = helpers.uuid('a'),
            instance_uuid = helpers.uuid('a', 'a', 1),
            message = "Replication from localhost:13302" ..
                -- slave alias is unknown due to restart
                " to localhost:13301 (master) isn't running",
            topic = 'replication',
        }, {
            instance_uuid = box.NULL,
            level = "critical",
            message = "All instances are unhealthy in replicaset "..
                "aaaaaaaa-0000-0000-0000-000000000000",
            replicaset_uuid = helpers.uuid('a'),
            topic = "unhealthy_replicasets",
        }, })
    end)

    log.info('--------------------------------------------------------')
    g.slave:start()
    g.cluster:wait_until_healthy(g.slave)
    helpers.wish_state(g.slave, 'RolesConfigured')
    helpers.wish_state(g.master, 'RolesConfigured')

    t.assert_equals(
        get_upstream_info(g.slave),
        {
            uuid = g.master.instance_uuid,
            upstream_status = "follow",
            upstream_message = box.NULL,
        }
    )

    t.assert_equals(rpc_get_candidate(g.slave), g.master.advertise_uri)
    t.assert_equals(get_leader(g.slave), g.master.instance_uuid)
    t.assert_equals(is_master(g.slave), false)
    t.assert_equals(is_master(g.master), true)

    t.helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(g.slave), {})
    end)
end

function g.test_quorum_one()
    -- It's possible to avoid orphan status by explicitly specifying
    -- TARANTOOL_REPLICATION_CONNECT_QUORUM = 1 (or 0)

    g.master:stop()
    g.slave:stop()

    log.info('--------------------------------------------------------')
    g.master.env['TARANTOOL_REPLICATION_CONNECT_QUORUM'] = 1
    g.master:start()
    helpers.wish_state(g.master, 'RolesConfigured', 10)

    t.assert_equals(rpc_get_candidate(g.master), g.master.advertise_uri)
    t.assert_equals(get_leader(g.master), g.master.instance_uuid)
    t.assert_equals(is_master(g.master), true)

    g.slave:start()
    g.cluster:wait_until_healthy(g.slave)

    t.assert_equals(
        -- slave <- master replication is established instantly
        get_upstream_info(g.slave),
        {
            uuid = g.master.instance_uuid,
            upstream_status = "follow",
            upstream_message = box.NULL,
        }
    )

    g.cluster:retrying({}, function()
        -- it make take some time to reconnect
        -- master <- slave replication
        -- (since the master retries every 1.0s)
        t.assert_equals(
            get_upstream_info(g.master),
            {
                uuid = g.slave.instance_uuid,
                upstream_status = "follow",
                upstream_message = box.NULL,
            }
        )
    end)

    t.assert_equals(rpc_get_candidate(g.slave), g.master.advertise_uri)
    t.assert_equals(get_leader(g.slave), g.master.instance_uuid)
    t.assert_equals(is_master(g.slave), false)
end

function g.test_restart_both()
    g.cluster:stop()
    g.cluster:start()
    helpers.wish_state(g.master, 'RolesConfigured')
    helpers.wish_state(g.slave, 'RolesConfigured')

    t.assert_equals(
        get_upstream_info(g.master),
        {
            uuid = g.slave.instance_uuid,
            upstream_status = "follow",
            upstream_message = box.NULL,
        }
    )

    t.assert_equals(
        get_upstream_info(g.slave),
        {
            uuid = g.master.instance_uuid,
            upstream_status = "follow",
            upstream_message = box.NULL,
        }
    )

    g.cluster:wait_until_healthy()
    t.helpers.retrying({}, function()
        t.assert_equals(helpers.list_cluster_issues(g.master), {})
    end)
end

function g.test_operation_error()
    g.slave:eval([[
        local mymodule = package.loaded['mymodule']
        mymodule.apply_config = function()
            error('Artificial Error', 0)
        end
    ]])

    local uA = helpers.uuid('a')
    local set_roles = [[
        local uuid, roles = ...
        local ok, err = require("cartridge").admin_edit_topology({
            replicasets = {{uuid = uuid, roles = roles}}
        })

        if ok == nil then
            return nil, err
        end

        return true
    ]]

    local ok, err = g.master:eval(set_roles, {uA, {}})
    t.assert_equals({ok, err}, {true, nil})

    local ok, err = g.master:eval(set_roles, {uA, {'myrole'}})
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'ApplyConfigError',
        err = '"localhost:13302": Artificial Error',
    })

    local ok, err = g.master:eval(set_roles, {uA, {}})
    t.assert_equals({ok, err}, {true, nil})
end

function g.test_prepare_state_error()
    local set_state = [[
        require('cartridge.confapplier').set_state(...)
    ]]
    local set_timeout = [[
        require('cartridge.vars').new('cartridge.confapplier').
        state_notification_timeout = ...
    ]]
    g.slave:eval(set_state, {'ConfiguringRoles'})
    g.slave:eval(set_timeout, {math.huge})

    local res, err = g.master:call(
        'package.loaded.cartridge.config_patch_clusterwide',
        {{}}
    )

    -- prepare_2pc should return a wrong state error before it is
    -- timed out.
    t.assert_equals(res, nil)
    t.assert_equals(err.err,
        '\"localhost:13302\": Instance state is ConfiguringRoles,'..
        ' can\'t apply config in this state'
    )
end

local q_get_state = [[
    local confapplier = require('cartridge.confapplier')
    return confapplier.get_state()
]]

function g.test_init_error()
    -- Even if instance enters InitError or BootError state
    -- remote-control should accept connections

    -- Cause InitError 1
    utils.file_write(g.slave.workdir .. '/config/vshard_groups.yml', 'null')
    g.slave:stop()
    g.slave:start()

    local state, err = g.slave:eval(q_get_state)
    t.assert_equals(state, 'InitError')
    t.assert_covers(err, {
        class_name = 'ValidateConfigError',
        err = 'section vshard must be a table',
    })

    local ok, err = g.master:call(
        'package.loaded.cartridge.config_patch_clusterwide',
        {{['new_entry.txt'] = '42'}}
    )
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'Prepare2pcError',
        err = [["localhost:13302": Instance state is InitError,]] ..
            [[ can't apply config in this state]]
    })

    -- Cause InitError 2
    utils.file_write(g.slave.workdir .. '/config/topology.yml', '}{')
    g.slave:stop()
    g.slave:start()

    local state, err = g.slave:eval(q_get_state)
    t.assert_equals(state, 'InitError')
    t.assert_covers(err, {
        class_name = 'LoadConfigError',
        err = 'Error parsing section "topology.yml": unexpected END event',
    })

    local ok, err = g.master:call(
        'package.loaded.cartridge.config_patch_clusterwide',
        {{['new_entry.txt'] = '42'}}
    )
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'Prepare2pcError',
        err = [["localhost:13302": Instance state is InitError,]] ..
            [[ can't apply config in this state]]
    })
end

function g.test_boot_error()
    utils.file_write(g.slave.workdir .. '/config/topology.yml', '{}')
    g.slave:stop()
    g.slave:start()

    local state, err = g.slave:eval(q_get_state)
    t.assert_equals(state, 'BootError')
    t.assert_covers(err, {
        class_name = 'BootError',
        err = 'Server ' .. g.slave.instance_uuid ..
            ' not in clusterwide config, no idea what to do now',
    })

    local ok, err = g.master:call(
        'package.loaded.cartridge.config_patch_clusterwide',
        {{['new_entry.txt'] = '42'}}
    )
    t.assert_equals(ok, nil)
    t.assert_covers(err, {
        class_name = 'Prepare2pcError',
        err = [["localhost:13302": Instance state is BootError,]] ..
            [[ can't apply config in this state]]
    })
end
