import AppKit
import Testing
@testable import Sottomano

@MainActor
struct PasteboardLoanTests {
    private let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// Fills a private pasteboard, lends it and puts back what was there.
    private func roundTrip(_ fill: (NSPasteboard) -> Void, check: (NSPasteboard) throws -> Void) rethrows {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        board.clearContents()
        fill(board)

        let loan = PasteboardLoan(board)
        loan.giveBack(loan.lend("lent"))

        try check(board)
    }

    @Test func textComesBackMarkedTransient() {
        roundTrip { $0.setString("hello", forType: .string) } check: { board in
            #expect(board.string(forType: .string) == "hello")
            #expect(board.types?.contains(transient) == true)
        }
    }

    @Test func pictureComesBack() throws {
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let tiff = try #require(image.tiffRepresentation)

        roundTrip { $0.setData(tiff, forType: .tiff) } check: { board in
            #expect(board.data(forType: .tiff) == tiff)
            #expect(board.string(forType: .string) == nil)
        }
    }

    @Test func everyFileComesBack() {
        let files = [URL(fileURLWithPath: "/etc/hosts"), URL(fileURLWithPath: "/etc/shells")]

        roundTrip { $0.writeObjects(files.map { $0 as NSURL }) } check: { board in
            #expect(board.readObjects(forClasses: [NSURL.self]) as? [URL] == files)
        }
    }

    @Test func concealedMarkerSurvives() {
        roundTrip {
            $0.setString("secret", forType: .string)
            $0.setString("", forType: concealed)
        } check: { board in
            #expect(board.string(forType: .string) == "secret")
            #expect(board.types?.contains(concealed) == true)
        }
    }

    @Test func emptyPasteboardStaysEmpty() {
        roundTrip { _ in } check: { board in
            #expect(board.string(forType: .string) == nil)
        }
    }

    private func withBoard(_ body: (NSPasteboard) -> Void) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        board.clearContents()
        board.setString("original", forType: .string)
        body(board)
    }

    private func copy(_ text: String, to board: NSPasteboard) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    @Test func overlappingLoansRestoreTheOriginal() {
        withBoard { board in
            let loan = PasteboardLoan(board)
            let first = loan.lend("one")
            let second = loan.lend("two")

            loan.giveBack(first)
            #expect(board.string(forType: .string) == "two")

            loan.giveBack(second)
            #expect(board.string(forType: .string) == "original")
        }
    }

    @Test func aCopyMadeDuringALoanWins() {
        withBoard { board in
            let loan = PasteboardLoan(board)
            let lent = loan.lend("one")
            copy("newer", to: board)
            loan.giveBack(lent)

            #expect(board.string(forType: .string) == "newer")
        }
    }

    @Test func aCopyMadeBetweenLoansBecomesTheOriginal() {
        withBoard { board in
            let loan = PasteboardLoan(board)
            _ = loan.lend("one")
            copy("newer", to: board)
            loan.giveBack(loan.lend("two"))

            #expect(board.string(forType: .string) == "newer")
        }
    }

    @Test func slowTypesAreSkippedOnceTheBudgetIsSpent() {
        withBoard { board in
            let slow = NSPasteboard.PasteboardType("com.samirettali.test-slow")
            let last = NSPasteboard.PasteboardType("com.samirettali.test-last")
            let provider = SlowProvider()
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [slow, last])
            item.setString("text", forType: .string)
            item.setString("file:///etc/hosts", forType: .fileURL)
            item.setString("", forType: concealed)
            board.clearContents()
            board.writeObjects([item])

            PasteboardSnapshot(of: board, budget: 0.05).restore(to: board)

            #expect(board.string(forType: .string) == "text")
            #expect(board.types?.contains(concealed) == true)
            #expect(board.types?.contains(.fileURL) == true)
            #expect(board.types?.contains(slow) == true)
            #expect(board.types?.contains(last) == false)
        }
    }

    /// The history records a copy once, however many times it is restored, and
    /// also when the first it sees of it is the restored one.
    @Test func aRestoredCopyIsNewOnlyWhenItWasNotSeen() {
        withBoard { board in
            let loan = PasteboardLoan(board)
            var seen = -1

            let first = loan.lend("one")
            #expect(!Clipboard.isNew(board, lastOrigin: &seen))
            loan.giveBack(first)
            #expect(Clipboard.isNew(board, lastOrigin: &seen))

            loan.giveBack(loan.lend("two"))
            #expect(!Clipboard.isNew(board, lastOrigin: &seen))

            copy("newer", to: board)
            #expect(Clipboard.isNew(board, lastOrigin: &seen))
        }
    }

    @Test func whatAPasteWritesIsToldFromACopy() {
        withBoard { board in
            let loan = PasteboardLoan(board)
            #expect(!Clipboard.isFromPaste(board))

            let lent = loan.lend("one")
            #expect(Clipboard.isFromPaste(board))

            loan.giveBack(lent)
            #expect(Clipboard.isFromPaste(board))

            copy("newer", to: board)
            #expect(!Clipboard.isFromPaste(board))
        }
    }

    @Test func aRestoredSecretIsNeverNew() {
        withBoard { board in
            board.setString("", forType: concealed)
            let loan = PasteboardLoan(board)
            loan.giveBack(loan.lend("one"))
            var seen = -1

            #expect(!Clipboard.isNew(board, lastOrigin: &seen))
        }
    }
}

private final class SlowProvider: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(_: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        Thread.sleep(forTimeInterval: 0.1)
        item.setData(Data([1]), forType: type)
    }
}
