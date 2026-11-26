//
//  R2SyncTests.swift
//  TamioModuleTests
//

@testable import TamioModule
import CryptoKit
import Foundation
import XCTest

final class R2SyncTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var addedMachineIDs: [UUID] = []

    override func setUp() {
        suiteName = "sb.moe.tamio.r2tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        addedMachineIDs = []
    }

    @MainActor
    override func tearDown() async throws {
        if !addedMachineIDs.isEmpty {
            var group = TamioStore.shared.machineGroup
            for id in addedMachineIDs {
                group.delete(id)
            }
            TamioStore.shared.machineGroup = group
        }
        TamioStore.shared.removeDefault(.syncPassphrase)
        TamioStore.shared.removeDefault(.syncState)
        TamioStore.shared.removeDefault(.r2SyncConfig)
        TamioStore.shared.flushPendingWrites()
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - R2SyncConfig URL & validation

    func testConfigNormalizesBareAccountIDAndBuildsURLs() throws {
        let config = R2SyncConfig(
            endpoint: "0123456789abcdef0123456789abcdef",
            bucket: "tamio-sync",
            objectKey: "tamio/sync.v1.json",
            accessKeyID: "test-access-key-id",
            secretAccessKey: "secret-key"
        )
        XCTAssertNil(config.validationProblem)
        XCTAssertEqual(
            try config.resolvedBucketURL().absoluteString,
            "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/tamio-sync"
        )
        XCTAssertEqual(
            try config.resolvedObjectURL().absoluteString,
            "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/tamio-sync/tamio/sync.v1.json"
        )
    }

    func testConfigDeduplicatesTrailingBucketInEndpointURL() throws {
        let config = R2SyncConfig(
            endpoint: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/tamio-sync/",
            bucket: "tamio-sync",
            objectKey: "/tamio/sync.v1.json",
            accessKeyID: "key-id",
            secretAccessKey: "secret-key"
        )
        XCTAssertEqual(
            try config.resolvedBucketURL().absoluteString,
            "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/tamio-sync"
        )
        XCTAssertEqual(
            try config.resolvedObjectURL().absoluteString,
            "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/tamio-sync/tamio/sync.v1.json"
        )
    }

    func testConfigUsesBucketFromEndpointPathWhenBucketEmpty() throws {
        let config = R2SyncConfig(
            endpoint: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/tamio-sync",
            bucket: "",
            objectKey: "sync.v1.json",
            accessKeyID: "key-id",
            secretAccessKey: "secret-key"
        )
        XCTAssertNil(config.validationProblem)
        XCTAssertEqual(
            try config.resolvedBucketURL().absoluteString,
            "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/tamio-sync"
        )
        XCTAssertEqual(
            try config.resolvedObjectURL().absoluteString,
            "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/tamio-sync/sync.v1.json"
        )
    }

    func testConfigValidationRejectsIncompleteOrMalformedValues() {
        var config = R2SyncConfig()
        XCTAssertNotNil(config.validationProblem)

        config.endpoint = "https://example.r2.cloudflarestorage.com"
        config.accessKeyID = "key"
        config.secretAccessKey = "secret"
        XCTAssertNotNil(config.validationProblem, "missing bucket should be rejected")

        config.bucket = "tamio-sync"
        XCTAssertNil(config.validationProblem)

        config.endpoint = "ftp://example.r2.cloudflarestorage.com"
        XCTAssertNotNil(config.validationProblem, "non-http scheme should be rejected")
    }

    // MARK: - AWS Signature V4

    func testAWSSigV4MatchesOfficialAWSGetObjectTestVector() throws {
        // Official AWS S3 Signature Version 4 GetObject example.
        let url = try XCTUnwrap(URL(string: "https://examplebucket.s3.amazonaws.com/test.txt"))
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=0-9", forHTTPHeaderField: "Range")

        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2013
        components.month = 5
        components.day = 24
        components.hour = 0
        components.minute = 0
        components.second = 0
        let date = try XCTUnwrap(components.date)

        let signed = try AWSSigV4Signer.sign(
            request: request,
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region: "us-east-1",
            service: "s3",
            date: date
        )

        XCTAssertEqual(signed.value(forHTTPHeaderField: "x-amz-date"), "20130524T000000Z")
        XCTAssertEqual(
            signed.value(forHTTPHeaderField: "x-amz-content-sha256"),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            signed.value(forHTTPHeaderField: "Authorization"),
            "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
        )
    }

    func testAWSSigV4SignsPutPayloadAndConditionalHeaders() throws {
        let url = try XCTUnwrap(URL(string: "https://account.r2.cloudflarestorage.com/tamio-sync/tamio/sync.v1.json"))
        let body = Data("{\"hello\":\"world\"}".utf8)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("\"etag-1\"", forHTTPHeaderField: "If-Match")

        let signed = try AWSSigV4Signer.sign(
            request: request,
            accessKeyID: "test-key",
            secretAccessKey: "test-secret",
            region: "auto",
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let expectedHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(signed.value(forHTTPHeaderField: "x-amz-content-sha256"), expectedHash)
        let auth = try XCTUnwrap(signed.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(auth.contains("Credential=test-key/20231114/auto/s3/aws4_request"))
        XCTAssertTrue(auth.contains("SignedHeaders=content-type;host;if-match;x-amz-content-sha256;x-amz-date"))
    }

    // MARK: - R2SyncTransport HTTP semantics

    private static func makeHTTPResponse(url: URL, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    private func sampleConfig() -> R2SyncConfig {
        R2SyncConfig(
            endpoint: "https://account.r2.cloudflarestorage.com/tamio-sync",
            bucket: "tamio-sync",
            objectKey: "tamio/sync.v1.json",
            accessKeyID: "access-key",
            secretAccessKey: "secret-key"
        )
    }

    @MainActor
    func testR2ReadReturnsEmptySnapshotOn404() async throws {
        let transport = R2SyncTransport(config: sampleConfig()) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
            return (Data(), Self.makeHTTPResponse(url: request.url!, status: 404))
        }
        let snapshot = try await transport.read()
        XCTAssertNil(snapshot.data)
        XCTAssertNil(snapshot.version)
    }

    @MainActor
    func testR2ReadReturnsDataAndETagAndDetectsRemoteChanges() async throws {
        final class Box: @unchecked Sendable {
            var etag = "\"etag-1\""
            var payload = Data("payload-v1".utf8)
        }
        let box = Box()
        let transport = R2SyncTransport(config: sampleConfig()) { request in
            if request.httpMethod == "GET" {
                return (box.payload, Self.makeHTTPResponse(url: request.url!, status: 200, headers: ["ETag": box.etag]))
            }
            XCTAssertEqual(request.httpMethod, "HEAD")
            return (Data(), Self.makeHTTPResponse(url: request.url!, status: 200, headers: ["ETag": box.etag]))
        }

        let snapshot = try await transport.read()
        XCTAssertEqual(snapshot.data, Data("payload-v1".utf8))
        XCTAssertEqual(snapshot.version, "\"etag-1\"")

        let unchanged = try await transport.hasRemoteChange()
        XCTAssertFalse(unchanged)

        box.etag = "\"etag-2\""
        let changed = try await transport.hasRemoteChange()
        XCTAssertTrue(changed)
    }

    @MainActor
    func testR2WriteUsesConditionalHeadersAndThrowsConflictOn412() async throws {
        final class Recorder: @unchecked Sendable {
            var seenIfNoneMatch: String?
            var seenIfMatch: String?
            var statusToReturn = 200
        }
        let recorder = Recorder()
        let transport = R2SyncTransport(config: sampleConfig()) { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            recorder.seenIfNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
            recorder.seenIfMatch = request.value(forHTTPHeaderField: "If-Match")
            return (Data(), Self.makeHTTPResponse(url: request.url!, status: recorder.statusToReturn, headers: ["ETag": "\"etag-new\""]))
        }

        let createdVersion = try await transport.write(Data("v1".utf8), expectedVersion: nil)
        XCTAssertEqual(recorder.seenIfNoneMatch, "*")
        XCTAssertNil(recorder.seenIfMatch)
        XCTAssertEqual(createdVersion, "\"etag-new\"")

        let updatedVersion = try await transport.write(Data("v2".utf8), expectedVersion: "\"etag-new\"")
        XCTAssertNil(recorder.seenIfNoneMatch)
        XCTAssertEqual(recorder.seenIfMatch, "\"etag-new\"")
        XCTAssertEqual(updatedVersion, "\"etag-new\"")

        recorder.statusToReturn = 412
        do {
            _ = try await transport.write(Data("v3".utf8), expectedVersion: "\"etag-stale\"")
            XCTFail("expected conflict error")
        } catch let error as SyncTransportError {
            XCTAssertEqual(error, .conflict)
        }
    }

    @MainActor
    func testR2DeleteSendsSignedDeleteRequest() async throws {
        final class Recorder: @unchecked Sendable { var method: String? }
        let recorder = Recorder()
        let transport = R2SyncTransport(config: sampleConfig()) { request in
            recorder.method = request.httpMethod
            return (Data(), Self.makeHTTPResponse(url: request.url!, status: 204))
        }
        let result = try await transport.write(nil, expectedVersion: nil)
        XCTAssertEqual(recorder.method, "DELETE")
        XCTAssertNil(result)
    }

    @MainActor
    func testR2TestConnectionDistinguishesEmptyBucketExistingDataAndAuthError() async throws {
        final class Stub: @unchecked Sendable {
            var bucketStatus = 200
            var objectStatus = 404
        }
        let stub = Stub()
        let transport = R2SyncTransport(config: sampleConfig()) { request in
            XCTAssertEqual(request.httpMethod, "HEAD")
            if request.url!.path == "/tamio-sync" {
                return (Data(), Self.makeHTTPResponse(url: request.url!, status: stub.bucketStatus))
            }
            return (Data(), Self.makeHTTPResponse(url: request.url!, status: stub.objectStatus))
        }

        let emptyResult = try await transport.testConnection()
        XCTAssertEqual(emptyResult, .connectedEmpty)

        stub.objectStatus = 200
        let existingResult = try await transport.testConnection()
        XCTAssertEqual(existingResult, .connectedWithData)

        stub.bucketStatus = 403
        stub.objectStatus = 403
        do {
            _ = try await transport.testConnection()
            XCTFail("expected auth failure")
        } catch let error as SyncTransportError {
            if case .httpStatus(403, _) = error {
                // expected
            } else {
                XCTFail("unexpected error: \(error)")
            }
        }
    }

    @MainActor
    func testR2WriteRejectsPayloadsOverLimitWithoutNetworkCall() async {
        final class Recorder: @unchecked Sendable { var called = false }
        let recorder = Recorder()
        let transport = R2SyncTransport(config: sampleConfig(), sizeLimitBytes: 16) { request in
            recorder.called = true
            return (Data(), Self.makeHTTPResponse(url: request.url!, status: 200))
        }
        do {
            _ = try await transport.write(Data(repeating: 0x41, count: 17), expectedVersion: nil)
            XCTFail("expected tooLarge error")
        } catch let error as SyncTransportError {
            XCTAssertFalse(recorder.called)
            if case .tooLarge = error {
                // expected
            } else {
                XCTFail("unexpected error: \(error)")
            }
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    // MARK: - CloudSync R2 Backend & 412 Conflict Retry

    @MainActor
    func testCloudSyncRetriesAfter412ConflictAndMergesRemoteChanges() async throws {
        let passphrase = "correct-horse-battery"
        let remoteMachine = RDMachine(remoteAddress: "192.0.2.50", remotePort: "22", name: "from-ios")
        let localMachine = RDMachine(remoteAddress: "192.0.2.60", remotePort: "22", name: "from-mac")
        addedMachineIDs = [remoteMachine.id, localMachine.id]

        // Seed what another device already uploaded while this device wasn't looking.
        var peerInput = SyncInput(
            machines: [remoteMachine],
            identities: [],
            state: SyncState(),
            passphrase: passphrase,
            remote: nil,
            key: nil
        )
        peerInput.rounds = 1000
        peerInput.minimumRounds = 1000
        guard case let .done(peerDone) = SyncSession.run(peerInput), let peerBlob = peerDone.upload else {
            return XCTFail("failed to build peer sync blob")
        }

        final class InMemoryR2Bucket: @unchecked Sendable {
            var data: Data?
            var etag: String?
            var getCount = 0
            var putCount = 0
            let peerBlob: Data

            init(peerBlob: Data) {
                self.peerBlob = peerBlob
            }
        }
        let bucket = InMemoryR2Bucket(peerBlob: peerBlob)
        let config = sampleConfig()

        let transport = R2SyncTransport(config: config) { request in
            let url = request.url!
            switch request.httpMethod {
            case "HEAD":
                if let etag = bucket.etag {
                    return (Data(), Self.makeHTTPResponse(url: url, status: 200, headers: ["ETag": etag]))
                }
                return (Data(), Self.makeHTTPResponse(url: url, status: 404))
            case "GET":
                bucket.getCount += 1
                if let data = bucket.data, let etag = bucket.etag {
                    return (data, Self.makeHTTPResponse(url: url, status: 200, headers: ["ETag": etag]))
                }
                return (Data(), Self.makeHTTPResponse(url: url, status: 404))
            case "PUT":
                bucket.putCount += 1
                if bucket.putCount == 1 {
                    // Simulate another device landing its upload right before ours.
                    bucket.data = bucket.peerBlob
                    bucket.etag = "\"etag-peer\""
                    return (Data(), Self.makeHTTPResponse(url: url, status: 412))
                }
                let ifMatch = request.value(forHTTPHeaderField: "If-Match")
                XCTAssertEqual(ifMatch, bucket.etag)
                bucket.data = request.httpBody
                bucket.etag = "\"etag-merged\""
                return (Data(), Self.makeHTTPResponse(url: url, status: 200, headers: ["ETag": "\"etag-merged\""]))
            default:
                return (Data(), Self.makeHTTPResponse(url: url, status: 405))
            }
        }

        var group = TamioStore.shared.machineGroup
        group.insert(localMachine)
        TamioStore.shared.machineGroup = group

        let sync = CloudSync(
            defaults: defaults,
            transportBuilder: { _, _ in transport },
            rounds: 1000,
            minimumRounds: 1000
        )
        sync.selectBackend(.cloudflareR2)
        sync.saveR2Config(config)
        sync.turnOn(passphrase: passphrase)

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if case .synced = sync.status { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        guard case .synced = sync.status else {
            return XCTFail("expected synced status, got \(sync.status)")
        }
        XCTAssertEqual(bucket.getCount, 2, "should re-read remote after 412 conflict")
        XCTAssertEqual(bucket.putCount, 2, "should retry PUT with merged document and new ETag")
        let names = Set(TamioStore.shared.machineGroup.machines.map(\.name))
        XCTAssertTrue(names.contains("from-mac"))
        XCTAssertTrue(names.contains("from-ios"))
    }
}
