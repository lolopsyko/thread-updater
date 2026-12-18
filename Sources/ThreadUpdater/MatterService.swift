import AppKit
import Foundation
import Matter
import ThreadUpdaterCore
import SwiftUI
import os

/// État d'un objet dans l'interface.
enum DeviceStatus: Equatable {
    case unknown
    case checking
    case upToDate
    case updateAvailable(FirmwareRelease)
    /// En attente dans la file « Tout mettre à jour ».
    case queued(FirmwareRelease)
    case downloading
    case waitingForDevice
    /// Objet prévenu : il viendra chercher le firmware après un court délai.
    case announced
    case transferring(TransferProgress)
    case applying
    case updated(String)
    case unreachable(String)
    case error(String)

    /// Une mise à jour est disponible (proposée ou en file d'attente).
    var pendingRelease: FirmwareRelease? {
        switch self {
        case .updateAvailable(let r), .queued(let r): return r
        default: return nil
        }
    }

    var isBusy: Bool {
        switch self {
        case .checking, .queued, .downloading, .waitingForDevice, .announced, .transferring, .applying: return true
        default: return false
        }
    }
}

struct DeviceRow: Identifiable, Equatable {
    var info: KnownDevice
    var status: DeviceStatus = .unknown
    var id: UInt64 { info.nodeID }
}

enum MatterError: LocalizedError {
    case notStarted
    case invalidCode
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notStarted: return "Le contrôleur Matter n'est pas démarré."
        case .invalidCode: return "Code d'association invalide. Utilisez le code à 11 chiffres (ou le code QR « MT:… »)."
        case .failed(let s): return s
        }
    }
}

@MainActor
final class MatterService: ObservableObject {
    @Published var devices: [DeviceRow] = []
    @Published var controllerState: String = "Démarrage…"
    @Published var isReady = false

    private var controller: MTRDeviceController?
    private let storage = FileStorage(url: AppPaths.matterStorage)
    private let otaProvider = OTAProvider()
    private let controllerDelegate = ControllerDelegate()
    private let queue = DispatchQueue(label: "threadupdater.matter")
    @Published var log: [LogEntry] = []

    // Suivi des mises à jour en cours, par objet.
    private let pendingStore = PendingUpdateStore(url: AppPaths.pendingUpdates)
    private let journal = JournalFile(url: AppPaths.journal)
    private var targets: [UInt64: FirmwareRelease] = [:]
    private var watchdogs: [UInt64: UpdateWatchdog] = [:]
    private var announceTasks: [UInt64: Task<Void, Never>] = [:]
    private var superviseTasks: [UInt64: Task<Void, Never>] = [:]
    private var restarts: [UInt64: Int] = [:]
    /// Annonce en cours par objet (jeton de la tâche qui l'a lancée).
    private var announcing: [UInt64: UUID] = [:]
    private var progressMilestone: [UInt64: Int] = [:]
    static let maxRestarts = 6
    /// Transferts interrompus d'affilée sans progresser : au-delà, on abandonne.
    private var interruptions: [UInt64: Int] = [:]
    static let maxInterruptions = 10
    /// Position atteinte dans le fichier pendant le transfert en cours (pour le journal).
    private var reached: [UInt64: (bytes: UInt64, size: Int)] = [:]

    private func reachedText(_ n: UInt64) -> String {
        guard let r = reached[n] else { return "" }
        return " à \(r.bytes / 1024) Ko sur \(r.size / 1024) Ko"
    }
    private var transferStats: [UInt64: TransferStats] = [:]

    // File « Tout mettre à jour » (un objet à la fois) et reprises en attente.
    private var updateQueue = UpdateQueue()
    private var resumeInfo: [UInt64: PendingUpdate] = [:]

    // Notifications et vérification quotidienne.
    private let notifier = Notifier()
    @Published var lastCheck: Date? = UserDefaults.standard.object(forKey: "lastCheck") as? Date
    private var dailyTask: Task<Void, Never>?

    static let fabricID: UInt64 = 1
    static let ourVendorID: UInt16 = 0xFFF1 // identifiant « test » réservé aux contrôleurs non certifiés

    init() {
        devices = DeviceFile.load().map { DeviceRow(info: $0) }
        otaProvider.onEvent = { [weak self] event in self?.handleOTA(event) }
    }

    // MARK: - Démarrage

    func start() {
        guard controller == nil else { return }
        do {
            let factory = MTRDeviceControllerFactory.sharedInstance()
            let params = MTRDeviceControllerFactoryParams(storage: storage)
            params.otaProviderDelegate = otaProvider
            params.shouldStartServer = true   // nécessaire pour que les objets viennent chercher le firmware
            try factory.start(params)

            // Clés « ikeaconnect.* » : nom d'origine de l'app, conservé pour garder le fabric existant.
            let signer = try P256Keypair.loadOrCreate(storage: storage, key: "ikeaconnect.ca-key")
            let ipk = loadOrCreateIPK()
            let startup = MTRDeviceControllerStartupParams(ipk: ipk, fabricID: NSNumber(value: Self.fabricID), nocSigner: signer)
            startup.vendorID = NSNumber(value: Self.ourVendorID)

            let c: MTRDeviceController
            if storage.storageData(forKey: "ikeaconnect.fabric-created") != nil {
                c = try factory.createController(onExistingFabric: startup)
            } else {
                startup.nodeID = NSNumber(value: UInt64(0x1C0_0001))
                c = try factory.createController(onNewFabric: startup)
                _ = storage.setStorageData(Data([1]), forKey: "ikeaconnect.fabric-created")
            }
            c.setDeviceControllerDelegate(controllerDelegate, queue: .main)
            controller = c
            isReady = true
            controllerState = "Prêt"
            record(nil, "Contrôleur Matter démarré")
            notifier.requestAuthorization()
            Task {
                await resumePendingUpdates()
                await refreshAll()
                startDailyChecks()
            }
        } catch {
            controllerState = "Erreur au démarrage : \(error.localizedDescription)"
            record(nil, controllerState, level: .error)
        }
    }

    private func loadOrCreateIPK() -> Data {
        if let ipk = storage.storageData(forKey: "ikeaconnect.ipk") { return ipk }
        var ipk = Data(count: 16)
        ipk.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        _ = storage.setStorageData(ipk, forKey: "ikeaconnect.ipk")
        return ipk
    }

    // MARK: - Ajout d'un objet (multi-admin)

    func addDevice(code rawCode: String) async throws {
        guard let controller else { throw MatterError.notStarted }
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = code.hasPrefix("MT:") ? code : code.filter(\.isNumber)
        guard let payload = MTRSetupPayload(payload: normalized) else { throw MatterError.invalidCode }

        let nodeID = (devices.map(\.info.nodeID).max() ?? 99) + 1
        try await controllerDelegate.commission(controller: controller, payload: payload, nodeID: nodeID)

        var info = KnownDevice(nodeID: nodeID, name: "Objet \(nodeID)")
        devices.append(DeviceRow(info: info))
        persist()
        if let read = try? await readBasicInfo(nodeID: nodeID) {
            info = read
            update(nodeID) { $0.info = read }
            persist()
        }
        await checkForUpdate(nodeID: nodeID)
    }

    /// Retire notre accès à l'objet (il reste dans Apple Maison).
    func remove(nodeID: UInt64) async {
        stopTracking(nodeID)
        leaveQueue(nodeID)
        if let controller {
            let device = MTRBaseDevice(nodeID: NSNumber(value: nodeID), controller: controller)
            if let creds = MTRBaseClusterOperationalCredentials(device: device, endpointID: 0, queue: queue),
               let index = try? await creds.readAttributeCurrentFabricIndex() {
                let p = MTROperationalCredentialsClusterRemoveFabricParams()
                p.fabricIndex = index
                _ = try? await creds.removeFabric(with: p)
            }
            controller.forgetDevice(withNodeID: NSNumber(value: nodeID))
        }
        devices.removeAll { $0.id == nodeID }
        persist()
    }

    func rename(nodeID: UInt64, to name: String) {
        update(nodeID) { $0.info.name = name }
        persist()
    }

    // MARK: - Lecture et vérification

    private func readBasicInfo(nodeID: UInt64) async throws -> KnownDevice {
        guard let controller else { throw MatterError.notStarted }
        let device = MTRBaseDevice(nodeID: NSNumber(value: nodeID), controller: controller)
        guard let basic = MTRBaseClusterBasicInformation(device: device, endpointID: 0, queue: queue) else {
            throw MatterError.failed("Cluster Basic Information introuvable")
        }
        var info = devices.first { $0.id == nodeID }?.info ?? KnownDevice(nodeID: nodeID, name: "Objet \(nodeID)")
        info.vendorID = try await basic.readAttributeVendorID().intValue
        info.productID = try await basic.readAttributeProductID().intValue
        info.softwareVersion = try await basic.readAttributeSoftwareVersion().intValue
        info.softwareVersionString = try? await basic.readAttributeSoftwareVersionString()
        if info.name.hasPrefix("Objet "), let label = try? await basic.readAttributeNodeLabel(), !label.isEmpty {
            info.name = label
        } else if info.name.hasPrefix("Objet "), let product = try? await basic.readAttributeProductName(), !product.isEmpty {
            info.name = product
        }
        return info
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for row in devices where !row.status.isBusy {
                group.addTask { await self.checkForUpdate(nodeID: row.id) }
            }
        }
        lastCheck = Date()
        UserDefaults.standard.set(lastCheck, forKey: "lastCheck")
        notifyNewUpdates()
    }

    /// Vérifie les mises à jour une fois par jour tant que l'app est ouverte.
    private func startDailyChecks() {
        dailyTask?.cancel()
        dailyTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                guard let self, !Task.isCancelled else { return }
                if DailyCheck.isDue(lastCheck: self.lastCheck, now: Date()) {
                    self.record(nil, "Vérification quotidienne des mises à jour")
                    await self.refreshAll()
                }
            }
        }
    }

    /// Notifie les mises à jour disponibles qui n'ont pas encore été signalées.
    private func notifyNewUpdates() {
        let defaults = UserDefaults.standard
        let notified = Set(defaults.stringArray(forKey: "notifiedUpdates") ?? [])
        var keys: [String: String] = [:]   // clé → nom de l'objet
        for row in devices {
            guard case .updateAvailable(let r) = row.status else { continue }
            keys["\(r.vendorID)-\(r.productID)-\(r.softwareVersion)-\(row.id)"] = row.info.name
        }
        let fresh = DailyCheck.newlyAvailable(keys.keys.sorted(), alreadyNotified: notified)
        guard !fresh.isEmpty else { return }
        defaults.set(Array(notified.union(fresh)), forKey: "notifiedUpdates")
        let names = fresh.compactMap { keys[$0] }
        if names.count == 1 {
            notifier.post(title: "Mise à jour disponible", body: "\(names[0]) peut être mis à jour.")
        } else {
            notifier.post(title: "\(names.count) mises à jour disponibles", body: names.joined(separator: ", "))
        }
    }

    func checkForUpdate(nodeID: UInt64) async {
        guard targets[nodeID] == nil, updateQueue.current != nodeID else { return } // mise à jour en cours
        if case .queued = devices.first(where: { $0.id == nodeID })?.status { return }
        update(nodeID) { $0.status = .checking }
        do {
            let info = try await readBasicInfo(nodeID: nodeID)
            update(nodeID) { $0.info = info }
            persist()
            guard let vid = info.vendorID, let pid = info.productID, let current = info.softwareVersion else {
                update(nodeID) { $0.status = .error("Informations incomplètes") }
                return
            }
            if let release = try await DCLClient.latestUpdate(vendorID: vid, productID: pid, currentVersion: current) {
                update(nodeID) { $0.status = .updateAvailable(release) }
            } else {
                update(nodeID) { $0.status = .upToDate }
            }
        } catch {
            update(nodeID) { $0.status = .unreachable(error.localizedDescription) }
            record(nodeID, "Injoignable : \(error.localizedDescription)", level: .warning)
        }
    }

    // MARK: - Mise à jour

    /// Bouton « Mettre à jour » : passe par la file pour ne jamais lancer deux transferts à la fois.
    func startUpdate(nodeID: UInt64) async {
        enqueue([nodeID])
    }

    /// Bouton « Tout mettre à jour ».
    func updateAll() {
        enqueue(devices.filter { if case .updateAvailable = $0.status { true } else { false } }.map(\.id))
    }

    var updatesAvailableCount: Int {
        devices.filter { if case .updateAvailable = $0.status { true } else { false } }.count
    }

    private func enqueue(_ ids: [UInt64]) {
        guard controller != nil else { return }
        var added: [UInt64] = []
        for id in ids {
            guard let row = devices.first(where: { $0.id == id }), case .updateAvailable(let r) = row.status else { continue }
            update(id) { $0.status = .queued(r) }
            added.append(id)
        }
        guard !added.isEmpty else { return }
        updateQueue.enqueue(added)
        if added.count > 1 { record(nil, "\(added.count) mises à jour mises en file d'attente") }
        advanceQueue()
    }

    /// Retire un objet de la file d'attente (bouton ✕).
    func cancelQueued(nodeID: UInt64) {
        guard case .queued(let r) = devices.first(where: { $0.id == nodeID })?.status else { return }
        leaveQueue(nodeID)
        resumeInfo[nodeID] = nil
        pendingStore.remove(nodeID: nodeID)
        update(nodeID) { $0.status = .updateAvailable(r) }
        record(nodeID, "Retiré de la file d'attente")
    }

    private func leaveQueue(_ nodeID: UInt64) {
        let wasCurrent = updateQueue.current == nodeID
        updateQueue.finished(nodeID)
        if wasCurrent { advanceQueue() }
    }

    /// Lance la mise à jour suivante si aucune n'est en cours.
    private func advanceQueue() {
        guard let id = updateQueue.next() else { return }
        guard let row = devices.first(where: { $0.id == id }), case .queued(let release) = row.status else {
            updateQueue.finished(id)
            advanceQueue()
            return
        }
        Task {
            if let resumed = resumeInfo.removeValue(forKey: id) {
                record(id, "Reprise de la mise à jour vers \(resumed.release.softwareVersionString) interrompue")
                await launch(resumed, currentVersion: row.info.softwareVersion ?? 0, resumed: true)
            } else {
                record(id, "Mise à jour vers \(release.softwareVersionString) lancée")
                let pending = PendingUpdate(nodeID: id, release: release, startedAt: Date())
                await launch(pending, currentVersion: row.info.softwareVersion ?? 0, resumed: false)
            }
        }
    }

    /// Télécharge, vérifie et prépare le firmware, puis prévient l'objet.
    private func launch(_ pending: PendingUpdate, currentVersion: Int, resumed: Bool) async {
        let nodeID = pending.nodeID
        do {
            update(nodeID) { $0.status = .downloading }
            let file = try await DCLClient.download(pending.release)
            try otaProvider.prepare(nodeID: nodeID, file: file, release: pending.release, currentVersion: currentVersion)
        } catch {
            fail(nodeID, error.localizedDescription)
            return
        }
        pendingStore.upsert(pending)
        targets[nodeID] = pending.release
        // Une mise à jour reprise garde sa date de départ : le délai total reste borné.
        watchdogs[nodeID] = UpdateWatchdog(startedAt: resumed ? pending.startedAt : Date())
        watchdogs[nodeID]?.activity(at: Date(), phase: .waiting)
        restarts[nodeID] = 0
        progressMilestone[nodeID] = nil
        superviseUpdate(nodeID: nodeID)
        announceUntilReachable(nodeID: nodeID)
    }

    /// Reprend les mises à jour qui étaient en cours quand l'app a été quittée.
    private func resumePendingUpdates() async {
        for pending in pendingStore.load() {
            let nodeID = pending.nodeID
            guard devices.contains(where: { $0.id == nodeID }) else {
                pendingStore.remove(nodeID: nodeID)
                continue
            }
            update(nodeID) { $0.status = .checking }
            // L'objet a peut-être fini pendant que l'app était fermée.
            if let version = await readSoftwareVersion(nodeID: nodeID) {
                if version >= pending.release.softwareVersion {
                    record(nodeID, "La mise à jour s'est terminée pendant que l'app était fermée", level: .success)
                    await finishSuccess(nodeID, version: version)
                    continue
                }
                update(nodeID) { $0.info.softwareVersion = version }
            }
            resumeInfo[nodeID] = pending
            update(nodeID) { $0.status = .queued(pending.release) }
            updateQueue.enqueue([nodeID])
            advanceQueue()
        }
    }

    /// Prévient l'objet qu'une mise à jour l'attend chez nous : il vient alors la chercher.
    private func announce(nodeID: UInt64, controller: MTRDeviceController) async throws {
        let device = MTRBaseDevice(nodeID: NSNumber(value: nodeID), controller: controller)
        guard let requestor = MTRBaseClusterOTASoftwareUpdateRequestor(device: device, endpointID: 0, queue: queue),
              let providerID = controller.controllerNodeID else {
            throw MatterError.failed("Cet objet ne prend pas en charge les mises à jour Matter.")
        }
        let p = MTROTASoftwareUpdateRequestorClusterAnnounceOTAProviderParams()
        p.providerNodeID = providerID
        p.vendorID = NSNumber(value: Self.ourVendorID)
        p.announcementReason = NSNumber(value: MTROTASoftwareUpdateRequestorAnnouncementReason.urgentUpdateAvailable.rawValue)
        p.endpoint = 0
        // « Urgent » : l'objet interroge sous 1 à 60 s au lieu de 1 à 600 s.
        try await requestor.announceOTAProvider(with: p)
    }

    /// Annonce la mise à jour, en réessayant toutes les 15 s pendant 10 min
    /// (le temps de réveiller un objet sur pile).
    private func announceUntilReachable(nodeID: UInt64, after delay: Duration = .zero) {
        update(nodeID) { $0.status = .waitingForDevice }
        announceTasks[nodeID]?.cancel()
        let token = UUID()
        announcing[nodeID] = token
        announceTasks[nodeID] = Task { [weak self] in
            defer { if self?.announcing[nodeID] == token { self?.announcing[nodeID] = nil } }
            if delay > .zero { try? await Task.sleep(for: delay) }
            for attempt in 0..<40 {
                guard let self, !Task.isCancelled, let controller = self.controller,
                      self.otaProvider.isPrepared(nodeID: nodeID) else { return }
                do {
                    try await self.announce(nodeID: nodeID, controller: controller)
                    guard !Task.isCancelled else { return }
                    self.record(nodeID, "Objet prévenu, en attente de sa demande de firmware (jusqu'à quelques minutes)")
                    self.update(nodeID) { $0.status = .announced }
                    self.watchdogs[nodeID]?.activity(at: Date(), phase: .waiting)
                    return
                } catch {
                    if attempt == 0 {
                        self.record(nodeID, "Objet injoignable (endormi ?) : appuyez sur un de ses boutons", level: .warning)
                    }
                }
                try? await Task.sleep(for: .seconds(15))
            }
            guard let self, !Task.isCancelled else { return }
            self.fail(nodeID, "L'objet ne répond plus. Appuyez sur son bouton puis réessayez.")
        }
    }

    /// Surveille la mise à jour sans déranger l'objet : on ne l'interroge que s'il reste
    /// silencieux pendant l'installation (voir `UpdateWatchdog`).
    private func superviseUpdate(nodeID: UInt64) {
        superviseTasks[nodeID]?.cancel()
        superviseTasks[nodeID] = Task { [weak self] in
            var idleProbes = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled, let dog = self.watchdogs[nodeID],
                      let target = self.targets[nodeID] else { return }
                switch dog.decide(at: Date()) {
                case .wait:
                    self.refreshTransferProgress(nodeID)
                    continue
                case .timeout(let why):
                    self.fail(nodeID, why)
                    return
                case .restartTransfer:
                    // Une annonce est déjà en cours (objet endormi) : elle a son propre délai.
                    guard self.announcing[nodeID] == nil else { continue }
                    let n = (self.restarts[nodeID] ?? 0) + 1
                    self.restarts[nodeID] = n
                    guard n <= Self.maxRestarts else {
                        self.fail(nodeID, "L'objet ne vient pas chercher le firmware (\(Self.maxRestarts) relances sans succès).")
                        return
                    }
                    let what = dog.phase == .transferring ? "Transfert figé" : "Pas de demande de l'objet"
                    self.record(nodeID, "\(what) depuis 5 min : nouvelle annonce (\(n)/\(Self.maxRestarts))", level: .warning)
                    self.watchdogs[nodeID]?.activity(at: Date(), phase: .waiting)
                    self.announceUntilReachable(nodeID: nodeID)
                case .probe:
                    self.watchdogs[nodeID]?.probed(at: Date())
                    if let v = await self.readSoftwareVersion(nodeID: nodeID), v >= target.softwareVersion {
                        await self.finishSuccess(nodeID, version: v)
                        return
                    }
                    guard let state = await self.readOTAState(nodeID: nodeID) else { continue }
                    self.record(nodeID, "Pas de nouvelles de l'objet : état OTA \(Self.otaStateName(state.state))"
                                + (state.progress.map { " (\($0) %)" } ?? ""))
                    idleProbes = state.state == 1 ? idleProbes + 1 : 0
                    if idleProbes >= 3 {
                        self.fail(nodeID, "L'objet a reçu le firmware mais ne l'a pas installé (état : inactif).")
                        return
                    }
                }
            }
        }
    }

    /// Recalcule la progression affichée (temps restant, pause) entre deux blocs.
    private func refreshTransferProgress(_ nodeID: UInt64) {
        guard case .transferring(let old) = devices.first(where: { $0.id == nodeID })?.status,
              let stats = transferStats[nodeID] else { return }
        let now = stats.progress(at: Date())
        if now.paused && !old.paused {
            record(nodeID, "Transfert en pause\(reachedText(nodeID)) : l'objet ne demande plus de blocs (appuyez sur un de ses boutons)", level: .warning)
        }
        if now != old { update(nodeID) { $0.status = .transferring(now) } }
    }

    private func finishSuccess(_ nodeID: UInt64, version: Int) async {
        stopTracking(nodeID)
        update(nodeID) {
            $0.info.softwareVersion = version
            $0.status = .updated(FirmwareVersion.string(version))
        }
        persist()
        record(nodeID, "Mise à jour terminée : version \(FirmwareVersion.string(version))", level: .success)
        let name = devices.first { $0.id == nodeID }?.info.name ?? "L'objet"
        notifier.post(title: "Mise à jour terminée", body: "\(name) est en version \(FirmwareVersion.string(version)).")
        leaveQueue(nodeID)
        // Libellé exact de la version, dès que l'objet est de nouveau joignable après son redémarrage.
        try? await Task.sleep(for: .seconds(15))
        if let info = try? await readBasicInfo(nodeID: nodeID) {
            update(nodeID) {
                $0.info = info
                $0.status = .updated(info.softwareVersionString ?? FirmwareVersion.string(version))
            }
            persist()
        }
    }

    private func fail(_ nodeID: UInt64, _ message: String) {
        stopTracking(nodeID)
        update(nodeID) { $0.status = .error(message) }
        record(nodeID, message, level: .error)
        let name = devices.first { $0.id == nodeID }?.info.name ?? "Objet"
        notifier.post(title: "Échec de la mise à jour", body: "\(name) : \(message)")
        leaveQueue(nodeID)
    }

    /// Fin de mise à jour (réussie ou non) : on libère tout ce qui la concerne.
    private func stopTracking(_ nodeID: UInt64) {
        announceTasks.removeValue(forKey: nodeID)?.cancel()
        announcing[nodeID] = nil
        superviseTasks.removeValue(forKey: nodeID)?.cancel()
        otaProvider.cancel(nodeID: nodeID)
        pendingStore.remove(nodeID: nodeID)
        watchdogs[nodeID] = nil
        targets[nodeID] = nil
        restarts[nodeID] = nil
        progressMilestone[nodeID] = nil
        transferStats[nodeID] = nil
        interruptions[nodeID] = nil
        reached[nodeID] = nil
    }

    private func readSoftwareVersion(nodeID: UInt64) async -> Int? {
        guard let controller else { return nil }
        let device = MTRBaseDevice(nodeID: NSNumber(value: nodeID), controller: controller)
        guard let basic = MTRBaseClusterBasicInformation(device: device, endpointID: 0, queue: queue) else { return nil }
        return try? await basic.readAttributeSoftwareVersion().intValue
    }

    /// État du cluster OTA Requestor : 1 Idle, 2 Querying, 3 DelayedOnQuery, 4 Downloading,
    /// 5 Applying, 6 DelayedOnApply, 7 RollingBack, 8 DelayedOnUserConsent.
    private func readOTAState(nodeID: UInt64) async -> (state: Int, progress: Int?)? {
        guard let controller else { return nil }
        let device = MTRBaseDevice(nodeID: NSNumber(value: nodeID), controller: controller)
        guard let requestor = MTRBaseClusterOTASoftwareUpdateRequestor(device: device, endpointID: 0, queue: queue),
              let state = try? await requestor.readAttributeUpdateState() else { return nil }
        // Attribut « nullable » : la variante async de Swift plante si l'objet renvoie null,
        // on passe donc par le gestionnaire de complétion.
        let progress: NSNumber? = await withCheckedContinuation { cont in
            requestor.readAttributeUpdateStateProgress { value, _ in cont.resume(returning: value) }
        }
        return (state.intValue, progress?.intValue)
    }

    static func otaStateName(_ s: Int) -> String {
        ["inconnu", "inactif", "recherche", "recherche différée", "téléchargement",
         "installation", "installation différée", "retour arrière", "attente d'accord"][safe: s] ?? "\(s)"
    }

    private func handleOTA(_ event: OTAProvider.Event) {
        switch event {
        case .queried(let n, let deviceVersion, let offered, let reason):
            if offered {
                watchdogs[n]?.activity(at: Date(), phase: .waiting)
                record(n, "L'objet (version \(FirmwareVersion.string(deviceVersion))) demande le firmware")
            } else if let target = targets[n], deviceVersion >= target.softwareVersion {
                Task { await finishSuccess(n, version: deviceVersion) }
            } else if targets[n] != nil {
                fail(n, "L'objet a demandé le firmware mais il n'a pas pu lui être proposé : \(reason ?? "raison inconnue").")
            } else {
                record(n, "L'objet cherche une mise à jour, aucune n'est préparée")
            }
        case .transferStarted(let n, let offset):
            watchdogs[n]?.activity(at: Date(), phase: .transferring)
            restarts[n] = 0
            let resumedFraction: Double = {
                if case .transferring(let p) = devices.first(where: { $0.id == n })?.status { return p.fraction }
                return 0
            }()
            update(n) { $0.status = .transferring(TransferProgress(fraction: offset > 0 ? resumedFraction : 0)) }
            record(n, offset > 0 ? "Transfert repris à \(offset / 1024) Ko" : "Transfert commencé")
        case .progress(let n, let bytesDone, let fileSize):
            let now = Date()
            watchdogs[n]?.activity(at: now, phase: .transferring)
            var stats = transferStats[n] ?? TransferStats(fileSize: fileSize)
            stats.record(bytesDone: bytesDone, at: now)
            transferStats[n] = stats
            reached[n] = (bytesDone, fileSize)
            let progress = stats.progress(at: now)
            if case .transferring(let old) = devices.first(where: { $0.id == n })?.status, old.paused {
                record(n, "Transfert repris")
            }
            update(n) { $0.status = .transferring(progress) }
            let quarter = Int(progress.fraction * 4)
            if quarter > (progressMilestone[n] ?? 0), quarter < 4 {
                progressMilestone[n] = quarter
                interruptions[n] = 0   // le transfert avance : les coupures précédentes sont oubliées
                record(n, "Transfert : \(quarter * 25) %")
            }
        case .transferFinished(let n, let error):
            if let error {
                guard targets[n] != nil else { return }
                let count = (interruptions[n] ?? 0) + 1
                interruptions[n] = count
                guard count <= Self.maxInterruptions else {
                    fail(n, "Le transfert est coupé à chaque essai (\(error.localizedDescription)). "
                         + "Rapprochez l'objet du routeur Thread (hub Aqara, HomePod…) ou changez sa pile, puis réessayez.")
                    return
                }
                // Pause croissante (5 s, 10 s, 20 s… 2 min) : l'objet a besoin de temps pour
                // abandonner la session précédente, et on évite de le harceler.
                let delay = min(5 * (1 << (count - 1)), 120)
                record(n, "Transfert interrompu\(reachedText(n)) (\(error.localizedDescription)) : nouvel essai dans \(delay) s "
                       + "(\(count)/\(Self.maxInterruptions))", level: .warning)
                watchdogs[n]?.activity(at: Date(), phase: .waiting)
                announceUntilReachable(nodeID: n, after: .seconds(delay))
            } else {
                watchdogs[n]?.activity(at: Date(), phase: .installing)
                update(n) { $0.status = .applying }
                record(n, "Fichier reçu en entier, l'objet le vérifie")
            }
        case .applyRequested(let n):
            watchdogs[n]?.activity(at: Date(), phase: .installing)
            update(n) { $0.status = .applying }
            record(n, "L'objet installe le firmware et va redémarrer")
        case .applied(let n, let version):
            Task { await finishSuccess(n, version: version) }
        }
    }

    // MARK: - Journal

    private func record(_ nodeID: UInt64?, _ message: String, level: LogEntry.Level = .info) {
        let name = nodeID.flatMap { id in devices.first { $0.id == id }?.info.name }
        let entry = LogEntry(device: name, message: message, level: level)
        log.append(entry)
        if log.count > 1000 { log.removeFirst(log.count - 1000) }
        journal.append(entry.fileLine)
        switch level {
        case .error: Self.logger.error("\(entry.fileLine, privacy: .public)")
        case .warning: Self.logger.warning("\(entry.fileLine, privacy: .public)")
        default: Self.logger.info("\(entry.fileLine, privacy: .public)")
        }
    }

    static let logger = Logger(subsystem: "local.threadupdater", category: "OTA")

    // MARK: - Utilitaires

    private func update(_ nodeID: UInt64, _ change: (inout DeviceRow) -> Void) {
        guard let i = devices.firstIndex(where: { $0.id == nodeID }) else { return }
        change(&devices[i])
        updateDockBadge()
    }

    /// Nombre de mises à jour disponibles (ou en file) sur l'icône du Dock.
    private func updateDockBadge() {
        let n = devices.filter { $0.status.pendingRelease != nil }.count
        let label = n > 0 ? "\(n)" : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    private func persist() {
        DeviceFile.save(devices.map(\.info))
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Reçoit les événements de mise en service du framework Matter.
final class ControllerDelegate: NSObject, MTRDeviceControllerDelegate, MTRDeviceAttestationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingNodeID: UInt64?

    @MainActor
    func commission(controller: MTRDeviceController, payload: MTRSetupPayload, nodeID: UInt64) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            continuation = cont
            pendingNodeID = nodeID
            do {
                try controller.setupCommissioningSession(with: payload, newNodeID: NSNumber(value: nodeID))
            } catch {
                finish(error)
            }
        }
    }

    private func finish(_ error: Error?) {
        guard let c = continuation else { return }
        continuation = nil
        pendingNodeID = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    func controller(_ controller: MTRDeviceController, commissioningSessionEstablishmentDone error: Error?) {
        if let error { finish(error); return }
        guard let nodeID = pendingNodeID else { return }
        let params = MTRCommissioningParameters()
        params.deviceAttestationDelegate = self
        params.failSafeTimeout = 120
        do {
            try controller.commissionNode(withID: NSNumber(value: nodeID), commissioningParams: params)
        } catch {
            finish(error)
        }
    }

    func controller(_ controller: MTRDeviceController, commissioningComplete error: Error?, nodeID: NSNumber?) {
        finish(error)
    }

    /// Nous n'embarquons pas les certificats racine des fabricants : l'objet est déjà
    /// approuvé par Apple Maison, on poursuit donc la mise en service.
    func deviceAttestationFailed(for controller: MTRDeviceController, opaqueDeviceHandle: UnsafeMutableRawPointer, error: Error) {
        do {
            try controller.continueCommissioningDevice(opaqueDeviceHandle, ignoreAttestationFailure: true)
        } catch {
            finish(error)
        }
    }
}
