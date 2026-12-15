#ifndef COPPIZ_H
#define COPPIZ_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct coppiz_handle coppiz_handle;
typedef struct { uint8_t author[16]; uint64_t seq; } coppiz_id;
typedef struct {
    uint64_t epoch, seq;
    coppiz_id id;
    const uint8_t *data;
    size_t len;
} coppiz_record;

enum { COPPIZ_INCLUDE_STALE = 1, COPPIZ_INCLUDE_EXPIRED = 2 };

/* Experimental single-member API. Serialize calls per handle. Supply valid
   pointers. Errors are static strings, NULL means success. */
const char *coppiz_init(const char *path, const char *journal);
const char *coppiz_open(const char *path, const char *journal, coppiz_handle **out);
void coppiz_close(coppiz_handle *h);
const char *coppiz_append(coppiz_handle *h, const uint8_t *bytes, size_t len,
                          uint64_t ttl_ms, coppiz_id *out);
const char *coppiz_mark_stale(coppiz_handle *h, const coppiz_id *id);
const char *coppiz_set(coppiz_handle *h, const char *key, const char *value);
/* First visible data record strictly after (epoch,seq). Start at (0,0).
   out->seq == 0 means end. Copy data before the next call to coppiz_next or coppiz_close. */
const char *coppiz_next(coppiz_handle *h, uint64_t epoch, uint64_t seq,
                        uint32_t flags, coppiz_record *out);
#ifdef __cplusplus
}
#endif
#endif
