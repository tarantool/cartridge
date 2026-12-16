--- Verify that a cluster with static leaders can resume stateful failover.
-- @module cartridge.failover.rolling_upgrade
-- @local

local checks = require('checks')
local errors = require('errors')

local etcd2_client = require('cartridge.etcd2-client')
local pool = require('cartridge.pool')
local stateboard_client = require('cartridge.stateboard-client')
local topology = require('cartridge.topology')

local RollingUpgradeError = errors.new_class('RollingUpgradeError')

local function check_instances(topology_cfg, leaders)
    local uri_list, expected_by_uri = {}, {}
    local refined_uris = topology.refine_servers_uri(topology_cfg)
    for instance_uuid, server in pairs(topology_cfg.servers) do
        if not topology.disabled(instance_uuid, server) then
            local uri = refined_uris[instance_uuid]
            local leader = leaders[server.replicaset_uuid]
            local replicaset = topology_cfg.replicasets[server.replicaset_uuid]
            table.insert(uri_list, uri)
            expected_by_uri[uri] = {
                instance_uuid = instance_uuid,
                leader = leader,
                read_only = not replicaset.all_rw and instance_uuid ~= leader,
            }
        end
    end

    local status_by_uri, err = pool.map_call('_G.__cartridge_failover_rolling_upgrade_status', nil, {
        uri_list = uri_list,
    })
    if err ~= nil then
        return nil, RollingUpgradeError:new('Verify that all enabled instances were upgraded: %s', err)
    end

    for uri, expected in pairs(expected_by_uri) do
        local actual = status_by_uri[uri]
        if actual == nil or actual.instance_uuid ~= expected.instance_uuid
        or actual.leader ~= expected.leader or actual.read_only ~= expected.read_only then
            return nil, RollingUpgradeError:new('Instance %s has not applied the expected static leadership', uri)
        end
    end
    return true
end

local function check_provider_appointments(session, provider, leaders)
    local coordinator, err = session:get_coordinator()
    if err ~= nil then
        return nil, err
    elseif coordinator ~= nil then
        return nil, RollingUpgradeError:new('Wait for the previous failover coordinator to stop')
    end

    local appointments = {}
    if provider == 'etcd2' then
        appointments, err = session:get_leaders({allow_legacy = true})
        if appointments == nil then
            return nil, err
        end
    else
        for replicaset_uuid in pairs(leaders) do
            -- This RPC also checks that Stateboard has been upgraded.
            local appointment, err = session:get_appointment(replicaset_uuid)
            if appointment == nil then
                return nil, err
            end
            appointments[replicaset_uuid] = appointment.instance_uuid
        end
    end

    for replicaset_uuid, leader_uuid in pairs(leaders) do
        if appointments[replicaset_uuid] ~= leader_uuid then
            return nil, RollingUpgradeError:new(
                'Provider appointment for replicaset %s differs from static leader %s',
                replicaset_uuid, leader_uuid
            )
        end
    end
    return true
end

local function check(topology_cfg, timeout)
    checks('table', 'number')
    local params = topology.get_failover_params(topology_cfg)
    if params.mode ~= 'disabled' then
        return nil, RollingUpgradeError:new('Disable stateful failover before starting a rolling upgrade')
    end

    local leaders = {}
    for replicaset_uuid in pairs(topology_cfg.replicasets) do
        local order = topology.get_leaders_order(topology_cfg, replicaset_uuid, nil, {only_enabled = true})
        if order[1] == nil then
            return nil, RollingUpgradeError:new('Replicaset %s has no static leader', replicaset_uuid)
        end
        leaders[replicaset_uuid] = order[1]
    end

    local ok, err = check_instances(topology_cfg, leaders)
    if not ok then
        return nil, err
    end

    local client
    if params.state_provider == 'etcd2' then
        params.etcd2_params.request_timeout = timeout
        client = etcd2_client.new(params.etcd2_params)
    elseif params.state_provider == 'tarantool' then
        params.tarantool_params.call_timeout = timeout
        client = stateboard_client.new(params.tarantool_params)
    else
        return nil, RollingUpgradeError:new('No state provider configured')
    end

    local ok, err = RollingUpgradeError:pcall(function()
        return check_provider_appointments(client:get_session(), params.state_provider, leaders)
    end)
    client:drop_session()
    return ok, err
end

return {
    check = check,
}
