import Foundation
import LiteEditCore
import XCTest

final class LocalPrefixPredictorTests: XCTestCase {
    func testPrefersExactCaseAndReturnsOnlyTheRemainingSuffix() throws {
        let (document, caret) = fixture("let notifypingLower = 1\nlet NotifyPingComplete = 2\nNotifyP|")
        let prediction = try XCTUnwrap(LocalPrefixPredictor.predict(in: document, at: caret))
        XCTAssertEqual(prediction.text, "ingComplete")
        XCTAssertEqual(prediction.insertionOffset, caret)
        XCTAssertEqual(prediction.prefixRange, NSRange(location: caret - 7, length: 7))
        XCTAssertEqual(prediction.source, .local)
        XCTAssertEqual(prediction.documentID, document.id)
        XCTAssertEqual(prediction.revision, document.revision)

        let (folded, foldedCaret) = fixture("func NotifyReady() {}\nnotifyr|")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: folded, at: foldedCaret)?.text, "eady")
    }

    func testNearbyAndFrequentlyUsedNamesRankFirst() {
        let padding = String(repeating: "// keep space between declarations\n", count: 160)
        let (nearby, nearCaret) = fixture("let setupOld = 1\n" + padding + "let setupNew = 2\nsetu|")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: nearby, at: nearCaret)?.text, "pNew")

        let (frequent, frequentCaret) = fixture("setupFirst setupFirst setupFirst setupLatter\nsetu|")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: frequent, at: frequentCaret)?.text, "pFirst")
    }

    func testRanksMembersAndExactReceiverAheadOfUnqualifiedNames() {
        let (document, caret) = fixture("other.prodValue()\nobj.projectToken()\nfunc profile() {}\nobj.p|")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: document, at: caret)?.text, "rojectToken")

        let (generic, genericCaret) = fixture("other.profileValue()\nfunc produce() {}\nunknown.pro|")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: generic, at: genericCaret)?.text, "fileValue")

        for accessor in ["->", "::"] {
            let (document, caret) = fixture("obj\(accessor)property\nobj\(accessor)p|", language: .cpp)
            XCTAssertEqual(LocalPrefixPredictor.predict(in: document, at: caret)?.text, "roperty")
        }
    }

    func testMatchesOpenTabsOfTheSameLanguageAndPrefersCurrentFile() {
        let (source, caret) = fixture("Strea|")
        let open = Document(content: "func StreamMessages() {}", language: .go)
        let unrelated = Document(content: "fn StreamDifferent() {}", language: .rust)
        XCTAssertNil(LocalPrefixPredictor.predict(in: source, at: caret, openDocuments: [unrelated]))
        XCTAssertEqual(LocalPrefixPredictor.predict(in: source, at: caret, openDocuments: [unrelated, open])?.text,
                       "mMessages")

        let (local, localCaret) = fixture("var StreamResults = 1\nStrea|")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: local, at: localCaret, openDocuments: [open])?.text, "mResults")

        let (member, memberCaret) = fixture("other.projectDiscovery()\nobj.pro|")
        let receiver = Document(content: "obj.projectSettings()", language: .go)
        XCTAssertEqual(LocalPrefixPredictor.predict(in: member, at: memberCaret, openDocuments: [receiver])?.text,
                       "jectSettings")
    }

    func testKeywordsAreFallbacksAndCurrentPartialIsExcluded() {
        let cases: [(DocumentLanguage, String, String)] = [
            (.go, "defer", "de"), (.swift, "guard", "gu"), (.rust, "match", "mat"),
            (.typescript, "interface", "interf"), (.javascript, "function", "func"),
            (.python, "finally", "fin"), (.c, "typedef", "typed"), (.cpp, "constexpr", "constex"),
        ]
        for (language, keyword, prefix) in cases {
            let (document, caret) = fixture(prefix + "|", language: language)
            XCTAssertEqual(LocalPrefixPredictor.predict(in: document, at: caret)?.text,
                           String(keyword.dropFirst(prefix.count)), language.displayName)
        }
        let (inCode, caret) = fixture("func defConfiguration() {}\ndef|")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: inCode, at: caret)?.text, "Configuration")

        let (js, jsCaret) = fixture("interf|", language: .javascript)
        XCTAssertNil(LocalPrefixPredictor.predict(in: js, at: jsCaret))
        let (c, cCaret) = fixture("namesp|", language: .c)
        XCTAssertNil(LocalPrefixPredictor.predict(in: c, at: cCaret))

        let (unmatched, unmatchedCaret) = fixture("Unique\nUnique|")
        XCTAssertNil(LocalPrefixPredictor.predict(in: unmatched, at: unmatchedCaret))
    }

    func testOnlyTriggersAtAnIdentifierEndAndSupportsUTF16() {
        for source in ["let tokenCount = 1\ntok|en", "let tokenCount = 1\nt|", "let tokenCount = 1\ntok| + 1"] {
            let (document, caret) = fixture(source)
            XCTAssertNil(LocalPrefixPredictor.predict(in: document, at: caret))
        }
        let (delimited, delimitedCaret) = fixture("let tokenCount = 1\ncall(tok|);\r\n")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: delimited, at: delimitedCaret)?.text, "enCount")
        XCTAssertNil(LocalPrefixPredictor.predict(in: delimited, at: delimitedCaret, allowsClosingDelimiters: false))

        let (unicode, unicodeCaret) = fixture("// 🙂\nlet 𐐀变量Total = 1\n𐐀变|  ")
        let prediction = LocalPrefixPredictor.predict(in: unicode, at: unicodeCaret)
        XCTAssertEqual(prediction?.text, "量Total")
        XCTAssertEqual(prediction?.prefixRange.length, 3)
    }

    func testConsumingPrefixMovesTheCaretAndPreservesIdentity() throws {
        let (document, caret) = fixture("func StreamMessages() {}\nStr|")
        let prediction = try XCTUnwrap(LocalPrefixPredictor.predict(in: document, at: caret))
        let consumed = try XCTUnwrap(prediction.consumingPrefix("ea"))
        XCTAssertEqual(consumed.text, "mMessages")
        XCTAssertEqual(consumed.insertionOffset, caret + 2)
        XCTAssertEqual(consumed.prefixRange, NSRange(location: caret - 3, length: 5))
        XCTAssertEqual(consumed.source, prediction.source)
        XCTAssertEqual(consumed.documentID, prediction.documentID)
        XCTAssertEqual(consumed.revision, prediction.revision + 1)
        XCTAssertNil(prediction.consumingPrefix("E"))
        XCTAssertNil(prediction.consumingPrefix(""))
        XCTAssertNil(prediction.consumingPrefix(prediction.text))
    }

    func testAcceptNextSegmentUsesCamelCaseSnakeCaseAndAcronyms() {
        let cases = ["PingComplete": "Ping", "_all_values": "_all", "token_count": "token",
                     "HTTPServer": "HTTP", "Value2ID": "Value2", "Done": "Done"]
        for (suffix, segment) in cases {
            let prediction = InlinePrediction(insertionOffset: 2, prefixRange: NSRange(location: 0, length: 2),
                                              text: suffix, source: .local, documentID: DocumentID(), revision: 0)
            XCTAssertEqual(prediction.nextWordSegment, segment)
        }
    }

    func testPredictionOnHundredThousandLinesStaysWithinBudget() {
        let line = "var unrelatedCounter = anotherValue + ignoredNumber\n"
        let (document, caret) = fixture(String(repeating: line, count: 99_998) + "func ProbeConnection() {}\nPro|")
        XCTAssertEqual(LocalPrefixPredictor.predict(in: document, at: caret)?.text, "beConnection")
        var samples: [UInt64] = []
        for _ in 0..<13 {
            let begin = DispatchTime.now().uptimeNanoseconds
            let prediction = LocalPrefixPredictor.predict(in: document, at: caret)
            samples.append(DispatchTime.now().uptimeNanoseconds - begin)
            XCTAssertEqual(prediction?.text, "beConnection")
        }
        let median = samples.sorted()[samples.count / 2]
        print("100,000-line local inline prediction median \(Double(median) / 1_000_000) ms")
        #if DEBUG
        XCTAssertLessThan(median, 10_000_000)
        #else
        XCTAssertLessThan(median, 1_000_000)
        #endif
    }

    private func fixture(_ marked: String, language: DocumentLanguage = .go) -> (Document, Int) {
        let text = marked as NSString
        let marker = text.range(of: "|")
        return (Document(content: text.replacingCharacters(in: marker, with: ""), language: language), marker.location)
    }
}
