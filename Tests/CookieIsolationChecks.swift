import Foundation
import Network

/// Immich validates its session cookie before `x-api-key`, so a cookie left by a password sign-in must never be
/// stored or sent, and ones stored by earlier versions are removed. URLProtocol fixtures never see cookies, so this uses a real loopback HTTP listener.
@main enum CookieIsolationChecks {
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var cookies: [String: String?] = [:]
        func record(_ path: String, _ cookie: String?) { lock.withLock { cookies[path] = .some(cookie) } }
        func cookie(_ path: String) -> String?? { lock.withLock { cookies[path] } }
    }

    static func main() async throws {
        let recorder = Recorder()
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        let listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            receive(connection, recorder: recorder, buffer: Data())
        }
        let ready = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: if let port = listener.port?.rawValue { ready.continuation.yield(port) }
            case .failed, .cancelled: ready.continuation.finish()
            default: break
            }
        }
        listener.start(queue: .global())
        var port: UInt16 = 0
        for await value in ready.stream { port = value; break }
        precondition(port != 0, "The loopback listener could not start")
        defer { listener.cancel() }

        let server = URL(string: "http://127.0.0.1:\(port)")!
        let api = server.appendingPathComponent("api")
        let planted = HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "immich_access_token", .value: "stale"])!
        HTTPCookieStorage.shared.setCookie(planted)
        defer { HTTPCookieStorage.shared.cookies(for: server)?.forEach(HTTPCookieStorage.shared.deleteCookie) }

        // The harness must observe cookies URLSession adds, or the checks below would pass vacuously.
        let plain = URLSession(configuration: .default)
        _ = try await plain.data(from: api.appendingPathComponent("control"))
        guard case .some(.some(let sent)) = recorder.cookie("/api/control"), sent.contains("immich_access_token=stale") else {
            preconditionFailure("A default session did not send the stored cookie; the harness cannot detect leaks")
        }

        let bootstrap = ImmichClient(serverURL: server, apiURL: api, credential: nil)
        let login: LoginResponse = try await bootstrap.send("POST", "auth/login", body: ["email": "a@example.test", "password": "x"])
        precondition(login.accessToken == "fresh")
        precondition(recorder.cookie("/api/auth/login") == .some(nil), "The login request carried a stored cookie")

        let keyed = bootstrap.with(credential: .apiKey("key"))
        _ = try await keyed.data(for: keyed.request("users/me"))
        precondition(recorder.cookie("/api/users/me") == .some(nil), "An API key request carried a session cookie")

        let user = "cookie-check-\(UUID().uuidString)"
        defer { try? ImmichClient.removeAccountCache(apiURL: api, userID: user) }
        let account = keyed.accountIsolated(userID: user)
        _ = try await account.data(for: account.request("albums"))
        precondition(recorder.cookie("/api/albums") == .some(nil), "An account session carried a session cookie")
        let isolated = account.isolatedClient(.default)
        _ = try await isolated.data(for: isolated.request("server/about"))
        precondition(recorder.cookie("/api/server/about") == .some(nil), "A dedicated session carried a session cookie")

        // AVFoundation still reads the shared store for direct video playback, so stored Immich cookies must be gone.
        precondition(HTTPCookieStorage.shared.cookies(for: server)?.contains { $0.name.hasPrefix("immich_") } != true,
                     "A stored Immich session cookie was kept")
        print("API requests never store or send Immich session cookies, and stored ones are removed.")
    }

    private static func receive(_ connection: NWConnection, recorder: Recorder, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil { connection.cancel() } else { receive(connection, recorder: recorder, buffer: buffer) }
                return
            }
            let lines = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let headers = lines.dropFirst().compactMap { line -> (String, String)? in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
            let length = headers.first { $0.0 == "content-length" }.flatMap { Int($0.1) } ?? 0
            guard buffer.count - headerEnd.upperBound >= length else {
                receive(connection, recorder: recorder, buffer: buffer)
                return
            }
            recorder.record(path, headers.first { $0.0 == "cookie" }?.1)
            let login = path.hasSuffix("auth/login")
            let body = login ? #"{"accessToken":"fresh"}"# : "{}"
            let cookie = login ? "Set-Cookie: immich_access_token=fresh; Path=/; HttpOnly\r\n" : ""
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
                + cookie + "Connection: close\r\n\r\n" + body
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private struct LoginResponse: Decodable { let accessToken: String }
}
