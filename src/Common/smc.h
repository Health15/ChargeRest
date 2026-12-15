#ifndef CHARGEREST_SMC_H
#define CHARGEREST_SMC_H

#include <IOKit/IOKitLib.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Metadata the SMC reports for a key.
typedef struct {
    uint32_t size;        // payload size in bytes (1...32)
    uint32_t type;        // FourCC, e.g. 'ui32', 'hex_', 'flag'
    uint8_t  attributes;  // 0x40 = writable
} smc_key_info_t;

/// Return codes for every call below:
///   0   success
///  >0   result code reported by the SMC itself (0x84 = key not found, ...)
///  <0   argument / IOKit transport error (see SMC_ERR_*)
#define SMC_ERR_ARGS   (-1)
#define SMC_ERR_IOKIT  (-2)
#define SMC_ERR_SIZE   (-3)

int  smc_open(io_connect_t *conn);
void smc_close(io_connect_t conn);
int  smc_get_key_info(io_connect_t conn, const char *key, smc_key_info_t *info);
int  smc_read_key(io_connect_t conn, const char *key, const smc_key_info_t *info, uint8_t *out32);
int  smc_write_key(io_connect_t conn, const char *key, const smc_key_info_t *info,
                   const uint8_t *bytes, uint32_t size);

#ifdef __cplusplus
}
#endif

#endif // CHARGEREST_SMC_H
