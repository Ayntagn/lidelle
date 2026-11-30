import Foundation

public struct GitCommit: Equatable, Sendable {
    public let hash: String
    public let shortHash: String
    public let parentHashes: [String]
    public let author: String
    public let timestamp: Date
    public let refs: [String]
    public let subject: String
}

public enum GitHistory {
    public static func parse(_ data: Data) throws -> [GitCommit] {
        guard !data.isEmpty else { return [] }
        let fields = data.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        let size = 7
        guard data.last == 0, fields.count.isMultiple(of: size) else {
            throw GitError.malformedOutput("Incomplete commit history record.")
        }
        return try stride(from: fields.startIndex, to: fields.endIndex, by: size).map { index in
            let values = fields[index..<(index + size)].map { String(decoding: $0, as: UTF8.self) }
            let parents = values[2].split(separator: " ").map(String.init)
            guard isHex(values[0]), isHex(values[1]), parents.allSatisfy(isHex),
                  let seconds = Int64(values[4]) else {
                throw GitError.malformedOutput("Invalid commit history record.")
            }
            return GitCommit(hash: values[0], shortHash: values[1], parentHashes: parents,
                             author: values[3], timestamp: Date(timeIntervalSince1970: TimeInterval(seconds)),
                             refs: values[5].isEmpty ? [] : values[5].components(separatedBy: ", "), subject: values[6])
        }
    }

    static func isHex(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }
}

public struct GitCommitGraphLayout: Equatable, Sendable {
    /// Coordinates span half a row, from its top to the node or the node to its bottom.
    public struct Segment: Equatable, Sendable {
        public let startLane: Int
        public let endLane: Int
        public let colorIndex: Int
    }

    public struct Node: Equatable, Sendable {
        public let commit: GitCommit
        public let row: Int
        public let lane: Int
        public let colorIndex: Int
        public let incoming: [Segment]
        public let outgoing: [Segment]
    }

    public struct Edge: Equatable, Sendable {
        public let childHash: String
        public let parentHash: String
        public let childRow: Int
        public let parentRow: Int
        public let childLane: Int
        public let parentLane: Int
        public let colorIndex: Int
    }

    private struct Lane {
        let hash: String
        let color: Int
    }

    public let nodes: [Node]
    public let edges: [Edge]
    public let laneCount: Int

    /// Commits are ordered topologically from descendants to ancestors.
    public init(commits: [GitCommit]) {
        let rows = Dictionary(commits.enumerated().map { ($0.element.hash, $0.offset) },
                              uniquingKeysWith: { first, _ in first })
        var nodes: [Node] = []
        var edges: [Edge] = []
        var lanes: [Lane?] = []
        var nextColor = 0

        func allocate(_ lane: Lane) -> Int {
            if let index = lanes.firstIndex(where: { $0 == nil }) {
                lanes[index] = lane
                return index
            }
            lanes.append(lane)
            return lanes.count - 1
        }

        func continuationSegments(excluding excluded: Int? = nil) -> [Segment] {
            lanes.enumerated().compactMap { index, lane in
                guard let lane, index != excluded else { return nil }
                return Segment(startLane: index, endLane: index, colorIndex: lane.color)
            }
        }

        for (row, commit) in commits.enumerated() {
            let incoming = continuationSegments()
            let nodeLane: Int
            let nodeColor: Int
            if let index = lanes.firstIndex(where: { $0?.hash == commit.hash }), let existing = lanes[index] {
                nodeLane = index
                nodeColor = existing.color
            } else {
                nodeColor = nextColor
                nextColor += 1
                nodeLane = allocate(Lane(hash: commit.hash, color: nodeColor))
            }
            var outgoing = continuationSegments(excluding: nodeLane)
            lanes[nodeLane] = nil
            for (parentIndex, parent) in commit.parentHashes.enumerated() {
                guard let parentRow = rows[parent], parentRow > row else { continue }
                let parentLane: Int
                let parentColor: Int
                if let index = lanes.firstIndex(where: { $0?.hash == parent }), let existing = lanes[index] {
                    parentLane = index
                    parentColor = existing.color
                } else if parentIndex == 0 {
                    parentLane = nodeLane
                    parentColor = nodeColor
                    lanes[nodeLane] = Lane(hash: parent, color: parentColor)
                } else {
                    parentColor = nextColor
                    nextColor += 1
                    parentLane = allocate(Lane(hash: parent, color: parentColor))
                }
                outgoing.append(Segment(startLane: nodeLane, endLane: parentLane, colorIndex: parentColor))
                edges.append(Edge(childHash: commit.hash, parentHash: parent, childRow: row, parentRow: parentRow,
                                  childLane: nodeLane, parentLane: parentLane, colorIndex: parentColor))
            }
            nodes.append(Node(commit: commit, row: row, lane: nodeLane, colorIndex: nodeColor,
                              incoming: incoming, outgoing: outgoing))
        }

        self.nodes = nodes
        self.edges = edges
        laneCount = lanes.count
    }
}
