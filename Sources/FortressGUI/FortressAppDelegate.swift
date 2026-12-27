import AppKit
import SwiftUI
import ServiceManagement
import Combine

@MainActor
final class FortressController: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    static var shared: FortressController?

    let model = AppModel()
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private var titleTimer: Timer?
    private var cancellable: AnyCancellable?

    override init() {
        super.init()
        FortressController.shared = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        enforceSingleInstance()
        model.owner = self
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        fillMenu()
        updateTrayIcon()
        titleTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTitle() }
        }
        model.startPolling()
        // Сеть нужен и с закрытым окном: так демон переключает профиль на незнакомых сетях
        model.wifi.onSSIDChange = { [weak model] in model?.reportSsid($0) }
        model.wifi.start()

        // После сна ссылка на pf теряется чаще всего — не ждём минутного дозора
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemWoke(_:)),
            name: NSWorkspace.didWakeNotification, object: nil)

        // разово: предложить автозапуск при первой установке
        let d = UserDefaults.standard
        if !d.bool(forKey: "fortress.loginItemPrompted") {
            d.set(true, forKey: "fortress.loginItemPrompted")
            // Регистрируем только установленную копию: запущенная из Downloads
            // запись в Background Task Management осталась бы битой после
            // переезда приложения в /Applications.
            if Bundle.main.bundlePath == "/Applications/Fortress.app",
               SMAppService.mainApp.status == .notRegistered {
                do { try SMAppService.mainApp.register() }
                catch { model.lastError = "Не удалось добавить в автозапуск: \(error.localizedDescription)" }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    @objc private func systemWoke(_ note: Notification) {
        model.wifi.pollNow()
        model.ensurePfNow()
        model.refresh()
    }

    // MARK: - Single instance

    /// Значок в меню-баре должен быть один: лишние экземпляры Fortress убираем.
    private func enforceSingleInstance() {
        let mine = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let others = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.dmitry.fortress.app")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        guard !others.isEmpty else { return }
        for other in others {
            if other.bundleURL?.resolvingSymlinksInPath() == mine {
                // этот же бандл уже запущен — поднимаем его и выходим сами
                other.activate()
                NSApp.terminate(nil)
                return
            }
            // другая копия (например, старая сборка после установки) — замещаем её
            other.forceTerminate()
        }
    }

    /// Перезапуск уже установленной копии из /Applications (после успешной установки).
    static func relaunchFromApplications() {
        let target = "/Applications/Fortress.app"
        guard FileManager.default.fileExists(atPath: target) else {
            NSApp.terminate(nil); return
        }
        // Путь — константа, поэтому подстановки в shell здесь нет. Ждём секунду,
        // чтобы новый экземпляр не столкнулся с ещё живым старым в
        // enforceSingleInstance (тот активировал бы старый и завершился).
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open /Applications/Fortress.app"]
        try? task.run()
        NSApp.terminate(nil)
    }

    // MARK: - Tray

    private var iconSymbol: String {
        let s = model.status
        if !model.installed { return "questionmark.shield" }
        if !model.connected { return "shield.slash" }
        if !s.enabled { return "shield" }
        // правила без активного pf ничего не фильтруют — показываем это честно
        if !s.pfEnabled || !s.anchorLoaded { return "exclamationmark.shield" }
        return "lock.shield.fill"
    }

    private func updateTrayIcon() {
        guard statusItem != nil else { return }
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: iconSymbol, accessibilityDescription: "Fortress") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "🛡"
            }
        }
        updateTitle()
    }

    private func updateTitle() {
        guard let button = statusItem?.button else { return }
        let protected = model.installed && model.connected
            && model.status.enabled && model.status.pfEnabled && model.status.anchorLoaded
        if protected {
            button.title = button.image == nil ? "🛡" : ""
        } else {
            button.title = " не защищено"
        }
    }

    /// Меню открывается по клику сам (target/action на кнопке тогда не вызывается),
    /// поэтому пересобираем его в menuNeedsUpdate.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        model.refresh()
        fillMenu()
    }

    private var menuOpen = false
    func menuWillOpen(_ menu: NSMenu) { menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    private var stateText: String {
        let s = model.status
        if !model.installed { return "Fortress не установлен" }
        if !model.connected { return "Демон не отвечает" }
        if s.enabled {
            if !s.pfEnabled { return "Пакетный фильтр остановлен — демон поднимает его заново" }
            if !s.anchorLoaded { return "Правил Fortress в ядре нет — демон переустанавливает их" }
            return "Защищено · \(profileTitle(s.appliedProfile))" + (s.ssid.isEmpty ? "" : " · \(s.ssid)")
        }
        return "Защита выключена"
    }

    private func fillMenu() {
        guard let menu = statusItem.menu else { return }
        menu.removeAllItems()
        let s = model.status

        @discardableResult
        func add(_ title: String, _ action: Selector?, key: String = "") -> NSMenuItem? {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
            return item
        }

        let stateItem = add(stateText, nil)
        stateItem?.isEnabled = false
        menu.addItem(.separator())

        if model.connected {
            let on = s.enabled
            add(on ? "Выключить защиту" : "Включить защиту", #selector(toggleEnabled), key: "e")
            let profilesItem = add("Профиль по умолчанию", nil)
            let sub = NSMenu()
            for p in profiles {
                let it = NSMenuItem(title: "\(p.icon) \(p.title)", action: #selector(selectProfile(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = p.id
                it.state = s.profile == p.id ? .on : .off
                sub.addItem(it)
            }
            profilesItem?.submenu = sub
            add(model.selfTestRunning ? "Проверка защиты…" : "Проверить защиту",
                #selector(runProtectionTest))
            menu.addItem(.separator())
        }

        add("Открыть Fortress…", #selector(openSettings), key: ",")
        let login = add("Запускать при входе", #selector(toggleLoginItem))
        login?.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if !model.installed {
            add("Установить Fortress…", #selector(openInstall))
        }
        menu.addItem(.separator())
        add("Снять все настройки и удалить…", #selector(openUninstall))
        add("Выйти из Fortress", #selector(quit), key: "q")
    }


    // MARK: - Actions

    @objc private func toggleEnabled() { model.setEnabled(!model.status.enabled) }
    @objc private func selectProfile(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { model.setProfile(id) }
    }
    @objc private func openSettings() {
        // Иначе после «Установить…» окно вечно показывает страницу установки,
        // даже когда демон уже давно на месте.
        model.showInstallPage = false
        showWindow()
    }

    @objc private func runProtectionTest() {
        guard !model.selfTestRunning else { return }
        model.runSelfTest { [weak self] r in
            guard let self else { return }
            self.fillMenu()
            let alert = NSAlert()
            alert.messageText = r?.headline ?? "Демон не ответил"
            alert.informativeText = r?.summary ?? "Не удалось получить ответ от fortressd."
            alert.runModal()
        }
        fillMenu()
    }
    @objc private func openInstall() {
        model.showInstallPage = true
        showWindow()
    }
    @objc private func openUninstall() {
        let alert = NSAlert()
        alert.messageText = "Удалить Fortress?"
        alert.informativeText = "Будут сняты правила файервола, демон, приложение и все настройки. Понадобится пароль администратора."
        alert.addButton(withTitle: "Удалить")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        model.busyMessage = "Удаление…"
        // Снимаем login item до удаления бандла: иначе запись останется в
        // System Settings → Login Items и будет указывать в пустоту.
        try? SMAppService.mainApp.unregister()
        fillMenu()
        // Скрипт больше не убивает GUI (pkill в начале обрывал удаление):
        // приложение завершится само по маркеру успеха.
        runAdminScript(named: "uninstall.sh") { [weak self] text in
            guard let self else { return }
            self.model.busyMessage = nil
            if text.contains("FORTRESS_UNINSTALL_OK") {
                NSApp.terminate(nil)
            } else {
                self.model.lastError = "Удаление не выполнено: \(text.prefix(200))"
                self.fillMenu()
            }
        }
    }
    @objc private func toggleLoginItem() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
        }
        fillMenu()
    }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Window

    func showWindow() {
        if window == nil {
            let hosting = NSHostingController(rootView: ContentView(model: model))
            let w = NSWindow(contentViewController: hosting)
            w.title = "Fortress"
            // Единая поверхность: заголовок скрыт, контент уходит под трафик-лайтсы,
            // поэтому шапка-градиент читается как часть окна, а не врезка в нём.
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.titlebarSeparatorStyle = .none
            w.isMovableByWindowBackground = true
            w.setContentSize(NSSize(width: 640, height: 760))
            w.minSize = NSSize(width: 560, height: 520)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        model.windowVisible = true
        // Свёрнутое окно не появляется по makeKeyAndOrderFront — разворачиваем.
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        model.wifi.pollNow()
        model.refresh()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        model.windowVisible = false
        return false
    }

    // Видимость окна, а не фокус: раньше потеря фокуса отключала тяжёлый опрос
    // `states`, хотя окно оставалось на экране.
    func windowDidMiniaturize(_ notification: Notification) {
        model.windowVisible = false
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        model.windowVisible = true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.windowVisible = true
    }

    // обновление трея при любом изменении состояния
    func modelStateDidChange() {
        updateTrayIcon()
        // если меню уже открыто — обновляем строку состояния и пункт тумблера
        guard let menu = statusItem?.menu, menuOpen else { return }
        menu.items.first?.title = stateText
        if model.connected, model.installed {
            menu.items.first(where: { $0.action == #selector(toggleEnabled) })?.title =
                model.status.enabled ? "Выключить защиту" : "Включить защиту"
        }
    }
}
