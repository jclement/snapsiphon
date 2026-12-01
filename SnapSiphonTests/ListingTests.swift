import XCTest
@testable import SnapSiphon

/// A listing that's wrong or cut short must never look empty or complete. A
/// HEAD's 404 alone must never mean that a file is missing.
@MainActor
final class ListingTests: RepositoryTestCase {
    private typealias Reply = (status: Int, body: String)

    nonisolated private static let loginPage = """
        <?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><body>Log in</body></html>
        """
    nonisolated private static let cutShort = "<IsTruncated>true</IsTruncated>"

    /// Replies that say nothing reliable about what's in storage.
    private let unreliable: [(String, Reply)] = [
        ("login page", (200, loginPage)),
        ("empty reply", (200, "")),
        ("not XML", (200, "Service available")),
        ("broken XML", (200, "<ListBucketResult><Contents>")),
        ("an error as a 200", (200, "<Error><Code>InternalError</Code></Error>")),
        ("another kind of listing", (200, "<ListVersionsResult></ListVersionsResult>")),
        ("a listing inside a page", (200, "<html>\(FakeBucket.listing(of: []))</html>")),
        ("cut short", (200, FakeBucket.listing(of: [], cutShort))),
        ("cut short, empty token",
         (200, FakeBucket.listing(of: [], cutShort + "<NextContinuationToken> </NextContinuationToken>"))),
        ("cut short, as a number", (200, FakeBucket.listing(of: [], "<IsTruncated>1</IsTruncated>"))),
        ("unclear whether there's more", (200, FakeBucket.listing(of: [], "<IsTruncated>maybe</IsTruncated>"))),
        ("an object with no key", (200, "<ListBucketResult><Contents><Size>1</Size></Contents></ListBucketResult>")),
        ("for a different prefix", (200, FakeBucket.listing(of: [], "<Prefix>somewhere/else</Prefix>"))),
        ("a key in another folder", (200, FakeBucket.listing(of: ["elsewhere/checkpoints/000001/checkpoint.age"]))),
        ("refused", (403, "<Error><Code>AccessDenied</Code></Error>")),
    ]

    /// Replace listings of files, but not of the repository's own metadata.
    private func replyToFileListings(_ reply: @escaping (_ prefix: String, _ token: String?) -> Reply?) {
        FakeBucket.with {
            $0.listReply = { prefix, token in
                prefix.contains("checkpoints/") ? nil : reply(prefix, token)
            }
        }
    }

    private var fileListings: [String] {
        FakeBucket.with { $0.listedPrefixes }.filter { !$0.contains("checkpoints/") }
    }

    private func key(_ id: String) -> String {
        String(phone.blobPath(id).dropFirst("/photos/".count))
    }

    private func assertMalformed(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                                 _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(what): must not be believed", file: file, line: line)
        } catch S3Error.malformedResponse {
        } catch S3Error.http(403, _) where what.contains("refused") {
        } catch {
            XCTFail("\(what): \(error)", file: file, line: line)
        }
    }

    /// An index 0.2.6 left behind, either updated or taken over by another phone.
    private func openLegacy(_ name: String, file: File, reload: Bool) async throws {
        let folder = try await makeLegacyDestinationChange(name, rowState: "failed", file: file)
        phone = reload ? try newPhone("new \(name)") : try TestPhone(folder, key: key, defaults: defaults)
        phone.prefix = "b-folder"
        if reload { try await phone.reload() }
        XCTAssertEqual(try phone.index.unconfirmedRecords().map(\.localIdentifier), ["p"], name)
        FakeBucket.with { $0.listedPrefixes = [] }
    }

    private func assertStillQueued(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let row = phone.index.record(for: "p")
        XCTAssertEqual(row?.state, .failed, name, file: file, line: line)
        XCTAssertEqual(row?.lastError, "Verify: size mismatch", name, file: file, line: line)
    }

    // MARK: After a HEAD's 404

    func testListedFileStaysVisibleWhenHeadSaysItIsMissing() async throws {
        for reload in [false, true] {
            let name = "HEAD is wrong, \(reload ? "taken over" : "updated")"
            try await openLegacy(name, file: .present, reload: reload)
            FakeBucket.with { $0.headsAlwaysMissing = true }
            try await phone.checkpoint()
            XCTAssertEqual(fileListings, [key("p")], "The exact key, once")
            XCTAssertTrue(phone.index.hasStoredCopy("p"), name)
            assertStillQueued(name)
            try await assertRecovers(["p"], name)
        }
    }

    func testFileMissingFromBothIsNotClaimed() async throws {
        for reload in [false, true] {
            let name = "missing from both, \(reload ? "taken over" : "updated")"
            try await openLegacy(name, file: .missing, reload: reload)
            try await phone.checkpoint()
            XCTAssertEqual(fileListings, [key("p")])
            XCTAssertFalse(phone.index.mayBeStored("p"), name)
            assertStillQueued(name)
            try await assertRecovers([], name)
        }
    }

    func testNothingIsListedWhenHeadFindsTheFileOrFails() async throws {
        try await openLegacy("HEAD fails", file: .present, reload: false)
        FakeBucket.with { $0.refuseHeads = true }
        do { try await phone.checkpoint(); XCTFail("Couldn't look") } catch S3Error.http(403, _) {}
        XCTAssertEqual(fileListings, [])
        FakeBucket.with { $0.refuseHeads = false }
        try await phone.checkpoint()
        XCTAssertEqual(fileListings, [])
        XCTAssertTrue(phone.index.hasStoredCopy("p"))
    }

    /// Nothing is decided on an unreliable reply. A later retry gets it right.
    func testUnreliableListingDecidesNothing() async throws {
        for reload in [false, true] {
            for file in File.allCases {
                for (what, reply) in unreliable + [
                    ("encoded without saying so", (200, "")),
                ] {
                    let name = "\(what), \(file), \(reload ? "taken over" : "updated")"
                    try await openLegacy(name, file: file, reload: reload)
                    let before = metadata
                    FakeBucket.with { $0.headsAlwaysMissing = true }
                    let wanted = key("p")
                    replyToFileListings { _, _ in
                        guard what == "encoded without saying so" else { return reply }
                        return (200, FakeBucket.listing(of: [SigV4.uriEncode(wanted, encodeSlash: true)]))
                    }
                    await assertMalformed(name) { try await self.phone.checkpoint() }
                    XCTAssertEqual(metadata, before, name)
                    XCTAssertNil(try phone.index.pendingWrite(), name)
                    XCTAssertEqual(try phone.index.unconfirmedRecords().map(\.journaled), [true], name)
                    XCTAssertTrue(phone.index.mayBeStored("p"), name)
                    assertStillQueued(name)

                    FakeBucket.with { $0.listReply = nil }
                    try await phone.checkpoint()
                    XCTAssertEqual(phone.index.hasStoredCopy("p"), file == .present, name)
                    assertStillQueued(name)
                    try await assertRecovers(file == .present ? ["p"] : [], "after \(name)")
                }
            }
        }
    }

    /// The prefix also matches longer keys. They aren't this file, and the
    /// exact key can come after them, on a later page.
    func testOnlyTheExactKeyCounts() async throws {
        for file in File.allCases {
            let name = "longer key, \(file)"
            try await openLegacy(name, file: file, reload: false)
            FakeBucket.with { $0.headsAlwaysMissing = true }
            let (wanted, isPresent) = (key("p"), file == .present)
            replyToFileListings { _, token in
                token == nil
                    ? (200, FakeBucket.listing(of: ["\(wanted)-longer"], """
                        <IsTruncated>true</IsTruncated><NextContinuationToken>2</NextContinuationToken>
                        """))
                    : (200, FakeBucket.listing(of: isPresent ? [wanted] : ["\(wanted)-longest"]))
            }
            try await phone.checkpoint()
            XCTAssertEqual(fileListings.count, 2, "Both pages")
            XCTAssertEqual(phone.index.hasStoredCopy("p"), isPresent, name)
            try await assertRecovers(isPresent ? ["p"] : [], name)
        }
    }

    /// Saved answers survive a failure, and only the rest are asked again.
    func testPartialAnswersAreKeptAndTheRestAreRetried() async throws {
        try await startRepository()
        for id in ["there", "gone"] { try phone.upload(id) }
        try await phone.flush()
        for id in ["there", "gone"] { phone.index.requeue(id, reason: "Verify: size mismatch") }
        FakeBucket.with { $0.objects[phone.blobPath("gone")] = nil }
        let image = root.appendingPathComponent("older version")
        try Self.copyState(from: phone.directory, to: image)
        do {
            let old = try SQLiteDatabase(path: image.appendingPathComponent("index.sqlite").path)
            old.exec("DROP TABLE stored_copies;")
        }
        phone = try TestPhone(image, key: key, defaults: defaults)
        XCTAssertEqual(try phone.index.unconfirmedRecords().count, 2)
        let before = metadata
        FakeBucket.with { $0.headsAlwaysMissing = true; $0.listedPrefixes = [] }
        // The first gets its real answer, and the second a login page.
        replyToFileListings { prefix, _ in
            let asked = FakeBucket.with { $0.listedPrefixes }.filter { !$0.contains("checkpoints/") }
            return asked.first == prefix ? nil : (200, Self.loginPage)
        }
        await assertMalformed("second answer") { try await self.phone.checkpoint() }
        let left = try phone.index.unconfirmedRecords().map(\.localIdentifier)
        XCTAssertEqual(left.count, 1, "The first answer is kept")
        XCTAssertEqual(metadata, before)

        FakeBucket.with { $0.listReply = nil; $0.listedPrefixes = [] }
        try await phone.checkpoint()
        XCTAssertEqual(fileListings, left.map(key), "Only the other is asked about again")
        XCTAssertTrue(phone.index.hasStoredCopy("there"))
        XCTAssertFalse(phone.index.mayBeStored("gone"))
        try await assertRecovers(["a", "there"], "partial answers, then a retry")
    }

    /// Detached between the HEAD and the listing's answer.
    func testListingAnswerIsIgnoredOnceDetached() async throws {
        for file in File.allCases {
            try await openLegacy("detached, \(file)", file: file, reload: false)
            FakeBucket.with { $0.headsAlwaysMissing = true }
            let (index, before) = (phone.index, metadata)
            replyToFileListings { _, _ in
                index.detachFromRepository()
                return nil
            }
            await assertThrows(.positionChanged) { try await self.phone.checkpoint() }
            XCTAssertEqual(try index.unconfirmedRecords().map(\.localIdentifier), ["p"])
            XCTAssertFalse(index.hasStoredCopy("p"))
            XCTAssertEqual(metadata, before)
        }
    }

    // MARK: Every listing

    /// The folder already has a repository, so an unreliable listing must not
    /// make it look empty. Includes storage that would allow it to be replaced.
    func testUnreliableListingNeverStartsARepository() async throws {
        for (what, reply) in unreliable {
            try await onEachKindOfStore { store in
                try await startRepository()
                let before = metadata
                let other = try newPhone("other \(UUID().uuidString)")
                try other.upload("b")
                FakeBucket.with { $0.listReply = { _, _ in reply } }
                await assertMalformed("\(what), \(store)") { try await other.checkpoint() }
                XCTAssertEqual(metadata, before, "\(what), \(store)")
                XCTAssertNil(try other.index.pendingWrite())
                XCTAssertEqual(other.index.chainPosition, .unattached)

                FakeBucket.with { $0.listReply = nil }
                let head = try await other.settle()
                XCTAssertEqual(head, .unattached([slot(1, 0), slot(1, 1)]))
                try await assertRecovers(["a"], "not replaced after \(what), \(store)")
            }
        }
    }

    /// The first page ends at an older generation. Reload must not use it.
    func testCutShortListingNeverReloadsAnOlderGeneration() async throws {
        try await startRepository()
        try await phone.checkpoint()
        try phone.upload("b")
        try await phone.flush()
        let reloading = try newPhone("reloading")
        try reloading.upload("local")
        let older = [slot(1, 0), slot(1, 1)].map { "p/\($0.key)" }
        let next = "<NextContinuationToken>2</NextContinuationToken>"
        let replies: [(String, (String?) -> Reply)] = [
            ("no token", { _ in (200, FakeBucket.listing(of: older, Self.cutShort)) }),
            ("repeats a token", { _ in (200, FakeBucket.listing(of: older, Self.cutShort + next)) }),
            ("second page is a login page", { token in
                token == nil ? (200, FakeBucket.listing(of: older, Self.cutShort + next)) : (200, Self.loginPage)
            }),
        ]
        for (what, reply) in replies {
            FakeBucket.with { $0.listReply = { _, token in reply(token) } }
            await assertMalformed(what) { try await reloading.reload() }
            XCTAssertEqual(reloading.index.chainPosition, .unattached, what)
            XCTAssertEqual(reloading.index.allIdentifiers(), ["local"], what)
        }
        // Real pages still work, whatever their size.
        for size in [1, 2, 3, 100] {
            FakeBucket.with { $0.listReply = nil; $0.listPageSize = size }
            let replay = try await reloading.reload()
            XCTAssertEqual(replay.position.generation, 2, "\(size) per page")
            XCTAssertEqual(reloading.index.allIdentifiers(), ["a", "b"])
        }
        try await assertRecovers(["a", "b"], "reloaded from several pages")
    }

    /// Verify reads this whole listing before it queues anything, so when the
    /// listing throws, nothing is queued.
    func testVerifysListingNeverLooksEmptyOrComplete() async throws {
        try await startRepository()
        try phone.upload("b")
        func readAll() async throws -> Set<String> {
            var found = Set<String>()
            var pages = phone.client.listing(subPrefix: "objects/")
            while let page = try await pages.next() { found.formUnion(page.objects.map(\.key)) }
            return found
        }
        for (what, reply) in unreliable {
            FakeBucket.with { $0.listReply = { _, _ in reply } }
            await assertMalformed(what) { _ = try await readAll() }
            // The same on a later page.
            let first = FakeBucket.listing(of: [key("a")], Self.cutShort
                + "<NextContinuationToken>2</NextContinuationToken>")
            FakeBucket.with { $0.listReply = { _, token in token == nil ? (200, first) : reply } }
            await assertMalformed("\(what), second page") { _ = try await readAll() }
        }
        for size in [1, 2, 100] {
            FakeBucket.with { $0.listReply = nil; $0.listPageSize = size }
            let found = try await readAll()
            XCTAssertEqual(found, [key("a"), key("b")], "\(size) per page")
        }
    }

    /// Tokens that go round in a circle are caught, not followed forever.
    func testRepeatedTokensStopEveryListing() async throws {
        for cycle in [["1"], ["1", "2"], ["1", "2", "3"]] {
            FakeBucket.with {
                $0.listedPrefixes = []
                $0.listReply = { _, token in
                    // Ends in the end, so a missing check fails the test
                    // instead of hanging it.
                    if FakeBucket.with({ $0.listedPrefixes.count }) > 20 {
                        return (200, FakeBucket.listing(of: []))
                    }
                    let at = token.flatMap { cycle.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
                    let next = cycle[at % cycle.count]
                    return (200, FakeBucket.listing(of: [], "<NextContinuationToken>\(next)</NextContinuationToken>"))
                }
            }
            for (what, read) in [
                ("metadata", { _ = try await RepositoryChain.listSlots(client: self.phone.client) }),
                ("exact key", { _ = try await self.phone.client.isListed(key: "p/x") }),
            ] as [(String, () async throws -> Void)] {
                FakeBucket.with { $0.listedPrefixes = [] }
                await assertMalformed("\(what), \(cycle)") { try await read() }
                XCTAssertEqual(FakeBucket.with { $0.listedPrefixes.count }, cycle.count + 1)
            }
        }
    }

    /// Everything here is optional, or allowed to vary between providers.
    func testValidListingsAreStillAccepted() async throws {
        let client = phone.client
        func keys(_ body: String) async throws -> [String] {
            FakeBucket.with { $0.listReply = { _, token in token == nil ? (200, body) : nil } }
            var found: [String] = []
            var pages = client.listing(subPrefix: "objects/")
            while let page = try await pages.next() { found += page.objects.map(\.key) }
            return found
        }
        let one = "<Contents><Key>p/objects/k</Key><Size>5</Size></Contents>"
        for (body, expected) in [
            ("<ListBucketResult/>", []),
            ("<ListBucketResult><Name>an-alias</Name><Prefix/></ListBucketResult>", []),
            ("<ListBucketResult><Prefix>\(client.fullKey(for: "objects/"))</Prefix></ListBucketResult>", []),
            ("<ListBucketResult><Prefix>/\(client.fullKey(for: "objects"))</Prefix></ListBucketResult>", []),
            ("<ListBucketResult><Prefix>\(SigV4.uriEncode(client.fullKey(for: "objects/"), encodeSlash: true))</Prefix></ListBucketResult>", []),
            ("<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>", []),
            ("<ListBucketResult><IsTruncated>0</IsTruncated><NextContinuationToken/></ListBucketResult>", []),
            ("<ListBucketResult><IsTruncated/>\(one)</ListBucketResult>", ["p/objects/k"]),
            ("<?xml version=\"1.0\"?>\n<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><IsTruncated>False</IsTruncated>\(one)</ListBucketResult>", ["p/objects/k"]),
            ("<s3:ListBucketResult xmlns:s3=\"http://s3.amazonaws.com/doc/2006-03-01/\"><s3:Contents><s3:Key>p/objects/k</s3:Key></s3:Contents></s3:ListBucketResult>", ["p/objects/k"]),
            // Only the listing's own fields count, not ones further down.
            ("<ListBucketResult><Contents><Key>p/objects/k</Key><Owner><Key>no</Key></Owner></Contents><CommonPrefixes><Prefix>x</Prefix><IsTruncated>true</IsTruncated></CommonPrefixes></ListBucketResult>", ["p/objects/k"]),
        ] as [(String, [String])] {
            FakeBucket.with { $0.listedPrefixes = [] }
            let found = try await keys(body)
            XCTAssertEqual(found, expected, body)
            XCTAssertEqual(FakeBucket.with { $0.listedPrefixes.count }, 1, "An empty token isn't one: \(body)")
        }

        // A token is followed even if IsTruncated is missing or says false.
        try phone.upload("a")
        for truncated in ["", "<IsTruncated>false</IsTruncated>"] {
            let found = try await keys("<ListBucketResult>\(one)\(truncated)<NextContinuationToken>t</NextContinuationToken></ListBucketResult>")
            XCTAssertEqual(found, ["p/objects/k", key("a")])
        }
    }

    func testExactKeyMustBeSentAsItIs() async throws {
        let wanted = "my photos/objects/ab/a+b"
        let percent = SigV4.uriEncode(wanted, encodeSlash: true)
        let plus = percent.replacingOccurrences(of: "%20", with: "+")
        let url = "<EncodingType>url</EncodingType>"
        func listed(_ key: String, _ extra: String = "") async throws -> Bool {
            FakeBucket.with { $0.listReply = { _, _ in (200, FakeBucket.listing(of: [key], extra)) } }
            return try await phone.client.isListed(key: wanted)
        }
        for (name, extra) in [(wanted, ""), (wanted, url),
                              (wanted, "<Prefix></Prefix>"), (wanted, "<Prefix>\(wanted)</Prefix>"),
                              (wanted, "<Prefix>/\(wanted)/</Prefix>"), (wanted, "\(url)<Prefix>\(percent)</Prefix>"),
                              (wanted, "\(url)<Prefix>\(plus)</Prefix>"),
                              (wanted, "<Name>another-alias</Name>")] {
            let found = try await listed(name, extra)
            XCTAssertTrue(found, "\(name) \(extra)")
        }
        for (name, extra) in [("\(wanted)-longer", ""), ("\(wanted)x", url)] {
            let found = try await listed(name, extra)
            XCTAssertFalse(found, "\(name) \(extra)")
        }
        for (name, extra) in [("x/\(wanted)", ""), (percent, ""), (plus, ""), (percent, url), (plus, url),
                              (percent, "\(url)<Prefix>\(percent)</Prefix>"),
                              (plus, "\(url)<Prefix>\(plus)</Prefix>"), ("\(percent)x", url),
                              (wanted, "<Prefix>my photos/objects/ab/</Prefix>")] {
            await assertMalformed("\(name) \(extra)") { _ = try await listed(name, extra) }
        }
    }

    /// Every way a server might send keys.
    private let encodings: [(String, (String) -> String)] = [
        ("nothing", { $0 }),
        ("everything", { SigV4.uriEncode($0, encodeSlash: true) }),
        ("all but slashes", { SigV4.uriEncode($0, encodeSlash: false) }),
        ("spaces as +", { SigV4.uriEncode($0, encodeSlash: true).replacingOccurrences(of: "%20", with: "+") }),
        ("all but slashes and +", {
            SigV4.uriEncode($0, encodeSlash: false).replacingOccurrences(of: "%2B", with: "+")
        }),
    ]
    private let folders = ["p", "my photos", "a+b", "a+b c", "100%", "a%20b", "\u{e9}t\u{e9}", ""]

    /// An encoded form of the key might be the file, so it must never count as
    /// missing, whatever the server says about encoding.
    func testEncodedExactKeyNeverCountsAsMissing() async throws {
        let name = Repo.objectKey(uuid: String(repeating: "25", count: 32), sharded: true)
        for folder in folders + ["%25", "%2525", "25%25"] {
            let client = FakeBucket.client(prefix: folder)
            let wanted = client.fullKey(for: name)
            for (how, encode) in encodings {
                for extra in ["", "<EncodingType>url</EncodingType>"] {
                    for sent in [encode(wanted), encode(encode(wanted))] {
                        let what = "'\(folder)', \(how), \(extra), \(sent)"
                        FakeBucket.with { $0.listReply = { _, _ in (200, FakeBucket.listing(of: [sent], extra)) } }
                        if sent == wanted {
                            let found = try await client.isListed(key: wanted)
                            XCTAssertTrue(found, what)
                        } else {
                            await assertMalformed(what) { _ = try await client.isListed(key: wanted) }
                        }
                    }
                }
            }
        }
    }

    /// A fresh install must find the repository or stop. It must never start
    /// another one. If encoding changes the keys, it has to stop, because the
    /// restore script couldn't find them. Also covers checking the head and
    /// Reload.
    func testEncodedListingNeverHidesARepository() async throws {
        for (number, folder) in folders.enumerated() {
            try await onEachKindOfStore { store in
                phone.prefix = folder
                try await startRepository()
                let before = metadata
                listings = []
                for (how, encode) in encodings {
                    for isDeclared in [true, false] {
                        let name = "'\(folder)', \(how), declared: \(isDeclared), \(store)"
                        let fresh = try newPhone("fresh \(UUID().uuidString)")
                        fresh.prefix = folder
                        try fresh.upload("local")
                        FakeBucket.with { $0.listEncoding = (encode, isDeclared) }
                        let asked = fresh.client.fullKey(for: "checkpoints/")
                        let isAccepted = (try? await fresh.settle()) != nil
                        listings.append(SavedListing(reply: FakeBucket.with { $0.lastListing },
                                                     isAccepted: isAccepted))
                        if encode(asked) == asked {
                            let found = try await fresh.settle()
                            XCTAssertEqual(found, .unattached([slot(1, 0), slot(1, 1)]), name)
                            let head = try await phone.settle()
                            XCTAssertEqual(head, .current, name)
                            try await fresh.reload()
                            XCTAssertEqual(fresh.index.allIdentifiers(), ["a"], name)
                        } else {
                            await assertMalformed(name) { try await fresh.checkpoint() }
                            await assertMalformed(name) { _ = try await self.phone.settle() }
                            await assertMalformed(name) { try await fresh.reload() }
                            XCTAssertEqual(fresh.index.chainPosition, .unattached, name)
                            XCTAssertEqual(fresh.index.allIdentifiers(), ["local"], name)
                        }
                        XCTAssertNil(try fresh.index.pendingWrite(), name)
                        XCTAssertEqual(metadata, before, name)
                        FakeBucket.with { $0.listEncoding = nil }
                    }
                }
                try await assertRecovers(["a"], "encoded listing, folder \(number), \(store)")
                listings = []
            }
        }
    }

    /// The listing Verify and Verify match read. Every page must have the keys
    /// as they are, or it throws.
    func testVerifysListingRefusesEncodedKeys() async throws {
        func readAll() async throws -> Set<String> {
            var found = Set<String>()
            var pages = phone.client.listing(subPrefix: "objects/")
            while let page = try await pages.next() { found.formUnion(page.objects.map(\.key)) }
            return found
        }
        for folder in folders {
            FakeBucket.reset()
            phone = try newPhone("verify \(UUID().uuidString)")
            phone.prefix = folder
            try phone.upload("a")
            try phone.upload("b")
            let stored = Set(["a", "b"].map { String(phone.blobPath($0).dropFirst("/photos/".count)) })
            let sorted = stored.sorted()
            for (how, encode) in encodings {
                for isDeclared in [true, false] {
                    let name = "'\(folder)', \(how), declared: \(isDeclared)"
                    let asked = phone.client.fullKey(for: "objects/")
                    let isReadable = encode(asked) == asked
                    for size in [1, 100] {
                        FakeBucket.with {
                            $0.listReply = nil
                            $0.listPageSize = size
                            $0.listEncoding = (encode, isDeclared)
                        }
                        if isReadable {
                            let found = try await readAll()
                            XCTAssertEqual(found, stored, "\(name), \(size) per page")
                        } else {
                            await assertMalformed(name) { _ = try await readAll() }
                        }
                    }
                    // Only the second page is encoded.
                    let next = Self.cutShort + "<NextContinuationToken>2</NextContinuationToken>"
                    let declaration = isDeclared ? "<EncodingType>url</EncodingType>" : ""
                    FakeBucket.with {
                        $0.listEncoding = nil
                        $0.listReply = { _, token in
                            token == nil ? (200, FakeBucket.listing(of: [sorted[0]], next))
                                : (200, FakeBucket.listing(of: [encode(sorted[1])], declaration))
                        }
                    }
                    if isReadable {
                        let found = try await readAll()
                        XCTAssertEqual(found, stored, "\(name), second page")
                    } else {
                        await assertMalformed("\(name), second page") { _ = try await readAll() }
                    }
                }
            }
        }
    }

    /// Whether each key is accepted, always exactly as sent. None of these
    /// replies says which prefix it's for.
    func testListedKeysMustBeUnderTheRequestedPrefix() async throws {
        let url = "<EncodingType>url</EncodingType>"
        for (folder, sent, extra, isAccepted) in [
            ("p", "p/objects/k", "", true),
            ("p", "p/objects/k", url, true),
            ("p", "elsewhere/objects/k", "", false),
            ("p", "elsewhere/objects/k", url, false),
            ("p", "p/objects-old/k", "", false),
            ("", "checkpoints/k", "", false),
            ("", "objects%2Fk", "", false),
            ("", "objects%2Fk", url, false),
            // Never decoded, even if the server says they're encoded.
            ("p", "p/objects/%zz", url, true),
            ("p", "p/objects/a+b%20c", url, true),
            ("a%20b", "a%20b/objects/k", url, true),
            ("a b", "a%20b/objects/k", url, false),
            ("a b", "a+b/objects/k", url, false),
            // Never trimmed.
            ("p", " p/objects/k", "", false),
            ("p", "\np/objects/k\n", "", false),
            ("p", "p/objects/k \n", "", true),
            // Another Unicode form is another folder.
            ("\u{e9}", "\u{e9}/objects/k", "", true),
            ("\u{e9}", "e\u{301}/objects/k", "", false),
            ("\u{e9}", "%C3%A9/objects/k", url, false),
            // To Swift, this slash and mark are one character.
            ("p", "p/objects/\u{301}k", "", true),
        ] as [(String, String, String, Bool)] {
            let name = "'\(folder)', \(sent) \(extra)"
            FakeBucket.with { $0.listReply = { _, _ in (200, FakeBucket.listing(of: [sent], extra)) } }
            var pages = FakeBucket.client(prefix: folder).listing(subPrefix: "objects/")
            if isAccepted {
                let page = try await pages.next()
                XCTAssertEqual(page?.objects.map { Array($0.key.utf8) }, [Array(sent.utf8)], name)
            } else {
                await assertMalformed(name) { _ = try await pages.next() }
                // One bad key is enough, wherever it is.
                let good = FakeBucket.client(prefix: folder).fullKey(for: "objects/good")
                for keys in [[good, sent], [sent, good]] {
                    FakeBucket.with { $0.listReply = { _, _ in (200, FakeBucket.listing(of: keys, extra)) } }
                    var mixed = FakeBucket.client(prefix: folder).listing(subPrefix: "objects/")
                    await assertMalformed("\(name), with a good key") { _ = try await mixed.next() }
                }
            }
        }
    }

    /// Tokens aren't keys, so they're never decoded.
    func testTokensAreSentBackUnchanged() async throws {
        // Decoding would change the first. The second can't be decoded.
        for (token, extra) in ["a%2Bb+c%20d", "a%2Bb+c%/\u{e9}=="].flatMap({ token in
            ["", "<EncodingType>url</EncodingType>"].map { (token, $0) }
        }) {
            var received: [String?] = []
            let lock = NSLock()
            FakeBucket.with {
                $0.listReply = { _, sent in
                    lock.withLock { received.append(sent) }
                    let next = sent == nil ? "<NextContinuationToken>\(token)</NextContinuationToken>" : ""
                    return (200, FakeBucket.listing(of: ["p/objects/k"], extra + next))
                }
            }
            var pages = phone.client.listing(subPrefix: "objects/")
            while try await pages.next() != nil {}
            XCTAssertEqual(lock.withLock { received }, [nil, token], "\(token) \(extra)")
        }
    }

    /// With no folder there's no prefix to check, and other files in the
    /// bucket, whatever their names, don't matter.
    func testConnectionTestAllowsAnyKeysWithNoFolder() async throws {
        for extra in ["", "<EncodingType>url</EncodingType>"] {
            FakeBucket.with { $0.listReply = { _, _ in (200, FakeBucket.listing(of: ["x/y", "%zz", "%FF"], extra)) } }
            try await FakeBucket.client(prefix: "").testConnection()
            await assertMalformed("with a folder") { try await FakeBucket.client(prefix: "p").testConnection() }
            // Every object still needs a key.
            FakeBucket.with { $0.listReply = { _, _ in (200, FakeBucket.listing(of: ["x", ""], extra)) } }
            await assertMalformed("no key") { try await FakeBucket.client(prefix: "").testConnection() }
        }
    }

    func testARealEmptyListingStillStartsARepository() async throws {
        for body in ["<ListBucketResult/>", FakeBucket.listing(of: [], "<IsTruncated>false</IsTruncated>")] {
            FakeBucket.reset()
            phone = try newPhone("new \(UUID().uuidString)")
            FakeBucket.with { state in
                state.listReply = { _, _ in
                    FakeBucket.with { $0.objects.isEmpty } ? (200, body) : nil
                }
            }
            let made = try await phone.checkpoint()
            XCTAssertEqual(made, slot(1, 0))
        }
    }

    /// This can appear in the middle of a backup, or in Verify or Reload. So it
    /// can't say nothing was backed up, or tell everyone to change folders.
    func testUnusableNamesAreExplained() async throws {
        FakeBucket.with { $0.listReply = { _, _ in (200, FakeBucket.listing(of: ["my%20photos/objects/k"])) } }
        do {
            var pages = FakeBucket.client(prefix: "my photos").listing(subPrefix: "objects/")
            _ = try await pages.next()
            XCTFail("The script couldn't use these")
        } catch {
            let message = error.localizedDescription
            for part in ["can't safely use", "no backup in this folder yet", "may help",
                         "letters, numbers and hyphens", "already a backup here, don't change the folder"] {
                XCTAssertTrue(message.contains(part), message)
            }
            XCTAssertFalse(message.contains("nothing was backed up"), message)
        }
    }

    /// What someone sees in Storage settings if a login page answers.
    func testConnectionTestExplainsALoginPage() async throws {
        FakeBucket.with { $0.listReply = { _, _ in (200, Self.loginPage) } }
        do {
            try await phone.client.testConnection()
            XCTFail("That isn't storage")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("login page or proxy"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("<html>"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("Check the endpoint"), error.localizedDescription)
        }
    }
}
