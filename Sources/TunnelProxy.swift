import Foundation
import Network

/// Serves a tunnel's `*.domain` rule on 127.0.0.1. A request for `dashboard--feat-a.domain` goes to Yerd as
/// `dashboard.feat-a.test`, and local hosts in the response (redirects, cookies, page text) become public ones,
/// so a worktree works through the tunnel without changing its `.env`. Hosts that no connected worktree serves
/// go to the person's own rule for `*.domain`, or get a 404.
final class TunnelProxy {
    private let queue = DispatchQueue(label: "Hiterminal.tunnel.proxy")
    private var listener: NWListener?
    private var map = TunnelMap(domain: "", tld: "test")
    private var fallback: URL?
    private var exchanges: [ObjectIdentifier: Exchange] = [:]

    /// Starts listening on a free loopback port and reports it on the main queue.
    func start(_ completion: @escaping (Result<Int, Error>) -> Void) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do { listener = try NWListener(using: parameters) } catch { return completion(.failure(error)) }
        var reported = false
        listener.stateUpdateHandler = { [weak listener] state in
            let result: Result<Int, Error>?
            switch state {
            case .ready: result = listener?.port.map { .success(Int($0.rawValue)) }
            case .failed(let error): result = .failure(error)
            default: result = nil
            }
            guard let result, !reported else { return }
            reported = true
            DispatchQueue.main.async { completion(result) }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        self.listener = listener
        listener.start(queue: queue)
    }

    /// Changes which worktrees the proxy serves. Requests already under way finish with the old map.
    func update(map: TunnelMap, fallback: URL?) {
        queue.async { self.map = map; self.fallback = fallback }
    }

    func stop() {
        queue.async {
            self.listener?.cancel(); self.listener = nil
            for exchange in self.exchanges.values { exchange.finish() }
            self.exchanges = [:]
        }
    }

    private func accept(_ connection: NWConnection) {
        let exchange = Exchange(client: connection, map: map, fallback: fallback, queue: queue)
        let id = ObjectIdentifier(exchange)
        exchanges[id] = exchange
        exchange.onFinish = { [weak self] in self?.exchanges[id] = nil }
        exchange.start()
    }
}

/// One request through the proxy: from cloudflared to Yerd and back.
private final class Exchange {
    let client: NWConnection
    var origin: NWConnection?
    let map: TunnelMap
    let fallback: URL?
    let queue: DispatchQueue
    var onFinish: (() -> Void)?
    private var buffer = Data()
    private var method = ""
    private var finished = false
    /// Set once response bytes reach cloudflared; an error after that can only end the connection.
    private var responding = false
    private static let headLimit = 64 * 1024
    private static let bodyLimit = 16 * 1024 * 1024

    init(client: NWConnection, map: TunnelMap, fallback: URL?, queue: DispatchQueue) {
        self.client = client; self.map = map; self.fallback = fallback; self.queue = queue
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.finish() }
            if case .cancelled = state { self?.finish() }
        }
        client.start(queue: queue)
        readRequestHead()
    }

    func finish() {
        guard !finished else { return }
        finished = true
        client.cancel(); origin?.cancel()
        onFinish?(); onFinish = nil
    }

    // MARK: Request

    private func readRequestHead() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.finished else { return }
            if let data { self.buffer.append(data) }
            if let end = HTTPHead.end(in: self.buffer) {
                let head = self.buffer.subdata(in: 0..<(end - 4))
                let rest = self.buffer.subdata(in: end..<self.buffer.count)
                self.buffer = Data()
                return self.handle(head, rest: rest)
            }
            if self.buffer.count > Self.headLimit || done || error != nil {
                return self.respond(400, "Bad request")
            }
            self.readRequestHead()
        }
    }

    private func handle(_ raw: Data, rest: Data) {
        guard let head = HTTPHead(raw), let hostField = head.value("Host") else { return respond(400, "Bad request") }
        method = head.startLine.split(separator: " ").first.map(String.init) ?? ""
        let host = hostField.split(separator: ":").first.map { $0.lowercased() } ?? ""
        if let route = map.route(host) {
            let request = HTTPHead.localRequest(head, host: route.host, map: map)
            connect(host: "127.0.0.1", port: route.secure ? 443 : 80, serverName: route.secure ? route.host : nil)
            origin?.send(content: request.data + rest, completion: .contentProcessed { [weak self] error in
                if error != nil { self?.respond(502, "Could not reach Yerd for \(route.host)") }
            })
            pumpClient()
            readResponseHead()
        } else if let fallback, let scheme = fallback.scheme?.lowercased(), let target = fallback.host,
                  TunnelMap.matches(host, "*." + map.domain) {
            let secure = scheme == "https"
            connect(host: target, port: fallback.port ?? (secure ? 443 : 80), serverName: secure ? host : nil)
            origin?.send(content: raw + Data("\r\n\r\n".utf8) + rest, completion: .contentProcessed { _ in })
            pumpClient()
            pumpOrigin()
        } else {
            respond(404, "No Hiterminal worktree is connected at \(host).")
        }
    }

    private func connect(host: String, port: Int, serverName: String?) {
        let parameters: NWParameters
        if let serverName {
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            sec_protocol_options_set_tls_server_name(options, serverName)
            sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
            // The connection only ever goes to Yerd on this Mac, whose certificates come from its own local CA.
            sec_protocol_options_set_verify_block(options, { _, _, complete in complete(true) }, queue)
            parameters = NWParameters(tls: tls, tcp: .init())
        } else {
            parameters = .tcp
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: UInt16(clamping: port)),
                                      using: parameters)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.finished else { return }
            // A refused connection waits for the network to change; for a local origin that means it is down.
            switch state {
            case .failed, .waiting: self.respond(502, "Could not reach \(host):\(port)")
            default: break
            }
        }
        origin = connection
        connection.start(queue: queue)
    }

    /// Passes the rest of the request (a body, or WebSocket frames) to the origin.
    private func pumpClient() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty { self.origin?.send(content: data, completion: .contentProcessed { _ in }) }
            // cloudflared closes its side only when it gives up on the request.
            if done || error != nil { return self.finish() }
            self.pumpClient()
        }
    }

    // MARK: Response

    private func readResponseHead() {
        origin?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.finished else { return }
            if let data { self.buffer.append(data) }
            while let end = HTTPHead.end(in: self.buffer) {
                guard let head = HTTPHead(self.buffer.subdata(in: 0..<(end - 4))), let status = head.status else {
                    return self.respond(502, "Yerd sent an invalid response")
                }
                let rest = self.buffer.subdata(in: end..<self.buffer.count)
                let public_ = HTTPHead.publicResponse(head, map: self.map)
                self.responding = true
                if status >= 100 && status < 200 && status != 101 {
                    self.client.send(content: public_.data, completion: .contentProcessed { _ in })
                    self.buffer = rest
                    continue
                }
                self.buffer = Data()
                if status == 101 {
                    self.client.send(content: public_.data + rest, completion: .contentProcessed { _ in })
                    return self.pumpOrigin()
                }
                let bodyless = self.method == "HEAD" || status == 204 || status == 304
                if !bodyless && head.hasRewritableBody {
                    return self.collectBody(head: public_, received: rest, ended: done)
                }
                var out = public_
                out.set("Connection", "close")
                self.client.send(content: out.data + rest, completion: .contentProcessed { _ in })
                return done ? self.closeClient() : self.pumpOrigin()
            }
            if self.buffer.count > Self.headLimit || done || error != nil {
                return self.respond(502, "Yerd closed the connection without a response")
            }
            self.readResponseHead()
        }
    }

    /// Reads the whole body (the origin closes after it, since the request asked for that), then rewrites hosts.
    private func collectBody(head: HTTPHead, received: Data, ended: Bool) {
        var body = received
        func deliver() {
            var out = head
            var content = body
            let chunked = head.value("Transfer-Encoding")?.lowercased().contains("chunked") == true
            if chunked, let decoded = HTTPHead.dechunk(body) { content = decoded; out.remove("Transfer-Encoding") }
            else if chunked { return send(head, body, close: true) }
            if let length = head.value("Content-Length").flatMap(Int.init), length < content.count { content = content.prefix(length) }
            if let text = String(data: content, encoding: .utf8) { content = Data(map.toPublic(text).utf8) }
            out.set("Content-Length", String(content.count))
            out.set("Connection", "close")
            send(out, content, close: true)
        }
        func step() {
            origin?.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, done, error in
                guard let self, !self.finished else { return }
                if let data { body.append(data) }
                if body.count > Self.bodyLimit {
                    var out = head; out.set("Connection", "close")
                    self.client.send(content: out.data + body, completion: .contentProcessed { _ in })
                    return self.pumpOrigin()
                }
                if done || error != nil { return deliver() }
                // A body with a known length is complete before the origin closes.
                if let length = head.value("Content-Length").flatMap(Int.init), body.count >= length { return deliver() }
                step()
            }
        }
        if ended { return deliver() }
        if let length = head.value("Content-Length").flatMap(Int.init), body.count >= length { return deliver() }
        step()
    }

    /// Passes the origin's bytes through unchanged until it closes.
    private func pumpOrigin() {
        origin?.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, done, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty { self.responding = true; self.client.send(content: data, completion: .contentProcessed { _ in }) }
            if !self.responding && (done || error != nil) { return self.respond(502, "The origin closed the connection without a response") }
            if done || error != nil { return self.closeClient() }
            self.pumpOrigin()
        }
    }

    private func send(_ head: HTTPHead, _ body: Data, close: Bool) {
        client.send(content: head.data + body, completion: .contentProcessed { _ in })
        if close { closeClient() }
    }

    private func respond(_ status: Int, _ message: String) {
        guard !finished else { return }
        if responding { return finish() }
        responding = true
        let reason = [400: "Bad Request", 404: "Not Found", 502: "Bad Gateway"][status] ?? "Error"
        let body = Data((message + "\n").utf8)
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        client.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in })
        closeClient()
    }

    private func closeClient() {
        client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.finish()
        })
    }
}
