#ifndef LITEEDIT_GRAMMAR_TABLES_H
#define LITEEDIT_GRAMMAR_TABLES_H

#include <stddef.h>
#include <stdint.h>

// On-disk v1, little-endian. Offsets are relative to the decoded payload.
typedef struct {
    uint32_t offset;
    uint32_t size;
} LiteEditTableSection;

typedef struct {
    char magic[8];
    uint8_t revision[16]; // First 128 bits of SHA-256 of the vendored inputs.
    uint32_t abi;
    uint32_t decoded_size;
    uint32_t encoded_size;
    uint32_t crc32;
    LiteEditTableSection sections[4];
} LiteEditTableHeader;

_Static_assert(sizeof(LiteEditTableHeader) == 72, "Unexpected grammar header layout");
_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "Grammar tables are little-endian");

// Returns aligned, independently owned table storage on success.
uint8_t *liteedit_decode_tables(const void *blob, size_t size,
                               const LiteEditTableHeader *expected, uint64_t *decode_nanos);

#endif
