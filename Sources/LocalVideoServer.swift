import Foundation
import Network
import UIKit
import CoreImage.CIFilterBuiltins

/// Mini server web sull'iPhone: l'ospite inquadra il QR e scarica il video
/// (solo se il suo telefono è sulla stessa rete Wi‑Fi o sull'hotspot di questo iPhone).
final class LocalVideoServer: ObservableObject {
    @Published var urlString: String?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "booth.http")
    private var fileURL: URL?
    private let portNumber: UInt16 = 8080

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: portNumber)!)
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.start(queue: queue)
            listener = l
        } catch {
            print("Server HTTP non avviato: \(error)")
        }
    }

    /// Imposta il video da distribuire e aggiorna l'indirizzo del QR
    func serve(_ file: URL) {
        queue.async { self.fileURL = file }
        if let ip = Self.localIP() {
            urlString = "http://\(ip):\(portNumber)/"
        } else {
            urlString = nil
        }
    }

    // MARK: - HTTP

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
            guard let self = self, error == nil, let data = data else { conn.cancel(); return }
            let request = String(decoding: data, as: UTF8.self)
            let lines = request.components(separatedBy: "\r\n")
            let parts = (lines.first ?? "").split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : "/"

            var range: String?
            for l in lines where l.lowercased().hasPrefix("range:") {
                range = l.dropFirst(6).trimmingCharacters(in: .whitespaces)
            }

            switch path {
            case "/video.mp4":
                self.sendFile(conn, range: range, attachment: false)
            case "/download.mp4":
                self.sendFile(conn, range: nil, attachment: true)
            default:
                self.send(conn, status: "200 OK", type: "text/html; charset=utf-8", body: self.page())
            }
        }
    }

    private func page() -> Data {
        let html = """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Il tuo video</title>
        <style>
        body{margin:0;background:#000;color:#fff;font-family:-apple-system,sans-serif;text-align:center}
        video{width:100%;max-height:80vh}
        a{display:inline-block;margin:16px;padding:14px 24px;background:#e53935;color:#fff;
        border-radius:10px;text-decoration:none;font-weight:bold}
        </style></head>
        <body><video src="/video.mp4" controls autoplay loop muted playsinline></video><br>
        <a href="/download.mp4" download>Scarica il video</a></body></html>
        """
        return Data(html.utf8)
    }

    private func send(_ conn: NWConnection, status: String, type: String, body: Data, extra: String = "") {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Accept-Ranges: bytes\r\n\(extra)Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendFile(_ conn: NWConnection, range: String?, attachment: Bool) {
        guard let file = fileURL, let all = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            send(conn, status: "404 Not Found", type: "text/plain", body: Data("Nessun video".utf8))
            return
        }
        let disposition = attachment ? "Content-Disposition: attachment; filename=\"video.mp4\"\r\n" : ""
        // Safari ha bisogno delle richieste a intervalli (Range) per riprodurre i video
        if let r = range, let (s, e) = Self.parseRange(r, size: all.count) {
            send(conn, status: "206 Partial Content", type: "video/mp4",
                 body: all.subdata(in: s..<(e + 1)),
                 extra: "Content-Range: bytes \(s)-\(e)/\(all.count)\r\n" + disposition)
        } else {
            send(conn, status: "200 OK", type: "video/mp4", body: all, extra: disposition)
        }
    }

    private static func parseRange(_ header: String, size: Int) -> (Int, Int)? {
        guard header.hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard spec.count == 2, let start = Int(spec[0]) else { return nil }
        let end = Int(spec[1]) ?? (size - 1)
        guard start <= end, start < size else { return nil }
        return (start, min(end, size - 1))
    }

    // MARK: - Indirizzo IP locale

    static func localIP() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var found: [String: String] = [:]
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                        nil, 0, NI_NUMERICHOST)
            found[name] = String(cString: host)
        }
        // en0 = Wi‑Fi, bridge100 = hotspot personale
        return found["en0"] ?? found["bridge100"]
    }
}

enum QRCode {
    static func image(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
