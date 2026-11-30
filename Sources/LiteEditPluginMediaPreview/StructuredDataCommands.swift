import LiteEditPluginAPI
import LiteEditWorkspaceUI
import LiteEditCore

package enum StructuredDataCommands {
    package static let pretty = CommandDescriptor(id: .prettyPrintJSON, title: "Format JSON (Pretty Print)", category: "Edit",
                                          keywords: ["indent", "prettify", "beautify"])
    package static let minify = CommandDescriptor(id: .minifyJSON, title: "Minify JSON", category: "Edit",
                                          keywords: ["compact", "compress"])
    package static let table = CommandDescriptor(id: .previewTable, title: "Preview Table", category: "View",
                                         keywords: ["CSV", "TSV", "spreadsheet"])
}
