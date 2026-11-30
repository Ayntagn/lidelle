import LiteEditCore

public typealias GitLineChangeKind = LineChangeKind
public typealias GitLineChangeMarker = LineChangeMarker

extension GitFileDiff {
    public var lineChanges: [GitLineChangeMarker] {
        var markers: [GitLineChangeMarker] = []
        for hunk in hunks {
            var nextLine = hunk.newStart + (hunk.newCount == 0 ? 1 : 0)
            var removed = 0
            var inserted = 0
            for line in hunk.lines {
                switch line.kind {
                case .context:
                    GitLineChangeMarker.appendChange(at: nextLine - inserted, removed: removed, inserted: inserted, to: &markers)
                    removed = 0
                    inserted = 0
                    nextLine += 1
                case .deletion: removed += 1
                case .addition:
                    inserted += 1
                    nextLine += 1
                case .noNewline: break
                }
            }
            GitLineChangeMarker.appendChange(at: nextLine - inserted, removed: removed, inserted: inserted, to: &markers)
        }
        return markers
    }
}
