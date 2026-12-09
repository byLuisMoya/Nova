import SwiftUI
import Combine

// MARK: - Unidad de temperatura

/// Unidad en que se MUESTRA la temperatura. Los sensores siempre se leen y se
/// almacenan en °C; la conversión es solo de presentación (la severidad y sus
/// colores se siguen calculando sobre los °C reales).
enum TemperatureUnit: String, CaseIterable, Identifiable {
    case celsius
    case fahrenheit

    var id: String { rawValue }

    var symbol: String { self == .celsius ? "°C" : "°F" }

    /// Convierte un valor en °C a la unidad seleccionada.
    func convert(_ celsius: Double) -> Double {
        self == .celsius ? celsius : celsius * 9.0 / 5.0 + 32.0
    }

    /// Formatea un valor en °C. Con `unit` añade el sufijo (°C/°F); sin él, solo
    /// el grado (para sitios compactos como la barra de menú).
    func format(_ celsius: Double, unit: Bool = true) -> String {
        String(format: unit ? "%.0f%@" : "%.0f°",
               convert(celsius), unit ? symbol : "")
    }
}

// MARK: - Media o máximo por componente

/// Qué valor enseña cada componente (CPU, GPU…) en el desplegable y la barra.
enum AggregateMode: String, CaseIterable, Identifiable {
    case average
    case maximum

    var id: String { rawValue }
    var label: String { self == .average ? "Media" : "Máximo" }
}

// MARK: - Índices de la barra de menú

/// Un índice que puede ir en la barra de menú, antes de los servidores.
enum MenuBarMetric: String, CaseIterable, Identifiable {
    case cpu, gpu, ssd, disk

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu:  return "Temperatura CPU"
        case .gpu:  return "Temperatura GPU"
        case .ssd:  return "Temperatura SSD"
        case .disk: return "Espacio de disco"
        }
    }

    /// Símbolo SF que lo identifica en la barra: el de su componente (la GPU usa
    /// `display`, que a 13 pt no se confunde con la CPU); el disco, una tarta.
    var symbol: String { category?.symbol ?? "chart.pie" }

    /// Componente de temperatura del que sale el valor (`nil` = disco).
    var category: SensorCategory? {
        switch self {
        case .cpu:  return .cpu
        case .gpu:  return .gpu
        case .ssd:  return .ssd
        case .disk: return nil
        }
    }
}

// MARK: - Ajustes de la app (persistidos en UserDefaults)

/// Preferencias del usuario. Singleton observable; los cambios se guardan al
/// instante y las vistas que lo observan (`@EnvironmentObject`) se refrescan.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private static let unitKey = "temperatureUnit"
    private static let modesKey = "aggregateModes"
    private static let menuBarKey = "menuBarMetrics"

    @Published var unit: TemperatureUnit {
        didSet { UserDefaults.standard.set(unit.rawValue, forKey: Self.unitKey) }
    }

    /// Media o máximo elegido por componente. Lo que no está guardado es media.
    @Published private(set) var modes: [SensorCategory: AggregateMode]

    /// Índices visibles en la barra de menú. Nunca vacío (ver `setMenuBar`).
    @Published private(set) var menuBarMetrics: Set<MenuBarMetric>

    /// Los índices de la barra en su orden fijo: CPU, GPU, SSD, disco.
    var orderedMenuBarMetrics: [MenuBarMetric] {
        MenuBarMetric.allCases.filter(menuBarMetrics.contains)
    }

    func mode(for category: SensorCategory) -> AggregateMode {
        modes[category] ?? .average
    }

    func setMode(_ mode: AggregateMode, for category: SensorCategory) {
        modes[category] = mode
        let raw = Dictionary(uniqueKeysWithValues: modes.map { ($0.key.rawValue, $0.value.rawValue) })
        UserDefaults.standard.set(raw, forKey: Self.modesKey)
    }

    /// Activa o quita un índice de la barra. Quitar el último no hace nada:
    /// siempre queda al menos uno.
    func setMenuBar(_ metric: MenuBarMetric, enabled: Bool) {
        var next = menuBarMetrics
        if enabled { next.insert(metric) } else { next.remove(metric) }
        guard !next.isEmpty else { return }
        menuBarMetrics = next
        UserDefaults.standard.set(orderedMenuBarMetrics.map(\.rawValue), forKey: Self.menuBarKey)
    }

    /// Autoarranque en cada inicio de sesión. NO se persiste en UserDefaults: la
    /// fuente de verdad es si existe el LaunchAgent (`LoginItemManager`), así que
    /// refleja también el que pueda haber instalado `install.sh`. Por defecto es
    /// `false` en instalaciones por Homebrew (que no crean el LaunchAgent).
    @Published private(set) var launchAtLogin: Bool

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.unitKey)
        unit = raw.flatMap(TemperatureUnit.init(rawValue:)) ?? .celsius
        let savedModes = UserDefaults.standard.dictionary(forKey: Self.modesKey) as? [String: String] ?? [:]
        modes = Dictionary(uniqueKeysWithValues: savedModes.compactMap { key, value in
            guard let c = SensorCategory(rawValue: key), let m = AggregateMode(rawValue: value) else { return nil }
            return (c, m)
        })
        let savedMetrics = (UserDefaults.standard.stringArray(forKey: Self.menuBarKey) ?? [])
            .compactMap(MenuBarMetric.init(rawValue:))
        menuBarMetrics = savedMetrics.isEmpty ? [.cpu] : Set(savedMetrics)
        launchAtLogin = LoginItemManager.isEnabled
    }

    /// Cambia el autoarranque y re-lee el estado real (si falla, revierte solo).
    func setLaunchAtLogin(_ enabled: Bool) {
        try? LoginItemManager.setEnabled(enabled)
        launchAtLogin = LoginItemManager.isEnabled
    }
}

// MARK: - Ventana de preferencias

struct PreferencesView: View {
    @ObservedObject var settings = AppSettings.shared

    /// Componentes con selector de media/máximo, en el orden del desplegable.
    private let modeCategories: [SensorCategory] = [.cpu, .gpu, .soc, .battery, .ssd, .other]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Preferencias")
                .font(.title3.weight(.semibold))

            // Barra de menú.
            Text("Barra de menú")
                .font(.headline)
            Text("Qué índices se ven antes de los servidores. Siempre queda al menos uno.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 8) {
                ForEach(MenuBarMetric.allCases) { metric in
                    let isOn = settings.menuBarMetrics.contains(metric)
                    Toggle(isOn: Binding(
                        get: { isOn },
                        set: { settings.setMenuBar(metric, enabled: $0) }
                    )) {
                        Label(metric.label, systemImage: metric.symbol)
                    }
                    .toggleStyle(.checkbox)
                    // El último marcado no se puede quitar.
                    .disabled(isOn && settings.menuBarMetrics.count == 1)
                }
            }

            Divider()

            // Media o máximo por componente.
            Text("Valor de cada componente")
                .font(.headline)
            Text("Lo que enseña cada sección del desplegable y la barra de menú.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(modeCategories) { category in
                HStack {
                    Label(category.rawValue, systemImage: category.symbol)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { settings.mode(for: category) },
                        set: { settings.setMode($0, for: category) }
                    )) {
                        ForEach(AggregateMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Valor de \(category.rawValue)")
                }
            }

            Divider()

            HStack {
                Text("Unidad de temperatura")
                Spacer()
                Picker("", selection: $settings.unit) {
                    Text("Celsius (°C)").tag(TemperatureUnit.celsius)
                    Text("Fahrenheit (°F)").tag(TemperatureUnit.fahrenheit)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            Text("Los sensores se leen en °C; el cambio de unidad solo afecta a "
                 + "cómo se muestra. Los colores por severidad no cambian.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Text("Abrir al iniciar sesión")
                Spacer()
                Toggle("", isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { settings.setLaunchAtLogin($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            Text("Instala un LaunchAgent para que Nova arranque sola en cada "
                 + "inicio de sesión. Tiene efecto a partir del próximo login.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}
