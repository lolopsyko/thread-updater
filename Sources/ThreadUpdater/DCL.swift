import CryptoKit
import Foundation
import ThreadUpdaterCore


enum DCLError: LocalizedError {
    case badResponse(String)
    case checksumMismatch
    case unsupportedChecksum(Int)

    var errorDescription: String? {
        switch self {
        case .badResponse(let s): return "Réponse inattendue du registre Matter : \(s)"
        case .checksumMismatch: return "Le firmware téléchargé est corrompu (somme de contrôle invalide)."
        case .unsupportedChecksum(let t): return "Type de somme de contrôle non pris en charge (\(t))."
        }
    }
}

/// Accès au registre officiel Matter (Distributed Compliance Ledger) de la CSA,
/// où IKEA publie ses firmwares.
enum DCLClient {
    static let base = URL(string: "https://on.dcl.csa-iot.org/dcl/model")!

    private struct VersionsResponse: Decodable {
        struct Inner: Decodable { let softwareVersions: [Int] }
        let modelVersions: Inner
    }

    private struct VersionResponse: Decodable {
        let modelVersion: DCLModelVersion
    }

    private static func get<T: Decodable>(_ url: URL, as: T.Type) async throws -> T? {
        let (data, response) = try await URLSession.shared.data(from: url)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { return nil }
        guard code == 200 else { throw DCLError.badResponse("HTTP \(code)") }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Le firmware le plus récent applicable depuis `currentVersion`, ou nil si l'objet est à jour.
    static func latestUpdate(vendorID: Int, productID: Int, currentVersion: Int) async throws -> FirmwareRelease? {
        let listURL = base.appendingPathComponent("versions/\(vendorID)/\(productID)")
        guard let list = try await get(listURL, as: VersionsResponse.self) else { return nil }

        for version in FirmwareVersion.candidates(list.modelVersions.softwareVersions, newerThan: currentVersion) {
            let url = base.appendingPathComponent("versions/\(vendorID)/\(productID)/\(version)")
            if let release = try await get(url, as: VersionResponse.self)?.modelVersion
                .release(applicableFrom: currentVersion) {
                return release
            }
        }
        return nil
    }

    /// Télécharge le fichier .ota (avec cache local) et vérifie sa somme de contrôle.
    static func download(_ release: FirmwareRelease) async throws -> URL {
        let dest = AppPaths.firmware.appendingPathComponent(release.cacheFileName)
        if FileManager.default.fileExists(atPath: dest.path),
           (try? verify(file: dest, release: release)) == true {
            return dest
        }
        let (tmp, response) = try await URLSession.shared.download(from: release.otaURL)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw DCLError.badResponse("téléchargement HTTP \(code)") }
        guard try verify(file: tmp, release: release) else { throw DCLError.checksumMismatch }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }

    private static func verify(file: URL, release: FirmwareRelease) throws -> Bool {
        guard !release.otaChecksum.isEmpty else { return true }
        let data = try Data(contentsOf: file)
        let digest: Data
        switch release.otaChecksumType {
        case 1: digest = Data(SHA256.hash(data: data))   // SHA-256
        case 7: digest = Data(SHA384.hash(data: data))   // SHA-384
        case 8: digest = Data(SHA512.hash(data: data))   // SHA-512
        default: throw DCLError.unsupportedChecksum(release.otaChecksumType)
        }
        return digest.base64EncodedString() == release.otaChecksum
    }
}
