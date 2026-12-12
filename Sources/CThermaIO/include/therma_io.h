#ifndef THERMA_IO_H
#define THERMA_IO_H

#include <stdint.h>
#include <stdbool.h>
#include <IOKit/IOReturn.h>
#include <IOKit/IOTypes.h>

#ifdef __cplusplus
extern "C" {
#endif

/* SMC selectors. THERMA_SMC_CMD_WRITE_KEY is used ONLY by SMCWriter.swift (root helper `thermad`);
   SMCClient (app, probe) never issues it. */
enum {
    THERMA_SMC_KERNEL_INDEX       = 2,
    THERMA_SMC_CMD_READ_KEY       = 5,
    THERMA_SMC_CMD_WRITE_KEY      = 6,
    THERMA_SMC_CMD_GET_KEY_FROM_INDEX = 8,
    THERMA_SMC_CMD_GET_KEY_INFO   = 9
};

typedef struct {
    char     major;
    char     minor;
    char     build;
    char     reserved[1];
    uint16_t release;
} ThermaSMCVersion;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} ThermaSMCPowerLimitData;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t  dataAttributes;
} ThermaSMCKeyInfo;

typedef struct {
    uint32_t                key;
    ThermaSMCVersion        vers;
    ThermaSMCPowerLimitData pLimitData;
    ThermaSMCKeyInfo        keyInfo;
    uint8_t                 result;
    uint8_t                 status;
    uint8_t                 data8;
    uint32_t                data32;
    uint8_t                 bytes[32];
} ThermaSMCKeyData;

_Static_assert(sizeof(ThermaSMCKeyData) == 80, "ThermaSMCKeyData must be exactly 80 bytes");

typedef struct {
    bool     foundService;
    bool     smartReadable;
    IOReturn pluginReturn;
    IOReturn queryReturn;
    IOReturn smartReadReturn;
    char     serviceName[128];
    char     modelNumber[64];
    char     firmwareRevision[16];
    uint8_t  criticalWarning;
    uint16_t temperatureKelvin;
    uint8_t  availableSpare;
    uint8_t  availableSpareThreshold;
    uint8_t  percentageUsed;
    uint64_t dataUnitsReadLow;
    uint64_t dataUnitsWrittenLow;
    uint64_t powerCyclesLow;
    uint64_t powerOnHoursLow;
    uint64_t unsafeShutdownsLow;
    uint64_t mediaErrorsLow;
    uint64_t errorLogEntriesLow;
} ThermaNVMeSMARTEntry;

/* Reads up to maxEntries NVMe SMART capable devices. Returns number of entries populated. */
int therma_read_nvme_smart(ThermaNVMeSMARTEntry *outEntries, int maxEntries);

#ifdef __cplusplus
}
#endif

#endif /* THERMA_IO_H */
