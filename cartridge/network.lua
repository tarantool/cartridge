local bit = require('bit')
local ffi = require('ffi')

-- Darwin and Linux have different sockaddr prefixes. The IPv4 address
-- starts after the family and port on both platforms.
if not pcall(ffi.typeof, 'struct cartridge_ifaddrs') then
    ffi.cdef(([[
struct cartridge_sockaddr_in {
    %s
    uint16_t port;
    uint8_t address[4];
};
struct cartridge_ifaddrs {
    struct cartridge_ifaddrs *next;
    char *name;
    unsigned int flags;
    struct cartridge_sockaddr_in *addr;
};
int getifaddrs(void *head);
void freeifaddrs(void *head);
const char *inet_ntop(int af, const void *src, char *dst, unsigned int size);
]]):format(ffi.os == 'OSX' and 'uint8_t len; uint8_t family;' or 'uint16_t family;'))
end

local AF_INET = 2
local IFF_UP = 1
local IFF_LOOPBACK = 8

local function ipv4_interfaces()
    local out = ffi.new('struct cartridge_ifaddrs *[1]')
    if ffi.C.getifaddrs(out) ~= 0 then
        return {}
    end

    local addresses = {}
    local buffer = ffi.new('char[16]')
    local iface = out[0]
    while iface ~= nil do
        if bit.band(iface.flags, IFF_UP + IFF_LOOPBACK) == IFF_UP
        and iface.addr ~= nil and iface.addr.family == AF_INET
        and ffi.C.inet_ntop(AF_INET, iface.addr.address, buffer, 16) ~= nil then
            addresses[ffi.string(iface.name)] = ffi.string(buffer)
        end
        iface = iface.next
    end
    ffi.C.freeifaddrs(out[0])
    return addresses
end

return {ipv4_interfaces = ipv4_interfaces}
