// BSD-3-Clause. Private to the confined transport, not a general dial API.
#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// IPv4 fields are in network order.
struct fc_link {
  uint32_t source, peer;
  unsigned ifindex;
  int prefix;
};
int fc_bind_udp(const struct fc_link *link);
#ifdef __cplusplus
}
#endif
