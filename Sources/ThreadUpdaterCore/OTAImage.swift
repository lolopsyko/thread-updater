import Foundation

/// En-tête d'une image OTA Matter (spécification Matter §11.21.2).
/// On le vérifie avant d'envoyer le fichier : un objet qui reçoit une image
/// qui ne lui correspond pas la rejette silencieusement en fin de transfert.
public struct OTAImageHeader: Equatable, Sendable {
    public static let magic: UInt32 = 0x1BEE_F11E

    public var totalSize: UInt64
    public var vendorID: Int
    public var productID: Int
    public var softwareVersion: Int
    public var softwareVersionString: String
    public var payloadSize: UInt64
    public var minApplicableVersion: Int?
    public var maxApplicableVersion: Int?

    public enum ParseError: Error, Equatable {
        case tooShort
        case badMagic
        case malformedTLV
        case missingField(String)
    }

    public init(totalSize: UInt64, vendorID: Int, productID: Int, softwareVersion: Int,
                softwareVersionString: String, payloadSize: UInt64,
                minApplicableVersion: Int?, maxApplicableVersion: Int?) {
        self.totalSize = totalSize
        self.vendorID = vendorID
        self.productID = productID
        self.softwareVersion = softwareVersion
        self.softwareVersionString = softwareVersionString
        self.payloadSize = payloadSize
        self.minApplicableVersion = minApplicableVersion
        self.maxApplicableVersion = maxApplicableVersion
    }

    public init(parsing data: Data) throws {
        let bytes = [UInt8](data.prefix(4096))
        guard bytes.count >= 16 else { throw ParseError.tooShort }
        func le(_ at: Int, _ n: Int) -> UInt64 {
            (0..<n).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) }
        }
        guard UInt32(le(0, 4)) == Self.magic else { throw ParseError.badMagic }
        let total = le(4, 8)
        let headerSize = Int(le(12, 4))
        guard bytes.count >= 16 + headerSize else { throw ParseError.tooShort }

        // Structure TLV anonyme : on lit les entiers et chaînes à étiquette de contexte.
        var fields: [Int: Any] = [:]
        var i = 16
        let end = 16 + headerSize
        guard i < end, bytes[i] == 0x15 else { throw ParseError.malformedTLV }
        i += 1
        while i < end, bytes[i] != 0x18 {
            let control = bytes[i]
            guard control & 0xE0 == 0x20, i + 1 < end else { throw ParseError.malformedTLV } // étiquette de contexte
            let type = control & 0x1F
            let tag = Int(bytes[i + 1])
            i += 2
            switch type {
            case 0x00...0x07: // entier signé (0-3) ou non signé (4-7) de 1, 2, 4 ou 8 octets
                let n = 1 << Int(type & 0x03)
                guard i + n <= end else { throw ParseError.malformedTLV }
                fields[tag] = Int(truncatingIfNeeded: le(i, n))
                i += n
            case 0x0C, 0x0D, 0x10, 0x11: // chaîne UTF-8 ou octets, longueur sur 1 ou 2 octets
                let lenSize = (type == 0x0C || type == 0x10) ? 1 : 2
                guard i + lenSize <= end else { throw ParseError.malformedTLV }
                let n = Int(le(i, lenSize))
                guard i + lenSize + n <= end else { throw ParseError.malformedTLV }
                let raw = Data(bytes[(i + lenSize)..<(i + lenSize + n)])
                fields[tag] = (type == 0x0C || type == 0x0D) ? (String(data: raw, encoding: .utf8) ?? "") as Any : raw as Any
                i += lenSize + n
            default:
                throw ParseError.malformedTLV
            }
        }

        func int(_ tag: Int, _ name: String) throws -> Int {
            guard let v = fields[tag] as? Int else { throw ParseError.missingField(name) }
            return v
        }
        totalSize = total
        vendorID = try int(0, "VendorID")
        productID = try int(1, "ProductID")
        softwareVersion = try int(2, "SoftwareVersion")
        guard let s = fields[3] as? String else { throw ParseError.missingField("SoftwareVersionString") }
        softwareVersionString = s
        payloadSize = UInt64(try int(4, "PayloadSize"))
        minApplicableVersion = fields[5] as? Int
        maxApplicableVersion = fields[6] as? Int
    }

    /// Raison pour laquelle l'image ne convient pas, ou nil si elle convient.
    public func mismatch(vendorID: Int, productID: Int, currentVersion: Int, fileSize: Int) -> String? {
        if totalSize != UInt64(fileSize) { return "taille annoncée \(totalSize) ≠ taille du fichier \(fileSize)" }
        if self.vendorID != vendorID || self.productID != productID {
            return "image prévue pour \(self.vendorID)/\(self.productID), pas \(vendorID)/\(productID)"
        }
        if softwareVersion <= currentVersion { return "version \(softwareVersion) pas plus récente que \(currentVersion)" }
        if let min = minApplicableVersion, currentVersion < min { return "version actuelle trop ancienne (min. \(min))" }
        if let max = maxApplicableVersion, currentVersion > max { return "version actuelle trop récente (max. \(max))" }
        return nil
    }
}

/// Calculs du transfert BDX (Bulk Data Exchange).
public enum BDXMath {
    /// Les objets envoient soit le nom du fichier, soit l'URI complète « bdx://<nœud>/<fichier> ».
    public static func fileName(fromDesignator designator: String) -> String {
        designator.split(separator: "/").last.map(String.init) ?? designator
    }

    /// Position dans le fichier du bloc demandé. `startOffset` vient de la demande initiale
    /// (reprise d'un transfert) ; les numéros de bloc repartent de 0 à chaque session.
    public static func offset(startOffset: UInt64, blockSize: UInt64, blockIndex: UInt64, bytesToSkip: UInt64) -> UInt64 {
        startOffset + blockSize * blockIndex + bytesToSkip
    }

    public static func isLastBlock(offset: UInt64, length: Int, fileSize: Int) -> Bool {
        offset + UInt64(length) >= UInt64(fileSize)
    }

    public static func fraction(offset: UInt64, length: Int, fileSize: Int) -> Double {
        guard fileSize > 0 else { return 0 }
        return min(1, Double(offset + UInt64(length)) / Double(fileSize))
    }
}
