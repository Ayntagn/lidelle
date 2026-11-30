import Foundation

package enum DocumentLanguage: String, CaseIterable, Sendable {
    case swift, python, javascript, typescript, html, css, json, markdown
    case rust, go, c, cpp, java, ruby, shell, xml, yaml, sql, toml, plainText
    case jsonc, makefile, dockerfile, cmake, just, ini, diff
    case objectiveC = "objective-c"
    case kotlin, csharp, zig, lua, protobuf, graphql, hcl, nginx, scss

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
        case .jsonc:     return "JSON with Comments"
        case .makefile:  return "Makefile"
        case .dockerfile: return "Dockerfile"
        case .cmake:     return "CMake"
        case .just:      return "Justfile"
        case .ini:       return "INI"
        case .diff:      return "Diff"
        case .objectiveC: return "Objective-C"
        case .kotlin:    return "Kotlin"
        case .csharp:    return "C#"
        case .zig:       return "Zig"
        case .lua:       return "Lua"
        case .protobuf:  return "Protobuf"
        case .graphql:   return "GraphQL"
        case .hcl:       return "HCL"
        case .nginx:     return "Nginx"
        case .scss:      return "SCSS"
        }
    }

    package static func detect(for url: URL) -> DocumentLanguage {
        LanguageDetector.detect(fileURL: url).language
    }

    static func forExtension(_ pathExtension: String) -> DocumentLanguage? {
        switch pathExtension.lowercased() {
        case "swift":                          return .swift
        case "py", "pyw":                      return .python
        case "js", "jsx", "mjs", "cjs":       return .javascript
        case "ts", "tsx", "mts", "cts":        return .typescript
        case "html", "htm":                    return .html
        case "css", "less":                    return .css
        case "scss", "sass":                   return .scss
        case "json":                           return .json
        case "jsonc":                          return .jsonc
        case "md", "markdown", "mdx":          return .markdown
        case "rs":                             return .rust
        case "go":                             return .go
        case "c", "h":                         return .c
        case "cpp", "hpp", "cc", "cxx", "hxx", "hh", "c++", "h++": return .cpp
        case "m", "mm":                        return .objectiveC
        case "java":                           return .java
        case "kt", "kts":                      return .kotlin
        case "cs", "csx":                      return .csharp
        case "zig", "zon":                     return .zig
        case "rb", "ru", "gemspec", "rake":    return .ruby
        case "lua":                            return .lua
        case "sh", "bash", "zsh", "fish", "ksh", "bats": return .shell
        case "xml", "plist", "xsd", "xsl", "xslt", "svg": return .xml
        case "yml", "yaml":                    return .yaml
        case "sql":                            return .sql
        case "toml":                           return .toml
        case "mk", "mak":                      return .makefile
        case "dockerfile", "containerfile":    return .dockerfile
        case "cmake":                          return .cmake
        case "just":                           return .just
        case "ini", "cfg", "conf", "editorconfig", "desktop": return .ini
        case "diff", "patch":                  return .diff
        case "proto":                          return .protobuf
        case "graphql", "gql", "graphqls":     return .graphql
        case "hcl", "tf", "tfvars":            return .hcl
        case "nginx":                          return .nginx
        case "text", "txt", "log":             return .plainText
        default:                               return nil
        }
    }
}
