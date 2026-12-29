local fio = require('fio')
local t = require('luatest')
local helpers = require('test.helper')

local g = t.group()

local function read_tuple(server)
    return server:eval([[return box.space.upgrade_check:get{1}:totable()]])
end

g.after_each(function()
    if g.cluster ~= nil then
        g.cluster:stop()
        fio.rmtree(g.cluster.datadir)
        g.cluster = nil
    end
end)

function g.test_cold_upgrade_from_membership()
    local legacy_path = os.getenv('CARTRIDGE_OLDER_PATH')
    t.skip_if(legacy_path == nil, 'Set CARTRIDGE_OLDER_PATH to a Cartridge 2.18.1 installation')
    legacy_path = fio.abspath(legacy_path)
    local legacy_lua = fio.pathjoin(legacy_path, '.rocks/share/tarantool')
    local legacy_lib = fio.pathjoin(legacy_path, '.rocks/lib/tarantool')

    local replicaset_uuid = helpers.uuid('a')
    g.cluster = helpers.Cluster:new({
        datadir = fio.tempdir(),
        server_command = fio.abspath(helpers.entrypoint('srv_basic')),
        cookie = helpers.random_cookie(),
        env = {
            LUA_PATH = legacy_lua .. '/?.lua;' .. legacy_lua .. '/?/init.lua;;',
            LUA_CPATH = legacy_lib .. '/?.so;;',
            TARANTOOL_FORBID_HOTRELOAD = 'true',
            TARANTOOL_DISABLE_SYNCHRO_MODE = 'true',
        },
        replicasets = {{
            uuid = replicaset_uuid,
            roles = {},
            servers = {{
                alias = 'leader',
                instance_uuid = helpers.uuid('a', 'a', 1),
            }, {
                alias = 'replica',
                instance_uuid = helpers.uuid('a', 'a', 2),
            }},
        }},
    })

    local leader, replica = unpack(g.cluster.servers)
    for _, server in ipairs(g.cluster.servers) do
        server.chdir = legacy_path
        t.Server.start(server)
        g.cluster:retrying({}, function()
            server:graphql({query = '{ servers { uri } }'})
        end)
        server:join_cluster(leader)
        g.cluster:retrying({}, function() server:connect_net_box() end)
        t.assert_equals(server:eval([[return require('cartridge').VERSION]]), '2.18.1')
        t.assert_equals(server:eval([[return require('membership').myself().uri]]), server.advertise_uri)
        g.cluster:wait_until_healthy(server)
    end

    local tuple = {1, 'written before the upgrade'}
    leader:eval([[
        local space = box.schema.space.create('upgrade_check')
        space:create_index('primary')
        space:insert(...)
        box.snapshot()
    ]], {tuple})
    g.cluster:retrying({}, function()
        t.assert_equals(read_tuple(replica), tuple)
    end)

    g.cluster:stop()
    for _, server in ipairs(g.cluster.servers) do
        server.chdir = nil
        server.env.LUA_PATH = nil
        server.env.LUA_CPATH = nil
        -- Recover peers from the topology on disk.
        server.env.TARANTOOL_SWIM_BROADCAST = 'false'
        t.Server.start(server)
    end

    for _, server in ipairs(g.cluster.servers) do
        g.cluster:retrying({}, function() server:connect_net_box() end)
        t.assert(server:eval([[return package.loaded['cartridge.swim'] ~= nil]]))
        g.cluster:wait_until_healthy(server, {timeout = 15})
        t.assert_equals(read_tuple(server), tuple)
        local topology = server:graphql({query = [[{
            servers { uuid status replicaset { uuid } }
        }]]}).data.servers
        t.assert_items_equals(topology, {{
            uuid = leader.instance_uuid,
            status = 'healthy',
            replicaset = {uuid = replicaset_uuid},
        }, {
            uuid = replica.instance_uuid,
            status = 'healthy',
            replicaset = {uuid = replicaset_uuid},
        }})
    end
end
