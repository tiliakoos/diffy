import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = DiffyStore()
    let launchAtLoginController = LaunchAtLoginController()
    let updaterController = UpdaterController()

    private var statusItemManager: StatusItemManager?
    private var mainWindowController: MainWindowController?
    private var controlService: ControlService?

    private static let hasLaunchedBeforeKey = "DiffyHasLaunchedBefore"

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        store.load()

        mainWindowController = MainWindowController(store: store)

        statusItemManager = StatusItemManager(store: store) { [weak self] in
            self?.mainWindowController?.show()
        }

        store.start()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [store] _ in
            MainActor.assumeIsolated { store.retryMachines() }
        }

        let controlService = ControlService(store: store, launchAtLogin: launchAtLoginController)
        controlService.start()
        self.controlService = controlService

        let defaults = UserDefaults.standard
        if defaults.bool(forKey: Self.hasLaunchedBeforeKey) == false {
            defaults.set(true, forKey: Self.hasLaunchedBeforeKey)
            mainWindowController?.show()
        }
    }

    /// Reopening from the Dock, Finder or Spotlight shows the window — the only way back in
    /// when every group is hidden from the menu bar.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindowController?.show()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        controlService?.stop()
        store.stop()
    }
}
