import Foundation
import LiteEditCore

/// A first-letter/length index rejects most identifiers without allocating
/// strings. Candidate comparisons use the scanner's UTF-16 input directly.
struct LexerWordTable {
    private struct Entry {
        let units: [UInt16]
        let role: SyntaxTokenRole
    }
    private let buckets: [Int: [Entry]]
    private let caseInsensitive: Bool

    private init(_ groups: [(String, SyntaxTokenRole)], caseInsensitive: Bool = false) {
        var buckets: [Int: [Entry]] = [:]
        for (words, role) in groups {
            for word in words.split(separator: " ") {
                let units = Array(word.utf16)
                buckets[Self.key(units[0], units.count), default: []].append(Entry(units: units, role: role))
            }
        }
        self.buckets = buckets
        self.caseInsensitive = caseInsensitive
    }

    private static func key(_ first: UInt16, _ count: Int) -> Int { count << 8 | Int(first) }

    static func role(of units: [UInt16], from start: Int, to end: Int, language: DocumentLanguage) -> SyntaxTokenRole? {
        guard units[start] < 128, end - start <= 32 else { return nil }
        let table: LexerWordTable
        switch language {
        case .c: table = c
        case .cpp: return cpp.role(of: units, from: start, to: end) ?? c.role(of: units, from: start, to: end)
        case .objectiveC: return objectiveC.role(of: units, from: start, to: end) ?? c.role(of: units, from: start, to: end)
        case .json, .jsonc: table = jsonc
        case .shell: table = shell
        case .java: table = java
        case .kotlin: table = kotlin
        case .csharp: table = csharp
        case .zig: table = zig
        case .javascript: table = javascript
        case .typescript: return typescript.role(of: units, from: start, to: end) ?? javascript.role(of: units, from: start, to: end)
        case .ruby: table = ruby
        case .lua: table = lua
        case .cmake: table = cmake
        case .yaml, .toml, .ini: table = config
        case .sql: table = sql
        case .protobuf: table = protobuf
        case .graphql: table = graphql
        case .hcl: table = hcl
        case .nginx: table = nginx
        case .swift: table = swift
        case .go: table = go
        case .rust: table = rust
        case .python: table = python
        case .makefile, .just: table = make
        default: return nil
        }
        return table.role(of: units, from: start, to: end)
    }

    private func role(of units: [UInt16], from start: Int, to end: Int) -> SyntaxTokenRole? {
        if caseInsensitive {
            return buckets[Self.key(Self.lowercase(units[start]), end - start)]?.first { entry in
                zip(units[start..<end], entry.units).allSatisfy { Self.lowercase($0) == $1 }
            }?.role
        }
        return buckets[Self.key(units[start], end - start)]?.first { units[start..<end].elementsEqual($0.units) }?.role
    }

    private static func lowercase(_ unit: UInt16) -> UInt16 { (65...90).contains(unit) ? unit | 32 : unit }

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
    private static let cpp = LexerWordTable([
        ("class concept decltype co_await co_return co_yield consteval constinit delete explicit export friend mutable namespace new noexcept operator private protected public requires template this throw try catch typename using virtual override final dynamic_cast static_cast reinterpret_cast const_cast", .keyword),
        ("wchar_t char8_t char16_t char32_t string vector array optional variant tuple span", .type),
    ])
    private static let objectiveC = LexerWordTable([
        ("interface implementation protocol end property synthesize dynamic selector encode synchronized autoreleasepool try catch finally throw class public private protected package optional required import", .keyword),
        ("id SEL Class IMP BOOL NSInteger NSUInteger NSObject NSString NSArray NSDictionary NSNumber NSError NSRange instancetype", .type),
        ("YES NO", .boolean), ("nil Nil self super", .constant),
    ])
    private static let java = LexerWordTable([
        ("abstract assert break case catch class const continue default do else enum exports extends final finally for goto if implements import instanceof interface module native new non-sealed open opens package permits private protected public record requires return sealed static strictfp super switch synchronized this throw throws transient try uses var void volatile while yield", .keyword),
        ("boolean byte char double float int long short String Object Integer Optional List Map Set Exception", .type),
        ("true false", .boolean), ("null", .constant),
    ])
    private static let kotlin = LexerWordTable([
        ("actual abstract annotation as break by catch class companion const constructor continue crossinline data delegate do else enum expect external final finally for fun get if import in infix init inline inner interface internal is lateinit noinline object open operator out override package private protected public reified return sealed set suspend super tailrec this throw try typealias val var vararg when where while", .keyword),
        ("Any Unit Nothing Boolean Byte Short Int Long Float Double Char String List Map Set Array", .type),
        ("true false", .boolean), ("null", .constant),
    ])
    private static let csharp = LexerWordTable([
        ("abstract as async await base break case catch checked class const continue default delegate do else enum event explicit extern finally fixed for foreach from get goto if implicit in init interface internal is lock namespace new operator out override params partial private protected public readonly record ref required return sealed set static struct switch this throw try typeof unchecked unsafe using var virtual void volatile where while with yield", .keyword),
        ("bool byte char decimal double dynamic float int long object sbyte short string uint ulong ushort Task Type String Object", .type),
        ("true false", .boolean), ("null", .constant),
    ])
    private static let zig = LexerWordTable([
        ("addrspace align allowzero and anyframe anytype asm async await break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline noalias noinline nosuspend opaque or orelse packed pub resume return linksection struct suspend switch test threadlocal try union unreachable usingnamespace var volatile while", .keyword),
        ("bool void u8 u16 u32 u64 u128 usize i8 i16 i32 i64 i128 isize f16 f32 f64 f80 f128 comptime_int comptime_float", .type),
        ("true false", .boolean), ("null undefined", .constant),
    ])
    private static let javascript = LexerWordTable([
        ("as async await break case catch class const continue debugger default delete do else export extends finally for from function get if import in instanceof let new of return set static super switch this throw try typeof var void while with yield", .keyword),
        ("Array BigInt Boolean Date Error Function Map Number Object Promise RegExp Set String Symbol WeakMap WeakSet", .type),
        ("true false", .boolean), ("Infinity NaN null undefined", .constant),
    ])
    private static let typescript = LexerWordTable([
        ("abstract accessor asserts declare enum implements infer interface is keyof module namespace override private protected public readonly satisfies type unique", .keyword),
        ("any bigint boolean never number object string symbol unknown", .type),
    ])
    private static let ruby = LexerWordTable([
        ("alias and begin break case class def defined do else elsif end ensure for if in module next not or redo rescue retry return self super then undef unless until when while yield BEGIN END", .keyword),
        ("true false", .boolean), ("nil", .constant),
    ])
    private static let lua = LexerWordTable([
        ("and break do else elseif end for function goto if in local not or repeat return then until while", .keyword),
        ("assert error ipairs next pairs pcall print rawequal rawget rawlen rawset require select setmetatable getmetatable tonumber tostring type xpcall", .function),
        ("true false", .boolean), ("nil", .constant),
    ])
    private static let cmake = LexerWordTable([
        ("if elseif else endif foreach endforeach while endwhile function endfunction macro endmacro return break continue set unset include project cmake_minimum_required add_executable add_library target_link_libraries target_include_directories find_package message install", .function),
        ("public private interface static shared module cache parent_scope required", .keyword),
        ("on off true false yes no", .boolean),
    ], caseInsensitive: true)
    private static let config = LexerWordTable([("true false yes no on off", .boolean), ("null nil none", .constant)], caseInsensitive: true)
    private static let sql = LexerWordTable([
        ("add all alter and as asc begin between by case check column commit create cross default delete desc distinct drop else end exists explain foreign from full group having if in index inner insert into is join left like limit not offset on or order outer over partition primary references returning right rollback select set table then truncate union unique update using values view when where window with", .keyword),
        ("bigint blob boolean char date decimal double float int integer json jsonb numeric real smallint text time timestamp varchar", .type),
        ("true false", .boolean), ("null", .constant),
    ], caseInsensitive: true)
    private static let protobuf = LexerWordTable([
        ("syntax edition import public weak package option message enum extend service rpc returns stream oneof map repeated required optional reserved to extensions", .keyword),
        ("double float int32 int64 uint32 uint64 sint32 sint64 fixed32 fixed64 sfixed32 sfixed64 bool string bytes", .type),
        ("true false", .boolean),
    ])
    private static let graphql = LexerWordTable([
        ("query mutation subscription fragment on schema scalar type interface union enum input extend directive implements repeatable", .keyword),
        ("Int Float String Boolean ID", .type), ("true false", .boolean), ("null", .constant),
    ])
    private static let hcl = LexerWordTable([
        ("terraform provider variable locals data resource module output moved import check for in if", .keyword),
        ("any bool number string list map object set tuple", .type), ("true false", .boolean), ("null", .constant),
    ])
    private static let nginx = LexerWordTable([
        ("server http events stream upstream location map types include listen server_name proxy_pass root alias index try_files return rewrite access_log error_log proxy_set_header worker_processes worker_connections ssl_certificate ssl_certificate_key", .keyword),
        ("on off", .boolean),
    ])
    private static let swift = LexerWordTable([
        ("actor any as associatedtype async await break case catch class continue default defer deinit do else enum extension fallthrough fileprivate for func guard if import in init internal is let mutating open operator private protocol public repeat rethrows return self Self some static struct subscript super switch throw throws try typealias var where while", .keyword),
        ("Array Bool Character Data Date Dictionary Double Float Int Optional Result Set String UInt URL Void", .type),
        ("true false", .boolean), ("nil", .constant),
    ])
    private static let go = LexerWordTable([
        ("break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var", .keyword),
        ("any bool byte comparable error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr", .type),
        ("true false", .boolean), ("nil iota", .constant),
    ])
    private static let rust = LexerWordTable([
        ("as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return Self self static struct super trait type unsafe use where while", .keyword),
        ("bool char str f32 f64 i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize String Vec Option Result Box", .type),
        ("true false", .boolean),
    ])
    private static let python = LexerWordTable([
        ("and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield", .keyword),
        ("bool bytes dict float int list object set str tuple type", .type), ("True False", .boolean), ("None", .constant),
    ])
    private static let make = LexerWordTable([
        ("include define endef ifeq ifneq ifdef ifndef else endif export unexport override private undefine set alias import mod", .keyword),
    ])
}
