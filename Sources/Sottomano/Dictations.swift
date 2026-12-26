import AppKit

/// What was dictated, as Sottovoce keeps it. Sottovoce owns the list: it is
/// asked for on every open, and a row removed here is removed there.
@MainActor
enum Dictations {
    enum Problem: Error {
        case notInstalled, tooOld, failed, empty

        var message: String {
            switch self {
            case .notInstalled: "Sottovoce is not installed"
            case .tooOld: "this version of Sottovoce cannot list its dictations"
            case .failed: "Sottovoce did not answer"
            case .empty: "no saved dictations, turn on the history in Sottovoce"
            }
        }
    }

    private struct Record: Decodable {
        var id: UUID
        var text: String
        var date: Date
    }

    /// Sottovoce can keep them all, and the list is matched again on every
    /// key. The older ones are found in its own search.
    static let limit = 500

    private static let bundle = "com.samirettali.sottovoce"

    /// The copy that is running, when one is: LaunchServices also knows builds
    /// in `dist/` and may answer with one of those.
    private static var app: URL? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.bundleURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    }

    static func choices() throws -> [Choice] {
        guard let app else { throw Problem.notInstalled }

        return try choices(from: app)
    }

    static func choices(from app: URL) throws -> [Choice] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let answer = try run(["list", "--json"], in: app)

        guard let records = try? decoder.decode([Record].self, from: answer) else {
            throw Problem.failed
        }

        guard !records.isEmpty else { throw Problem.empty }

        return records.prefix(limit).map { record in
            var choice = Clipboard.choice(text: record.text, at: record.date)
            choice.dictation = record.id

            return choice
        }
    }

    static func remove(_ choice: Choice) {
        guard let app, let id = choice.dictation else { return }

        _ = try? run(["remove", id.uuidString], in: app)
    }

    /// A version that does not know the command would take it for a normal
    /// launch and start a second copy of itself, so its Info.plist is asked
    /// first. Read from the file: `Bundle` remembers the one before an update.
    private static func run(_ arguments: [String], in app: URL) throws -> Data {
        let contents = app.appendingPathComponent("Contents")
        let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist"))

        guard info?["SottovoceHistoryCommand"] as? Bool == true,
              let name = info?["CFBundleExecutable"] as? String
        else { throw Problem.tooOld }

        let process = Process()
        let pipe = Pipe()

        process.executableURL = contents.appendingPathComponent("MacOS/" + name)
        process.arguments = ["history"] + arguments
        process.standardOutput = pipe

        guard (try? process.run()) != nil else { throw Problem.failed }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else { throw Problem.failed }

        return data
    }
}
