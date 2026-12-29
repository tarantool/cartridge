local fio = require('fio')
local t = require('luatest')
local g = t.group()

local helpers = require('test.helper')

g.before_all = function()
    g.server = helpers.Server:new({
        workdir = fio.tempdir(),
        alias = 'dummy',
        command = helpers.entrypoint('srv_basic'),
        http_port = 8181,
        cluster_cookie = 'test-cluster-cookie',
        advertise_port = 13301,
        env = {
            TARANTOOL_CUSTOM_PROC_TITLE = 'test-title',
            TARANTOOL_SWIM_ACK_TIMEOUT = 0.1,
        },
    })

    g.server:start()

    t.helpers.retrying({timeout = 5}, function()
        g.server:graphql({query = '{ servers { uri } }'})
    end)
end

g.after_all = function()
    g.server:stop()
    fio.rmtree(g.server.workdir)
end

function g.test_uninitialized()
    local resp = g.server:graphql({
        query = [[
            {
                servers {
                    uri
                    clock_delta
                    replicaset { roles }
                }
                replicasets {
                    status
                }
                cluster {
                    self {
                        uri
                        uuid
                        alias
                    }
                    suggestions {
                        refine_uri { uuid }
                        force_apply { uuid }
                        disable_servers { uuid }
                        restart_replication { uuid }
                    }
                    can_bootstrap_vshard
                    vshard_bucket_count
                }
            }
        ]]
    })

    local servers = resp['data']['servers']
    t.assert_equals(#servers, 1)
    t.assert_equals(servers[1], {
        uri = 'localhost:13301',
        clock_delta = 0,
        replicaset = box.NULL
    })


    local replicasets = resp['data']['replicasets']
    t.assert_equals(#replicasets, 0)

    t.assert_equals(resp['data']['cluster']['self'], {
        uri = 'localhost:13301',
        alias = 'dummy',
        uuid = box.NULL
    })

    t.assert_equals(resp['data']['cluster']['suggestions'], {
        refine_uri = box.NULL,
        force_apply = box.NULL,
        disable_servers = box.NULL,
        restart_replication = box.NULL,
    })

    t.assert_equals(resp['data']['cluster']['can_bootstrap_vshard'], false)
    t.assert_equals(resp['data']['cluster']['vshard_bucket_count'], 3000)

    t.assert_error_msg_contains(
        [[Invalid attempt to call join_server().]] ..
        [[ This instance isn't bootstrapped yet]] ..
        [[ and advertises uri="localhost:13301"]] ..
        [[ while you are joining uri="127.0.0.1:13301".]],
        function()
            g.server:graphql({
                query = [[
                    mutation {
                        join_server(uri: "127.0.0.1:13301")
                    }
                ]]
            })
        end
    )

    -- edit_topology message slightly differs from join_server
    t.assert_error_msg_equals(
        [["127.0.0.1:13301": Missing localhost:13301 in clusterwide config,]] ..
        [[ check advertise_uri correctness]],
        function()
            return g.server:graphql({query = [[
                mutation{ cluster {
                    edit_topology(replicasets: [{
                        join_servers: [{uri: "127.0.0.1:13301"}]
                    }]) { servers { uri } }
                }}
            ]]})
        end
    )

    local resp = g.server:graphql({
        query = [[{
            cluster { failover }
        }]]
    })

    t.assert_equals(resp['data']['cluster']['failover'], false)

    t.assert_error_msg_contains(
        "Current instance isn't bootstrapped yet",
        function()
            return g.server:graphql({
                query = [[
                    mutation {
                        cluster { failover(enabled: false) }
                    }
                ]]
            })
        end
    )

    t.assert_error_msg_contains(
        "Current instance isn't bootstrapped yet",
        function()
            return g.server:graphql({
                query = [[
                    mutation { cluster { config(sections: []) { filename } } }
                ]]
            })
        end
    )
    t.assert_error_msg_contains(
        "Current instance isn't bootstrapped yet",
        function()
            return g.server:graphql({
                query = [[
                    query { cluster { config { filename } } }
                ]]
            })
        end
    )


    t.assert_error_msg_contains(
        "Current instance isn't bootstrapped yet",
        function()
            return g.server:graphql({
                query = [[
                    mutation { cluster { schema(as_yaml: "") { as_yaml } } }
                ]]
            })
        end
    )
    t.assert_error_msg_contains(
        "Current instance isn't bootstrapped yet",
        function()
            return g.server:graphql({
                query = [[
                    query { cluster { schema {as_yaml} } }
                ]]
            })
        end
    )

    t.assert_equals(
        g.server:eval([[return require('title').get()]]),
        'tarantool srv_basic.lua: test-title',
        "Instance's title wasn't set")
end

function g.test_swim_options()
    local info = g.server:exec(function()
        return require('cartridge.swim').info()
    end)
    t.assert_covers(info, {
        uri = '127.0.0.1:13301',
        status = 'alive',
        heartbeat_rate = 0.2,
        ack_timeout = 0.1,
    })
end

function g.test_configured_swim_peer_needs_a_response()
    local ok, err = g.server:exec(function()
        local swim = require('cartridge.swim')
        local peer_uri = 'localhost:9'
        swim.set_peers({peer_uri}, false)
        assert(swim.get_member(peer_uri) == nil)
        return swim.probe(peer_uri)
    end)
    t.assert_equals(ok, nil)
    t.assert_equals(err, 'no response')
end

function g.test_rpc()
    local candidates = g.server:call(
        'package.loaded.cartridge.rpc_get_candidates',
        {'myrole-permanent'}
    )
    t.assert_equals(candidates, {})

    local _, err = g.server:call(
        'package.loaded.cartridge.rpc_call',
        {'myrole-permanent', 'unknown'}
    )
    t.assert_covers(err, {
        class_name = "RemoteCallError",
        err = 'No remotes with role "myrole-permanent" available',
    })
end

function g.test_issues()
    t.assert_equals(helpers.list_cluster_issues(g.server), {})
end
