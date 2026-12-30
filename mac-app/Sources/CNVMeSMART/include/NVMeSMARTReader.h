#ifndef NVME_SMART_READER_H
#define NVME_SMART_READER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int ok;
    uint64_t data_units_written;
    uint64_t data_units_read;
    uint8_t percentage_used;
    uint8_t available_spare;
} DW_NVMeSMARTResult;

/// Reads NVMe SMART health counters for the internal SSD without root privileges.
/// Returns 1 on success and populates *out; returns 0 on failure or if unavailable.
int dw_read_internal_nvme_smart(DW_NVMeSMARTResult *out);

#ifdef __cplusplus
}
#endif

#endif /* NVME_SMART_READER_H */
