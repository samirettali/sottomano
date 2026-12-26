import Foundation
import Testing
@testable import Sottomano

@MainActor
struct DictationsTests {
    /// An application whose executable is a script answering `history list`.
    private func app(answering json: String, knowsTheCommand: Bool = true) throws -> URL {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        let executable = macOS.appendingPathComponent("Fake")

        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n[ \"$*\" = 'history list --json' ] || exit 64\ncat <<'END'\n\(json)\nEND\n".utf8)
            .write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        var info: [String: Any] = ["CFBundleExecutable": "Fake"]
        info["SottovoceHistoryCommand"] = knowsTheCommand ? true : nil
        try (info as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))

        return app
    }

    @Test func aDictationIsARowWithItsWholeText() throws {
        let id = UUID()
        let app = try app(answering: #"[{"id":"\#(id)","text":"una riga\ne un'altra","date":"2026-12-26T19:55:45Z"}]"#)
        defer { try? FileManager.default.removeItem(at: app) }

        let choice = try #require(try Dictations.choices(from: app).first)

        #expect(choice.value == "una riga\ne un'altra")
        #expect(choice.name == "una riga e un'altra")
        #expect(choice.dictation == id)
    }

    @Test func anEmptyHistoryIsSaidRatherThanShown() throws {
        let app = try app(answering: "[]")
        defer { try? FileManager.default.removeItem(at: app) }

        #expect(throws: Dictations.Problem.empty) { try Dictations.choices(from: app) }
    }

    @Test func aVersionWithoutTheCommandIsNeverRun() throws {
        let app = try app(answering: "[]", knowsTheCommand: false)
        defer { try? FileManager.default.removeItem(at: app) }

        #expect(throws: Dictations.Problem.tooOld) { try Dictations.choices(from: app) }
    }
}
