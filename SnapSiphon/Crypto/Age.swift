import Foundation
import CryptoKit

/// A native Swift implementation of the parts of the `age` encryption format
/// (age-encryption.org/v1) that SnapSiphon needs: X25519 recipients and the
/// STREAM-based payload. Built entirely on CryptoKit so there is no third-party
/// dependency and the crypto is auditable.
///
/// Output is byte-compatible with the reference `age` and `rage` tools, so a
/// user can decrypt their backups on a laptop with `age -d -i key.txt file.age`.
enum Age {

    // MARK: Constants

    /// age uses 64 KiB plaintext chunks in its STREAM construction.
    static let chunkSize = 64 * 1024
    private static let version = "age-encryption.org/v1"
    private static let x25519Info = "age-encryption.org/v1/X25519"
    private static let x25519Label = "X25519"

    enum Error: Swift.Error, LocalizedError {
        case badRecipient
        case encryptionFailed
        case randomGenerationFailed
        case malformed(String)
        case noMatchingKey
        case authenticationFailed

        var errorDescription: String? {
            switch self {
            case .badRecipient: return "The recipient key is not a valid age X25519 key."
            case .encryptionFailed: return "Encryption failed while sealing a chunk."
            case .randomGenerationFailed: return "Secure random-number generation failed; encryption was stopped."
            case .malformed(let m): return "Not a valid age file: \(m)."
            case .noMatchingKey: return "None of this file's recipients match the available key."
            case .authenticationFailed: return "Decryption failed — the file is corrupted or was tampered with."
            }
        }
    }

    // MARK: Recipient / Identity

    /// An age recipient (public key). Native X25519 (`age1…`) plus the P-256
    /// plugin recipients we can encrypt to without any plugin binary or hardware:
    /// `age1se1…` (Apple Secure Enclave) and `age1yubikey1…` (YubiKey PIV). Both
    /// use the `piv-p256` stanza; only *decryption* needs the hardware.
    struct Recipient {
        enum Material {
            case x25519(Curve25519.KeyAgreement.PublicKey)
            case p256(compressed: Data)   // 33-byte compressed P-256 point
        }
        let material: Material
        /// Canonical Bech32 encoding (round-trips the original HRP).
        let bech32: String

        init(publicKey: Curve25519.KeyAgreement.PublicKey) {
            self.material = .x25519(publicKey)
            self.bech32 = Bech32.encode(hrp: "age", data: Array(publicKey.rawRepresentation))
        }

        init(bech32 string: String) throws {
            let (hrp, data) = try Bech32.decode(string.trimmingCharacters(in: .whitespacesAndNewlines))
            switch hrp {
            case "age":
                guard data.count == 32 else { throw Error.badRecipient }
                let pk = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(data))
                self.material = .x25519(pk)
                self.bech32 = Bech32.encode(hrp: "age", data: Array(pk.rawRepresentation))
            case "age1se", "age1yubikey":
                guard data.count == 33 else { throw Error.badRecipient }
                _ = try P256.KeyAgreement.PublicKey(compressedRepresentation: Data(data)) // validate point
                self.material = .p256(compressed: Data(data))
                self.bech32 = Bech32.encode(hrp: hrp, data: data)
            default:
                throw Error.badRecipient
            }
        }

        /// Short human label for the kind of key (for the UI).
        var kindLabel: String {
            switch material {
            case .x25519: return "age"
            case .p256:
                if bech32.hasPrefix("age1se1") { return "Secure Enclave" }
                if bech32.hasPrefix("age1yubikey1") { return "YubiKey" }
                return "P-256"
            }
        }
    }

    /// An age identity (secret key). Encode is `AGE-SECRET-KEY-1…` (uppercase).
    struct Identity {
        let privateKey: Curve25519.KeyAgreement.PrivateKey

        init() { self.privateKey = Curve25519.KeyAgreement.PrivateKey() }
        init(privateKey: Curve25519.KeyAgreement.PrivateKey) { self.privateKey = privateKey }

        init(bech32 string: String) throws {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let raw: [UInt8]
            if let strict = try? Bech32.decode(trimmed, expectedHRP: "AGE-SECRET-KEY-") {
                raw = strict
            } else {
                // Secrets generated before the checksum fix carry a checksum
                // computed over the uppercase HRP; accept them so they can be
                // healed (re-encoded canonically) rather than lost.
                raw = try Bech32.decodeLegacyUppercaseHRP(trimmed, expectedHRP: "AGE-SECRET-KEY-")
            }
            guard raw.count == 32 else { throw Error.badRecipient }
            self.privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(raw))
        }

        var recipient: Recipient { Recipient(publicKey: privateKey.publicKey) }

        /// AGE-SECRET-KEY-1… (uppercase, as the age tools emit).
        var bech32: String {
            Bech32.encode(hrp: "AGE-SECRET-KEY-", data: Array(privateKey.rawRepresentation)).uppercased()
        }
    }

    // MARK: Header building

    /// Builds the age header for a set of recipients, returning the ASCII header
    /// bytes (including the terminating `--- <mac>\n`) and the random file key.
    private static func makeHeader(fileKey: SymmetricKey, recipients: [Recipient]) throws -> Data {
        var stanzas = ""
        for recipient in recipients {
            switch recipient.material {
            case .x25519(let publicKey):
                stanzas += try x25519Stanza(fileKey: fileKey, publicKey: publicKey)
            case .p256(let compressed):
                stanzas += try pivP256Stanza(fileKey: fileKey, recipientCompressed: compressed)
            }
        }

        let headerNoMac = "\(version)\n\(stanzas)---"
        // HMAC key = HKDF(fileKey, salt: "", info: "header")
        let macKey = SymmetricKey(data: HKDF<SHA256>.deriveKey(
            inputKeyMaterial: fileKey,
            salt: Data(),
            info: Data("header".utf8),
            outputByteCount: 32))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(headerNoMac.utf8), using: macKey)
        let header = "\(headerNoMac) \(b64(Data(mac)))\n"
        return Data(header.utf8)
    }

    /// `-> X25519 <ephemeral>` stanza.
    private static func x25519Stanza(fileKey: SymmetricKey,
                                     publicKey: Curve25519.KeyAgreement.PublicKey) throws -> String {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let ephemeralShare = ephemeral.publicKey.rawRepresentation
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: publicKey)

        var salt = Data()
        salt.append(ephemeralShare)
        salt.append(publicKey.rawRepresentation)

        let wrapKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: salt,
            sharedInfo: Data(x25519Info.utf8), outputByteCount: 32)

        let nonce = try ChaChaPoly.Nonce(data: Data(repeating: 0, count: 12))
        let sealed = try ChaChaPoly.seal(fileKey.rawData, using: wrapKey, nonce: nonce)
        let body = sealed.ciphertext + sealed.tag
        return "-> \(x25519Label) \(b64(ephemeralShare))\n" + wrapBase64(body) + "\n"
    }

    /// `-> piv-p256 <tag> <ephemeral>` stanza, used by both age-plugin-se and
    /// age-plugin-yubikey. Encryption is plain P-256 ECDH — no hardware needed.
    /// Derivation matches the plugins: HKDF-SHA256(ikm = ECDH X-coord,
    /// salt = ephemeralShare‖recipient, info = "piv-p256"); the recipient tag is
    /// SHA-256(recipient)[0..4] so the plugin can pick the right hardware slot.
    private static func pivP256Stanza(fileKey: SymmetricKey,
                                      recipientCompressed: Data) throws -> String {
        let recipientPK = try P256.KeyAgreement.PublicKey(compressedRepresentation: recipientCompressed)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let ephemeralShare = ephemeral.publicKey.compressedRepresentation   // 33 bytes
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipientPK)

        var salt = Data()
        salt.append(ephemeralShare)
        salt.append(recipientCompressed)

        let wrapKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: salt,
            sharedInfo: Data("piv-p256".utf8), outputByteCount: 32)

        let nonce = try ChaChaPoly.Nonce(data: Data(repeating: 0, count: 12))
        let sealed = try ChaChaPoly.seal(fileKey.rawData, using: wrapKey, nonce: nonce)
        let body = sealed.ciphertext + sealed.tag

        let tag = Data(SHA256.hash(data: recipientCompressed).prefix(4))
        return "-> piv-p256 \(b64(tag)) \(b64(ephemeralShare))\n" + wrapBase64(body) + "\n"
    }

    // MARK: Streaming encryptor

    /// Incremental age encryptor. Feed plaintext with `update(_:)` and finish
    /// with `finalize()`; the first `update` return also carries the header.
    /// Designed so a large photo/video never needs to be fully resident.
    final class Encryptor {
        private let streamKeyBytes: [UInt8]
        private var counter: UInt64 = 0
        private var buffer = Data()
        private var headerEmitted = false
        private let header: Data
        private let nonce: Data

        init(recipients: [Recipient]) throws {
            let fileKey = SymmetricKey(size: .init(bitCount: 128))  // age file key is 16 bytes
            self.header = try Age.makeHeader(fileKey: fileKey, recipients: recipients)
            // Payload key = HKDF(fileKey, salt: nonce(16 random), info: "payload")
            var n = Data(count: 16)
            let randomStatus = n.withUnsafeMutableBytes { ptr in
                SecRandomCopyBytes(kSecRandomDefault, 16, ptr.baseAddress!)
            }
            guard randomStatus == errSecSuccess else { throw Error.randomGenerationFailed }
            self.nonce = n
            let key = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: fileKey,
                salt: n,
                info: Data("payload".utf8),
                outputByteCount: 32)
            self.streamKeyBytes = Array(key.withUnsafeBytes { Array($0) })
        }

        /// Feed more plaintext. Returns any ciphertext ready to be written.
        func update(_ data: Data) throws -> Data {
            var out = Data()
            if !headerEmitted {
                out.append(header)
                out.append(nonce)
                headerEmitted = true
            }
            buffer.append(data)
            while buffer.count > Age.chunkSize {
                // subdata(in:) on both sides is deliberate: it forces real copies.
                // The prefix/removeFirst idiom left `buffer` as a slice view over
                // its ever-growing backing storage, so the "consumed" bytes were
                // never freed and one encryptor ended up holding the ENTIRE file
                // in memory — the jetsam kill on multi-GB videos.
                let chunk = buffer.subdata(in: 0..<Age.chunkSize)
                buffer = buffer.subdata(in: Age.chunkSize..<buffer.count)
                out.append(try seal(chunk, last: false))
            }
            return out
        }

        /// Finish the stream, sealing the final (possibly empty) chunk.
        func finalize() throws -> Data {
            var out = Data()
            if !headerEmitted {
                out.append(header)
                out.append(nonce)
                headerEmitted = true
            }
            out.append(try seal(buffer, last: true))
            buffer.removeAll()
            return out
        }

        private func seal(_ plaintext: Data, last: Bool) throws -> Data {
            let nonce = try ChaChaPoly.Nonce(data: streamNonce(counter: counter, last: last))
            let key = SymmetricKey(data: Data(streamKeyBytes))
            let sealed = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce)
            counter &+= 1
            return sealed.ciphertext + sealed.tag
        }

        /// STREAM nonce: 11-byte big-endian counter + 1-byte last-chunk flag.
        private func streamNonce(counter: UInt64, last: Bool) -> Data {
            var nonce = Data(count: 12)
            var c = counter
            // Fill the low 8 bytes of the 11-byte counter field (index 3..<11).
            for i in stride(from: 10, through: 3, by: -1) {
                nonce[i] = UInt8(c & 0xff)
                c >>= 8
            }
            nonce[11] = last ? 0x01 : 0x00
            return nonce
        }
    }

    // MARK: One-shot helpers

    /// Encrypt a whole `Data` blob in memory (used for small payloads / tests).
    static func encrypt(_ plaintext: Data, to recipients: [Recipient]) throws -> Data {
        let enc = try Encryptor(recipients: recipients)
        var out = try enc.update(plaintext)
        out.append(try enc.finalize())
        return out
    }

    // MARK: Decryption

    /// Stream-decrypt an age file with an X25519 identity, verifying the header
    /// MAC and every chunk's Poly1305 tag — a successful decrypt is
    /// cryptographic proof the stored object is intact and restorable. Used to
    /// check stored files before trusting them, and to read the repository's
    /// own checkpoints and journals.
    static func decryptFile(at source: URL, to destination: URL, identity: Identity) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var completed = false
        defer {
            if !completed { try? FileManager.default.removeItem(at: destination) }
        }

        // The header is ASCII terminated by "--- <mac>\n", followed immediately
        // by binary payload — so locate the boundary at the BYTE level before
        // any string decoding (decoding header+payload together fails UTF-8).
        let head = try input.read(upToCount: 65536) ?? Data()
        guard head.starts(with: Data("age-encryption.org/v1\n".utf8)) else {
            throw Error.malformed("missing version line")
        }
        guard let macMark = head.range(of: Data("\n--- ".utf8)) else {
            throw Error.malformed("missing header MAC line")
        }
        guard let macNewline = head.range(of: Data("\n".utf8), in: macMark.upperBound..<head.endIndex) else {
            throw Error.malformed("unterminated header")
        }
        let headerByteLength = head.distance(from: head.startIndex, to: macNewline.upperBound)
        guard let stanzasText = String(data: head[head.startIndex..<macMark.lowerBound], encoding: .utf8),
              let macB64 = String(data: head[macMark.upperBound..<macNewline.lowerBound], encoding: .utf8) else {
            throw Error.malformed("non-ASCII header")
        }
        let headerNoMac = stanzasText + "\n---"

        // Parse stanzas and unwrap the file key with our identity.
        let fileKey = try unwrapFileKey(headerText: stanzasText, identity: identity)

        // Verify the header MAC before trusting anything else.
        let macKey = SymmetricKey(data: HKDF<SHA256>.deriveKey(
            inputKeyMaterial: fileKey, salt: Data(), info: Data("header".utf8), outputByteCount: 32))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(headerNoMac.utf8), using: macKey)
        guard b64(Data(mac)) == macB64 else { throw Error.authenticationFailed }

        // Payload: 16-byte nonce, then STREAM chunks of 64KiB+16 (last may be short).
        try input.seek(toOffset: UInt64(headerByteLength))
        guard let nonce = try input.read(upToCount: 16), nonce.count == 16 else {
            throw Error.malformed("missing payload nonce")
        }
        let streamKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: fileKey, salt: nonce, info: Data("payload".utf8), outputByteCount: 32)

        guard FileManager.default.createFile(
            atPath: destination.path,
            contents: nil,
            attributes: [.protectionKey: WorkFolders.plaintextProtection]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        let encChunk = chunkSize + 16
        var counter: UInt64 = 0
        var pending = try input.read(upToCount: encChunk) ?? Data()
        guard pending.count >= 16 else { throw Error.malformed("truncated payload") }
        while true {
            let done = try autoreleasepool { () -> Bool in
                let next = try input.read(upToCount: encChunk) ?? Data()
                let last = next.isEmpty
                if !last && pending.count != encChunk { throw Error.malformed("short interior chunk") }
                var n = Data(count: 12)
                var c = counter
                for i in stride(from: 10, through: 3, by: -1) { n[i] = UInt8(c & 0xff); c >>= 8 }
                n[11] = last ? 0x01 : 0x00
                guard let box = try? ChaChaPoly.SealedBox(combined: n + pending),
                      let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: streamKey)) else {
                    throw Error.authenticationFailed
                }
                if !plain.isEmpty { try output.write(contentsOf: plain) }
                counter &+= 1
                pending = next
                return last
            }
            if done { break }
        }
        completed = true
    }

    /// Find an X25519 stanza our identity can open and recover the file key.
    private static func unwrapFileKey(headerText: String, identity: Identity) throws -> SymmetricKey {
        let ourPub = identity.privateKey.publicKey.rawRepresentation
        let lines = headerText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var i = 1  // skip version line
        while i < lines.count {
            guard lines[i].hasPrefix("-> ") else { i += 1; continue }
            let args = lines[i].dropFirst(3).split(separator: " ").map(String.init)
            // Body: base64 lines wrapped at 64 columns; a line shorter than 64 ends it.
            var body = ""
            var j = i + 1
            while j < lines.count, !lines[j].hasPrefix("-> ") {
                body += lines[j]
                let lineLen = lines[j].count
                j += 1
                if lineLen < 64 { break }
            }
            i = j
            guard args.first == "X25519", args.count == 2,
                  let eph = b64decode(args[1]), eph.count == 32,
                  let wrapped = b64decode(body), wrapped.count == 32,
                  let ephKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: eph),
                  let shared = try? identity.privateKey.sharedSecretFromKeyAgreement(with: ephKey)
            else { continue }

            var salt = Data()
            salt.append(eph)
            salt.append(ourPub)
            let wrapKey = shared.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: salt,
                sharedInfo: Data(x25519Info.utf8), outputByteCount: 32)
            let zeroNonce = Data(repeating: 0, count: 12)
            if let box = try? ChaChaPoly.SealedBox(combined: zeroNonce + wrapped),
               let fileKey = try? ChaChaPoly.open(box, using: wrapKey), fileKey.count == 16 {
                return SymmetricKey(data: fileKey)
            }
        }
        throw Error.noMatchingKey
    }

    /// Decode age's unpadded standard base64.
    private static func b64decode(_ s: String) -> Data? {
        var padded = s
        while padded.count % 4 != 0 { padded += "=" }
        return Data(base64Encoded: padded)
    }

    // MARK: Base64 helpers (age uses RFC 4648 std base64 with no padding)

    private static func b64(_ data: Data) -> String {
        var s = data.base64EncodedString()
        while s.hasSuffix("=") { s.removeLast() }
        return s
    }

    /// age wraps stanza bodies at 64 columns.
    private static func wrapBase64(_ data: Data) -> String {
        let full = b64(data)
        var lines: [String] = []
        var idx = full.startIndex
        while idx < full.endIndex {
            let end = full.index(idx, offsetBy: 64, limitedBy: full.endIndex) ?? full.endIndex
            lines.append(String(full[idx..<end]))
            idx = end
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n")
    }
}

private extension SymmetricKey {
    var rawData: Data { withUnsafeBytes { Data($0) } }
}
