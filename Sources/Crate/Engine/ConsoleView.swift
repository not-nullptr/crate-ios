// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftTerm
import SwiftUI

/// The VM's console as a terminal: SwiftTerm (MIT) draws what the guest prints
/// and turns typing into the bytes a terminal sends.
struct ConsoleView: UIViewRepresentable {
    let bridge: ConsoleBridge
    /// Each new value brings the keyboard up: iPhone Duo folded like a laptop,
    /// its half below the fold made for one.
    var keyboardRequests = 0
    /// Folded like that: the terminal's height, above the fold, and where the
    /// half below the fold starts, where its key row goes (ConsoleHost).
    var openHeight: CGFloat?
    var keysTop: CGFloat?

    func makeCoordinator() -> Coordinator {
        Coordinator(bridge: bridge)
    }

    func makeUIView(context: Context) -> ConsoleHost {
        let host = ConsoleHost()
        let view = host.terminal
        view.terminalDelegate = context.coordinator
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.92, alpha: 1)
        view.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        // The replay of what the guest printed so far (connect hands it over
        // at once, and SwiftTerm answers as it reads) holds its old questions
        // to the terminal, such as systemd asking at boot where the cursor is.
        // Answered now, long after the asker gave up, the answers would reach
        // whatever reads the console next: the login prompt, as typed text.
        context.coordinator.answering = false
        bridge.connect { [weak view] bytes in
            view?.feed(byteArray: bytes[...])
        }
        context.coordinator.answering = true
        return host
    }

    func updateUIView(_ host: ConsoleHost, context: Context) {
        host.openHeight = openHeight
        host.keysTop = keysTop
        if keyboardRequests != context.coordinator.keyboardRequests {
            context.coordinator.keyboardRequests = keyboardRequests
            host.terminal.becomeFirstResponder()
        }
    }

    static func dismantleUIView(_ host: ConsoleHost, coordinator: Coordinator) {
        coordinator.bridge.disconnect()
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let bridge: ConsoleBridge
        /// False while replaying old output, whose questions are stale.
        var answering = true
        /// ConsoleView.keyboardRequests, as last acted on.
        var keyboardRequests = 0

        init(bridge: ConsoleBridge) {
            self.bridge = bridge
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            guard answering else { return }
            bridge.send(data)
        }

        /// The view's grid is the guest's: the virtio console's tty reports it
        /// from here, and a full-screen program relayouts for it, SIGWINCH and
        /// all, as the iPhone turns or folds.
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            bridge.sizeChanged(cols: newCols, rows: newRows)
        }
        // A console has no title and no working directory; the rest needs
        // nothing yet.
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {
            UIPasteboard.general.setData(content, forPasteboardType: "public.utf8-plain-text")
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// The terminal, and below the fold its key row, with iPhone Duo folded like a
/// laptop. iOS then gives the keyboard the whole half below the fold and puts
/// an input accessory just above it, so SwiftTerm's row would sit above the
/// fold, over the terminal. Folded, this row of crate's own takes its place
/// below the fold, while the keyboard is up; unfolded, SwiftTerm's is back.
final class ConsoleHost: UIView {
    let terminal = ConsoleTerminal(frame: .zero)
    /// SwiftTerm's own row, as the terminal came with it.
    private let standardRow: UIView?
    private lazy var foldRow = makeFoldRow()

    /// See ConsoleView.openHeight.
    var openHeight: CGFloat? {
        didSet { if openHeight != oldValue { setNeedsLayout() } }
    }

    /// See ConsoleView.keysTop.
    var keysTop: CGFloat? {
        didSet {
            guard keysTop != oldValue else { return }
            if (keysTop == nil) != (oldValue == nil) {
                terminal.inputAccessoryView = keysTop == nil ? standardRow : nil
                if terminal.isFirstResponder { terminal.reloadInputViews() }
            }
            setNeedsLayout()
        }
    }

    init() {
        standardRow = terminal.inputAccessoryView
        super.init(frame: .zero)
        backgroundColor = .black
        addSubview(terminal)
        terminal.onFocusChange = { [weak self] in self?.setNeedsLayout() }
        // The terminal applied a Ctrl latched on the row to a key typed.
        NotificationCenter.default.addObserver(self, selector: #selector(controlUsed),
                                               name: .terminalViewControlModifierReset, object: terminal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        terminal.frame = CGRect(x: 0, y: 0, width: bounds.width,
                                height: openHeight.map { min($0, bounds.height) } ?? bounds.height)
        guard let keysTop, terminal.isFirstResponder else {
            if foldRow.superview != nil {
                foldRow.releaseAll()
                foldRow.removeFromSuperview()
            }
            return
        }
        if foldRow.superview == nil { addSubview(foldRow) }
        foldRow.frame = CGRect(x: 0, y: keysTop + 6, width: bounds.width, height: DisplayKeyBar.height)
    }

    @objc private func controlUsed() {
        foldRow.unlatch()
    }

    /// The display's row, sending what SwiftTerm's sends: Esc, Tab, the
    /// function keys and the arrows as the terminal's escape sequences, the
    /// symbols typed, and Ctrl as the terminal's own, for the next key typed.
    private func makeFoldRow() -> DisplayKeyBar {
        let row = DisplayKeyBar(hasSuper: false)
        row.onKey = { [weak self] code, down in
            guard down, let terminal = self?.terminal else { return }
            let app = terminal.getTerminal().applicationCursor
            switch code {
            case 1: terminal.send([0x1b])
            case 15: terminal.send([0x09])
            case 103: terminal.send(app ? EscapeSequences.moveUpApp : EscapeSequences.moveUpNormal)
            case 108: terminal.send(app ? EscapeSequences.moveDownApp : EscapeSequences.moveDownNormal)
            case 105: terminal.send(app ? EscapeSequences.moveLeftApp : EscapeSequences.moveLeftNormal)
            case 106: terminal.send(app ? EscapeSequences.moveRightApp : EscapeSequences.moveRightNormal)
            case 59...68: terminal.send(EscapeSequences.cmdF[Int(code - 59)])
            // Ctrl's own code comes with a key it was latched for: the
            // terminal's Ctrl, not a keystroke.
            default: break
            }
        }
        row.onSymbol = { [weak self] text in self?.terminal.insertText(text) }
        row.onControlLatch = { [weak self] on in self?.terminal.controlModifier = on }
        row.onDismiss = { [weak self] in _ = self?.terminal.resignFirstResponder() }
        return row
    }
}

/// SwiftTerm's terminal, saying when it takes or gives up the keyboard, for
/// ConsoleHost's key row.
final class ConsoleTerminal: TerminalView {
    var onFocusChange: (() -> Void)?

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        onFocusChange?()
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        onFocusChange?()
        return resigned
    }
}
