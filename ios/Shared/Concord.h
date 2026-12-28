#ifndef FLCLASH_CONCORD_H
#define FLCLASH_CONCORD_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// The C ABI of ConcordCore.framework, declared in concord/bins/ios/src/abi.rs and concord/crates/ffi/src.
typedef struct {
    uint32_t worker_threads;
    uint64_t memory_limit;
    uint64_t memory_safety_margin;
} ConcordIosOptions;

int32_t concord_start(const ConcordIosOptions *options);
void concord_memory_pressure(int32_t level);
uint64_t concord_open_callback(bool (*deliver)(void *context, const uint8_t *data, size_t len),
                               void *context, void (*release)(void *context));
int32_t concord_send(uint64_t session, const uint8_t *data, size_t len);
void concord_close(uint64_t session);
uint64_t concord_adopt_fd(int32_t fd);
int32_t flc_system_dns(char *buffer, size_t capacity);
int32_t flc_utun_fd(void);
uint64_t flc_footprint(void);
#endif
