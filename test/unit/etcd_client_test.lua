local t = require('luatest')
local etcd_client = require('cartridge.etcd-client')

local g = t.group()

function g.test_optional_etcd_client_rock()
    local cfg = {
        endpoints = {'http://127.0.0.1:2379'},
        prefix = '/cartridge',
        username = '',
        password = '',
        lock_delay = 1,
        request_timeout = 1,
    }

    local original_require = require
    local load_attempts = 0
    rawset(_G, 'require', function(name, ...)
        if name == 'etcd-client' then
            load_attempts = load_attempts + 1
            error('SDK rock unavailable')
        end
        return original_require(name, ...)
    end)

    local ok_v2, client_v2 = pcall(etcd_client.new, cfg, 'etcd2')
    local ok_v3, client_v3, err = pcall(etcd_client.new, cfg, 'etcd3')

    rawset(_G, 'require', original_require)

    t.assert(ok_v2, client_v2)
    t.assert_equals(client_v2.state_provider, 'etcd2')
    t.assert(ok_v3, client_v3)
    t.assert_equals(client_v3, nil)
    t.assert_equals(load_attempts, 1)
    t.assert_str_contains(err.err, 'etcd3 requires the etcd-client rock')
    t.assert_str_contains(err.err, 'SDK rock unavailable')
end
