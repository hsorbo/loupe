import Foundation
import Network

nonisolated struct HTTPRequest: Sendable {
    let method: String
    let path: String
    /// Header names are lowercased.
    let headers: [String: String]
    let body: Data
}

nonisolated struct HTTPResponse: Sendable {
    var status: Int
    var headers: [(String, String)] = []
    var body = Data()

    static func json(_ body: Data, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "application/json")], body: body)
    }

    static func text(_ status: Int, _ message: String, headers: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")] + headers,
                     body: Data((message + "\n").utf8))
    }
}

/// A minimal HTTP/1.1 server on the loopback interface, for local MCP clients.
/// Requests must name a loopback `Host`, and browser requests (any `Origin`)
/// are refused, so web pages cannot reach it through DNS rebinding.
nonisolated final class LocalHTTPServer: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case starting
        case listening
        case failed(String)
        case stopped
    }

    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    static let maxBody = 1 << 20
    private static let maxHeader = 16 << 10

    let port: UInt16
    private let handler: Handler
    private let onState: @Sendable (State) -> Void
    private let queue = DispatchQueue(label: "mcp.http")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(port: UInt16, handler: @escaping Handler, onState: @escaping @Sendable (State) -> Void) {
        self.port = port
        self.handler = handler
        self.onState = onState
    }

    func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            onState(.starting)
            do {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
                parameters.allowLocalEndpointReuse = true
                let listener = try NWListener(using: parameters)
                listener.stateUpdateHandler = { [weak self] state in self?.listenerChanged(state) }
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.start(queue: queue)
                self.listener = listener
            } catch {
                onState(.failed(error.localizedDescription))
            }
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            connections.values.forEach { $0.cancel() }
            connections = [:]
            onState(.stopped)
        }
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            onState(.listening)
        case .failed(let error):
            listener?.cancel()
            listener = nil
            onState(.failed(Self.describe(error)))
        case .waiting(let error):
            onState(.failed(Self.describe(error)))
        default:
            break
        }
    }

    private static func describe(_ error: NWError) -> String {
        if case .posix(.EADDRINUSE) = error { return "The port is in use by another program" }
        return error.localizedDescription
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.connections[id] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            process(connection, buffer + (data ?? Data()), peerClosed: isComplete)
        }
    }

    /// Answer every complete request in `buffer`, one at a time, then read more.
    private func process(_ connection: NWConnection, _ buffer: Data, peerClosed: Bool) {
        var rest = buffer
        switch Self.parse(&rest, port: port) {
        case .incomplete:
            if peerClosed { connection.cancel() } else { receive(on: connection, buffer: rest) }
        case .invalid(let response):
            send(response, on: connection, close: true)
        case .request(let request, let keepAlive):
            let handler = handler
            let remaining = rest
            Task {
                let response = await handler(request)
                self.queue.async {
                    let close = !keepAlive || peerClosed
                    self.send(response, on: connection, close: close)
                    if !close { self.process(connection, remaining, peerClosed: false) }
                }
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection, close: Bool) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: \(close ? "close" : "keep-alive")\r\n\r\n"
        connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in
            if close { connection.cancel() }
        })
    }

    // MARK: Parsing

    private enum Parsed {
        case incomplete
        case invalid(HTTPResponse)
        case request(HTTPRequest, keepAlive: Bool)
    }

    /// Take one request off the front of `buffer`.
    private static func parse(_ buffer: inout Data, port: UInt16) -> Parsed {
        guard let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHeader ? .invalid(.text(431, "Request headers too large")) : .incomplete
        }
        guard end.lowerBound <= maxHeader else { return .invalid(.text(431, "Request headers too large")) }
        let lines = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            .components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ")
        guard requestLine.count == 3 else { return .invalid(.text(400, "Bad request")) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(.text(400, "Bad header")) }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil {
            return .invalid(.text(501, "Chunked requests are not supported"))
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return .invalid(.text(400, "Bad Content-Length")) }
        guard length <= maxBody else { return .invalid(.text(413, "Request too large")) }
        let bodyStart = end.upperBound
        guard buffer.count - (bodyStart - buffer.startIndex) >= length else { return .incomplete }
        let body = Data(buffer[bodyStart..<bodyStart + length])
        buffer = Data(buffer[(bodyStart + length)...])

        let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            return .invalid(.text(403, "Host not allowed"))
        }
        guard headers["origin"] == nil else { return .invalid(.text(403, "Browser requests are not allowed")) }

        let version = String(requestLine[2])
        let connection = headers["connection"]?.lowercased()
        let keepAlive = version == "HTTP/1.1" ? connection != "close" : connection == "keep-alive"
        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return .request(HTTPRequest(method: String(requestLine[0]), path: path, headers: headers, body: body),
                        keepAlive: keepAlive)
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Content Too Large"
        case 415: "Unsupported Media Type"
        case 431: "Request Header Fields Too Large"
        case 501: "Not Implemented"
        default: "Status"
        }
    }
}
