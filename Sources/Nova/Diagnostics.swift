import Foundation
import Darwin
import CIOKitHID

/// Genera un informe de diagnóstico con la lista cruda de todos los sensores de
/// temperatura, su valor y la categoría en que los clasifica la app. Sirve para
/// saber qué expone un chip concreto (p. ej. si un M3/M4 publica sensores de
/// CPU/GPU o solo de SoC) y ajustar la clasificación.
enum Diagnostics {

    /// Construye el informe como texto plano.
    static func buildReport() -> String {
        let raw = SensorReader.readTemperatureSensors()

        var out = ""
        out += "Nova — Diagnóstico de sensores de temperatura\n"
        out += "================================================\n"
        out += "Fecha:     \(timestamp())\n"
        out += "Chip:      \(sysctlString("machdep.cpu.brand_string"))\n"
        out += "macOS:     \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        out += "Sensores:  \(raw.count)\n\n"

        guard !raw.isEmpty else {
            out += "No se encontraron sensores.\n"
            out += "(¿App Sandbox activo, o no es un Mac con Apple Silicon?)\n"
            return out
        }

        // Detalle por sensor, ordenado por temperatura.
        out += "Detalle (ordenado por temperatura):\n"
        out += "-----------------------------------\n"
        for s in raw.sorted(by: { $0.value > $1.value }) {
            let category = SensorCategory.classify(s.name)
            out += "\(pad(s.name, 34)) \(String(format: "%6.1f", s.value))°C   [\(category.rawValue)]\n"
        }

        // Resumen por componente.
        out += "\nResumen por componente:\n"
        out += "-----------------------\n"
        let sensors = raw.map {
            TemperatureSensor(name: $0.name,
                              value: $0.value,
                              category: SensorCategory.classify($0.name))
        }
        for g in SensorGroup.build(from: sensors) {
            out += "\(pad(g.category.rawValue, 8)) x\(g.sensors.count)"
            out += "   máx \(String(format: "%.1f", g.maxValue))°C"
            out += "   med \(String(format: "%.1f", g.avgValue))°C\n"
        }

        out += appendPowerAndFans()
        out += appendRawDumps()

        out += "\nSi ves sensores que deberían ser CPU o GPU pero salen como [SoC]\n"
        out += "u [Otros], pásame este archivo y ajusto la clasificación.\n"
        return out
    }

    /// Sección de potencia (IOReport), ventiladores (SMC) y presión térmica.
    private static func appendPowerAndFans() -> String {
        var out = "\nPotencia (IOReport · Energy Model):\n"
        out += "-----------------------------------\n"
        // Dos lecturas: la primera inicializa el estado interno del lector.
        _ = PowerReader.read()
        Thread.sleep(forTimeInterval: 0.3)
        if let p = PowerReader.read() {
            out += "\(pad("CPU", 16))\(String(format: "%7.2f", p.cpu)) W\n"
            out += "\(pad("GPU", 16))\(String(format: "%7.2f", p.gpu)) W\n"
            out += "\(pad("Neural Engine", 16))\(String(format: "%7.2f", p.ane)) W\n"
            out += "\(pad("Memoria (DRAM)", 16))\(String(format: "%7.2f", p.dram)) W\n"
            out += "\(pad("TOTAL", 16))\(String(format: "%7.2f", p.total)) W\n"
        } else {
            out += "No disponible.\n"
        }

        out += "\nVentiladores (SMC):\n"
        out += "-------------------\n"
        let fans = FanReader.read()
        if FanReader.count() == 0 {
            out += "Sin ventiladores (equipo fanless).\n"
        } else if fans.isEmpty {
            out += "Detectados pero sin lectura de RPM.\n"
        } else {
            for f in fans { out += "Ventilador \(f.index): \(f.formatted)\n" }
        }

        out += "\nPresión térmica del sistema: \(ThermalPressure.current.label)\n"
        return out
    }

    /// Volcado crudo de lo que publica el chip: núcleos por tipo, todas las
    /// claves `T*` del SMC (leídas dos veces para distinguir las que cambian de
    /// las constantes, como umbrales) y todos los canales de energía de IOReport.
    /// Sirve para elegir las claves y canales correctos en un chip nuevo.
    /// Tarda unos segundos (1 s de muestreo más dos recorridos de la tabla del
    /// SMC): no llamar desde el hilo principal.
    private static func appendRawDumps() -> String {
        var out = "\n================================================\n"
        out += "Volcado crudo (para ajustar claves y canales)\n"
        out += "================================================\n"
        out += "Modelo:    \(sysctlString("hw.model"))\n"
        let levels = sysctlInt("hw.nperflevels") ?? 0
        for i in 0..<levels {
            let name = sysctlString("hw.perflevel\(i).name")
            let cores = sysctlInt("hw.perflevel\(i).physicalcpu").map(String.init) ?? "?"
            out += "Nivel \(i):   \(name), \(cores) núcleos\n"
        }

        let first = smcDump()
        let channels = energyChannels(sleepMS: 1000)
        let second = Dictionary(smcDump().map { ($0.key, $0) },
                                uniquingKeysWith: { a, _ in a })

        out += "\nClaves SMC T* (\(first.count)) · lectura 1 → lectura 2 (1 s después):\n"
        out += "  «~» = el valor cambia (lectura en vivo) · «*» = Nova la usa como CPU/GPU\n"
        out += "----------------------------------------------------------------------\n"
        if first.isEmpty { out += "SMC no accesible.\n" }
        for k in first.sorted(by: { $0.key < $1.key }) {
            let a = k.formatted
            let b = second[k.key]?.formatted ?? "—"
            let changes = a != b ? "~" : " "
            let used = k.usedByNova ? "*" : " "
            out += "\(used)\(changes) \(k.key)  \(pad(k.type, 4)) \(pad(String(k.size), 2))  "
            out += "\(pad(a, 22)) → \(b)\n"
        }

        out += "\nCanales IOReport «Energy Model» (\(channels.count)) · media en 1 s:\n"
        out += "----------------------------------------------------------------------\n"
        if channels.isEmpty { out += "IOReport no disponible.\n" }
        for c in channels {
            let where_ = [c.group, c.subgroup].filter { !$0.isEmpty }.joined(separator: " / ")
            out += "\(pad(c.name, 28)) \(pad(c.unit, 4)) \(String(format: "%8.3f", c.watts)) W"
            out += "   Δ=\(c.delta)   [\(where_)]\n"
        }
        return out
    }

    private struct SMCKey {
        let key: String
        let type: String
        let size: Int
        let bytes: [UInt8]
        let valid: Bool

        /// Misma regla que `enumerateTempKeysUnlocked` en shim.c, salvo su tope de
        /// 256 claves y las que fallen al leer su info (raro): aproximación.
        var usedByNova: Bool {
            type == "flt " && size >= 4 && ["p", "e", "g"].contains(key.dropFirst().prefix(1))
        }

        /// Valor decodificado según el tipo; hexadecimal si no se conoce.
        var formatted: String {
            guard valid else { return "(sin lectura)" }
            let b = bytes
            func be(_ n: Int) -> UInt64 { b.prefix(n).reduce(0) { $0 << 8 | UInt64($1) } }
            switch type {
            case "flt " where size >= 4:
                let f = Float(bitPattern: UInt32(b[0]) | UInt32(b[1]) << 8
                              | UInt32(b[2]) << 16 | UInt32(b[3]) << 24)
                return String(format: "%.2f", f)
            case "ui8 ", "flag": return String(b.first ?? 0)
            case "ui16" where size >= 2: return String(be(2))
            case "ui32" where size >= 4: return String(be(4))
            case "si8 ": return String(Int8(bitPattern: b.first ?? 0))
            case "si16" where size >= 2: return String(Int16(bitPattern: UInt16(be(2))))
            case "sp78" where size >= 2:
                return String(format: "%.2f", Double(Int16(bitPattern: UInt16(be(2)))) / 256)
            default:
                return "0x" + b.prefix(min(size, 16)).map { String(format: "%02x", $0) }.joined()
            }
        }
    }

    private static func smcDump() -> [SMCKey] {
        var buffer = [NovaSMCKeyDump](repeating: NovaSMCKeyDump(), count: 2048)
        let n = Int(NovaDumpSMCKeys(CChar(UInt8(ascii: "T")), &buffer, Int32(buffer.count)))
        return buffer.prefix(max(0, n)).map { d in
            let size = Int(d.size)
            let bytes = withUnsafeBytes(of: d.bytes) { Array($0.prefix(min(size, 32))) }
            return SMCKey(key: cString(d.key), type: cString(d.type), size: size,
                          bytes: bytes, valid: d.valid != 0)
        }
    }

    private struct EnergyChannel {
        let group, subgroup, name, unit: String
        let delta: Int64
        let watts: Double
    }

    private static func energyChannels(sleepMS: Int32) -> [EnergyChannel] {
        var buffer = [NovaEnergyChannel](repeating: NovaEnergyChannel(), count: 512)
        let n = Int(NovaDumpEnergyChannels(&buffer, Int32(buffer.count), sleepMS))
        return buffer.prefix(max(0, n)).map { c in
            EnergyChannel(group: cString(c.group), subgroup: cString(c.subgroup),
                          name: cString(c.name), unit: cString(c.unit),
                          delta: c.delta, watts: c.watts)
        }
    }

    /// Convierte un array C de tamaño fijo (tupla en Swift) terminado en NUL.
    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// Escribe el informe en `url` (UTF-8). Devuelve la URL.
    @discardableResult
    static func writeReport(to url: URL) throws -> URL {
        try buildReport().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - Helpers

    private static func pad(_ s: String, _ width: Int) -> String {
        s.count >= width ? s : s.padding(toLength: width, withPad: " ", startingAt: 0)
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        guard size > 0 else { return "desconocido" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname(name, &buffer, &size, nil, 0)
        return String(cString: buffer)
    }
}
