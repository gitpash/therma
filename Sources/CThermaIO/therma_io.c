#include "therma_io.h"

#include <string.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>

static void copy_trimmed_ascii(char *dst, size_t dstSize, const uint8_t *src, size_t srcLen) {
    if (dstSize == 0) return;
    size_t len = srcLen < (dstSize - 1) ? srcLen : (dstSize - 1);
    memcpy(dst, src, len);
    dst[len] = '\0';
    while (len > 0 && (dst[len - 1] == ' ' || dst[len - 1] == '\0' || dst[len - 1] == '\t')) {
        dst[len - 1] = '\0';
        len--;
    }
}

int therma_read_nvme_smart(ThermaNVMeSMARTEntry *outEntries, int maxEntries) {
    if (!outEntries || maxEntries <= 0) {
        return 0;
    }

    CFMutableDictionaryRef matching = IOServiceMatching("IOService");
    if (!matching) {
        return 0;
    }

    CFMutableDictionaryRef propMatch = CFDictionaryCreateMutable(
        kCFAllocatorDefault,
        1,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    if (!propMatch) {
        CFRelease(matching);
        return 0;
    }

    CFStringRef key = CFSTR(kIOPropertyNVMeSMARTCapableKey);
    CFDictionarySetValue(propMatch, key, kCFBooleanTrue);
    CFDictionarySetValue(matching, CFSTR(kIOPropertyMatchKey), propMatch);
    CFRelease(propMatch);

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator);
    if (kr != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
        if (iterator != IO_OBJECT_NULL) {
            IOObjectRelease(iterator);
        }
        return 0;
    }

    int count = 0;
    io_service_t service = IO_OBJECT_NULL;
    while (count < maxEntries && (service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        ThermaNVMeSMARTEntry *entry = &outEntries[count];
        memset(entry, 0, sizeof(*entry));
        entry->foundService = true;

        io_name_t nameBuf;
        if (IORegistryEntryGetName(service, nameBuf) == KERN_SUCCESS) {
            strncpy(entry->serviceName, nameBuf, sizeof(entry->serviceName) - 1);
        }

        IOCFPlugInInterface **plugin = NULL;
        SInt32 score = 0;
        entry->pluginReturn = IOCreatePlugInInterfaceForService(
            service,
            kIONVMeSMARTUserClientTypeID,
            kIOCFPlugInInterfaceID,
            &plugin,
            &score
        );

        if (entry->pluginReturn == kIOReturnSuccess && plugin != NULL) {
            IONVMeSMARTInterface **smartInterface = NULL;
            HRESULT hr = (*plugin)->QueryInterface(
                plugin,
                CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
                (LPVOID *)&smartInterface
            );
            entry->queryReturn = (IOReturn)hr;

            if (hr == S_OK && smartInterface != NULL) {
                NVMeSMARTData smartData;
                memset(&smartData, 0, sizeof(smartData));
                entry->smartReadReturn = (*smartInterface)->SMARTReadData(smartInterface, &smartData);

                if (entry->smartReadReturn == kIOReturnSuccess) {
                    entry->smartReadable = true;
                    entry->criticalWarning = smartData.CRITICAL_WARNING;
                    entry->temperatureKelvin = smartData.TEMPERATURE;
                    entry->availableSpare = smartData.AVAILABLE_SPARE;
                    entry->availableSpareThreshold = smartData.AVAILABLE_SPARE_THRESHOLD;
                    entry->percentageUsed = smartData.PERCENTAGE_USED;
                    entry->dataUnitsReadLow = smartData.DATA_UNITS_READ[0];
                    entry->dataUnitsWrittenLow = smartData.DATA_UNITS_WRITTEN[0];
                    entry->powerCyclesLow = smartData.POWER_CYCLES[0];
                    entry->powerOnHoursLow = smartData.POWER_ON_HOURS[0];
                    entry->unsafeShutdownsLow = smartData.UNSAFE_SHUTDOWNS[0];
                    entry->mediaErrorsLow = smartData.MEDIA_ERRORS[0];
                    entry->errorLogEntriesLow = smartData.NUM_ERROR_INFO_LOG_ENTRIES[0];
                }

                NVMeIdentifyControllerStruct identify;
                memset(&identify, 0, sizeof(identify));
                if ((*smartInterface)->GetIdentifyData(smartInterface, &identify, 0) == kIOReturnSuccess) {
                    copy_trimmed_ascii(
                        entry->modelNumber,
                        sizeof(entry->modelNumber),
                        identify.MODEL_NUMBER,
                        kNVMeIdentifyControllerModelNumberLen
                    );
                    copy_trimmed_ascii(
                        entry->firmwareRevision,
                        sizeof(entry->firmwareRevision),
                        identify.FW_REVISION,
                        kNVMeIdentifyControllerFirmwareRevisionLen
                    );
                }

                (*smartInterface)->Release(smartInterface);
            }

            IODestroyPlugInInterface(plugin);
        }

        IOObjectRelease(service);
        count++;
    }

    IOObjectRelease(iterator);
    return count;
}
