import SwiftUI
import AppKit

/// Дизайн-язык Fortress: графитовый холст, карточки с волосковой обводкой и
/// акцент, который следует за состоянием защиты — зелёный, когда щит работает,
/// багровый, когда защиты нет. Всё адаптируется под светлый и тёмный режим:
/// приложение живёт на рабочем столе пользователя, а не в одной теме.
enum FortressTheme {
    /// Фирменный багрянец: логотип, установщик, «тревожные» состояния.
    static let brand = Color(hex: 0xD8202E)
    /// Зелёный «всё под защитой» — основной цвет интерфейса при работе щита.
    static let protected = Color(hex: 0x2FA35C)
    /// Коралловый — нейтральная подсветка второстепенных иконок и «прошёл» адрес.
    static let coral = Color(hex: 0xF0625F)
    static let ok = Color(hex: 0x2FA35C)
    static let warn = Color(hex: 0xE0A128)
    static let danger = Color(hex: 0xD8202E)
    static let idle = Color(hex: 0x6E7683)

    static let cardRadius: CGFloat = 16
    static let controlRadius: CGFloat = 10
    static let rowRadius: CGFloat = 9

    /// Мягкая тень карточки: на светлом фоне она читается, на тёмном — почти
    /// невидима, поэтому цвет тени берём динамическим.
    static let cardShadow = Color.dynamic(light: NSColor(white: 0.0, alpha: 0.10),
                                         dark: NSColor(white: 0.0, alpha: 0.45))
}

/// Акцент текущего состояния защиты. Компоненты без явного `tint` берут его,
/// поэтому «зелёный при защите / красный при выключенной» раскрашивает весь
/// интерфейс одной строкой в корне дерева.
private struct FortressAccentKey: EnvironmentKey {
    static let defaultValue: Color = FortressTheme.brand
}

extension EnvironmentValues {
    var fortressAccent: Color {
        get { self[FortressAccentKey.self] }
        set { self[FortressAccentKey.self] = newValue }
    }
}

// MARK: - Цветовые хелперы

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }

    /// Цвет, который сам выбирает вариант под текущую тему окна.
    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    /// Полупрозрачная обводка поверх любого фона — то, что держит карточки в
    /// тёмной теме, где тень не работает.
    static var hairline: Color {
        Color.dynamic(light: NSColor(white: 0.0, alpha: 0.08),
                      dark: NSColor(white: 1.0, alpha: 0.10))
    }

    static var hairlineStrong: Color {
        Color.dynamic(light: NSColor(white: 0.0, alpha: 0.14),
                      dark: NSColor(white: 1.0, alpha: 0.18))
    }
}

// MARK: - Настроение интерфейса — одно место, где решается «как выглядит приложение»

/// Состояние защиты в терминах оформления. Порядок проверок важен: сначала
/// самое опасное заблуждение (правила заявлены, но в ядре их нет).
enum FortressMood {
    case protected, pfDown, noRules, off, offline

    var title: String {
        switch self {
        case .protected: return "Защищено"
        case .pfDown: return "Фильтр остановлен"
        case .noRules: return "Правил в ядре нет"
        case .off: return "Защита выключена"
        case .offline: return "Демон не отвечает"
        }
    }

    var symbol: String {
        switch self {
        case .protected: return "lock.shield.fill"
        case .pfDown, .noRules: return "exclamationmark.shield.fill"
        case .off: return "shield.lefthalf.filled"
        case .offline: return "shield.slash.fill"
        }
    }

    /// Градиент шапки: диагональ слева-сверху вправо-вниз. Зелёный — щит
    /// работает; всё красное и оранжевое — защиты фактически нет.
    var gradient: [Color] {
        switch self {
        case .protected: return [Color(hex: 0x35B36B), Color(hex: 0x0E5B3C)]
        case .pfDown: return [Color(hex: 0xE0392F), Color(hex: 0x7C0E12)]
        case .noRules: return [Color(hex: 0xD8743B), Color(hex: 0x8E2F2C)]
        case .off: return [Color(hex: 0xC4303C), Color(hex: 0x5E1522)]
        case .offline: return [Color(hex: 0x3A3F47), Color(hex: 0x1E2126)]
        }
    }

    /// Заполнение кольца: сколько защиты показано — столько дуги.
    var ring: Double {
        switch self {
        case .protected: return 1.0
        case .pfDown, .noRules: return 0.62
        case .off: return 0.16
        case .offline: return 0.0
        }
    }

    var tint: Color {
        switch self {
        case .protected: return FortressTheme.protected
        case .pfDown, .off: return FortressTheme.danger
        case .noRules: return FortressTheme.warn
        case .offline: return FortressTheme.idle
        }
    }
}

// MARK: - Карточки и ряды

struct CardStyle: ViewModifier {
    var padding: CGFloat = 16
    var fill: Color = Color(nsColor: .controlBackgroundColor)

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: FortressTheme.cardRadius, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: FortressTheme.cardRadius, style: .continuous)
                .stroke(Color.hairline, lineWidth: 1))
            .shadow(color: FortressTheme.cardShadow, radius: 8, x: 0, y: 3)
    }
}

extension View {
    func card(padding: CGFloat = 16, fill: Color = Color(nsColor: .controlBackgroundColor)) -> some View {
        modifier(CardStyle(padding: padding, fill: fill))
    }

    /// Подсветка строки под курсором: на macOS без этого списки выглядят мёртвыми.
    func hoverableRow(_ active: Bool = true) -> some View {
        modifier(HoverableRow(active: active))
    }
}

struct HoverableRow: ViewModifier {
    var active: Bool
    private let hoveringState = State(initialValue: false)
    private var hovering: Bool {
        get { hoveringState.wrappedValue }
        nonmutating set { hoveringState.wrappedValue = newValue }
    }

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: FortressTheme.rowRadius, style: .continuous)
                .fill(Color.dynamic(light: NSColor(white: 0.0, alpha: hovering ? 0.05 : 0.025),
                                    dark: NSColor(white: 1.0, alpha: hovering ? 0.10 : 0.055))))
            .overlay(RoundedRectangle(cornerRadius: FortressTheme.rowRadius, style: .continuous)
                .stroke(Color.hairline, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: FortressTheme.rowRadius, style: .continuous))
            .onHover { if active { hovering = $0 } }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// Иконка в цветной пилюле — общий «чип» для заголовков секций и плиток.
struct IconChip: View {
    let symbol: String
    var tint: Color? = nil
    var size: CGFloat = 26
    @Environment(\.fortressAccent) private var accent

    var body: some View {
        let color = tint ?? accent
        return Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(Circle().fill(color.opacity(0.14)))
            .overlay(Circle().stroke(color.opacity(0.22), lineWidth: 1))
    }
}

struct SectionHeader: View {
    let title: String
    var symbol: String
    var tint: Color? = nil
    var subtitle: String? = nil
    var trailing = AnyView(EmptyView())
    @Environment(\.fortressAccent) private var accent

    var body: some View {
        HStack(spacing: 10) {
            IconChip(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(.headline, design: .rounded).weight(.semibold))
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

/// Числовая плитка под шапкой: крупные цифры с моноширинными разрядами, чтобы
/// счётчики не «прыгали» при каждом опросе.
struct StatTile: View {
    let value: String
    let caption: String
    let symbol: String
    var tint: Color? = nil
    var help: String? = nil
    @Environment(\.fortressAccent) private var accent

    var body: some View {
        let color = tint ?? accent
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(color)
                Text(caption).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Text(value)
                .font(.system(.title3, design: .rounded).weight(.bold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
            .stroke(Color.hairline, lineWidth: 1))
        .modifier(OptionalHelp(text: help))
    }
}

/// `.help(nil)` запрещён типом, а подсказка нужна не везде.
private struct OptionalHelp: ViewModifier {
    var text: String?
    @ViewBuilder func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}

/// Маленькая подпись-статус (доверена / применяется / базовый).
struct StatusPill: View {
    let text: String
    var tint: Color? = nil
    var symbol: String? = nil
    @Environment(\.fortressAccent) private var accent

    var body: some View {
        let color = tint ?? accent
        return HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)) }
            Text(text).font(.caption2.weight(.medium))
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.15)))
        .overlay(Capsule().stroke(color.opacity(0.3), lineWidth: 1))
        .foregroundStyle(color)
    }
}

// MARK: - Шапка со щитом

/// Кольцо-гейдж вокруг щита: одна цельная дуга = защита работает.
struct StatusRing: View {
    var progress: Double
    var pulse: Bool
    private let expandState = State(initialValue: false)
    private var expand: Bool {
        get { expandState.wrappedValue }
        nonmutating set { expandState.wrappedValue = newValue }
    }

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.20), lineWidth: 4)
            Circle()
                .trim(from: 0, to: expand ? progress : 0)
                .stroke(AngularGradient(colors: [Color.white.opacity(0.55), .white, Color.white.opacity(0.55)],
                                        center: .center),
                        style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 74, height: 74)
        .scaleEffect(pulse && expand ? 1.06 : 1.0)
        .animation(.easeInOut(duration: pulse ? 1.1 : 0.9).repeatCount(pulse ? 2 : 1, autoreverses: true), value: expand)
        .animation(.spring(response: 0.7, dampingFraction: 0.85), value: progress)
        .onAppear { expand = true }
        .onChange(of: progress) { _ in expand = true }
    }
}

/// Верхняя панель: щит, состояние, чипы и главный тумблер.
struct HeroPanel: View {
    var mood: FortressMood
    var detail: String
    var chips: [String]
    var isOn: Bool
    var busy: String?
    var toggleEnabled: Bool
    var onToggle: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                ZStack {
                    StatusRing(progress: mood.ring, pulse: busy != nil)
                    Image(systemName: mood.symbol)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                        .symbolRenderingMode(.hierarchical)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("FORTRESS")
                        .font(.system(size: 10, weight: .bold))
                        .kerning(2.4)
                        .foregroundStyle(.white.opacity(0.65))
                    Text(mood.title)
                        .font(.system(.title, design: .rounded).weight(.bold))
                        .foregroundStyle(.white)
                    Text(detail.isEmpty ? " " : detail)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                    if let busy {
                        HStack(spacing: 7) {
                            ProgressView().controlSize(.small)
                            Text(busy).font(.caption).foregroundStyle(.white.opacity(0.85))
                        }
                    }
                }
                Spacer(minLength: 10)
                Toggle("Защита Fortress", isOn: Binding(get: { isOn }, set: onToggle))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.large)
                    .tint(.white.opacity(0.92))
                    .environment(\.colorScheme, .dark)
                    .disabled(!toggleEnabled || busy != nil)
                    .opacity(toggleEnabled ? 1 : 0.45)
            }
            if !chips.isEmpty {
                FlowLayout(spacing: 7) {
                    ForEach(Array(chips.enumerated()), id: \.offset) { _, c in
                        HStack(spacing: 4) {
                            Circle().fill(Color.white.opacity(0.85)).frame(width: 5, height: 5)
                            Text(c).font(.caption2.weight(.medium))
                        }
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Capsule().fill(Color.black.opacity(0.18)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
                        .foregroundStyle(.white.opacity(0.92))
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack {
                LinearGradient(colors: mood.gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
                // лёгкая «стеклянная» подсветка сверху, чтобы плашка не была плоской
                LinearGradient(colors: [Color.white.opacity(0.16), Color.clear],
                               startPoint: .top, endPoint: .center)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(Color.white.opacity(0.18), lineWidth: 1))
        .shadow(color: mood.gradient[0].opacity(0.28), radius: 14, x: 0, y: 8)
        .animation(.easeInOut(duration: 0.45), value: mood.title)
    }
}

/// Терминальная панель для живых состояний pf и вывода установщика.
struct TerminalPanel<Content: View>: View {
    var height: CGFloat = 150
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
            .fill(Color(hex: 0x14161A)))
        .overlay(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
            .stroke(Color.white.opacity(0.10), lineWidth: 1))
    }
}

/// Однотонная заглушка там, где данных нет: честнее пустого списка.
struct EmptyState: View {
    let symbol: String
    let text: String
    var tint: Color = FortressTheme.idle

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(tint)
            Text(text).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: FortressTheme.controlRadius, style: .continuous)
            .fill(Color.secondary.opacity(0.07)))
    }
}
