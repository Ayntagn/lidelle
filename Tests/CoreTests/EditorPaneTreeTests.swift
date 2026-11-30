import XCTest
import LiteEditCore

final class EditorPaneTreeTests: XCTestCase {
    func testNestedSplitsClampRatiosAndWrapFocusInVisualOrder() throws {
        var tree = EditorPaneTree()
        let initial = tree.focusedPaneID
        let document = DocumentID()
        let firstTab = tree.openDocument(document, in: nil, inNewTab: true) { _ in false }
        let right = try XCTUnwrap(tree.splitFocused(axis: .sideBySide))
        let bottom = try XCTUnwrap(tree.splitFocused(axis: .stacked))

        XCTAssertEqual(tree.allPanes.map(\.id), [initial, right, bottom])
        XCTAssertEqual(tree.focusedDocumentID, document)
        XCTAssertNotEqual(tree.focusedPane.activeTabID, firstTab)
        XCTAssertEqual(tree.referenceCount(for: document), 3)

        tree.setRatio(5, forSplitAt: [])
        tree.setRatio(-5, forSplitAt: [1])
        let before = tree.root
        tree.setRatio(0.45, forSplitAt: [0])
        tree.setRatio(0.45, forSplitAt: [1, 5])
        XCTAssertEqual(tree.root, before)
        guard case let .split(.sideBySide, horizontal, children) = tree.root,
              case let .split(.stacked, vertical, grandchildren) = children[1] else {
            return XCTFail("Expected a stacked split in the trailing branch")
        }
        XCTAssertEqual(horizontal, 0.85)
        XCTAssertEqual(vertical, 0.15)
        XCTAssertEqual(children.count, 2)
        XCTAssertEqual(grandchildren.count, 2)

        tree.focusNextPane()
        XCTAssertEqual(tree.focusedPaneID, initial)
        tree.focusPreviousPane()
        XCTAssertEqual(tree.focusedPaneID, bottom)
        tree.focusPreviousPane()
        XCTAssertEqual(tree.focusedPaneID, right)
    }

    func testOpeningOnlyReplacesLastReferenceToCleanUntitled() throws {
        var tree = EditorPaneTree()
        let placeholder = DocumentID()
        let first = tree.focusedPaneID
        let placeholderTab = tree.openDocument(placeholder, in: nil, inNewTab: true) { _ in false }
        let second = try XCTUnwrap(tree.splitFocused(axis: .sideBySide))
        let file = DocumentID()

        let fileTab = tree.openDocument(file, in: second, inNewTab: false) { $0 == placeholder }
        XCTAssertEqual(tree.pane(id: second)?.tabs.map(\.documentID), [placeholder, file])
        XCTAssertEqual(tree.referenceCount(for: placeholder), 2)

        tree.closeTab(try XCTUnwrap(tree.pane(id: second)?.tabs.first?.id), in: second)
        let replacement = tree.openDocument(file, in: first, inNewTab: false) { $0 == placeholder }
        XCTAssertEqual(tree.pane(id: first)?.tabs.map(\.documentID), [file])
        XCTAssertNotEqual(replacement, placeholderTab)
        XCTAssertEqual(tree.referencedDocumentIDs, [file])
        XCTAssertEqual(tree.openDocument(file, in: second, inNewTab: true) { _ in false }, fileTab)
    }

    func testClosingLastTabPromotesSiblingAndFocusesItsNearestPane() throws {
        var tree = EditorPaneTree()
        let document = DocumentID()
        let first = tree.focusedPaneID
        let firstTab = tree.openDocument(document, in: nil, inNewTab: true) { _ in false }
        let top = try XCTUnwrap(tree.splitFocused(axis: .sideBySide))
        let bottom = try XCTUnwrap(tree.splitFocused(axis: .stacked))
        tree.focusPane(first)
        tree.closeTab(firstTab, in: first)

        XCTAssertEqual(tree.allPanes.map(\.id), [top, bottom])
        XCTAssertEqual(tree.focusedPaneID, top)
        guard case .split(.stacked, _, _) = tree.root else {
            return XCTFail("Expected the surviving branch at the root")
        }
        tree.closePane(top)
        tree.closePane(bottom)
        XCTAssertEqual(tree.focusedPaneID, bottom)
        XCTAssertEqual(tree.referenceCount(for: document), 1)
        tree.closeTab(try XCTUnwrap(tree.focusedPane.activeTabID), in: bottom)
        XCTAssertEqual(tree.allPanes.map(\.id), [bottom])
        XCTAssertNil(tree.focusedDocumentID)
    }

    func testMergeKeepsFocusedTabAndAppendsUniqueDocumentsInVisualOrder() throws {
        var tree = EditorPaneTree()
        let shared = DocumentID()
        let firstOnly = DocumentID()
        let secondOnly = DocumentID()
        let thirdOnly = DocumentID()
        let first = tree.focusedPaneID
        _ = tree.openDocument(firstOnly, in: first, inNewTab: true) { _ in false }
        _ = tree.openDocument(shared, in: first, inNewTab: true) { _ in false }
        let second = try XCTUnwrap(tree.splitFocused(axis: .sideBySide))
        _ = tree.openDocument(secondOnly, in: second, inNewTab: true) { _ in false }
        let third = try XCTUnwrap(tree.splitFocused(axis: .stacked))
        let selected = tree.openDocument(thirdOnly, in: third, inNewTab: true) { _ in false }

        tree.mergeAllPanes()

        XCTAssertEqual(tree.allPanes.map(\.id), [third])
        XCTAssertEqual(tree.focusedPane.tabs.map(\.documentID), [secondOnly, thirdOnly, firstOnly, shared])
        XCTAssertEqual(tree.focusedPane.activeTabID, selected)
        XCTAssertEqual(tree.referenceCount(for: shared), 1)
    }

    func testTabTransferReordersCopiesAndSelectsExistingDuplicate() throws {
        var tree = EditorPaneTree()
        let source = tree.focusedPaneID
        let first = DocumentID()
        let second = DocumentID()
        let firstTab = tree.openDocument(first, in: source, inNewTab: true) { _ in false }
        let secondTab = tree.openDocument(second, in: source, inNewTab: true) { _ in false }
        tree.moveTab(firstTab, from: source, to: source, at: 2, copy: false)
        XCTAssertEqual(tree.focusedPane.tabs.map(\.id), [secondTab, firstTab])

        let target = try XCTUnwrap(tree.splitFocused(axis: .sideBySide))
        let copied = try XCTUnwrap(tree.focusedPane.activeTabID)
        tree.moveTab(secondTab, from: source, to: target, at: 0, copy: true)
        XCTAssertEqual(tree.focusedPane.tabs.map(\.documentID), [second])
        XCTAssertEqual(tree.referenceCount(for: second), 2)
        XCTAssertNotEqual(tree.focusedPane.tabs.first?.id, secondTab)
        tree.moveTab(firstTab, from: source, to: target, at: 0, copy: true)
        let copy = try XCTUnwrap(tree.focusedPane.activeTabID)
        XCTAssertNotEqual(copy, firstTab)
        XCTAssertEqual(tree.focusedPane.tabs.map(\.documentID), [first, second])
        XCTAssertEqual(tree.referenceCount(for: first), 2)
        tree.moveTab(firstTab, from: source, to: target, at: nil, copy: false)
        XCTAssertEqual(tree.focusedPane.activeTabID, copy)
        XCTAssertEqual(tree.referenceCount(for: first), 1)
        tree.moveTab(secondTab, from: source, to: target, at: nil, copy: false)
        XCTAssertEqual(tree.focusedPane.activeTabID, copied)
        XCTAssertEqual(tree.allPanes.map(\.id), [target])
        XCTAssertEqual(tree.referencedDocumentIDs, [first, second])
    }

    func testEdgeDropCreatesOrderedSplitForEachEdge() throws {
        let cases: [(edge: DropEdge, axis: SplitAxis, insertsFirst: Bool)] = [
            (.leading, .sideBySide, true), (.trailing, .sideBySide, false),
            (.top, .stacked, true), (.bottom, .stacked, false),
        ]
        for (edge, expectedAxis, insertsFirst) in cases {
            var tree = EditorPaneTree()
            let source = tree.focusedPaneID
            let document = DocumentID()
            let tab = tree.openDocument(document, in: source, inNewTab: true) { _ in false }
            let target = try XCTUnwrap(tree.splitFocused(axis: .sideBySide))

            tree.dropTabOnEdge(tab, from: source, onto: target, edge: edge, copy: false)

            XCTAssertEqual(tree.referenceCount(for: document), 2)
            guard case let .split(axis, ratio, children) = tree.root else {
                return XCTFail("Expected a split for \(edge)")
            }
            XCTAssertEqual(axis, expectedAxis)
            XCTAssertEqual(ratio, 0.5)
            let targetIndex = insertsFirst ? 1 : 0
            XCTAssertEqual(children[targetIndex], .leaf(try XCTUnwrap(tree.pane(id: target))))
            XCTAssertEqual(tree.focusedPane.activeTabID, tab)
            XCTAssertNil(tree.pane(id: source))
        }
    }
}
