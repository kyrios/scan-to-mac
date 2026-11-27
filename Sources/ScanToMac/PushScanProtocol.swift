import Foundation

/// The scan functions a Brother printer offers under "Scan → to PC".
/// The APPNUM values are the ones Brother's own software registers.
enum ScanFunction: String, CaseIterable, Codable, Identifiable {
    case file = "FILE"
    case ocr = "OCR"
    case image = "IMAGE"
    case email = "EMAIL"

    var id: String { rawValue }

    var appNum: Int {
        switch self {
        case .image: return 1
        case .email: return 2
        case .ocr: return 3
        case .file: return 5
        }
    }

    var title: String {
        switch self {
        case .file: return "File"
        case .ocr: return "OCR"
        case .image: return "Image"
        case .email: return "E-mail"
        }
    }
}

/// A button press on the printer, as sent to UDP port 54925.
struct PushScanEvent {
    let fields: [String: String]

    var function: ScanFunction? { fields["FUNC"].flatMap(ScanFunction.init(rawValue:)) }
    var user: String { fields["USER"] ?? "" }
    /// The printer resends an event until it is echoed; REGID+SEQ identifies one press.
    var dedupKey: String { "\(fields["REGID"] ?? "")/\(fields["SEQ"] ?? "")" }
}

/// Brother "scan key" (push scan) protocol.
///
/// Registration: SNMP SET of 1.3.6.1.4.1.2435.2.3.9.2.11.1.1.0 (community "internal")
/// to `TYPE=BR;BUTTON=SCAN;USER="name";FUNC=FILE;HOST=ip:54925;APPNUM=5;DURATION=360;CC=1;`,
/// once per function. The entry expires after DURATION seconds.
///
/// Notification packets to UDP 54925: `[type:1][length:2][subtype:1][key=value;...]`.
///   type 1, subtype 0x01: printer hello after a registration (no reply needed)
///   type 2, subtype 0x30: button pressed; the PC echoes the packet back as an ACK,
///                         then fetches the pages from the scanner.
enum PushScanProtocol {
    static let registrationOID: [UInt32] = [1, 3, 6, 1, 4, 1, 2435, 2, 3, 9, 2, 11, 1, 1, 0]
    static let community = "internal"
    static let port: UInt16 = 54925
    static let duration = 360
    static let refreshInterval: TimeInterval = 240

    struct Packet {
        let type: UInt8
        let subtype: UInt8
        let fields: [String: String]

        var isButtonEvent: Bool { type == 2 && subtype == 0x30 }
    }

    static func parse(_ data: Data) -> Packet? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        let payload = String(decoding: bytes[4...], as: UTF8.self)
        var fields: [String: String] = [:]
        for part in payload.split(separator: ";") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eq])
            var value = String(part[part.index(after: eq)...])
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            fields[key] = value
        }
        return Packet(type: bytes[0], subtype: bytes[3], fields: fields)
    }

    static func registration(user: String, function: ScanFunction, host: String) -> String {
        "TYPE=BR;BUTTON=SCAN;USER=\"\(user)\";FUNC=\(function.rawValue);"
            + "HOST=\(host):\(port);APPNUM=\(function.appNum);DURATION=\(duration);CC=1;"
    }

    /// The printer shows this name on its display. Keep it short, ASCII and free of
    /// the protocol's delimiters.
    static func sanitizeName(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
        let allowed = folded.unicodeScalars.filter { $0.isASCII && $0.value >= 0x20 && !"\";=\\".unicodeScalars.contains($0) }
        let cleaned = String(String.UnicodeScalarView(allowed)).trimmingCharacters(in: .whitespaces)
        return String(cleaned.prefix(15))
    }
}
