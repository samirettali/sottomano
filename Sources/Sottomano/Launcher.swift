import AppKit
import SwiftUI

/// Owns the panel and what it is showing: either a layer of keys, or a prompt
/// asking for one line of text. A key press opens a layer, runs an action,
/// goes back, or closes.
/// A borderless window refuses to become key, and a window that never was key
/// never resigns it — which is why the panel could not tell that a click had
/// gone somewhere else. Typing kept working regardless: the key monitor is on
/// the application, not on the window.
final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class Launcher: NSObject, NSWindowDelegate {
    private var keymap: Keymap
    private let panel: NSPanel
    private var monitor: Any?
    /// Kept across renders: rebuilding it on every keystroke tore the panel
    /// down and put it back up, which is what the flashing was.
    private var hosting: NSHostingView<AnyView>?
    /// Whoever was in front when the panel opened. Activating this application
    /// takes the focus away, and nothing gives it back on its own.
    private var previous: NSRunningApplication?
    /// What the panel was showing last time it drew. A new one arrives; the same
    /// one with another letter typed into it does not.
    private var showing = ""
    /// The panel that is leaving, kept alive to dissolve behind the one that is
    /// arriving. The view itself, not a picture of it: a picture cannot carry
    /// the glass the window server draws behind the panel, so it came with its
    /// own dark background and that is what was flashing.
    private var leaving: AnyView?

    /// The layer on screen is the last one; everything before it is the way back.
    private var stack: [[Entry]] = []
    /// The name of each layer entered, so a panel can say where it is.
    private var titles: [String] = []
    /// Set while the panel is asking for text rather than showing a layer.
    private var prompt: Prompt?
    /// Set while the panel is a list to choose from.
    private var picker: Picker?
    private let loan = PasteboardLoan()
    /// Set while the panel is walking the filesystem.
    private var browser: Browsing?
    /// Which picker is on screen, so a list that arrives late knows whether it
    /// is still wanted.
    private var pickerToken = 0

    private struct Browsing {
        var directory: URL
        var query = ""
        var selected = 0
        var offset = 0
        var choices: [Choice] = []

        static let rows = 9

        var matches: [Choice] {
            choices
                .enumerated()
                .compactMap { index, choice -> (Choice, Int, Int)? in
                    guard let score = Fuzzy.rank(query, name: choice.name, subtitle: "") else {
                        return nil
                    }

                    return (choice, score + choice.boost, index)
                }
                .sorted { $0.1 == $1.1 ? $0.2 < $1.2 : $0.1 > $1.1 }
                .map(\.0)
        }

        var visible: ArraySlice<Choice> {
            matches.dropFirst(offset).prefix(Browsing.rows)
        }

        /// Asked of every choice, not of the ones in view.
        var showsIcons: Bool {
            choices.contains { $0.icon != nil }
        }
    }


    private struct Prompt {
        let title: String
        var text: String
        let submit: (String) -> Void
    }

    private struct Picker {
        var choices: [Choice]
        var query = ""
        var selected = 0
        var offset = 0
        /// Which line of the table or tree beside the list is under the
        /// cursor, once tab has moved the cursor there. Nil while it is on the
        /// list.
        var detail: Int?
        /// The first line of the table or tree on screen, for one taller than
        /// the window it is given.
        var detailOffset = 0
        /// The flag is true when shift+return picked it: copy rather than run.
        let commit: (Choice, Bool) -> Void
        /// Takes the row out of the list behind it, for a list that has one —
        /// the clipboard and the dictations. Nil where a row is not the launcher's to remove.
        var remove: ((Choice) -> [Choice])?
        /// What return and shift+return do here, written under the list as
        /// bindings, the way a layer writes its own.
        var legend: [(key: String, name: String)]?

        static let rows = 8
        /// As many lines as the list is tall, and then it scrolls: a document
        /// of a thousand lines would otherwise reach the bottom of the
        /// screen, and one cut short of the list left a blank under it.
        static var asideRows: Int {
            let list = Style.lineHeight + 10 + CGFloat(rows) * (Style.iconSize + Style.rowPadding * 2)

            return Int(list / Style.lineHeight)
        }

        /// The document of the selected row written out, every line.
        var treeRows: [JSONLine]? {
            guard selected < matches.count else { return nil }

            return matches[selected].tree?.lines()
        }

        /// The nearest line the cursor may rest on, looking the way it was
        /// going: the brackets that close a container are passed over.
        func settle(_ line: Int, forward: Bool) -> Int? {
            guard let rows = treeRows else { return min(max(line, 0), asideCount - 1) }

            let order = forward ? Array(line..<rows.count) : Array((0...max(line, 0)).reversed())

            return order.first { $0 < rows.count && rows[$0].selectable }
        }

        /// How many lines whatever is beside the list has.
        var asideCount: Int {
            guard selected < matches.count else { return 0 }

            return treeRows?.count ?? matches[selected].details?.count ?? 0
        }

        var hasAside: Bool {
            selected < matches.count && (matches[selected].details != nil || matches[selected].tree != nil)
        }

        var matches: [Choice] {
            choices
                .enumerated()
                .compactMap { index, choice -> (Choice, Int, Int)? in
                    guard let score = Fuzzy.rank(query, name: choice.name, subtitle: choice.subtitle) else {
                        return nil
                    }

                    return (choice, score + choice.boost, index)
                }
                .sorted { first, second in
                    if first.1 != second.1 { return first.1 > second.1 }

                    // A tie goes to whoever came first, which is the order the
                    // source put them in — recency for the clipboard. Breaking
                    // it by the length of the name instead floated the short
                    // ones up: a file copied ten minutes ago sat above one
                    // copied a moment before, for having fewer letters.
                    return first.2 < second.2
                }
                .map(\.0)
        }

        var visible: ArraySlice<Choice> {
            matches.dropFirst(offset).prefix(Picker.rows)
        }

        /// Asked of every choice, not of the ones in view.
        var showsIcons: Bool {
            choices.contains {
                $0.icon != nil || $0.color != nil || $0.symbol != nil
                    || $0.remote != nil || $0.glyph != nil
            }
        }
    }

    init(keymap: Keymap) {
        self.keymap = keymap

        panel = KeyPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .mainMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]

        super.init()

        panel.delegate = self

        // cmd+tab moves the application without a click, and the panel has to
        // hear about that too
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible else { return }

                self.hide()
            }
        }
    }

    /// A click anywhere else takes the key window with it, and that is the same
    /// thing as being done with the panel. It only works because `KeyPanel` lets
    /// a borderless window become key at all.
    nonisolated func windowDidResignKey(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard panel.isVisible else { return }

            hide()
        }
    }

    /// Takes a keymap that has just been written. Whatever was on screen goes:
    /// half of it would belong to the old bindings.
    func reload(_ keymap: Keymap) {
        self.keymap = keymap

        if panel.isVisible { hide() }
    }

    /// Runs one entry without opening the panel, for a binding of its own.
    func trigger(_ entry: Entry) {
        // running an entry gives the focus back to whoever had it, and with no
        // panel opened that would be the application from the last time one was
        if !panel.isVisible {
            previous = NSWorkspace.shared.frontmostApplication
        }

        run(entry)
    }

    func toggle() {
        if panel.isVisible {
            hide()
        } else {
            stack = [keymap.entries]
            titles = []
            path = []
            prompt = nil
            show()
        }
    }

    // MARK: - Panel

    /// The picture the selected row stands for, if it stands for one.
    ///
    /// Read from the file rather than taken from the row: a row that is a file
    /// wears the icon of its kind, and blowing a 32pt document icon up to 320
    /// is not a preview of anything.
    private func preview(of picker: Picker) -> NSImage? {
        let matches = picker.matches

        guard picker.selected < matches.count, let file = matches[picker.selected].imageFile else {
            return nil
        }

        // 640 across is more than a 320 point box can show, and a fraction of
        // what a photograph off a camera would cost to decode whole
        return Clipboard.thumbnail(file, size: 640)
    }

    /// The table the selected row stands for, if it stands for one.
    private func details(of picker: Picker) -> [Detail]? {
        let matches = picker.matches

        guard picker.selected < matches.count else { return nil }

        return matches[picker.selected].details
    }

    /// The lines of the document on screen, cut to the window around the
    /// cursor.
    private func tree(of picker: Picker) -> [JSONLine]? {
        picker.treeRows.map { Array($0.dropFirst(picker.detailOffset).prefix(Picker.asideRows)) }
    }

    /// Redraws the list once a picture has arrived for one of its rows.
    private func refreshPicker() {
        guard picker != nil, panel.isVisible else { return }

        show()
    }

    /// `sottomano › query › google`, for a theme that says where it came from.
    private var trail: String {
        (["sottomano"] + titles + [opened].compactMap { $0 })
            .joined(separator: "  ›  ")
    }

    private func show() {
        if let prompt {
            present(
                PromptView(
                    title: Theme.current.title ? trail : prompt.title,
                    text: prompt.text
                ),
                as: "prompt:" + prompt.title
            )
        } else if let browser {
            present(
                PickerView(
                    query: browser.query,
                    matches: Array(browser.visible),
                    selected: browser.selected - browser.offset,
                    header: Theme.current.title
                        ? trail + "  ›  " + Browser.shorten(browser.directory)
                        : Browser.shorten(browser.directory),
                    showsIcons: browser.showsIcons
                ),
                as: "browser:" + browser.directory.path,
                centredOn: PickerView.listWidth + Style.padding * 2
            )
        } else if let picker {
            // only what is on screen: fetching a cover for every row of a long
            // list would open a hundred connections to draw eight pictures
            Covers.ensure(picker.visible.compactMap(\.remote)) { [weak self] in
                self?.refreshPicker()
            }

            present(
                PickerView(
                    query: picker.query,
                    matches: Array(picker.visible),
                    selected: picker.selected - picker.offset,
                    header: Theme.current.title ? trail : nil,
                    preview: preview(of: picker),
                    details: details(of: picker),
                    tree: tree(of: picker),
                    detail: picker.detail.map { $0 - picker.detailOffset },
                    legend: picker.legend?.map { binding in
                        // a key that would do nothing on this row is greyed
                        // like the verb, so the legend says what is on offer
                        // here and not everywhere
                        let opens = binding.name == "open"
                        let focused = Launcher.focused(picker)
                        let enabled = !opens || focused.flatMap { Launcher.openable($0.value, file: $0.file) } != nil

                        return (key: binding.key, name: binding.name, enabled: enabled)
                    },
                    numbered: true,
                    showsIcons: picker.showsIcons
                ),
                as: "picker",
                centredOn: PickerView.listWidth + Style.padding * 2
            )
        } else if !stack.isEmpty {
            present(
                LauncherView(
                    tree: LauncherView.tree(of: keymap.entries),
                    path: path,
                    title: titles.last
                ),
                as: "layer:" + path.joined()
            )
        }
    }

    /// The keys taken to reach the layer on screen.
    private var path: [String] = []
    /// The name of whatever opened the panel now on screen, for the theme that
    /// writes where it came from rather than putting it in a column.
    private var opened: String?

    private func present(_ view: some View, as signature: String, centredOn anchor: CGFloat? = nil) {
        let opening = !panel.isVisible
        // a panel that replaces another one is arriving too: descending a layer,
        // opening a picker, walking into a directory. Typing into one is not.
        let arriving = opening || signature != showing

        showing = signature

        if opening {
            // kept past the closing: a typed action runs after the panel is
            // gone and still has to know where the text belongs
            previous = NSWorkspace.shared.frontmostApplication
        }
        let outgoing = arriving && !opening ? leaving : nil

        // the identity is the panel, not the view type: without it SwiftUI keeps
        // the state of the old one when the new one happens to be the same
        // shape, and the reveal never plays
        let content = AnyView(view.modifier(Entering()).id(signature))

        // only the contents cross: the frame around them never moves, so there
        // is no second background and no second border to add up
        var body = AnyView(
            content
                .background(alignment: .topLeading) {
                    if let outgoing { Ghost { outgoing } }
                }
        )

        // depth draws a stack of its own panels, frame included
        if Theme.current.shape != .depth {
            body = AnyView(body.chrome())
        }

        let root = AnyView(body.environment(\.arriving, opening))

        leaving = content

        let hosting: NSHostingView<AnyView>

        if let existing = self.hosting {
            hosting = existing
            hosting.rootView = root
        } else {
            hosting = NSHostingView(rootView: root)
            self.hosting = hosting
            panel.contentView = hosting
        }

        hosting.layout()
        panel.setContentSize(hosting.fittingSize)
        place(keepingLeftEdge: !arriving, centredOn: anchor)
        // the shadow is cached from the previous size, and the corners of the
        // old one show through as black lines around the new panel
        panel.invalidateShadow()

        panel.orderFrontRegardless()
        NSApp.activate()
        panel.makeKey()

        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event)

                return nil
            }
        }
    }

    /// Hangs from one line a third of the way down, so the top edge stays put
    /// however many rows the layer has.
    private func place(keepingLeftEdge: Bool = false, centredOn anchor: CGFloat? = nil) {
        guard let screen = NSScreen.main else { return }

        let frame = screen.frame
        let size = panel.frame.size
        let top = frame.maxY - frame.height * Theme.current.top

        // The same panel grown wider — a preview opening beside the list — keeps
        // where it is and expands to the right. Centring it again would slide
        // the list out from under the eye that is reading it.
        if keepingLeftEdge {
            panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: (top - size.height).rounded()))

            return
        }

        // Centred on the part that is always there — the list — rather than on
        // everything the panel happens to be carrying. With a preview already
        // open on the first row, centring the whole thing pushed the list off
        // to one side, and the panel looked like it had opened crooked.
        let width = anchor ?? size.width

        panel.setFrameOrigin(
            NSPoint(
                x: (frame.width - width).rounded() / 2 + frame.minX,
                y: (top - size.height).rounded()
            )
        )
    }

    private func hide() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }

        monitor = nil
        hosting = nil
        showing = ""
        leaving = nil
        opened = nil
        panel.contentView = nil
        panel.orderOut(nil)

        // whatever was in front gets the focus back, which is also what makes a
        // typed action land in the window it was meant for
        if let previous, previous != .current {
            previous.activate()
        }
        stack = []
        titles = []
        path = []
        prompt = nil
        picker = nil
        pickerToken += 1
        browser = nil
    }

    // MARK: - Keys

    private func handle(_ event: NSEvent) {
        if event.keyCode == keyEscape {
            hide()
            return
        }


        if prompt != nil {
            handlePrompt(event)
        } else if picker != nil {
            handlePicker(event)
        } else if browser != nil {
            handleBrowser(event)
        } else {
            handleLayer(event)
        }
    }

    /// The key, with the vim and emacs spellings folded onto the arrows:
    /// control with h, j, k, l and n, p are left, down, up, right, down and
    /// up, so a hand on the home row never has to leave it.
    private static func motion(_ event: NSEvent) -> UInt16 {
        guard event.modifierFlags.contains(.control) else { return event.keyCode }

        switch event.charactersIgnoringModifiers {
        case "h": return keyLeft
        case "j", "n": return keyDown
        case "k", "p": return keyUp
        case "l": return keyRight
        default: return event.keyCode
        }
    }

    private func handlePicker(_ event: NSEvent) {
        guard var current = picker else { return }

        let flags = event.modifierFlags
        let matches = current.matches
        let code = Launcher.motion(event)

        // cmd+1…8 is the row by its place on screen, so the fourth one down
        // is one key rather than three arrows and a return
        if flags.contains(.command), let typed = event.charactersIgnoringModifiers, let digit = Int(typed),
           (1...Picker.rows).contains(digit), current.offset + digit - 1 < matches.count {
            let choice = matches[current.offset + digit - 1]
            let commit = current.commit

            hide()
            commit(choice, flags.contains(.shift))

            return
        }

        // cmd+return opens what the row, or the line under the cursor, is
        // when it is an address: the third verb, after paste and copy
        if event.keyCode == keyReturn, flags.contains(.command) {
            guard current.selected < matches.count else { return }

            guard let focused = Launcher.focused(current),
                  let target = Launcher.openable(focused.value, file: focused.file)
            else { return }

            hide()

            switch target {
            case .url(let url): NSWorkspace.shared.open(url)
            case .folder(let url): NSWorkspace.shared.open(url)
            case .file(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
            }

            return
        }

        if event.keyCode == keyReturn {
            guard current.selected < matches.count else { return }

            var choice = matches[current.selected]
            let commit = current.commit

            // a line picked off the table or the tree is pasted in place of
            // the row: the same verb, with the value the line carries
            if let line = current.detail {
                if let rows = current.treeRows, line < rows.count, let value = rows[line].value {
                    choice.value = value.pasted
                } else if let details = choice.details, line < details.count {
                    choice.value = details[line].value
                }
            }

            hide()
            commit(choice, flags.contains(.shift))

            return
        }

        // Tab moves the cursor onto the table beside the list, and back — as
        // does control+l going in and control+h coming back. Only when there
        // is one: a tab on a row with nothing beside it does nothing, rather
        // than typing a character the query cannot use.
        if code == keyTab || (code == keyRight && current.detail == nil) {
            guard current.hasAside else { return }

            current.detail = current.detail == nil ? current.settle(0, forward: true) : nil
            current.detailOffset = 0
            picker = current
            show()

            return
        }

        if let line = current.detail {
            if code == keyDown {
                current.detail = current.settle(line + 1, forward: true) ?? line
            } else if code == keyUp {
                current.detail = current.settle(line - 1, forward: false) ?? line
            } else if code == keyLeft {
                current.detail = nil
            } else {
                return
            }

            // the window follows the cursor, as the list's does
            if let line = current.detail {
                if line < current.detailOffset {
                    current.detailOffset = line
                } else if line >= current.detailOffset + Picker.asideRows {
                    current.detailOffset = line - Picker.asideRows + 1
                }
            }

            picker = current
            show()

            return
        }

        if code == keyDown {
            current.selected += 1
        } else if code == keyUp {
            current.selected -= 1
        } else if event.keyCode == keyDelete, flags.contains(.command), let remove = current.remove {
            // the row goes and the cursor stays where it was, so the next
            // one moves up under it
            guard current.selected < matches.count else { return }

            current.choices = remove(matches[current.selected])
        } else if event.keyCode == keyDelete {
            _ = current.query.popLast()
            current.selected = 0
        } else if flags.contains(.control), event.charactersIgnoringModifiers == "u" {
            current.query = ""
            current.selected = 0
        } else if flags.contains(.command), event.charactersIgnoringModifiers == "v" {
            current.query += NSPasteboard.general.string(forType: .string) ?? ""
            current.selected = 0
        } else if !flags.contains(.command), !flags.contains(.control), !flags.contains(.option),
                  let typed = event.characters, !typed.isEmpty {
            current.query += typed
            current.selected = 0
        } else {
            return
        }

        current.selected = max(0, min(current.selected, max(current.matches.count - 1, 0)))

        if current.selected < current.offset {
            current.offset = current.selected
        } else if current.selected >= current.offset + Picker.rows {
            current.offset = current.selected - Picker.rows + 1
        }

        picker = current
        show()
    }

    /// Return goes in, delete on an empty query comes back out, and the arrows
    /// do the same thing for a hand that is already on them.
    private func handleBrowser(_ event: NSEvent) {
        guard var current = browser else { return }

        let flags = event.modifierFlags
        let code = Launcher.motion(event)
        let matches = current.matches
        let chosen = current.selected < matches.count ? matches[current.selected] : nil

        if event.keyCode == keyReturn || code == keyRight {
            guard let chosen else { return }

            Frecency.shared.remember(chosen.value)

            let url = URL(fileURLWithPath: chosen.value)

            // shift reveals it where a file manager would, for the times only
            // the Finder will do
            if flags.contains(.shift) {
                hide()
                NSWorkspace.shared.activateFileViewerSelecting([url])

                return
            }

            if chosen.isDirectory, event.keyCode == keyReturn || code == keyRight {
                browser = enter(url)
                show()

                return
            }

            hide()
            NSWorkspace.shared.open(url)

            return
        }

        if event.keyCode == keyDelete || code == keyLeft {
            if !current.query.isEmpty, event.keyCode == keyDelete {
                _ = current.query.popLast()
                current.selected = 0
            } else {
                let parent = current.directory.deletingLastPathComponent()

                guard parent != current.directory else { return }

                browser = enter(parent)
                show()

                return
            }
        } else if code == keyDown {
            current.selected += 1
        } else if code == keyUp {
            current.selected -= 1
        } else if flags.contains(.control), event.charactersIgnoringModifiers == "u" {
            current.query = ""
            current.selected = 0
        } else if !flags.contains(.command), !flags.contains(.control), !flags.contains(.option),
                  let typed = event.characters, !typed.isEmpty {
            current.query += typed
            current.selected = 0
        } else {
            return
        }

        current.selected = max(0, min(current.selected, max(current.matches.count - 1, 0)))

        if current.selected < current.offset {
            current.offset = current.selected
        } else if current.selected >= current.offset + Browsing.rows {
            current.offset = current.selected - Browsing.rows + 1
        }

        browser = current
        show()
    }

    private func enter(_ directory: URL) -> Browsing {
        Browsing(directory: directory, choices: Browser.read(directory))
    }

    private func handleLayer(_ event: NSEvent) {
        guard let entries = stack.last else { return }

        // delete goes back a layer instead of out; at the root there is nothing
        // above to go back to
        if event.keyCode == keyDelete {
            if stack.count > 1 {
                stack.removeLast()
                titles.removeLast()
                path.removeLast()
                show()
            }

            return
        }

        guard let typed = event.charactersIgnoringModifiers?.lowercased() else { return }

        let shift = event.modifierFlags.contains(.shift)

        guard let match = entries.first(where: { $0.key == typed && ($0.shift ?? false) == shift }) else {
            return
        }

        if let next = match.entries {
            stack.append(next)
            titles.append(match.name ?? "")
            path.append(match.key)
            show()

            return
        }

        run(match)
    }

    private func handlePrompt(_ event: NSEvent) {
        guard var current = prompt else { return }

        if event.keyCode == keyReturn {
            let submit = current.submit
            let text = current.text

            hide()

            if !text.isEmpty {
                submit(text)
            }

            return
        }

        if event.keyCode == keyDelete {
            _ = current.text.popLast()
            prompt = current
            show()

            return
        }

        let flags = event.modifierFlags

        if flags.contains(.control), event.charactersIgnoringModifiers == "u" {
            current.text = ""
            prompt = current
            show()

            return
        }

        if flags.contains(.command), event.charactersIgnoringModifiers == "v" {
            current.text += NSPasteboard.general.string(forType: .string) ?? ""
            prompt = current
            show()

            return
        }

        guard !flags.contains(.command), !flags.contains(.control), !flags.contains(.option),
              let typed = event.characters, !typed.isEmpty
        else { return }

        current.text += typed
        prompt = current
        show()
    }

    // MARK: - Actions

    private func run(_ entry: Entry) {
        // A search asks first and the panel stays up; everything else acts on
        // the app underneath, which only has the focus once the panel is gone.
        if let template = entry.search {
            // shift searches whatever is selected instead of asking for it
            if entry.shift == true {
                hide()
                selection { query in
                    Sottomano.open(template: template, query: query)
                }

                return
            }

            let host = URL(string: template.replacingOccurrences(of: "{}", with: ""))?.host ?? "the web"

            opened = entry.name

            prompt = Prompt(title: "search \(host)", text: "") { query in
                Sottomano.open(template: template, query: query)
            }

            show()

            return
        }

        if let start = entry.browse {
            opened = entry.name
            browser = enter(Browser.expand(start))
            show()

            return
        }

        if let pick = entry.pick {
            opened = entry.name
            open(pick)

            return
        }

        hide()

        if let app = entry.launch {
            // `open -a` finds the app wherever it lives and matches the name
            // the way Spotlight does
            spawn(["/usr/bin/open", "-a", app])
        }

        if let url = entry.url, let parsed = URL(string: url) {
            NSWorkspace.shared.open(parsed)
        }

        if let command = entry.shell {
            spawn(command)
        }

        if let text = entry.type {
            paste(text)
        }

        if let command = entry.typeOutput {
            paste(output(of: command).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if let layout = entry.display {
            Toast.show(Display.arrange(layout))
        }

        if entry.layout != nil {
            Toast.show(InputSource.next(), seconds: 1)
        }

        if entry.color != nil {
            Sampler.pick()
        }
    }

    /// macOS exposes no selection, so the only way to read one is to copy it and
    /// put the pasteboard back. The panel is already down by the time this runs,
    /// which is what gives the app underneath the focus that ⌘C needs.
    private func selection(_ use: @escaping (String) -> Void) {
        let board = NSPasteboard.general

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [loan] in
            // taken right before ⌘C: a copy made any earlier is the user's
            Clipboard.shared.pause()
            let saved = loan.snapshot()
            let stamp = board.changeCount

            let source = CGEventSource(stateID: .hidSystemState)

            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: down)
                event?.flags = .maskCommand
                event?.post(tap: .cghidEventTap)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                // a paste still finishing writes to the board too, and what it
                // writes is not the selection: it can be a password
                let answered = board.changeCount != stamp && !Clipboard.isFromPaste(board)
                let copied = answered ? board.string(forType: .string) : nil

                if answered {
                    saved.restore(to: board)
                }

                Clipboard.shared.resume()

                guard let copied, !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    Toast.show("nothing selected")
                    return
                }

                use(copied.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    private func open(_ pick: Pick) {
        var choices: [Choice]

        switch pick.source {
        case "clipboard": choices = Clipboard.shared.choices()
        case "dictations": choices = []
        case "emoji": choices = Emoji.choices()
        case "applications": choices = Applications.choices()
        default: choices = cached(pick) ?? parse(output(of: pick.list ?? []))
        }

        guard !choices.isEmpty || pick.source == "dictations" else {
            hide()
            return
        }

        pickerToken += 1

        picker = Picker(choices: choices) { [weak self] choice, alternate in
            guard let self else { return }

            // Frecency is for things that come back: an application, an emoji, a
            // bookmark. A line of the clipboard or a dictation is a one-off, and
            // remembering it would only fill the store with text that never
            // returns — and both are ordered by time anyway.
            if !pick.isHistory {
                Frecency.shared.remember(choice.value)
            }

            // Two verbs on one row where a list gives both: return runs the
            // command, shift+return types what it answers. It is what the vault
            // wants — copy the password, or put it straight in the field — and
            // it saves the same picker from being listed twice under two keys.
            if alternate, let command = pick.copyOutput {
                let text = self.output(of: command.map { $0.replacingOccurrences(of: "{}", with: choice.value) })

                self.conceal(text.trimmingCharacters(in: .whitespacesAndNewlines))

                return
            }

            if alternate, let command = pick.typeOutput, pick.run != nil {
                let text = self.output(of: command.map {
                    $0.replacingOccurrences(of: "{}", with: choice.value)
                })

                self.deliver(text.trimmingCharacters(in: .whitespacesAndNewlines), secret: pick.secret == true)

                return
            }

            // shift+return copies rather than acting, which is the escape hatch
            // for anywhere the action would be wrong
            if alternate || pick.copy == true {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(choice.value, forType: .string)

                return
            }

            // What was just pasted is what is most likely to be wanted again,
            // so it goes back to the top rather than staying where it was.
            if pick.source == "clipboard" {
                Clipboard.shared.promote(choice)
            }

            // A picture and a file are handed over as themselves rather than as
            // text, so the pasteboard keeps them until the next copy: there is
            // nothing to put back that would still make sense. A file goes as a
            // file, not as its path.
            if let file = choice.fileURL {
                Clipboard.shared.put(file: file)
                self.paste()

                return
            }

            if let picture = choice.imageFile {
                Clipboard.shared.put(picture)
                self.paste()

                return
            }

            if pick.type == true {
                self.paste(choice.value)

                return
            }

            // run before typeOutput: with both on a row, return is the
            // command and shift+return the typing, and looking at typeOutput
            // first made both keys type
            if let command = pick.run {
                self.spawn(choice.filling(command))

                return
            }

            if let command = pick.typeOutput {
                let text = self.output(of: command.map { $0.replacingOccurrences(of: "{}", with: choice.value) })

                self.deliver(text.trimmingCharacters(in: .whitespacesAndNewlines), secret: pick.secret == true)
            }
        }

        if pick.source == "clipboard" {
            picker?.remove = { choice in
                Clipboard.shared.remove(choice)

                return Clipboard.shared.choices()
            }
        } else if pick.source == "dictations" {
            picker?.remove = { [weak self] choice in self?.removeDictation(choice) ?? [] }
        }

        picker?.legend = Launcher.legend(of: pick)

        if pick.source == "dictations" {
            loadDictations()
            return
        }

        show()
        refreshCache(pick)
    }

    /// The picker takes the keys at once, so a query typed right after the key
    /// that opened it is not read as a layer. It is drawn when Sottovoce has
    /// answered, or empty when that takes long enough to notice.
    private func loadDictations() {
        let token = pickerToken

        Task {
            try? await Task.sleep(for: .milliseconds(150))

            if pickerToken == token, picker?.choices.isEmpty == true { show() }
        }

        Task {
            do {
                let choices = try await Dictations.choices()

                guard pickerToken == token else { return }

                picker?.choices = choices
                show()
            } catch {
                guard pickerToken == token else { return }

                hide()
                Toast.show((error as? Dictations.Problem ?? .failed).message)
            }
        }
    }

    /// The row goes at once and comes back if Sottovoce did not remove it.
    private func removeDictation(_ choice: Choice) -> [Choice] {
        var choices = picker?.choices ?? []

        guard let id = choice.dictation,
              let index = choices.firstIndex(where: { $0.dictation == id })
        else { return choices }

        choices.remove(at: index)

        let token = pickerToken

        Task {
            do {
                try await Dictations.remove(id)
            } catch {
                Toast.show("Sottovoce did not remove the dictation")

                guard pickerToken == token, let count = picker?.choices.count else { return }

                picker?.choices.insert(choice, at: min(index, count))
                show()
            }
        }

        return choices
    }

    private enum Openable {
        case url(URL)
        case folder(URL)
        case file(URL)
    }

    /// What cmd+return would open for a value: an address, or a path that is
    /// on this disk — a folder opens, a file is shown in its folder, the
    /// browser's shift+return. Nil when there is nothing to open, which is
    /// what greys the key out in the legend.
    private static func openable(_ value: String, file: String?) -> Openable? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"), let url = URL(string: trimmed) {
            return .url(url)
        }

        guard file != nil || trimmed.hasPrefix("/") || trimmed.hasPrefix("~") else { return nil }

        let path = file ?? (trimmed as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false

        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }

        return isDirectory.boolValue ? .folder(URL(fileURLWithPath: path)) : .file(URL(fileURLWithPath: path))
    }

    /// The value cmd+return and the legend look at: the line under the
    /// cursor when there is one, the row otherwise.
    private static func focused(_ picker: Picker) -> (value: String, file: String?)? {
        let matches = picker.matches

        guard picker.selected < matches.count else { return nil }

        let choice = matches[picker.selected]

        if let line = picker.detail {
            if let rows = picker.treeRows, line < rows.count, let node = rows[line].value {
                return (node.pasted, nil)
            }

            if let details = choice.details, line < details.count {
                return (details[line].value, nil)
            }
        }

        return (choice.value, choice.fileURL)
    }

    /// `return paste   shift+return copy`: the two verbs of the row, worked out the way the
    /// commit above works them out, so the line under the list cannot say
    /// one thing and the keys do another.
    private static func legend(of pick: Pick) -> [(key: String, name: String)] {
        let plain: String
        let shifted: String

        if pick.copy == true {
            plain = "copy"
        } else if pick.type == true || (pick.typeOutput != nil && pick.run == nil) {
            plain = "paste"
        } else if let run = pick.run, run.first?.hasSuffix("/open") == true {
            plain = "open"
        } else if pick.run != nil {
            plain = "run"
        } else {
            plain = "paste"
        }

        if pick.copyOutput != nil {
            shifted = "copy"
        } else if pick.typeOutput != nil, pick.run != nil {
            shifted = "paste"
        } else {
            shifted = "copy"
        }

        var bindings = [("return", plain), ("shift+return", shifted)]

        if pick.isHistory {
            bindings.append(("cmd+return", "open"))
            bindings.append(("cmd+delete", "remove"))
        }

        return bindings
    }

    /// The list as it was left on disk, so a panel backed by the network opens
    /// at once rather than after it.
    private func cached(_ pick: Pick) -> [Choice]? {
        guard let name = pick.cache,
              let text = try? String(contentsOf: Launcher.cacheFile(name), encoding: .utf8)
        else { return nil }

        let choices = parse(text)

        return choices.isEmpty ? nil : choices
    }

    /// Runs the command off the main thread, writes what it says to disk, and
    /// puts it on screen if the same picker is still there.
    private func refreshCache(_ pick: Pick) {
        guard let name = pick.cache, let command = pick.list else { return }

        let token = pickerToken

        Task.detached(priority: .userInitiated) {
            let text = Launcher.capture(command)

            guard !text.isEmpty else { return }

            try? FileManager.default.createDirectory(
                at: Launcher.cacheFile(name).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            try? text.write(to: Launcher.cacheFile(name), atomically: true, encoding: .utf8)

            await MainActor.run {
                guard self.pickerToken == token, var current = self.picker else { return }

                let fresh = self.parse(text)

                guard !fresh.isEmpty else { return }

                current.choices = fresh
                self.picker = current
                self.show()
            }
        }
    }

    nonisolated private static func cacheFile(_ name: String) -> URL {
        FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/sottomano/\(name).tsv")
    }

    nonisolated private static func capture(_ command: [String]) -> String {
        guard let first = command.first else { return "" }

        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: first)
        process.arguments = Array(command.dropFirst())
        process.standardOutput = pipe

        guard (try? process.run()) != nil else { return "" }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return String(data: data, encoding: .utf8) ?? ""
    }

    /// One choice per line, tab separated: value, name, subtitle, and the
    /// address of a picture. A line without tabs is all of them at once, which
    /// is what a plain list gives.
    private func parse(_ text: String) -> [Choice] {
        text.split(separator: "\n").map { line in
            let fields = line.components(separatedBy: "\t")

            return Choice(
                value: fields[0],
                name: fields.count > 1 ? fields[1] : fields[0],
                subtitle: fields.count > 2 ? fields[2] : "",
                boost: Frecency.shared.score(fields[0]),
                remote: fields.count > 3 && !fields[3].isEmpty ? fields[3] : nil
            )
        }
    }

    /// ⌘V into whatever had the focus, once it has it back. With text it lends
    /// the pasteboard for the length of the paste and puts back what was there.
    ///
    /// This is the one action that needs Accessibility: posting a synthetic
    /// event is privileged. It is also the one place worth following the focus
    /// for, so the application that had it is put back in front on purpose and
    /// the delay lets that happen.
    private func paste(_ text: String? = nil) {
        // a copy made since the last poll is about to be covered
        Clipboard.shared.poll()

        let lent = text.map { loan.lend($0) }

        if let previous, previous != .current {
            previous.activate()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [loan] in
            let source = CGEventSource(stateID: .hidSystemState)

            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down)
                event?.flags = .maskCommand
                event?.post(tap: .cghidEventTap)
            }

            guard let lent else { return }

            // Putting it back any sooner takes the text out from under the
            // paste that is still being served.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                loan.giveBack(lent)
            }
        }
    }

    /// A secret goes as key events and everything else through the
    /// pasteboard: the events are one per twenty characters, which is fine
    /// for a password and a visible age for a paragraph.
    private func deliver(_ text: String, secret: Bool) {
        if secret {
            type(text)
        } else {
            paste(text)
        }
    }

    /// Puts a secret on the pasteboard to be pasted by hand, marked concealed
    /// so that the history here and any other manager watching let it pass.
    private func conceal(_ text: String) {
        let board = NSPasteboard.general

        board.clearContents()
        board.setString(text, forType: .string)
        board.setString("", forType: .init("org.nspasteboard.ConcealedType"))
    }

    /// Types the text as key events carrying the characters themselves, so
    /// the pasteboard never holds it. An event carries twenty characters at
    /// most — the system drops the rest — so the text goes in slices, each
    /// one landing whole. What the vault answers is short enough for this to
    /// be two or three events, not one per character.
    private func type(_ text: String) {
        if let previous, previous != .current {
            previous.activate()
        }

        let units = Array(text.utf16)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let source = CGEventSource(stateID: .hidSystemState)

            for start in stride(from: 0, to: units.count, by: 20) {
                var slice = Array(units[start..<min(start + 20, units.count)])

                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                    event?.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    event?.post(tap: .cghidEventTap)
                }
            }
        }
    }

    private func spawn(_ command: [String]) {
        guard let first = command.first else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: first)
        process.arguments = Array(command.dropFirst())

        try? process.run()
    }

    private func output(of command: [String]) -> String {
        guard let first = command.first else { return "" }

        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: first)
        process.arguments = Array(command.dropFirst())
        process.standardOutput = pipe

        guard (try? process.run()) != nil else { return "" }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return String(data: data, encoding: .utf8) ?? ""
    }

}

private func open(template: String, query: String) {
    let escaped = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query

    if let url = URL(string: template.replacingOccurrences(of: "{}", with: escaped)) {
        NSWorkspace.shared.open(url)
    }
}

private let keyReturn: UInt16 = 36
private let keyEscape: UInt16 = 53
private let keyDelete: UInt16 = 51
private let keyUp: UInt16 = 126
private let keyDown: UInt16 = 125
private let keyLeft: UInt16 = 123
private let keyRight: UInt16 = 124
private let keyTab: UInt16 = 48
