import Foundation

/// A first-letter/length index rejects most identifiers without allocating
/// strings. Candidate comparisons use the scanner's UTF-16 input directly.
struct LexerWordTable {
    private struct Entry {
        let units: [UInt16]
        let role: SyntaxTokenRole
    }
    private let buckets: [Int: [Entry]]

    private init(_ groups: [(String, SyntaxTokenRole)]) {
        var buckets: [Int: [Entry]] = [:]
        for (words, role) in groups {
            for word in words.split(separator: " ") {
                let units = Array(word.utf16)
                buckets[Self.key(units[0], units.count), default: []].append(Entry(units: units, role: role))
            }
        }
        self.buckets = buckets
    }

    private static func key(_ first: UInt16, _ count: Int) -> Int { count << 8 | Int(first) }

    static func role(of units: [UInt16], from start: Int, to end: Int, language: PilotLanguage) -> SyntaxTokenRole? {
        guard units[start] < 128, end - start <= 32 else { return nil }
        let table: LexerWordTable
        switch language {
        case .c: table = c
        case .jsonc: table = jsonc
        case .shell: table = shell
        }
        return table.buckets[key(units[start], end - start)]?.first {
            units[start..<end].elementsEqual($0.units)
        }?.role
    }

    private static let c = LexerWordTable([
        ("auto break case const continue default do else enum extern for goto if inline register restrict return sizeof static struct switch typedef union volatile while _Alignas _Alignof _Atomic _Generic _Noreturn _Static_assert _Thread_local alignas alignof constexpr static_assert thread_local typeof typeof_unqual", .keyword),
        ("bool char double float int long short signed unsigned void _Bool _Complex _Imaginary _BitInt size_t ptrdiff_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t intptr_t uintptr_t FILE", .type),
        ("true false", .boolean),
        ("NULL nullptr EOF", .constant),
    ])
    private static let jsonc = LexerWordTable([("true false", .boolean), ("null", .constant)])
    private static let shell = LexerWordTable([
        ("if then else elif fi for while until do done case esac in select function time coproc", .keyword),
        ("alias bg bind break builtin cd command compgen complete continue declare dirs disown echo enable eval exec exit export false fc fg getopts hash help history jobs kill let local logout mapfile popd printf pushd pwd read readarray readonly return set shift shopt source test times trap true type typeset ulimit umask unalias unset wait", .function),
    ])
}
