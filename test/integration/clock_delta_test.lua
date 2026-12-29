local fio = require('fio')
local t = require('luatest')
local g = t.group()

local helpers = require('test.helper')

g.before_all(function()
    g.cluster = helpers.Cluster:new({
        datadir = fio.tempdir(),
        use_vshard = false,
        server_command = helpers.entrypoint('srv_basic'),
        cookie = helpers.random_cookie(),
        replicasets = {{
            alias = 'clock',
            roles = {},
            servers = {{alias = 'observer'}, {alias = 'slow'}, {alias = 'fast'}},
        }},
    })
    g.cluster:start()
    g.observer = g.cluster:server('observer')
    g.slow = g.cluster:server('slow')
    g.fast = g.cluster:server('fast')
end)

g.after_all(function()
    g.cluster:stop()
    fio.rmtree(g.cluster.datadir)
end)

local function set_offset(server, seconds)
    server:exec(function(offset)
        local fiber = require('fiber')
        fiber.test_original_time64 = fiber.test_original_time64 or fiber.time64
        fiber.time64 = function()
            return fiber.test_original_time64() + offset * 1e6
        end
    end, {seconds})
end

local function clock_issue(server)
    return helpers.table_find_by_attr(helpers.list_cluster_issues(server), 'topic', 'clock')
end

local function assert_offsets(server, expected)
    local response = server:graphql({query = '{ servers { alias clock_delta } }'})
    for alias, offset in pairs(expected) do
        local peer = assert(helpers.table_find_by_attr(response.data.servers, 'alias', alias))
        t.assert_type(peer.clock_delta, 'number')
        t.assert_almost_equals(peer.clock_delta, offset, 0.25, alias)
    end
end

function g.test_clock_delta()
    set_offset(g.slow, -4)
    set_offset(g.fast, 4)

    t.helpers.retrying({timeout = 15}, function()
        assert_offsets(g.observer, {observer = 0, slow = -4, fast = 4})
        assert_offsets(g.slow, {observer = 4, slow = 0, fast = 8})
        local warning = assert(clock_issue(g.observer))
        t.assert_equals(warning.level, 'warning')
        t.assert_str_contains(warning.message, '(slow)')
        t.assert_str_contains(warning.message, '(fast)')
    end)

    g.observer:exec(function()
        assert(require('cartridge.issues').set_limits({clock_delta_threshold_warning = 9}))
    end)
    t.assert_equals(clock_issue(g.observer), nil)
    g.observer:exec(function()
        assert(require('cartridge.issues').set_limits({clock_delta_threshold_warning = 5}))
    end)

    set_offset(g.slow, 0)
    set_offset(g.fast, 0)
    t.helpers.retrying({timeout = 15}, function()
        assert_offsets(g.observer, {observer = 0, slow = 0, fast = 0})
        t.assert_equals(clock_issue(g.observer), nil)
    end)
end
