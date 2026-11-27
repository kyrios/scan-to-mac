import Darwin
import Foundation
import os

/// Listens on UDP 54925 for the printer's button events and acknowledges them.
final class PushScanListener {
    var onEvent: ((PushScanEvent) -> Void)?

    private let log = Logger(subsystem: "de.philippsolutions.scantomac", category: "listener")
    private let queue = DispatchQueue(label: "scantomac.listener")
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var seen: [String: Date] = [:]

    func start(port: UInt16 = PushScanProtocol.port) throws {
        guard source == nil else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw SNMPError.socket(String(cString: strerror(errno))) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw SNMPError.socket("UDP port \(port): \(message)")
        }

        self.fd = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.receive() }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        log.info("listening on UDP \(port)")
    }

    func stop() {
        source?.cancel()
        source = nil
        fd = -1
    }

    private func receive() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var from = sockaddr_storage()
        var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let n = withUnsafeMutablePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLen)
            }
        }
        guard n > 0, let packet = PushScanProtocol.parse(Data(buffer[0..<n])) else { return }
        log.debug("packet type \(packet.type) subtype \(packet.subtype): \(packet.fields)")
        guard packet.isButtonEvent else { return }

        // ACK: echo the packet unchanged, as Brother's NETserver does. Without it
        // the printer resends and finally shows "check PC connection".
        _ = buffer.withUnsafeBytes { bytes in
            withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, n, 0, $0, fromLen)
                }
            }
        }

        let event = PushScanEvent(fields: packet.fields)
        let now = Date()
        seen = seen.filter { now.timeIntervalSince($0.value) < 120 }
        guard seen[event.dedupKey] == nil else { return }
        seen[event.dedupKey] = now
        log.info("button event \(event.function?.rawValue ?? "?") for \(event.user)")
        onEvent?(event)
    }
}
