import SwiftUI
import AppKit
import CoreLocation

struct ProfileInfo {
    let id: String
    let icon: String
    let symbol: String
    let title: String
    let detail: String
}

let profiles: [ProfileInfo] = [
    ProfileInfo(id: "trusted", icon: "🏠", symbol: "house.fill", title: "Домашняя сеть",
                detail: "Входящие из локальной подсети разрешены: AirPlay, принтеры, файловые сервисы. Из интернета — только ответ на ваши соединения."),
    ProfileInfo(id: "standard", icon: "🌐", symbol: "globe", title: "Обычный",
                detail: "Из интернета не проходит ничего, кроме служебного (DHCP, multicast). Подходит для любого сетевого окружения."),
    ProfileInfo(id: "strict", icon: "🛡️", symbol: "shield.lefthalf.filled", title: "Публичная сеть",
                detail: "Максимально строго: только DHCP и соседнее обнаружение IPv6. Для кофеен и аэропортов. Незнакомые Wi-Fi сети получают его автоматически."),
]

func profileTitle(_ id: String) -> String {
    profiles.first { $0.id == id }?.title ?? id
}

func profileSymbol(_ id: String) -> String {
    profiles.first { $0.id == id }?.symbol ?? "questionmark.shield"
}

/// «Когда демон в последний раз тянул списки» — по-человечески.
func listAgeText(_ seconds: Int) -> String {
    guard seconds >= 0 else { return "списки ещё не загружались" }
    if seconds < 90 { return "списки обновлены только что" }
    if seconds < 3600 { return "списки обновлены \(seconds / 60) мин назад" }
    // Больше суток без обновления = что-то не так (нет сети, список упал),
    // «обновлены 214827 ч назад» читатель не расшифрует.
    if seconds >= 24 * 3600 { return "списки давно не обновлялись — нажмите «обновить»" }
    return "списки обновлены \(seconds / 3600) ч назад"
}

/// Начало предложения — с большой буквы (текст возраста списков вставляется
/// в середину подписи, после точки).
func sentenceStart(_ s: String) -> String {
    guard let first = s.first else { return s }
    return String(first).uppercased() + s.dropFirst()
}

/// Плитки с длинным списком доменов или URL: столбиком они съедают экран,
/// а перенос по словам читается как облако тегов.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 480
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX {
                x = bounds.minX; y += rowHeight + spacing; rowHeight = 0
            }
            v.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    /// UIState и WiFiMonitor — отдельные ObservableObject: без подписки на них
    /// ввод в редакторе списков и смена SSID не инвалидировали представление
    /// (оно обновлялось только раз в 2,5 с вместе с опросом демона).
    @ObservedObject private var ui: UIState
    @ObservedObject private var wifi: WiFiMonitor

    init(model: AppModel) {
        self.model = model
        self._ui = ObservedObject(wrappedValue: model.ui)
        self._wifi = ObservedObject(wrappedValue: model.wifi)
    }

    var body: some View {
        Group {
            if model.needsInstall {
                InstallView(model: model)
            } else {
                mainView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backdrop)
        // Один узел, где состояние защиты становится цветом: всё, что ниже,
        // красится само — зелёный при работающем щите, красный при выключенном.
        .environment(\.fortressAccent, mood.tint)
    }

    /// Акцент текущего настроения интерфейса.
    private var accent: Color { mood.tint }

    /// Фон окна: не плоская серость, а лёгкий вертикальный градиент от цвета
    /// окна к чуть более тёплому тону — так карточки с тенью читаются объёмно.
    private var backdrop: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            LinearGradient(colors: [Color.clear,
                                    accent.opacity(0.045),
                                    Color.clear],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }

    private var mood: FortressMood {
        if !model.connected { return .offline }
        guard model.status.enabled else { return .off }
        guard model.status.pfEnabled else { return .pfDown }
        guard model.status.anchorLoaded else { return .noRules }
        return .protected
    }

    private var navigation: some View {
        HStack(spacing: 4) {
            ForEach(Array(UIState.Section.allCases.enumerated()), id: \.offset) { index, item in
                let selected = item == ui.section
                Button {
                    ui.section = item
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.symbol)
                        Text(item.rawValue)
                    }
                    .font(.callout.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .fill(selected ? accent.opacity(0.16) : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                .help("\(item.rawValue)  ⌘\(index + 1)")
            }
        }
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.hairline))
    }

    private var mainView: some View {
        VStack(spacing: 0) {
            navigation.padding(.top, 24).padding(.bottom, 10)
            if ui.section != .overview, let busy = model.busyMessage {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.callout)
                    Spacer()
                }.padding(.bottom, 10)
            }
            if let error = model.pollError ?? model.lastError {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FortressTheme.warn)
                    Text(error).font(.callout).textSelection(.enabled)
                    Spacer()
                    if model.pollError != nil {
                        Button("Повторить") { model.refresh() }
                    } else {
                        Button("Закрыть") { model.lastError = nil }
                    }
                }
                .padding(10)
                .background(FortressTheme.warn.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                .padding(.bottom, 10)
            }
            ScrollView {
                VStack(spacing: 14) {
                    switch ui.section {
                    case .overview:
                        hero
                        stats
                        adSummary
                        selfTestCard
                    case .networks:
                        profileCard
                        networkCard
                    case .ads:
                        adsCard
                    case .connections:
                        liveCard
                    }
                    footnote
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 4)
            }
            .id(ui.section)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
    }

    private var adSummary: some View {
        let s = model.status
        let updating = s.fetchingLists || s.rebuildingAds
        let warning = s.adsRefreshFailed || s.listFailures > 0
        return Button {
            ui.section = .ads
        } label: {
            HStack(spacing: 12) {
                IconChip(symbol: warning ? "exclamationmark.triangle.fill" : "nosign",
                         tint: warning ? FortressTheme.warn : FortressTheme.coral, size: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Реклама и трекеры").font(.headline)
                    Text(adDetail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if updating { ProgressView().controlSize(.small) }
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .card()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Открыть настройки блокировки рекламы")
    }

    private var adDetail: String {
        let s = model.status
        if !model.connected { return "Нет связи с Fortress" }
        if s.fetchingLists { return "Загрузка списков…" }
        if s.rebuildingAds { return "Обновление IP-адресов…" }
        if s.adsRefreshFailed { return "Не удалось обновить IP-адреса" }
        if s.listFailures > 0 { return "Недоступных источников: \(s.listFailures)" }
        if !s.blockAds { return "Блокировка рекламы выключена" }
        if !s.enabled || !s.pfEnabled || !s.anchorLoaded { return "Блокировка приостановлена" }
        if s.adsCount == 0 { return "Нет адресов для блокировки" }
        return sentenceStart(listAgeText(s.lastListFetchAge))
    }

    // MARK: шапка

    private var hero: some View {
        HeroPanel(
            mood: mood,
            detail: subtitle,
            chips: heroChips,
            isOn: model.status.enabled,
            busy: model.busyMessage,
            toggleEnabled: model.connected,
            onToggle: { model.setEnabled($0) }
        )
    }

    private var subtitle: String {
        if !model.connected { return "Состояние защиты неизвестно. Fortress автоматически повторит запрос." }
        guard model.status.enabled else { return "Включите защиту переключателем справа." }
        guard model.status.pfEnabled else { return "Пакетный фильтр остановлен извне — демон поднимает его заново." }
        // Правила и включённый фильтр — разные вещи: без первых в якоре ничего
        // не дропается, и рисовать тут «защита включена» значит врать.
        guard model.status.anchorLoaded else { return "Правил Fortress в ядре нет — демон переустанавливает их." }
        let s = model.status
        let via = s.appliedProfile != s.profile ? " · свой профиль для этой сети" : ""
        return "\(profileTitle(s.appliedProfile))\(via)"
    }

    private var heroChips: [String] {
        let s = model.status
        var chips: [String] = []
        if model.connected { chips.append(s.pfEnabled ? "pf активен" : "pf выключен") }
        if model.connected { chips.append(s.anchorLoaded ? "Правила загружены" : "Нет правил") }
        if !s.ssid.isEmpty { chips.append(s.ssid) }
        return chips
    }

    // MARK: плитки

    private var stats: some View {
        let s = model.status
        return HStack(alignment: .top, spacing: 10) {
            StatTile(value: !model.connected ? "—" : s.adsCount.formatted(),
                     caption: "адресов",
                     symbol: "nosign",
                     tint: s.blockAds && s.enabled ? accent : FortressTheme.idle,
                     help: "Адресов в правилах блокировки pf")
            StatTile(value: !model.connected ? "—" : s.totalDomains.formatted(),
                     caption: "доменов",
                     symbol: "list.bullet.rectangle",
                     tint: FortressTheme.coral,
                     help: "Доменов в списках: seed + внешние списки + свои (\(s.listDomains.formatted()) из внешних)")
            StatTile(value: !model.connected || model.statesUnavailable ? "—" : model.statesTotal.formatted(),
                     caption: "соединений",
                     symbol: "waveform.path.ecg",
                     tint: FortressTheme.ok,
                     help: "Живых состояний в таблице pf")
            StatTile(value: !model.connected ? "—" : s.blockEvaluations.formatted(),
                     caption: "проверок",
                     symbol: "arrow.triangle.branch",
                     tint: s.blockEvaluations > 0 ? FortressTheme.ok : FortressTheme.warn,
                     help: "Проверок правил Fortress с момента последней загрузки правил")
        }
    }

    // MARK: самодиагностика

    private var selfTestCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(
                title: "Проверка защиты",
                symbol: "cross.case.fill",
                subtitle: "Проверяет доступ к обычным сайтам и блокировку рекламного адреса.",
                trailing: AnyView(
                    Button {
                        model.runSelfTest()
                    } label: {
                        if model.selfTestRunning {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Проверяю…")
                            }
                            .frame(minWidth: 92)
                        } else {
                            Label("Проверить", systemImage: "play.circle")
                                .frame(minWidth: 80)
                        }
                    }
                    .controlSize(.regular)
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .disabled(model.selfTestRunning || !model.connected)
                )
            )

            // Нулевой счётчик сам по себе ничего не доказывает: сразу после
            // перечитывания правил (или перезапуска демона) он и обязан быть
            // нулевым. Поэтому предупреждаем, только когда и проверка не
            // показала срабатываний — иначе карточка противоречила бы зелёному
            // вердикту под ней.
            if model.status.enabled && model.status.blockEvaluations == 0
                && (model.selfTest?.ruleHits ?? 0) == 0 {
                CalloutRow(symbol: "exclamationmark.shield.fill", tint: FortressTheme.warn,
                           text: "После загрузки правил счётчик ещё не изменился. Нажмите «Проверить», чтобы проверить фильтрацию.")
            }

            if model.selfTestRunning {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(accent)
            }

            if let r = model.selfTest {
                VerdictBanner(result: r)
            } else if !model.selfTestRunning {
                EmptyState(symbol: "questionmark.circle", text: "Проверку ещё не запускали — нажмите «Проверить».")
            }
        }
        .card()
    }

    // MARK: профили

    private var profileCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Профиль по умолчанию",
                          symbol: "slider.horizontal.3",
                          subtitle: "Применяется к доверенным сетям, если для них не выбран свой профиль.")
            ForEach(profiles, id: \.id) { p in
                ProfileRow(profile: p,
                           selected: model.status.profile == p.id,
                           applied: model.status.enabled && model.status.appliedProfile == p.id) {
                    model.setProfile(p.id)
                }
                .disabled(!model.connected || model.busyMessage != nil)
            }
        }
        .card()
    }

    // MARK: сети

    @ViewBuilder
    private var networkCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Доверенные сети",
                          symbol: "wifi",
                          subtitle: "Для новых сетей выбран профиль «\(profileTitle(model.status.unknownProfile))».")
            currentNetworkRow
            // Разрешение на геолокацию прячет только имя Wi-Fi: тип сети, профиль
            // и доверие работают и без него, поэтому не перекрываем карточку.
            if needsLocationPermission {
                locationCallout
            }
            unknownProfileRow
            trustedList
        }
        .card()
    }

    /// На macOS у CLAuthorizationStatus нет «when in use» — есть «разрешено» и
    /// всё остальное, поэтому решаем от обратного.
    private var locationAuthorized: Bool {
        switch wifi.authorization {
        case .notDetermined, .denied, .restricted: return false
        default: return true
        }
    }

    /// Просить разрешение имеет смысл на Wi-Fi: у проводной сети имени нет, и
    /// «разрешите геолокацию» тут ничего не изменит.
    private var needsLocationPermission: Bool {
        guard !locationAuthorized else { return false }
        switch wifi.kind {
        case .wifiAnonymous, .wifi: return true
        default: return false
        }
    }

    private var locationCallout: some View {
        VStack(alignment: .leading, spacing: 8) {
            CalloutRow(symbol: wifi.authorization == .notDetermined ? "location.fill" : "location.slash.fill",
                       tint: FortressTheme.warn,
                       text: wifi.authorization == .notDetermined
                           ? "Fortress видит тип сети, но не её имя: система спрашивает разрешение на геолокацию один раз."
                           : "Чтобы видеть имя Wi-Fi сети, разрешите Fortress доступ к геолокации: Системные настройки → Конфиденциальность и защита → Геолокация.")
            HStack(spacing: 10) {
                Button(wifi.authorization == .notDetermined ? "Разрешить геолокацию" : "Запросить снова") {
                    wifi.requestIfNeeded()
                }
                .buttonStyle(.borderedProminent).tint(accent)
                Button("Открыть настройки") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
                }
                .buttonStyle(.link)
            }
        }
    }

    /// Как назвать сеть человеку: тип соединения, а не «пустая строка = Wi-Fi
    /// не подключён». Провод, скрытая точка и отсутствие маршрута — три
    /// разных случая, и путать их нельзя.
    private func networkDisplay(_ kind: NetworkKind) -> (symbol: String, title: String, caption: String) {
        let trustedName = wifi.currentSSID
        let trusted = !trustedName.isEmpty && (model.status.knownNetworks.contains(trustedName)
                                                || model.status.networkProfiles[trustedName] != nil)
        let known = trusted ? "Сеть в списке доверенных"
                            : "Незнакомая сеть — применяется «\(profileTitle(model.status.unknownProfile))»"
        switch kind {
        case .offline:
            return ("network.slash", "Сеть не подключена",
                    "Маршрута по умолчанию нет — правила вступят в силу, как только он появится")
        case .wired:
            return ("cable.connector", "Проводная сеть",
                    trusted ? "Кабель: у него нет имени, доверяется вся «Проводная сеть» целиком"
                            : "У кабеля имени нет — доверие выдаётся всей «Проводной сети»")
        case .wifi(let name):
            return ("wifi", name, known)
        case .wifiAnonymous:
            return ("wifi", "Wi-Fi без имени",
                    needsLocationPermission
                        ? "Точка есть, имя скрыто системой: не хватает доступа к геолокации"
                        : "Скрытая сеть без SSID — профиль настраивается для «Wi-Fi без имени»")
        case .tunnel(let local):
            return ("network", local.isEmpty ? "Туннель" : "Туннель · \(local)",
                    "Под VPN профиль берётся от сети под туннелем, а не от самого туннеля")
        }
    }

    private var currentNetworkRow: some View {
        let cur = wifi.currentSSID
        let shown = networkDisplay(wifi.kind)
        let trusted = !cur.isEmpty && (model.status.knownNetworks.contains(cur)
                                        || model.status.networkProfiles[cur] != nil)
        return VStack(spacing: 10) {
            HStack(spacing: 11) {
                IconChip(symbol: shown.symbol, tint: trusted ? FortressTheme.ok : FortressTheme.idle, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(shown.title)
                        .font(.system(.body, design: .rounded).weight(.semibold))
                    Text(shown.caption)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if trusted {
                    StatusPill(text: "доверена", tint: FortressTheme.ok, symbol: "checkmark.seal.fill")
                } else if !cur.isEmpty {
                    Button("Доверить") { model.trustNetwork(cur) }
                        .controlSize(.small)
                        .disabled(!model.connected)
                }
            }
            if trusted, !cur.isEmpty { networkProfilePicker(for: cur) }
        }
        .padding(12)
        .hoverableRow(false)
    }

    private func networkProfilePicker(for ssid: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text("Свой профиль для «\(ssid)»")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(profiles, id: \.id) { p in
                    ChoicePill(title: p.title, symbol: p.symbol,
                               active: model.status.networkProfiles[ssid] == p.id) {
                        model.setNetworkProfile(ssid: ssid, profile: p.id)
                    }
                }
            }
            if model.status.networkProfiles[ssid] != nil {
                // «Базовый» — это отсутствие привязки: базовый профиль меняется
                // со временем, а жёсткая привязка переживела бы его.
                Button {
                    model.setNetworkProfile(ssid: ssid, profile: nil)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward.circle")
                        Text("Снять привязку — брать базовый профиль")
                    }
                    .font(.caption)
                }
                .buttonStyle(.link)
                .help("Базовый профиль меняется со временем: жёсткая привязка переживела бы смену")
            } else {
                Text("Сейчас: базовый (\(profileTitle(model.status.profile)))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var unknownProfileRow: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Профиль для новых незнакомых сетей")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(profiles, id: \.id) { p in
                    ChoicePill(title: p.title, symbol: p.symbol,
                               active: model.status.unknownProfile == p.id) {
                        model.setUnknownProfile(p.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var trustedList: some View {
        let trusted = model.status.knownNetworks.sorted()
        if trusted.isEmpty {
            EmptyState(symbol: "tray", text: "Доверенных сетей пока нет.")
        } else {
            VStack(spacing: 6) {
                ForEach(trusted, id: \.self) { s in
                    HStack(spacing: 9) {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(FortressTheme.ok)
                        Text(s).font(.callout)
                        Spacer()
                        Text("действует: \(profileTitle(model.effectiveProfile(for: s)))")
                            .font(.caption2).foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { model.status.networkProfiles[s] ?? "base" },
                            set: { model.setNetworkProfile(ssid: s, profile: $0 == "base" ? nil : $0) })) {
                            Text("базовый").tag("base")
                            ForEach(profiles, id: \.id) { Text($0.title).tag($0.id) }
                        }
                        .labelsHidden().fixedSize()
                        .help("Сейчас: \(profileTitle(model.effectiveProfile(for: s)))")
                        Button {
                            model.forgetNetwork(s)
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Убрать доверие: сеть снова будет считаться незнакомой")
                    }
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .hoverableRow()
                }
            }
        }
    }

    // MARK: реклама

    private var adsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(
                title: "Реклама и трекеры",
                symbol: "nosign",
                subtitle: model.status.blockAds
                    ? "Всего доменов: \(model.status.totalDomains.formatted()) (внешние списки: \(model.status.listDomains.formatted())); адресов блокировки: \(model.status.adsCount.formatted()). \(sentenceStart(listAgeText(model.status.lastListFetchAge)))."
                    : "Блокирует подключения к рекламным сетям и трекерам во всех приложениях.",
                trailing: AnyView(
                    Toggle("Блокировать рекламу", isOn: Binding(get: { model.status.blockAds },
                                             set: { model.setBlockAds($0) }))
                        .labelsHidden().toggleStyle(.switch)
                        .tint(accent)
                        .disabled(!model.connected || model.busyMessage != nil)
                )
            )

            HStack(spacing: 8) {
                TextField("Домен или несколько через запятую", text: Binding(
                    get: { ui.newDomains },
                    set: { ui.newDomains = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(!model.connected)
                    .onSubmit { addDomains() }
                Button("Добавить") { addDomains() }
                    .disabled(ui.newDomains.isEmpty || !model.connected)
                Button {
                    model.refreshAds()
                } label: {
                    Image(systemName: "arrow.clockwise.circle.fill").font(.system(size: 17))
                }
                .buttonStyle(.plain)
                .foregroundStyle(accent)
                .disabled(!model.connected || model.status.fetchingLists || model.status.rebuildingAds || model.busyMessage != nil)
                .accessibilityLabel("Обновить блокировку")
                .help("Обновить адреса блокировки")

            }
            if model.status.fetchingLists || model.status.rebuildingAds {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.status.fetchingLists ? "Загрузка списков…" : "Обновление IP-адресов…")
                        .font(.callout)
                }
            } else if model.status.adsRefreshFailed {
                CalloutRow(symbol: "exclamationmark.triangle.fill", tint: FortressTheme.danger,
                           text: "Не удалось обновить IP-адреса. Проверьте соединение и повторите обновление.")
            } else if model.status.listFailures > 0 {
                CalloutRow(symbol: "exclamationmark.triangle.fill", tint: .orange,
                           text: "Недоступных источников: \(model.status.listFailures). Где возможно, используются сохранённые данные.")
            }

            if !model.status.domains.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(model.status.domains.prefix(60), id: \.self) { d in
                        DomainChip(domain: d) { model.removeDomain(d) }
                    }
                }
                if model.status.domains.count > 60 {
                    Text("…и ещё \(model.status.domains.count - 60)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack(spacing: 11) {
                IconChip(symbol: "arrow.triangle.2.circlepath", tint: FortressTheme.coral, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Автозагрузка внешних списков").font(.callout)
                    Text("Списки обновляются сами каждые 6 часов, адреса пересобираются автоматически.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Автозагрузка списков", isOn: Binding(get: { model.status.autoUpdate },
                                         set: { model.setAutoUpdate($0) }))
                    .labelsHidden().toggleStyle(.switch)
                    .tint(accent)
                    .disabled(!model.connected)
            }
            ListsEditorView(model: model)
        }
        .card()
        .opacity(model.status.blockAds ? 1 : 0.72)
        .animation(.easeOut(duration: 0.25), value: model.status.blockAds)
    }

    // MARK: живые состояния

    private var liveCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Активные соединения pf",
                          symbol: "waveform.path.ecg",
                          subtitle: "Всего состояний в pf показано справа. Для поиска доступны первые 200 строк снимка.",
                          trailing: AnyView(
                            Text(model.statesUnavailable ? "—" : model.statesTotal.formatted())
                                .font(.system(.title3, design: .rounded).weight(.bold).monospacedDigit())
                                .foregroundStyle(accent)
                          ))
            if model.statesUnavailable {
                EmptyState(symbol: "wifi.exclamationmark", text: "Снимок соединений недоступен")
            } else if model.statesSample.isEmpty {
                EmptyState(symbol: model.status.enabled ? "tray" : "powerplug",
                           text: model.status.enabled ? "Соединений пока нет" : "Пакетный фильтр не активен")
            } else {
                let query = ui.connectionFilter.trimmed
                let matches = model.statesSample.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("IP-адрес, порт или протокол", text: $ui.connectionFilter)
                        .textFieldStyle(.plain)
                    if !ui.connectionFilter.isEmpty {
                        Button { ui.connectionFilter = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("Очистить поиск")
                    }
                    Text("\(matches.count) из \(model.statesSample.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(9).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                TerminalPanel(height: 300) {
                    if matches.isEmpty {
                        Text("Совпадений нет").foregroundStyle(.white.opacity(0.75))
                    }
                    ForEach(Array(matches.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Color(hex: 0x9FE0B2))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .card()
    }

    private var footnote: some View {
        HStack(spacing: 6) {
            Circle().fill(model.connected ? FortressTheme.ok : FortressTheme.warn)
                .frame(width: 6, height: 6)
            Text(model.connected ? "Связь с системной службой установлена" : "Нет связи с системной службой")
                .font(.caption).foregroundStyle(.secondary)
                .help("/usr/local/libexec/fortressd · com.apple/firewall/com.fortress")
            Spacer()
            Text("v" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func addDomains() {
        let list = ui.newDomains.split(whereSeparator: { ",; \n".contains($0) })
            .map(String.init).filter { !$0.isEmpty }
        guard model.connected, !list.isEmpty else { return }
        model.addDomains(list)
        ui.newDomains = ""
    }
}

// MARK: - Компоненты экранов

/// Строка-предупреждение с цветной полосой слева.
struct CalloutRow: View {
    let symbol: String
    let tint: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)
            Text(text).font(.callout).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: FortressTheme.rowRadius, style: .continuous)
            .fill(tint.opacity(0.10)))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 3)
                .padding(.vertical, 6).padding(.leading, 1)
        }
    }
}

struct VerdictBanner: View {
    let result: SelfTestResult

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: result.icon)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(result.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.headline)
                        .font(.system(.body, design: .rounded).weight(.semibold))
                    Text(result.detail.isEmpty ? "" : result.detail)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if let hits = result.ruleHits {
                    StatusPill(text: "срабатываний: \(hits)", tint: result.tint, symbol: "number")
                }
            }
            FlowLayout(spacing: 6) {
                if !result.blockedAddress.isEmpty {
                    MonoTag(text: "цель \(result.blockedAddress)", tint: result.tint)
                }
                if !result.controlAddress.isEmpty {
                    MonoTag(text: "контроль \(result.controlAddress)", tint: FortressTheme.coral)
                }
                if let count = result.blockAddresses {
                    MonoTag(text: "адресов в ядре: \(count)", tint: FortressTheme.idle)
                }
                ForEach(result.guardFailed, id: \.self) { g in
                    MonoTag(text: "нет ответа · \(g)", tint: result.tint)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
            .fill(result.tint.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
            .stroke(result.tint.opacity(0.28), lineWidth: 1))
    }
}

struct MonoTag: View {
    let text: String
    var tint: Color = FortressTheme.idle

    var body: some View {
        Text(text)
            .font(.system(size: 10, design: .monospaced))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(tint.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(tint.opacity(0.24), lineWidth: 1))
            .foregroundStyle(tint)
    }
}

struct DomainChip: View {
    let domain: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Text(domain).font(.system(size: 11, design: .monospaced))
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(Capsule().stroke(Color.hairlineStrong, lineWidth: 1))
    }
}

/// Карточка-опция профиля с радио-отметкой и подсветкой выбранного.
struct ProfileRow: View {
    let profile: ProfileInfo
    let selected: Bool
    let applied: Bool
    let action: () -> Void
    @Environment(\.fortressAccent) private var accent

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                IconChip(symbol: profile.symbol, tint: selected ? accent : FortressTheme.idle, size: 30)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(profile.title)
                            .font(.system(.body, design: .rounded)
                                .weight(selected ? .semibold : .regular))
                        if applied {
                            StatusPill(text: "действует сейчас", tint: accent,
                                       symbol: "checkmark.shield.fill")
                        }
                    }
                    Text(profile.detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(selected ? accent : Color.secondary.opacity(0.5))
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
                .fill(selected ? accent.opacity(0.07)
                               : Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
                .stroke(selected ? accent.opacity(0.55) : Color.hairline,
                        lineWidth: selected ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.18), value: selected)
    }
}

/// Компактная кнопка-выбор (профиль для сети, профиль для незнакомых сетей).
struct ChoicePill: View {
    let title: String
    let symbol: String
    let active: Bool
    let action: () -> Void
    @Environment(\.fortressAccent) private var accent

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: active ? "checkmark.circle.fill" : symbol)
                    .font(.system(size: 10))
                Text(title).font(.caption.weight(active ? .semibold : .regular))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(active ? accent.opacity(0.12) : Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(active ? accent.opacity(0.5) : Color.hairline, lineWidth: 1))
            .foregroundStyle(active ? accent : Color.primary)
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.18), value: active)
    }
}

/// Редактор URL списков: показывает сохранённые, позволяет заменить целиком.
struct ListsEditorView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var ui: UIState
    @Environment(\.fortressAccent) private var accent

    init(model: AppModel) {
        self.model = model
        self._ui = ObservedObject(wrappedValue: model.ui)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup {
                let sources = ui.listsText.split(separator: "\n").map { String($0).trimmed }.filter { !$0.isEmpty }
                HStack {
                    Text("Источники · \(sources.count) из 32").font(.callout.weight(.medium))
                    Spacer()
                    if ui.listsDirty {
                        Text("Есть изменения").foregroundStyle(.secondary)
                        Button("Отменить") {
                            ui.listsText = model.status.lists.joined(separator: "\n")
                            ui.listsDirty = false
                        }.disabled(!model.connected)
                    }
                }
                if sources.count > 32 {
                    Text("Удалите лишние строки. Можно сохранить до 32 источников.")
                        .font(.caption).foregroundStyle(FortressTheme.danger)
                }
                TextEditor(text: Binding(
                    get: { ui.listsText },
                    set: { ui.listsText = $0; ui.listsDirty = true }))
                    .font(.system(.caption, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: 152)
                    .disabled(model.busyMessage != nil)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(hex: 0x14161A)))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(Color.white.opacity(0.10), lineWidth: 1))
                    .foregroundStyle(Color(hex: 0xC9D6E4))
                HStack {
                    Text("По одному URL на строку · hosts или AdGuard")
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("Сохранить и скачать") {
                        model.setLists(sources) { ok in
                            if ok { ui.listsDirty = false; ui.listsLoaded = true }
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .disabled(!model.connected || !ui.listsDirty || sources.count > 32 || model.busyMessage != nil)
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "link").font(.system(size: 11)).foregroundStyle(FortressTheme.coral)
                    Text("Списки блокировки (\(model.status.lists.count))")
                        .font(.callout)
                }
            }
            .onAppear {
                // Заполняем только реально полученными списками: раньше пустой
                // ответ демона «защёлкивался» как список, и сохранение затирало
                // рабочие URL пустым значением.
                if !ui.listsDirty, model.connected {
                    ui.listsText = model.status.lists.joined(separator: "\n")
                    ui.listsLoaded = true
                }
            }
            .onChange(of: model.status.lists) { lists in
                guard model.connected, !ui.listsDirty else { return }
                ui.listsText = lists.joined(separator: "\n")
                if !lists.isEmpty { ui.listsLoaded = true }
            }
        }
    }
}

// MARK: - Установка

struct InstallView: View {
    @ObservedObject var model: AppModel

    private let steps = [
        ("checkmark.shield", "Системный демон от root: он и держит правила pf"),
        ("lock.rotation", "Один запрос пароля администратора — дальше Fortress работает сам"),
        ("menubar.rectangle", "Значок живёт в меню-баре, в Dock он не появляется"),
    ]

    var body: some View {
        VStack(spacing: 22) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Color(hex: 0x4A515C), Color(hex: 0x25292F)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 128, height: 128)
                    .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 1))
                    .shadow(color: FortressTheme.cardShadow, radius: 18, y: 10)
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 54, weight: .semibold))
                    .foregroundStyle(.white)
                    .symbolRenderingMode(.hierarchical)
            }
            VStack(spacing: 6) {
                Text("Fortress не установлен")
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                Text("Чтобы включить защиту, нужен системный демон. Установка спросит пароль один раз.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }
            VStack(alignment: .leading, spacing: 9) {
                ForEach(steps, id: \.1) { step in
                    HStack(spacing: 10) {
                        IconChip(symbol: step.0, tint: FortressTheme.coral, size: 26)
                        Text(step.1).font(.callout).foregroundStyle(.primary)
                    }
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: FortressTheme.cardRadius, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: FortressTheme.cardRadius, style: .continuous)
                .stroke(Color.hairline, lineWidth: 1))
            HStack(spacing: 10) {
                Button("Установить…") { model.showInstallSheet = true }
                    .controlSize(.large).buttonStyle(.borderedProminent)
                    .tint(FortressTheme.brand)
                    .keyboardShortcut(.defaultAction)
                Button("Показать настройки демона") {
                    // При отсутствующем демоне needsInstall оставался истинным
                    // и страница не закрывалась — нужен явный отказ.
                    model.installDismissed = true
                    model.showInstallPage = false
                }
                    .controlSize(.large)
            }
        }
        .padding(36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // «Установить…» открывает лист с установщиком; без этого модификатора
        // флаг showInstallSheet выставлялся, но ничего не показывалось.
        .sheet(isPresented: $model.showInstallSheet) {
            InstallSheet(model: model)
        }
    }
}

struct InstallSheet: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Установка Fortress",
                          symbol: "hammer.fill",
                          subtitle: "Запустится install.sh с правами администратора — система спросит пароль один раз.")
            if model.installRunning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Устанавливаю…").font(.callout).foregroundStyle(.secondary)
                }
            }
            TerminalPanel(height: 140) {
                Text(model.installOutput.isEmpty ? "…" : model.installOutput)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color(hex: 0xC9D6E4))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Отмена") { model.showInstallSheet = false }.disabled(model.installRunning)
                Spacer()
                Button("Установить") { run() }.disabled(model.installRunning)
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .tint(FortressTheme.brand)
            }
        }
        .padding(20)
    }

    private func run() {
        model.installRunning = true
        model.installOutput = ""
        runAdminScript(named: "install.sh") { text in
            model.installOutput = text
            model.installRunning = false
            // Строковый признак из вывода shell-скрипта — единственное, чем
            // GUI может проверить результат; сравниваем регистронезависимо и
            // не требуем точного совпадения фразы.
            // Признак успеха — строка-маркер из install.sh, а не подстрока
            // «установлено»: «не установлено» тоже её содержит.
            if text.contains("FORTRESS_INSTALL_OK") {
                // демон установлен — перезапускаем Fortress уже из /Applications
                FortressController.relaunchFromApplications()
            }
        }
    }
}

/// Путь к скрипту в бандле (Resources).
func scriptPath(named name: String) -> String {
    let bundlePath = Bundle.main.bundlePath
    var path = bundlePath
    if !path.isEmpty, !path.hasSuffix("/") {
        path += "/"
    }
    path += "Contents/Resources/" + name
    // Нормализуем двойные слэши
    while path.contains("//") {
        path = path.replacingOccurrences(of: "//", with: "/")
    }
    // Если файл не найден по пути бандла, пробуем стандартное место
    if FileManager.default.fileExists(atPath: path) {
        return path
    }
    return "/Applications/Fortress.app/Contents/Resources/" + name
}

/// Запуск shell-скрипта с правами администратора (один запрос пароля через macOS).
///
/// Раньше здесь был `NSAppleScript`, который исполнялся на глобальной очереди
/// (компонент AppleScript не потокобезопасен), а путь бандла подставлялся прямо
/// в исходник скрипта. Теперь — `osascript` отдельным процессом, путь передаётся
/// аргументом `on run argv`, а stdout и stderr сведены в один пайп.
func runAdminScript(named name: String, completion: @escaping @MainActor (String) -> Void) {
    let path = scriptPath(named: name)
    DispatchQueue.global(qos: .userInitiated).async {
        let script = """
        on run argv
            set sh to quoted form of (item 1 of argv)
            do shell script "/bin/bash " & sh & " 2>&1" with administrator privileges
        end run
        """
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script, path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        var text = ""
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            text = String(data: data, encoding: .utf8) ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                text = task.terminationStatus == 0 ? "" : "Операция отменена или завершилась с ошибкой"
            }
        } catch {
            text = "Не удалось запустить osascript: \(error.localizedDescription)"
        }
        Task { @MainActor in completion(text) }
    }
}

extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
