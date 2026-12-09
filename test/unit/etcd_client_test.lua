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
    g.original_request = httpc.request
    g.load_attempts = 0
end)

g.after_each(function(g)
    rawset(_G, 'require', g.original_require)
    rawset(httpc, 'get', g.original_get)
    rawset(httpc, 'request', g.original_request)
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

function g.test_fallback_to_etcd2(g)
    disable_rock(g)
    rawset(httpc, 'get', function(url)
        if url == URI .. '/version' then
            return {status = 200, body = '{"etcdserver":"3.5.0"}'}
        end
        t.assert_equals(url, URI .. '/v2/members')
        return {
            status = 200,
            headers = {['x-etcd-cluster-id'] = 'test'},
            body = '{"members":[{"clientURLs":["' .. URI .. '"]}]}',
        }
    end)
    rawset(httpc, 'request', function(method, url)
        t.assert_equals(method, 'GET')
        t.assert_equals(url, URI .. '/v2/keys/cartridge/lock?quorum=true')
        return {
            status = 404,
            headers = {['x-etcd-cluster-id'] = 'test'},
            body = '{"errorCode":100,"message":"Key not found","cause":"/cartridge/lock"}',
        }
    end)

    t.assert_equals(assert(etcd_client.new(CFG)).state_provider, 'etcd2')
    t.assert_equals(g.load_attempts, 1)
end

function g.test_missing_rock_and_no_v2_api(g)
    disable_rock(g)
    rawset(httpc, 'get', function(url)
        if url == URI .. '/version' then
            return {status = 200, body = '{"etcdserver":"3.7.4"}'}
        end
        t.assert_equals(url, URI .. '/v2/members')
        return {status = 404, body = '404 page not found'}
    end)

    local client, err = etcd_client.new(CFG)
    t.assert_equals(client, nil)
    t.assert_str_contains(err.err, 'SDK rock unavailable')
    t.assert_str_contains(err.err, 'etcd2 API check failed')
end
