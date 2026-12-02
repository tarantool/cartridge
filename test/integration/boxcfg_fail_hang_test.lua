local t = require('luatest')
local h = require('test.helper')
local g = t.group('integration.boxcfg_fail_hang')

local fio = require('fio')

g.before_each(function()
    g.datadir = fio.tempdir()
    g.cluster = h.Cluster:new({
        datadir = g.datadir,
        server_command = h.entrypoint('srv_basic'),
        cookie = h.random_cookie(),
        replicasets = {{
            roles = {},
            servers = {{ alias = 'master' }},
        }},
    })

    g.cluster:start()
    g.master = g.cluster:server('master')
    g.cluster:wait_until_healthy(g.master)
end)

g.after_each(function()
    if g.cluster then
        g.cluster:stop()
    end
    if g.datadir then
        fio.rmtree(g.datadir)
    end
end)

function g.test_box_cfg_error_should_set_booterror_not_hang()
    -- Create snapshot so restart goes through RecoveringSnapshot.
    g.master.net_box:eval([[ box.snapshot() ]])

    g.cluster:stop()

    -- Invalid box option.
    g.master.args = {'--memtx-memory', '-1'}

    local ok, err = pcall(function()
        g.cluster:start()
    end)
    t.assert_not(ok)

    local timed_out = tostring(err):lower():find('timed out', 1, true) ~= nil
        or tostring(err):lower():find('timeout', 1, true) ~= nil

    -- Ensure we don't leave a hanging process behind.
    local alive = g.master.process and g.master.process:is_alive() or false
    if alive then
        pcall(function() g.master.process:kill('SIGKILL') end)
    end

    if timed_out and alive then
        error(
            'Boot hang: box.cfg failed during boot, process is alive, ' ..
            'but net.box never became available.',
            0
        )
    end

    t.assert(tostring(err):find('BootError', 1, true))
end

return g
