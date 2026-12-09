import Foundation
import Network
import CryptoKit
import CommonCrypto

// A small PostgreSQL client for the SQL console. It speaks the "simple query" protocol, so every
// value comes back as text (any column type displays as-is) and multi-statement strings work.

struct PGConfig {
    enum SSLMode: String, Codable, CaseIterable {
        case disable, prefer, require, verifyFull = "verify-full"
        var label: String {
            switch self {
            case .disable: return "Off"
            case .prefer: return "Prefer (use if available)"
            case .require: return "Require"
            case .verifyFull: return "Require + verify certificate"
            }
        }
    }
    var host: String
    var port: Int
    var database: String
    var user: String
    var password: String
    var sslMode: SSLMode = .prefer
    var connectTimeout: TimeInterval = 15
}

struct PGColumn {
    let name: String
    let typeOID: UInt32
    var isNumeric: Bool { [20, 21, 23, 26, 700, 701, 790, 1700].contains(typeOID) }
}

/// One result of a statement: rows (if it returned any) and the command tag ("SELECT 3", "UPDATE 7").
struct PGResult {
    var columns: [PGColumn] = []
    var rows: [[String?]] = []
    var totalRows = 0         // rows the server sent (more than `rows` when truncated)
    var commandTag = ""
    var hasRows: Bool { !columns.isEmpty }
}

struct PGServerError: Error, LocalizedError {
    var severity = "ERROR"
    var code = ""
    var message = ""
    var detail: String?
    var hint: String?
    /// 1-based character position in the query, when the server points at a spot.
    var position: Int?

    var errorDescription: String? {
        var s = "\(severity): \(message)"
        if let detail { s += "\nDetail: \(detail)" }
        if let hint { s += "\nHint: \(hint)" }
        return s
    }
}

struct PGClientError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Output of running a query string: one result per statement, plus server notices.
struct PGRunOutput {
    var results: [PGResult] = []
    var notices: [String] = []
    var error: PGServerError?
}

actor PGConnection {
    static let maxStoredRows = 50_000

    let config: PGConfig
    private var connection: NWConnection?
    private var buffer: [UInt8] = []
    private var readOffset = 0
    private var backendPID: UInt32 = 0
    private var backendSecret: UInt32 = 0
    private var usesTLS = false
    private(set) var isOpen = false
    private(set) var serverVersion = ""
    private(set) var transactionStatus: UInt8 = 0x49 // 'I' idle, 'T' in transaction, 'E' failed transaction

    init(config: PGConfig) {
        self.config = config
    }

    // MARK: Connect

    func open() async throws {
        switch config.sslMode {
        case .disable:
            try await openOnce(tls: false)
        case .prefer:
            do {
                try await openOnce(tls: true)
            } catch let e as PGClientError where e.message == PGConnection.sslRefused {
                try await openOnce(tls: false)
            }
        case .require, .verifyFull:
            do {
                try await openOnce(tls: true)
            } catch let e as PGClientError where e.message == PGConnection.sslRefused {
                throw PGClientError("The server doesn't support encrypted (SSL) connections. Set SSL to “Off” or “Prefer” for this connection.")
            }
        }
    }

    private static let sslRefused = "ssl-refused"

    private func openOnce(tls: Bool) async throws {
        close()
        buffer = []
        readOffset = 0
        let params: NWParameters
        if tls {
            let tlsOptions = NWProtocolTLS.Options()
            let sec = tlsOptions.securityProtocolOptions
            sec_protocol_options_set_tls_server_name(sec, config.host)
            if config.sslMode != .verifyFull {
                // Like libpq's sslmode=require: encrypt, but don't check who signed the certificate.
                sec_protocol_options_set_verify_block(sec, { _, _, complete in complete(true) }, .global())
            }
            params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            // PostgreSQL starts in plain text and switches to TLS after an "SSLRequest";
            // this framer sits below TLS and does that exchange first.
            params.defaultProtocolStack.applicationProtocols.append(NWProtocolFramer.Options(definition: PGSSLRequestFramer.definition))
        } else {
            params = NWParameters.tcp
        }
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: config.port)) else {
            throw PGClientError("Invalid port \(config.port).")
        }
        let conn = NWConnection(host: NWEndpoint.Host(config.host), port: port, using: params)
        connection = conn
        usesTLS = tls
        if tls { PGSSLRequestFramer.lastRefusal = nil }
        try await waitReady(conn)
        try await startup()
        isOpen = true
    }

    private func waitReady(_ conn: NWConnection) async throws {
        let timeout = config.connectTimeout
        let host = config.host, port = config.port
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = ResumeOnce()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run { cont.resume() }
                case .failed(let error):
                    once.run { cont.resume(throwing: PGConnection.describe(error, host: host, port: port)) }
                case .waiting(let error):
                    once.run {
                        conn.cancel()
                        cont.resume(throwing: PGConnection.describe(error, host: host, port: port))
                    }
                case .cancelled:
                    once.run { cont.resume(throwing: PGClientError("Connection cancelled.")) }
                default:
                    break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.run {
                    conn.cancel()
                    cont.resume(throwing: PGClientError("Timed out connecting to \(host):\(port)."))
                }
            }
        }
    }

    nonisolated private static func describe(_ error: NWError, host: String, port: Int) -> Error {
        if let t = PGSSLRequestFramer.lastRefusal, Date().timeIntervalSince(t) < 10 { return PGClientError(sslRefused) }
        if case .tls = error { return PGClientError("Encrypted (SSL) connection failed: \(error.localizedDescription)") }
        switch error {
        case .posix(.ECONNREFUSED):
            return PGClientError("Couldn't connect to \(host):\(port) — connection refused. Is the server running and is the port right?")
        case .dns:
            return PGClientError("Couldn't find the server “\(host)”.")
        default:
            return PGClientError("Couldn't connect to \(host):\(port): \(error.localizedDescription)")
        }
    }

    private func startup() async throws {
        var body = PGWriter()
        body.int32(196_608) // protocol 3.0
        for (k, v) in [("user", config.user), ("database", config.database),
                       ("application_name", "roxy++"), ("client_encoding", "UTF8"), ("DateStyle", "ISO, MDY")] {
            body.cstring(k); body.cstring(v)
        }
        body.byte(0)
        try await send(PGWriter.message(type: nil, body: body.bytes))

        var scram: SCRAM?
        while true {
            let (type, payload) = try await readMessage()
            var r = PGReader(payload)
            switch type {
            case UInt8(ascii: "R"):
                let code = r.int32()
                switch code {
                case 0: break // authenticated
                case 3:
                    var w = PGWriter(); w.cstring(config.password)
                    try await send(PGWriter.message(type: "p", body: w.bytes))
                case 5:
                    let salt = r.bytes(4)
                    let inner = md5Hex(Array((config.password + config.user).utf8))
                    let outer = "md5" + md5Hex(Array(inner.utf8) + salt)
                    var w = PGWriter(); w.cstring(outer)
                    try await send(PGWriter.message(type: "p", body: w.bytes))
                case 10:
                    var mechanisms: [String] = []
                    while r.remaining > 1 { mechanisms.append(r.cstring()) }
                    guard mechanisms.contains("SCRAM-SHA-256") else {
                        throw PGClientError("The server asks for a login method roxy++ doesn't support (\(mechanisms.joined(separator: ", "))).")
                    }
                    let s = SCRAM(password: config.password)
                    scram = s
                    let first = Array(s.clientFirst.utf8)
                    var w = PGWriter(); w.cstring("SCRAM-SHA-256"); w.int32(Int32(first.count)); w.append(first)
                    try await send(PGWriter.message(type: "p", body: w.bytes))
                case 11:
                    guard let s = scram else { throw PGClientError("Unexpected login step from server.") }
                    let serverFirst = String(decoding: r.rest(), as: UTF8.self)
                    let final = try s.clientFinal(serverFirst: serverFirst)
                    try await send(PGWriter.message(type: "p", body: Array(final.utf8)))
                case 12:
                    let serverFinal = String(decoding: r.rest(), as: UTF8.self)
                    guard scram?.verify(serverFinal: serverFinal) == true else {
                        throw PGClientError("The server's login reply couldn't be verified.")
                    }
                default:
                    throw PGClientError("The server asks for a login method roxy++ doesn't support (code \(code)).")
                }
            case UInt8(ascii: "S"):
                let name = r.cstring(), value = r.cstring()
                if name == "server_version" { serverVersion = value }
            case UInt8(ascii: "K"):
                backendPID = UInt32(bitPattern: r.int32())
                backendSecret = UInt32(bitPattern: r.int32())
            case UInt8(ascii: "Z"):
                transactionStatus = r.byte()
                return
            case UInt8(ascii: "E"):
                let e = PGReader.serverError(payload)
                if e.code == "28P01" || e.code == "28000" {
                    throw PGClientError("Login failed for user “\(config.user)”: \(e.message)")
                }
                throw e
            case UInt8(ascii: "N"), UInt8(ascii: "v"):
                break
            default:
                break
            }
        }
    }

    // MARK: Queries

    // One query at a time per session; later callers wait their turn.
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    /// Runs a query string (may hold several statements) with the simple query protocol.
    func run(_ sql: String) async throws -> PGRunOutput {
        await acquire()
        defer { release() }
        guard isOpen else { throw PGClientError("Not connected.") }
        var w = PGWriter(); w.cstring(sql)
        try await send(PGWriter.message(type: "Q", body: w.bytes))

        var out = PGRunOutput()
        var current: PGResult?
        while true {
            let (type, payload) = try await readMessage()
            var r = PGReader(payload)
            switch type {
            case UInt8(ascii: "T"):
                var result = PGResult()
                let n = Int(r.int16())
                for _ in 0..<n {
                    let name = r.cstring()
                    _ = r.int32(); _ = r.int16()
                    let oid = UInt32(bitPattern: r.int32())
                    _ = r.int16(); _ = r.int32(); _ = r.int16()
                    result.columns.append(PGColumn(name: name, typeOID: oid))
                }
                current = result
            case UInt8(ascii: "D"):
                guard current != nil else { break }
                current!.totalRows += 1
                guard current!.rows.count < PGConnection.maxStoredRows else { break }
                let n = Int(r.int16())
                var row: [String?] = []
                row.reserveCapacity(n)
                for _ in 0..<n {
                    let len = Int(r.int32())
                    row.append(len < 0 ? nil : String(decoding: r.bytes(len), as: UTF8.self))
                }
                current!.rows.append(row)
            case UInt8(ascii: "C"):
                var result = current ?? PGResult()
                result.commandTag = r.cstring()
                out.results.append(result)
                current = nil
            case UInt8(ascii: "I"):
                current = nil // empty query
            case UInt8(ascii: "E"):
                out.error = PGReader.serverError(payload)
                current = nil
            case UInt8(ascii: "N"):
                let n = PGReader.serverError(payload)
                out.notices.append("\(n.severity): \(n.message)")
            case UInt8(ascii: "G"):
                // COPY … FROM STDIN: nothing to send.
                var f = PGWriter(); f.cstring("COPY FROM STDIN isn't supported in roxy++.")
                try await send(PGWriter.message(type: "f", body: f.bytes))
            case UInt8(ascii: "H"), UInt8(ascii: "d"), UInt8(ascii: "c"):
                break // COPY TO STDOUT data is skipped
            case UInt8(ascii: "S"), UInt8(ascii: "A"):
                break
            case UInt8(ascii: "Z"):
                transactionStatus = r.byte()
                return out
            default:
                break
            }
        }
    }

    /// Asks the server to stop the running query (sent over a separate connection, as PostgreSQL requires).
    func cancelRunningQuery() {
        guard isOpen, backendPID != 0 else { return }
        let params: NWParameters
        if usesTLS {
            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, _, complete in complete(true) }, .global())
            params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            params.defaultProtocolStack.applicationProtocols.append(NWProtocolFramer.Options(definition: PGSSLRequestFramer.definition))
        } else {
            params = .tcp
        }
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: config.port)) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(config.host), port: port, using: params)
        var w = PGWriter()
        w.int32(16); w.int32(80_877_102)
        w.int32(Int32(bitPattern: backendPID)); w.int32(Int32(bitPattern: backendSecret))
        let packet = Data(w.bytes)
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                conn.send(content: packet, completion: .contentProcessed { _ in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { conn.cancel() }
                })
            case .failed, .waiting:
                conn.cancel()
            default: break
            }
        }
        conn.start(queue: .global())
    }

    func close() {
        if let connection {
            if isOpen { connection.send(content: Data(PGWriter.message(type: "X", body: [])), completion: .idempotent) }
            connection.cancel()
        }
        connection = nil
        isOpen = false
    }

    // MARK: Wire

    private func send(_ bytes: [UInt8]) async throws {
        guard let connection else { throw PGClientError("Not connected.") }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: PGClientError("Connection lost: \(error.localizedDescription)")) }
                else { cont.resume() }
            })
        }
    }

    private func readMessage() async throws -> (UInt8, [UInt8]) {
        try await fill(5)
        let type = buffer[readOffset]
        var header = PGReader(Array(buffer[(readOffset + 1)..<(readOffset + 5)]))
        let len = Int(header.int32())
        guard len >= 4 else { throw PGClientError("The server sent something roxy++ doesn't understand.") }
        try await fill(1 + len)
        let body = Array(buffer[(readOffset + 5)..<(readOffset + 1 + len)])
        readOffset += 1 + len
        if readOffset > 1 << 20 {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
        return (type, body)
    }

    private func fill(_ count: Int) async throws {
        while buffer.count - readOffset < count {
            guard let connection else { throw PGClientError("Not connected.") }
            let data: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { data, _, isComplete, error in
                    if let data, !data.isEmpty { cont.resume(returning: data) }
                    else if let error { cont.resume(throwing: PGClientError("Connection lost: \(error.localizedDescription)")) }
                    else if isComplete { cont.resume(throwing: PGClientError("The server closed the connection.")) }
                    else { cont.resume(returning: Data()) }
                }
            }
            if data.isEmpty, connection.state != .ready {
                isOpen = false
                throw PGClientError("The server closed the connection.")
            }
            buffer.append(contentsOf: data)
        }
    }
}

/// Resumes a continuation only once, whichever callback gets there first.
private final class ResumeOnce: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}

// MARK: - SSLRequest framer

/// Sends PostgreSQL's SSLRequest in plain text and waits for "S" before letting TLS start.
final class PGSSLRequestFramer: NWProtocolFramerImplementation {
    static let label = "PostgreSQL SSLRequest"
    static let definition = NWProtocolFramer.Definition(implementation: PGSSLRequestFramer.self)
    private var answered = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        framer.writeOutput(data: Data([0, 0, 0, 8, 0x04, 0xD2, 0x16, 0x2F]))
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        if answered { return 0 }
        var reply: UInt8 = 0
        let got = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1) { buffer, _ in
            guard let buffer, buffer.count >= 1 else { return 0 }
            reply = buffer[0]
            return 1
        }
        guard got else { return 1 }
        answered = true
        if reply == UInt8(ascii: "S") {
            framer.markReady()
            framer.passThroughInput()
            framer.passThroughOutput()
        } else {
            PGSSLRequestFramer.lastRefusal = Date()
            framer.markFailed(error: NWError.posix(.EPROTONOSUPPORT))
        }
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}

    /// When the server last answered "N" (no SSL). Used to tell that failure apart from others.
    nonisolated(unsafe) static var lastRefusal: Date?
}

// MARK: - Message encoding / decoding

struct PGWriter {
    var bytes: [UInt8] = []
    mutating func byte(_ b: UInt8) { bytes.append(b) }
    mutating func int16(_ v: Int16) { let u = UInt16(bitPattern: v); bytes += [UInt8(u >> 8), UInt8(u & 0xFF)] }
    mutating func int32(_ v: Int32) {
        let u = UInt32(bitPattern: v)
        bytes += [UInt8(u >> 24), UInt8((u >> 16) & 0xFF), UInt8((u >> 8) & 0xFF), UInt8(u & 0xFF)]
    }
    mutating func cstring(_ s: String) { bytes += Array(s.utf8); bytes.append(0) }
    mutating func append(_ b: [UInt8]) { bytes += b }

    static func message(type: Character?, body: [UInt8]) -> [UInt8] {
        var w = PGWriter()
        if let type { w.byte(type.asciiValue!) }
        w.int32(Int32(body.count + 4))
        w.append(body)
        return w.bytes
    }
}

struct PGReader {
    let data: [UInt8]
    var i = 0
    init(_ data: [UInt8]) { self.data = data }
    var remaining: Int { data.count - i }

    mutating func byte() -> UInt8 { guard i < data.count else { return 0 }; defer { i += 1 }; return data[i] }
    mutating func int16() -> Int16 {
        guard i + 2 <= data.count else { i = data.count; return 0 }
        defer { i += 2 }
        return Int16(bitPattern: UInt16(data[i]) << 8 | UInt16(data[i + 1]))
    }
    mutating func int32() -> Int32 {
        guard i + 4 <= data.count else { i = data.count; return 0 }
        defer { i += 4 }
        let hi = UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16
        let lo = UInt32(data[i + 2]) << 8 | UInt32(data[i + 3])
        return Int32(bitPattern: hi | lo)
    }
    mutating func bytes(_ n: Int) -> [UInt8] {
        let end = min(data.count, i + max(0, n))
        defer { i = end }
        return Array(data[i..<end])
    }
    mutating func cstring() -> String {
        var end = i
        while end < data.count && data[end] != 0 { end += 1 }
        let s = String(decoding: data[i..<end], as: UTF8.self)
        i = min(data.count, end + 1)
        return s
    }
    mutating func rest() -> [UInt8] { bytes(remaining) }

    static func serverError(_ payload: [UInt8]) -> PGServerError {
        var r = PGReader(payload)
        var e = PGServerError()
        while r.remaining > 0 {
            let field = r.byte()
            if field == 0 { break }
            let value = r.cstring()
            switch field {
            case UInt8(ascii: "V"): e.severity = value
            case UInt8(ascii: "S"): if e.severity == "ERROR" { e.severity = value }
            case UInt8(ascii: "C"): e.code = value
            case UInt8(ascii: "M"): e.message = value
            case UInt8(ascii: "D"): e.detail = value
            case UInt8(ascii: "H"): e.hint = value
            case UInt8(ascii: "P"): e.position = Int(value)
            default: break
            }
        }
        return e
    }
}

// MARK: - Login helpers

private func md5Hex(_ bytes: [UInt8]) -> String {
    Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

/// SCRAM-SHA-256 login (RFC 5802 / 7677), without channel binding.
private struct SCRAM {
    let password: String
    let nonce: String
    var clientFirstBare: String { "n=,r=\(nonce)" }
    var clientFirst: String { "n,," + clientFirstBare }
    private final class State { var serverSignature: [UInt8] = [] }
    private let state = State()

    init(password: String) {
        self.password = password
        var random = [UInt8](repeating: 0, count: 18)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        nonce = Data(random).base64EncodedString()
    }

    func clientFinal(serverFirst: String) throws -> String {
        var fields: [Character: String] = [:]
        for part in serverFirst.split(separator: ",") where part.count >= 2 {
            fields[part.first!] = String(part.dropFirst(2))
        }
        guard let serverNonce = fields["r"], serverNonce.hasPrefix(nonce),
              let saltB64 = fields["s"], let salt = Data(base64Encoded: saltB64),
              let iterations = fields["i"].flatMap({ Int($0) }), iterations > 0 else {
            throw PGClientError("The server's login reply couldn't be read.")
        }
        let salted = pbkdf2(password: Array(password.utf8), salt: Array(salt), iterations: iterations)
        let clientKey = hmac(salted, Array("Client Key".utf8))
        let storedKey = Array(SHA256.hash(data: clientKey))
        let withoutProof = "c=biws,r=\(serverNonce)"
        let authMessage = Array("\(clientFirstBare),\(serverFirst),\(withoutProof)".utf8)
        let clientSignature = hmac(storedKey, authMessage)
        let proof = zip(clientKey, clientSignature).map { $0 ^ $1 }
        let serverKey = hmac(salted, Array("Server Key".utf8))
        state.serverSignature = hmac(serverKey, authMessage)
        return "\(withoutProof),p=\(Data(proof).base64EncodedString())"
    }

    func verify(serverFinal: String) -> Bool {
        guard let v = serverFinal.split(separator: ",").first(where: { $0.hasPrefix("v=") }),
              let sig = Data(base64Encoded: String(v.dropFirst(2))) else { return false }
        return Array(sig) == state.serverSignature
    }

    private func hmac(_ key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    private func pbkdf2(password: [UInt8], salt: [UInt8], iterations: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 32)
        _ = password.withUnsafeBufferPointer { pw in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                 pw.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }, pw.count,
                                 salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                 UInt32(iterations), &out, out.count)
        }
        return out
    }
}
