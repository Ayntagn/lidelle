import CTreeSitter
import Foundation

struct TreeSitterCapture {
    let role: SyntaxTokenRole
    let priority: Int

    init?(name: String) {
        let kind = name.split(separator: ".", maxSplits: 1).first
        switch kind {
        case "variable": (role, priority) = name == "variable.parameter" ? (.parameter, 10) : (.variable, 0)
        case "property", "field": (role, priority) = (.property, 10)
        case "punctuation": (role, priority) = (.punctuation, 10)
        case "operator": (role, priority) = (.operatorToken, 10)
        case "type": (role, priority) = (.type, 20)
        case "constructor": (role, priority) = (.type, 15)
        case "constant": (role, priority) = (.constant, 25)
        case "number", "float": (role, priority) = (.number, 25)
        case "boolean": (role, priority) = (.boolean, 25)
        case "function", "method": (role, priority) = (.function, 30)
        case "attribute": (role, priority) = (.attribute, 40)
        case "keyword": (role, priority) = (.keyword, 40)
        case "string", "character":
            (role, priority) = name == "string.escape" ? (.escape, 60) : (.string, 50)
        case "comment": (role, priority) = (.comment, 50)
        case "escape": (role, priority) = (.escape, 60)
        case "embedded": (role, priority) = (.plain, 70)
        default: return nil
        }
    }
}

func utf16Range(of node: TSNode) -> NSRange {
    let start = Int(ts_node_start_byte(node)) / 2
    let end = Int(ts_node_end_byte(node)) / 2
    return NSRange(location: start, length: end - start)
}
