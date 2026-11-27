import Foundation
import os

enum ColorMode: String, CaseIterable, Codable, Identifiable {
    case color = "RGB24"
    case gray = "Grayscale8"

    var id: String { rawValue }
    var title: String { self == .color ? "Color" : "Grayscale" }
}

enum PaperSize: String, CaseIterable, Codable, Identifiable {
    case a4, letter

    var id: String { rawValue }
    var title: String { self == .a4 ? "A4" : "US Letter" }
    /// Width and height in 1/300 inch, the unit eSCL scan regions use.
    var region: (width: Int, height: Int) { self == .a4 ? (2480, 3507) : (2550, 3300) }
    var heightMM: Double { self == .a4 ? 297 : 279.4 }
}

struct ScanRequest {
    var source: String // "Platen" or "Feeder"
    var colorMode: ColorMode
    var dpi: Int
    var paper: PaperSize
}

enum ESCLError: LocalizedError {
    case http(String, Int)
    case noJobLocation
    case busy

    var errorDescription: String? {
        switch self {
        case .http(let what, let code): return "\(what) failed (HTTP \(code))"
        case .noJobLocation: return "Scanner did not return a job address"
        case .busy: return "Scanner stayed busy"
        }
    }
}

/// eSCL (AirScan) client: the open HTTP protocol the printer also offers to
/// macOS Image Capture. Used to fetch the pages after a button press.
final class ESCLClient {
    let base: URL
    private let session: URLSession
    private let log = Logger(subsystem: "de.philippsolutions.scantomac", category: "escl")

    init(host: String, port: Int = 80, root: String = "eSCL") {
        base = URL(string: "http://\(host):\(port)/\(root)/")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 600
        session = URLSession(configuration: config)
    }

    /// Returns (scanner state, ADF state), e.g. ("Idle", "ScannerAdfLoaded").
    func status() async throws -> (state: String, adf: String) {
        var request = URLRequest(url: base.appendingPathComponent("ScannerStatus"))
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw ESCLError.http("Status", code) }
        let xml = String(decoding: data, as: UTF8.self)
        return (Self.firstValue(of: "pwg:State", in: xml) ?? "",
                Self.firstValue(of: "scan:AdfState", in: xml) ?? "")
    }

    /// Scans all pages of one job and returns them as JPEG data.
    func scan(_ request: ScanRequest, onPage: @escaping (Int) -> Void) async throws -> [Data] {
        let job = try await createJob(request)
        var pages: [Data] = []
        do {
            var busyTries = 0
            while true {
                let (data, response) = try await session.data(from: job.appendingPathComponent("NextDocument"))
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                switch code {
                case 200:
                    pages.append(data)
                    busyTries = 0
                    onPage(pages.count)
                case 404, 410:
                    return pages // no more pages
                case 503:
                    busyTries += 1
                    if busyTries > 60 { throw ESCLError.busy }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                default:
                    throw ESCLError.http("Fetching page \(pages.count + 1)", code)
                }
            }
        } catch {
            var delete = URLRequest(url: job)
            delete.httpMethod = "DELETE"
            _ = try? await session.data(for: delete)
            throw error
        }
    }

    private func createJob(_ request: ScanRequest) async throws -> URL {
        var http = URLRequest(url: base.appendingPathComponent("ScanJobs"))
        http.httpMethod = "POST"
        http.setValue("text/xml", forHTTPHeaderField: "Content-Type")
        http.httpBody = Data(Self.settingsXML(request).utf8)

        // Right after a button press the printer can need a moment before it takes a job.
        for attempt in 1...10 {
            let (_, response) = try await session.data(for: http)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 201 {
                guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
                      let url = URL(string: location, relativeTo: base)?.absoluteURL
                else { throw ESCLError.noJobLocation }
                log.info("job \(url.lastPathComponent) created")
                return url
            }
            guard code == 503 || code == 500, attempt < 10 else {
                throw ESCLError.http("Starting the scan", code)
            }
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        throw ESCLError.busy
    }

    /// Element order matters on Brother firmware: with DocumentFormat before
    /// InputSource the printer silently ignores every setting.
    static func settingsXML(_ r: ScanRequest) -> String {
        let region = r.paper.region
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" \
        xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">\
        <pwg:Version>2.63</pwg:Version>\
        <scan:Intent>Document</scan:Intent>\
        <pwg:ScanRegions><pwg:ScanRegion>\
        <pwg:Height>\(region.height)</pwg:Height>\
        <pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>\
        <pwg:Width>\(region.width)</pwg:Width>\
        <pwg:XOffset>0</pwg:XOffset><pwg:YOffset>0</pwg:YOffset>\
        </pwg:ScanRegion></pwg:ScanRegions>\
        <pwg:InputSource>\(r.source)</pwg:InputSource>\
        <scan:ColorMode>\(r.colorMode.rawValue)</scan:ColorMode>\
        <scan:XResolution>\(r.dpi)</scan:XResolution>\
        <scan:YResolution>\(r.dpi)</scan:YResolution>\
        <pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat>\
        <scan:DocumentFormatExt>image/jpeg</scan:DocumentFormatExt>\
        </scan:ScanSettings>
        """
    }

    static func firstValue(of tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"),
              let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex)
        else { return nil }
        return String(xml[start.upperBound..<end.lowerBound])
    }
}
