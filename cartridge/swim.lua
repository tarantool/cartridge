local digest = require('digest')
local errno = require('errno')
local fiber = require('fiber')
local log = require('log')
local socket = require('socket')
local swim = require('swim')
local uri = require('uri')
local uuid = require('uuid')

local vars = require('cartridge.vars').new('cartridge.swim')
vars:new('instance')
vars:new('notification', fiber.cond())
vars:new('retained_members')
vars:new('probe_timeout')
vars:new('codec_key')
vars:new('failover_timeout', 0)
vars:new('suspected_since', {})
vars:new('broadcast_socket')
vars:new('broadcast_fiber')
vars:new('peers', {})
vars:new('discovery_notification', fiber.cond())
vars:new('discovery_fiber')
vars:new('clock_fiber')
vars:new('clock_probe')
vars:new('clock_samples', {})
vars:new('answered_clock_probes', {})
vars:new('payload_revisions', {})

local DISCOVERY_RETRY_INTERVAL = 1
local CLOCK_PROBE_INTERVAL = 1
local CLOCK_STEP_TOLERANCE_US = 10000

local function member_uuid(advertise_uri)
    -- Configured peers can be seeded by URI before they start. Keeping the
    -- ID stable across restarts lets SWIM replace an older incarnation.
    return uuid.frombin(digest.sha256(advertise_uri):sub(1, 16))
end

local function load_payload(member)
    local payload = member:payload()
    if type(payload) ~= 'table' or type(payload.uri) ~= 'string'
    or payload.generation ~= tonumber(member:incarnation().generation) then
        -- An ACK from a restarted peer can arrive before its new payload.
        return nil
    end
    return payload
end

local function clock_delta(member, payload)
    if member == vars.instance:self() then
        return 0, 0
    end
    local sample = vars.clock_samples[member:uuid():str()]
    if sample == nil or sample.generation ~= payload.generation then
        return nil
    end
    local now = fiber.clock()
    if now >= sample.expires_at then
        return nil
    end
    local adjustment = tonumber(fiber.time64()) - sample.wall_time - (now - sample.observed_at) * 1e6
    if math.abs(adjustment) <= CLOCK_STEP_TOLERANCE_US then
        return sample.delta - adjustment, sample.uncertainty
    end
end

local function load_member(member)
    if member == nil then
        return nil
    end
    local payload = load_payload(member)
    if payload == nil then
        return nil
    end
    local status = member:status()
    if status == 'dead' and vars.failover_timeout > 0 then
        local since = vars.suspected_since[member:uuid():str()]
        if since == nil or fiber.clock() - since < vars.failover_timeout then
            status = 'suspected'
        end
    end
    local ret = {uri = payload.uri, status = status, payload = payload}
    if status == 'alive' then
        ret.clock_delta, ret.clock_uncertainty = clock_delta(member, payload)
    end
    return ret
end

local function is_reachable(member)
    return member ~= nil and (member.status == 'alive' or member.status == 'suspected')
end

local function self()
    local instance = vars.instance
    return instance and load_member(instance:self())
end

local function get_member(advertise_uri)
    local instance = vars.instance
    return instance and load_member(instance:member_by_uuid(member_uuid(advertise_uri)))
end

local function members()
    local ret = {}
    local instance = vars.instance
    if instance == nil then
        return ret
    end
    for _, member in instance:pairs() do
        local peer = load_member(member)
        if peer ~= nil then
            ret[peer.uri] = peer
        end
    end
    return ret
end

local function resolve_ipv4(advertise_uri, timeout)
    local endpoint = uri.parse(advertise_uri)
    if endpoint == nil or endpoint.host == nil or endpoint.service == nil then
        return nil, 'expected a host and port'
    end
    local addresses, err = socket.getaddrinfo(endpoint.host, endpoint.service, timeout, {
        family = 'AF_INET',
        type = 'SOCK_DGRAM',
    })
    if addresses == nil or #addresses == 0 then
        return nil, ('could not resolve IPv4 address for %s: %s'):format(advertise_uri, err or 'no address')
    end
    local addr = addresses[1]
    return ('%s:%s'):format(addr.host, addr.port)
end

local function set_codec(instance, key)
    return instance:set_codec({algo = 'aes256', key = key})
end

local function publish_payload(instance, payload, clock_only)
    payload.generation = tonumber(instance:self():incarnation().generation)
    if not clock_only then
        payload.cartridge_revision = (payload.cartridge_revision or 0) + 1
    end
    return instance:set_payload(payload)
end

local function set_payload(changes, clock_only)
    local instance = vars.instance
    local payload = table.copy(instance:self():payload())
    for key, value in pairs(changes) do
        if value == box.NULL then
            payload[key] = nil
        else
            payload[key] = value
        end
    end
    local ok, err = publish_payload(instance, payload, clock_only)
    if not ok then
        log.error('Failed to publish SWIM payload: %s', err)
    end
    return ok, err
end

local function remove_peer(instance, id)
    local ok, err = instance:remove_member(id)
    if not ok then
        log.warn('Failed to remove a SWIM member: %s', err)
    end
end

local function remove_expired_peer(instance, member)
    local status = member:status()
    if status == 'alive' then
        return
    end
    local id = member:uuid()
    local retained_members = vars.retained_members
    -- A temporary probe joins without an advertised payload. Its departure
    -- packet may get lost, so reclaim the native entry even with GC disabled.
    if (retained_members ~= nil and not retained_members[id:str()])
    or ((status == 'dead' or status == 'left') and member:payload() == nil) then
        remove_peer(instance, id)
    end
end

local function record_clock_reply(id, generation, reply)
    local probe = vars.clock_probe
    if probe == nil or probe.target ~= id or probe.generation ~= generation or reply.token ~= probe.token then
        return
    end
    vars.clock_probe = nil
    local remote_time = tonumber(reply.time)
    local now = fiber.clock()
    local wall_time = tonumber(fiber.time64())
    local elapsed = (now - probe.sent_at) * 1e6
    local wall_elapsed = wall_time - probe.wall_time
    local clock_step = math.abs(wall_elapsed - elapsed)
    if not (remote_time and remote_time > 0 and remote_time < math.huge)
    or now - probe.sent_at > CLOCK_PROBE_INTERVAL
    or wall_elapsed < 0 or clock_step > CLOCK_STEP_TOLERANCE_US then
        return
    end

    -- The peer read its clock after receiving the probe and before the reply
    -- arrived. Half the round-trip time bounds the error of the midpoint
    -- estimate, including delays while disseminating the payload.
    vars.clock_samples[id] = {
        delta = remote_time - (probe.wall_time + wall_time) / 2,
        uncertainty = wall_elapsed / 2 + clock_step,
        generation = generation,
        observed_at = now,
        wall_time = wall_time,
        expires_at = now + probe.ttl,
    }
end

local function observe_clock_payload(instance, member, id, payload)
    local self_id = instance:self():uuid():str()
    local reply = payload.clock_reply
    if type(reply) == 'table' and reply.target == self_id then
        record_clock_reply(id, payload.generation, reply)
    end

    local probe = payload.clock_probe
    if type(probe) == 'table' and probe.target == self_id
    and type(probe.token) == 'string' and #probe.token == 36
    and vars.answered_clock_probes[id] ~= probe.token then
        local ok = set_payload({clock_reply = {
            target = id,
            token = probe.token,
            time = tonumber(fiber.time64()),
        }}, true)
        if ok then
            vars.answered_clock_probes[id] = probe.token
            instance:probe_member(member:uri())
        end
    end
end

local function on_member_event(instance, member, event)
    if vars.instance ~= instance then
        return
    end
    local id = member:uuid():str()
    local status = member:status()
    local dropped = event:is_drop()
    if not dropped and (status == 'suspected' or status == 'dead') then
        vars.suspected_since[id] = vars.suspected_since[id] or fiber.clock()
    else
        vars.suspected_since[id] = nil
    end
    if dropped or status ~= 'alive' or event:is_new_generation() then
        vars.clock_samples[id] = nil
        vars.answered_clock_probes[id] = nil
    end

    local previous_revision = vars.payload_revisions[id]
    local revision
    if not dropped then
        local self_member = instance:self()
        -- SWIM can restore a higher generation learned from other peers.
        if event:is_new_generation() and member == self_member then
            local ok, err = publish_payload(instance, table.copy(member:payload()))
            if not ok then
                log.error('Failed to publish SWIM generation: %s', err)
            end
        end
        local payload = load_payload(member)
        if payload ~= nil then
            revision = payload.cartridge_revision
            if status == 'alive' and event:is_new_payload() and member ~= self_member then
                observe_clock_payload(instance, member, id, payload)
            end
        end
        remove_expired_peer(instance, member)
    end
    vars.payload_revisions[id] = revision

    -- Timing-only payload updates do not change the view used by failover.
    if revision ~= nil and revision == previous_revision and event:is_new_payload()
    and not event:is_new_generation() and not event:is_new_status() and not event:is_new_uri() then
        return
    end
    vars.notification:broadcast()
end

local function start_broadcast_receiver(instance)
    local endpoint = uri.parse(instance:self():uri())
    local host, port = endpoint.host, tonumber(endpoint.service)
    local listener = socket('AF_INET', 'SOCK_DGRAM', 'udp')
    if listener == nil then
        log.warn('Failed to create a SWIM broadcast socket: %s', errno.strerror())
        return
    end
    if not listener:setsockopt('SOL_SOCKET', 'SO_REUSEADDR', 1)
    or not listener:bind('0.0.0.0', port) then
        log.warn('Failed to listen for SWIM broadcast on UDP port %d: %s', port, listener:error())
        listener:close()
        return
    end

    vars.broadcast_socket = listener
    vars.broadcast_fiber = fiber.new(function()
        -- Relay broadcasts unchanged so SWIM can authenticate them and
        -- reply to the sender recorded in the packet.
        while vars.instance == instance and listener:readable() do
            local packet, sender = listener:recvfrom(65535)
            if packet ~= nil and (sender.host ~= host or sender.port ~= port) then
                listener:sendto(host, port, packet)
            end
        end
    end)
    vars.broadcast_fiber:name('cartridge.swim.broadcast')
end

local function detach_instance()
    local instance = vars.instance
    vars.instance = nil
    if vars.broadcast_fiber ~= nil then
        vars.broadcast_fiber:cancel()
        vars.broadcast_fiber = nil
        vars.broadcast_socket:close()
        vars.broadcast_socket = nil
    end
    if vars.discovery_fiber ~= nil then
        vars.discovery_fiber:cancel()
        vars.discovery_fiber = nil
    end
    if vars.clock_fiber ~= nil then
        vars.clock_fiber:cancel()
        vars.clock_fiber = nil
    end
    vars.clock_probe = nil
    vars.clock_samples = {}
    vars.answered_clock_probes = {}
    vars.payload_revisions = {}
    return instance
end

local function discover_peers(instance)
    while vars.instance == instance do
        for advertise_uri in pairs(vars.peers) do
            local member = instance:member_by_uuid(member_uuid(advertise_uri))
            if member == nil or member:status() ~= 'alive' then
                local endpoint = resolve_ipv4(advertise_uri, vars.probe_timeout)
                fiber.testcancel()
                if endpoint ~= nil and vars.instance == instance
                and vars.peers[advertise_uri]
                and endpoint ~= instance:self():uri() then
                    instance:probe_member(endpoint)
                end
            end
        end
        vars.discovery_notification:wait(DISCOVERY_RETRY_INTERVAL)
    end
end

local function next_clock_peer(instance, cursor)
    local self_member = instance:self()
    local first, first_id, next_peer, next_id
    local count = 0
    for _, member in instance:pairs() do
        if member ~= self_member and member:status() == 'alive' and load_payload(member) ~= nil then
            local id = member:uuid():str()
            count = count + 1
            if first_id == nil or id < first_id then
                first, first_id = member, id
            end
            if id > cursor and (next_id == nil or id < next_id) then
                next_peer, next_id = member, id
            end
        end
    end
    return next_peer or first, next_id or first_id, count
end

local function measure_clocks(instance)
    local cursor = instance:self():uuid():str()
    while vars.instance == instance do
        vars.clock_probe = nil
        local member, id, count = next_clock_peer(instance, cursor)
        if member ~= nil then
            cursor = id
            local token = uuid.str()
            vars.clock_probe = {
                target = id,
                token = token,
                generation = tonumber(member:incarnation().generation),
                sent_at = fiber.clock(),
                wall_time = tonumber(fiber.time64()),
                ttl = math.max(10, count * CLOCK_PROBE_INTERVAL * 3),
            }
            if set_payload({clock_probe = {target = id, token = token}}, true) then
                instance:probe_member(member:uri())
            else
                vars.clock_probe = nil
            end
        end
        fiber.sleep(CLOCK_PROBE_INTERVAL)
    end
end

local function init(opts)
    local heartbeat_rate = opts.heartbeat_rate or 1
    local ack_timeout = opts.ack_timeout or math.min(0.2, heartbeat_rate / 2)
    local probe_timeout = opts.probe_timeout or 2
    for name, value in pairs({
        swim_heartbeat_rate = heartbeat_rate,
        swim_ack_timeout = ack_timeout,
        swim_probe_timeout = probe_timeout,
    }) do
        if not (value > 0 and value < math.huge) then
            return nil, name .. ' must be positive and finite'
        end
    end
    -- In Tarantool 2.11 every new ping can restart the ACK timer.
    if ack_timeout >= heartbeat_rate then
        return nil, 'swim_ack_timeout must be less than swim_heartbeat_rate'
    end
    if opts.alias ~= nil and #opts.alias > 256 then
        return nil, 'alias must be at most 256 bytes'
    end

    local endpoint, err = resolve_ipv4(opts.uri, probe_timeout)
    if endpoint == nil then
        return nil, err
    end
    local previous = detach_instance()
    if previous ~= nil then
        previous:delete()
    end
    vars.retained_members = nil
    vars.suspected_since = {}
    vars.failover_timeout = 0
    vars.peers = {}

    local id = member_uuid(opts.uri)
    local instance, err = swim.new({
        uri = endpoint,
        uuid = id,
        heartbeat_rate = heartbeat_rate,
        ack_timeout = ack_timeout,
        gc_mode = 'off',
    })
    if instance == nil then
        return nil, err
    end

    local advertise_uri = opts.uri
    if uri.parse(advertise_uri).service == '0' then
        local port = uri.parse(instance:self():uri()).service
        advertise_uri = advertise_uri:gsub(':0$', ':' .. port)
        local ok, err = instance:cfg({uuid = member_uuid(advertise_uri)})
        if not ok then
            instance:delete()
            return nil, err
        end
        assert(instance:remove_member(id))
    end

    local key = digest.sha256(opts.cookie)
    local ok, err = set_codec(instance, key)
    if ok then
        ok, err = publish_payload(instance, {uri = advertise_uri, alias = opts.alias})
    end
    if not ok then
        instance:delete()
        return nil, err
    end

    vars.instance = instance
    vars.codec_key = key
    vars.probe_timeout = probe_timeout
    instance:on_member_event(function(member, event)
        on_member_event(instance, member, event)
    end)
    vars.discovery_fiber = fiber.new(discover_peers, instance)
    vars.discovery_fiber:name('cartridge.swim.discovery')
    vars.clock_fiber = fiber.new(measure_clocks, instance)
    vars.clock_fiber:name('cartridge.swim.clock')
    if opts.broadcast then
        start_broadcast_receiver(instance)
    end
    return advertise_uri
end

local function set_cookie(cookie)
    local key = digest.sha256(cookie)
    local ok, err = set_codec(vars.instance, key)
    if ok then
        vars.codec_key = key
    end
    return ok, err
end

local function set_failover_timeout(timeout)
    vars.failover_timeout = timeout
    vars.notification:broadcast()
end

local function wait_for_change(observed_at, timeout)
    local now = fiber.clock()
    local delay = timeout or math.huge
    for _, since in pairs(vars.suspected_since) do
        local deadline = since + vars.failover_timeout
        if deadline > observed_at then
            delay = math.min(delay, deadline - now)
        end
    end
    vars.notification:wait(math.max(0, delay))
end

local function set_peers(uris, exclude_expelled)
    local peers = {}
    for _, advertise_uri in ipairs(uris) do
        peers[advertise_uri] = true
    end
    vars.peers = peers
    vars.discovery_notification:broadcast()
    if not exclude_expelled or next(peers) == nil then
        vars.retained_members = nil
        return
    end

    local instance = vars.instance
    local retained_members = {[instance:self():uuid():str()] = true}
    for _, advertise_uri in ipairs(uris) do
        retained_members[member_uuid(advertise_uri):str()] = true
    end
    vars.retained_members = retained_members

    local outsiders = {}
    for _, member in instance:pairs() do
        local id = member:uuid()
        if not retained_members[id:str()] then
            table.insert(outsiders, id)
        end
    end
    for _, id in ipairs(outsiders) do
        remove_peer(instance, id)
    end
end

local function has_member_at(instance, endpoint, require_payload)
    local found = false
    for _, member in instance:pairs() do
        if member:uri() == endpoint and member:status() == 'alive'
        and (not require_payload or load_member(member) ~= nil) then
            found = true
        end
    end
    return found
end

local function wait_for_probe(instance, endpoint, notification, deadline, owner)
    local ok, err = instance:probe_member(endpoint)
    if not ok then
        return nil, err
    end
    while vars.instance == owner do
        if has_member_at(instance, endpoint, instance == owner) then
            return true
        end
        local remaining = deadline - fiber.clock()
        if remaining <= 0 then
            break
        end
        notification:wait(remaining)
    end
    return nil, 'no response'
end

local function probe(advertise_uri)
    local instance = vars.instance
    if instance == nil then
        return nil, 'SWIM is not configured'
    end
    local deadline = fiber.clock() + vars.probe_timeout
    local endpoint, err = resolve_ipv4(advertise_uri, vars.probe_timeout)
    if endpoint == nil then
        return nil, err
    end
    if vars.instance ~= instance then
        return nil, 'SWIM instance changed'
    end
    local local_uri = instance:self():uri()
    if endpoint == local_uri then
        return true
    end
    if not has_member_at(instance, endpoint, true) then
        return wait_for_probe(instance, endpoint, vars.notification, deadline, instance)
    end

    -- An ACK from a known alive peer does not generate a native event.
    -- An empty member table can observe the fresh reply without dropping
    -- the peer from the cluster's member table.
    local verifier, err = swim.new({uri = uri.parse(local_uri).host .. ':0', uuid = uuid.new()})
    if verifier == nil then
        return nil, err
    end
    local ok, err = set_codec(verifier, vars.codec_key)
    if not ok then
        verifier:delete()
        return nil, err
    end
    local notification = fiber.cond()
    verifier:on_member_event(function() notification:broadcast() end)
    local ok, result, err = pcall(wait_for_probe, verifier, endpoint, notification, deadline, instance)
    verifier:quit()
    if not ok then
        error(result, 0)
    end
    return result, err
end

local function broadcast(port)
    local instance = vars.instance
    local ok, err = instance:broadcast(port)
    if not ok then
        log.warn('Failed to send SWIM broadcast on UDP port %d: %s', port, err)
    end

    -- Discover instances on this host even on interfaces without broadcast.
    local host = uri.parse(instance:self():uri()).host
    instance:probe_member(('%s:%d'):format(host, port))
end

local function quit()
    local instance = detach_instance()
    if instance ~= nil then
        vars.codec_key = nil
        local member = instance:self()
        instance:quit()
        vars.notification:broadcast()

        -- quit() schedules the departure packets. Keep the event loop running
        -- until SWIM releases the socket or the shutdown wait expires.
        local deadline = fiber.clock() + 1
        while not member:is_dropped() and fiber.clock() < deadline do
            fiber.sleep(0.01)
        end
    end
end

local function info()
    local instance = vars.instance
    local member = instance:self()
    local incarnation = member:incarnation()
    return {
        uuid = member:uuid():str(),
        uri = member:uri(),
        status = member:status(),
        generation = tonumber(incarnation.generation),
        version = tonumber(incarnation.version),
        heartbeat_rate = instance.cfg.heartbeat_rate,
        ack_timeout = instance.cfg.ack_timeout,
    }
end

return {
    broadcast = broadcast,
    get_member = get_member,
    info = info,
    init = init,
    is_reachable = is_reachable,
    members = members,
    notification = function() return vars.notification end,
    probe = probe,
    quit = quit,
    self = self,
    set_cookie = set_cookie,
    set_failover_timeout = set_failover_timeout,
    set_payload = set_payload,
    set_peers = set_peers,
    wait_for_change = wait_for_change,
}
