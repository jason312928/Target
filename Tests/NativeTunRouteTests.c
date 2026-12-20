// Compile as a standalone test. The "route socket" is an anonymous pipe.
#include "../TargetService/NativeTun.c"
#include <assert.h>

int main(void) {
    int fds[2];
    assert(pipe(fds) == 0);
    unsigned char dump[2048];
    size_t used = 0;
    int expected = 0;
    for (int family = 0; family < 2; ++family) {
        for (int high = 0; high < 2; ++high) {
            assert(add_half(fds[1], 42, family ? AF_INET6 : AF_INET, high) == 0);
            ssize_t size = read(fds[0], dump + used, sizeof(dump) - used);
            assert(size > 0);
            struct rt_msghdr h;
            memcpy(&h, dump + used, sizeof(h));
            assert(h.rtm_type == RTM_ADD && h.rtm_msglen == size);
            used += size;
            expected |= 1 << (family * 2 + high);
            assert(route_bits(dump, used, 42) == expected);
            assert(route_bits(dump, used, 7) == 0);
            assert(route_bits(dump, used - 1, 42) == -1);
        }
    }
    assert(expected == 15);
    dump[sizeof(struct rt_msghdr)] = 255;
    assert(route_bits(dump, used, 42) == -1);
    close(fds[0]);
    close(fds[1]);
}
