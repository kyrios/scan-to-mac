import XCTest
@testable import ScanToMac

final class ProtocolTests: XCTestCase {
    /// Captured from the MFC-L2710DW on 2026-11-27 (button press, Scan → to PC → File).
    let buttonPacket = Data(hex: "02007b30545950453d42523b425554544f4e3d5343414e3b555345523d225363616e54657374223b46554e433d46494c453b484f53543d3139322e3136382e332e3131373a35343932353b4150504e554d3d353b50313d303b50323d303b50333d303b50343d303b52454749443d34353834363b5345513d323b")
    /// Captured hello the printer sends after a registration.
    let helloPacket = Data(hex: "0100560149503d3139322e3136382e332e31323a35343932353b495076363d5b464538303a3a423632323a46463a464536303a393639365d3a35343932353b4e4f44454e414d453d2242524e423432323030363039363936223b")

    func testParsesButtonEvent() throws {
        let packet = try XCTUnwrap(PushScanProtocol.parse(buttonPacket))
        XCTAssertTrue(packet.isButtonEvent)
        let event = PushScanEvent(fields: packet.fields)
        XCTAssertEqual(event.function, .file)
        XCTAssertEqual(event.user, "ScanTest")
        XCTAssertEqual(event.dedupKey, "45846/2")
    }

    func testHelloIsNotAnEvent() throws {
        let packet = try XCTUnwrap(PushScanProtocol.parse(helloPacket))
        XCTAssertFalse(packet.isButtonEvent)
        XCTAssertEqual(packet.fields["NODENAME"], "BRNB42200609696")
    }

    func testRegistrationString() {
        XCTAssertEqual(PushScanProtocol.registration(user: "ScanTest", function: .file, host: "192.168.3.117"),
                       "TYPE=BR;BUTTON=SCAN;USER=\"ScanTest\";FUNC=FILE;HOST=192.168.3.117:54925;APPNUM=5;DURATION=360;CC=1;")
    }

    func testSanitizeName() {
        XCTAssertEqual(PushScanProtocol.sanitizeName("Thorsten’s MacBook Pro"), "Thorstens MacBo")
        XCTAssertEqual(PushScanProtocol.sanitizeName("Büro;\"Mac\""), "BuroMac")
    }

    func testSetRequestMatchesNetSnmp() {
        // Same request as `snmpset -v1 -c internal host OID s "x"` with request id 1.
        let bytes = SNMP.setRequest(community: "internal", requestID: 1,
                                    oid: PushScanProtocol.registrationOID, value: Array("x".utf8))
        let expected = "30300201000408696e7465726e616ca3210201010201000201003016301406"
            + "0f2b06010401930302030902" + "0b010100040178"
        let actual: String = bytes.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(actual, expected)
    }

    func testParseResponse() {
        let reply: [UInt8] = [0x30, 0x13, 0x02, 0x01, 0x00, 0x04, 0x01, 0x78, 0xA2, 0x0B,
                              0x02, 0x01, 0x07, 0x02, 0x01, 0x00, 0x02, 0x01, 0x00, 0x30, 0x00]
        let parsed = SNMP.parseResponse(reply)
        XCTAssertEqual(parsed?.requestID, 7)
        XCTAssertEqual(parsed?.errorStatus, 0)
    }
}

extension Data {
    init(hex: String) {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self = data
    }
}
