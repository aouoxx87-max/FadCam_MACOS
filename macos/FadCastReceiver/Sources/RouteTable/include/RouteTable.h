#include <dispatch/dispatch.h>
#include <stdint.h>
#include <string.h>
static inline int fc_export_bytes(dispatch_data_t data, uint8_t out[32]) {
  const void *p = NULL;
  size_t size = 0;
  dispatch_data_t mapped = dispatch_data_create_map(data, &p, &size);
  if (!mapped)
    return 0;
  if (size == 32)
    memcpy(out, p, 32);
#if !OS_OBJECT_USE_OBJC
  dispatch_release(mapped);
#endif
  return size == 32;
}
// Network byte order bytes, never names/DNS. Returns 0 for absent or ambiguous
// evidence.
int fc_wifi_address(unsigned index, uint8_t source[4]);
int fc_direct_route(unsigned index, const uint8_t source[4],
                    const uint8_t peer[4]);

int fc_wifi_prefix(unsigned index, const uint8_t source[4]);
