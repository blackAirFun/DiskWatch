#include "NVMeSMARTReader.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <string.h>

static int dw_is_internal_service(io_service_t service) {
    CFTypeRef proto = IORegistryEntrySearchCFProperty(
        service,
        kIOServicePlane,
        CFSTR("Protocol Characteristics"),
        kCFAllocatorDefault,
        (IOOptionBits)(kIORegistryIterateRecursively | kIORegistryIterateParents)
    );
    if (!proto) {
        return 0;
    }

    int is_internal = 0;
    if (CFGetTypeID(proto) == CFDictionaryGetTypeID()) {
        CFTypeRef loc = CFDictionaryGetValue((CFDictionaryRef)proto, CFSTR("Physical Interconnect Location"));
        if (loc && CFGetTypeID(loc) == CFStringGetTypeID()) {
            if (CFStringCompare((CFStringRef)loc, CFSTR("Internal"), 0) == kCFCompareEqualTo) {
                is_internal = 1;
            }
        }
    }

    CFRelease(proto);
    return is_internal;
}

int dw_read_internal_nvme_smart(DW_NVMeSMARTResult *out) {
    if (!out) {
        return 0;
    }
    memset(out, 0, sizeof(*out));

    CFMutableDictionaryRef matching = CFDictionaryCreateMutable(
        kCFAllocatorDefault,
        1,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    if (!matching) {
        return 0;
    }
    CFDictionarySetValue(matching, CFSTR(kIOPropertyNVMeSMARTCapableKey), kCFBooleanTrue);

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator);
    if (kr != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
        return 0;
    }

    int success = 0;
    io_service_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        if (!dw_is_internal_service(service)) {
            IOObjectRelease(service);
            continue;
        }

        IOCFPlugInInterface **plugIn = NULL;
        SInt32 score = 0;
        kr = IOCreatePlugInInterfaceForService(
            service,
            kIONVMeSMARTUserClientTypeID,
            kIOCFPlugInInterfaceID,
            &plugIn,
            &score
        );

        if (kr == KERN_SUCCESS && plugIn != NULL) {
            IONVMeSMARTInterface **smartIf = NULL;
            HRESULT hr = (*plugIn)->QueryInterface(
                plugIn,
                CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
                (LPVOID *)&smartIf
            );
            if (hr == S_OK && smartIf != NULL) {
                NVMeSMARTData smartData;
                memset(&smartData, 0, sizeof(smartData));
                IOReturn ir = (*smartIf)->SMARTReadData(smartIf, &smartData);
                if (ir == kIOReturnSuccess) {
                    out->ok = 1;
                    out->data_units_written = smartData.DATA_UNITS_WRITTEN[0];
                    out->data_units_read = smartData.DATA_UNITS_READ[0];
                    out->percentage_used = smartData.PERCENTAGE_USED;
                    out->available_spare = smartData.AVAILABLE_SPARE;
                    success = 1;
                }
                (*smartIf)->Release(smartIf);
            }
            IODestroyPlugInInterface(plugIn);
        }

        IOObjectRelease(service);
        if (success) {
            break;
        }
    }

    IOObjectRelease(iterator);
    return success;
}
