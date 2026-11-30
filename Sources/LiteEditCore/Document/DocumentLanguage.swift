import Foundation

package enum DocumentLanguage: String, CaseIterable, Sendable {
    case swift, python, javascript, typescript, html, css, json, markdown
    case rust, go, c, cpp, java, ruby, shell, xml, yaml, sql, toml, plainText

    package var displayName: String {
        switch self {
        case .swift:      return "Swift"
        case .python:     return "Python"
        case .javascript: return "JavaScript"
        case .typescript: return "TypeScript"
        case .html:       return "HTML"
        case .css:        return "CSS"
        case .json:       return "JSON"
        case .markdown:   return "Markdown"
        case .rust:       return "Rust"
        case .go:         return "Go"
        case .c:          return "C"
        case .cpp:        return "C++"
        case .java:       return "Java"
        case .ruby:       return "Ruby"
        case .shell:      return "Shell"
        case .xml:        return "XML"
        case .yaml:       return "YAML"
        case .sql:        return "SQL"
        case .toml:       return "TOML"
        case .plainText:  return "Plain Text"
        }
    }

    package static func detect(for url: URL) -> DocumentLanguage {
        switch url.pathExtension.lowercased() {
        case "swift":                          return .swift
        case "py", "pyw":                      return .python
        case "js", "jsx", "mjs", "cjs":       return .javascript
        case "ts", "tsx":                      return .typescript
        case "html", "htm":                    return .html
        case "css", "scss", "less":            return .css
        case "json":                           return .json
        case "md", "markdown":                 return .markdown
        case "rs":                             return .rust
        case "go":                             return .go
        case "c", "h":                         return .c
        case "cpp", "hpp", "cc", "cxx", "hxx": return .cpp
        case "java":                           return .java
        case "rb":                             return .ruby
        case "sh", "bash", "zsh", "fish":      return .shell
        case "xml", "plist":                   return .xml
        case "yml", "yaml":                    return .yaml
        case "sql":                            return .sql
        case "toml":                           return .toml
        default:                               return .plainText
        }
    }
}
