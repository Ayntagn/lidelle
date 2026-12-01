extension LocalPrefixPredictor {
    static func keywords(for language: DocumentLanguage) -> [Substring] {
        let words: String
        switch language {
        case .go:
            words = "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var append cap clear close complex copy delete imag len make max min new panic print println real recover any comparable error false iota nil true"
        case .swift:
            words = "actor any as associatedtype async await break case catch class continue convenience defer deinit didSet do else enum extension fallthrough false fileprivate final for func get guard if import indirect init inout internal is isolated lazy let mutating nil nonisolated open operator override package private protocol public repeat required rethrows return self Self set some static struct subscript super switch throw throws true try typealias unowned var weak where while willSet Array Bool Dictionary Double Error Int Optional Result Set String UInt Void"
        case .rust:
            words = "as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while Option Result Some None Ok Err String Vec"
        case .typescript:
            words = "abstract any as async await bigint boolean break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function get if implements import in infer instanceof interface keyof let module namespace never new null number object of override package private protected public readonly require return satisfies set static string super switch symbol this throw true try type typeof undefined unknown var void while with yield Array Date Map Number Object Promise Set String"
        case .javascript:
            words = "as async await break case catch class const constructor continue debugger default delete do else export extends false finally for from function get if import in instanceof let new null of return set static super switch this throw true try typeof undefined var void while with yield Array Date Map Number Object Promise Set String"
        case .python:
            words = "and as assert async await break case class continue def del elif else except False finally for from global if import in is lambda match None nonlocal not or pass raise return True try while with yield abs all any bool dict enumerate filter float int isinstance len list map max min open print range set sorted str sum super tuple type zip"
        case .c, .objectiveC:
            words = "alignas alignof auto bool break case char const constexpr continue default do double else enum extern false float for goto if inline int long nullptr register restrict return short signed sizeof static static_assert struct switch thread_local true typedef typeof union unsigned void volatile while fprintf free malloc printf scanf size_t"
        case .cpp:
            words = "alignas alignof asm auto bool break case char class const consteval constexpr constinit continue default delete do double else enum explicit extern false float for friend goto if inline int long mutable namespace new noexcept nullptr operator private protected public register requires return short signed sizeof static struct switch template this throw true try typedef typename union unsigned using virtual void volatile while printf scanf size_t std string vector"
        case .java, .csharp, .kotlin:
            words = "abstract assert boolean break byte case catch char class const continue data default do double else enum extends false final finally float for foreach fun if implements import in int interface is long native new null object override package private protected public return sealed short static super switch synchronized this throw throws transient true try typeof using val var void volatile when while yield"
        case .ruby:
            words = "alias and begin break case class def defined do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield"
        case .lua:
            words = "and break do else elseif end false for function goto if in local nil not or repeat return then true until while ipairs pairs print require tonumber tostring type"
        case .zig:
            words = "align allowzero and anyframe anytype asm async await break catch comptime const continue defer else enum errdefer error export extern false fn for if inline noalias nosuspend null opaque or orelse packed pub resume return struct suspend switch test threadlocal true try union unreachable var volatile while"
        case .shell:
            words = "alias break case continue declare do done echo elif else esac eval exec exit export fi for function if local printf read readonly return select set shift source then trap typeset unset until while"
        case .sql:
            words = "alter and as asc between by case create cross delete desc distinct drop else end exists from full group having in inner insert into is join left limit not null offset on or order outer right select set table then union update values view when where with"
        case .json, .jsonc, .yaml, .toml, .hcl:
            words = "false null true"
        default:
            return []
        }
        return words.split(separator: " ")
    }
}
