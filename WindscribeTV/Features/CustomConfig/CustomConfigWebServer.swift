//
//  CustomConfigWebServer.swift
//  WindscribeTV
//
//  Minimal LAN-only HTTP server used to import a custom WireGuard (.conf)
//  configuration onto the Apple TV, which has no document picker.
//  Implemented directly on Network.framework (NWListener) so the project
//  needs no new package dependencies.
//

import Foundation
import Network

/// Returns this device's primary LAN IPv4 address (Wi-Fi en0 / Ethernet en1).
enum LocalNetworkAddress {
    static func ipv4Address() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ifptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ifptr.pointee
            guard let ifaAddr = interface.ifa_addr, ifaAddr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            guard name == "en0" || name == "en1" else { continue }
            var addr = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(ifaAddr,
                        socklen_t(ifaAddr.pointee.sa_len),
                        &addr, socklen_t(addr.count),
                        nil, socklen_t(0), NI_NUMERICHOST)
            address = String(cString: addr)
            if name == "en0" { break }
        }
        return address
    }
}

final class CustomConfigWebServer {
    /// Called on a background queue when a config is posted.
    /// The handler must invoke the completion with (success, message) so the
    /// server can render the result into the browser response page.
    typealias ImportHandler = (_ name: String, _ configText: String, _ completion: @escaping (Bool, String) -> Void) -> Void

    var onImport: ImportHandler?

    let port: UInt16

    private let queue = DispatchQueue(label: "com.windscribe.tv.customconfig.webserver")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    private static let maxRequestBytes = 512 * 1024

    init(port: UInt16 = 18080) {
        self.port = port
    }

    func start() throws {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.listener = nil
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            self.connections.values.forEach { $0.cancel() }
            self.connections.removeAll()
        }
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.connections.removeValue(forKey: ObjectIdentifier(connection))
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data = data { buffer.append(data) }

            if let request = Self.parseRequest(from: buffer) {
                self.handle(request, on: connection)
                return
            }
            if isComplete || error != nil || buffer.count > Self.maxRequestBytes {
                self.respond(on: connection, status: "400 Bad Request", body: Self.page(title: "Bad request", message: "The request could not be read."))
                return
            }
            self.receive(connection, buffer: buffer)
        }
    }

    // MARK: - Request parsing

    private struct Request {
        let method: String
        let path: String
        let body: Data
    }

    /// Returns nil while the request (headers + Content-Length body) is incomplete.
    private static func parseRequest(from data: Data) -> Request? {
        let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = data.range(of: headerTerminator) else { return nil }
        let headerData = data.subdata(in: 0..<headerRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2 else { return nil }

        var contentLength = 0
        for line in lines.dropFirst() where line.lowercased().hasPrefix("content-length:") {
            contentLength = Int(String(line.dropFirst("content-length:".count)).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let bodyStart = headerRange.upperBound
        guard data.count - bodyStart >= contentLength else { return nil }
        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
        return Request(method: parts[0], path: parts[1], body: body)
    }

    private func handle(_ request: Request, on connection: NWConnection) {
        switch (request.method, request.path) {
        case ("GET", "/"):
            respond(on: connection, status: "200 OK", body: Self.formPage())
        case ("POST", "/import"):
            let fields = Self.parseFormURLEncoded(request.body)
            let name = (fields["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let configText = fields["config"] ?? ""
            guard let onImport = onImport else {
                respond(on: connection, status: "503 Service Unavailable", body: Self.page(title: "Not ready", message: "The import screen is not ready to receive a config."))
                return
            }
            onImport(name, configText) { [weak self] success, message in
                self?.respond(on: connection,
                              status: success ? "200 OK" : "400 Bad Request",
                              body: Self.page(title: success ? "Config imported" : "Import failed", message: message))
            }
        default:
            respond(on: connection, status: "404 Not Found", body: Self.page(title: "Not found", message: "Open the address shown on the TV."))
        }
    }

    private func respond(on connection: NWConnection, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(bodyData.count)\r\n"
            + "Connection: close\r\n"
            + "\r\n"
        var response = Data(header.utf8)
        response.append(bodyData)
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            self?.connections.removeValue(forKey: ObjectIdentifier(connection))
        })
    }

    // MARK: - Form decoding

    /// Parses an application/x-www-form-urlencoded body.
    /// '+' means space in form encoding and must be converted *before*
    /// percent-decoding, so a literal "%2B" in the payload survives as '+'.
    static func parseFormURLEncoded(_ body: Data) -> [String: String] {
        guard let text = String(data: body, encoding: .utf8) else { return [:] }
        var fields: [String: String] = [:]
        for pair in text.components(separatedBy: "&") where !pair.isEmpty {
            let parts = pair.components(separatedBy: "=")
            let key = formDecode(parts[0])
            let value = parts.count > 1 ? formDecode(parts.dropFirst().joined(separator: "=")) : ""
            fields[key] = value
        }
        return fields
    }

    private static func formDecode(_ value: String) -> String {
        let plusAsSpace = value.replacingOccurrences(of: "+", with: " ")
        return plusAsSpace.removingPercentEncoding ?? plusAsSpace
    }

    // MARK: - HTML

    private static func formPage() -> String {
        """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"><title>Windscribe TV - Add Custom Config</title>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>body{font-family:-apple-system,sans-serif;margin:2em;max-width:44em}
        textarea{width:100%;height:16em;font-family:monospace}input[type=text]{width:100%;padding:.4em}
        button{font-size:1.1em;padding:.5em 1.2em;margin-top:1em}</style></head>
        <body><h1>Add Custom WireGuard Config</h1>
        <p>Paste the contents of your WireGuard <code>.conf</code> file below, give it a name, and tap Import. It will appear under Custom Config in the Windscribe TV server list.</p>
        <form method="post" action="/import">
        <p><label>Config name<br><input type="text" name="name" placeholder="e.g. My Server" required></label></p>
        <p><label>WireGuard config (.conf contents)<br><textarea name="config" placeholder="[Interface]&#10;PrivateKey = ...&#10;Address = ...&#10;&#10;[Peer]&#10;PublicKey = ...&#10;Endpoint = ..." required></textarea></label></p>
        <button type="submit">Import to Apple TV</button>
        </form></body></html>
        """
    }

    private static func page(title: String, message: String) -> String {
        """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"><title>\(escapeHTML(title))</title>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>body{font-family:-apple-system,sans-serif;margin:2em;max-width:44em}</style></head>
        <body><h1>\(escapeHTML(title))</h1><p>\(escapeHTML(message))</p>
        <p><a href="/">Import another config</a></p></body></html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
