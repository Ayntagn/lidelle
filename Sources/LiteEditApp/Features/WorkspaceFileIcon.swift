import Foundation

func workspaceFileIcon(_ url: URL) -> String {
    switch url.pathExtension.lowercased() {
    case "swift":                        return "swift"
    case "html", "htm":                  return "globe"
    case "css", "scss":                  return "paintbrush"
    case "json":                         return "curlybraces"
    case "md", "markdown":               return "doc.richtext"
    case "sh", "bash", "zsh":            return "terminal"
    case "png", "jpg", "jpeg", "gif":    return "photo"
    case "pdf":                          return "doc.fill"
    case "zip", "tar", "gz":             return "archivebox"
    case "js", "ts", "jsx", "tsx":       return "chevron.left.forwardslash.chevron.right"
    case "py":                           return "text.word.spacing"
    case "rs":                           return "gearshape.2"
    case "go":                           return "arrow.right.arrow.left"
    case "yml", "yaml", "toml":          return "list.bullet.indent"
    default:                             return "doc"
    }
}
