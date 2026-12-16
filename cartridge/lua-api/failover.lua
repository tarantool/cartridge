--- Administration functions (failover related).
--
-- @module cartridge.lua-api.failover

local checks = require('checks')
local errors = require('errors')
local fun = require('fun')
local net_box = require('net.box')
local httpc = require('http.client')
local digest = require('digest')

local twophase = require('cartridge.twophase')
local topology = require('cartridge.topology')
local confapplier = require('cartridge.confapplier')
local failover = require('cartridge.failover')
local rpc = require('cartridge.rpc')
local pool = require('cartridge.pool')

local raft_failover = require('cartridge.failover.raft')
local rolling_upgrade = require('cartridge.failover.rolling_upgrade')

local FailoverSetParamsError = errors.new_class('FailoverSetParamsError')
local PromoteLeaderError = errors.new_class('PromoteLeaderError')
local FailoverPauseError = errors.new_class('FailoverPauseError')

--- Get failover configuration.
--
-- (**Added** in v2.0.2-2)
-- @function get_params
-- @treturn FailoverParams
local function get_params()
    --- Failover parameters.
    --
    -- (**Added** in v2.0.2-2)
    -- @table FailoverParams
    -- @tfield string mode
    --   Supported modes are "disabled", "eventual", "stateful" or "raft"
    -- @tfield ?string state_provider
    --   Supported state providers are "tarantool" and "etcd2".
    -- @tfield number failover_timeout
    --   (added in v2.3.0-52)
    --   Timeout (in seconds), used by membership to
    --   mark `suspect` members as `dead` (default: 20)
    -- @tfield ?table tarantool_params
    --   (added in v2.0.2-2)
    -- @tfield string tarantool_params.uri
    -- @tfield string tarantool_params.password
    -- @tfield ?table etcd2_params
    --   (added in v2.1.2-26)
    -- @tfield string etcd2_params.prefix
    --   Prefix used for etcd keys: `<prefix>/lock` and
    --   `<prefix>/v1/leaders`.
    -- @tfield ?number etcd2_params.lock_delay
    --   Timeout (in seconds), determines lock's time-to-live (default: 10)
    -- @tfield ?table etcd2_params.endpoints
    --   URIs that are used to discover and to access etcd cluster instances.
    --   (default: `{'http://localhost:2379', 'http://localhost:4001'}`)
    -- @tfield ?string etcd2_params.username (default: "")
    -- @tfield ?string etcd2_params.password (default: "")
    -- @tfield boolean fencing_enabled
    --   (added in v2.3.0-57)
    --   Abandon leadership when both the state provider quorum and at
    --   least one replica are lost (suitable in stateful mode only,
    --   default: false)
    -- @tfield number fencing_timeout
    --   (added in v2.3.0-57)
    --   Time (in seconds) to actuate fencing after the check fails
    --   (default: 10)
    -- @tfield number fencing_pause
    --   (added in v2.3.0-57)
    --   The period (in seconds) of performing the check
    --   (default: 2)
    -- @tfield boolean leader_autoreturn
    --   (added in v2.7.7)
    --   If enabled, then switched leader will return after ``autoreturn_delay``
    --   (default: false)
    -- @tfield number autoreturn_delay
    --   (added in v2.7.7)
    --   Time (in seconds) until failover try to return leader to the first node
    --   in ``failover_priority``
    --   (default: 300)
    -- @tfield boolean check_cookie_hash
    --   (added in v2.7.8)
    --   If enabled, then check that nobody else uses this stateboard
    --   (default: true)
    return topology.get_failover_params(
        confapplier.get_readonly('topology')
    )
end

--- Configure automatic failover.
--
-- (**Added** in v2.0.2-2)
-- @function set_params
-- @tparam table opts
-- @tparam ?string opts.mode
-- @tparam ?string opts.state_provider
-- @tparam ?number opts.failover_timeout
--   (added in v2.3.0-52)
-- @tparam ?table opts.tarantool_params
-- @tparam ?table opts.etcd2_params
--   (added in v2.1.2-26)
-- @tparam ?boolean opts.fencing_enabled
--   (added in v2.3.0-57)
-- @tparam ?number opts.fencing_timeout
--   (added in v2.3.0-57)
-- @tparam ?number opts.fencing_pause
--   (added in v2.3.0-57)
-- @tparam ?boolean opts.leader_autoreturn
--   (added in v2.7.7)
-- @tparam ?number opts.autoreturn_delay
--   (added in v2.7.7)
-- @tparam ?boolean opts.check_cookie_hash
--   (added in v2.7.8)
-- @tparam ?boolean opts.rolling_upgrade
--   Verify that the cluster and provider are ready to resume stateful failover.
-- @treturn[1] boolean `true` if config applied successfully
-- @treturn[2] nil
-- @treturn[2] table Error description
local function set_params(opts)
    checks({
        mode = '?string',
        state_provider = '?string',
        failover_timeout = '?number',
        tarantool_params = '?table',
        etcd2_params = '?table',
        fencing_enabled = '?boolean',
        fencing_timeout = '?number',
        fencing_pause = '?number',
        leader_autoreturn = '?boolean',
        autoreturn_delay = '?number',
        check_cookie_hash = '?boolean',
        rolling_upgrade = '?boolean',
    })

    local topology_cfg = confapplier.get_deepcopy('topology')
    if topology_cfg == nil then
        return nil, FailoverSetParamsError:new(
            "Current instance isn't bootstrapped yet"
        )
    end

    if opts == nil then
        return true
    end

    if opts.rolling_upgrade then
        if opts.mode ~= 'stateful' or opts.state_provider ~= nil
        or opts.etcd2_params ~= nil or opts.tarantool_params ~= nil then
            return nil, FailoverSetParamsError:new('Resume stateful failover with the existing state provider')
        end
        local config = confapplier.get_active_config()
        local ok, err = rolling_upgrade.check(topology_cfg, twophase.get_netbox_call_timeout())
        if not ok then
            return nil, err
        elseif confapplier.get_active_config() ~= config then
            return nil, FailoverSetParamsError:new('Cluster configuration changed during upgrade verification')
        end
    end

    -- backward compatibility with older clusterwide config
    if topology_cfg.failover == nil then
        topology_cfg.failover = {mode = 'disabled'}
    elseif type(topology_cfg.failover) == 'boolean' then
        topology_cfg.failover = {
            mode = topology_cfg.failover and 'eventual' or 'disabled',
        }
    end

    if opts.mode ~= nil then
        topology_cfg.failover.mode = opts.mode
    end

    if opts.state_provider ~= nil then
        topology_cfg.failover.state_provider = opts.state_provider
    end
    if opts.failover_timeout ~= nil then
        topology_cfg.failover.failover_timeout = opts.failover_timeout
    end

    local masked_pwd = '******'
    if opts.tarantool_params ~= nil then
        local tnt_password = topology_cfg.failover.tarantool_params and topology_cfg.failover.tarantool_params.password
        topology_cfg.failover.tarantool_params = opts.tarantool_params
        if opts.tarantool_params.password == masked_pwd then
            topology_cfg.failover.tarantool_params.password = tnt_password or ''
        end
    end
    if opts.etcd2_params ~= nil then
        local etcd2_password = topology_cfg.failover.etcd2_params and topology_cfg.failover.etcd2_params.password
        topology_cfg.failover.etcd2_params = opts.etcd2_params
        if opts.etcd2_params.password == masked_pwd then
            topology_cfg.failover.etcd2_params.password = etcd2_password or ''
        end
    end

    if opts.fencing_enabled ~= nil then
        topology_cfg.failover.fencing_enabled = opts.fencing_enabled
    end
    if opts.fencing_timeout ~= nil then
        topology_cfg.failover.fencing_timeout = opts.fencing_timeout
    end
    if opts.fencing_pause ~= nil then
        topology_cfg.failover.fencing_pause = opts.fencing_pause
    end

    if opts.leader_autoreturn ~= nil then
        topology_cfg.failover.leader_autoreturn = opts.leader_autoreturn
    end
    if opts.autoreturn_delay ~= nil then
        topology_cfg.failover.autoreturn_delay = opts.autoreturn_delay
    end

    if opts.check_cookie_hash ~= nil then
        topology_cfg.failover.check_cookie_hash = opts.check_cookie_hash
    end

    local ok, err = twophase.patch_clusterwide({topology = topology_cfg})
    if not ok then
        return nil, err
    end

    return true
end

--- Get current failover state.
--
-- (**Deprecated** since v2.0.2-2)
-- @function get_failover_enabled
local function get_failover_enabled()
    return get_params().mode ~= 'disabled'
end

--- Enable or disable automatic failover.
--
-- (**Deprecated** since v2.0.2-2)
-- @function set_failover_enabled
-- @tparam boolean enabled
-- @treturn[1] boolean New failover state
-- @treturn[2] nil
-- @treturn[2] table Error description
local function set_failover_enabled(enabled)
    checks('boolean')
    local ok, err = set_params({
        mode = enabled and 'eventual' or 'disabled'
    })
    if ok == nil then
        return nil, err
    end

    return get_failover_enabled()
end

--- Promote leaders in replicasets.
--
-- @function promote
-- @tparam table { [replicaset_uuid] = leader_uuid }
-- @tparam[opt] table opts
-- @tparam ?boolean opts.force_inconsistency
--   (default: **false**)
-- @tparam ?boolean opts.skip_error_on_change
--   Accepted for compatibility. Stateful promotion uses an atomic operation.
--
-- @treturn[1] boolean true On success
-- @treturn[2] nil
-- @treturn[2] table Error description
local function promote(replicaset_leaders, opts)
    checks('table', {
        force_inconsistency = '?boolean',
        skip_error_on_change = '?boolean',
    })

    local mode = get_params().mode

    local coordinator, ok, err
    if mode == 'stateful' then
        coordinator, err = failover.get_coordinator()
        if err ~= nil then
            return nil, err
        end

        if coordinator == nil then
            return nil, PromoteLeaderError:new('There is no active coordinator')
        end

        local fn = opts and opts.force_inconsistency and 'force_appoint_leaders' or 'appoint_leaders'
        ok, err = rpc.call(
            'failover-coordinator',
            fn,
            {replicaset_leaders},
            { uri = coordinator.uri }
        )
    else
        return raft_failover.promote(replicaset_leaders, opts)
    end
    if ok == nil then
        return nil, err
    end

    local ok, err = failover.wait_consistency(replicaset_leaders)
    if ok == nil then
        return nil, err
    end

    return true
end

--- Stops failover across cluster at runtime. Will be useful in case of "failover storms"
-- when failover triggers too many times in minute.
--
-- @function pause
--
-- @treturn[1] boolean true On success
-- @treturn[2] nil
-- @treturn[2] table Error description
local function pause()
    local uri_list = {}
    local topology_cfg = confapplier.get_readonly('topology')

    if topology_cfg == nil then
        return nil, FailoverSetParamsError:new("Current instance isn't bootstrapped yet")
    end

    local refined_uri_list = topology.refine_servers_uri(topology_cfg)
    for _, uuid, _ in fun.filter(topology.not_disabled, topology_cfg.servers) do
        table.insert(uri_list, refined_uri_list[uuid])
    end

    local _, err = pool.map_call('_G.__cartridge_failover_pause', nil, { uri_list = uri_list })

    if err ~= nil then
        return nil, FailoverPauseError:new("Failover pausing failed, probably some of instances are not healthy")
    end
    return true
end

--- Starts failover across cluster at runtime after `pause`.
-- Don't forget to resume your failover after pausing it.
--
-- @function resume
--
-- @treturn[1] boolean true On success
-- @treturn[2] nil
-- @treturn[2] table Error description
local function resume()
    local uri_list = {}
    local topology_cfg = confapplier.get_readonly('topology')

    if topology_cfg == nil then
        return nil, FailoverSetParamsError:new("Current instance isn't bootstrapped yet")
    end

    local refined_uri_list = topology.refine_servers_uri(topology_cfg)
    for _, uuid, _ in fun.filter(topology.not_disabled, topology_cfg.servers) do
        table.insert(uri_list, refined_uri_list[uuid])
    end

    local _, err = pool.map_call('_G.__cartridge_failover_resume', nil, { uri_list = uri_list })

    if err ~= nil then
        return nil, FailoverPauseError:new("Failover resuming failed, probably some of instances are not healthy")
    end
    return true
end

--- Switch current replicaset from stateful failover to manual election mode.
--
-- @function switch_to_manual_election_mode
--
-- @treturn[1] boolean true On success
-- @treturn[2] nil
-- @treturn[2] table Error description
local function switch_to_manual_election_mode()
    return failover.switch_to_manual_election_mode()
end

--- Switch current replicaset from manual election mode to off election mode.
--
-- @function switch_to_off_election_mode
-- @tparam[opt] table opts
-- @tparam ?string opts.election_fencing_mode
--
-- @treturn[1] boolean true On success
-- @treturn[2] nil
-- @treturn[2] table Error description
local function switch_to_off_election_mode(opts)
    return failover.switch_to_off_election_mode(opts)
end

local --[[const]] PING_TIMEOUT = 3 -- seconds
--- Gets status of the state provider if stateful failover is enabled.
--
-- @function get_state_provider_status
--
-- @treturn table {"state-provider-url": bool status}
--   or empty table if there are no state provider
local function get_state_provider_status()
    local failover_params = topology.get_failover_params(
        confapplier.get_readonly('topology')
    )
    if failover_params.mode == 'stateful' then
        if failover_params.state_provider == 'etcd2' then
            local result = {}
            local etcd_params = failover_params.etcd2_params
            local etcd_uris = etcd_params.endpoints
            local http_auth
            if failover_params.etcd2_params.username ~= '' then
                local credentials = etcd_params.username .. ":" .. etcd_params.password
                http_auth = "Basic " .. digest.base64_encode(credentials)
            end
            for _, uri in ipairs(etcd_uris) do
                local resp = httpc.head(uri, {
                    timeout = PING_TIMEOUT,
                    headers = {
                        ['Authorization'] = http_auth,
                    },
                })
                result[uri] = resp.headers ~= nil
            end
            return result
        elseif failover_params.state_provider == 'tarantool' then
            local state_provider_uri = failover_params.tarantool_params.uri
            local conn = net_box.connect(state_provider_uri, {
                user = 'client',
                password = failover_params.tarantool_params.password,
            })
            return {[state_provider_uri] = conn:ping({timeout = PING_TIMEOUT})}
        end
    end

    return {}
end

return {
    get_params = get_params,
    set_params = set_params,
    promote = promote,
    pause = pause,
    resume = resume,
    switch_to_manual_election_mode = switch_to_manual_election_mode,
    switch_to_off_election_mode = switch_to_off_election_mode,
    get_state_provider_status = get_state_provider_status,
    get_failover_enabled = get_failover_enabled, -- deprecated
    set_failover_enabled = set_failover_enabled, -- deprecated
}
