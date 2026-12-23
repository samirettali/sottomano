import Foundation

/// Watches the keymap and hands over a new one as soon as it is written.
///
/// The reading happens when the file changes rather than when the panel opens,
/// so trying a colour costs a save and nothing is added to the path between the
/// hotkey and the first frame.
@MainActor
final class Config {
    static let shared = Config(url: Keymap.url)

    private let url: URL
    private var file: DispatchSourceFileSystemObject?
    private var folder: DispatchSourceFileSystemObject?
    /// What the keymap in use was decoded from.
    private var contents: Data?
    private var onChange: ((Keymap) -> Void)?

    init(url: URL) {
        self.url = url
    }

    func load() throws -> Keymap {
        let data = try Data(contentsOf: url)
        let keymap = try JSONDecoder().decode(Keymap.self, from: data)

        contents = data

        return keymap
    }

    func watch(_ onChange: @escaping (Keymap) -> Void) {
        self.onChange = onChange

        // Opening a symlink opens what it points at, and nix deploys a keymap by
        // pointing the link at another store file: the one already open never
        // changes. Only the folder that holds the link does.
        folder = source(at: url.deletingLastPathComponent())

        // opens the file, and takes what was written since `load`
        reload()
    }

    private func source(at url: URL) -> DispatchSourceFileSystemObject? {
        let descriptor = open(url.path, O_EVTONLY)

        guard descriptor >= 0 else { return nil }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .delete, .rename],
            queue: .main
        )

        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.reload()
            }
        }

        source.setCancelHandler {
            close(descriptor)
        }

        source.resume()

        return source
    }

    private func reload() {
        // an editor saves by writing a new file over the name, so the descriptor
        // is now watching something that no longer has it: follow the name
        file?.cancel()
        file = source(at: url)

        // The folder also answers for the other files in it, and a save can be
        // reported by both watchers. Taking the same keymap again would close
        // an open panel for nothing.
        guard let data = try? Data(contentsOf: url), data != contents else { return }

        // a half-written file does not decode, and the write that finishes it
        // will arrive right after
        guard let keymap = try? JSONDecoder().decode(Keymap.self, from: data) else { return }

        contents = data
        onChange?(keymap)
    }
}
