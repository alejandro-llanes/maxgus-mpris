import Foundation
import Network

/// Auto-discovers `maxgus-mprisd` servers on the local network via Bonjour (`_maxgus-mpris._tcp`).
@MainActor
public final class BonjourBrowser {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.maxgus.mpris.bonjour", qos: .utility)

    public init() {}

    public func start(onUpdate: @escaping @Sendable ([DiscoveredServer]) -> Void) {
        stop()
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: "_maxgus-mpris._tcp",
            domain: nil
        )
        let params = NWParameters.tcp
        let browser = NWBrowser(for: descriptor, using: params)
        self.browser = browser

        browser.browseResultsChangedHandler = { results, _ in
            var discovered: [DiscoveredServer] = []
            for result in results {
                guard case let .service(name, _, domain, _) = result.endpoint else { continue }
                var host = "\(name).\(domain)".trimmingCharacters(in: CharacterSet(charactersIn: "."))
                var serverId: String? = nil

                if case let .bonjour(txt) = result.metadata {
                    if let h = txt.dictionary["host"], !h.isEmpty {
                        host = h.hasSuffix(".local") ? h : "\(h).local"
                    }
                    serverId = txt.dictionary["id"]
                }

                discovered.append(
                    DiscoveredServer(
                        id: serverId ?? "\(name).\(domain)",
                        name: name,
                        host: host,
                        port: 9876,
                        serverId: serverId
                    )
                )
            }
            discovered.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            onUpdate(discovered)
        }

        browser.start(queue: queue)
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }
}
