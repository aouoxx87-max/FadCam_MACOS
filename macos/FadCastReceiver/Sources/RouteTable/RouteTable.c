#include "RouteTable.h"
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

static int local(uint32_t x) {
  return (x >> 24) == 10 || (x >> 20) == 0xac1 || (x >> 16) == 0xc0a8;
}
static int subnet(unsigned index, uint32_t *address, uint32_t *mask) {
  struct ifaddrs *list;
  int matches = 0;
  if (!index || getifaddrs(&list))
    return 0;
  for (struct ifaddrs *i = list; i; i = i->ifa_next) {
    if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || !i->ifa_netmask ||
        if_nametoindex(i->ifa_name) != index || !(i->ifa_flags & IFF_UP) ||
        (i->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT)))
      continue;
    uint32_t a = ntohl(((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr),
             m = ntohl(((struct sockaddr_in *)i->ifa_netmask)->sin_addr.s_addr);
    if (!local(a) || m == 0 || ((~m) & ((~m) + 1)) != 0 || (a & ~m) == 0 ||
        (a & ~m) == ~m)
      continue;
    matches++;
    *address = a;
    *mask = m;
  }
  freeifaddrs(list);
  return matches == 1;
}
int fc_wifi_address(unsigned index, uint8_t source[4]) {
  uint32_t a, m;
  if (!subnet(index, &a, &m))
    return 0;
  a = htonl(a);
  memcpy(source, &a, 4);
  return 1;
}
int fc_direct_route(unsigned index, const uint8_t source[4],
                    const uint8_t peer[4]) {
  uint32_t a, m, l, p;
  memcpy(&l, source, 4);
  memcpy(&p, peer, 4);
  p = ntohl(p);
  if (!subnet(index, &a, &m) || ntohl(l) != a || !local(p) || a == p ||
      (p & m) != (a & m) || !(p & ~m) || (p & ~m) == ~m)
    return 0;
  int mib[] = {CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP2, 0};
  size_t n = 0;
  if (sysctl(mib, 6, NULL, &n, NULL, 0) || n == 0 || n > 16 * 1024 * 1024)
    return 0;
  char *buf = malloc(n);
  if (!buf)
    return 0;
  int best = -1, allowed = 0;
  if (sysctl(mib, 6, buf, &n, NULL, 0))
    goto done;
  for (char *it = buf, *end = buf + n; it < end;) {
    if ((size_t)(end - it) < sizeof(struct rt_msghdr2))
      goto invalid;
    const struct rt_msghdr2 *h = (const void *)it;
    if (h->rtm_msglen < sizeof(*h) || h->rtm_msglen > end - it)
      goto invalid;
    const char *q = it + sizeof(*h);
    it += h->rtm_msglen;
    uint32_t dest = 0, mask = 0;
    int v4 = 0;
    for (int i = 0; i < RTAX_MAX; i++)
      if (h->rtm_addrs & (1 << i)) {
        if (it - q < 2)
          goto invalid;
        const struct sockaddr *s = (const void *)q;
        unsigned len = s->sa_len, step = len ? ((len + 3) & ~3u) : 4;
        if (step > it - q)
          goto invalid;
        if (i == RTAX_DST && s->sa_family == AF_INET && len >= 8) {
          memcpy(&dest, q + 4, 4);
          dest = ntohl(dest);
          v4 = 1;
        }
        if (i == RTAX_NETMASK && len > 4) {
          memcpy(&mask, q + 4, len >= 8 ? 4 : len - 4);
          mask = ntohl(mask);
        }
        q += step;
      }
    if (!v4 || !(h->rtm_flags & RTF_UP))
      continue;
    if (h->rtm_flags & RTF_HOST)
      mask = UINT32_MAX;
    if ((dest & mask) != (p & mask))
      continue;
    int bits = __builtin_popcount(mask);
    if (bits < best)
      continue;
    int ok = h->rtm_index == index &&
             !(h->rtm_flags & (RTF_GATEWAY | RTF_REJECT | RTF_BLACKHOLE));
    allowed = bits == best ? (ok && allowed) : ok;
    best = bits;
  }
  goto done;
invalid:
  allowed = 0;
done:
  free(buf);
  return allowed && best > 0;
}

int fc_wifi_prefix(unsigned index, const uint8_t source[4]) {
  uint32_t a, m, supplied; memcpy(&supplied,source,4);
  return subnet(index,&a,&m) && a == ntohl(supplied) ? __builtin_popcount(m) : -1;
}
