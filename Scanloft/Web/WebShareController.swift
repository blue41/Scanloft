import CoreImage.CIFilterBuiltins
import Network
import SwiftUI

/// Turns the web viewer on and off and publishes the address other devices should open.
@MainActor
final class WebShareController: ObservableObject {
    enum Status: Equatable {
        case off
        case starting
        /// Listening. `address` is nil when the device has no Wi-Fi/LAN address to share.
        case on(address: String?, port: UInt16)
        case failed(String)
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var accessCode = ""

    private var server: HTTPServer?
    static let preferredPort: UInt16 = 8080

    var isOn: Bool {
        if case .off = status { return false }
        if case .failed = status { return false }
        return true
    }

    /// The full link, including the access code, or nil when there is nothing to share yet.
    var url: String? {
        guard case .on(let address?, let port) = status else { return nil }
        return "http://\(address):\(port)/?k=\(accessCode)"
    }

    func start(store: CaptureStore) {
        guard server == nil else { return }
        guard let pageURL = Bundle.main.url(forResource: "index", withExtension: "html"),
              let page = try? Data(contentsOf: pageURL) else {
            status = .failed("The web viewer page is missing from the app.")
            return
        }
        accessCode = Self.makeAccessCode()
        status = .starting
        let router = WebRouter(accessCode: accessCode, page: page)
        listen(on: Self.preferredPort, router: router, store: store, allowFallback: true)
    }

    private func listen(on port: UInt16?, router: WebRouter, store: CaptureStore, allowFallback: Bool) {
        let handler: HTTPServer.Handler = { [weak store] request in
            // Read the library on the main actor, then do the file work off it.
            let library = await MainActor.run { () -> WebLibrary? in
                guard let store else { return nil }
                return WebLibrary(captures: store.captures, layout: store.layout)
            }
            guard let library else { return .text(500, "The library is unavailable.") }
            return router.respond(to: request, library: library)
        }
        do {
            let newServer = try HTTPServer(port: port, handler: handler)
            server = newServer
            newServer.start { [weak self, weak newServer] state, actualPort in
                guard let self, let newServer, self.server === newServer else { return }
                switch state {
                case .ready:
                    self.status = .on(address: LocalNetwork.address(), port: actualPort ?? port ?? 0)
                    ScreenAwake.hold("web")
                case .failed(let error):
                    newServer.stop()
                    self.server = nil
                    if allowFallback {
                        // The preferred port is taken: let the system choose another.
                        self.listen(on: nil, router: router, store: store, allowFallback: false)
                    } else {
                        self.status = .failed(error.localizedDescription)
                    }
                default:
                    break
                }
            }
        } catch {
            if allowFallback {
                listen(on: nil, router: router, store: store, allowFallback: false)
            } else {
                status = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        guard server != nil || status != .off else { return }
        server?.stop()
        server = nil
        status = .off
        accessCode = ""
        ScreenAwake.release("web")
    }

    /// Re-reads the device address, e.g. after joining Wi-Fi.
    func refreshAddress() {
        if case .on(_, let port) = status { status = .on(address: LocalNetwork.address(), port: port) }
    }

    /// Six characters from an alphabet without look-alikes (no 0/o, 1/l/i).
    static func makeAccessCode() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<6).map { _ in alphabet.randomElement(using: &generator)! })
    }

    static func qrCode(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

enum LocalNetwork {
    /// The device's IPv4 address on Wi-Fi (or wired LAN), if it has one.
    static func address() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }

        var candidates: [(name: String, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            // en* is Wi-Fi or Ethernet; skips cellular (pdp_ip*), VPN (utun*) and others.
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            // Self-assigned addresses mean "not really on a network".
            if !text.hasPrefix("169.254.") { candidates.append((name, text)) }
        }
        return (candidates.first { $0.name == "en0" } ?? candidates.first)?.address
    }
}
