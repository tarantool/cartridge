local checks = require('checks')
local errors = require('errors')
local httpc = require('http.client')
local json = require('json')

local ClientError = errors.new_class('ClientError')

local providers = {
    etcd2 = require('cartridge.etcd2-client'),
    etcd3 = require('cartridge.etcd3-client'),
}

local function read_major_version(endpoint, timeout)
    local url = endpoint:gsub('/+$', '') .. '/version'
    local response, err = ClientError:pcall(httpc.get, url, {timeout = timeout})
    if response == nil then
        return nil, err or ClientError:new('No response from etcd /version')
    end
    if response.status ~= 200 then
        return nil, ClientError:new('etcd /version returned HTTP %s: %s', response.status, response.reason)
    end

    local body = response.body or ''
    local major = body:match('^etcd (%d+)%.%d+%.%d+')
    if major == nil then
        local version = ClientError:pcall(json.decode, body)
        if type(version) == 'table' and type(version.etcdserver) == 'string' then
            major = version.etcdserver:match('^(%d+)%.%d+%.%d+')
        end
    end
    if major == nil then
        return nil, ClientError:new('Invalid etcd /version response')
    end
    return tonumber(major)
end

local function discover_major_version(cfg)
    local err
    for _, endpoint in ipairs(cfg.endpoints) do
        local major
        major, err = read_major_version(endpoint, cfg.request_timeout)
        if major ~= nil then
            return major
        end
    end
    return nil, err or ClientError:new('No etcd endpoints configured')
end

local function detect_client(cfg)
    local major, err = discover_major_version(cfg)
    if major == nil then
        return nil, err
    elseif major == 2 then
        return providers.etcd2.new(cfg)
    elseif major ~= 3 then
        return nil, ClientError:new('Unsupported etcd major version %d', major)
    end

    local available, rock_err = providers.etcd3.is_available()
    if available then
        return providers.etcd3.new(cfg)
    end

    local client = providers.etcd2.new(cfg)
    local ok, err = ClientError:pcall(client.check_quorum, client)
    if ok then
        return client
    end
    client:drop_session()
    return nil, ClientError:new(
        'etcd3 requires the etcd-client rock: %s. etcd2 API check failed: %s', rock_err, err
    )
end

-- Existing clusters pass the state provider stored in their topology.
local function new(cfg, state_provider)
    checks('table', '?string')

    if state_provider == nil then
        return detect_client(cfg)
    end
    local provider = providers[state_provider]
    if provider == nil then
        return nil, ClientError:new('Unknown etcd state provider %q', state_provider)
    end
    return provider.new(cfg)
end

return {
    new = new,
}
