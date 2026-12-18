import Foundation
import Matter
import Security

/// Dossier de l'app : ~/Library/Application Support/ThreadUpdater
enum AppPaths {
    static let root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("ThreadUpdater", isDirectory: true)
        // L'app s'appelait « IKEA Connect » : on reprend son dossier (clés du fabric Matter, objets…).
        let old = base.appendingPathComponent("IkeaConnect", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path), fm.fileExists(atPath: old.path) {
            try? fm.moveItem(at: old, to: dir)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static let matterStorage = root.appendingPathComponent("matter-storage.plist")
    static let devices = root.appendingPathComponent("devices.json")
    static let pendingUpdates = root.appendingPathComponent("pending-updates.json")
    static let journal = root.appendingPathComponent("journal.log")
    static let firmware: URL = {
        let dir = root.appendingPathComponent("firmware", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}

/// Stockage clé/valeur persistant demandé par le framework Matter (fabric, sessions…).
final class FileStorage: NSObject, MTRStorage {
    private let url: URL
    private let lock = NSLock()
    private var values: [String: Data]

    init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url),
           let dict = try? PropertyListDecoder().decode([String: Data].self, from: data) {
            values = dict
        } else {
            values = [:]
        }
    }

    private func flush() {
        if let data = try? PropertyListEncoder().encode(values) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func storageData(forKey key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    func setStorageData(_ value: Data, forKey key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
        flush()
        return true
    }

    func removeStorageData(forKey key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        values[key] = nil
        flush()
        return true
    }
}

/// Paire de clés P-256 utilisée comme autorité (CA) de notre fabric Matter.
final class P256Keypair: NSObject, MTRKeypair {
    private let privateKey: SecKey
    private let publicKeyRef: SecKey

    init(privateKey: SecKey) {
        self.privateKey = privateKey
        self.publicKeyRef = SecKeyCopyPublicKey(privateKey)!
    }

    /// Charge la clé depuis le stockage, ou en génère une nouvelle.
    static func loadOrCreate(storage: FileStorage, key: String) throws -> P256Keypair {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        if let raw = storage.storageData(forKey: key),
           let k = SecKeyCreateWithData(raw as CFData, attrs as CFDictionary, &error) {
            return P256Keypair(privateKey: k)
        }
        guard let k = SecKeyCreateRandomKey(attrs as CFDictionary, &error),
              let raw = SecKeyCopyExternalRepresentation(k, &error) as Data? else {
            throw error!.takeRetainedValue() as Error
        }
        _ = storage.setStorageData(raw, forKey: key)
        return P256Keypair(privateKey: k)
    }

    func copyPublicKey() -> SecKey {
        publicKeyRef
    }

    func signMessageECDSA_DER(_ message: Data) -> Data {
        var error: Unmanaged<CFError>?
        let sig = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, message as CFData, &error)
        return (sig as Data?) ?? Data()
    }
}

/// Un objet Matter ajouté à notre fabric.
struct KnownDevice: Codable, Identifiable, Hashable {
    var nodeID: UInt64
    var name: String
    var vendorID: Int?
    var productID: Int?
    var softwareVersion: Int?
    var softwareVersionString: String?
    var id: UInt64 { nodeID }
}

enum DeviceFile {
    static func load() -> [KnownDevice] {
        guard let data = try? Data(contentsOf: AppPaths.devices) else { return [] }
        return (try? JSONDecoder().decode([KnownDevice].self, from: data)) ?? []
    }

    static func save(_ devices: [KnownDevice]) {
        let enc = JSONEncoder()
        enc.outputFormatting = .prettyPrinted
        if let data = try? enc.encode(devices) { try? data.write(to: AppPaths.devices, options: .atomic) }
    }
}

/// Journal texte sur disque (~/Library/Application Support/ThreadUpdater/journal.log),
/// limité à environ 1 Mo : l'ancien est conservé dans journal.1.log.
final class JournalFile {
    private let url: URL
    private let queue = DispatchQueue(label: "threadupdater.journal")
    private static let maxSize = 1_000_000

    init(url: URL) { self.url = url }

    func append(_ line: String) {
        queue.async { [url] in
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
               size > Self.maxSize {
                let old = url.deletingPathExtension().appendingPathExtension("1.log")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            let data = Data((line + "\n").utf8)
            if let h = try? FileHandle(forWritingTo: url) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
                try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}
