#include <stdlib.h>

// Included after the generated parser's private ABI header. Both allocations
// stay live along with the dylib that provides the lexer and scanner.
static inline const TSLanguage *liteedit_language_with_tables(
    const TSLanguage *language, const void *blob, size_t size,
    const LiteEditTableHeader *expected, uint64_t *decode_nanos
) {
    TSLanguage *external = malloc(sizeof(*external));
    if (!external) return NULL;
    const uint8_t *tables = liteedit_decode_tables(blob, size, expected, decode_nanos);
    if (!tables) {
        free(external);
        return NULL;
    }
    *external = *language;
    const LiteEditTableSection *sections = expected->sections;
    external->parse_table = (const uint16_t *)(tables + sections[0].offset);
    external->small_parse_table = (const uint16_t *)(tables + sections[1].offset);
    external->small_parse_table_map = (const uint32_t *)(tables + sections[2].offset);
    external->parse_actions = (const TSParseActionEntry *)(tables + sections[3].offset);
    return external;
}
