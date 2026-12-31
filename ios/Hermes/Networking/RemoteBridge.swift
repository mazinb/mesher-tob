import Foundation
import UIKit

struct RemoteHost: Identifiable, Equatable {
    let id: String
    let label: String
    var face: String
    var ready: Bool
    var cwd: String
}

enum RemoteBridgeError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

enum RemoteBridge {
    static var baseURL: URL {
        let raw = Bundle.main.object(forInfoDictionaryKey: "RemoteBridgeURL") as? String
        return URL(string: raw?.isEmpty == false ? raw! : "http://192.168.1.113:8792")!
    }

    static var token: String {
        (Bundle.main.object(forInfoDictionaryKey: "RemoteBridgeToken") as? String) ?? ""
    }

    static func hosts() async throws -> [RemoteHost] {
        let data = try await get("/v1/hosts")
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        return (json["hosts"]?.array ?? []).compactMap { row in
            guard let id = row["id"]?.string, let label = row["label"]?.string else { return nil }
            return RemoteHost(
                id: id,
                label: label,
                face: row["face"]?.string ?? (id == "mac" ? "gui" : "terminal"),
                ready: row["ready"]?.bool ?? false,
                cwd: row["cwd"]?.string ?? "~"
            )
        }
    }

    static func runHandsfree(_ text: String, region: CGRect? = nil) async throws -> JSONValue {
        guard let region else {
            return try await post("/v1/handsfree", ["text": text])
        }
        return try await postJSON("/v1/handsfree", [
            "text": text,
            "region": [Double(region.origin.x), Double(region.origin.y),
                       Double(region.size.width), Double(region.size.height)],
        ])
    }

    static func handsfreeStatus(_ id: Int) async throws -> JSONValue {
        let data = try await get("/v1/handsfree/\(id)")
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func stopHandsfree() async throws {
        _ = try await post("/v1/handsfree/stop", [:])
    }

    static func settings() async throws -> JSONValue {
        let data = try await get("/v1/settings")
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func updateSettings(_ body: [String: Any]) async throws -> JSONValue {
        try await postJSON("/v1/settings", body)
    }

    static func muteHandsfree(_ muted: Bool) async throws -> JSONValue {
        try await postJSON("/v1/handsfree/mute", ["muted": muted])
    }

    static func tvStatus() async throws -> JSONValue {
        let data = try await get("/v1/tv")
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func tvOpen(_ app: String) async throws -> JSONValue {
        try await postJSON("/v1/tv/open", ["app": app])
    }

    static func tvKey(_ key: String) async throws -> JSONValue {
        try await postJSON("/v1/tv/key", ["key": key])
    }

    static func tvType(_ text: String) async throws -> JSONValue {
        try await postJSON("/v1/tv/type", ["text": text])
    }

    static func tvHDMI() async throws -> JSONValue {
        try await postJSON("/v1/tv/hdmi", [:])
    }

    static func tvWallpaper(_ visible: Bool) async throws -> JSONValue {
        try await postJSON("/v1/tv/wallpaper", ["visible": visible])
    }

    static func tvPower(_ on: Bool) async throws -> JSONValue {
        try await postJSON("/v1/tv/power", ["on": on])
    }

    static var tvRemoteURL: URL {
        var parts = URLComponents(url: URL(string: "/tv", relativeTo: baseURL)!.absoluteURL, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "v", value: String(Int(Date().timeIntervalSince1970))),
        ]
        return parts.url ?? baseURL
    }

    static func screen() async throws -> UIImage {
        let data = try await get("/v1/screen", timeout: 40)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        guard let b64 = json["jpeg"]?.string, let raw = Data(base64Encoded: b64), let image = UIImage(data: raw) else {
            throw RemoteBridgeError.message("No screen from the Mac.")
        }
        return image
    }

    static func stopShell(host: String) async throws {
        _ = try await post("/v1/shell/stop", ["host": host])
    }

    static func assist(host: String, text: String) async throws -> JSONValue {
        try await post("/v1/assist", ["host": host, "text": text])
    }

    static func decide(host: String, command: String, decision: String) async throws {
        _ = try await post("/v1/assist/decide", ["host": host, "command": command, "decision": decision])
    }

    static func shell(host: String, line: String, onOutput: @escaping (String) -> Void) async throws -> (Int, String) {
        var req = URLRequest(url: URL(string: "/v1/shell", relativeTo: baseURL)!.absoluteURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["host": host, "line": line])
        req.timeoutInterval = 130
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 {
            throw RemoteBridgeError.message(code == 401 ? "The Mac bridge rejected this app." : code == 403 ? "Approve this command type first." : "Shell failed (\(code)).")
        }
        var exit = 0
        var cwd = "~"
        for try await lineText in bytes.lines {
            guard let data = lineText.data(using: .utf8),
                  let row = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            switch row["t"]?.string {
            case "out":
                if let chunk = row["d"]?.string { onOutput(chunk) }
            case "err":
                throw RemoteBridgeError.message(row["d"]?.string ?? "Shell failed.")
            case "done":
                exit = Int(row["code"]?.double ?? 0)
                cwd = row["cwd"]?.string ?? cwd
            default:
                break
            }
        }
        return (exit, cwd)
    }

    static func agent(host: String, prompt: String, onOutput: @escaping (String) -> Void) async throws -> Int {
        var req = URLRequest(url: URL(string: "/v1/agent", relativeTo: baseURL)!.absoluteURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["host": host, "prompt": prompt])
        req.timeoutInterval = 620
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 {
            throw RemoteBridgeError.message(code == 401 ? "The Mac bridge rejected this app." : "Agent failed (\(code)).")
        }
        var exit = 0
        for try await lineText in bytes.lines {
            guard let data = lineText.data(using: .utf8),
                  let row = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            switch row["t"]?.string {
            case "out":
                if let chunk = row["d"]?.string { onOutput(chunk) }
            case "err":
                throw RemoteBridgeError.message(row["d"]?.string ?? "Agent failed.")
            case "done":
                exit = Int(row["code"]?.double ?? 0)
            default:
                break
            }
        }
        return exit
    }

    private static func get(_ path: String, timeout: TimeInterval = 20) async throws -> Data {
        var req = URLRequest(url: URL(string: path, relativeTo: baseURL)!.absoluteURL)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = timeout
        let (data, response) = try await URLSession.shared.data(for: req)
        try check(data, response)
        return data
    }

    private static func post(_ path: String, _ body: [String: String]) async throws -> JSONValue {
        try await postJSON(path, body)
    }

    private static func postJSON(_ path: String, _ body: [String: Any]) async throws -> JSONValue {
        var req = URLRequest(url: URL(string: path, relativeTo: baseURL)!.absoluteURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = path.hasPrefix("/v1/tv") ? 60 : 30
        let (data, response) = try await URLSession.shared.data(for: req)
        try check(data, response)
        return (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
    }

    private static func check(_ data: Data, _ response: URLResponse) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let json = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
            throw RemoteBridgeError.message(json["error"]?.string ?? "Remote bridge error \(code).")
        }
    }
}
