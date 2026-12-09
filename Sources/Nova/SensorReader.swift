import Foundation
import CIOKitHID

/// Una lectura cruda de un sensor de temperatura tal cual la expone HID.
struct RawSensor {
    let name: String
    let value: Double
    /// Clave secundaria del SMC (ver `markCompanions`): no es la temperatura del
    /// punto sino un derivado o el pico instantáneo. No cuenta para máx/media.
    var isPeak: Bool = false
}

/// Capa de acceso a los sensores de temperatura de Apple Silicon a través de
/// las APIs privadas `IOHIDEventSystemClient*` (declaradas en el módulo C
/// `CIOKitHID`). No requiere root ni entitlements. En un binario suelto de
/// SwiftPM no hay sandbox, así que la lectura funciona directamente.
enum SensorReader {

    // Página / uso HID del "vendor" Apple para sensores de temperatura.
    private static let kHIDPageAppleVendor: Int32 = 0xff00          // PrimaryUsagePage
    private static let kHIDUsageAppleVendorTemperature: Int32 = 0x0005 // PrimaryUsage

    // Tipo de evento HID de temperatura.
    private static let kIOHIDEventTypeTemperature: Int64 = 15

    /// Un servicio HID de temperatura ya filtrado, con su nombre resuelto.
    private struct Service {
        let ref: CFTypeRef
        let name: String
    }

    // El cliente HID y la lista de servicios se crean UNA vez y se reutilizan:
    // crear el cliente y enumerar los servicios (y copiar sus nombres) en cada
    // refresco es lo más caro de la lectura. Los servicios retienen su cliente.
    // Acceso serializado con `lock` (cola de fondo del ViewModel + diagnóstico).
    private static var system: CFTypeRef?
    private static var services: [Service] = []
    private static let lock = NSLock()

    /// Lee todos los sensores de temperatura disponibles: los HID y las claves
    /// de CPU/GPU del SMC. Devuelve un array vacío si no hay sensores (o si
    /// hubiese sandbox).
    static func readTemperatureSensors() -> [RawSensor] {
        readHIDSensors() + readSMCSensors()
    }

    /// Temperaturas de CPU (núcleos P/E) y GPU desde el SMC. En chips como el
    /// M5 base, HID solo publica dies globales del SoC y la CPU solo se ve aquí.
    /// El nombre lleva "CPU"/"GPU" para que `SensorCategory.classify` lo agrupe.
    private static func readSMCSensors() -> [RawSensor] {
        var buffer = [NovaSMCTemperature](repeating: NovaSMCTemperature(), count: 256)
        let n = Int(NovaReadSMCTemperatures(&buffer, Int32(buffer.count)))
        // Todas las claves, también las de lectura inválida: la estructura de
        // grupos no debe cambiar porque una clave dé 0 en un refresco suelto.
        let all: [(key: String, value: Double)] = buffer.prefix(max(0, n)).map { t in
            let key = withUnsafeBytes(of: t.key) { raw in
                String(decoding: raw.prefix(4), as: UTF8.self)
            }
            return (key, t.value)
        }
        let companions = companionKeys(all)
        return all.compactMap { r in
            let label: String
            switch r.key.dropFirst().first {
            case "p": label = "CPU P-core"
            case "e": label = "CPU E-core"
            case "g": label = "GPU"
            default:  return nil
            }
            guard r.value.isFinite, r.value > 0, r.value < 150 else { return nil }
            return RawSensor(name: "\(label) \(r.key)", value: r.value,
                             isPeak: companions.contains(r.key))
        }
    }

    /// Bloques (Tp/Te/Tg) en los que ya se ha visto la disposición en grupos.
    /// Una vez vista se recuerda: el pico puede bajar un instante y no queremos
    /// que el máximo de la CPU salte entre refrescos. Protegido por `lock`
    /// (lo leen la cola del ViewModel y el diagnóstico).
    private static var groupedBlocks = Set<String>()

    /// Claves secundarias (derivadas o pico) de las temperaturas del SMC.
    ///
    /// En algunos chips (M3) cada punto de medida publica varias claves de índice
    /// consecutivo, p. ej. `Tp00`/`Tp01`/`Tp02`: la temperatura del punto, la
    /// misma más un desfase fijo (+6,5 °C exactos en todas las parejas) y el pico
    /// instantáneo, que salta hasta ~97 °C. Contarlas todas hacía que la CPU
    /// marcase el pico. En otros (M5) solo hay una clave por punto, sin vecinas.
    ///
    /// Para no confundir núcleos reales con índices seguidos, un bloque solo se
    /// trata así si tiene al menos dos grupos de claves seguidas y, en TODOS, cada
    /// clave posterior está al menos 1 °C por encima de la primera (la firma del
    /// desfase y del pico; núcleos distintos no son todos más calientes que su
    /// vecino de índice anterior). Entonces se marcan todas menos la primera de
    /// cada grupo. El índice es el valor en base 62 de los dos últimos caracteres.
    static func companionKeys(_ readings: [(key: String, value: Double)]) -> Set<String> {
        var result = Set<String>()
        let byBlock = Dictionary(grouping: readings, by: { String($0.key.prefix(2)) })
        for (block, items) in byBlock {
            let indexed = items.compactMap { r in index(r.key).map { (r, $0) } }
                .sorted { $0.1 < $1.1 }
            // Grupos de índices consecutivos con más de una clave.
            var runs: [[(key: String, value: Double)]] = []
            var current: [(key: String, value: Double)] = []
            var last = Int.min
            for (r, i) in indexed {
                if i == last + 1 { current.append(r) } else {
                    if current.count > 1 { runs.append(current) }
                    current = [r]
                }
                last = i
            }
            if current.count > 1 { runs.append(current) }
            guard !runs.isEmpty else { continue }

            lock.lock()
            var grouped = groupedBlocks.contains(block)
            if !grouped, runs.count >= 2 {
                grouped = runs.allSatisfy { run in
                    let head = run[0].value
                    guard head.isFinite, head > 0, head < 150 else { return false }
                    return run.dropFirst().allSatisfy { $0.value.isFinite && $0.value >= head + 1 }
                }
                if grouped { groupedBlocks.insert(block) }
            }
            lock.unlock()

            if grouped {
                for run in runs { for r in run.dropFirst() { result.insert(r.key) } }
            }
        }
        return result
    }

    /// Índice de una clave SMC de 4 caracteres según sus dos últimos.
    private static func index(_ key: String) -> Int? {
        let chars = Array(key.utf8)
        guard chars.count == 4, let hi = base62(chars[2]), let lo = base62(chars[3]) else {
            return nil
        }
        return hi * 62 + lo
    }

    /// Valor de un carácter en el orden 0-9, A-Z, a-z (el de las claves SMC).
    private static func base62(_ c: UInt8) -> Int? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return Int(c - UInt8(ascii: "0"))
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): return Int(c - UInt8(ascii: "A")) + 10
        case UInt8(ascii: "a")...UInt8(ascii: "z"): return Int(c - UInt8(ascii: "a")) + 36
        default: return nil
        }
    }

    private static func readHIDSensors() -> [RawSensor] {
        lock.lock()
        defer { lock.unlock() }

        if services.isEmpty { services = enumerateServices() }
        var results = read(services)
        // Si no sale ninguna lectura (lista vacía o servicios que dejaron de
        // responder), se vuelve a enumerar una vez antes de darla por buena.
        if results.isEmpty {
            services = enumerateServices()
            results = read(services)
        }
        return results
    }

    /// Valor actual de cada servicio, descartando lecturas inválidas.
    private static func read(_ services: [Service]) -> [RawSensor] {
        // El campo de valor de un evento de temperatura: (tipo << 16).
        let field = Int32(truncatingIfNeeded: kIOHIDEventTypeTemperature << 16)

        var results: [RawSensor] = []
        results.reserveCapacity(services.count)
        for service in services {
            // Copiar el evento de temperatura y leer su valor.
            guard let event = IOHIDServiceClientCopyEvent(service.ref,
                                                          kIOHIDEventTypeTemperature,
                                                          0, 0)?.takeRetainedValue() else {
                continue
            }

            let value = IOHIDEventGetFloatValue(event, field)

            // Descartar lecturas claramente inválidas.
            guard value.isFinite, value > 0, value < 150 else { continue }
            results.append(RawSensor(name: service.name, value: value))
        }
        return results
    }

    /// Crea el cliente HID (si no existe) y enumera los servicios de temperatura.
    private static func enumerateServices() -> [Service] {
        // 1. Crear el cliente del sistema de eventos HID.
        if system == nil {
            system = IOHIDEventSystemClientCreate(kCFAllocatorDefault)?.takeRetainedValue()
            guard let system else { return [] }

            // 2. Matching: sólo sensores de temperatura del vendor Apple.
            let matching: [String: Int32] = [
                "PrimaryUsagePage": kHIDPageAppleVendor,
                "PrimaryUsage": kHIDUsageAppleVendorTemperature
            ]
            IOHIDEventSystemClientSetMatching(system, matching as CFDictionary)
        }
        guard let system else { return [] }

        // 3. Copiar los servicios que cumplen el matching.
        //    Con sandbox activo esta llamada devolvería una lista vacía.
        guard let list = IOHIDEventSystemClientCopyServices(system)?.takeRetainedValue() as? [CFTypeRef] else {
            return []
        }

        // 4. Resolver el nombre de cada servicio.
        return list.compactMap { service in
            // Nombre: "Product" con fallback a "DeviceName".
            var name = copyStringProperty(service, "Product")
            if name.isEmpty {
                name = copyStringProperty(service, "DeviceName")
            }
            guard !name.isEmpty else { return nil }

            // Descartar los sensores de calibración (p. ej. "PMU tcal"): no son
            // medidas en vivo sino una constante de referencia del PMU, que se
            // queda clavada (~52°C) y, al ser la más alta, falsearía el máximo
            // del SoC. Los dies reales ("tdie"/"tdev") sí reflejan la temperatura.
            if name.lowercased().contains("tcal") { return nil }

            return Service(ref: service, name: name)
        }
    }

    /// Lee una propiedad de tipo String de un servicio HID.
    private static func copyStringProperty(_ service: CFTypeRef, _ key: String) -> String {
        guard let prop = IOHIDServiceClientCopyProperty(service, key as CFString)?.takeRetainedValue() else {
            return ""
        }
        // CFString cruza el puente a String automáticamente.
        return (prop as? String) ?? ""
    }
}
