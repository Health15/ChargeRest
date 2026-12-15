#include "smc.h"
#include <string.h>

#define KERNEL_INDEX_SMC      2
#define SMC_CMD_READ_BYTES    5
#define SMC_CMD_WRITE_BYTES   6
#define SMC_CMD_READ_KEYINFO  9

// Wire format of the AppleSMC user client (must stay exactly 80 bytes).
typedef struct { char major, minor, build, reserved; uint16_t release; } SMCVers;
typedef struct { uint16_t version, length; uint32_t cpuPLimit, gpuPLimit, memPLimit; } SMCPLimit;
typedef struct { uint32_t dataSize; uint32_t dataType; uint8_t dataAttributes; } SMCKeyInfo;
typedef struct {
    uint32_t   key;
    SMCVers    vers;
    SMCPLimit  pLimitData;
    SMCKeyInfo keyInfo;
    uint8_t    result;
    uint8_t    status;
    uint8_t    data8;
    uint32_t   data32;
    uint8_t    bytes[32];
} SMCKeyData;

_Static_assert(sizeof(SMCKeyData) == 80, "SMCKeyData must match the AppleSMC wire format");

static bool valid_key(const char *key) {
    return key != NULL && strlen(key) == 4;
}

static uint32_t fourcc(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8)  |  (uint32_t)(uint8_t)s[3];
}

// Returns 0, the SMC result code (>0), or SMC_ERR_IOKIT.
// The original implementation ignored `result`, so writes rejected by the SMC looked successful.
static int smc_call(io_connect_t conn, SMCKeyData *in, SMCKeyData *out) {
    size_t outSize = sizeof(SMCKeyData);
    kern_return_t kr = IOConnectCallStructMethod(conn, KERNEL_INDEX_SMC,
                                                 in, sizeof(SMCKeyData), out, &outSize);
    if (kr != kIOReturnSuccess) return SMC_ERR_IOKIT;
    return out->result;
}

int smc_open(io_connect_t *conn) {
    if (!conn) return SMC_ERR_ARGS;
    *conn = 0;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return SMC_ERR_IOKIT;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, conn);
    IOObjectRelease(service);
    return kr == kIOReturnSuccess ? 0 : SMC_ERR_IOKIT;
}

void smc_close(io_connect_t conn) {
    if (conn) IOServiceClose(conn);
}

int smc_get_key_info(io_connect_t conn, const char *key, smc_key_info_t *info) {
    if (!conn || !valid_key(key) || !info) return SMC_ERR_ARGS;
    SMCKeyData in, out;
    memset(&in, 0, sizeof in);
    memset(&out, 0, sizeof out);
    in.key = fourcc(key);
    in.data8 = SMC_CMD_READ_KEYINFO;

    int rc = smc_call(conn, &in, &out);
    if (rc != 0) return rc;
    if (out.keyInfo.dataSize == 0 || out.keyInfo.dataSize > 32) return SMC_ERR_SIZE;

    info->size = out.keyInfo.dataSize;
    info->type = out.keyInfo.dataType;
    info->attributes = out.keyInfo.dataAttributes;
    return 0;
}

int smc_read_key(io_connect_t conn, const char *key, const smc_key_info_t *info, uint8_t *out32) {
    if (!conn || !valid_key(key) || !info || !out32) return SMC_ERR_ARGS;
    if (info->size == 0 || info->size > 32) return SMC_ERR_SIZE;
    SMCKeyData in, out;
    memset(&in, 0, sizeof in);
    memset(&out, 0, sizeof out);
    in.key = fourcc(key);
    in.keyInfo.dataSize = info->size;
    in.data8 = SMC_CMD_READ_BYTES;

    int rc = smc_call(conn, &in, &out);
    if (rc != 0) return rc;
    memset(out32, 0, 32);
    memcpy(out32, out.bytes, info->size);
    return 0;
}

int smc_write_key(io_connect_t conn, const char *key, const smc_key_info_t *info,
                  const uint8_t *bytes, uint32_t size) {
    if (!conn || !valid_key(key) || !info || !bytes) return SMC_ERR_ARGS;
    if (size == 0 || size > 32 || info->size != size) return SMC_ERR_SIZE;
    SMCKeyData in, out;
    memset(&in, 0, sizeof in);
    memset(&out, 0, sizeof out);
    in.key = fourcc(key);
    in.data8 = SMC_CMD_WRITE_BYTES;
    in.keyInfo.dataSize = size;
    memcpy(in.bytes, bytes, size);
    return smc_call(conn, &in, &out);
}
