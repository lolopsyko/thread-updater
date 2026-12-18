import Foundation
import ThreadUpdaterCore
import Matter

/// Fournisseur OTA Matter : sert le fichier firmware à l'objet via BDX
/// quand celui-ci le réclame après notre « AnnounceOTAProvider ».
final class OTAProvider: NSObject, MTROTAProviderDelegate {
    enum Event {
        /// L'objet demande s'il existe une mise à jour (QueryImage).
        case queried(nodeID: UInt64, deviceVersion: Int, offered: Bool, reason: String?)
        case transferStarted(nodeID: UInt64, offset: UInt64)
        /// Un bloc servi : `bytesDone` = position atteinte dans le fichier.
        case progress(nodeID: UInt64, bytesDone: UInt64, fileSize: Int)
        case transferFinished(nodeID: UInt64, error: Error?)
        /// L'objet a vérifié le fichier et demande l'autorisation de l'installer.
        case applyRequested(nodeID: UInt64)
        case applied(nodeID: UInt64, version: Int)
    }

    enum PrepareError: LocalizedError {
        case invalidImage(String)
        var errorDescription: String? {
            switch self {
            case .invalidImage(let why): return "Le firmware ne convient pas à cet objet : \(why)."
            }
        }
    }

    private struct Pending {
        let file: URL
        let size: Int
        let release: FirmwareRelease
        var handle: FileHandle?
        /// Décalage de départ demandé par l'objet (reprise d'un transfert interrompu).
        var startOffset: UInt64 = 0
    }

    private let lock = NSLock()
    private var pending: [UInt64: Pending] = [:]
    /// Appelé sur la file principale.
    var onEvent: ((Event) -> Void)?

    private func emit(_ e: Event) {
        DispatchQueue.main.async { self.onEvent?(e) }
    }

    /// Rend le fichier disponible pour l'objet, après avoir vérifié son en-tête OTA.
    func prepare(nodeID: UInt64, file: URL, release: FirmwareRelease, currentVersion: Int) throws {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        let handle = try FileHandle(forReadingFrom: file)
        let head = try handle.read(upToCount: 4096) ?? Data()
        try? handle.close()
        do {
            let header = try OTAImageHeader(parsing: head)
            if let why = header.mismatch(vendorID: release.vendorID, productID: release.productID,
                                         currentVersion: currentVersion, fileSize: size) {
                throw PrepareError.invalidImage(why)
            }
        } catch let e as OTAImageHeader.ParseError {
            throw PrepareError.invalidImage("en-tête OTA illisible (\(e))")
        }
        lock.lock(); defer { lock.unlock() }
        pending[nodeID] = Pending(file: file, size: size, release: release, handle: nil)
    }

    func isPrepared(nodeID: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pending[nodeID] != nil
    }

    func cancel(nodeID: UInt64) {
        lock.lock(); defer { lock.unlock() }
        try? pending[nodeID]?.handle?.close()
        pending[nodeID] = nil
    }

    // MARK: - Commandes du cluster OTA Provider

    func handleQueryImage(forNodeID nodeID: NSNumber, controller: MTRDeviceController,
                          params: MTROTASoftwareUpdateProviderClusterQueryImageParams,
                          completion: @escaping (MTROTASoftwareUpdateProviderClusterQueryImageResponseParams?, Error?) -> Void) {
        let node = nodeID.uint64Value
        let deviceVersion = params.softwareVersion.intValue
        lock.lock()
        let p = pending[node]
        lock.unlock()

        let response = MTROTASoftwareUpdateProviderClusterQueryImageResponseParams()
        let supportsBDX = params.protocolsSupported.contains { ($0 as? NSNumber)?.intValue == 0 } // 0 = BDX synchrone
        let refusal: String? = {
            guard let p else { return "aucune mise à jour préparée pour cet objet" }
            guard supportsBDX else { return "l'objet ne prend pas en charge le transfert BDX" }
            guard deviceVersion < p.release.softwareVersion else { return "l'objet a déjà la version \(deviceVersion)" }
            guard controller.controllerNodeID != nil else { return "contrôleur non prêt" }
            return nil
        }()
        guard refusal == nil, let p, let providerID = controller.controllerNodeID?.uint64Value else {
            response.status = NSNumber(value: MTROTASoftwareUpdateProviderStatus.notAvailable.rawValue)
            emit(.queried(nodeID: node, deviceVersion: deviceVersion, offered: false, reason: refusal))
            completion(response, nil)
            return
        }
        response.status = NSNumber(value: MTROTASoftwareUpdateProviderStatus.updateAvailable.rawValue)
        response.delayedActionTime = 0
        response.imageURI = String(format: "bdx://%016llX/%@", providerID, p.file.lastPathComponent)
        response.softwareVersion = NSNumber(value: p.release.softwareVersion)
        response.softwareVersionString = p.release.softwareVersionString
        var token = Data(count: 16)
        token.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        response.updateToken = token
        response.userConsentNeeded = false
        emit(.queried(nodeID: node, deviceVersion: deviceVersion, offered: true, reason: nil))
        completion(response, nil)
    }

    func handleApplyUpdateRequest(forNodeID nodeID: NSNumber, controller: MTRDeviceController,
                                  params: MTROTASoftwareUpdateProviderClusterApplyUpdateRequestParams,
                                  completion: @escaping (MTROTASoftwareUpdateProviderClusterApplyUpdateResponseParams?, Error?) -> Void) {
        let response = MTROTASoftwareUpdateProviderClusterApplyUpdateResponseParams()
        response.action = NSNumber(value: MTROTASoftwareUpdateProviderApplyUpdateAction.proceed.rawValue)
        response.delayedActionTime = 0
        emit(.applyRequested(nodeID: nodeID.uint64Value))
        completion(response, nil)
    }

    func handleNotifyUpdateApplied(forNodeID nodeID: NSNumber, controller: MTRDeviceController,
                                   params: MTROTASoftwareUpdateProviderClusterNotifyUpdateAppliedParams,
                                   completion: @escaping MTRStatusCompletion) {
        let node = nodeID.uint64Value
        cancel(nodeID: node)
        emit(.applied(nodeID: node, version: params.softwareVersion.intValue))
        completion(nil)
    }

    // MARK: - Transfert BDX

    func handleBDXTransferSessionBegin(forNodeID nodeID: NSNumber, controller: MTRDeviceController,
                                       fileDesignator: String, offset: NSNumber,
                                       completion: @escaping MTRStatusCompletion) {
        let node = nodeID.uint64Value
        let requested = BDXMath.fileName(fromDesignator: fileDesignator)
        lock.lock(); defer { lock.unlock() }
        guard var p = pending[node], p.file.lastPathComponent == requested,
              let handle = try? FileHandle(forReadingFrom: p.file) else {
            completion(NSError(domain: MTRErrorDomain, code: MTRError.Code.invalidState.rawValue))
            return
        }
        try? p.handle?.close()
        p.handle = handle
        p.startOffset = offset.uint64Value
        pending[node] = p
        emit(.transferStarted(nodeID: node, offset: p.startOffset))
        completion(nil)
    }

    func handleBDXQuery(forNodeID nodeID: NSNumber, controller: MTRDeviceController,
                        blockSize: NSNumber, blockIndex: NSNumber, bytesToSkip: NSNumber,
                        completion: @escaping (Data?, Bool) -> Void) {
        let node = nodeID.uint64Value
        lock.lock()
        let p = pending[node]
        lock.unlock()
        guard let p, let handle = p.handle else { completion(nil, false); return }

        let offset = BDXMath.offset(startOffset: p.startOffset, blockSize: blockSize.uint64Value,
                                    blockIndex: blockIndex.uint64Value, bytesToSkip: bytesToSkip.uint64Value)
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: blockSize.intValue) ?? Data()
            emit(.progress(nodeID: node, bytesDone: offset + UInt64(data.count), fileSize: p.size))
            completion(data, BDXMath.isLastBlock(offset: offset, length: data.count, fileSize: p.size))
        } catch {
            completion(nil, false)
        }
    }

    func handleBDXTransferSessionEnd(forNodeID nodeID: NSNumber, controller: MTRDeviceController,
                                     metrics: MTRMetrics, error: Error?) {
        let node = nodeID.uint64Value
        lock.lock()
        try? pending[node]?.handle?.close()
        pending[node]?.handle = nil
        lock.unlock()
        emit(.transferFinished(nodeID: node, error: error))
    }
}
