//
//  SyncTransport.swift
//  TamioModule
//
//  Where the sealed document is kept: iCloud's key-value store or a
//  user-configured Cloudflare R2 bucket (via S3-compatible API).
//

import Foundation

public enum SyncBackend: String, CaseIterable, Codable, Sendable, Identifiable {
    case iCloud
    case cloudflareR2

    public var id: String { rawValue }
}

struct SyncRemoteSnapshot: Sendable, Equatable {
    var data: Data?
    var version: String?

    init(data: Data? = nil, version: String? = nil) {
        self.data = data
        self.version = version
    }
}

enum SyncTransportError: LocalizedError, Equatable {
    case tooLarge(limitMB: Int)
    case conflict
    case invalidConfiguration(String)
    case network(String)
    case httpStatus(Int, String)

    var errorDescription: String? {
        switch self {
        case let .tooLarge(limitMB):
            if limitMB == 1 {
                return String(localized: "There is more to sync than iCloud keeps for an app (1 MB).")
            }
            return String(localized: "There is more to sync than the remote store allows (\(limitMB) MB).")
        case .conflict:
            return String(localized: "Another device updated the remote sync data at the same time.")
        case let .invalidConfiguration(reason):
            return reason
        case let .network(message):
            return message
        case let .httpStatus(code, message):
            if message.isEmpty {
                return String(localized: "Remote storage returned HTTP \(code).")
            }
            return "HTTP \(code): \(message)"
        }
    }
}

@MainActor
protocol SyncTransport: AnyObject {
    /// Why nothing can be stored, in a sentence; nil when it can.
    var problem: String? { get }
    /// Called when another device has stored something.
    var changed: (() -> Void)? { get set }
    var supportsSharedPassphrase: Bool { get }
    var autoEnablesByDefault: Bool { get }
    func read() async throws -> SyncRemoteSnapshot
    @discardableResult
    func write(_ data: Data?, expectedVersion: String?) async throws -> String?
    func hasStoredData() async throws -> Bool
    func startObservingRemoteChanges()
    func stopObservingRemoteChanges()
}

extension SyncTransport {
    func startObservingRemoteChanges() {}
    func stopObservingRemoteChanges() {}
}

@MainActor
final class CloudKeyValueTransport: SyncTransport {
    private static let key = "sync.v1"
    private static let limit = 1_000_000

    var changed: (() -> Void)?
    let supportsSharedPassphrase = true
    let autoEnablesByDefault = true
    private var observer: NSObjectProtocol?

    /// The store is not touched by a build that iCloud would refuse.
    private lazy var cloud: NSUbiquitousKeyValueStore = {
        let cloud = NSUbiquitousKeyValueStore.default
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.changed?() }
        }
        cloud.synchronize()
        return cloud
    }()

    var problem: String? {
        Self.isEntitled ? nil : String(localized: "This copy of Tamio is not signed for iCloud, so it cannot sync.")
    }

    func read() async throws -> SyncRemoteSnapshot {
        guard Self.isEntitled else { return SyncRemoteSnapshot() }
        return SyncRemoteSnapshot(data: cloud.data(forKey: Self.key), version: nil)
    }

    @discardableResult
    func write(_ data: Data?, expectedVersion _: String?) async throws -> String? {
        guard Self.isEntitled else { return nil }
        if let data {
            guard data.count <= Self.limit else { throw SyncTransportError.tooLarge(limitMB: 1) }
            cloud.set(data, forKey: Self.key)
        } else {
            cloud.removeObject(forKey: Self.key)
        }
        cloud.synchronize()
        return nil
    }

    func hasStoredData() async throws -> Bool {
        try await read().data != nil
    }

    /// Whether the app is signed for the iCloud key-value store. Without the
    /// entitlement the store silently stays on the device, which would look
    /// like sync and not be.
    static let isEntitled: Bool = {
        let entitlement = "com.apple.developer.ubiquity-kvstore-identifier"
        #if targetEnvironment(macCatalyst) || os(macOS)
            // The Mac says what the running signature holds.
            guard let task = SecTaskCreateFromSelf(nil) else { return false }
            return SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) != nil
        #else
            // iOS does not; there the provisioning profile is asked, which the
            // scripts that sign the app follow.
            return profileGrants(entitlement)
        #endif
    }()

    private static func profileGrants(_ entitlement: String) -> Bool {
        let profile = Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        // A signed (CMS) file with a property list inside.
        guard let data = try? Data(contentsOf: profile),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound ..< data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data[start.lowerBound ..< end.upperBound], format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else { return false }
        return entitlements[entitlement] != nil
    }
}

#if DEBUG
    /// Stands in for iCloud on a build that has none, to see sync at work on
    /// one device. Set TAMIO_SYNC_LOCAL in the environment.
    @MainActor
    final class LocalTransport: SyncTransport {
        private static let key = "sb.moe.tamio.debug.sync"
        private let file = ProcessInfo.processInfo.environment["TAMIO_SYNC_FILE"].map { URL(fileURLWithPath: $0) }
        private var seen: Data?
        private var watchTask: Task<Void, Never>?

        let supportsSharedPassphrase = false
        let autoEnablesByDefault = false

        var changed: (() -> Void)? {
            didSet {
                if changed != nil {
                    startObservingRemoteChanges()
                } else {
                    stopObservingRemoteChanges()
                }
            }
        }

        var problem: String? { nil }

        func startObservingRemoteChanges() {
            guard file != nil, watchTask == nil else { return }
            seen = readSyncData()
            watchTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    let now = self.readSyncData()
                    if now != self.seen {
                        self.seen = now
                        self.changed?()
                    }
                }
            }
        }

        func stopObservingRemoteChanges() {
            watchTask?.cancel()
            watchTask = nil
        }

        func read() async throws -> SyncRemoteSnapshot {
            SyncRemoteSnapshot(data: readSyncData(), version: nil)
        }

        @discardableResult
        func write(_ data: Data?, expectedVersion _: String?) async throws -> String? {
            if let file {
                if let data {
                    try data.write(to: file, options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: file)
                }
                seen = data
                return nil
            }
            UserDefaults.standard.set(data, forKey: Self.key)
            return nil
        }

        func hasStoredData() async throws -> Bool {
            readSyncData() != nil
        }

        private func readSyncData() -> Data? {
            if let file { return try? Data(contentsOf: file) }
            return UserDefaults.standard.data(forKey: Self.key)
        }
    }
#endif
