import Foundation

/// Un firmware publié dans le registre officiel Matter (DCL de la CSA).
public struct FirmwareRelease: Hashable, Codable, Sendable {
    public let vendorID: Int
    public let productID: Int
    public let softwareVersion: Int
    public let softwareVersionString: String
    public let otaURL: URL
    public let otaFileSize: Int
    public let otaChecksum: String
    public let otaChecksumType: Int
    public let releaseNotesURL: URL?

    public init(vendorID: Int, productID: Int, softwareVersion: Int, softwareVersionString: String,
                otaURL: URL, otaFileSize: Int, otaChecksum: String, otaChecksumType: Int,
                releaseNotesURL: URL?) {
        self.vendorID = vendorID
        self.productID = productID
        self.softwareVersion = softwareVersion
        self.softwareVersionString = softwareVersionString
        self.otaURL = otaURL
        self.otaFileSize = otaFileSize
        self.otaChecksum = otaChecksum
        self.otaChecksumType = otaChecksumType
        self.releaseNotesURL = releaseNotesURL
    }

    /// Nom du fichier en cache, aussi utilisé comme désignateur BDX.
    public var cacheFileName: String { "\(vendorID)_\(productID)_\(softwareVersion).ota" }
}

/// Une entrée « modelVersion » du registre DCL, telle que publiée.
public struct DCLModelVersion: Decodable, Sendable {
    public let vid: Int
    public let pid: Int
    public let softwareVersion: Int
    public let softwareVersionString: String
    public let softwareVersionValid: Bool
    public let otaUrl: String
    public let otaFileSize: String
    public let otaChecksum: String
    public let otaChecksumType: Int
    public let minApplicableSoftwareVersion: Int
    public let maxApplicableSoftwareVersion: Int
    public let releaseNotesUrl: String

    public init(vid: Int, pid: Int, softwareVersion: Int, softwareVersionString: String,
                softwareVersionValid: Bool, otaUrl: String, otaFileSize: String, otaChecksum: String,
                otaChecksumType: Int, minApplicableSoftwareVersion: Int, maxApplicableSoftwareVersion: Int,
                releaseNotesUrl: String) {
        self.vid = vid
        self.pid = pid
        self.softwareVersion = softwareVersion
        self.softwareVersionString = softwareVersionString
        self.softwareVersionValid = softwareVersionValid
        self.otaUrl = otaUrl
        self.otaFileSize = otaFileSize
        self.otaChecksum = otaChecksum
        self.otaChecksumType = otaChecksumType
        self.minApplicableSoftwareVersion = minApplicableSoftwareVersion
        self.maxApplicableSoftwareVersion = maxApplicableSoftwareVersion
        self.releaseNotesUrl = releaseNotesUrl
    }

    /// Le firmware, s'il est valide, téléchargeable et installable depuis `currentVersion`.
    public func release(applicableFrom currentVersion: Int) -> FirmwareRelease? {
        guard softwareVersionValid,
              softwareVersion > currentVersion,
              !otaUrl.isEmpty, let url = URL(string: otaUrl),
              currentVersion >= minApplicableSoftwareVersion,
              currentVersion <= maxApplicableSoftwareVersion
        else { return nil }
        return FirmwareRelease(
            vendorID: vid, productID: pid,
            softwareVersion: softwareVersion,
            softwareVersionString: softwareVersionString,
            otaURL: url,
            otaFileSize: Int(otaFileSize) ?? 0,
            otaChecksum: otaChecksum,
            otaChecksumType: otaChecksumType,
            releaseNotesURL: releaseNotesUrl.isEmpty ? nil : URL(string: releaseNotesUrl))
    }
}

public enum FirmwareVersion {
    /// Format de version IKEA : 0xMMmmpppp → « M.m.p ».
    public static func string(_ v: Int) -> String {
        "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\(v & 0xFFFF)"
    }

    /// Versions publiées à examiner, de la plus récente à la plus ancienne, plus récentes que `current`.
    public static func candidates(_ published: [Int], newerThan current: Int) -> [Int] {
        published.filter { $0 > current }.sorted(by: >)
    }
}
