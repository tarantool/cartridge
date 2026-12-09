local t = require('luatest')
local httpc = require('http.client')
local etcd_client = require('cartridge.etcd-client')

local g = t.group()
local URI = 'http://127.0.0.1:2379'
local CFG = {
    endpoints = {URI},
    prefix = '/cartridge',
    username = '',
    password = '',
    lock_delay = 1,
    request_timeout = 1,
}

g.before_each(function(g)
    g.original_require = require
    g.original_get = httpc.get
    g.load_attempts = 0
end)

g.after_each(function(g)
    rawset(_G, 'require', g.original_require)
    rawset(httpc, 'get', g.original_get)
end)

local function disable_rock(g)
    rawset(_G, 'require', function(name, ...)
        if name == 'etcd-client' then
            g.load_attempts = g.load_attempts + 1
            error('SDK rock unavailable')
        end
        return g.original_require(name, ...)
    end)
end

function g.test_optional_etcd_client_rock(g)
    disable_rock(g)
    local client_v2 = assert(etcd_client.new(CFG, 'etcd2'))
    local client_v3, err = etcd_client.new(CFG, 'etcd3')

    t.assert_equals(client_v2.state_provider, 'etcd2')
    t.assert_equals(client_v3, nil)
    t.assert_equals(g.load_attempts, 1)
    t.assert_str_contains(err.err, 'etcd3 requires the etcd-client rock')
    t.assert_str_contains(err.err, 'SDK rock unavailable')
end

function g.test_detect_etcd2(g)
    disable_rock(g)
    local unreachable = 'http://127.0.0.1:12379'
    local cfg = table.copy(CFG)
    cfg.endpoints = {unreachable, URI .. '/'}
    rawset(httpc, 'get', function(url, opts)
        t.assert_equals(opts.timeout, CFG.request_timeout)
        if url == unreachable .. '/version' then
            return {status = 595, reason = 'Connection refused'}
        end
        t.assert_equals(url, URI .. '/version')
        return {status = 200, body = 'etcd 2.0.12'}
    end)

    t.assert_equals(assert(etcd_client.new(cfg)).state_provider, 'etcd2')
    t.assert_equals(g.load_attempts, 0)
end
