local checks = require('checks')
local errors = require('errors')

local ClientError = errors.new_class('ClientError')

local providers = {
    etcd2 = require('cartridge.etcd2-client'),
    etcd3 = require('cartridge.etcd3-client'),
}

-- Existing clusters pass the state provider stored in their topology.
local function new(cfg, state_provider)
    checks('table', '?string')

    if state_provider == nil then
        state_provider = 'etcd3'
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
