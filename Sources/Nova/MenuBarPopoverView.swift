import SwiftUI

/// Contenido del desplegable (popover) de la barra de menú, con dos pestañas:
///  · Temperatura: temperaturas agrupadas por componente (+ lista completa).
///  · Potencia:    consumo por bloque, ventiladores y presión térmica.
struct MenuBarPopoverView: View {
    @ObservedObject var vm: ThermalViewModel
    @ObservedObject var ui: UIState
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var updates: UpdateChecker
    var onOpenWindow: () -> Void
    var onDiagnose: () -> Void
    var onPreferences: () -> Void
    var onQuit: () -> Void

    @StateObject private var hints = HintVisibility()

    /// Visibilidad de los avisos de la cabecera. Un `ObservableObject` y no `@State`: `@State`
    /// es una macro en los SDK recientes y las Command Line Tools no traen su plugin.
    final class HintVisibility: ObservableObject {
        @Published var launch = false
        @Published var update = false
    }

    enum Tab: Hashable { case temperature, power }

    /// Estado de interfaz que debe sobrevivir al cierre del desplegable y de la
    /// ventana: su contenido SwiftUI se destruye al cerrarse (para no seguir
    /// re-renderizando ni retener memoria en segundo plano) y se recrea al
    /// abrir, así que la pestaña y el interruptor viven aquí y no en `@State`.
    final class UIState: ObservableObject {
        @Published var tab: Tab = .temperature
        @Published var showAll = false
        @Published var machine: Machine = .local
    }

    /// Selector de pestaña en su propia vista: no depende del ViewModel, así
    /// que el refresco de datos cada 2 s no vuelve a evaluar el `Picker`
    /// (cada evaluación de un `Picker` segmentado deja objetos internos de
    /// SwiftUI vivos y la memoria crecía mientras el desplegable estaba abierto).
    struct TabPicker: View {
        @Binding var tab: Tab

        var body: some View {
            Picker("", selection: $tab) {
                Label("Temperatura", systemImage: "thermometer.medium").tag(Tab.temperature)
                Label("Potencia", systemImage: "bolt.fill").tag(Tab.power)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    /// Tope de altura de la lista; por encima, aparece scroll.
    private let maxListHeight: CGFloat = 360

    /// Altura estimada de la lista de temperatura según los sensores visibles
    /// (determinista, sin medir la vista, para que el popover se adapte estable).
    private var listHeight: CGFloat {
        let base: CGFloat = 20       // padding vertical
        let groupUnit: CGFloat = 72  // fila de grupo + tarjeta sparkline + espaciado
        let sensorUnit: CGFloat = 24 // fila de sensor + espaciado
        let diskUnit: CGFloat = 26   // ocupación del disco bajo el SSD
        var h = base + CGFloat(vm.groups.count) * groupUnit
        if vm.diskUsage != nil, vm.groups.contains(where: { $0.category == .ssd }) {
            h += diskUnit
        }
        if ui.showAll {
            let sensors = vm.groups.reduce(0) { $0 + $1.sensors.count }
            h += CGFloat(sensors) * sensorUnit
        }
        return h
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if let error = vm.errorMessage {
                errorView(error)
            } else if vm.groups.isEmpty {
                loadingView
            } else {
                TabPicker(tab: $ui.tab)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                Divider()

                switch ui.tab {
                case .temperature: temperatureTab
                case .power:       powerTab
                }
            }

            Divider()
            footer
        }
        .frame(width: 280)
    }

    // MARK: - Pestaña Temperatura

    private var temperatureTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(vm.groups) { group in
                        groupRow(group)
                        if ui.showAll {
                            ForEach(group.sensors) { sensor in
                                sensorRow(sensor)
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
            }
            // La altura se adapta a los sensores visibles y solo hace scroll
            // cuando el contenido supera el tope.
            .frame(height: min(listHeight, maxListHeight))

            Divider()
            Toggle("Ver todos los sensores", isOn: $ui.showAll)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
    }

    // MARK: - Pestaña Potencia

    private var powerTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Presión térmica.
            HStack(spacing: 8) {
                Image(systemName: vm.thermalPressure.symbol)
                    .foregroundStyle(vm.thermalPressure.color)
                Text("Presión térmica")
                InfoHint(info: vm.thermalPressure.info)
                Spacer()
                Text(vm.thermalPressure.label)
                    .fontWeight(.medium)
                    .foregroundStyle(vm.thermalPressure.color)
            }
            .font(.callout)

            Divider()

            // Consumo por bloque.
            if let p = vm.power {
                HStack {
                    Label(p.totalLabel, systemImage: "bolt.fill")
                        .font(.callout.weight(.semibold))
                    InfoHint(info: p.sourceNote)
                    Spacer()
                    Text(p.totalFormatted)
                        .font(.system(.callout, design: .rounded).weight(.bold))
                        .monospacedDigit()
                }
                if vm.powerTotalHistory.count >= 2 {
                    Sparkline(points: vm.powerTotalHistory, color: .orange)
                        .sparklineCard(.orange, height: 34)
                }
                ForEach(p.components) { c in
                    PowerBar(component: c, peak: p.barPeak)
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Midiendo consumo…").foregroundStyle(.secondary)
                }
                .font(.callout)
            }

            // Ventiladores.
            if !vm.fans.isEmpty {
                Divider()
                ForEach(vm.fans) { fan in
                    HStack {
                        Label("Ventilador \(fan.index + 1)", systemImage: "fanblades.fill")
                        Spacer()
                        Text(fan.formatted).monospacedDigit().fontWeight(.medium)
                    }
                    .font(.callout)
                }
            } else if vm.fanCount > 0 {
                Label("Ventilador detectado, sin lectura de RPM", systemImage: "fanblades")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("Sin ventilador (refrigeración pasiva)", systemImage: "wind")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - Secciones comunes

    private var header: some View {
        HStack {
            Image(systemName: "thermometer.sun")
                .foregroundStyle(.primary)
            Text("Nova")
                .font(.headline)
            if !settings.launchAtLogin {
                launchAtLoginHint
            }
            if let version = updates.availableVersion {
                updateHint(version)
            }
            Spacer()
            if let update = vm.lastUpdate {
                // Cadena estática (no `style: .time`, que se auto-refresca cada
                // segundo y re-renderiza el popover, cerrando los tooltips).
                Text(Self.timeFormatter.string(from: update))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// Aviso discreto (solo cuando el autoarranque está desactivado): al pasar
    /// el ratón explica que Nova no arrancará sola; al hacer clic abre Preferencias.
    private var launchAtLoginHint: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            // Naranja vivo (con toque rojo) en claro, para que resalte sobre el
            // fondo claro sin apagarse; naranja del sistema en oscuro.
            .foregroundStyle(Color(light: Color(red: 0.91, green: 0.35, blue: 0.05), dark: .orange))
            .onHover { hovering in hints.launch = hovering }
            .onTapGesture { onPreferences() }
            .popover(isPresented: $hints.launch, arrowEdge: .bottom) {
                Text("Nova no se iniciará automáticamente al encender el equipo. "
                     + "Actívalo en Preferencias (\u{2699}\u{FE0E}) → “Abrir al iniciar sesión”.")
                    .font(.caption)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 240, alignment: .leading)
                    .padding(10)
            }
    }

    /// Aviso de versión nueva (solo si GitHub tiene una release más reciente):
    /// al pasar el ratón explica cómo actualizar; al hacer clic abre la release.
    private func updateHint(_ version: String) -> some View {
        Image(systemName: "arrow.down.circle.fill")
            .font(.caption)
            .foregroundStyle(Color.accentColor)
            .onHover { hovering in hints.update = hovering }
            .onTapGesture { NSWorkspace.shared.open(updates.releaseURL) }
            .popover(isPresented: $hints.update, arrowEdge: .bottom) {
                Text("Hay una versión nueva de Nova (\(version)). Actualiza con "
                     + "«brew upgrade» si la instalaste con Homebrew, o con «git pull» "
                     + "y «./install.sh» desde el repositorio. Clic para ver la release.")
                    .font(.caption)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 240, alignment: .leading)
                    .padding(10)
            }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private func groupRow(_ group: SensorGroup) -> some View {
        // Media o máximo según Preferencias; el color sigue al valor enseñado.
        let mode = settings.mode(for: group.category)
        let shown = group.value(mode)
        let severity = Severity(value: shown)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: group.category.symbol)
                    .frame(width: 20)
                    .foregroundStyle(.secondary)
                Text(group.category.rawValue)
                    .font(.system(.body, design: .rounded))
                InfoHint(info: group.category.info)
                Spacer()
                Text(settings.unit.format(shown))
                    .font(.system(.body, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(severity.color)
                Circle()
                    .fill(severity.color)
                    .frame(width: 9, height: 9)
            }
            let points = vm.tempHistory(group.category, mode: mode)
            if points.count >= 2 {
                Sparkline(points: points, color: severity.color)
                    .sparklineCard(severity.color, height: 26)
            }
            if group.category == .ssd, let disk = vm.diskUsage {
                diskUsageRow(disk)
            }
        }
    }

    /// Ocupación del disco de arranque: texto + barra fina, bajo la gráfica del SSD.
    private func diskUsageRow(_ disk: DiskUsage) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text("\(disk.usedFormatted) usados de \(disk.totalFormatted)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("\(disk.percent) %")
                    .fontWeight(.semibold)
                    .foregroundStyle(disk.color)
            }
            .font(.caption)
            .monospacedDigit()
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule().fill(disk.color)
                        .frame(width: geo.size.width * min(max(disk.fraction, 0), 1))
                }
            }
            .frame(height: 4)
        }
    }

    private func sensorRow(_ sensor: TemperatureSensor) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(sensor.severity.color)
                .frame(width: 6, height: 6)
            Text(sensor.name)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(settings.unit.format(sensor.value))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(sensor.severity.color)
        }
        .padding(.leading, 30)
    }

    private var loadingView: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text("Leyendo sensores…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(16)
    }

    private func errorView(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Sin sensores", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.subheadline.weight(.semibold))
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
    }

    private var footer: some View {
        HStack {
            Button {
                onOpenWindow()
            } label: {
                Label("Ventana", systemImage: "macwindow")
            }
            Button {
                onPreferences()
            } label: {
                Image(systemName: "gearshape")
            }
            .help("Preferencias (unidad de temperatura…)")
            Spacer()
            Button {
                onDiagnose()
            } label: {
                Image(systemName: "stethoscope")
            }
            .help("Guardar diagnóstico de sensores en un archivo y mostrarlo en el Finder")
            Button {
                onQuit()
            } label: {
                Label("Salir", systemImage: "power")
            }
        }
        .buttonStyle(.plain)
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
