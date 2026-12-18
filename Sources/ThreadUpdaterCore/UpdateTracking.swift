import Foundation

/// Une mise à jour lancée et pas encore terminée : enregistrée sur disque pour
/// pouvoir la reprendre si l'app est quittée ou plante en cours de route.
public struct PendingUpdate: Codable, Equatable, Sendable {
    public var nodeID: UInt64
    public var release: FirmwareRelease
    public var startedAt: Date

    public init(nodeID: UInt64, release: FirmwareRelease, startedAt: Date) {
        self.nodeID = nodeID
        self.release = release
        self.startedAt = startedAt
    }
}

public struct PendingUpdateStore: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() -> [PendingUpdate] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([PendingUpdate].self, from: data)) ?? []
    }

    public func save(_ updates: [PendingUpdate]) {
        if updates.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(updates) { try? data.write(to: url, options: .atomic) }
    }

    public func upsert(_ update: PendingUpdate) {
        var all = load().filter { $0.nodeID != update.nodeID }
        all.append(update)
        save(all)
    }

    public func remove(nodeID: UInt64) {
        save(load().filter { $0.nodeID != nodeID })
    }
}

/// Décide, pendant une mise à jour, s'il faut attendre, interroger l'objet ou abandonner.
///
/// Plutôt qu'un délai fixe par type d'objet, on mesure l'activité : tant que l'objet
/// demande des blocs ou envoie des messages OTA, on le laisse tranquille. Une ampoule
/// termine en quelques minutes, un bouton sur pile en 30 min ou plus : les deux passent.
public struct UpdateWatchdog: Sendable {
    public enum Phase: Sendable, Equatable {
        /// Annonce faite : on attend que l'objet vienne chercher le firmware.
        case waiting
        /// Transfert BDX en cours.
        case transferring
        /// Fichier reçu : l'objet le vérifie, demande l'installation puis redémarre.
        case installing
    }

    public enum Decision: Equatable, Sendable {
        case wait
        /// Interroger l'objet (version, état OTA) : silence prolongé pendant l'installation.
        case probe
        /// Transfert figé : relancer l'annonce pour que l'objet reprenne.
        case restartTransfer
        case timeout(String)
    }

    public struct Limits: Sendable {
        public var transferStall: TimeInterval = 5 * 60
        /// Après l'annonce, l'objet attend un délai aléatoire avant de demander le firmware
        /// (jusqu'à 60 s en « urgent », 600 s sinon) : on ne réannonce pas trop tôt,
        /// sous peine de relancer ce délai.
        public var requestWait: TimeInterval = 12 * 60
        public var installQuietBeforeProbe: TimeInterval = 2 * 60
        public var probeInterval: TimeInterval = 60
        public var installStall: TimeInterval = 30 * 60
        public var total: TimeInterval = 3 * 3600
        public init() {}
    }

    public let startedAt: Date
    public private(set) var phase: Phase = .waiting
    public private(set) var lastActivity: Date
    public private(set) var lastProbe: Date?
    public var limits: Limits

    public init(startedAt: Date, limits: Limits = Limits()) {
        self.startedAt = startedAt
        self.lastActivity = startedAt
        self.limits = limits
    }

    /// Un message de l'objet (bloc demandé, demande d'installation…) : il est vivant.
    public mutating func activity(at date: Date, phase: Phase? = nil) {
        lastActivity = date
        if let phase { self.phase = phase }
        lastProbe = nil
    }

    public mutating func probed(at date: Date) {
        lastProbe = date
    }

    public func decide(at now: Date) -> Decision {
        if now.timeIntervalSince(startedAt) > limits.total {
            return .timeout("Délai dépassé : la mise à jour dure depuis plus de \(Int(limits.total / 3600)) h.")
        }
        let quiet = now.timeIntervalSince(lastActivity)
        switch phase {
        case .waiting:
            // Objet annoncé mais muet : on réannonce pour qu'il vienne.
            return quiet > limits.requestWait ? .restartTransfer : .wait
        case .transferring:
            // Transfert figé : on réannonce pour qu'il reprenne.
            return quiet > limits.transferStall ? .restartTransfer : .wait
        case .installing:
            if quiet > limits.installStall {
                return .timeout("L'objet a reçu le firmware mais ne l'a pas installé.")
            }
            guard quiet > limits.installQuietBeforeProbe else { return .wait }
            if let lastProbe, now.timeIntervalSince(lastProbe) < limits.probeInterval { return .wait }
            return .probe
        }
    }
}

/// Une ligne du journal affiché dans l'app.
public struct LogEntry: Identifiable, Equatable, Sendable {
    public enum Level: String, Sendable { case info, success, warning, error }

    public let id: UUID
    public let date: Date
    public let device: String?
    public let message: String
    public let level: Level

    public init(date: Date = Date(), device: String?, message: String, level: Level = .info) {
        self.id = UUID()
        self.date = date
        self.device = device
        self.message = message
        self.level = level
    }

    /// Ligne pour le fichier journal.
    public var fileLine: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        let tag = level == .info ? "" : "[\(level.rawValue.uppercased())] "
        return "\(f.string(from: date)) \(tag)\(device.map { "\($0) — " } ?? "")\(message)"
    }
}
