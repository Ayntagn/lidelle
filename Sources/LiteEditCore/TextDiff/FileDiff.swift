public enum DiffLineKind: Equatable, Sendable {
    case context, addition, deletion, noNewline
}

package struct DiffLine: Sendable {
    package let kind: DiffLineKind
    package let text: String
    package let oldLineNumber: Int?
    package let newLineNumber: Int?

    package init(kind: DiffLineKind, text: String, oldLineNumber: Int?, newLineNumber: Int?) {
        self.kind = kind
        self.text = text
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
    }
}

package struct DiffHunk: Sendable {
    package let oldStart: Int
    package let oldCount: Int
    package let newStart: Int
    package let newCount: Int
    package let heading: String?
    package let lines: [DiffLine]

    package init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int,
                 heading: String? = nil, lines: [DiffLine]) {
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.heading = heading
        self.lines = lines
    }
}

package struct FileDiff: Sendable {
    package let oldPath: String?
    package let newPath: String?
    package let hunks: [DiffHunk]
    package let isBinary: Bool

    package init(oldPath: String?, newPath: String?, hunks: [DiffHunk], isBinary: Bool = false) {
        self.oldPath = oldPath
        self.newPath = newPath
        self.hunks = hunks
        self.isBinary = isBinary
    }
}
