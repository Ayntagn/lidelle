#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

case "${1-}" in
  ""|--check) ;;
  *) echo "Usage: $0 [--check]" >&2; exit 2 ;;
esac

work="$(mktemp -d "${TMPDIR:-/tmp}/lite-grammar-tables.XXXXXX")"
trap 'rm -rf "$work"' EXIT

generate() {
  local name="$1" source="$2"
  shift 2
  local resource="Sources/LiteEditSyntax/GrammarTables/$name.lzfse"
  local metadata="$source/liteedit_tables.inc"
  local digest
  digest="$(cat "$source/parser.c" "$source/scanner.c" "$source/tree_sitter/parser.h" "$@" | shasum -a 256 | cut -c1-32)"
  xcrun clang -std=c11 -include stdalign.h -I"$source" -ISources/CLiteEditGrammarSupport/include \
    "-DLITEEDIT_PARSER_SOURCE=\"$PWD/$source/parser.c\"" \
    Scripts/export-grammar-tables.c "$source/scanner.c" -lcompression -lz -o "$work/export"
  "$work/export" "$digest" "$work/tables.lzfse" "$work/tables.inc"
  if [[ "$mode" == --check ]]; then
    cmp "$work/tables.lzfse" "$resource"
    cmp "$work/tables.inc" "$metadata"
  else
    cp "$work/tables.lzfse" "$resource"
    cp "$work/tables.inc" "$metadata"
  fi
}

mode="${1-}"
generate swift Vendor/tree-sitter-swift/src
generate typescript Vendor/tree-sitter-typescript/typescript/src Vendor/tree-sitter-typescript/common/scanner.h
generate tsx Vendor/tree-sitter-typescript/tsx/src Vendor/tree-sitter-typescript/common/scanner.h
