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
            let tag = category.rawValue + (s.isPeak ? " · pico" : "")
            out += "\(pad(s.name, 34)) \(String(format: "%6.1f", s.value))°C   [\(tag)]\n"
        }

        // Resumen por componente.
        out += "\nResumen por componente:\n"
        out += "-----------------------\n"
        let sensors = raw.map {
            TemperatureSensor(name: $0.name,
                              value: $0.value,
                              category: SensorCategory.classify($0.name),
                              isPeak: $0.isPeak)
        }
        for g in SensorGroup.build(from: sensors) {
            out += "\(pad(g.category.rawValue, 8)) x\(g.sensors.count)"
            out += "   máx \(String(format: "%.1f", g.maxValue))°C"
            out += "   med \(String(format: "%.1f", g.avgValue))°C"
            if let peak = g.peakValue {
                out += "   pico \(String(format: "%.1f", peak))°C (\(g.peaks.count) claves, fuera de máx/med)"
            }
            out += "\n"
        }

        out += appendPowerAndFans()
        out += appendRawDumps()

        out += "\nSi ves sensores que deberían ser CPU o GPU pero salen como [SoC]\n"
        out += "u [Otros], pásame este archivo y ajusto la clasificación.\n"
        return out
    }

    /// Sección de potencia (IOReport), ventiladores (SMC) y presión térmica.
    private static func appendPowerAndFans() -> String {
        var out = "\nPotencia (bloques: IOReport · Energy Model; equipo: SMC PSTR):\n"
        out += "--------------------------------------------------------------\n"
        // Dos lecturas: la primera inicializa el estado interno del lector.
        _ = PowerReader.read()
        Thread.sleep(forTimeInterval: 0.3)
        if let p = PowerReader.read() {
            func w(_ v: Double?) -> String { v.map { String(format: "%7.2f W", $0) } ?? "    n/d" }
            out += "\(pad("CPU", 16))\(w(p.cpu))\n"
            out += "\(pad("GPU", 16))\(w(p.gpu))\n"
            out += "\(pad("Neural Engine", 16))\(w(p.ane))\n"
            out += "\(pad("Memoria (DRAM)", 16))\(w(p.dram))\n"
            out += "\(pad("Suma bloques", 16))\(w(p.blocksTotal))\n"
            out += "\(pad("Equipo (SMC)", 16))\(w(p.system))\n"
            if p.hasMissingBlocks {
                out += "(n/d: los contadores de CPU/ANE/DRAM de IOReport no avanzan en este macOS)\n"
            }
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
    /// Tarda unos segundos (1 s de muestreo más cuatro recorridos de la tabla
    /// del SMC): no llamar desde el hilo principal.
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

        let firstT = smcDump("T"), firstP = smcDump("P")
        let channels = energyChannels(sleepMS: 1000)
        let secondT = smcDump("T"), secondP = smcDump("P")
        // Las mismas marcas que usa la app: las de la lectura de sensores.
        let peaks = Set(SensorReader.readTemperatureSensors()
            .filter(\.isPeak)
            .compactMap { $0.name.split(separator: " ").last.map(String.init) })

        out += "\nClaves SMC T* (\(firstT.count)) · lectura 1 → lectura 2 (1 s después):\n"
        out += "  «~» = el valor cambia (lectura en vivo) · «*» = Nova la usa como CPU/GPU\n"
        out += "  «^» = Nova la trata como pico/derivada (fuera de máx/med)\n"
        out += "----------------------------------------------------------------------\n"
        out += smcTable(firstT, secondT) { k in
            peaks.contains(k.key) ? "^" : (k.usedByNova ? "*" : " ")
        }

        out += "\nClaves SMC P* (\(firstP.count), potencias en W) · lectura 1 → lectura 2:\n"
        out += "----------------------------------------------------------------------\n"
        out += smcTable(firstP, secondP) { k in k.key == "PSTR" ? "*" : " " }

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

    /// Tabla de claves con su valor en dos lecturas. `mark` da el primer carácter.
    private static func smcTable(_ first: [SMCKey], _ second: [SMCKey],
                                 mark: (SMCKey) -> String) -> String {
        guard !first.isEmpty else { return "SMC no accesible.\n" }
        let later = Dictionary(second.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var out = ""
        for k in first.sorted(by: { $0.key < $1.key }) {
            let a = k.formatted
            let b = later[k.key]?.formatted ?? "—"
            let changes = a != b ? "~" : " "
            out += "\(mark(k))\(changes) \(k.key)  \(pad(k.type, 4)) \(pad(String(k.size), 2))  "
            out += "\(pad(a, 22)) → \(b)\n"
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

    private static func smcDump(_ prefix: Unicode.Scalar) -> [SMCKey] {
        var buffer = [NovaSMCKeyDump](repeating: NovaSMCKeyDump(), count: 2048)
        let n = Int(NovaDumpSMCKeys(CChar(UInt8(ascii: prefix)), &buffer, Int32(buffer.count)))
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
