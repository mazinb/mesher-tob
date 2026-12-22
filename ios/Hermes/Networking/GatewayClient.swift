import Foundation

/// JSON-RPC 2.0 client for the Hermes gateway socket (`/api/ws`), the same
/// transport the official Hermes Webapp and Desktop use (NousResearch/hermes-agent,
/// `tui_gateway/ws.py`). Newline-delimited JSON frames both ways:
///
///   client → server  {"jsonrpc":"2.0","id":N,"method":"profiles.list","params":{…}}
///   server → client  {"jsonrpc":"2.0","id":N,"result":{…}}               (response)
///                    {"jsonrpc":"2.0","method":"event","params":{"type":…,"session_id":…,"payload":{…}}}
///                    {"jsonrpc":"2.0","id":"…","method":"approval","params":{…}}   (server request, legacy wire)
///
/// When `gateway.ready` advertises `session_authority`, session verbs use the
/// canonical wire (request ids, execution generations, prompt events).
@MainActor
final class GatewayClient {
    enum State: Equatable { case idle, connecting, ready, closed(String) }

    struct Event {
        let type: String
        let sessionID: String?
        let payload: JSONValue
        let generation: Int?
        let profile: String?
    }

    struct ServerRequest {
        let id: JSONValue
        let method: String
        let params: JSONValue
    }

    struct RPCError: LocalizedError {
        let code: Int
        let message: String
        var errorDescription: String? { message }
        var isAuth: Bool { code == 401 || code == 4401 || message.lowercased().contains("unauthor") }
    }

    private(set) var state: State = .idle { didSet { onState?(state) } }
    private(set) var canonical = false

    var onEvent: ((Event) -> Void)?
    var onServerRequest: ((ServerRequest) -> Void)?
    var onState: ((State) -> Void)?

    private let urlSession: URLSession
    private var socket: URLSessionWebSocketTask?
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var connectionGeneration = 0
    private var readySeen = false

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60 * 60
        cfg.waitsForConnectivity = false
        urlSession = URLSession(configuration: cfg)
    }

    // MARK: Connection

    func connect(baseURL: URL, accessToken: String) async throws {
        disconnect(reason: "reconnecting")
        readySeen = false
        connectionGeneration += 1
        let generation = connectionGeneration
        state = .connecting

        var comps = URLComponents(url: baseURL.appendingPathComponent("api/ws"), resolvingAgainstBaseURL: false)!
        comps.scheme = (comps.scheme == "https") ? "wss" : "ws"
        comps.queryItems = [URLQueryItem(name: "token", value: accessToken)]
        guard let url = comps.url else { throw RPCError(code: -1, message: "Invalid server address") }

        let ws = urlSession.webSocketTask(with: url)
        ws.maximumMessageSize = 64 * 1024 * 1024
        socket = ws
        ws.resume()
        receiveTask = Task { [weak self] in await self?.receiveLoop(ws, generation: generation) }

        // The gateway's first frame is `gateway.ready`.
        try await waitForReady(timeout: 20)

        // Tell the gateway we answer server→client requests (approval, clarify)
        // and who we are (attribution only; `mobile` is a known client kind).
        _ = try await request("client.capabilities", ["server_requests": true])
        _ = try? await request("client.capabilities",
                               ["client": ["name": "hermes-ios", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown", "kind": "mobile"]])
        guard generation == connectionGeneration, socket != nil else { throw CancellationError() }
        state = .ready
        startPinging(generation: generation)
    }

    private func waitForReady(timeout: TimeInterval) async throws {
        if readySeen { return }
        let generation = connectionGeneration
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if readySeen { cont.resume(); return }
            readyWaiter = cont
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self, generation == self.connectionGeneration, let waiter = self.readyWaiter else { return }
                self.readyWaiter = nil
                waiter.resume(throwing: RPCError(code: -1, message:
                    "The Hermes gateway didn't answer. Check the address and that the Webapp is running."))
            }
        }
    }

    func disconnect(reason: String = "closed") {
        connectionGeneration += 1
        pingTask?.cancel(); pingTask = nil
        receiveTask?.cancel(); receiveTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        failAll(RPCError(code: -2, message: "Connection \(reason)"))
        if state != .idle { state = .closed(reason) }
    }

    private func failAll(_ error: Error) {
        let waiters = pending
        pending = [:]
        waiters.values.forEach { $0.resume(throwing: error) }
        readyWaiter?.resume(throwing: error)
        readyWaiter = nil
    }

    private func startPinging(generation: Int) {
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, self.connectionGeneration == generation, self.state == .ready else { return }
                _ = try? await self.request("ping", [:], timeout: 10)
            }
        }
    }

    // MARK: Requests

    @discardableResult
    func request(_ method: String, _ params: [String: Any], timeout: TimeInterval = 120) async throws -> JSONValue {
        guard let socket else { throw RPCError(code: -2, message: "Not connected to Hermes") }
        let id = nextID
        nextID += 1
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: frame)
        let text = String(decoding: data, as: UTF8.self) + "\n"

        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            socket.send(.string(text)) { [weak self] error in
                guard let error else { return }
                Task { @MainActor in
                    if let c = self?.pending.removeValue(forKey: id) { c.resume(throwing: error) }
                }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                if let c = self?.pending.removeValue(forKey: id) {
                    c.resume(throwing: RPCError(code: -3, message: "\(method) timed out"))
                }
            }
        }
    }

    /// Answer a server→client request (legacy wire: approval / clarify).
    func respond(to id: JSONValue, result: [String: Any]) {
        guard let socket else { return }
        var frame: [String: Any] = ["jsonrpc": "2.0", "result": result]
        switch id {
        case .number(let n): frame["id"] = Int(n)
        case .string(let s): frame["id"] = s
        default: return
        }
        if let data = try? JSONSerialization.data(withJSONObject: frame) {
            socket.send(.string(String(decoding: data, as: UTF8.self) + "\n")) { _ in }
        }
    }

    func refuse(_ id: JSONValue, method: String) {
        guard let socket else { return }
        var frame: [String: Any] = ["jsonrpc": "2.0",
                                    "error": ["code": -32601, "message": "Hermes for iOS can't answer \(method)"]]
        switch id {
        case .number(let n): frame["id"] = Int(n)
        case .string(let s): frame["id"] = s
        default: return
        }
        if let data = try? JSONSerialization.data(withJSONObject: frame) {
            socket.send(.string(String(decoding: data, as: UTF8.self) + "\n")) { _ in }
        }
    }

    // MARK: Receiving

    private func receiveLoop(_ ws: URLSessionWebSocketTask, generation: Int) async {
        while !Task.isCancelled {
            do {
                let message = try await ws.receive()
                let text: String
                switch message {
                case .string(let s): text = s
                case .data(let d): text = String(decoding: d, as: UTF8.self)
                @unknown default: continue
                }
                guard connectionGeneration == generation else { return }
                for line in text.split(whereSeparator: \.isNewline) where !line.isEmpty {
                    if let frame = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) {
                        handle(frame)
                    }
                }
            } catch {
                guard connectionGeneration == generation else { return }
                let closeReason = ws.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let code = ws.closeCode.rawValue
                // A dead session token is refused at the WS upgrade with HTTP
                // 401 — URLSession reports that as a transport failure, not a
                // close code, so read the upgrade response: 401/403 is auth.
                let httpStatus = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
                let message: String
                if code == 1008 || code == 4401 || code == 4403 || httpStatus == 401 || httpStatus == 403 || closeReason.lowercased().contains("auth") {
                    message = "auth"
                } else {
                    message = closeReason.isEmpty ? error.localizedDescription : closeReason
                }
                socket = nil
                failAll(RPCError(code: message == "auth" ? 4401 : -2, message: message == "auth"
                                 ? "Your sign-in was refused. Sign in again." : message))
                state = .closed(message)
                return
            }
        }
    }

    private func handle(_ frame: JSONValue) {
        let method = frame["method"]?.string
        let id = frame["id"]

        // Response to one of our requests
        if method == nil, let id, case .number(let n) = id {
            guard let cont = pending.removeValue(forKey: Int(n)) else { return }
            if let err = frame["error"] {
                cont.resume(throwing: RPCError(code: Int(err["code"]?.double ?? -1),
                                               message: err["message"]?.string ?? "Hermes refused the request"))
            } else {
                cont.resume(returning: frame["result"] ?? .null)
            }
            return
        }

        if method == "event", let params = frame["params"] {
            let type = params["type"]?.string ?? ""
            let payload = params["payload"] ?? .null
            let gen = params["execution_generation"]?.double ?? payload["execution_generation"]?.double
            if type == "gateway.ready" {
                canonical = payload["session_authority"]?.bool ?? false
                readySeen = true
                readyWaiter?.resume()
                readyWaiter = nil
            }
            onEvent?(Event(type: type, sessionID: params["session_id"]?.string, payload: payload,
                           generation: gen.map { Int($0) }, profile: params["profile"]?.string ?? payload["profile"]?.string))
            return
        }

        if let method, let id {
            onServerRequest?(ServerRequest(id: id, method: method, params: frame["params"] ?? .null))
        }
    }
}
