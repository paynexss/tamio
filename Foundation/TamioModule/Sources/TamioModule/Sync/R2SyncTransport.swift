//
//  R2SyncTransport.swift
//  TamioModule
//
//  Cloudflare R2 (S3-compatible API) transport with AWS Signature Version 4
//  signing and ETag-based optimistic concurrency control.
//

import CryptoKit
import Foundation

public struct R2SyncConfig: Codable, Equatable, Sendable {
    public static let defaultObjectKey = "tamio/sync.v1.json"
    public static let defaultRegion = "auto"

    public var endpoint: String
    public var bucket: String
    public var objectKey: String
    public var accessKeyID: String
    public var secretAccessKey: String
    public var region: String

    public init(
        endpoint: String = "",
        bucket: String = "",
        objectKey: String = R2SyncConfig.defaultObjectKey,
        accessKeyID: String = "",
        secretAccessKey: String = "",
        region: String = R2SyncConfig.defaultRegion
    ) {
        self.endpoint = endpoint
        self.bucket = bucket
        self.objectKey = objectKey
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.region = region
    }

    /// Nil when the configuration is complete and produces valid bucket/object URLs.
    public var validationProblem: String? {
        if endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Enter your Cloudflare R2 Endpoint or Account ID.")
        }
        if accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Enter your Cloudflare R2 Access Key ID.")
        }
        if secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Enter your Cloudflare R2 Secret Access Key.")
        }
        do {
            _ = try resolvedObjectURL()
            return nil
        } catch let error as LocalizedError {
            return error.errorDescription
        } catch {
            return error.localizedDescription
        }
    }

    public func resolvedBucketURL() throws -> URL {
        let components = try normalizedEndpointComponents()
        let trimmedBucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var baseSegments = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)

        if !trimmedBucket.isEmpty {
            if baseSegments.last != trimmedBucket {
                baseSegments.append(trimmedBucket)
            }
        } else if baseSegments.isEmpty {
            throw SyncTransportError.invalidConfiguration(String(localized: "Enter your Cloudflare R2 Bucket name."))
        }

        var result = components
        result.query = nil
        result.fragment = nil
        result.percentEncodedPath = "/" + baseSegments.map { AWSSigV4Signer.uriEncode($0, encodeSlash: true) }.joined(separator: "/")
        guard let url = result.url else {
            throw SyncTransportError.invalidConfiguration(String(localized: "Invalid Cloudflare R2 Endpoint URL."))
        }
        return url
    }

    public func resolvedObjectURL() throws -> URL {
        let bucketURL = try resolvedBucketURL()
        let cleanedKey = objectKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let keySegments = cleanedKey
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard !keySegments.isEmpty else {
            throw SyncTransportError.invalidConfiguration(String(localized: "Enter an Object Key for the encrypted sync file."))
        }
        guard var components = URLComponents(url: bucketURL, resolvingAgainstBaseURL: false) else {
            throw SyncTransportError.invalidConfiguration(String(localized: "Invalid Cloudflare R2 Endpoint URL."))
        }
        let encodedBucketPath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        let encodedKey = keySegments.map { AWSSigV4Signer.uriEncode($0, encodeSlash: true) }.joined(separator: "/")
        components.percentEncodedPath = encodedBucketPath + "/" + encodedKey
        guard let url = components.url else {
            throw SyncTransportError.invalidConfiguration(String(localized: "Invalid Cloudflare R2 Object Key."))
        }
        return url
    }

    var effectiveRegion: String {
        let trimmed = region.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultRegion : trimmed
    }

    private func normalizedEndpointComponents() throws -> URLComponents {
        let raw = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            throw SyncTransportError.invalidConfiguration(String(localized: "Enter your Cloudflare R2 Endpoint or Account ID."))
        }

        let normalizedString: String
        if raw.contains("://") {
            normalizedString = raw
        } else if !raw.contains(".") && !raw.contains("/") {
            normalizedString = "https://\(raw).r2.cloudflarestorage.com"
        } else {
            normalizedString = "https://\(raw)"
        }

        guard let components = URLComponents(string: normalizedString),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host,
              !host.isEmpty
        else {
            throw SyncTransportError.invalidConfiguration(String(localized: "Invalid Cloudflare R2 Endpoint URL."))
        }
        return components
    }
}

public enum R2ConnectionStatus: Equatable, Sendable {
    case connectedEmpty
    case connectedWithData
}

enum AWSSigV4Signer {
    private static let emptySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    private static let unreservedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~"
    )

    static func sign(
        request: URLRequest,
        accessKeyID: String,
        secretAccessKey: String,
        region: String = R2SyncConfig.defaultRegion,
        service: String = "s3",
        date: Date = Date()
    ) throws -> URLRequest {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host,
              !host.isEmpty
        else {
            throw SyncTransportError.invalidConfiguration(String(localized: "Invalid request URL for R2 signing."))
        }

        let cleanAccessKey = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecretKey = secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAccessKey.isEmpty, !cleanSecretKey.isEmpty else {
            throw SyncTransportError.invalidConfiguration(String(localized: "Cloudflare R2 credentials are incomplete."))
        }

        let (amzDate, dateStamp) = formatDates(date)
        let hostHeader = formattedHostHeader(components: components, host: host)
        let payloadHash = request.httpBody.map(sha256Hex) ?? emptySHA256

        var signedRequest = request
        signedRequest.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        signedRequest.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")

        var canonicalHeadersMap: [String: String] = [
            "host": hostHeader,
            "x-amz-date": amzDate,
            "x-amz-content-sha256": payloadHash,
        ]
        for (key, value) in signedRequest.allHTTPHeaderFields ?? [:] {
            let lower = key.lowercased()
            if lower == "authorization" { continue }
            canonicalHeadersMap[lower] = normalizeHeaderValue(value)
        }

        let sortedHeaderKeys = canonicalHeadersMap.keys.sorted()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")
        let canonicalHeaders = sortedHeaderKeys.map { "\($0):\(canonicalHeadersMap[$0]!)\n" }.joined()

        let canonicalURI = buildCanonicalURI(from: components)
        let canonicalQuery = buildCanonicalQuery(from: components)
        let method = (signedRequest.httpMethod ?? "GET").uppercased()

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadHash,
        ].joined(separator: "\n")

        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            scope,
            sha256Hex(Data(canonicalRequest.utf8)),
        ].joined(separator: "\n")

        let kDate = hmacSHA256(key: Data(("AWS4" + cleanSecretKey).utf8), data: Data(dateStamp.utf8))
        let kRegion = hmacSHA256(key: kDate, data: Data(region.utf8))
        let kService = hmacSHA256(key: kRegion, data: Data(service.utf8))
        let kSigning = hmacSHA256(key: kService, data: Data("aws4_request".utf8))
        let signature = hmacSHA256(key: kSigning, data: Data(stringToSign.utf8))
            .map { String(format: "%02x", $0) }
            .joined()

        let authorization = "AWS4-HMAC-SHA256 Credential=\(cleanAccessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        signedRequest.setValue(authorization, forHTTPHeaderField: "Authorization")
        return signedRequest
    }

    static func uriEncode(_ string: String, encodeSlash: Bool) -> String {
        var allowed = unreservedCharacters
        if !encodeSlash {
            allowed.insert(charactersIn: "/")
        }
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }

    private static func formatDates(_ date: Date) -> (amzDate: String, dateStamp: String) {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = formatter.string(from: date)
        let dateStamp = String(amzDate.prefix(8))
        return (amzDate, dateStamp)
    }

    private static func formattedHostHeader(components: URLComponents, host: String) -> String {
        guard let port = components.port else { return host }
        let scheme = components.scheme?.lowercased()
        if (scheme == "https" && port == 443) || (scheme == "http" && port == 80) {
            return host
        }
        return "\(host):\(port)"
    }

    private static func normalizeHeaderValue(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")
    }

    private static func buildCanonicalURI(from components: URLComponents) -> String {
        let rawPath = components.percentEncodedPath
        if rawPath.isEmpty || rawPath == "/" {
            return "/"
        }
        let encoded = rawPath
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { segment -> String in
                let raw = String(segment)
                let decoded = raw.removingPercentEncoding ?? raw
                return uriEncode(decoded, encodeSlash: true)
            }
            .joined(separator: "/")
        return encoded.hasPrefix("/") ? encoded : "/" + encoded
    }

    private static func buildCanonicalQuery(from components: URLComponents) -> String {
        let rawQuery = components.percentEncodedQuery ?? ""
        guard !rawQuery.isEmpty else { return "" }
        let pairs: [(String, String)] = rawQuery.split(separator: "&", omittingEmptySubsequences: false).map { part in
            let pieces = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawName = String(pieces[0])
            let rawValue = pieces.count > 1 ? String(pieces[1]) : ""
            let name = uriEncode(rawName.removingPercentEncoding ?? rawName, encodeSlash: true)
            let value = uriEncode(rawValue.removingPercentEncoding ?? rawValue, encodeSlash: true)
            return (name, value)
        }
        return pairs
            .sorted { lhs, rhs in
                lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
            }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacSHA256(key: Data, data: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return Data(code)
    }
}

@MainActor
final class R2SyncTransport: SyncTransport {
    typealias HTTPExecutor = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let defaultSizeLimitBytes = 32 * 1024 * 1024
    private static let pollIntervalNanoseconds: UInt64 = 60_000_000_000

    var changed: (() -> Void)?
    let supportsSharedPassphrase = false
    let autoEnablesByDefault = false

    private(set) var config: R2SyncConfig
    private let sizeLimitBytes: Int
    private let executor: HTTPExecutor
    private var lastKnownETag: String?
    private var pollTask: Task<Void, Never>?

    init(
        config: R2SyncConfig,
        sizeLimitBytes: Int = R2SyncTransport.defaultSizeLimitBytes,
        executor: @escaping HTTPExecutor = { request in
            try await URLSession.shared.data(for: request)
        }
    ) {
        self.config = config
        self.sizeLimitBytes = sizeLimitBytes
        self.executor = executor
    }

    var problem: String? {
        config.validationProblem
    }

    func updateConfig(_ newConfig: R2SyncConfig) {
        guard config != newConfig else { return }
        config = newConfig
        lastKnownETag = nil
    }

    func startObservingRemoteChanges() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
                guard !Task.isCancelled, let self else { return }
                guard self.problem == nil else { continue }
                if let hasChanged = try? await self.hasRemoteChange(), hasChanged {
                    self.changed?()
                }
            }
        }
    }

    func stopObservingRemoteChanges() {
        pollTask?.cancel()
        pollTask = nil
    }

    func read() async throws -> SyncRemoteSnapshot {
        let url = try config.resolvedObjectURL()
        let (data, http) = try await send(method: "GET", url: url)
        switch http.statusCode {
        case 200:
            let etag = http.value(forHTTPHeaderField: "ETag")
            lastKnownETag = etag
            return SyncRemoteSnapshot(data: data, version: etag)
        case 404:
            lastKnownETag = nil
            return SyncRemoteSnapshot(data: nil, version: nil)
        default:
            throw SyncTransportError.httpStatus(http.statusCode, Self.parseS3Error(from: data, statusCode: http.statusCode))
        }
    }

    @discardableResult
    func write(_ data: Data?, expectedVersion: String?) async throws -> String? {
        let url = try config.resolvedObjectURL()
        guard let data else {
            let (body, http) = try await send(method: "DELETE", url: url)
            switch http.statusCode {
            case 200, 204, 404:
                lastKnownETag = nil
                return nil
            default:
                throw SyncTransportError.httpStatus(http.statusCode, Self.parseS3Error(from: body, statusCode: http.statusCode))
            }
        }

        guard data.count <= sizeLimitBytes else {
            let limitMB = max(1, sizeLimitBytes / (1024 * 1024))
            throw SyncTransportError.tooLarge(limitMB: limitMB)
        }

        var headers = ["Content-Type": "application/json"]
        if let expectedVersion, !expectedVersion.isEmpty {
            headers["If-Match"] = expectedVersion
        } else {
            headers["If-None-Match"] = "*"
        }

        let (body, http) = try await send(method: "PUT", url: url, body: data, headers: headers)
        switch http.statusCode {
        case 200, 201, 204:
            let etag = http.value(forHTTPHeaderField: "ETag")
            lastKnownETag = etag
            return etag
        case 412:
            throw SyncTransportError.conflict
        default:
            throw SyncTransportError.httpStatus(http.statusCode, Self.parseS3Error(from: body, statusCode: http.statusCode))
        }
    }

    func hasStoredData() async throws -> Bool {
        let url = try config.resolvedObjectURL()
        let (body, http) = try await send(method: "HEAD", url: url)
        switch http.statusCode {
        case 200:
            return true
        case 404:
            return false
        default:
            throw SyncTransportError.httpStatus(http.statusCode, Self.parseS3Error(from: body, statusCode: http.statusCode))
        }
    }

    func hasRemoteChange() async throws -> Bool {
        let url = try config.resolvedObjectURL()
        let (body, http) = try await send(method: "HEAD", url: url)
        switch http.statusCode {
        case 200:
            let etag = http.value(forHTTPHeaderField: "ETag")
            return etag != lastKnownETag
        case 404:
            return lastKnownETag != nil
        default:
            throw SyncTransportError.httpStatus(http.statusCode, Self.parseS3Error(from: body, statusCode: http.statusCode))
        }
    }

    func testConnection() async throws -> R2ConnectionStatus {
        let bucketURL = try config.resolvedBucketURL()
        let (bucketBody, bucketHTTP) = try await send(method: "HEAD", url: bucketURL)
        switch bucketHTTP.statusCode {
        case 200:
            break
        case 403:
            // Scoped object-only R2 tokens may forbid bucket-level HEAD while allowing object HEAD/GET/PUT.
            break
        case 404:
            throw SyncTransportError.httpStatus(404, String(localized: "Bucket not found — check Endpoint and Bucket name."))
        default:
            throw SyncTransportError.httpStatus(
                bucketHTTP.statusCode,
                Self.parseS3Error(from: bucketBody, statusCode: bucketHTTP.statusCode)
            )
        }

        let objectURL = try config.resolvedObjectURL()
        let (objectBody, objectHTTP) = try await send(method: "HEAD", url: objectURL)
        switch objectHTTP.statusCode {
        case 200:
            return .connectedWithData
        case 404:
            return .connectedEmpty
        default:
            throw SyncTransportError.httpStatus(
                objectHTTP.statusCode,
                Self.parseS3Error(from: objectBody, statusCode: objectHTTP.statusCode)
            )
        }
    }

    private func send(
        method: String,
        url: URL,
        body: Data? = nil,
        headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        if let validationProblem = config.validationProblem {
            throw SyncTransportError.invalidConfiguration(validationProblem)
        }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let signed = try AWSSigV4Signer.sign(
            request: request,
            accessKeyID: config.accessKeyID,
            secretAccessKey: config.secretAccessKey,
            region: config.effectiveRegion
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await executor(signed)
        } catch let error as SyncTransportError {
            throw error
        } catch {
            throw SyncTransportError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw SyncTransportError.network(String(localized: "Unexpected non-HTTP response from remote storage."))
        }
        return (data, http)
    }

    private static func parseS3Error(from data: Data, statusCode: Int) -> String {
        if let xml = String(data: data, encoding: .utf8), !xml.isEmpty {
            let code = extractXMLTag("Code", from: xml)
            let message = extractXMLTag("Message", from: xml)
            if let code, let message, !code.isEmpty, !message.isEmpty {
                return "\(code): \(message)"
            }
            if let message, !message.isEmpty {
                return message
            }
            if let code, !code.isEmpty {
                return code
            }
        }
        return HTTPURLResponse.localizedString(forStatusCode: statusCode)
    }

    private static func extractXMLTag(_ tag: String, from xml: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let start = xml.range(of: open),
              let end = xml.range(of: close, range: start.upperBound ..< xml.endIndex)
        else { return nil }
        return String(xml[start.upperBound ..< end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
