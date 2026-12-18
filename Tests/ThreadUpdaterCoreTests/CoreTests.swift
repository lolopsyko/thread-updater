import Foundation
import Testing
@testable import ThreadUpdaterCore

// En-tête réel du firmware BILRESA 1.9.15 (4476_32769_17367055.ota, 852 838 octets).
private let bilresaHeaderHex =
    "1ef1ee1b66030d0000000000510000001525007c112501018026020f0009012c0306312e392e3135260405030d00"
    + "26050500080126060e000901240801300920dce9099ec7e906c498071237b8cfb81a9ee27aebf2caa282636957e1"
    + "6085c48318"

private func hexData(_ hex: String) -> Data {
    var data = Data()
    var i = hex.startIndex
    while i < hex.endIndex {
        let j = hex.index(i, offsetBy: 2)
        data.append(UInt8(hex[i..<j], radix: 16)!)
        i = j
    }
    return data
}

private let bilresa = (vid: 4476, pid: 32769, current: 17_301_509, target: 17_367_055, size: 852_838)

// MARK: - En-tête OTA

@Suite("En-tête d'image OTA")
struct OTAImageHeaderTests {
    @Test("Lit l'en-tête réel du firmware BILRESA")
    func parsesRealHeader() throws {
        let h = try OTAImageHeader(parsing: hexData(bilresaHeaderHex))
        #expect(h.totalSize == UInt64(bilresa.size))
        #expect(h.vendorID == bilresa.vid)
        #expect(h.productID == bilresa.pid)
        #expect(h.softwareVersion == bilresa.target)
        #expect(h.softwareVersionString == "1.9.15")
        #expect(h.payloadSize == 852_741)
        #expect(h.minApplicableVersion == 17_301_509)
        #expect(h.maxApplicableVersion == 17_367_054)
    }

    @Test("Accepte l'image pour le bon objet et la bonne version")
    func matchesDevice() throws {
        let h = try OTAImageHeader(parsing: hexData(bilresaHeaderHex))
        #expect(h.mismatch(vendorID: bilresa.vid, productID: bilresa.pid,
                           currentVersion: bilresa.current, fileSize: bilresa.size) == nil)
    }

    @Test("Refuse une image d'un autre produit, déjà installée, hors plage ou tronquée")
    func rejectsMismatches() throws {
        let h = try OTAImageHeader(parsing: hexData(bilresaHeaderHex))
        #expect(h.mismatch(vendorID: bilresa.vid, productID: 1, currentVersion: bilresa.current, fileSize: bilresa.size) != nil)
        #expect(h.mismatch(vendorID: bilresa.vid, productID: bilresa.pid, currentVersion: bilresa.target, fileSize: bilresa.size) != nil)
        #expect(h.mismatch(vendorID: bilresa.vid, productID: bilresa.pid, currentVersion: 17_000_000, fileSize: bilresa.size) != nil)
        #expect(h.mismatch(vendorID: bilresa.vid, productID: bilresa.pid, currentVersion: bilresa.current, fileSize: 1000) != nil)
    }

    @Test("Rejette un fichier qui n'est pas une image OTA")
    func rejectsGarbage() {
        #expect(throws: OTAImageHeader.ParseError.badMagic) {
            try OTAImageHeader(parsing: Data(repeating: 0xAB, count: 64))
        }
        #expect(throws: OTAImageHeader.ParseError.tooShort) {
            try OTAImageHeader(parsing: Data([0x1E, 0xF1]))
        }
    }
}

// MARK: - Transfert BDX

@Suite("Calculs BDX")
struct BDXMathTests {
    @Test("Le nom de fichier est extrait de l'URI complète envoyée par les objets IKEA",
          arguments: [
              "bdx://0000000001C00001/4476_32769_17367055.ota",
              "4476_32769_17367055.ota",
          ])
    func designator(_ designator: String) {
        #expect(BDXMath.fileName(fromDesignator: designator) == "4476_32769_17367055.ota")
    }

    @Test("Position des blocs, avec et sans reprise")
    func offsets() {
        #expect(BDXMath.offset(startOffset: 0, blockSize: 1024, blockIndex: 0, bytesToSkip: 0) == 0)
        #expect(BDXMath.offset(startOffset: 0, blockSize: 1024, blockIndex: 3, bytesToSkip: 0) == 3072)
        #expect(BDXMath.offset(startOffset: 0, blockSize: 1024, blockIndex: 3, bytesToSkip: 10) == 3082)
        // Reprise à 400 Ko : les numéros de bloc repartent de 0.
        #expect(BDXMath.offset(startOffset: 409_600, blockSize: 1024, blockIndex: 0, bytesToSkip: 0) == 409_600)
        #expect(BDXMath.offset(startOffset: 409_600, blockSize: 1024, blockIndex: 2, bytesToSkip: 0) == 411_648)
    }

    @Test("Dernier bloc et progression")
    func endOfFile() {
        let size = bilresa.size
        let lastOffset = UInt64(size / 1024 * 1024)
        #expect(!BDXMath.isLastBlock(offset: 0, length: 1024, fileSize: size))
        #expect(BDXMath.isLastBlock(offset: lastOffset, length: size % 1024, fileSize: size))
        #expect(BDXMath.fraction(offset: 0, length: 0, fileSize: 0) == 0)
        #expect(BDXMath.fraction(offset: lastOffset, length: size % 1024, fileSize: size) == 1)
        #expect(abs(BDXMath.fraction(offset: 409_600, length: 1024, fileSize: size) - 0.4815) < 0.001)
    }
}

// MARK: - Versions et registre DCL

@Suite("Versions et registre DCL")
struct FirmwareTests {
    @Test("Format de version IKEA", arguments: [
        (17_301_509, "1.8.5"),
        (17_367_055, "1.9.15"),
        (0x0102_0003, "1.2.3"),
    ])
    func versionString(_ v: Int, _ expected: String) {
        #expect(FirmwareVersion.string(v) == expected)
    }

    @Test("Candidats triés du plus récent au plus ancien")
    func candidates() {
        #expect(FirmwareVersion.candidates([3, 10, 1, 7], newerThan: 3) == [10, 7])
        #expect(FirmwareVersion.candidates([1, 2], newerThan: 5).isEmpty)
    }

    private func model(version: Int = 17_367_055, valid: Bool = true, url: String = "https://ota.example/f.ota",
                       min: Int = 17_301_509, max: Int = 17_367_054) -> DCLModelVersion {
        DCLModelVersion(vid: 4476, pid: 32769, softwareVersion: version, softwareVersionString: "1.9.15",
                        softwareVersionValid: valid, otaUrl: url, otaFileSize: "852838",
                        otaChecksum: "abc", otaChecksumType: 1,
                        minApplicableSoftwareVersion: min, maxApplicableSoftwareVersion: max,
                        releaseNotesUrl: "")
    }

    @Test("Firmware applicable depuis la version actuelle")
    func applicable() throws {
        let r = try #require(model().release(applicableFrom: 17_301_509))
        #expect(r.softwareVersion == 17_367_055)
        #expect(r.otaFileSize == 852_838)
        #expect(r.releaseNotesURL == nil)
        #expect(r.cacheFileName == "4476_32769_17367055.ota")
    }

    @Test("Firmware ignoré : invalide, sans URL, hors plage ou pas plus récent")
    func notApplicable() {
        #expect(model(valid: false).release(applicableFrom: 17_301_509) == nil)
        #expect(model(url: "").release(applicableFrom: 17_301_509) == nil)
        #expect(model(min: 17_301_510).release(applicableFrom: 17_301_509) == nil)
        #expect(model(max: 17_301_508).release(applicableFrom: 17_301_509) == nil)
        #expect(model(version: 17_301_509, max: 17_400_000).release(applicableFrom: 17_301_509) == nil)
    }
}

// MARK: - Suivi des mises à jour

@Suite("Mises à jour en cours")
struct PendingUpdateStoreTests {
    private func release() -> FirmwareRelease {
        FirmwareRelease(vendorID: 4476, productID: 32769, softwareVersion: 17_367_055,
                        softwareVersionString: "1.9.15", otaURL: URL(string: "https://ota.example/f.ota")!,
                        otaFileSize: 852_838, otaChecksum: "abc", otaChecksumType: 1, releaseNotesURL: nil)
    }

    @Test("Enregistre, remplace et retire les mises à jour en cours")
    func roundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pending-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = PendingUpdateStore(url: url)
        #expect(store.load().isEmpty)

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        store.upsert(PendingUpdate(nodeID: 100, release: release(), startedAt: start))
        store.upsert(PendingUpdate(nodeID: 101, release: release(), startedAt: start))
        store.upsert(PendingUpdate(nodeID: 100, release: release(), startedAt: start.addingTimeInterval(60)))
        let all = store.load().sorted { $0.nodeID < $1.nodeID }
        #expect(all.map(\.nodeID) == [100, 101])
        #expect(all[0].startedAt == start.addingTimeInterval(60))
        #expect(all[0].release == release())

        store.remove(nodeID: 100)
        store.remove(nodeID: 101)
        #expect(store.load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}

@Suite("Chien de garde des mises à jour")
struct UpdateWatchdogTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    @Test("Laisse l'objet tranquille tant qu'il transfère")
    func activeTransfer() {
        var dog = UpdateWatchdog(startedAt: t0)
        dog.activity(at: at(10), phase: .transferring)
        for s in stride(from: 20.0, through: 1800, by: 20) {
            dog.activity(at: at(s))
            #expect(dog.decide(at: at(s + 10)) == .wait)
        }
    }

    @Test("Relance un transfert figé ou un objet qui ne vient pas")
    func stalls() {
        var dog = UpdateWatchdog(startedAt: t0)
        dog.activity(at: at(0), phase: .transferring)
        #expect(dog.decide(at: at(4 * 60)) == .wait)
        #expect(dog.decide(at: at(5 * 60 + 1)) == .restartTransfer)

        var waiting = UpdateWatchdog(startedAt: t0)
        waiting.activity(at: at(0), phase: .waiting)
        #expect(waiting.decide(at: at(10 * 60)) == .wait)
        #expect(waiting.decide(at: at(12 * 60 + 1)) == .restartTransfer)
    }

    @Test("Pendant l'installation : attend, puis interroge au plus une fois par minute")
    func installProbes() {
        var dog = UpdateWatchdog(startedAt: t0)
        dog.activity(at: at(0), phase: .installing)
        #expect(dog.decide(at: at(60)) == .wait)
        #expect(dog.decide(at: at(121)) == .probe)
        dog.probed(at: at(121))
        #expect(dog.decide(at: at(150)) == .wait)
        #expect(dog.decide(at: at(182)) == .probe)
    }

    @Test("Abandonne si l'installation ne vient jamais ou si tout dure trop longtemps")
    func timeouts() {
        var dog = UpdateWatchdog(startedAt: t0)
        dog.activity(at: at(0), phase: .installing)
        if case .timeout = dog.decide(at: at(30 * 60 + 1)) {} else { Issue.record("délai d'installation non détecté") }

        var long = UpdateWatchdog(startedAt: t0)
        long.activity(at: at(3 * 3600), phase: .transferring)
        if case .timeout = long.decide(at: at(3 * 3600 + 1)) {} else { Issue.record("délai total non détecté") }
    }
}

@Suite("Journal")
struct LogEntryTests {
    @Test("Ligne de fichier avec objet et niveau")
    func fileLine() {
        let e = LogEntry(date: Date(timeIntervalSince1970: 0), device: "BILRESA", message: "Transfert : 50 %", level: .warning)
        #expect(e.fileLine.hasSuffix("[WARNING] BILRESA — Transfert : 50 %"))
        let i = LogEntry(device: nil, message: "Contrôleur démarré")
        #expect(i.fileLine.hasSuffix(" Contrôleur démarré"))
    }
}

// MARK: - Confort : progression, file d'attente, vérification quotidienne

@Suite("Débit et temps restant")
struct TransferStatsTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Estime le débit et le temps restant à 1 Ko par seconde")
    func steadyRate() throws {
        var stats = TransferStats(fileSize: 100 * 1024)
        for s in 0...20 { stats.record(bytesDone: UInt64(s * 1024), at: t0.addingTimeInterval(Double(s))) }
        let p = stats.progress(at: t0.addingTimeInterval(20))
        #expect(abs(p.fraction - 0.2) < 0.001)
        let rate = try #require(p.bytesPerSecond)
        #expect(abs(rate - 1024) < 1)
        #expect(abs(try #require(p.remaining) - 80) < 0.5)
        #expect(!p.paused)
    }

    @Test("Pas d'estimation avant assez de mesures")
    func tooEarly() {
        var stats = TransferStats(fileSize: 10_000)
        stats.record(bytesDone: 1024, at: t0)
        stats.record(bytesDone: 2048, at: t0.addingTimeInterval(1))
        let p = stats.progress(at: t0.addingTimeInterval(1))
        #expect(p.bytesPerSecond == nil && p.remaining == nil)
    }

    @Test("Signale une pause quand les blocs n'arrivent plus")
    func pause() {
        var stats = TransferStats(fileSize: 10_000, pauseAfter: 30)
        stats.record(bytesDone: 1024, at: t0)
        #expect(!stats.progress(at: t0.addingTimeInterval(29)).paused)
        #expect(stats.progress(at: t0.addingTimeInterval(31)).paused)
    }

    @Test("Le débit suit la fenêtre glissante, pas la moyenne depuis le début")
    func slidingWindow() throws {
        var stats = TransferStats(fileSize: 1_000_000, window: 30)
        // 60 s à 2 Ko/s, puis 60 s à 500 o/s.
        var bytes: UInt64 = 0
        for s in 0..<60 { bytes += 2048; stats.record(bytesDone: bytes, at: t0.addingTimeInterval(Double(s))) }
        for s in 60..<120 { bytes += 500; stats.record(bytesDone: bytes, at: t0.addingTimeInterval(Double(s))) }
        let rate = try #require(stats.progress(at: t0.addingTimeInterval(119)).bytesPerSecond)
        #expect(abs(rate - 500) < 60)
    }

    @Test("Formats affichés", arguments: [
        (12.0, "12 s"), (0.2, "1 s"), (90.0, "2 min"), (3600.0, "1 h 00"), (5000.0, "1 h 23"),
    ])
    func durations(_ s: TimeInterval, _ expected: String) {
        #expect(TransferProgress.formatDuration(s) == expected)
    }

    @Test("Format du débit")
    func rates() {
        #expect(TransferProgress.formatRate(1229) == "1,2 Ko/s")
        #expect(TransferProgress.formatRate(20 * 1024) == "20 Ko/s")
    }
}

@Suite("File « Tout mettre à jour »")
struct UpdateQueueTests {
    @Test("Un objet à la fois, dans l'ordre, sans doublon")
    func oneAtATime() {
        var q = UpdateQueue()
        q.enqueue([1, 2, 3, 2])
        #expect(q.next() == 1)
        #expect(q.next() == nil)          // 1 est en cours
        q.enqueue([1])                    // déjà en cours : ignoré
        #expect(q.waiting == [2, 3])
        q.finished(1)
        #expect(q.next() == 2)
        q.finished(3)                     // retiré de la file avant son tour
        q.finished(2)
        #expect(q.next() == nil)
        #expect(q.isEmpty)
    }

    @Test("Annuler la file laisse l'objet en cours")
    func cancelWaiting() {
        var q = UpdateQueue()
        q.enqueue([1, 2, 3])
        _ = q.next()
        #expect(q.cancelWaiting() == [2, 3])
        #expect(q.current == 1 && q.waiting.isEmpty)
    }
}

@Suite("Vérification quotidienne")
struct DailyCheckTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Due au premier lancement puis toutes les 24 h")
    func due() {
        #expect(DailyCheck.isDue(lastCheck: nil, now: now))
        #expect(!DailyCheck.isDue(lastCheck: now.addingTimeInterval(-23 * 3600), now: now))
        #expect(DailyCheck.isDue(lastCheck: now.addingTimeInterval(-24 * 3600), now: now))
    }

    @Test("Ne signale chaque mise à jour qu'une fois")
    func notifyOnce() {
        #expect(DailyCheck.newlyAvailable(["a", "b"], alreadyNotified: ["a"]) == ["b"])
        #expect(DailyCheck.newlyAvailable(["a"], alreadyNotified: ["a"]).isEmpty)
    }
}
