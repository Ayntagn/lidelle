#include "LiteEditGrammarTables.h"

#include <compression.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <zlib.h>

uint8_t *liteedit_decode_tables(const void *blob, size_t size,
                               const LiteEditTableHeader *expected, uint64_t *decode_nanos) {
    // The native image specifies the exact revision, ABI, layout and CRC.
    if (!blob || size < sizeof(*expected) || size - sizeof(*expected) != expected->encoded_size ||
        memcmp(blob, expected, sizeof(*expected)) != 0) {
        return NULL;
    }

    size_t capacity = (size_t)expected->decoded_size + 1;
    uint8_t *tables = malloc(capacity);
    if (!tables) return NULL;

    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    size_t decoded = compression_decode_buffer(tables, capacity, (const uint8_t *)blob + sizeof(*expected),
                                               expected->encoded_size, NULL, COMPRESSION_LZFSE);
    if (decode_nanos) *decode_nanos = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
    if (decoded != expected->decoded_size || crc32(0, tables, expected->decoded_size) != expected->crc32) {
        free(tables);
        return NULL;
    }
    return tables;
}
