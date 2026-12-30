#if os(macOS)
import Foundation
import Network
import Observation
import Security

/// Local HTTP API for other programs on this Mac, such as a coding agent: hand an open project's
/// built-in agent a request and wait for its answer, or call its tools directly. With several
/// projects open, a request acts on the one in front unless it names another (`?project=`).
///
/// Reachability: bound to 127.0.0.1 only. Every request needs `Authorization: Bearer <token>`; the
/// URL and token are in `~/Library/Application Support/Traces/agent.json` (mode 0600, so only this
/// user's processes can read it). Requests with an `Origin` header are refused, so web pages can't
/// drive it. Writes land on the agent branch, which the person reviews in the app, same as the
/// built-in agent's.
@Observable @MainActor
final class AgentAPI {
    static let shared = AgentAPI()
    static let defaultPort: UInt16 = 47617

    private(set) var url: String?
    private(set) var lastError: String?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var token = ""

    nonisolated static var credentialsFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Traces/agent.json")
    }

    /// A one-liner to try it with.
    static let example = """
    F=~/Library/Application\\ Support/Traces/agent.json
    curl -s "$(plutil -extract url raw -o - "$F")/v1/help" -H "Authorization: Bearer $(plutil -extract token raw -o - "$F")"
    """

    // MARK: Lifecycle

    /// The ports to try, in order; 0 is any free one.
    private static let ports: [UInt16] = [defaultPort, defaultPort + 1, defaultPort + 2, 0]

    func start() {
        guard listener == nil else { return }
        start(at: 0)
    }

    /// Listen on `ports[index]`, or the next one that can be opened. A port that is taken is often
    /// only reported once the listener has started (`failed`), which comes back here for the next.
    private func start(at index: Int) {
        for i in Self.ports.indices.dropFirst(index) {
            if let l = try? makeListener(index: i) { listener = l; return }
        }
        lastError = "Couldn't open a local port for the agent API."
    }

    private func failed(_ l: NWListener?, index: Int, error: NWError) {
        guard let l, listener === l else { return }
        l.cancel()
        listener = nil
        if url == nil, index + 1 < Self.ports.count {
            start(at: index + 1)
        } else {
            url = nil
            lastError = "Agent API stopped: \(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        url = nil
        try? FileManager.default.removeItem(at: Self.credentialsFile)
    }

    private func makeListener(index: Int) throws -> NWListener {
        let port = Self.ports[index]
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params)
        l.newConnectionHandler = { conn in
            conn.start(queue: .global(qos: .userInitiated))
            HTTPConnection(conn) { req in await AgentAPI.shared.handle(req) }.receive()
        }
        l.stateUpdateHandler = { [weak l] state in
            Task { @MainActor in
                switch state {
                case .ready:
                    guard let p = l?.port?.rawValue else { return }
                    AgentAPI.shared.ready(port: p)
                case .failed(let e):
                    AgentAPI.shared.failed(l, index: index, error: e)
                default: break
                }
            }
        }
        l.start(queue: .global(qos: .userInitiated))
        return l
    }

    private func ready(port: UInt16) {
        let u = "http://127.0.0.1:\(port)"
        url = u
        lastError = nil
        do { try writeCredentials(url: u) } catch { lastError = "Couldn't write \(Self.credentialsFile.path): \(error.localizedDescription)" }
    }

    /// Keeps the existing token across launches so agents that read it keep working.
    private func writeCredentials(url: String) throws {
        let file = Self.credentialsFile
        if token.isEmpty, let data = try? Data(contentsOf: file),
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let t = saved["token"] as? String, t.count >= 32 {
            token = t
        }
        if token.isEmpty {
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            token = bytes.map { String(format: "%02x", $0) }.joined()
        }
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let data = try JSONSerialization.data(withJSONObject: ["url": url, "token": token, "docs": "GET /v1/help"],
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let h = try FileHandle(forWritingTo: file)
        defer { try? h.close() }
        try h.truncate(atOffset: 0)
        try h.write(contentsOf: data)
    }

    // MARK: Requests

    func handle(_ req: HTTPRequest) async -> HTTPResponse {
        guard req.headers["origin"] == nil else { return .error(403, "Traces' agent API doesn't answer web pages.") }
        guard !token.isEmpty, req.headers["authorization"] == "Bearer \(token)" else {
            return .error(401, "Missing or wrong bearer token. It is in \(Self.credentialsFile.path).")
        }
        let path = req.path
        switch (req.method, path) {
        case ("GET", "/v1/help"), ("GET", "/"):
            return .json(Self.help)
        case ("GET", "/v1/status"):
            return .json(status(req))
        case ("GET", "/v1/tools"):
            let tools = (try? JSONSerialization.jsonObject(with: Data(toolsJson().utf8))) ?? []
            return .json(["tools": tools])
        case ("POST", let p) where p.hasPrefix("/v1/tools/"):
            return await callTool(String(p.dropFirst("/v1/tools/".count)), req)
        case ("GET", "/v1/agent"):
            guard let agent = session(req) else { return noProject(req) }
            return .json(turn(agent, req))
        case ("POST", "/v1/agent"):
            return await ask(req)
        case ("POST", "/v1/agent/cancel"):
            guard let agent = session(req) else { return noProject(req) }
            agent.cancel()
            return .json(["cancelled": agent.running])
        case ("POST", "/v1/agent/new"):
            guard let agent = session(req) else { return noProject(req) }
            // A board's running chat carries on behind the new one; the manager has one chat at a time.
            if let doc = document(req), !agent.isManager { doc.newChat() }
            else if agent.running { return .error(409, "The agent is busy; cancel it first.") }
            else { agent.newThread() }
            return .json(["ok": true])
        default:
            return .error(404, "No such endpoint: \(req.method) \(path). See GET /v1/help.")
        }
    }

    /// The project a request is about: the one it names (`?project=` or an `X-Traces-Project`
    /// header; an open project's name or folder path), else the one in front.
    private func document(_ req: HTTPRequest) -> DocumentModel? {
        let router = AppRouter.shared
        guard let wanted = req.project else { return router.document ?? router.documents.last }
        return router.documents.first { $0.url.standardizedFileURL.path == URL(fileURLWithPath: wanted).standardizedFileURL.path }
            ?? router.documents.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
    }

    /// Who answers `/v1/agent`: the manager when it is on (with or without a board open), else the
    /// project's own agent.
    private func session(_ req: HTTPRequest) -> AgentSession? {
        AppSettings.shared.managerEnabled ? .manager : document(req)?.agent
    }

    private func noProject(_ req: HTTPRequest) -> HTTPResponse {
        let open = AppRouter.shared.documents.map(\.name)
        guard let wanted = req.project, !open.isEmpty else { return .error(409, "No project is open in Traces. Open one first.") }
        return .error(404, "No open project called \(wanted). Open in Traces: \(open.joined(separator: ", ")).")
    }

    private func status(_ req: HTTPRequest) -> [String: Any] {
        let manager = AppSettings.shared.managerEnabled
        let open = AppRouter.shared.documents.map(\.name)
        guard let doc = document(req) else {
            var out: [String: Any] = ["project": NSNull(), "open": open, "agent_running": manager && AgentSession.manager.running, "manager": manager]
            if manager { out["agent_model"] = AgentSession.manager.modelLabel }
            return out
        }
        return [
            "manager": manager,
            "project": doc.name,
            "open": open,
            "path": doc.project.rootPath(),
            "branch": doc.branch,
            "agent_running": doc.agentBusy,
            "running_chats": doc.runningChats.sorted(),
            "agent_model": doc.agent.modelLabel,
            "pending_change": doc.pendingChange != nil,
            "components": doc.circuit.components.count,
            "drc": ["errors": doc.drcErrors, "warnings": doc.drcWarnings],
        ]
    }

    /// `POST /v1/agent {"message": "...", "wait": 600, "new_thread": false}`: runs a turn of the
    /// built-in agent, shown live in the app's agent panel, and returns its answer.
    private func ask(_ req: HTTPRequest) async -> HTTPResponse {
        guard var agent = session(req) else { return noProject(req) }
        let body = (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]) ?? [:]
        guard let message = (body["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
            return .error(400, "Send JSON like {\"message\": \"Add a status LED on GPIO2\"}.")
        }
        if body["new_thread"] as? Bool == true {
            // A board's running chat carries on; the new one runs beside it.
            if let doc = document(req), !agent.isManager { doc.newChat(); agent = doc.agent }
            else if agent.running { return .error(409, "The agent is already working on something; wait for it (GET /v1/agent) or cancel it.") }
            else { agent.newThread() }
        } else if agent.running {
            // Sent while it works: the agent gets it with its next step.
            agent.send(message)
            var out = turn(agent, req)
            out["queued"] = agent.queued
            out["note"] = "Queued: the agent reads it with its next step. Poll GET /v1/agent until running is false."
            return .json(out, status: 202)
        }
        let wait = min(max((body["wait"] as? NSNumber)?.doubleValue ?? 600, 0), 1800)
        agent.send(message)
        guard agent.running else { return .error(500, "The agent didn't start. Check the model and API key in Traces' Settings.") }
        let deadline = Date().addingTimeInterval(wait)
        while agent.running, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
        // The turn's last events reach the session in their own main-actor tasks; let them land.
        if !agent.running { try? await Task.sleep(for: .milliseconds(300)) }
        var out = turn(agent, req)
        if agent.running { out["note"] = "Still working. Poll GET /v1/agent until running is false." }
        return .json(out, status: agent.running ? 202 : 200)
    }

    /// The latest turn: the request, its tool calls and text, and whether it's still going.
    private func turn(_ agent: AgentSession, _ req: HTTPRequest) -> [String: Any] {
        let start = agent.items.lastIndex { $0.kind == .user }
        let items = start.map { Array(agent.items[$0...].dropFirst()) } ?? []
        let steps: [[String: Any]] = items.compactMap { i in
            switch i.kind {
            case .text: i.task == nil ? ["type": "text", "text": i.text] : ["type": "text", "text": i.text, "delegated": true]
            case .tool:
                // `delegated`: a step of the worker chat a manager's `delegate` call ran.
                i.task == nil ? ["type": "tool", "name": i.name, "args": i.args, "result": i.chip, "ok": i.ok, "running": i.running]
                    : ["type": "tool", "name": i.name, "args": i.args, "result": i.chip, "ok": i.ok, "running": i.running, "delegated": true]
            case .error: ["type": "error", "text": i.text]
            default: nil
            }
        }
        var out: [String: Any] = [
            "running": agent.running,
            "request": agent.lastRequest,
            "summary": agent.lastSummary,
            "steps": steps,
            "pending_change": document(req)?.pendingChange != nil,
        ]
        if let c = agent.total.cost { out["thread_cost_usd"] = c }
        return out
    }

    /// `POST /v1/tools/<name>` with the tool's arguments as the JSON body.
    private func callTool(_ name: String, _ req: HTTPRequest) async -> HTTPResponse {
        let body = req.body
        guard let doc = document(req), let host = doc.host else { return noProject(req) }
        guard !doc.agentBusy else { return .error(409, "The built-in agent is working on this project; wait for it or cancel it.") }
        let project = doc.project
        let args = String(decoding: body, as: UTF8.self)
        doc.flushTouchCommit()
        let out = await Task.detached(priority: .userInitiated) {
            coreCallTool(project, host, name, args)
        }.value
        doc.refreshPending()
        doc.refreshFiles()
        return HTTPResponse(status: 200, contentType: "application/json", body: Data(out.utf8))
    }

    static let help: [String: Any] = [
        "about": "Traces' local agent API. Requests act on a project open in Traces; writes go to an agent branch the person reviews in the app.",
        "project": "Each project has its own window, so several can be open. A request acts on the one in front; add ?project=<name or folder path> (or an X-Traces-Project header) to any endpoint to pick another. GET /v1/status lists them under open.",
        "auth": "Authorization: Bearer <token> from ~/Library/Application Support/Traces/agent.json",
        "endpoints": [
            "GET /v1/status": "the project (name, path, branch, DRC counts, whether its agent is busy) and the names of all open ones",
            "POST /v1/agent": "{message, wait?: seconds (default 600, max 1800), new_thread?: bool}: run a turn and return its answer; 202 with running: true if it outlasts wait. With the manager on (status.manager) this is the manager: it works with or without a project open, opens or creates boards itself and may delegate (those steps carry delegated: true). With it off, the open project's own agent",
            "GET /v1/agent": "the latest turn: request, steps (text and tool calls), summary, running",
            "POST /v1/agent/cancel": "stop the running turn",
            "POST /v1/agent/new": "start a new thread",
            "GET /v1/tools": "the tool registry: name, description, input_schema",
            "POST /v1/tools/<name>": "call one tool with its arguments as the JSON body; returns {text, is_error, chip, image_png?, document_pdf?}",
        ],
    ]
}

// MARK: - Minimal HTTP/1.1 (one request per connection)

struct HTTPRequest {
    var method: String
    var path: String
    var query: [String: String] = [:]
    var headers: [String: String]
    var body: Data

    /// The project the request names, if it names one.
    var project: String? {
        let p = query["project"] ?? headers["x-traces-project"]
        return p?.isEmpty == false ? p : nil
    }
}

struct HTTPResponse: Sendable {
    var status: Int
    var contentType: String
    var body: Data

    static func json(_ obj: Any, status: Int = 200) -> HTTPResponse {
        let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return HTTPResponse(status: status, contentType: "application/json", body: d + Data([0x0A]))
    }
    static func error(_ status: Int, _ message: String) -> HTTPResponse { .json(["error": message], status: status) }
}

private final class HTTPConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let handler: @Sendable (HTTPRequest) async -> HTTPResponse
    private var buffer = Data()
    private static let maxSize = 8 << 20

    init(_ conn: NWConnection, handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) {
        self.conn = conn
        self.handler = handler
    }

    func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, error in
            if let data { buffer.append(data) }
            if buffer.count > Self.maxSize { return send(.error(413, "Request too large")) }
            if let req = parse() {
                Task { [self] in send(await handler(req)) }
            } else if done || error != nil {
                conn.cancel()
            } else {
                receive()
            }
        }
    }

    /// A whole request once the headers and Content-Length bytes are in.
    private func parse() -> HTTPRequest? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = head.first?.split(separator: " ") ?? []
        guard first.count >= 2 else { return HTTPRequest(method: "", path: "", headers: [:], body: Data()) }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let c = line.firstIndex(of: ":") else { continue }
            headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let bodyStart = end.upperBound
        guard buffer.count - bodyStart >= length else { return nil }
        let target = String(first[1])
        let parts = target.split(separator: "?", maxSplits: 1)
        let path = parts.first.map(String.init) ?? target
        var query: [String: String] = [:]
        for pair in (parts.count > 1 ? parts[1] : "").split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let value = kv.count > 1 ? kv[1].replacingOccurrences(of: "+", with: " ") : ""
            query[String(kv[0])] = value.removingPercentEncoding ?? value
        }
        return HTTPRequest(method: String(first[0]), path: path, query: query, headers: headers,
                           body: Data(buffer[bodyStart..<bodyStart + length]))
    }

    private func send(_ r: HTTPResponse) {
        let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
                      404: "Not Found", 409: "Conflict", 413: "Payload Too Large", 500: "Internal Server Error"][r.status] ?? "Status"
        let head = "HTTP/1.1 \(r.status) \(reason)\r\nContent-Type: \(r.contentType)\r\nContent-Length: \(r.body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + r.body, completion: .contentProcessed { [conn] _ in conn.cancel() })
    }
}
#endif

#if os(macOS)
/// The core's `callTool`, under a name that doesn't clash with `AgentAPI.callTool`.
private func coreCallTool(_ project: Project, _ host: EngineHost, _ name: String, _ args: String) -> String {
    callTool(project: project, host: host, name: name, argsJson: args)
}
#endif
