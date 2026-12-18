local fiber = require('fiber')
local vars = require('cartridge.vars').new('cartridge.sync-spaces')
vars:new('sync_spaces', {})

local yield_every = 100

local function update_sync_spaces_vars()
    -- for test purposes
    if type(box.cfg) == 'function' then
        return
    end

    local async_space
    local count = 0
    for space_name, space_info in pairs(box.space) do
        if type(space_name) == 'string' then
            vars.sync_spaces[space_name] = space_info.is_sync or nil
            if async_space == nil and not space_info.is_sync
            and not space_info.is_local and not space_info.temporary then
                async_space = space_name
            end
        end

        count = count + 1
        if count % yield_every == 0 then
            fiber.yield()
        end
    end
    return async_space
end

--- List sync spaces.
--
-- @function spaces_list_str
-- @treturn string String of sync space names, delimited by comma
-- @treturn ?string Name of one asynchronous replicated space, if any
local function spaces_list_str()
    local async_space = update_sync_spaces_vars()

    local sync_spaces_list = {}
    for name, is_sync in pairs(vars.sync_spaces) do
        if is_sync then
            table.insert(sync_spaces_list, name)
        end
    end
    return table.concat(sync_spaces_list, ', '), async_space
end

return {
    spaces_list_str = spaces_list_str,
}

