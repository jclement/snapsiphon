import CryptoKit
import XCTest
@testable import SnapSiphon

/// An in-memory bucket that checks every signature. Like nanos3 with its
/// append-only flag, it refuses any write to an existing key. If-None-Match is
/// handled separately, as some stores honour it and others ignore it. Multipart follows nanos3 too: a completed
/// upload's record is deleted, so completing it again is a 404.
final class FakeBucket: URLProtocol {
    struct Upload {
        var key: String
        var parts: [Int: Data] = [:]
    }

    enum InitiateFault {
        case drop(URLError.Code)
        case fail(Int)
    }

    enum CompleteFault {
        /// Store the object, then drop the connection.
        case storeAndLoseResponse
        /// Store the object, then answer 200 with an <Error> body.
        case storeAndReportError
        /// Never answer. `deliverHeldCompletes` finishes it later, or the
        /// first abort decides: either the object is stored first, or not at all.
        case hold(storedBeforeAbort: Bool)
        /// Store nothing and answer 200 with this body.
        case respondOK(String)
        /// Store nothing and answer with this status.
        case fail(Int)
    }

    enum AbortFault {
        case fail(Int)
        case drop(URLError.Code)
        case hang
        /// Storage takes this many seconds to answer, without the test
        /// waiting. With a shorter timeout the client gives up, as URLSession
        /// would. Otherwise the abort works.
        case slow(TimeInterval)
    }

    struct State {
        var objects: [String: Data] = [:]
        var refusal = 403
        /// Some servers only say AccessDenied when a key is taken.
        var refusalCode = "ObjectImmutable"
        var allowOverwrite = false
        var honoursIfNoneMatch = true
        /// Number of PUTs that stay in flight, until `deliverHeldPuts`, after
        /// the client sees them fail with `heldPutError`.
        var holdPuts = 0
        var heldPutError = URLError.Code.networkConnectionLost
        var heldPuts: [(key: String, body: Data, ifNoneMatch: Bool)] = []
        var conditionalPuts = 0
        /// Must stay empty. Every request is checked.
        var signatureProblems: [String] = []
        /// Number of PUTs that commit, then lose their response.
        var loseResponses = 0
        /// The network stays down after a PUT loses its response.
        var offlineAfterLoss = false
        var offline = false
        /// Refuse every PUT without storing it (bad permissions, quota).
        var denyAll = false
        var failReads = false
        /// Error for object downloads, such as a full disk.
        var readError: URLError?
        var accepted: [String] = []
        var refused: [String] = []
        /// Delay before a HEAD answers, to hold a race window open.
        var headDelay: TimeInterval = 0
        /// Number of HEADs, after the first, that fail with a 403.
        var failingHeads = 0
        /// Fail every HEAD with a 403.
        var refuseHeads = false
        /// Answer every HEAD with a 404, even for objects that are there, as
        /// a badly set up proxy can.
        var headsAlwaysMissing = false
        /// Objects per listing page. nil sends them all, and then leaves out
        /// IsTruncated, as it's optional.
        var listPageSize: Int?
        /// How listings encode keys, and whether they say so. If they do, the
        /// prefix is encoded too. If not, it's left out.
        var listEncoding: (encode: (String) -> String, isDeclared: Bool)?
        /// The last listing sent, unless `listReply` replaced it.
        var lastListing = ""
        /// Replaces a listing's reply. Return nil for the real one.
        var listReply: ((_ prefix: String, _ token: String?) -> (status: Int, body: String)?)?
        /// The prefix of every listing request.
        var listedPrefixes: [String] = []
        var heads = 0
        /// Called as a plain PUT arrives, and again once it's stored.
        /// Every plain PUT that arrives, stored or not.
        var plainPuts = 0
        /// Refuse every plain PUT with this, such as a proxy's size limit.
        var putFailure: (status: Int, body: String)?
        /// Bytes to report as sent for each plain PUT, in order. URLSession
        /// doesn't report any itself for a custom protocol.
        var putProgress: [[Int64]] = []
        var beforePut: ((String) -> Void)?
        var afterPut: ((String) -> Void)?

        var uploads: [String: Upload] = [:]
        /// Status for a refused initiate, for providers without multipart.
        var initiateFailure: (status: Int, body: String)?
        /// Used up in order, before `initiateFailure`.
        var initiateFaults: [InitiateFault] = []
        var initiateRequests = 0
        /// Called before the reply is sent.
        var beforeInitiateReply: (() -> Void)?
        /// Replaces the body of a successful reply to starting or completing
        /// an upload.
        var initiateReply: ((_ id: String) -> String)?
        var completeReply: String?
        /// Another object takes the key as the upload starts, or when its
        /// first part arrives.
        var occupyOnInitiate: Data?
        var occupyOnFirstPart: Data?
        var refuseAbort = false
        /// What goes wrong with an abort of this upload ID, or nil. Nothing is
        /// aborted if it returns a fault.
        var abortFault: ((_ id: String) -> AbortFault?)?
        /// Called as an abort or Complete arrives, outside the lock.
        var beforeAbort: ((_ id: String) -> Void)?
        var beforeComplete: ((_ id: String) -> Void)?
        /// The ID and timeout of every abort, in order.
        var abortRequests: [(id: String, timeout: TimeInterval)] = []
        /// The key of every object download.
        var downloads: [String] = []
        /// Part number → how many times it still fails with a 500.
        var failingParts: [Int: Int] = [:]
        var failingPartStatus = 500
        var partDelay: TimeInterval = 0
        /// Used up in order, one per complete request.
        var completeFaults: [CompleteFault] = []
        var initiated = 0
        var partAttempts: [Int] = []
        var partSizes: [Int: Int] = [:]
        var completes = 0
        var aborts = 0
        var abortedKeys: [String] = []
        /// Uploads whose Complete is still in flight.
        var heldCompletes: [String: Bool] = [:]
        var badDigests = 0
    }

    private static let lock = NSLock()
    private static var state = State()

    static func reset() { lock.withLock { state = State() } }
    static func with<T>(_ body: (inout State) -> T) -> T { lock.withLock { body(&state) } }

    /// A client whose every request is answered by this bucket.
    static func client(prefix: String = "p", limits: UploadLimits = UploadLimits(),
                       ledger: MultipartLedger? = nil) -> S3Client {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [FakeBucket.self]
        var config = S3Config()
        config.endpoint = "s3.example.com"
        config.region = "us-east-1"
        config.bucket = "photos"
        config.prefix = prefix
        config.pathStyle = true
        return S3Client(config: config,
                        credentials: S3Credentials(accessKeyID: "id", secretAccessKey: "secret"),
                        session: URLSession(configuration: session), limits: limits, ledger: ledger)
    }

    /// Apply the PUTs still in flight, in order, as the server would.
    static func deliverHeldPuts() {
        with { s in
            let held = s.heldPuts
            s.heldPuts = []
            for put in held { _ = apply(&s, key: put.key, body: put.body, ifNoneMatch: put.ifNoneMatch) }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private enum Reply {
        case status(Int, String = "", headers: [String: String] = [:])
        case drop(URLError)
        case never
    }

    override func startLoading() {
        if Self.with({ $0.offline }) { return send(.drop(URLError(.notConnectedToInternet))) }
        if let problem = SigV4Checker.problem(with: request, secret: "secret") {
            Self.with { $0.signatureProblems.append("\(request.httpMethod!) \(request.url!): \(problem)") }
            return send(.status(403, "<Error><Code>SignatureDoesNotMatch</Code></Error>"))
        }
        let key = request.url!.path
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })

        switch request.httpMethod {
        case "PUT":
            let body = Self.readBody(request)
            if let id = query["uploadId"], let number = query["partNumber"].flatMap(Int.init) {
                let delay = Self.with { $0.partDelay }
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                send(Self.with { Self.putPart(&$0, key: key, id: id, number: number, body: body,
                                              md5: request.value(forHTTPHeaderField: "content-md5")) })
            } else {
                put(key: key, body: body,
                    ifNoneMatch: request.value(forHTTPHeaderField: "if-none-match") == "*")
            }
        case "POST":
            if query["uploads"] != nil {
                let reply = Self.with { Self.initiate(&$0, key: key) }
                Self.with { $0.beforeInitiateReply }?()
                send(reply)
            } else {
                let body = String(decoding: Self.readBody(request), as: UTF8.self)
                Self.with { $0.beforeComplete }?(query["uploadId"] ?? "")
                send(Self.with { Self.complete(&$0, key: key, id: query["uploadId"] ?? "", body: body) })
            }
        case "DELETE":
            let id = query["uploadId"] ?? ""
            let timeout = request.timeoutInterval
            Self.with { $0.abortRequests.append((id, timeout)) }
            Self.with { $0.beforeAbort }?(id)
            send(Self.with { Self.abort(&$0, id: id, timeout: timeout) })
        case "HEAD":
            let failed = Self.with { s -> Bool in
                s.heads += 1
                if s.refuseHeads { return true }
                guard s.heads > 1, s.failingHeads > 0 else { return false }
                s.failingHeads -= 1
                return true
            }
            if failed { return respond(403) }
            let (object, delay) = Self.with { ($0.objects[key], $0.headDelay) }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            if Self.with({ $0.headsAlwaysMissing }) { return respond(404) }
            respond(object == nil ? 404 : 200, length: object?.count)
        default:
            if query["list-type"] != nil { 
                return list(bucket: key, prefix: query["prefix"] ?? "",
                            token: query["continuation-token"])
            }
            let (object, fail, error) = Self.with { s in
                s.downloads.append(key)
                return (s.objects[key], s.failReads, s.readError)
            }
            if let error { return send(.drop(error)) }
            if fail { respond(403) } else { respond(object == nil ? 404 : 200, object ?? Data()) }
        }
    }

    // MARK: Plain objects

    private func put(key: String, body: Data, ifNoneMatch: Bool) {
        let progress = Self.with { s -> [Int64] in
            s.plainPuts += 1
            return s.putProgress.isEmpty ? [] : s.putProgress.removeFirst()
        }
        for sent in progress {
            guard let task else { break }
            task.delegate?.urlSession?(.shared, task: task, didSendBodyData: 0, totalBytesSent: sent,
                                       totalBytesExpectedToSend: Int64(body.count))
        }
        Self.with { $0.beforePut }?(key)
        let reply: Reply = Self.with { s in
            if ifNoneMatch { s.conditionalPuts += 1 }
            if let failure = s.putFailure { return .status(failure.status, failure.body) }
            if s.holdPuts > 0 {
                s.holdPuts -= 1
                s.heldPuts.append((key, body, ifNoneMatch))
                s.offline = s.offlineAfterLoss
                return .drop(URLError(s.heldPutError))
            }
            if let refusal = Self.apply(&s, key: key, body: body, ifNoneMatch: ifNoneMatch) {
                return .status(refusal, "<Error><Code>\(s.refusalCode)</Code></Error>")
            }
            if s.loseResponses > 0 {
                s.loseResponses -= 1
                s.offline = s.offlineAfterLoss
                return .drop(URLError(.networkConnectionLost))
            }
            return .status(200)
        }
        Self.with { $0.afterPut }?(key)
        send(reply)
    }

    /// Store the object, or return the status it's refused with.
    private static func apply(_ s: inout State, key: String, body: Data, ifNoneMatch: Bool) -> Int? {
        let exists = s.objects[key] != nil
        if s.denyAll || (exists && !s.allowOverwrite) {
            s.refused.append(key)
            return s.refusal
        }
        if exists && ifNoneMatch && s.honoursIfNoneMatch {
            s.refused.append(key)
            return 412
        }
        s.objects[key] = body
        s.accepted.append(key)
        return nil
    }

    private func list(bucket: String, prefix: String, token: String?) {
        Self.with { $0.listedPrefixes.append(prefix) }
        // Called outside the lock, so it can use the bucket.
        if let reply = Self.with({ $0.listReply })?(prefix, token) {
            return respond(reply.status, Data(reply.body.utf8))
        }
        let root = bucket.hasSuffix("/") ? bucket : bucket + "/"
        var keys = Self.with { Array($0.objects.keys) }
            .filter { $0.hasPrefix(root + prefix) }
            .map { String($0.dropFirst(root.count)) }.sorted()
        var paging = ""
        if let size = Self.with({ $0.listPageSize }) {
            if let token { keys.removeAll { $0 <= token } }
            let isTruncated = keys.count > size
            keys = Array(keys.prefix(size))
            paging = "<IsTruncated>\(isTruncated)</IsTruncated>"
            if isTruncated { paging += "<NextContinuationToken>\(keys.last!)</NextContinuationToken>" }
        }
        if let encoding = Self.with({ $0.listEncoding }) {
            keys = keys.map(encoding.encode)
            if encoding.isDeclared {
                paging += "<EncodingType>url</EncodingType><Prefix>\(encoding.encode(prefix))</Prefix>"
            }
        }
        let body = Self.listing(of: keys, paging)
        Self.with { $0.lastListing = body }
        respond(200, Data(body.utf8))
    }

    static func listing(of keys: [String], _ extra: String = "") -> String {
        let contents = keys.map { "<Contents><Key>\($0)</Key><Size>1</Size></Contents>" }.joined()
        return "<ListBucketResult>\(contents)\(extra)</ListBucketResult>"
    }

    // MARK: Multipart

    private static func initiate(_ s: inout State, key: String) -> Reply {
        s.initiateRequests += 1
        if let other = s.occupyOnInitiate { s.objects[key] = other }
        if !s.initiateFaults.isEmpty {
            switch s.initiateFaults.removeFirst() {
            case .drop(let code): return .drop(URLError(code))
            case .fail(let status): return .status(status, "<Error><Code>Failed</Code></Error>")
            }
        }
        if let failure = s.initiateFailure { return .status(failure.status, failure.body) }
        if s.denyAll || (s.objects[key] != nil && !s.allowOverwrite) {
            s.refused.append(key)
            return .status(s.refusal, "<Error><Code>\(s.refusalCode)</Code></Error>")
        }
        s.initiated += 1
        // Characters that go wrong if the query is encoded one way for
        // signing and another way on the wire.
        let id = "up+/=\(s.initiated)"
        s.uploads[id] = Upload(key: key)
        if let reply = s.initiateReply { return .status(200, reply(id)) }
        return .status(200, """
            <?xml version="1.0"?><InitiateMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">\
            <Key>k</Key><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>
            """)
    }

    private static func putPart(_ s: inout State, key: String, id: String, number: Int,
                                body: Data, md5: String?) -> Reply {
        s.partAttempts.append(number)
        if number == 1, let other = s.occupyOnFirstPart { s.objects[key] = other }
        guard s.uploads[id]?.key == key else { return .status(404, noSuchUpload) }
        if let left = s.failingParts[number], left > 0 {
            s.failingParts[number] = left - 1
            return .status(s.failingPartStatus, "<Error><Code>InternalError</Code></Error>")
        }
        guard md5 == Data(Insecure.MD5.hash(data: body)).base64EncodedString() else {
            s.badDigests += 1
            return .status(400, "<Error><Code>BadDigest</Code></Error>")
        }
        s.uploads[id]?.parts[number] = body
        s.partSizes[number] = body.count
        return .status(200, headers: ["ETag": etag(body)])
    }

    private static func complete(_ s: inout State, key: String, id: String, body: String) -> Reply {
        s.completes += 1
        guard let upload = s.uploads[id], upload.key == key else { return .status(404, noSuchUpload) }
        let fault = s.completeFaults.isEmpty ? nil : s.completeFaults.removeFirst()
        switch fault {
        case .respondOK(let text): return .status(200, text)
        case .fail(let status): return .status(status, "<Error><Code>Failed</Code></Error>")
        case .hold(let storedBeforeAbort):
            s.heldCompletes[id] = storedBeforeAbort
            return .never
        case .storeAndLoseResponse, .storeAndReportError, nil: break
        }
        // Like nanos3, the key is checked only when the object is committed,
        // and a refused commit keeps the parts.
        if s.objects[key] != nil && !s.allowOverwrite {
            s.refused.append(key)
            return .status(s.refusal, "<Error><Code>ObjectImmutable</Code></Error>")
        }
        let numbers = upload.parts.keys.sorted()
        let expected = numbers.map {
            "<Part><PartNumber>\($0)</PartNumber><ETag>\(etag(upload.parts[$0]!))</ETag></Part>"
        }.joined()
        guard body.contains(expected) else {
            return .status(400, "<Error><Code>InvalidPart</Code></Error>")
        }
        s.objects[key] = numbers.reduce(into: Data()) { $0.append(upload.parts[$1]!) }
        s.accepted.append(key)
        s.uploads[id] = nil
        switch fault {
        case .storeAndLoseResponse: return .drop(URLError(.networkConnectionLost))
        case .storeAndReportError:
            return .status(200, "\n\n<Error><Code>InternalError</Code><Message>try again</Message></Error>")
        default:
            return .status(200, s.completeReply ?? """
                <?xml version="1.0"?>
                <CompleteMultipartUploadResult><Key>k</Key><ETag>"x-1"</ETag></CompleteMultipartUploadResult>
                """)
        }
    }

    private static func abort(_ s: inout State, id: String, timeout: TimeInterval) -> Reply {
        s.aborts += 1
        switch s.abortFault?(id) {
        case .fail(let status): return .status(status, "<Error><Code>Failed</Code></Error>")
        case .drop(let code): return .drop(URLError(code))
        case .hang: return .never
        case .slow(let seconds) where seconds > timeout: return .drop(URLError(.timedOut))
        case .slow, nil: break
        }
        if s.refuseAbort { return .status(403, "<Error><Code>AccessDenied</Code></Error>") }
        if let upload = s.uploads[id] { s.abortedKeys.append(upload.key) }
        // Like nanos3, where an abort waits for a running Complete.
        if s.heldCompletes[id] == true { deliverHeldCompletes(&s) }
        s.heldCompletes[id] = nil
        return .status(s.uploads.removeValue(forKey: id) == nil ? 404 : 204)
    }

    /// Finish the Completes still in flight.
    static func deliverHeldCompletes(_ s: inout State) {
        for id in s.heldCompletes.keys {
            guard let upload = s.uploads[id], s.objects[upload.key] == nil else { continue }
            s.objects[upload.key] = upload.parts.keys.sorted()
                .reduce(into: Data()) { $0.append(upload.parts[$1]!) }
            s.accepted.append(upload.key)
            s.uploads[id] = nil
        }
        s.heldCompletes = [:]
    }

    private static let noSuchUpload = "<Error><Code>NoSuchUpload</Code></Error>"

    /// Quoted, as real servers send it, and expected back unchanged.
    private static func etag(_ data: Data) -> String {
        "\"" + Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
    }

    // MARK: Plumbing

    private func send(_ reply: Reply) {
        switch reply {
        case .status(let code, let body, let headers): respond(code, Data(body.utf8), headers: headers)
        case .drop(let error): client?.urlProtocol(self, didFailWithError: error)
        case .never: break
        }
    }

    private func respond(_ code: Int, _ data: Data = Data(), length: Int? = nil,
                         headers: [String: String] = [:]) {
        var headers = headers
        headers["Content-Length"] = String(length ?? data.count)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { return data }
            data.append(buffer, count: n)
        }
    }
}
