import LiteEditCore

enum StructuredDataCommands {
    static let pretty = CommandDescriptor(id: .prettyPrintJSON, title: "Format JSON (Pretty Print)", category: "Edit",
                                          keywords: ["indent", "prettify", "beautify"])
    static let minify = CommandDescriptor(id: .minifyJSON, title: "Minify JSON", category: "Edit",
                                          keywords: ["compact", "compress"])
    static let table = CommandDescriptor(id: .previewTable, title: "Preview Table", category: "View",
                                         keywords: ["CSV", "TSV", "spreadsheet"])
}

extension CommandID {
    static let prettyPrintJSON = CommandID("prettyPrintJSON")
    static let minifyJSON = CommandID("minifyJSON")
    static let previewTable = CommandID("previewTable")
}
