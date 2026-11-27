import Darwin
import Foundation

enum BrotherScanError: LocalizedError {
    case busy
    case closed
    case unexpected(String)
    case device(UInt8)

    var errorDescription: String? {
        switch self {
        case .busy: return "Scanner is busy"
        case .closed: return "Scanner closed the connection"
        case .unexpected(let what): return "Unexpected answer from the scanner: \(what)"
        case .device(let code):
            switch code {
            case 0xC2: return "No paper in the feeder"
            case 0xC3: return "Paper jam"
            case 0xC4: return "Scanner cover is open"
            case 0x86: return "Scan cancelled on the printer"
            default: return String(format: "Scanner error 0x%02X", code)
            }
        }
    }
}

/// Brother's native scan protocol on TCP 54921.
///
/// Verified on an MFC-L2710DW (2026-11-27):
///   printer: "+OK 200\r\n" (or "-NG 401\r\n" when busy)
///   push:    ESC K \n 0x80          → 0xD0 (no panel settings) or 0x30 len16 "K=V\n…" 0x80
///   pull:    ESC S \n AUTO \n 0x80  → 0x80
///   ESC I \n R=300,300 \n M=CGRAY \n 0x80 → 0x00 len16 "300,300,1,209,2479,0,0," 0x00
///   ESC X \n R= M= C=JPEG J=MID B=50 N=50 A=0,0,w,h D=SIN \n 0x80 → records:
///     data:  12-byte header [type, 07 00, page16, …, len16 at 10] + payload (0x64 = JPEG)
///     0x82 + 9 bytes = end of page, 0x80 = end of job, 0xC2… = errors
///
/// After a button press the printer keeps the scanner reserved for this protocol
/// (eSCL jobs are held until the push session times out).
final class BrotherScanClient {
    static let port: UInt16 = 54921

    enum Start {
        case push        // the printer's button started it
        case fromMac     // started here; the printer picks feeder or glass
        case feeder      // started here, from the feeder only
    }

    let host: String
    var timeout: TimeInterval = 90

    init(host: String) {
        self.host = host
    }

    /// Scans all pages and returns one JPEG per page (color, as the printer's gray
    /// modes squeeze the tonal range). Blocking: call off the main thread.
    func scan(start: Start, dpi: Int, paper: PaperSize, onPage: (Int) -> Void) throws -> [Data] {
        let fd = try connectWithRetry()
        defer { close(fd) }

        switch start {
        case .push:
            try send(fd, command("K", []))
            let first = try readBytes(fd, 1)[0]
            if first == 0x30 {
                let length = try readUInt16(fd)
                _ = try readBytes(fd, Int(length)) // panel settings, e.g. F=FILE D=SIN
            } else if first != 0xD0 {
                throw BrotherScanError.unexpected(String(format: "0x%02X after K", first))
            }
        case .fromMac, .feeder:
            try send(fd, command("S", [start == .feeder ? "ADF" : "AUTO"]))
            let answer = try readBytes(fd, 1)[0]
            guard answer == 0x80 else { throw BrotherScanError.device(answer) }
        }

        // Info: the resolution and scan area the printer will use.
        try send(fd, command("I", ["R=\(dpi),\(dpi)", "M=CGRAY"]))
        let header = try readBytes(fd, 3)
        let infoLength = Int(header[1]) | Int(header[2]) << 8
        let infoText = String(decoding: try readBytes(fd, infoLength), as: UTF8.self)
        let numbers = infoText.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard numbers.count >= 7 else { throw BrotherScanError.unexpected("info \(infoText)") }
        let xdpi = numbers[0], ydpi = numbers[1]
        let width = numbers[4]
        // The feeder reports height 0; use the paper size then.
        let height = numbers[6] > 0 ? numbers[6] : Int(paper.heightMM / 25.4 * Double(ydpi))

        try send(fd, command("X", [
            "R=\(xdpi),\(ydpi)", "M=CGRAY", "C=JPEG", "J=MID", "B=50", "N=50",
            "A=0,0,\(width),\(height)", "D=SIN",
        ]))

        var pages: [Int: Data] = [:]
        var finished = 0
        while true {
            let type = try readBytes(fd, 1)[0]
            switch type {
            case 0x80:
                return pages.keys.sorted().compactMap { pages[$0] }
            case 0x82:
                _ = try readBytes(fd, 9)
                finished += 1
                onPage(finished)
            case 0xC0...0xFF, 0x83, 0x86:
                throw BrotherScanError.device(type)
            default:
                let rest = try readBytes(fd, 11)
                guard rest[0] == 0x07 else {
                    throw BrotherScanError.unexpected(String(format: "record type 0x%02X", type))
                }
                let page = Int(rest[2]) | Int(rest[3]) << 8
                let length = Int(rest[9]) | Int(rest[10]) << 8
                let payload = try readBytes(fd, length)
                if type == 0x64 { pages[page, default: Data()].append(contentsOf: payload) }
            }
        }
    }

    // MARK: Wire format

    func command(_ letter: String, _ fields: [String]) -> Data {
        var data = Data([0x1B])
        data.append(Data(letter.utf8))
        data.append(0x0A)
        for field in fields {
            data.append(Data(field.utf8))
            data.append(0x0A)
        }
        data.append(0x80)
        return data
    }

    private func connectWithRetry() throws -> Int32 {
        for attempt in 1...10 {
            let fd = try openSocket()
            let greeting = String(decoding: try readLine(fd), as: UTF8.self)
            if greeting.hasPrefix("+OK") { return fd }
            close(fd)
            guard greeting.hasPrefix("-NG"), attempt < 10 else {
                throw greeting.hasPrefix("-NG") ? BrotherScanError.busy : BrotherScanError.unexpected(greeting)
            }
            Thread.sleep(forTimeInterval: 1)
        }
        throw BrotherScanError.busy
    }

    private func openSocket() throws -> Int32 {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
                             ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(Self.port), &hints, &res) == 0, let ai = res else {
            throw SNMPError.resolve(host)
        }
        defer { freeaddrinfo(res) }
        let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
        guard fd >= 0 else { throw SNMPError.socket(String(cString: strerror(errno))) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw SNMPError.socket("scanner port: \(message)")
        }
        return fd
    }

    private func send(_ fd: Int32, _ data: Data) throws {
        let sent = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, data.count, 0) }
        guard sent == data.count else { throw SNMPError.socket(String(cString: strerror(errno))) }
    }

    private func readBytes(_ fd: Int32, _ count: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, count - got, 0) }
            if n == 0 { throw BrotherScanError.closed }
            if n < 0 {
                if errno == EINTR { continue }
                throw SNMPError.socket(errno == EAGAIN ? "scanner did not answer in time" : String(cString: strerror(errno)))
            }
            got += n
        }
        return buffer
    }

    private func readUInt16(_ fd: Int32) throws -> UInt16 {
        let b = try readBytes(fd, 2)
        return UInt16(b[0]) | UInt16(b[1]) << 8
    }

    private func readLine(_ fd: Int32) throws -> [UInt8] {
        var line: [UInt8] = []
        while line.count < 64 {
            let byte = try readBytes(fd, 1)[0]
            if byte == 0x0A { break }
            if byte != 0x0D { line.append(byte) }
        }
        return line
    }
}
