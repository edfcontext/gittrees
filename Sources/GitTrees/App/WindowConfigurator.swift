import AppKit
import SwiftUI

/// Applies the window settings SwiftUI does not expose on macOS.
///
/// The window *title* is deliberately not one of them: it is owned by
/// `.navigationTitle` in `MainView`, which shows the repository's name. Setting
/// `window.title` here too made the two race — whichever ran last won — so the
/// same window showed the bare name in one moment and a prefixed name the next.
struct WindowConfigurator: NSViewRepresentable {
    var onBecomeKey: (NSWindow) -> Void = { _ in }
    var onWillClose: () -> Void = {}
    var onAttach: (NSWindow) -> Void = { _ in }
    var onResignKey: ((NSWindow) -> Void)?

    func makeNSView(context: Context) -> BecomeKeyView {
        let view = BecomeKeyView()
        view.onBecomeKey = onBecomeKey
        view.onWillClose = onWillClose
        view.onAttach = onAttach
        view.onResignKey = onResignKey
        return view
    }

    func updateNSView(_ view: BecomeKeyView, context: Context) {
        view.onBecomeKey = onBecomeKey
        view.onWillClose = onWillClose
        view.onAttach = onAttach
        view.onResignKey = onResignKey
        view.window?.minSize = NSSize(width: 860, height: 520)
        // Session restore is ours: reopen the repositories that were open, not
        // however many empty windows AppKit last snapshot.
        view.window?.isRestorable = false
    }
}

/// Observes its window becoming key so each repository window can register as the
/// target for Settings and menu commands.
final class BecomeKeyView: NSView {
    var onBecomeKey: (NSWindow) -> Void = { _ in }
    var onWillClose: () -> Void = {}
    var onAttach: (NSWindow) -> Void = { _ in }
    var onResignKey: ((NSWindow) -> Void)?
    private var didNotifyClose = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        didNotifyClose = false
        guard let window else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, !self.didNotifyClose else { return }
            self.onAttach(window)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(becameKey),
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
        if onResignKey != nil {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(resignedKey),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(willClose),
            name: NSWindow.willCloseNotification,
            object: window
        )
        if window.isKeyWindow {
            becameKey()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func becameKey() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, !self.didNotifyClose else { return }
            self.onBecomeKey(window)
        }
    }

    @objc private func resignedKey() {
        if let window { onResignKey?(window) }
    }

    @objc private func willClose() {
        guard !didNotifyClose else { return }
        didNotifyClose = true
        onWillClose()
    }
}
