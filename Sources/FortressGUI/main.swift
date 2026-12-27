import AppKit

// Fortress — фоновое приложение: живёт в меню-баре, окна в Dock нет.
MainActor.assumeIsolated {
    let delegate = FortressController()
    let app = NSApplication.shared
    app.delegate = delegate
    app.run()
}
