#!/usr/bin/env tarantool

local t = require('luatest')
local g = t.group()
local json = require('json')

local auth = require('cartridge.auth')
local confapplier = require('cartridge.confapplier')
local twophase = require('cartridge.twophase')
local ClusterwideConfig = require('cartridge.clusterwide-config')
local api_config = require('cartridge.webui.api-config')

function g.test_upload_encode_error()
    local upload
    local graphql = {
        add_callback = function() end,
        add_mutation = function() end,
    }
    local httpd = {
        route = function(_, opts, handler)
            if opts.method == 'PUT' then
                upload = handler
            end
        end,
    }
    api_config.init(graphql, httpd, {prefix = ''})
    t.assert_equals(type(upload), 'function')

    -- The handler owns its serializer; override only this instance's encoder.
    local serializer
    for i = 1, debug.getinfo(upload, 'u').nups do
        local name, value = debug.getupvalue(upload, i)
        if name == 'yaml' then
            serializer = value
            break
        end
    end
    t.assert_equals(type(serializer), 'table')

    local active_config = ClusterwideConfig.new()
    local original = {
        encode = serializer.encode,
        authorize_request = auth.authorize_request,
        get_readonly = confapplier.get_readonly,
        get_active_config = confapplier.get_active_config,
        patch_clusterwide = twophase.patch_clusterwide,
    }
    local patch_calls = 0
    serializer.encode = function()
        error('Injected YAML serialization failure', 0)
    end
    auth.authorize_request = function()
        return true
    end
    confapplier.get_readonly = function()
        return active_config:get_readonly()
    end
    confapplier.get_active_config = function()
        return active_config
    end
    twophase.patch_clusterwide = function()
        patch_calls = patch_calls + 1
        return true
    end

    local ok, response = pcall(upload, {
        headers = {},
        read = function()
            return 'settings: {enabled: true}'
        end,
    })

    -- Restore shared modules before assertions, including when the handler fails.
    serializer.encode = original.encode
    auth.authorize_request = original.authorize_request
    confapplier.get_readonly = original.get_readonly
    confapplier.get_active_config = original.get_active_config
    twophase.patch_clusterwide = original.patch_clusterwide

    t.assert(ok, response)
    t.assert_equals(response.status, 400)
    local err = json.decode(response.body)
    t.assert_equals(err.class_name, 'Config upload failed')
    t.assert_str_contains(err.err, 'Injected YAML serialization failure')
    t.assert_equals(patch_calls, 0)
end
