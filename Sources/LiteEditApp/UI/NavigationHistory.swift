struct NavigationHistory {
    struct Location: Equatable {
        let tab: TabID
        let offset: Int
    }

    private var locations: [Location] = []
    private var index = -1
    private let capacity = 100

    var current: Location? { index >= 0 ? locations[index] : nil }
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index + 1 < locations.count }

    mutating func record(_ location: Location) {
        guard current != location else { return }
        locations.removeSubrange((index + 1)..<locations.count)
        locations.append(location)
        if locations.count > capacity { locations.removeFirst() }
        index = locations.count - 1
    }

    mutating func updateCurrent(_ location: Location) {
        guard current?.tab == location.tab else { return }
        locations[index] = location
    }

    mutating func remove(_ tab: TabID) {
        guard index >= 0 else {
            locations.removeAll { $0.tab == tab }
            return
        }
        let preceding = locations[..<index].filter { $0.tab != tab }.count
        let removedCurrent = locations[index].tab == tab
        locations.removeAll { $0.tab == tab }
        index = removedCurrent ? preceding - 1 : preceding
    }

    mutating func goBack() -> Location? {
        guard canGoBack else { return nil }
        index -= 1
        return current
    }

    mutating func goForward() -> Location? {
        guard canGoForward else { return nil }
        index += 1
        return current
    }
}
