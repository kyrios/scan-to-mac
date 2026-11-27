import Foundation
import Network

/// Finds Brother scanners on the network via Bonjour (_uscan._tcp, the eSCL service).
final class PrinterDiscovery {
    struct Printer: Equatable {
        let name: String
        let host: String
    }

    var onChange: (([Printer]) -> Void)?
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "scantomac.discovery")

    func start() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_uscan._tcp", domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var printers: [Printer] = []
            for result in results {
                guard case let .service(name, _, _, _) = result.endpoint,
                      case let .bonjour(txt) = result.metadata else { continue }
                let model = txt["ty"] ?? name
                guard model.localizedCaseInsensitiveContains("Brother"),
                      let host = Self.networkHost(txt: txt) else { continue }
                let printer = Printer(name: model, host: host)
                if !printers.contains(printer) { printers.append(printer) }
            }
            self?.onChange?(printers)
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    /// The printer's own host name, taken from the admin URL in the TXT record.
    /// Entries proxied by ippusbd over USB point to localhost and are skipped.
    static func networkHost(txt: NWTXTRecord) -> String? {
        for key in ["adminurl", "representation"] {
            guard let value = txt[key], let host = URL(string: value)?.host else { continue }
            let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
            if trimmed != "localhost" && trimmed != "127.0.0.1" { return trimmed }
        }
        return nil
    }
}
