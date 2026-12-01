import CryptoKit
import Foundation

/// Checks a request's signature the way a server does, from what's actually
/// being sent. Deliberately shares no code with the app's signer, so a mistake
/// there can't cancel itself out here.
enum SigV4Checker {
    /// Headers that change what a request does, so they must be signed.
    private static let mustBeSigned = ["content-md5", "content-type", "if-none-match"]

    /// What's wrong with the request, or nil if its signature is valid.
    static func problem(with request: URLRequest, secret: String) -> String? {
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            headers[name.lowercased()] = value.trimmingCharacters(in: .whitespaces)
        }
        guard let url = request.url, let method = request.httpMethod,
              let authorization = headers["authorization"], let date = headers["x-amz-date"],
              let payload = headers["x-amz-content-sha256"] else { return "not signed" }
        headers["host"] = url.port.map { "\(url.host!):\($0)" } ?? url.host!

        func field(_ name: String) -> String {
            let start = authorization.range(of: "\(name)=")!.upperBound
            return String(authorization[start...].prefix { $0 != "," })
        }
        let signed = field("SignedHeaders").split(separator: ";").map(String.init)
        if signed != signed.sorted() || !signed.contains("host") { return "bad signed header list" }
        for name in mustBeSigned + headers.keys.filter({ $0.hasPrefix("x-amz-") })
        where headers[name] != nil && !signed.contains(name) {
            return "\(name) is sent but not signed"
        }
        if let missing = signed.first(where: { headers[$0] == nil }) {
            return "\(missing) is signed but not sent"
        }

        // Straight from the wire: the raw encoded path and query.
        let wire = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let query = (wire.percentEncodedQuery ?? "").split(separator: "&")
            .map { $0.contains("=") ? String($0) : "\($0)=" }.sorted().joined(separator: "&")
        let canonical = [
            method, wire.percentEncodedPath.isEmpty ? "/" : wire.percentEncodedPath, query,
            signed.map { "\($0):\(headers[$0]!)\n" }.joined(),
            signed.joined(separator: ";"), payload,
        ].joined(separator: "\n")

        let scope = field("Credential").split(separator: "/").dropFirst().map(String.init)
        let toSign = ["AWS4-HMAC-SHA256", date, scope.joined(separator: "/"),
                      hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        var key = Data("AWS4\(secret)".utf8)
        for part in scope + [toSign] {
            key = Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8),
                                                       using: SymmetricKey(data: key)))
        }
        return hex(key) == field("Signature") ? nil : "signature doesn't match:\n\(canonical)"
    }

    private static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
