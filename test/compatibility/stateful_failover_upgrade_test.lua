local fio = require('fio')
local t = require('luatest')

local etcd2_client = require('cartridge.etcd2-client')
local stateboard_client = require('cartridge.stateboard-client')
local helpers = require('test.helper')

local g = t.group('compatibility.stateful_failover_upgrade', {
    {provider = 'etcd2'}, {provider = 'tarantool'},
})

local old = os.getenv('CARTRIDGE_OLDER_PATH')
local storage_uuid = helpers.uuid('b')

local function set_failover(server, params)
    return server:call('package.loaded.cartridge.failover_set_params', {params})
end

local function restart_with_version(server, directory)
    server:stop()
    server.chdir = directory
    server:start()
end

local function start_provider(cg)
    local params = {mode = 'stateful', state_provider = cg.params.provider}
    if cg.params.provider == 'etcd2' then
        local etcd_path = os.getenv('ETCD_PATH')
        t.skip_if(etcd_path == nil, 'etcd missing')

        local uri = 'http://127.0.0.1:14031'
        cg.provider = helpers.Etcd:new({
            etcd_path = etcd_path,
            workdir = fio.pathjoin(cg.datadir, 'etcd'),
            client_url = uri,
            peer_url = 'http://127.0.0.1:17031',
        })
        params.etcd2_params = {prefix = 'rolling_upgrade_test', endpoints = {uri}, lock_delay = 3}
        cg.client = etcd2_client.new({
            prefix = params.etcd2_params.prefix,
            endpoints = {uri},
            lock_delay = 3,
            username = '',
            password = '',
            request_timeout = 1,
        })
    else
        local password = helpers.random_cookie()
        cg.provider = helpers.Stateboard:new({
            command = helpers.entrypoint('srv_stateboard'),
            chdir = fio.abspath(old),
            workdir = fio.pathjoin(cg.datadir, 'stateboard'),
            net_box_port = 14431,
            net_box_credentials = {user = 'client', password = password},
            env = {TARANTOOL_LOCK_DELAY = 2, TARANTOOL_PASSWORD = password},
        })
        params.tarantool_params = {uri = cg.provider.net_box_uri, password = password}
        cg.client = stateboard_client.new({uri = cg.provider.net_box_uri, password = password, call_timeout = 1})
    end
    cg.provider:start()
    return params
end

g.after_each(function(cg)
    if cg.cluster ~= nil then
        cg.cluster:stop()
    end
    if cg.provider ~= nil then
        cg.provider:stop()
    end
    if cg.datadir ~= nil then
        fio.rmtree(cg.datadir)
    end
end)

function g.test_switch_protocol_after_rolling_restart(cg)
    t.skip_if(old == nil, 'No older version provided')
    t.skip_if(os.getenv('CARTRIDGE_DOWNGRADE') == 'true', 'Tested with the preceding release')

    cg.datadir = fio.tempdir()
    local params = start_provider(cg)
    local legacy_dir = fio.abspath(old)
    local current_dir = helpers.project_root
    cg.cluster = helpers.Cluster:new({
        datadir = cg.datadir,
        server_command = helpers.entrypoint('srv_basic'),
        cookie = helpers.random_cookie(),
        replicasets = {{
            uuid = helpers.uuid('a'), roles = {'failover-coordinator'},
            servers = {{alias = 'coordinator', chdir = legacy_dir}},
        }, {
            uuid = storage_uuid, roles = {},
            servers = {{alias = 'leader', chdir = legacy_dir}, {alias = 'follower', chdir = legacy_dir}},
        }},
    })
    cg.cluster:start()
    local coordinator = cg.cluster:server('coordinator')
    local leader = cg.cluster:server('leader')
    local follower = cg.cluster:server('follower')
    t.assert(set_failover(coordinator, params))

    helpers.retrying({}, function()
        local session = cg.client:get_session()
        local appointments
        if cg.params.provider == 'etcd2' then
            appointments = t.assert(session:get_leaders({allow_legacy = true}))
        else
            appointments = t.assert(session:get_leaders())
        end
        t.assert_equals(appointments[storage_uuid], leader.instance_uuid)
        t.assert_equals(leader:eval('return box.info.ro'), false)
    end)
    t.assert(set_failover(coordinator, {mode = 'disabled'}))
    helpers.retrying({}, function()
        local session = cg.client:get_session()
        t.assert_equals({session:get_coordinator()}, {})
    end)

    local function resume_stateful()
        return set_failover(coordinator, {mode = 'stateful', rolling_upgrade = true})
    end

    local function assert_resume_fails(message)
        local ok, err = resume_stateful()
        t.assert_equals(ok, nil)
        t.assert_str_contains(err.err, message)
        t.assert_equals(coordinator:call('package.loaded.cartridge.failover_get_params').mode, 'disabled')
    end

    restart_with_version(coordinator, current_dir)
    assert_resume_fails('Verify that all enabled instances were upgraded')

    restart_with_version(follower, current_dir)
    local tuple = {1, 'write during upgrade'}
    leader:exec(function(tuple)
        local space = box.schema.space.create('rolling_upgrade_test')
        space:create_index('primary')
        space:insert(tuple)
    end, {tuple})
    restart_with_version(leader, current_dir)
    t.assert_equals(leader:eval('return box.space.rolling_upgrade_test:get(1):totable()'), tuple)

    -- One instance can return to the old release before cutover.
    restart_with_version(follower, legacy_dir)
    t.assert_equals(follower:eval('return box.info.ro'), true)
    assert_resume_fails('Verify that all enabled instances were upgraded')
    restart_with_version(follower, current_dir)

    if cg.params.provider == 'tarantool' then
        assert_resume_fails('get_appointment')
        restart_with_version(cg.provider, current_dir)
    end

    follower:eval([[box.cfg({election_mode = 'voter'})]])
    assert_resume_fails('Tarantool elections must be off during the upgrade')
    follower:eval([[box.cfg({election_mode = 'off'})]])

    helpers.retrying({}, function() t.assert(resume_stateful()) end)
    helpers.retrying({}, function()
        local appointment = t.assert(cg.client:get_session():get_appointment(storage_uuid))
        t.assert_equals(appointment.instance_uuid, leader.instance_uuid)
        t.assert_equals(appointment.vclockkeeper.instance_uuid, leader.instance_uuid)
        t.assert_equals(leader:eval('return box.info.ro'), false)
    end)
    t.assert(coordinator:call('package.loaded.cartridge.failover_promote', {{[storage_uuid] = follower.instance_uuid}}))
    t.assert_equals(leader:eval('return box.info.ro'), true)
    t.assert_equals(follower:eval('return box.space.rolling_upgrade_test:get(1):totable()'), tuple)
end
