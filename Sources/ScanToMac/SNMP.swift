import Darwin
import Foundation

enum SNMPError: LocalizedError {
    case resolve(String)
    case socket(String)
    case timeout
    case badResponse
    case agent(Int)

    var errorDescription: String? {
        switch self {
        case .resolve(let host): return "Cannot resolve \(host)"
        case .socket(let msg): return "Network error: \(msg)"
        case .timeout: return "Printer did not answer (SNMP timeout)"
        case .badResponse: return "Printer sent an unreadable SNMP reply"
        case .agent(let status): return "Printer refused the registration (SNMP error \(status))"
        }
    }
}

/// Just enough SNMPv1 to send one SET of an OCTET STRING.
enum SNMP {
    /// The local IPv4 address the system would send from to reach `host`.
    /// Connecting a UDP socket picks the route without sending anything.
    static func localAddressToward(host: String) throws -> String {
        let fd = try connectedSocket(host: host, port: "161")
        defer { close(fd) }
        let ip = localAddress(of: fd)
        guard !ip.isEmpty else { throw SNMPError.socket("no local address toward \(host)") }
        return ip
    }

    /// Sends one SNMPv1 SET of an OCTET STRING and waits for the agent's answer.
    static func set(host: String, community: String, oid: [UInt32], value: String,
                    timeout: TimeInterval = 3, retries: Int = 2) throws {
        let fd = try connectedSocket(host: host, port: "161")
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let requestID = Int.random(in: 1...0x7fff_fff0)
        let packet = setRequest(community: community, requestID: requestID, oid: oid, value: Array(value.utf8))

        var buffer = [UInt8](repeating: 0, count: 1500)
        for _ in 0...retries {
            let sent = packet.withUnsafeBytes { send(fd, $0.baseAddress, packet.count, 0) }
            guard sent == packet.count else { throw SNMPError.socket(String(cString: strerror(errno))) }
            while true {
                let n = recv(fd, &buffer, buffer.count, 0)
                if n < 0 { break } // timeout: resend
                guard let reply = parseResponse(Array(buffer[0..<n])) else { throw SNMPError.badResponse }
                guard reply.requestID == requestID else { continue } // late reply to an earlier try
                guard reply.errorStatus == 0 else { throw SNMPError.agent(reply.errorStatus) }
                return
            }
        }
        throw SNMPError.timeout
    }

    private static func connectedSocket(host: String, port: String) throws -> Int32 {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_DGRAM,
                             ai_protocol: IPPROTO_UDP, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, port, &hints, &res) == 0, let ai = res else {
            throw SNMPError.resolve(host)
        }
        defer { freeaddrinfo(res) }
        let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
        guard fd >= 0 else { throw SNMPError.socket(String(cString: strerror(errno))) }
        guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw SNMPError.socket(message)
        }
        return fd
    }

    private static func localAddress(of fd: Int32) -> String {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard ok == 0 else { return "" }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &addr.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
        return String(cString: text)
    }

    // MARK: BER encoding

    static func setRequest(community: String, requestID: Int, oid: [UInt32], value: [UInt8]) -> [UInt8] {
        let varbind = tlv(0x30, encodeOID(oid) + tlv(0x04, value))
        let pdu = tlv(0xA3, integer(requestID) + integer(0) + integer(0) + tlv(0x30, varbind))
        return tlv(0x30, integer(0) + tlv(0x04, Array(community.utf8)) + pdu)
    }

    static func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        [tag] + length(body.count) + body
    }

    static func length(_ n: Int) -> [UInt8] {
        if n < 0x80 { return [UInt8(n)] }
        if n < 0x100 { return [0x81, UInt8(n)] }
        return [0x82, UInt8(n >> 8), UInt8(n & 0xff)]
    }

    static func integer(_ value: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        var x = value
        repeat {
            bytes.insert(UInt8(x & 0xff), at: 0)
            x >>= 8
        } while x > 0
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, bytes)
    }

    static func encodeOID(_ oid: [UInt32]) -> [UInt8] {
        var out: [UInt8] = [UInt8(oid[0] * 40 + oid[1])]
        for component in oid.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(component & 0x7f)]
            var v = component >> 7
            while v > 0 {
                chunk.insert(UInt8(v & 0x7f) | 0x80, at: 0)
                v >>= 7
            }
            out += chunk
        }
        return tlv(0x06, out)
    }

    // MARK: BER decoding

    struct Reply { let requestID: Int; let errorStatus: Int }

    private struct Reader {
        let bytes: [UInt8]
        var pos = 0

        mutating func next() -> (tag: UInt8, body: [UInt8])? {
            guard pos + 2 <= bytes.count else { return nil }
            let tag = bytes[pos]
            var len = Int(bytes[pos + 1])
            pos += 2
            if len & 0x80 != 0 {
                let count = len & 0x7f
                guard count <= 2, pos + count <= bytes.count else { return nil }
                len = 0
                for _ in 0..<count { len = len << 8 | Int(bytes[pos]); pos += 1 }
            }
            guard pos + len <= bytes.count else { return nil }
            let body = Array(bytes[pos..<pos + len])
            pos += len
            return (tag, body)
        }
    }

    private static func intValue(_ bytes: [UInt8]) -> Int {
        bytes.reduce(0) { $0 << 8 | Int($1) }
    }

    static func parseResponse(_ bytes: [UInt8]) -> Reply? {
        var outer = Reader(bytes: bytes)
        guard let message = outer.next(), message.tag == 0x30 else { return nil }
        var inner = Reader(bytes: message.body)
        guard inner.next()?.tag == 0x02,             // version
              inner.next()?.tag == 0x04,             // community
              let pdu = inner.next(), pdu.tag == 0xA2 // GetResponse
        else { return nil }
        var fields = Reader(bytes: pdu.body)
        guard let id = fields.next(), id.tag == 0x02,
              let status = fields.next(), status.tag == 0x02
        else { return nil }
        return Reply(requestID: intValue(id.body), errorStatus: intValue(status.body))
    }
}
