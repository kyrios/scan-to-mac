import XCTest
@testable import ScanToMac

/// Talks to a real printer. Run with: SCANTOMAC_PRINTER=host swift test --filter PrinterIntegration
final class PrinterIntegrationTests: XCTestCase {
    func testRegisterOnPrinter() throws {
        guard let host = ProcessInfo.processInfo.environment["SCANTOMAC_PRINTER"] else {
            throw XCTSkip("SCANTOMAC_PRINTER not set")
        }
        let start = Date()
        let ip = try SNMP.localAddressToward(host: host)
        print("local address toward \(host): \(ip) after \(Date().timeIntervalSince(start))s")
        try SNMP.set(host: host, community: PushScanProtocol.community,
                     oid: PushScanProtocol.registrationOID,
                     value: PushScanProtocol.registration(user: "Mac Studio", function: .file, host: ip))
        print("registered after \(Date().timeIntervalSince(start))s")
    }
}

/// Run with: SCANTOMAC_PRINTER=host SCANTOMAC_OUT=dir swift test --filter BrotherScanIntegration
final class BrotherScanIntegrationTests: XCTestCase {
    func testScanFromMac() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["SCANTOMAC_PRINTER"], let out = env["SCANTOMAC_OUT"] else {
            throw XCTSkip("SCANTOMAC_PRINTER / SCANTOMAC_OUT not set")
        }
        let pages = try BrotherScanClient(host: host).scan(start: .fromMac, dpi: 300, paper: .a4) { print("page \($0) done") }
        XCTAssertFalse(pages.isEmpty)
        let urls = try OutputWriter.write(pages: pages, format: .pdf, ocr: false, grayscale: true,
                                          dpi: 300, folder: URL(fileURLWithPath: out))
        print("wrote", urls.map(\.path))
    }
}

/// Run with: SCANTOMAC_SAMPLE=page.jpg SCANTOMAC_OUT=dir swift test --filter OutputWriterSample
final class OutputWriterSampleTests: XCTestCase {
    func testGraySearchablePDF() throws {
        let env = ProcessInfo.processInfo.environment
        guard let sample = env["SCANTOMAC_SAMPLE"], let out = env["SCANTOMAC_OUT"] else {
            throw XCTSkip("SCANTOMAC_SAMPLE / SCANTOMAC_OUT not set")
        }
        let page = try Data(contentsOf: URL(fileURLWithPath: sample))
        let urls = try OutputWriter.write(pages: [page, page], format: .pdf, ocr: true, grayscale: true,
                                          dpi: 300, folder: URL(fileURLWithPath: out))
        print("wrote", urls.map(\.path))
    }
}
