import LiteEditCore

public typealias GitDiffCell = DiffCell
public typealias GitDiffRow = DiffRow

public extension GitDiffHunk {
    var sideBySideRows: [GitDiffRow] { presentation.sideBySideRows }
}
