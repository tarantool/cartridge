local t = require('luatest')
local digest = require('digest')
local fiber = require('fiber')
local native_swim = require('swim')
local socket = require('socket')
local uuid = require('uuid')

local swim = require('cartridge.swim')

local g = t.group()
local cookie = 'test-swim-cookie'

local function start_swim(broadcast)
    t.assert(swim.init({
        uri = '127.0.0.1:0',
        cookie = cookie,
        heartbeat_rate = 0.05,
        probe_timeout = 0.4,
        broadcast = broadcast,
    }))
end

local function start_peer(port, advertise_host)
    local endpoint = ('127.0.0.1:%d'):format(port)
    local advertise_uri = ('%s:%d'):format(advertise_host or '127.0.0.1', port)
    local id = uuid.frombin(digest.sha256(advertise_uri):sub(1, 16))
    local peer = assert(native_swim.new({
        uri = endpoint,
        uuid = id,
        heartbeat_rate = 0.05,
        ack_timeout = 0.4,
        gc_mode = 'off',
    }))
    g.peers[port] = peer
    assert(peer:set_codec({algo = 'aes256', key = digest.sha256(cookie)}))
    assert(peer:set_payload({
        uri = advertise_uri,
        generation = tonumber(peer:self():incarnation().generation),
    }))
    return peer, advertise_uri
end

g.before_each(function()
    g.peers = {}
    g.getaddrinfo = socket.getaddrinfo
end)

g.after_each(function()
    socket.getaddrinfo = g.getaddrinfo
    swim.quit()
    for _, peer in pairs(g.peers) do
        peer:delete()
    end
end)

function g.test_receives_native_broadcast()
    t.skip_if(jit.os ~= 'Linux', 'Requires Linux loopback broadcast routing')
    start_swim(true)
    local peer, peer_uri = start_peer(13381)
    local port = swim.info().uri:match(':(%d+)$')

    t.assert_equals(swim.get_member(peer_uri), nil)
    -- A directed loopback broadcast also exercises discovery in an
    -- isolated network namespace with no other interfaces.
    t.assert(peer:probe_member('127.255.255.255:' .. port))
    t.helpers.retrying({}, function()
        local member = assert(swim.get_member(peer_uri))
        t.assert_equals(member.status, 'alive')
    end)

    swim.quit()
    local listener = assert(socket('AF_INET', 'SOCK_DGRAM', 'udp'))
    local ok = listener:bind('0.0.0.0', tonumber(port))
    local err = listener:error()
    listener:close()
    t.assert(ok, err)
end

function g.test_failure_during_healthy_peer_traffic()
    start_swim()
    local stopped_peer, stopped_uri = start_peer(13381)
    local _, healthy_uri = start_peer(13382)
    t.helpers.retrying({}, function()
        t.assert(swim.probe(stopped_uri))
        t.assert(swim.probe(healthy_uri))
    end)

    swim.set_failover_timeout(0.5)
    t.assert_lt(swim.info().ack_timeout, swim.info().heartbeat_rate)
    stopped_peer:delete()
    g.peers[13381] = nil

    t.helpers.retrying({timeout = 2}, function()
        t.assert_equals(swim.get_member(stopped_uri).status, 'suspected')
    end)
    local suspected_at = fiber.clock()
    t.helpers.retrying({timeout = 2}, function()
        t.assert_equals(swim.get_member(stopped_uri).status, 'dead')
    end)
    t.assert_ge(fiber.clock() - suspected_at, 0.25)
    t.assert_equals(swim.get_member(healthy_uri).status, 'alive')
end

function g.test_configured_peer_recovers_after_dns_failure()
    local host = 'swim-peer.example.test'
    local _, peer_uri = start_peer(13381, host)
    local dns_available = false
    local attempts = 0
    socket.getaddrinfo = function(name, ...)
        if name == host then
            attempts = attempts + 1
            if not dns_available then
                return nil, 'temporary DNS failure'
            end
            name = '127.0.0.1'
        end
        return g.getaddrinfo(name, ...)
    end
    start_swim()
    swim.set_peers({peer_uri}, false)
    t.helpers.retrying({}, function()
        t.assert_gt(attempts, 0)
    end)
    t.assert_equals(swim.get_member(peer_uri), nil)

    dns_available = true
    t.helpers.retrying({}, function()
        t.assert_equals(swim.get_member(peer_uri).status, 'alive')
    end)
end

function g.test_excludes_members_outside_topology()
    start_swim()
    local _, retained_uri = start_peer(13381)
    local _, removed_uri = start_peer(13382)
    t.assert(swim.probe(retained_uri))
    t.assert(swim.probe(removed_uri))

    swim.set_peers({retained_uri}, true)
    t.assert_equals(swim.get_member(retained_uri).status, 'alive')
    t.assert_equals(swim.get_member(removed_uri), nil)

    local new_peer, new_uri = start_peer(13383)
    t.assert(swim.probe(new_uri))
    t.assert_equals(swim.get_member(new_uri).status, 'alive')

    new_peer:quit()
    g.peers[13383] = nil
    t.helpers.retrying({timeout = 2}, function()
        t.assert_equals(swim.get_member(new_uri), nil)
    end)
end

function g.test_clock_delta_accounts_for_reply_delay()
    start_swim()
    local peer, peer_uri = start_peer(13381)
    local observer_id = swim.info().uuid
    peer:on_member_event(function(member, event)
        if not event:is_new_payload() or member:uuid():str() ~= observer_id then
            return
        end
        local payload = member:payload()
        local probe = payload and payload.clock_probe
        if probe == nil then
            return
        end

        local time = tonumber(fiber.time64())
        fiber.sleep(0.35)
        local reply = table.copy(peer:self():payload())
        reply.clock_reply = {target = observer_id, token = probe.token, time = time}
        assert(peer:set_payload(reply))
        assert(peer:probe_member(member:uri()))
    end)

    t.assert(swim.probe(peer_uri))
    t.helpers.retrying({}, function()
        local member = assert(swim.get_member(peer_uri))
        t.assert_type(member.clock_delta, 'number')
        t.assert_lt(member.clock_delta, -100000)
        t.assert_le(member.clock_delta - member.clock_uncertainty, 0)
        t.assert_ge(member.clock_delta + member.clock_uncertainty, 0)
    end)
end

function g.test_fresh_probe_of_known_peer()
    start_swim()
    local peer, peer_uri = start_peer(13381)
    t.helpers.retrying({}, function()
        t.assert(swim.probe(peer_uri))
    end)
    t.assert(swim.probe(peer_uri))

    peer:delete()
    g.peers[13381] = nil
    t.assert_equals(swim.get_member(peer_uri).status, 'alive')
    local ok, err = swim.probe(peer_uri)
    t.assert_equals(ok, nil)
    t.assert_equals(err, 'no response')
end

function g.test_lost_temporary_probe_is_reclaimed()
    start_swim()
    local instance = require('cartridge.vars').new('cartridge.swim').instance
    local id = uuid.new()
    local verifier = assert(native_swim.new({uri = '127.0.0.1:0', uuid = id}))
    local endpoint = verifier:self():uri()
    g.peers[endpoint] = verifier
    assert(verifier:set_codec({algo = 'aes256', key = digest.sha256(cookie)}))
    assert(verifier:probe_member(instance:self():uri()))

    t.helpers.retrying({}, function()
        local member = assert(instance:member_by_uuid(id))
        t.assert_equals(member:status(), 'alive')
    end)
    verifier:delete()
    g.peers[endpoint] = nil

    t.helpers.retrying({timeout = 2}, function()
        t.assert_equals(instance:member_by_uuid(id), nil)
    end)
end
