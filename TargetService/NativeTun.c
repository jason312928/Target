#include "NativeTun.h"
#include <arpa/inet.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <netinet6/in6_var.h>
#include <string.h>
#include <stddef.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/sys_domain.h>
#include <unistd.h>

// No user-supplied device number, interface name or network parameters.
int target_open_tun(void) {
    int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    if (fd < 0) return -1;
    struct ctl_info info = { .ctl_name = "com.apple.net.utun_control" };
    struct sockaddr_ctl address = {
        .sc_len = sizeof(address), .sc_family = AF_SYSTEM, .ss_sysaddr = AF_SYS_CONTROL
    };
    if (ioctl(fd, CTLIOCGINFO, &info) == 0) {
        address.sc_id = info.ctl_id;
        if (connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0) return fd;
    }
    close(fd);
    return -1;
}

// Install a direct interface route, like route add -interface utunN. Never
// replace an existing prefix. Interface detach owns cleanup, including on crash.
static int add_half(int sock, unsigned short index, int family, int high) {
    struct {
        struct rt_msghdr header;
        unsigned char addresses[2 * sizeof(struct sockaddr_in6) + sizeof(struct sockaddr_dl)];
    } message = {0};
    struct rt_msghdr *h = &message.header;
    h->rtm_version = RTM_VERSION;
    h->rtm_type = RTM_ADD;
    h->rtm_index = index;
    h->rtm_flags = RTF_UP | RTF_STATIC;
    h->rtm_addrs = RTA_DST | RTA_GATEWAY | RTA_NETMASK;
    h->rtm_seq = family * 2 + high;
    struct sockaddr_dl link = { .sdl_len = sizeof(link), .sdl_family = AF_LINK, .sdl_index = index };
    struct sockaddr_in v4 = {.sin_len = sizeof(v4), .sin_family = AF_INET};
    struct sockaddr_in6 v6 = {.sin6_len = sizeof(v6), .sin6_family = AF_INET6};
    void *addr = family == AF_INET ? (void *)&v4 : (void *)&v6;
    size_t length = family == AF_INET ? sizeof(v4) : sizeof(v6);
    unsigned char *first = family == AF_INET ? (unsigned char *)&v4.sin_addr : v6.sin6_addr.s6_addr;
    *first = high ? 0x80 : 0;
    memcpy(message.addresses, addr, length);
    memcpy(message.addresses + length, &link, sizeof(link));
    *first = 0x80;
    memcpy(message.addresses + length + sizeof(link), addr, length);
    h->rtm_msglen = sizeof(*h) + length * 2 + sizeof(link);
    return write(sock, &message, h->rtm_msglen) == h->rtm_msglen ? 0 : -1;
}

int target_activate_tun(int fd) {
    struct ifreq req = {0};
    socklen_t length = sizeof(req.ifr_name);
    if (getsockopt(fd, SYSPROTO_CONTROL, 2 /* UTUN_OPT_IFNAME */, req.ifr_name, &length)
        || strncmp(req.ifr_name, "utun", 4) || !memchr(req.ifr_name, 0, sizeof(req.ifr_name))) return -1;
    unsigned index = if_nametoindex(req.ifr_name);
    if (!index || index > UINT16_MAX) return -1;
    int v4 = socket(AF_INET, SOCK_DGRAM, 0);
    int v6 = socket(AF_INET6, SOCK_DGRAM, 0);
    int route = socket(PF_ROUTE, SOCK_RAW, 0);
    int result = -1;
    if (v4 < 0 || v6 < 0 || route < 0) goto done;
    req.ifr_mtu = 1500;
    if (ioctl(v4, SIOCSIFMTU, &req)) goto done;
    struct ifaliasreq a = {0};
    strlcpy(a.ifra_name, req.ifr_name, sizeof(a.ifra_name));
    struct sockaddr_in local = {.sin_len = sizeof(local), .sin_family = AF_INET};
    inet_pton(AF_INET, "198.18.0.1", &local.sin_addr);
    memcpy(&a.ifra_addr, &local, sizeof(local));
    inet_pton(AF_INET, "198.18.0.2", &local.sin_addr);
    memcpy(&a.ifra_broadaddr, &local, sizeof(local));
    inet_pton(AF_INET, "255.255.255.252", &local.sin_addr);
    memcpy(&a.ifra_mask, &local, sizeof(local));
    if (ioctl(v4, SIOCAIFADDR, &a)) goto done;
    struct in6_aliasreq b = {0};
    strlcpy(b.ifra_name, req.ifr_name, sizeof(b.ifra_name));
    b.ifra_addr.sin6_len = sizeof(b.ifra_addr);
    b.ifra_addr.sin6_family = AF_INET6;
    b.ifra_prefixmask = b.ifra_addr;
    inet_pton(AF_INET6, "fdfe:dcba:9876::1", &b.ifra_addr.sin6_addr);
    inet_pton(AF_INET6, "ffff:ffff:ffff:ffff:ffff:ffff:ffff:fffc", &b.ifra_prefixmask.sin6_addr);
    b.ifra_flags = IN6_IFF_NODAD;
    b.ifra_lifetime.ia6t_vltime = b.ifra_lifetime.ia6t_pltime = UINT32_MAX;
    if (ioctl(v6, SIOCAIFADDR_IN6, &b)) goto done;
    if (ioctl(v4, SIOCGIFFLAGS, &req)) goto done;
    req.ifr_flags |= IFF_UP;
    if (ioctl(v4, SIOCSIFFLAGS, &req)) goto done;
    for (int high = 0; high <= 1; high++) {
        if (add_half(route, index, AF_INET, high) || add_half(route, index, AF_INET6, high)) goto done;
    }
    result = 0;
done:
    if (route >= 0) close(route);
    if (v6 >= 0) close(v6);
    if (v4 >= 0) close(v4);
    return result;
}

// Route dumps use 32-bit alignment and may omit trailing zeroes from masks.
// Only inspect the four unscoped /1 prefixes, never use a dump to delete routes.
static int route_bits(const unsigned char *bytes, size_t length, unsigned index) {
    int bits = 0;
    while (length) {
        struct rt_msghdr header;
        if (length < sizeof(header)) return -1;
        memcpy(&header, bytes, sizeof(header));
        if (header.rtm_msglen < sizeof(header) || header.rtm_msglen > length ||
            header.rtm_version != RTM_VERSION) return -1;
        const unsigned char *p = bytes + sizeof(header);
        bytes += header.rtm_msglen;
        length -= header.rtm_msglen;
        if (header.rtm_index != index || !(header.rtm_flags & RTF_UP) ||
            (header.rtm_flags & (RTF_HOST | RTF_IFSCOPE | RTF_REJECT | RTF_BLACKHOLE))) continue;
        const unsigned char *dst = NULL, *mask = NULL;
        for (int slot = 0; slot <= RTAX_NETMASK; ++slot) {
            if (!(header.rtm_addrs & (1 << slot))) continue;
            if (p >= bytes) return -1;
            size_t step = *p ? ((*p + 3u) & ~3u) : 4;
            if (step > (size_t)(bytes - p)) return -1;
            if (slot == RTAX_DST) dst = p;
            if (slot == RTAX_NETMASK) mask = p;
            p += step;
        }
        if (!dst || !mask || dst[0] < 2 || (dst[1] != AF_INET && dst[1] != AF_INET6)) continue;
        int v6 = dst[1] == AF_INET6;
        size_t offset = v6 ? offsetof(struct sockaddr_in6, sin6_addr) : offsetof(struct sockaddr_in, sin_addr);
        size_t end = offset + (v6 ? 16 : 4);
        if (dst[0] < end || mask[0] <= offset || mask[offset] != 0x80 ||
            (dst[offset] != 0 && dst[offset] != 0x80)) continue;
        size_t i = offset + 1;
        while (i < end && dst[i] == 0 && (i >= mask[0] || mask[i] == 0)) ++i;
        if (i == end) bits |= 1 << (2 * v6 + (dst[offset] >> 7));
    }
    return bits;
}

int target_verify_tun(int fd) {
    char name[IFNAMSIZ] = {0};
    socklen_t n = sizeof(name);
    if (getsockopt(fd, SYSPROTO_CONTROL, 2, name, &n) || !memchr(name, 0, sizeof(name))) return -1;
    unsigned index = if_nametoindex(name);
    if (!index) return -1;
    int mib[] = {CTL_NET, PF_ROUTE, 0, AF_UNSPEC, NET_RT_DUMP, 0};
    size_t size = 0;
    if (sysctl(mib, 6, NULL, &size, NULL, 0) || !size || size > 32 * 1024 * 1024) return -1;
    size += 16384;
    unsigned char *dump = malloc(size);
    if (!dump) return -1;
    int ok = !sysctl(mib, 6, dump, &size, NULL, 0) && route_bits(dump, size, index) == 15;
    free(dump);
    return ok ? 0 : -1;
}
