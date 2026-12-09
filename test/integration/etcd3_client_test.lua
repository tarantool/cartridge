local t = require('luatest')
local fiber = require('fiber')
local fio = require('fio')
local json = require('json')

local etcd3_client = require('cartridge.etcd3-client')
local helpers = require('test.helper')

local g = t.group('etcd3_client')
local URI = 'http://127.0.0.1:14081'
local PREFIX = '/cartridge-etcd3'

local function new_client(g, lock_delay)
    local client = assert(etcd3_client.new({
        prefix = PREFIX,
        lock_delay = lock_delay or 10,
        endpoints = {URI},
        username = '',
        password = '',
        request_timeout = 1,
    }))
    table.insert(g.clients, client)
    return client
end

g.before_each(function(g)
    local path = os.getenv('ETCD3_PATH')
    t.skip_if(path == nil, 'etcd3 binary missing')
    local driver = require('etcd-client')

    g.clients = {}
    g.datadir = fio.tempdir('/tmp')
    g.etcd = helpers.Etcd:new({
        workdir = g.datadir,
        etcd_path = path,
        api_version = 3,
        client_url = URI,
        peer_url = 'http://127.0.0.1:17081',
    })
    g.etcd:start()
    g.raw_client = driver.new({
        endpoints = {URI},
        http_client = {request = {timeout = 1}},
    })
end)

g.after_each(function(g)
    for _, client in ipairs(g.clients or {}) do
        client:drop_session()
    end
    if g.raw_client ~= nil then
        g.raw_client:close(0)
    end
    if g.etcd ~= nil then
        g.etcd:stop()
        fio.rmtree(g.datadir)
    end
    g.clients, g.raw_client, g.etcd, g.datadir = nil, nil, nil, nil
end)

function g.test_lock(g)
    local client = new_client(g)
    local session = assert(client:get_session())
    local contender = assert(new_client(g):get_session())
    local first = {uuid = 'first', uri = 'localhost:3301'}
    local second = {uuid = 'second', uri = 'localhost:3302'}
    t.assert_equals(client:get_session(), session)
    t.assert_equals(session:get_coordinator(), nil)
    t.assert(session:acquire_lock(first))
    t.assert(session:is_locked())
    t.assert_not(contender:acquire_lock(second))
    t.assert_equals(contender:get_coordinator(), first)
    t.assert(session:acquire_lock(first))

    g.raw_client:deleterange(PREFIX .. '/lock')
    t.assert(contender:acquire_lock(second))
    local ok, err = session:set_leaders({{'rs', 'old'}})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'The lock was stolen')
    t.assert_not(session:is_alive())
    t.assert_not(session:is_locked())
    t.assert_equals(contender:get_coordinator(), second)

    t.assert_not_equals(client:get_session(), session)
    contender:drop()
    t.assert_equals(client:get_session():get_coordinator(), nil)
    client:drop_session()
    t.assert_equals(client.session, nil)
end

function g.test_expired_lease(g)
    local session = assert(new_client(g, 1):get_session())
    local owner = {uuid = 'first', uri = 'localhost:3301'}
    t.assert(session:acquire_lock(owner))
    t.helpers.retrying({timeout = 10}, function()
        t.assert_equals(g.raw_client:range(PREFIX .. '/lock').kvs, {})
    end)
    local ok, err = session:acquire_lock(owner)
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'The lock was stolen')
    t.assert_not(session:is_alive())

    local new_session = assert(new_client(g):get_session())
    t.assert(new_session:acquire_lock(owner))
end

function g.test_leader_cas(g)
    local session = assert(new_client(g):get_session())
    t.assert(session:acquire_lock({uuid = 'first', uri = 'localhost:3301'}))
    t.assert(session:set_leaders({{'a', 'one'}, {'b', 'two'}}))
    t.assert(session:set_vclockkeeper('b', 'two', {[1] = 10}))
    t.assert(session:delete_replicasets({'b'}))
    t.assert_equals(session:get_leaders(), {a = 'one'})
    t.assert_equals(session:get_vclockkeeper('b'), nil)

    g.raw_client:put(PREFIX .. '/leaders', json.encode({a = 'another'}))
    local ok, err = session:set_leaders({{'a', 'old'}})
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Leaders changed between calls')
    t.assert_equals(new_client(g):get_session():get_leaders(), {a = 'another'})
end

function g.test_vclockkeeper_cas(g)
    local first = assert(new_client(g):get_session())
    local second = assert(new_client(g):get_session())
    local absent, err, rev = first:get_vclockkeeper('rs')
    t.assert_equals(absent, nil)
    t.assert_equals(err, nil)
    t.assert(second:set_vclockkeeper('rs', 'two', {[1] = 10}))
    local ok, err = first:set_vclockkeeper('rs', 'one', {[1] = 11}, false, rev)
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Vclockkeeper changed between calls')
    t.assert(first:set_vclockkeeper('rs', 'one', {[1] = 11}, true, rev))
    t.assert_equals(first:get_vclockkeeper('rs'), {
        replicaset_uuid = 'rs',
        instance_uuid = 'two',
        vclock = {[1] = 10},
    })
end

function g.test_longpoll(g)
    local client = new_client(g)
    t.assert_equals(client:longpoll(0), {})
    local key = PREFIX .. '/leaders'
    g.raw_client:put(key, json.encode({a = 'one'}))
    t.assert_equals(client:longpoll(1), {a = 'one'})
    t.assert_equals(client:longpoll(0.01), {})

    local reconnecting = new_client(g)
    t.assert_equals(reconnecting:longpoll(0), {a = 'one'})
    g.raw_client:put(key, json.encode({a = 'two'}))
    local response = g.raw_client:put(key, json.encode({a = 'three'}))
    g.raw_client:compact(response.header.revision)
    t.assert_equals(reconnecting:longpoll(1), {a = 'three'})

    fiber.create(function()
        g.raw_client:put(key, json.encode({a = 'four'}))
    end)
    t.assert_equals(reconnecting:longpoll(1), {a = 'four'})
end

function g.test_identification(g)
    local client = new_client(g)
    local other = new_client(g)
    t.assert(client:set_identification_string('first'))
    t.assert(other:set_identification_string('first'))
    local ok, err = other:set_identification_string('second')
    t.assert_equals(ok, nil)
    t.assert_str_contains(err.err, 'already used by another Cartridge cluster')
    t.assert(other:set_identification_string('second', 'first'))
    local ok, err = client:set_identification_string('third', 'first')
    t.assert_equals(ok, nil)
    t.assert_equals(err.err, 'Identification string changed between calls')
end

function g.test_quorum(g)
    local client = new_client(g)
    local session = assert(client:get_session())
    local owner = {uuid = 'first', uri = 'localhost:3301'}
    t.assert(session:acquire_lock(owner))
    t.assert(client:check_quorum())
    g.etcd:stop()

    local ok, err = client:check_quorum()
    t.assert_equals(ok, false)
    t.assert_type(err.err, 'string')

    local ok, err = session:acquire_lock(owner)
    t.assert_equals(ok, nil)
    t.assert_type(err.err, 'string')
    t.assert_not(session:is_alive())
end
