import Foundation

/// Progression d'un transfert, telle qu'affichée.
public struct TransferProgress: Equatable, Sendable {
    public var fraction: Double
    /// Octets par seconde, une fois assez de mesures.
    public var bytesPerSecond: Double?
    /// Temps restant estimé, en secondes.
    public var remaining: TimeInterval?
    /// L'objet ne demande plus de blocs depuis un moment (endormi, hors de portée…).
    public var paused: Bool

    public init(fraction: Double, bytesPerSecond: Double? = nil, remaining: TimeInterval? = nil, paused: Bool = false) {
        self.fraction = fraction
        self.bytesPerSecond = bytesPerSecond
        self.remaining = remaining
        self.paused = paused
    }

    /// « 12 min », « 45 s »… pour l'interface.
    public static func formatDuration(_ s: TimeInterval) -> String {
        if s < 60 { return "\(max(1, Int(s.rounded()))) s" }
        let min = Int((s / 60).rounded())
        if min < 60 { return "\(min) min" }
        return "\(min / 60) h \(String(format: "%02d", min % 60))"
    }

    /// « 1,2 Ko/s » pour l'interface.
    public static func formatRate(_ bps: Double) -> String {
        let ko = bps / 1024
        return ko < 10 ? String(format: "%.1f Ko/s", ko).replacingOccurrences(of: ".", with: ",")
                       : "\(Int(ko.rounded())) Ko/s"
    }
}

/// Mesure le débit sur une fenêtre glissante (les objets Thread alternent rafales et pauses),
/// pour estimer le temps restant.
public struct TransferStats: Sendable {
    public let fileSize: Int
    public var window: TimeInterval
    public var pauseAfter: TimeInterval
    private var samples: [(date: Date, bytes: UInt64)] = []

    public init(fileSize: Int, window: TimeInterval = 30, pauseAfter: TimeInterval = 30) {
        self.fileSize = fileSize
        self.window = window
        self.pauseAfter = pauseAfter
    }

    /// Un bloc servi : `bytesDone` est la position atteinte dans le fichier.
    public mutating func record(bytesDone: UInt64, at date: Date) {
        // Reprise en arrière (nouvelle session) : on repart de zéro.
        if let last = samples.last, bytesDone < last.bytes { samples.removeAll() }
        samples.append((date, bytesDone))
        let cutoff = date.addingTimeInterval(-window)
        if let firstKept = samples.firstIndex(where: { $0.date >= cutoff }), firstKept > 1 {
            samples.removeFirst(firstKept - 1)
        }
    }

    public func progress(at now: Date) -> TransferProgress {
        guard let last = samples.last else { return TransferProgress(fraction: 0) }
        let fraction = fileSize > 0 ? min(1, Double(last.bytes) / Double(fileSize)) : 0
        let paused = now.timeIntervalSince(last.date) > pauseAfter
        guard let first = samples.first, samples.count >= 3 else {
            return TransferProgress(fraction: fraction, paused: paused)
        }
        let dt = last.date.timeIntervalSince(first.date)
        guard dt >= 5, last.bytes > first.bytes else { return TransferProgress(fraction: fraction, paused: paused) }
        let rate = Double(last.bytes - first.bytes) / dt
        let left = Double(max(0, Int64(fileSize) - Int64(last.bytes)))
        return TransferProgress(fraction: fraction, bytesPerSecond: rate, remaining: left / rate, paused: paused)
    }
}

/// File d'attente « Tout mettre à jour » : un objet à la fois (le framework Matter ne sert
/// qu'un transfert BDX à la fois, et les objets Thread se partagent la bande passante).
public struct UpdateQueue: Equatable, Sendable {
    public private(set) var waiting: [UInt64] = []
    public private(set) var current: UInt64?

    public init() {}

    public var isEmpty: Bool { waiting.isEmpty && current == nil }

    public mutating func enqueue(_ ids: [UInt64]) {
        for id in ids where id != current && !waiting.contains(id) { waiting.append(id) }
    }

    /// Le prochain objet à mettre à jour, si aucun n'est en cours.
    public mutating func next() -> UInt64? {
        guard current == nil, !waiting.isEmpty else { return nil }
        current = waiting.removeFirst()
        return current
    }

    /// L'objet en cours a fini (réussite ou échec).
    public mutating func finished(_ id: UInt64) {
        if current == id { current = nil }
        waiting.removeAll { $0 == id }
    }

    public mutating func cancelWaiting() -> [UInt64] {
        defer { waiting.removeAll() }
        return waiting
    }
}

/// Vérification quotidienne : faut-il vérifier maintenant, et quelles nouveautés signaler ?
public enum DailyCheck {
    public static func isDue(lastCheck: Date?, now: Date, interval: TimeInterval = 24 * 3600) -> Bool {
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= interval
    }

    /// Clés « vid-pid-version » des mises à jour disponibles pas encore signalées.
    public static func newlyAvailable(_ available: [String], alreadyNotified: Set<String>) -> [String] {
        available.filter { !alreadyNotified.contains($0) }
    }
}
