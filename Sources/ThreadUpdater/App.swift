import AppKit
import ThreadUpdaterCore
import SwiftUI

@main
struct ThreadUpdaterApp: App {
    @StateObject private var matter = MatterService()

    var body: some Scene {
        Window("Thread Updater", id: "main") {
            ContentView()
                .environmentObject(matter)
                .frame(minWidth: 560, minHeight: 380)
                .onAppear { matter.start() }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 640, height: 460)

        Window("Journal", id: "journal") {
            JournalView()
                .environmentObject(matter)
                .frame(minWidth: 520, minHeight: 300)
        }
        .defaultSize(width: 720, height: 420)
        .keyboardShortcut("l", modifiers: [.command, .shift])
    }
}

struct ContentView: View {
    @EnvironmentObject var matter: MatterService
    @Environment(\.openWindow) private var openWindow
    @State private var showingAdd = false

    var body: some View {
        Group {
            if matter.devices.isEmpty {
                EmptyStateView(showingAdd: $showingAdd)
            } else {
                List(matter.devices) { row in
                    DeviceRowView(row: row)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Circle().fill(matter.isReady ? .green : .orange).frame(width: 7, height: 7)
                Text(matter.controllerState).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let last = matter.lastCheck {
                    TimelineView(.periodic(from: .now, by: 60)) { _ in
                        Text("· vérifié \(last, format: .relative(presentation: .named))")
                            .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                let count = matter.updatesAvailableCount
                if count > 0 {
                    Text("\(count) mise\(count > 1 ? "s" : "") à jour disponible\(count > 1 ? "s" : "")")
                        .font(.caption).foregroundStyle(.secondary)
                    if count > 1 {
                        Button("Tout mettre à jour") { matter.updateAll() }
                            .controlSize(.small)
                            .help("Met à jour les objets un par un")
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.bar)
        }
        .toolbar {
            ToolbarItemGroup {
                Button {
                    openWindow(id: "journal")
                } label: { Label("Journal", systemImage: "list.bullet.rectangle") }
                    .help("Afficher le journal des mises à jour (⇧⌘L)")
                Button {
                    Task { await matter.refreshAll() }
                } label: { Label("Vérifier", systemImage: "arrow.clockwise") }
                    .help("Vérifier les mises à jour")
                    .disabled(!matter.isReady || matter.devices.isEmpty)
                Button {
                    showingAdd = true
                } label: { Label("Ajouter", systemImage: "plus") }
                    .help("Ajouter un objet Matter")
                    .disabled(!matter.isReady)
            }
        }
        .sheet(isPresented: $showingAdd) {
            AddDeviceView().environmentObject(matter)
        }
    }
}

struct EmptyStateView: View {
    @EnvironmentObject var matter: MatterService
    @Binding var showingAdd: Bool

    var body: some View {
        ContentUnavailableView {
            Label("Aucun objet", systemImage: "lightbulb.2")
        } description: {
            Text("Ajoutez vos objets IKEA Matter pour vérifier et installer leurs mises à jour. Ils resteront dans Apple Maison.")
        } actions: {
            Button("Ajouter un objet…") { showingAdd = true }
                .buttonStyle(.borderedProminent)
                .disabled(!matter.isReady)
        }
    }
}

struct DeviceRowView: View {
    @EnvironmentObject var matter: MatterService
    let row: DeviceRow
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmRemove = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: Self.icon(for: row.info.name))
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.info.name).font(.body.weight(.medium))
                Text(versionText).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            statusView
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Vérifier") { Task { await matter.checkForUpdate(nodeID: row.id) } }
            Button("Renommer…") { newName = row.info.name; renaming = true }
            Divider()
            Button("Retirer de Thread Updater…", role: .destructive) { confirmRemove = true }
        }
        .alert("Renommer", isPresented: $renaming) {
            TextField("Nom", text: $newName)
            Button("Annuler", role: .cancel) {}
            Button("OK") { matter.rename(nodeID: row.id, to: newName) }
        }
        .confirmationDialog("Retirer « \(row.info.name) » ?", isPresented: $confirmRemove) {
            Button("Retirer", role: .destructive) { Task { await matter.remove(nodeID: row.id) } }
        } message: {
            Text("L'objet reste dans Apple Maison ; seul l'accès de Thread Updater est supprimé.")
        }
    }

    private var versionText: String {
        var s = "Version " + (row.info.softwareVersionString ?? "?")
        if case .updateAvailable(let r) = row.status { s += "  →  \(r.softwareVersionString)" }
        return s
    }

    @ViewBuilder private var statusView: some View {
        switch row.status {
        case .unknown:
            Text("—").foregroundStyle(.secondary)
        case .checking:
            ProgressView().controlSize(.small)
        case .upToDate:
            Label("À jour", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).labelStyle(.titleAndIcon).font(.callout)
        case .updateAvailable(let r):
            HStack(spacing: 8) {
                if let notes = r.releaseNotesURL {
                    Link("Notes de version", destination: notes).font(.caption)
                }
                Button("Mettre à jour") { Task { await matter.startUpdate(nodeID: row.id) } }
                    .buttonStyle(.borderedProminent)
            }
        case .queued:
            HStack(spacing: 6) {
                Image(systemName: "clock").foregroundStyle(.secondary)
                Text("En file d'attente").font(.callout).foregroundStyle(.secondary)
                Button {
                    matter.cancelQueued(nodeID: row.id)
                } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Retirer de la file d'attente")
            }
        case .downloading:
            busy("Téléchargement…")
        case .waitingForDevice:
            busy("Appuyez sur un bouton de l'objet…")
                .help("Les capteurs et télécommandes sur pile peuvent mettre du temps à répondre : appuyez sur leur bouton pour les réveiller.")
        case .announced:
            busy("En attente de l'objet…")
                .help("L'objet a été prévenu : il vient chercher le firmware dans les minutes qui suivent. Laissez l'app ouverte.")
        case .transferring(let p):
            VStack(alignment: .trailing, spacing: 2) {
                ProgressView(value: p.fraction)
                    .frame(width: 160)
                    .tint(p.paused ? .orange : nil)
                if p.paused {
                    Text("En pause : appuyez sur un bouton de l'objet")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    Text(Self.transferText(p)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        case .applying:
            busy("Installation…")
        case .updated(let v):
            Label("Mis à jour (\(v))", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green).font(.callout)
        case .unreachable(let msg):
            Label("Injoignable", systemImage: "wifi.exclamationmark")
                .foregroundStyle(.orange).font(.callout).help(msg)
        case .error(let msg):
            HStack {
                Label("Échec", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).font(.callout).help(msg)
                Button("Réessayer") { Task { await matter.checkForUpdate(nodeID: row.id) } }
            }
        }
    }

    /// « Envoi 48 % · 1,2 Ko/s · encore ~6 min »
    static func transferText(_ p: TransferProgress) -> String {
        var parts = ["Envoi \(Int(p.fraction * 100)) %"]
        if let rate = p.bytesPerSecond { parts.append(TransferProgress.formatRate(rate)) }
        if let left = p.remaining, p.fraction < 1 { parts.append("encore ~\(TransferProgress.formatDuration(left))") }
        return parts.joined(separator: " · ")
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }

    static func icon(for name: String) -> String {
        let n = name.uppercased()
        if n.contains("BILRESA") || n.contains("REMOTE") || n.contains("BUTTON") || n.contains("SCROLL") { return "button.programmable" }
        if n.contains("SENSOR") || n.contains("MYGG") || n.contains("TIMMERFLOTTE") || n.contains("KLIPPBOK") { return "sensor" }
        if n.contains("ALPSTUGA") || n.contains("AIR") { return "aqi.medium" }
        if n.contains("PLUG") || n.contains("GRILLPLATS") { return "powerplug" }
        if n.contains("BLIND") || n.contains("KADRILJ") || n.contains("FYRTUR") { return "blinds.horizontal.closed" }
        return "lightbulb"
    }
}

struct AddDeviceView: View {
    @EnvironmentObject var matter: MatterService
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Ajouter un objet").font(.title2.bold())
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Sur l'iPhone, ouvrez **Maison** et touchez l'objet IKEA.")
                Text("2. Ouvrez ses **Réglages**, puis **Activer le mode de jumelage**.")
                Text("3. Copiez le **code de configuration** affiché et collez-le ci-dessous.")
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            TextField("Code de configuration (ex. 1234-567-8901)", text: $code)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospacedDigit())
                .disabled(working)
                .onSubmit(add)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if working {
                    ProgressView().controlSize(.small)
                    Text("Ajout en cours (jusqu'à une minute)…").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                Button("Ajouter", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || working)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func add() {
        guard !working else { return }
        working = true
        error = nil
        Task {
            do {
                try await matter.addDevice(code: code)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            working = false
        }
    }
}

/// Journal des étapes de mise à jour : annonce, demande du firmware, transfert, installation…
struct JournalView: View {
    @EnvironmentObject var matter: MatterService

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        ScrollViewReader { proxy in
            Group {
                if matter.log.isEmpty {
                    ContentUnavailableView("Journal vide", systemImage: "list.bullet.rectangle",
                                           description: Text("Les étapes des mises à jour s'afficheront ici."))
                } else {
                    List(matter.log) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: Self.icon(entry.level))
                                .foregroundStyle(Self.color(entry.level))
                                .frame(width: 16)
                            Text(Self.time.string(from: entry.date))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if let device = entry.device {
                                Text(device).font(.callout.weight(.medium))
                            }
                            Text(entry.message).font(.callout).textSelection(.enabled)
                        }
                        .id(entry.id)
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                }
            }
            .onChange(of: matter.log.last?.id) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
            }
            .onAppear { if let id = matter.log.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
        }
        .toolbar {
            ToolbarItemGroup {
                Button {
                    let text = matter.log.map(\.fileLine).joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: { Label("Copier", systemImage: "doc.on.doc") }
                    .help("Copier le journal")
                    .disabled(matter.log.isEmpty)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([AppPaths.journal])
                } label: { Label("Fichier", systemImage: "folder") }
                    .help("Afficher le fichier journal complet dans le Finder")
            }
        }
    }

    static func icon(_ level: LogEntry.Level) -> String {
        switch level {
        case .info: "circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.circle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    static func color(_ level: LogEntry.Level) -> Color {
        switch level {
        case .info: .secondary
        case .success: .green
        case .warning: .orange
        case .error: .red
        }
    }
}
