/**
 * [INPUT]: Uses AppKit window presentation, hosted app views, and an isolated Debug window request.
 * [OUTPUT]: Creates production windows and presents the same main window for displayed benchmarks.
 * [POS]: Owns window creation, hosting, and placement for the app.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

/// Builds Ensembyte's windows the way the app builds its settings window: a plain titled AppKit window
/// with a clear background and a SwiftUI glass pane, so no scene background draws a second corner.
/// Every window is a `DCDisplayCycleGuardedWindow`: SwiftUI under a transparent title bar makes
/// AppKit evaluate the view graph inside its own display cycle, and the guard is what keeps the
/// passes that evaluation asks for from ending the app on macOS 26 and later.
@MainActor
final class WindowManager {
    static let shared = WindowManager()

    let model = AppModel()

    private var mainWindow: NSWindow?
    /// What held the keyboard in the main window when Settings took it over, given back on
    /// the way out so the composer is still where the caret was.
    private weak var responderBeforeSettings: NSResponder?

    private enum Size {
        static let main = NSSize(width: 1320, height: 860)
        static let mainMinimum = NSSize(width: 860, height: 560)
    }

    private static let mainFrameName = "EnsembyteMainWindow"
    private static let legacyMainFrameName = "SwarmCodeMainWindow"

    func showMain() {
        let window = mainWindow ?? makeMainWindow()
        mainWindow = window
        present(window)
    }

    /// Settings takes over the main window rather than opening one of its own (see
    /// `SettingsNavigation`). A page, when given, is the one it lands on.
    func showSettings(page: SettingsPage? = nil) {
        let window = mainWindow ?? makeMainWindow()
        mainWindow = window
        let navigation = SettingsNavigation.shared
        if !navigation.isPresented {
            // The chats stay built under Settings: the composer would go on taking keys unseen.
            responderBeforeSettings = window.firstResponder
            window.makeFirstResponder(nil)
        }
        navigation.present(page: page)
        present(window)
    }

    /// Back to the chats, with the keyboard where it was before Settings opened.
    func hideSettings() {
        let navigation = SettingsNavigation.shared
        guard navigation.isPresented else { return }
        navigation.dismiss()
        guard let window = mainWindow else { return }
        if let view = responderBeforeSettings as? NSView, view.window === window {
            window.makeFirstResponder(view)
        } else {
            window.makeFirstResponder(nil)
        }
        responderBeforeSettings = nil
    }

    /// The Settings shortcut: opens it, or, with it open in front, goes back to the chats.
    func toggleSettings() {
        if SettingsNavigation.shared.isPresented, let mainWindow, mainWindow.isKeyWindow {
            hideSettings()
        } else {
            showSettings()
        }
    }

    private func present(_ window: NSWindow) {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeMainWindow(restoreFrame: Bool = true) -> NSWindow {
        let window = makeWindow(title: AppInfo.name, size: Size.main, resizable: true, windowClass: ThreadWindow.self) { RootView() }
        (window as? ThreadWindow)?.selectThread = { [weak model] offset in model?.selectThread(offset: offset) }
        (window as? ThreadWindow)?.selectThreadNumber = { [weak model] number in model?.selectThread(number: number) }
        (window as? ThreadWindow)?.escapeSettings = { [weak self] in
            guard SettingsNavigation.shared.isPresented else { return false }
            self?.hideSettings()
            return true
        }
        window.contentMinSize = Size.mainMinimum
        if !restoreFrame || (!window.setFrameUsingName(Self.mainFrameName) && !window.setFrameUsingName(Self.legacyMainFrameName)) {
            window.center()
        }
        if restoreFrame { window.setFrameAutosaveName(Self.mainFrameName) }
        return window
    }

    #if DEBUG
    func makeBenchmarkWindow() -> NSWindow {
        let window = makeMainWindow(restoreFrame: false)
        window.title = "Ensembyte benchmark fixture"
        mainWindow = window
        return window
    }

    func presentBenchmarkWindow(_ window: NSWindow) {
        present(window)
        window.orderFrontRegardless()
    }
    #endif

    /// The main window for the website captures: the same window, at a fixed size, with
    /// no frame autosave, so the run never reads or writes where the real window sits.
    func makeCaptureWindow(size: NSSize) -> NSWindow {
        makeWindow(title: AppInfo.name, size: size, resizable: true) { RootView() }
    }

    private func makeWindow<Content: View>(
        title: String,
        size: NSSize,
        resizable: Bool,
        windowClass: DCDisplayCycleGuardedWindow.Type = DCDisplayCycleGuardedWindow.self,
        @ViewBuilder content: () -> Content
    ) -> NSWindow {
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if resizable { style.insert(.resizable) }
        let frame = NSRect(origin: .zero, size: size)
        let window = windowClass.init(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.animationBehavior = .documentWindow
        window.tabbingMode = .disallowed
        WindowChrome.configure(window)

        let liveResize = WindowLiveResize(window: window)
        let hosting = FrameHostingView(rootView: AnyView(HostedRoot(model: model, liveResize: liveResize, content: content())))
        hosting.frame = frame
        let container = NSView(frame: frame)
        container.addSubview(hosting)
        window.contentView = container
        return window
    }
}

/// Whether the window is being dragged to a new size right now. Views read it from the
/// environment to hold their settle animations and heavier layout work until the drag
/// ends: a spring restarted on every frame of a live resize is what made panels lag
/// behind the window and land somewhere else. Flipped by AppKit's live-resize
/// notifications for this one window, so a resize elsewhere leaves it alone.
@MainActor @Observable
final class WindowLiveResize {
    private(set) var isActive = false
    /// Whether the sidebar's edge or the terminal's divider is being dragged: the pane
    /// changes width or height every frame the way a live resize does, so the timeline
    /// steps its row width and holds its animations exactly as it does for one. Written
    /// by the chat view, which is where both drags are observed.
    var isPaneResizing = false
    /// The window or a pane is being dragged to a new size right now.
    var isReshaping: Bool { isActive || isPaneResizing }

    /// The window keeps this alive for as long as it exists, so the observations are
    /// never taken down: a window is not made twice.
    init(window: NSWindow) {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isActive = true }
        }
        center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isActive = false }
        }
    }
}

/// Shared environment for every hosted window, plus the app-wide appearance choice.
private struct HostedRoot<Content: View>: View {
    let model: AppModel
    let liveResize: WindowLiveResize
    let content: Content

    var body: some View {
        content
            .modifier(HostedEnvironment(model: model, liveResize: liveResize))
            .preferredColorScheme(model.settings.theme.spec.scheme)
            .onChange(of: model.settings.theme, initial: true) { _, theme in
                NSApp.appearance = switch theme.spec.scheme {
                case nil: nil
                case .light: NSAppearance(named: .aqua)
                case .dark: NSAppearance(named: .darkAqua)
                @unknown default: nil
                }
            }
    }
}

/// The environment every hosted view tree starts from: a window's root, and a chat column
/// hosted on its own inside the main window (see `ThreadColumns`).
struct HostedEnvironment: ViewModifier {
    let model: AppModel
    let liveResize: WindowLiveResize

    func body(content: Content) -> some View {
        content
            .environment(model)
            .environment(liveResize)
            .buttonBorderShape(.capsule)
            .modifier(ThemeTint(theme: model.settings.theme))
    }
}

/// Tints prominent glass buttons, toggles and progress views with the
/// theme's accent. System/Light/Dark keep the system control accent.
private struct ThemeTint: ViewModifier {
    let theme: AppTheme

    func body(content: Content) -> some View {
        content.tint(theme.spec.accent)
    }
}

/// Lets the frame it is given define the hosting view's size instead of the content
/// hugging it: a window's content view, or a chat column filling the detail pane.
final class FrameHostingView: NSHostingView<AnyView> {
    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = []
        safeAreaRegions = []
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = [.width, .height]
    }

    @MainActor required dynamic init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Every window here holds focusable text (the composer, a search field), so the
    /// answer is always yes. SwiftUI's own answer searches the whole view tree for a
    /// navigable item, and AppKit asks on every display cycle while content scrolls
    /// under the title bar to work out the window's drag region.
    override var acceptsFirstResponder: Bool { true }

    /// A hidden chat column keeps its buttons' shortcuts to itself: AppKit offers a chord to
    /// hidden views too, and a Return meant for the shown column's card must not land on
    /// one behind it, nor one under Settings, which hides the pane the columns sit in.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        !isHiddenOrHasHiddenAncestor && super.performKeyEquivalent(with: event)
    }
}
