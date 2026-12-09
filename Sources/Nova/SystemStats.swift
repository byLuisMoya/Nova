import Foundation
import SwiftUI
import CIOKitHID

// MARK: - Botón de ayuda "?" con tooltip estable

/// Icono "?" con tooltip PROPIO (no el `.help` nativo de AppKit).
///
/// El tooltip nativo se cierra en cuanto el `NSHostingView` recibe una
/// actualización de SwiftUI, y como los datos se refrescan cada 2 s parpadea.
/// Aquí la visibilidad la controla un estado de hover propio que el refresco de datos
/// NO toca, así que una vez abierto se queda hasta que el ratón sale del icono.
struct InfoHint: View {
    let info: String
    var compact: Bool = false

    @StateObject private var hover = Hover()

    final class Hover: ObservableObject { @Published var show = false }

    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(compact ? .caption2 : .caption)
            .foregroundStyle(hover.show ? Color.accentColor : Color.secondary)
            .onHover { hovering in hover.show = hovering }
            .popover(isPresented: $hover.show, arrowEdge: .bottom) {
                Text(info)
                    .font(.caption)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 240, alignment: .leading)
                    .padding(10)
            }
    }
}

// MARK: - Potencia (vatios por bloque del SoC)

/// Lectura instantánea del consumo por bloque, en vatios. `nil` = el sistema
/// no da ese dato (p. ej. CPU/ANE/DRAM en macOS 27, cuyos contadores de
/// IOReport están congelados), que se muestra como «n/d» y no como 0 W.
struct PowerReading: Equatable {
    let cpu: Double?
    let gpu: Double
    let ane: Double?
    let dram: Double?
    /// Consumo de todo el equipo según el SMC (pantalla incluida), si existe.
    let system: Double?

    /// Suma de los bloques del SoC que se pueden medir.
    var blocksTotal: Double { gpu + (cpu ?? 0) + (ane ?? 0) + (dram ?? 0) }

    /// El total que se enseña: el del equipo si el SMC lo da; si no, la suma de
    /// los bloques solo si están todos (con bloques en n/d la suma sería casi
    /// solo la GPU y parecería el consumo del equipo). `nil` = n/d.
    var total: Double? { system ?? (hasMissingBlocks ? nil : blocksTotal) }

    /// Texto del total, con «n/d» si no hay dato.
    var totalFormatted: String { total.map { String(format: "%.2f W", $0) } ?? "n/d" }

    /// Título de la cifra total: deja claro si es el equipo entero.
    var totalLabel: String { system != nil ? "Consumo del equipo" : "Consumo" }

    /// Faltan bloques del SoC (alguno es `nil`).
    var hasMissingBlocks: Bool { cpu == nil || ane == nil || dram == nil }

    /// Los cuatro bloques en orden de presentación. Se muestran siempre todos
    /// (aunque estén a ≈ 0 W en reposo o no disponibles) para que la lista no
    /// salte de tamaño.
    var components: [PowerComponent] {
        [PowerComponent(kind: .cpu,  watts: cpu),
         PowerComponent(kind: .gpu,  watts: gpu),
         PowerComponent(kind: .ane,  watts: ane),
         PowerComponent(kind: .dram, watts: dram)]
    }

    /// Escala de las barras: el bloque más alto, con un mínimo de 0,5 W.
    var barPeak: Double { max(components.compactMap(\.watts).max() ?? 0, 0.5) }

    /// Pie de la tarjeta de consumo: de dónde sale cada dato.
    var sourceNote: String {
        var parts = ["Bloques vía IOReport"]
        if system != nil { parts.append("total del equipo vía SMC (pantalla incluida)") }
        var note = parts.joined(separator: "; ") + "."
        if hasMissingBlocks {
            note += " CPU, Neural Engine y memoria: n/d, esta versión de macOS no los publica."
        }
        return note
    }
}

/// Un bloque de consumo concreto (para pintar filas/barras).
struct PowerComponent: Identifiable {
    enum Kind: String, CaseIterable {
        case cpu = "CPU", gpu = "GPU", ane = "Neural Engine", dram = "Memoria"
        var symbol: String {
            switch self {
            case .cpu:  return "cpu"
            case .gpu:  return "cpu.fill"
            case .ane:  return "brain.head.profile"
            case .dram: return "memorychip"
            }
        }
        var accent: Color {
            switch self {
            case .cpu:  return .blue
            case .gpu:  return .purple
            case .ane:  return .pink
            case .dram: return .orange
            }
        }
    }
    let kind: Kind
    /// `nil` = no disponible.
    let watts: Double?
    var id: String { kind.rawValue }
    var formatted: String { watts.map { String(format: "%.2f W", $0) } ?? "n/d" }
}

/// Acceso al consumo eléctrico vía IOReport ("Energy Model"). Mantiene estado
/// interno en C entre llamadas, así que debe usarse siempre desde la misma cola.
enum PowerReader {
    static func read() -> PowerReading? {
        let p = NovaReadPower()
        guard p.valid != 0 else { return nil }
        let live = p.blocksLive != 0
        let system = NovaSystemPower()
        return PowerReading(cpu: live ? max(0, p.cpu) : nil,
                            gpu: max(0, p.gpu),
                            ane: live ? max(0, p.ane) : nil,
                            dram: live ? max(0, p.dram) : nil,
                            system: system >= 0 ? system : nil)
    }
}

// MARK: - Ventiladores (RPM)

struct FanReading: Identifiable, Equatable {
    let index: Int
    let rpm: Double
    var id: Int { index }
    var formatted: String { String(format: "%.0f RPM", rpm) }
}

enum FanReader {
    // El número de ventiladores no cambia en caliente: se consulta una sola vez.
    private static let cachedCount = max(0, Int(NovaFanCount()))

    /// Número de ventiladores (0 en equipos sin ventilador, como los Air).
    static func count() -> Int { cachedCount }

    /// Lee las RPM actuales de todos los ventiladores presentes.
    static func read() -> [FanReading] {
        let n = cachedCount
        guard n > 0 else { return [] }
        var out: [FanReading] = []
        for i in 0..<n {
            let rpm = NovaFanRPM(Int32(i))
            if rpm >= 0 { out.append(FanReading(index: i, rpm: rpm)) }
        }
        return out
    }
}

// MARK: - Presión térmica (estado del sistema)

/// Estado térmico global que reporta macOS (`ProcessInfo.thermalState`).
/// Indica si el sistema está aplicando throttling por temperatura.
enum ThermalPressure {
    case nominal, fair, serious, critical

    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal:  self = .nominal
        case .fair:     self = .fair
        case .serious:  self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }

    static var current: ThermalPressure {
        ThermalPressure(ProcessInfo.processInfo.thermalState)
    }

    var label: String {
        switch self {
        case .nominal:  return "Normal"
        case .fair:     return "Moderado"
        case .serious:  return "Alto"
        case .critical: return "Crítico"
        }
    }

    /// Explicación mostrada en el tooltip.
    var info: String {
        switch self {
        case .nominal:
            return "El sistema no está limitado por temperatura."
        case .fair:
            return "Temperatura ligeramente elevada; el sistema empieza a "
                + "gestionar el consumo."
        case .serious:
            return "El sistema está reduciendo el rendimiento (throttling) para "
                + "bajar la temperatura."
        case .critical:
            return "Throttling agresivo: el rendimiento está muy limitado para "
                + "proteger el hardware."
        }
    }

    var color: Color {
        // Misma paleta de estado adaptada a claro/oscuro que la severidad de
        // temperatura, para que "Normal" (verde) case con las gráficas.
        switch self {
        case .nominal:  return .statusGreen
        case .fair:     return .statusAmber
        case .serious:  return .statusOrange
        case .critical: return .statusRed
        }
    }

    var symbol: String {
        switch self {
        case .nominal:  return "checkmark.circle.fill"
        case .fair:     return "thermometer.medium"
        case .serious:  return "thermometer.high"
        case .critical: return "exclamationmark.triangle.fill"
        }
    }
}

// MARK: - Ocupación del disco de arranque

/// Espacio del volumen de arranque, en bytes.
struct DiskUsage: Equatable {
    let total: Int64
    let used: Int64

    var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
    var percent: Int { Int((fraction * 100).rounded()) }

    /// Verde hasta el 80 %, ámbar hasta el 90 %, rojo por encima.
    var color: Color {
        switch fraction {
        case ..<0.80: return .statusGreen
        case ..<0.90: return .statusAmber
        default:      return .statusRed
        }
    }

    private static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file           // base 10, como el Finder
        f.allowedUnits = [.useGB, .useTB]
        return f
    }()

    var usedFormatted: String { Self.formatter.string(fromByteCount: used) }
    var totalFormatted: String { Self.formatter.string(fromByteCount: total) }
}

enum DiskUsageReader {
    /// Lee la ocupación del volumen "/". "Disponible" es el que muestra el Finder
    /// (`volumeAvailableCapacityForImportantUsage`, que cuenta el espacio purgable
    /// como libre); si el sistema no lo da, se usa la capacidad libre a secas.
    static func read() -> DiskUsage? {
        // URL nueva en cada lectura: `URL` cachea sus valores de recurso.
        let url = URL(fileURLWithPath: "/")
        guard let v = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]), let totalInt = v.volumeTotalCapacity, totalInt > 0 else { return nil }
        let total = Int64(totalInt)
        let available = v.volumeAvailableCapacityForImportantUsage
            ?? v.volumeAvailableCapacity.map(Int64.init)
        guard let available, available >= 0 else { return nil }
        return DiskUsage(total: total, used: max(0, total - min(available, total)))
    }
}
