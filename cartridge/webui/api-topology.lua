local roles = require('cartridge.roles')
local gql_types = require('graphql.types')
local gql_boxinfo_schema = require('cartridge.webui.gql-boxinfo').schema
local gql_stat_schema = require('cartridge.webui.gql-stat').schema
local lua_api_topology = require('cartridge.lua-api.topology')
local lua_api_deprecated = require('cartridge.lua-api.deprecated')
local module_name = 'cartridge.webui.api-topology'

local gql_type_replicaset = gql_types.object {
    name = 'Replicaset',
    description = 'Group of servers replicating the same data',
    fields = {
        uuid = {
            kind = gql_types.string.nonNull,
            description = 'The replica set uuid',
        },
        alias = {
            kind = gql_types.string.nonNull,
            description = 'The replica set alias',
        },
        roles = {
            kind = gql_types.list(gql_types.string.nonNull),
            description = 'The role set enabled' ..
                ' on every instance in the replica set',
        },
        status = {
            kind = gql_types.string.nonNull,
            description = 'The replica set health.' ..
                ' It is "healthy" if all instances have status "healthy".' ..
                ' Otherwise "unhealthy".',
        },
        weight = {
            kind = gql_types.float,
            description = 'Vshard replica set weight.' ..
                ' Null for replica sets with vshard-storage role disabled.'
        },
        rebalancer = {
            kind = gql_types.boolean,
            description = 'Is the rebalancer enabled for the replica set.',
        },
        vshard_group = {
            kind = gql_types.string,
            description = 'Vshard storage group name.' ..
                ' Meaningful only when multiple vshard groups are configured.'
        },
        master = {
            kind = gql_types.nonNull('Server'),
            description = 'The leader according to the configuration.',
        },
        active_master = {
            kind = gql_types.nonNull('Server'),
            description = [[The active leader. It may differ from]] ..
                [[ "master" if failover is enabled and configured leader]] ..
                [[ isn't healthy.]]
        },
        servers = {
            kind = gql_types.list(gql_types.nonNull('Server')).nonNull,
            description = 'Servers in the replica set.'
        },
        all_rw = {
            kind = gql_types.boolean.nonNull,
            description = 'All instances in replica set are rw',
        }
    }
}

local gql_type_label = gql_types.object {
    name = 'Label',
    description = 'Cluster server label',
    fields = {
        name = gql_types.string.nonNull,
        value = gql_types.string.nonNull
    }
}

local gql_type_label_input = gql_types.inputObject {
    name = 'LabelInput',
    description = 'Cluster server label',
    fields = {
        name = gql_types.string.nonNull,
        value = gql_types.string.nonNull
    }
}

local gql_type_server = gql_types.object {
    name = 'Server',
    description = 'A server participating in tarantool cluster',
    fields = {
        alias = gql_types.string,
        uri = gql_types.string.nonNull,
        uuid = gql_types.string.nonNull,
        status = gql_types.string.nonNull,
        message = gql_types.string.nonNull,
        electable = {
            kind = gql_types.boolean,
            description = 'Is allowed to elect this instance as leader',
        },
        rebalancer = {
            kind = gql_types.boolean,
            description = 'Is rebalancer enabled for this instance',
        },
        disabled = gql_types.boolean,
        priority = {
            kind = gql_types.int,
            description = 'Failover priority within the replica set',
        },
        clock_delta = {
            kind = gql_types.float,
            description = 'Difference between remote clock and the' ..
                ' current one. Obtained from the membership module' ..
                ' (SWIM protocol). Positive values mean remote clock' ..
                ' are ahead of local, and vice versa. In seconds.',
        },
        replicaset = gql_type_replicaset,
        statistics = gql_stat_schema,
        boxinfo = gql_boxinfo_schema,
        labels = gql_types.list(gql_type_label),
        zone = gql_types.string,
    }
}

local gql_type_edit_server_input = gql_types.inputObject {
    name = 'EditServerInput',
    description = 'Parameters for editing existing server',
    fields = {
        uri = gql_types.string,
        uuid = gql_types.string.nonNull,
        zone = gql_types.string,
        labels = gql_types.list(gql_type_label_input),
        electable = gql_types.boolean,
        rebalancer = gql_types.boolean,
        disabled = gql_types.boolean,
        expelled = gql_types.boolean,
    }
}

local gql_type_edit_replicaset_input = gql_types.inputObject {
    name = 'EditReplicasetInput',
    description = 'Parameters for editing a replicaset',
    fields = {
        uuid = gql_types.string,
        alias = gql_types.string,
        roles = gql_types.list(gql_types.string.nonNull),
        join_servers = gql_types.list(
            gql_types.inputObject({
                name = 'JoinServerInput',
                description = 'Parameters for joining a new server',
                fields = {
                    uri = gql_types.string.nonNull,
                    uuid = gql_types.string,
                    zone = gql_types.string,
                    rebalancer = gql_types.boolean,
                    labels = gql_types.list(gql_type_label_input),
                }
            })
        ),
        failover_priority = gql_types.list(gql_types.string.nonNull),
        all_rw = gql_types.boolean,
        weight = gql_types.float,
        rebalancer = gql_types.boolean,
        vshard_group = gql_types.string,
    }
}

local function convert_labels_to_keyvalue(gql_labels)
    if gql_labels == nil then
        return nil
    end

    local result = {}
    for _, item in ipairs(gql_labels) do
        result[item.name] = item.value
    end
    return result
end

local function convert_labels_to_graphql(kv_labels)
    if kv_labels == nil then
        return nil
    end

    local result = {}
    for k, v in pairs(kv_labels) do
        table.insert(result,
            {name = k, value = v}
        )
    end
    return result
end

local gql_type_role = gql_types.object {
    name = 'Role',
    fields = {
        name = gql_types.string.nonNull,
        implies_router = gql_types.boolean.nonNull,
        implies_storage = gql_types.boolean.nonNull,
        dependencies = gql_types.list(gql_types.string.nonNull),
    }
}

local function get_topology(_, _, info)
    local cache = info.context.request_cache
    if cache.topology ~= nil then
        return cache.topology
    end

    local topology, err = lua_api_topology.get_topology()
    if topology == nil then
        return nil, err
    end

    for _, server in pairs(topology.servers) do
        server.labels = convert_labels_to_graphql(server.labels)
    end

    local ret = {
        servers = setmetatable({}, {__index = topology.servers}),
        replicasets = setmetatable({}, {__index = topology.replicasets}),
    }

    for _, server in pairs(topology.servers) do
        table.insert(ret.servers, server)
    end
    for _, replicaset in pairs(topology.replicasets) do
        table.insert(ret.replicasets, replicaset)
    end

    cache.topology = ret
    return ret
end

local function get_servers(_, args, info)
    local topology, err = get_topology(nil, nil, info)
    if topology == nil then
        return nil, err
    end

    local cache = info.context.request_cache
    local result
    if args.uuid ~= nil then
        cache.disable_stat_optimization = true
        result = {topology.servers[args.uuid]}
    else
        result = topology.servers
    end

    cache.boxinfo_scope = cache.boxinfo_scope or {}
    for _, server in ipairs(result) do
        cache.boxinfo_scope[server.uri] = true
    end

    return result
end

local function get_replicasets(_, args, info)
    local topology, err = get_topology(nil, nil, info)
    if topology == nil then
        return nil, err
    end

    local result
    if args.uuid ~= nil then
        result = {topology.replicasets[args.uuid]}
    else
        result = topology.replicasets
    end

    local cache = info.context.request_cache
    cache.boxinfo_scope = cache.boxinfo_scope or {}
    for _, rs in ipairs(result) do
        for _, srv in ipairs(rs.servers) do
            cache.boxinfo_scope[srv.uri] = true
        end
    end

    return result
end

local function edit_topology(_, args)
    for _, srv in pairs(args.servers or {}) do
        srv.labels = convert_labels_to_keyvalue(srv.labels)
    end

    for _, rpl in pairs(args.replicasets or {}) do
        for _, srv in pairs(rpl.join_servers or {}) do
            srv.labels = convert_labels_to_keyvalue(srv.labels)
        end
    end

    local topology, err = lua_api_topology.edit_topology(args)
    if topology == nil then
        return nil, err
    end

    for _, srv in pairs(topology.servers) do
        srv.labels = convert_labels_to_graphql(srv.labels)
    end

    return topology
end

local function probe_server(_, args)
    return lua_api_topology.probe_server(args.uri)
end

local function join_server(_, args)
    args.labels = convert_labels_to_keyvalue(args.labels)
    return lua_api_deprecated.join_server(args)
end

local function edit_server(_, args)
    args.labels = convert_labels_to_keyvalue(args.labels)
    return lua_api_deprecated.edit_server(args)
end

local function expel_server(_, args)
    return lua_api_deprecated.expel_server(args.uuid)
end

local function disable_servers(_, args)
    return lua_api_topology.disable_servers(args.uuids)
end

local function enable_servers(_, args)
    return lua_api_topology.enable_servers(args.uuids)
end

local function restart_replication(_, args)
    return lua_api_topology.restart_replication(args.uuids)
end

local function edit_replicaset(_, args)
    return lua_api_deprecated.edit_replicaset(args)
end

local function get_known_roles(_, _)
    local ret = {}
    for _, role_name in ipairs(roles.get_known_roles()) do
        local role = roles.get_role(role_name)

        table.insert(ret, {
            name = role_name,
            implies_router = role.implies_router or false,
            implies_storage = role.implies_storage or false,
            dependencies = roles.get_role_dependencies(role_name),
        })
    end

    return ret
end

local function init(graphql)

    graphql.add_callback({
        name = 'servers',
        args = {
            uuid = gql_types.string
        },
        kind = gql_types.list(gql_type_server),
        callback = module_name .. '.get_servers',
    })

    graphql.add_callback({
        name = 'replicasets',
        args = {
            uuid = gql_types.string
        },
        kind = gql_types.list('Replicaset'),
        callback = module_name .. '.get_replicasets',
    })

    graphql.add_mutation({
        name = 'probe_server',
        args = {
            uri = gql_types.string.nonNull
        },
        kind = gql_types.boolean,
        callback = module_name .. '.probe_server',
    })

    graphql.add_mutation({
        name = 'join_server',
        doc = 'Deprecated. Use `cluster{edit_topology()}` instead.',
        args = {
            uri = gql_types.string.nonNull,
            instance_uuid = gql_types.string,
            replicaset_uuid = gql_types.string,
            roles = gql_types.list(gql_types.string.nonNull),
            timeout = gql_types.float,
            zone = gql_types.string,
            labels = gql_types.list(gql_type_label_input),
            vshard_group = gql_types.string,
            replicaset_alias = gql_types.string,
            replicaset_weight = gql_types.float,
        },
        kind = gql_types.boolean,
        callback = module_name .. '.join_server',
    })

    graphql.add_mutation({
        name = 'edit_server',
        doc = 'Deprecated. Use `cluster{edit_topology()}` instead.',
        args = {
            uuid = gql_types.string.nonNull,
            uri = gql_types.string,
            labels = gql_types.list(gql_type_label_input)
        },
        kind = gql_types.boolean,
        callback = module_name .. '.edit_server',
    })

    graphql.add_mutation({
        name = 'expel_server',
        doc = 'Deprecated. Use `cluster{edit_topology()}` instead.',
        args = {
            uuid = gql_types.string.nonNull,
        },
        kind = gql_types.boolean,
        callback = module_name .. '.expel_server',
    })

    graphql.add_mutation({
        name = 'edit_replicaset',
        doc = 'Deprecated. Use `cluster{edit_topology()}` instead.',
        args = {
            uuid = gql_types.string.nonNull,
            roles = gql_types.list(gql_types.string.nonNull),
            master = gql_types.list(gql_types.string.nonNull),
            weight = gql_types.float,
            vshard_group = gql_types.string,
            all_rw = gql_types.boolean,
            alias = gql_types.string,
        },
        kind = gql_types.boolean,
        callback = module_name .. '.edit_replicaset',
    })

    graphql.add_callback({
        prefix = 'cluster',
        name = 'known_roles',
        doc = 'Get list of all registered roles and their dependencies.',
        args = {},
        kind = gql_types.list(gql_type_role.nonNull).nonNull,
        callback = module_name .. '.get_known_roles',
    })

    graphql.add_mutation({
        prefix = 'cluster',
        name = 'disable_servers',
        doc = 'Disable listed servers by uuid',
        args = {
            uuids = gql_types.list(gql_types.string.nonNull),
        },
        kind = gql_types.list('Server'),
        callback = module_name .. '.disable_servers',
    })

    graphql.add_mutation({
        prefix = 'cluster',
        name = 'enable_servers',
        doc = 'Enable listed servers by uuid',
        args = {
            uuids = gql_types.list(gql_types.string.nonNull),
        },
        kind = gql_types.list('Server'),
        callback = module_name .. '.enable_servers',
    })

    graphql.add_mutation({
        prefix = 'cluster',
        name = 'restart_replication',
        doc = 'Restart replication on servers specified by uuid',
        args = {
            uuids = gql_types.list(gql_types.string.nonNull),
        },
        kind = gql_types.boolean,
        callback = module_name .. '.restart_replication',
    })

    graphql.add_callback({
        prefix = 'cluster',
        name = 'self',
        doc = 'Some information about current server',
        args = {},
        kind = gql_types.object({
            name = 'ServerShortInfo',
            description = 'A short server information',
            fields = {
                uri = gql_types.string.nonNull,
                uuid = gql_types.string,
                demo_uri = gql_types.string,
                alias = gql_types.string,
                state = gql_types.string,
                error = gql_types.string,
                app_name = gql_types.string,
                instance_name = gql_types.string,
            },
        }),
        callback = module_name .. '.get_self',
    })

    graphql.add_mutation({
        prefix = 'cluster',
        name = 'edit_topology',
        doc = 'Edit cluster topology',
        args = {
            replicasets = gql_types.list(gql_type_edit_replicaset_input),
            servers = gql_types.list(gql_type_edit_server_input),
        },
        kind = gql_types.object({
            name = 'EditTopologyResult',
            fields = {
                replicasets = gql_types.list('Replicaset').nonNull,
                servers = gql_types.list('Server').nonNull,
            }
        }),
        callback = module_name .. '.edit_topology',
    })
end

return {
    init = init,
    gql_type_server = gql_type_server,
    gql_type_replicaset = gql_type_replicaset,

    get_self = lua_api_topology.get_self,
    get_servers = get_servers,
    get_replicasets = get_replicasets,

    probe_server = probe_server,
    join_server = join_server, -- deprecated
    edit_server = edit_server, -- deprecated
    edit_replicaset = edit_replicaset, -- deprecated
    expel_server = expel_server, -- deprecated
    disable_servers = disable_servers,
    enable_servers = enable_servers,
    restart_replication = restart_replication,

    edit_topology = edit_topology,

    get_known_roles = get_known_roles,
}
