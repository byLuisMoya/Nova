import AppKit
import SwiftUI
import Combine

/// Gestiona el item de la barra de menú (NSStatusItem), el popover con la UI
/// SwiftUI y una ventana principal opcional.
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {

    private let vm = ThermalViewModel()
    private let settings = AppSettings.shared
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    /// Hay un informe de diagnóstico generándose (ver `runDiagnostics`).
    private var isRunningDiagnostics = false
    private var mainWindow: NSWindow?
    /// Posición y tamaño de la ventana principal al cerrarla, para reabrirla igual.
    private var mainWindowFrame: NSRect?
    private var prefsWindow: NSWindow?
    // Estado de interfaz (pestaña, "ver todos") que sobrevive a destruir el
    // contenido del desplegable y de la ventana al cerrarlos.
    private let popoverUI = MenuBarPopoverView.UIState()
    private let windowUI = MenuBarPopoverView.UIState()
    private var cancellables = Set<AnyCancellable>()
    /// Servidores de `servers.json`. Cada uno que responda añade su tramo al final del título.
    private var servers: [ServerStore] = []
    /// Ancho de cada tramo de servidor del título, en el orden en que aparecen, para saber
    /// sobre qué máquina se ha hecho clic.
    private var serverSegments: [(id: String, width: CGFloat)] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // --- Item de la barra de menú (junto a la batería) ---
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // Cada índice lleva su propio icono dentro del título (ver
            // `updateStatusTitle`); el botón no tiene imagen propia.
            button.imagePosition = .imageLeading
            button.title = "--"
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        // --- Popover (su vista SwiftUI se crea al abrirlo, ver togglePopover) ---
        popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self

        // --- Arranque del refresco + actualización del título ---
        vm.start()
        UpdateChecker.shared.start()
        vm.$groups
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusTitle() }
            .store(in: &cancellables)
        // Unidad, índices elegidos, media/máximo y espacio en disco cambian el
        // título de la barra. `@Published` avisa antes de asignar: con la cola
        // principal (que también corre mientras se arrastra un control) se
        // repinta justo después, ya con el valor nuevo.
        settings.$unit.map { _ in () }
            .merge(with: settings.$modes.map { _ in () },
                   settings.$menuBarMetrics.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusTitle() }
            .store(in: &cancellables)
        vm.$diskUsage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusTitle() }
            .store(in: &cancellables)
        setUpServers()
        updateStatusTitle()
    }

    // MARK: - Servidores remotos

    /// Arranca el sondeo de cada servidor configurado; su tramo del título se repinta con cada dato.
    private func setUpServers() {
        for config in ServerConfig.loadAll() {
            let store = ServerStore(config: config)
            servers.append(store)
            store.$snapshot.combineLatest(store.$online)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.updateStatusTitle() }
                .store(in: &cancellables)
            store.start()
        }
    }

    /// `  🖥 3%` por cada servidor que responde, en el color nativo de la barra.
    private func serverTitleSegments(font: NSFont) -> [(id: String, text: NSAttributedString)] {
        servers.compactMap { store in
            guard store.online, let cpu = store.snapshot?.cpu?.percent else { return nil }
            let text = NSMutableAttributedString(string: "  ", attributes: [.font: font])
            text.append(NSAttributedString(attachment: Self.glyph("server.rack", label: "Servidor", font: font)))
            text.append(NSAttributedString(string: " \(Int(cpu.rounded()))%",
                                           attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            return (store.id, text)
        }
    }

    /// Símbolo SF para incrustar en el título. Se pinta con `labelColor` al dibujarse,
    /// porque una imagen dentro de un texto no se tiñe sola como el `image` del botón.
    private static func glyph(_ name: String, label: String, font: NSFont) -> NSTextAttachment {
        let attachment = NSTextAttachment()
        let config = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(config) else { return attachment }
        let size = symbol.size
        attachment.image = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: rect)
            NSColor.labelColor.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - size.height) / 2, width: size.width, height: size.height)
        return attachment
    }

    private func updateStatusTitle() {
        guard let button = statusItem.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize,
                                                    weight: .medium)
        let segments = serverTitleSegments(font: font)
        serverSegments = segments.map { ($0.id, $0.text.size().width) }
        let items = vm.menuBarItems(using: settings)

        let summary = items.map { "\($0.metric.label): \($0.text)" }
        button.toolTip = summary.isEmpty ? nil : summary.joined(separator: "\n")
        button.setAccessibilityLabel((["Nova"] + summary).joined(separator: ", "))

        // Un solo índice y sin servidores: imagen plantilla + título normal, para
        // que macOS lo adapte solo (claro/oscuro, barra activa/inactiva, resaltado).
        if segments.isEmpty, items.count <= 1 {
            let symbol = items.first?.metric.symbol ?? settings.orderedMenuBarMetrics.first?.symbol ?? "cpu"
            let config = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            button.attributedTitle = NSAttributedString(string: "")
            button.title = " \(items.first?.text ?? "--")"
            return
        }

        // Varios índices o servidores: todo en un único título con iconos
        // incrustados (estilo «icono + valor»), para que macOS no los separe.
        button.image = nil
        let title = NSMutableAttributedString()
        if items.isEmpty {
            title.append(NSAttributedString(string: "--", attributes: textAttributes(font)))
        }
        for (i, item) in items.enumerated() {
            if i > 0 { title.append(NSAttributedString(string: "  ", attributes: textAttributes(font))) }
            title.append(NSAttributedString(attachment: Self.glyph(item.metric.symbol,
                                                                   label: item.metric.label, font: font)))
            title.append(NSAttributedString(string: " \(item.text)", attributes: textAttributes(font)))
        }
        segments.forEach { title.append($0.text) }
        button.attributedTitle = title
    }

    private func textAttributes(_ font: NSFont) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: NSColor.labelColor]
    }

    /// Escribe el informe de diagnóstico a un archivo y lo revela en el Finder.
    /// Usa el directorio temporal para no requerir permisos de TCC (Escritorio,
    /// Documentos…).
    func runDiagnostics() {
        // Un informe a la vez: varios clics seguidos solo repetirían el trabajo
        // y abrirían el Finder una vez por clic.
        guard !isRunningDiagnostics else { return }
        isRunningDiagnostics = true
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Nova-sensores.txt")
        // El informe tarda unos segundos (muestreos de SMC e IOReport): fuera
        // del hilo principal para no congelar la barra de menú.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Diagnostics.writeReport(to: url) }
            DispatchQueue.main.async {
                self.isRunningDiagnostics = false
                self.popover.performClose(nil)
                switch result {
                case .success:
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                case .failure(let error):
                    NSLog("Nova: no se pudo escribir el diagnóstico: \(error)")
                    let alert = NSAlert()
                    alert.messageText = "No se pudo guardar el diagnóstico"
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
            }
        }
    }

    /// Crea la vista SwiftUI del desplegable. Se monta al abrirlo y se suelta al
    /// cerrarlo (`popoverDidClose`): una vista viva aunque el desplegable esté
    /// cerrado se sigue re-renderizando en cada refresco y retiene la memoria
    /// de SwiftUI y Charts.
    private func makePopoverContent() -> NSViewController {
        // El popover se ajusta al tamaño intrínseco de la vista SwiftUI, así que
        // la altura se adapta a los sensores visibles (con un tope, ver la vista).
        let local = MenuBarPopoverView(vm: vm,
                                       ui: popoverUI,
                                       onOpenWindow: { [weak self] in self?.openMainWindow() },
                                       onDiagnose: { [weak self] in self?.runDiagnostics() },
                                       onPreferences: { [weak self] in self?.openPreferences() },
                                       onQuit: { NSApp.terminate(nil) })
        let root: AnyView
        if servers.isEmpty {
            root = AnyView(local)
        } else {
            root = AnyView(MachinePopoverView(ui: popoverUI,
                                              servers: servers,
                                              local: local,
                                              onPreferences: { [weak self] in self?.openPreferences() },
                                              onQuit: { NSApp.terminate(nil) }))
        }
        let hosting = NSHostingController(
            rootView: root
                .environmentObject(settings)
                .environmentObject(UpdateChecker.shared)
        )
        hosting.sizingOptions = [.preferredContentSize]
        return hosting
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
    }

    /// Abre el desplegable en la máquina pulsada (la temperatura o el tramo de un servidor). Si ya
    /// mostraba esa máquina lo cierra; si mostraba otra, cambia de máquina y se recoloca sin cerrarse.
    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        let (machine, anchor) = clickedMachine(in: button)
        if popover.isShown, popoverUI.machine == machine {
            popover.performClose(sender)
            return
        }
        popoverUI.machine = machine
        if popover.contentViewController == nil {
            popover.contentViewController = makePopoverContent()
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: anchor, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// Máquina bajo el clic y el rectángulo al que apuntar la flecha del desplegable. Los tramos de
    /// servidor van al final del título; el margen derecho del botón es aproximado.
    private func clickedMachine(in button: NSStatusBarButton) -> (Machine, NSRect) {
        let bounds = button.bounds
        // Solo un clic de ratón tiene posición fiable; con teclado o VoiceOver se abre este Mac.
        guard !serverSegments.isEmpty, let event = NSApp.currentEvent,
              [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].contains(event.type)
        else { return (.local, bounds) }
        let x = button.convert(event.locationInWindow, from: nil).x
        var right = bounds.maxX - 4
        for segment in serverSegments.reversed() {
            let left = right - segment.width
            if x >= left {
                return (.server(segment.id), NSRect(x: left, y: bounds.minY, width: segment.width, height: bounds.height))
            }
            right = left
        }
        return (.local, NSRect(x: bounds.minX, y: bounds.minY, width: right - bounds.minX, height: bounds.height))
    }

    /// Abre (o trae al frente) la ventana principal con la lista detallada.
    func openMainWindow() {
        if mainWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Nova — Sensores"
            window.contentViewController = NSHostingController(
                rootView: ContentView(vm: vm, ui: windowUI).environmentObject(settings))
            window.isReleasedWhenClosed = false
            window.delegate = self
            if let frame = mainWindowFrame {
                window.setFrame(frame, display: false)
            } else {
                window.center()
            }
            mainWindow = window
        }
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// Al cerrar la ventana principal se suelta entera (se recrea al reabrirla)
    /// para que su vista deje de re-renderizarse y libere memoria.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        mainWindowFrame = window.frame
        window.contentViewController = nil
        mainWindow = nil
    }

    /// Abre (o trae al frente) la ventana de preferencias.
    func openPreferences() {
        if prefsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 440, height: 560),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Preferencias"
            window.contentViewController = NSHostingController(
                rootView: PreferencesView().environmentObject(settings))
            window.isReleasedWhenClosed = false
            window.center()
            prefsWindow = window
        }
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        prefsWindow?.makeKeyAndOrderFront(nil)
    }
}
