import Foundation
import Testing
@testable import Sottomano

@MainActor
struct ConfigTests {
    private let folder: URL
    private let link: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sottomano-\(UUID().uuidString)")
        link = folder.appendingPathComponent("config/keymap.json")

        try FileManager.default.createDirectory(
            at: link.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    private func write(_ key: String, to url: URL, atomically: Bool = true) throws {
        let json = #"{"hotkey":{"key":"\#(key)","modifiers":["command"]},"entries":[]}"#

        try Data(json.utf8).write(to: url, options: atomically ? .atomic : [])
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 100 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func followsASymlinkPointedElsewhere() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }

        let files = FileManager.default
        let stores = ["a", "b", "c"].map { folder.appendingPathComponent("\($0).json") }
        for (store, key) in zip(stores, ["a", "b", "c"]) { try write(key, to: store) }
        try files.createSymbolicLink(at: link, withDestinationURL: stores[0])

        var keys: [String] = []
        let config = Config(url: link)
        _ = try config.load()
        config.watch { keys.append($0.hotkey.key) }

        // twice, since the first change could be seen by a watcher that is then lost
        for (store, expected) in [(stores[1], ["b"]), (stores[2], ["b", "c"])] {
            try files.removeItem(at: link)
            try files.createSymbolicLink(at: link, withDestinationURL: store)
            try await wait { keys == expected }
            #expect(keys == expected)
        }
    }

    @Test func followsAFileWrittenInPlaceAndReplaced() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }

        try write("a", to: link)

        var keys: [String] = []
        let config = Config(url: link)
        _ = try config.load()
        config.watch { keys.append($0.hotkey.key) }

        try write("b", to: link, atomically: false)
        try await wait { keys == ["b"] }
        #expect(keys == ["b"])

        try write("c", to: link)
        try await wait { keys == ["b", "c"] }
        #expect(keys == ["b", "c"])

        try write("d", to: link, atomically: false)
        try await wait { keys == ["b", "c", "d"] }
        #expect(keys == ["b", "c", "d"])
    }

    @Test func ignoresAnotherFileInTheFolder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }

        try write("a", to: link)

        var keys: [String] = []
        let config = Config(url: link)
        _ = try config.load()
        config.watch { keys.append($0.hotkey.key) }

        try write("b", to: link.deletingLastPathComponent().appendingPathComponent("emoji.json"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(keys.isEmpty)

        try write("c", to: link)
        try await wait { keys == ["c"] }
        #expect(keys == ["c"])
    }

    @Test func takesAKeymapWrittenBetweenLoadingAndWatching() throws {
        defer { try? FileManager.default.removeItem(at: folder) }

        try write("a", to: link)

        var keys: [String] = []
        let config = Config(url: link)
        _ = try config.load()

        try write("b", to: link)
        config.watch { keys.append($0.hotkey.key) }
        #expect(keys == ["b"])
    }
}
