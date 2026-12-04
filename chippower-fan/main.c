#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <unistd.h>
#include <IOKit/IOKitLib.h>

typedef struct {
    uint8_t major;
    uint8_t minor;
    uint8_t build;
    uint8_t reserved;
    uint16_t release;
} SMCVersion;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} SMCPLimitData;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t dataAttributes;
} SMCKeyInfo;

typedef struct {
    uint32_t key;
    SMCVersion vers;
    SMCPLimitData pLimitData;
    SMCKeyInfo keyInfo;
    uint8_t result;
    uint8_t status;
    uint8_t data8;
    uint32_t data32;
    uint8_t bytes[32];
} SMCKeyData;

_Static_assert(sizeof(SMCKeyData) == 80, "SMCKeyData must be exactly 80 bytes");

static uint32_t fourcc(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8)  |
           ((uint32_t)(uint8_t)s[3]);
}

static kern_return_t smc_call(io_connect_t conn, SMCKeyData *in, SMCKeyData *out) {
    size_t outSize = sizeof(SMCKeyData);
    memset(out, 0, sizeof(SMCKeyData));
    return IOConnectCallStructMethod(conn, 2, in, sizeof(SMCKeyData), out, &outSize);
}

static int smc_get_key_info(io_connect_t conn, const char *key, SMCKeyInfo *info) {
    SMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = fourcc(key);
    in.data8 = 9; // kSMCGetKeyInfo
    if (smc_call(conn, &in, &out) != kIOReturnSuccess || out.result != 0 || out.keyInfo.dataSize == 0) {
        return 0;
    }
    *info = out.keyInfo;
    return 1;
}

static int smc_read_double(io_connect_t conn, const char *key, double *val) {
    SMCKeyInfo info;
    if (!smc_get_key_info(conn, key, &info)) return 0;

    SMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = fourcc(key);
    in.keyInfo.dataSize = info.dataSize;
    in.data8 = 5; // kSMCReadKey
    if (smc_call(conn, &in, &out) != kIOReturnSuccess || out.result != 0) return 0;

    if (info.dataType == fourcc("flt ") && info.dataSize == 4) {
        float f = 0.0f;
        memcpy(&f, out.bytes, 4);
        if (isfinite(f) && f >= 0.0f) {
            *val = (double)f;
            return 1;
        }
    } else if (info.dataType == fourcc("fpe2") && info.dataSize == 2) {
        uint16_t raw = ((uint16_t)out.bytes[0] << 8) | (uint16_t)out.bytes[1];
        *val = (double)raw / 4.0;
        return 1;
    } else if (info.dataType == fourcc("ui8 ") && info.dataSize == 1) {
        *val = (double)out.bytes[0];
        return 1;
    }
    return 0;
}

static int smc_write_bytes(io_connect_t conn, const char *key, const uint8_t *bytes, uint32_t len) {
    SMCKeyInfo info;
    if (!smc_get_key_info(conn, key, &info) || len > info.dataSize) return 0;

    SMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = fourcc(key);
    in.keyInfo.dataSize = info.dataSize;
    in.data8 = 6; // kSMCWriteKey
    memcpy(in.bytes, bytes, len);

    return (smc_call(conn, &in, &out) == kIOReturnSuccess && out.result == 0);
}

static int smc_write_rpm(io_connect_t conn, const char *key, double rpm) {
    SMCKeyInfo info;
    if (!smc_get_key_info(conn, key, &info)) return 0;

    if (info.dataType == fourcc("flt ") && info.dataSize == 4) {
        float f = (float)rpm;
        uint8_t buf[4];
        memcpy(buf, &f, 4);
        return smc_write_bytes(conn, key, buf, 4);
    }
    if (info.dataType == fourcc("fpe2") && info.dataSize == 2) {
        double clamped = rpm < 0.0 ? 0.0 : (rpm > 16383.0 ? 16383.0 : rpm);
        uint16_t raw = (uint16_t)(clamped * 4.0);
        uint8_t buf[2] = { (uint8_t)((raw >> 8) & 0xFF), (uint8_t)(raw & 0xFF) };
        return smc_write_bytes(conn, key, buf, 2);
    }
    return 0;
}

int main(int argc, const char *argv[]) {
    if (argc < 2) return 1;
    if (geteuid() != 0) return 3;

    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return 1;

    io_connect_t conn = 0;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &conn);
    IOObjectRelease(service);
    if (kr != kIOReturnSuccess) return 1;

    double fnumVal = 0;
    int fanCount = smc_read_double(conn, "FNum", &fnumVal) ? (int)fnumVal : 0;
    if (fanCount <= 0) {
        IOServiceClose(conn);
        return 2; // No fans
    }
    if (fanCount > 4) fanCount = 4;

    int exitCode = 0;

    if (strcmp(argv[1], "auto") == 0) {
        uint8_t zero = 0;
        for (int i = 0; i < fanCount; i++) {
            char key[5];
            snprintf(key, sizeof(key), "F%dMd", i);
            smc_write_bytes(conn, key, &zero, 1);
        }
        double ftstVal = 0;
        if (smc_read_double(conn, "Ftst", &ftstVal) && ftstVal > 0.0) {
            smc_write_bytes(conn, "Ftst", &zero, 1);
        }
    } else if (strcmp(argv[1], "set") == 0 && argc >= 3) {
        double pct = atof(argv[2]);
        if (pct < 0.0) pct = 0.0;
        if (pct > 100.0) pct = 100.0;

        uint8_t one = 1;
        for (int i = 0; i < fanCount; i++) {
            char mdKey[5], tgKey[5], mnKey[5], mxKey[5];
            snprintf(mdKey, sizeof(mdKey), "F%dMd", i);
            snprintf(tgKey, sizeof(tgKey), "F%dTg", i);
            snprintf(mnKey, sizeof(mnKey), "F%dMn", i);
            snprintf(mxKey, sizeof(mxKey), "F%dMx", i);

            double minRPM = 0.0, maxRPM = 6000.0;
            smc_read_double(conn, mnKey, &minRPM);
            smc_read_double(conn, mxKey, &maxRPM);
            if (maxRPM < minRPM) maxRPM = minRPM;

            double targetRPM = minRPM + (maxRPM - minRPM) * (pct / 100.0);

            if (!smc_write_bytes(conn, mdKey, &one, 1)) {
                // Unlock thermalmonitord lock on M3/M4/M5 Macs
                if (smc_write_bytes(conn, "Ftst", &one, 1)) {
                    usleep(50000);
                }
                if (!smc_write_bytes(conn, mdKey, &one, 1)) {
                    exitCode = 1;
                    continue;
                }
            }
            if (!smc_write_rpm(conn, tgKey, targetRPM)) {
                exitCode = 1;
            }
        }
    } else {
        exitCode = 1;
    }

    IOServiceClose(conn);
    return exitCode;
}
