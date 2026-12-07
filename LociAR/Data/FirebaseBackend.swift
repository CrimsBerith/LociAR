import CryptoKit
import Foundation
@preconcurrency import FirebaseAuth
@preconcurrency import FirebaseFirestore
@preconcurrency import FirebaseFunctions

// MARK: - Identity

/// Maps a Firebase UID to the UUID ("luid") LociAR uses for every ownership field.
/// Must stay byte-identical with functions/src/core.ts (`luidForUid`, UUIDv5 + fixed namespace).
enum FirebaseIdentity {
    nonisolated static let namespace = UUID(uuidString: "6f1c6d0e-3b8a-5c7e-9f21-4c0a7d2e9b13")!

    nonisolated static func luid(forFirebaseUID uid: String) -> UUID {
        var bytes = [UInt8]()
        withUnsafeBytes(of: namespace.uuid) { bytes.append(contentsOf: $0) }
        bytes.append(contentsOf: Array(uid.utf8))
        // UUIDv5 is defined over SHA-1 (RFC 9562); it derives a stable public id here, not a secret or a signature.
        var hash = Array(Insecure.SHA1.hash(data: Data(bytes)).prefix(16)) // NOSONAR
        hash[6] = (hash[6] & 0x0F) | 0x50
        hash[8] = (hash[8] & 0x3F) | 0x80
        let tuple: uuid_t = (hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                             hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15])
        return UUID(uuid: tuple)
    }

    /// Current signed-in, verified user's luid (nil when signed out).
    nonisolated static func currentLUID() -> UUID? {
        guard let uid = Auth.auth().currentUser?.uid else { return nil }
        return luid(forFirebaseUID: uid)
    }

    nonisolated static func key(_ id: UUID) -> String { id.uuidString.lowercased() }
}

// MARK: - Geohash (same algorithm as functions/src/geo.ts)

enum Geohash {
    private nonisolated static let base32 = Array("0123456789bcdefghjkmnpqrstuvwxyz")
    nonisolated static let earthRadiusMeters = 6_371_008.8

    nonisolated static func encode(latitude: Double, longitude: Double, precision: Int = 10) -> String {
        var latRange = (-90.0, 90.0)
        var lngRange = (-180.0, 180.0)
        var hash = ""
        var bit = 0
        var ch = 0
        var even = true
        while hash.count < precision {
            if even {
                let mid = (lngRange.0 + lngRange.1) / 2
                if longitude >= mid { ch = (ch << 1) | 1; lngRange.0 = mid } else { ch = ch << 1; lngRange.1 = mid }
            } else {
                let mid = (latRange.0 + latRange.1) / 2
                if latitude >= mid { ch = (ch << 1) | 1; latRange.0 = mid } else { ch = ch << 1; latRange.1 = mid }
            }
            even.toggle()
            bit += 1
            if bit == 5 {
                hash.append(base32[ch])
                bit = 0
                ch = 0
            }
        }
        return hash
    }

    nonisolated static func distanceMeters(_ lat1: Double, _ lng1: Double, _ lat2: Double, _ lng2: Double) -> Double {
        let toRad = { (degrees: Double) in degrees * .pi / 180 }
        let dLat = toRad(lat2 - lat1)
        let dLng = toRad(lng2 - lng1)
        let a = pow(sin(dLat / 2), 2) + cos(toRad(lat1)) * cos(toRad(lat2)) * pow(sin(dLng / 2), 2)
        return 2 * earthRadiusMeters * asin(min(1, sqrt(a)))
    }

    /// Spherical bounds match Functions. A circle reaching a pole uses the complete-query fallback.
    nonisolated static func coverPrefixes(latitude: Double, longitude: Double, radiusMeters: Double) -> [String] {
        let angularRadius = radiusMeters / earthRadiusMeters
        let latitudeRadians = latitude * .pi / 180
        guard angularRadius.isFinite, angularRadius >= 0,
              abs(latitudeRadians) + angularRadius < .pi / 2 else { return [] }
        let dLat = angularRadius * 180 / .pi
        let dLng = asin(sin(angularRadius) / cos(latitudeRadians)) * 180 / .pi
        var chosen = 0
        for precision in 1...9 {
            let bits = precision * 5
            let cellLat = 180 / pow(2, Double(bits / 2))
            let cellLng = 360 / pow(2, Double((bits + 1) / 2))
            if cellLat >= 2 * dLat && cellLng >= 2 * dLng { chosen = precision } else { break }
        }
        guard chosen > 0 else { return [] }
        var prefixes = Set<String>()
        for lat in [latitude - dLat, latitude, latitude + dLat] {
            for lng in [longitude - dLng, longitude, longitude + dLng] {
                let wrapped = ((lng + 180).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) - 180
                prefixes.insert(encode(latitude: lat, longitude: wrapped, precision: chosen))
            }
        }
        return prefixes.sorted()
    }

}

// MARK: - Callable functions

enum BackendCallError: LocalizedError, Sendable {
    /// A server rejection, or accepted deletion that continues in the background.
    /// `reason` is the machine-readable `details.reason` the server attaches (functions/src/errors.ts);
    /// nil for older servers, in which case callers fall back to matching `message`.
    case rejected(code: Int, message: String, reason: String?)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .rejected(_, let message, _): message
        case .invalidResponse: String(localized: "Sunucudan beklenmeyen bir yanıt geldi.")
        }
    }

    var reason: String? {
        if case .rejected(_, _, let reason) = self { return reason }
        return nil
    }

    var isPermissionDenied: Bool {
        if case .rejected(let code, _, _) = self { return code == FunctionsErrorCode.permissionDenied.rawValue }
        return false
    }
}

/// Retryable server conditions with a user-facing message (the raw Functions error is English).
enum BackendTransientError: LocalizedError, Sendable {
    /// Kill switch on (`system/flags.kill_switch`): the service is paused for everyone.
    case servicePaused
    /// Quota counter contention; retrying a moment later succeeds.
    case busy

    var errorDescription: String? {
        switch self {
        case .servicePaused: String(localized: "LociDrop geçici olarak durduruldu. Lütfen biraz sonra tekrar dene.")
        case .busy: String(localized: "Sunucu şu anda yoğun. Birkaç saniye sonra tekrar dene.")
        }
    }
}

/// Which Cloud Functions failures are final and which are worth retrying. Pure, so it is unit-tested.
enum BackendErrorPolicy {
    /// The server said the request itself is wrong or not allowed: retrying cannot help.
    nonisolated static func isPermanent(_ code: FunctionsErrorCode?) -> Bool {
        switch code {
        case .invalidArgument, .permissionDenied, .resourceExhausted, .alreadyExists, .failedPrecondition, .notFound:
            true
        default:
            false
        }
    }

    /// Transient failures that carry a known reason (still retryable, but with a readable message).
    nonisolated static func transient(code: Int, userInfo: [String: Any]) -> BackendTransientError? {
        guard FunctionsErrorCode(rawValue: code) == .unavailable else { return nil }
        switch (userInfo["details"] as? [String: Any])?["reason"] as? String {
        case "service_paused": return .servicePaused
        case "busy_retry": return .busy
        default: return nil
        }
    }

    /// Maps a Functions `NSError` (`code`, `localizedDescription`, `userInfo`) to `.rejected` for
    /// permanent failures; nil means "leave the original error alone" (transient: unavailable,
    /// deadline exceeded, aborted, internal, unauthenticated...).
    nonisolated static func map(code: Int, message: String, userInfo: [String: Any]) -> BackendCallError? {
        // Accepted deletion reaches its dedicated UI even though unavailable is normally retryable.
        let details = userInfo["details"] as? [String: Any]
        let pendingDeletion = code == FunctionsErrorCode.unavailable.rawValue && details?["reason"] as? String == "deletion_pending"
        guard isPermanent(FunctionsErrorCode(rawValue: code)) || pendingDeletion else { return nil }
        return .rejected(code: code, message: message, reason: details?["reason"] as? String)
    }
}

/// One bounded authentication recovery, fenced to the original account. Does not sign out,
/// retry other failures, or turn a failed token refresh into a second network request.
enum CallableAuthenticationRecovery {
    nonisolated static func run<Value: Sendable>(
        expectedUID: String,
        currentUID: () -> String?,
        refreshToken: () async throws -> Void,
        request: () async throws -> Value
    ) async throws -> Value {
        var refreshed = false
        while true {
            try Task.checkCancellation()
            guard currentUID() == expectedUID else { throw AuthFlowError.notSignedIn }
            do {
                let value = try await request()
                try Task.checkCancellation()
                guard currentUID() == expectedUID else { throw AuthFlowError.notSignedIn }
                return value
            } catch {
                try Task.checkCancellation()
                guard currentUID() == expectedUID else { throw AuthFlowError.notSignedIn }
                let failure = error as NSError
                guard !refreshed, failure.domain == FunctionsErrorDomain,
                      FunctionsErrorCode(rawValue: failure.code) == .unauthenticated else { throw error }
                refreshed = true
                try await refreshToken()
                // The loop checks cancellation and account ownership again before the retry.
            }
        }
    }
}

struct CallableClient: Sendable {
    let region: String

    nonisolated static func jsonEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// Callables time out after 30 s unless the caller needs longer (createPost uses 60 s).
    nonisolated static let defaultTimeout: TimeInterval = 30

    /// How long after a publish the map summary is refetched: onPostDensityWritten has indexed the post by then.
    nonisolated static let mapIndexDelay: Duration = .seconds(3)

    nonisolated func call<Response: Decodable>(
        _ name: String, payload: some Encodable, timeout: TimeInterval = CallableClient.defaultTimeout
    ) async throws -> Response {
        let payloadData = try Self.jsonEncoder().encode(payload)
        let object = try JSONSerialization.jsonObject(with: payloadData)
        let data = try await callRaw(name, object: object, timeout: timeout)
        do {
            return try FirestoreJSON.decoder().decode(Response.self, from: data)
        } catch {
            DiagnosticsReporter.report(error, component: .callable(name))
            throw error
        }
    }

    nonisolated func callRaw(
        _ name: String, object: Any, timeout: TimeInterval = CallableClient.defaultTimeout
    ) async throws -> Data {
        let expectedUID = Auth.auth().currentUser?.uid
        guard let expectedUID else { throw AuthFlowError.notSignedIn }
        var guardedObject = object as? [String: Any] ?? [:]
        let luid = FirebaseIdentity.key(FirebaseIdentity.luid(forFirebaseUID: expectedUID))
        if let supplied = guardedObject["userId"] as? String, supplied != luid { throw AuthFlowError.notSignedIn }
        guardedObject["userId"] = luid
        do {
            let response = try await CallableAuthenticationRecovery.run(
                expectedUID: expectedUID,
                currentUID: { Auth.auth().currentUser?.uid },
                refreshToken: {
                    guard let user = Auth.auth().currentUser, user.uid == expectedUID else {
                        throw AuthFlowError.notSignedIn
                    }
                    // A failed refresh must stop this request, not replay a stale token.
                    _ = try await user.getIDTokenResult(forcingRefresh: true)
                },
                request: {
                    let callable = Functions.functions(region: region).httpsCallable(name)
                    callable.timeoutInterval = timeout
                    let result = try await callable.call(guardedObject)
                    guard JSONSerialization.isValidJSONObject(result.data) else { throw BackendCallError.invalidResponse }
                    return try JSONSerialization.data(withJSONObject: result.data)
                }
            )
            if guardedObject["warmup"] != nil {
                // A composer warm-up ping changed nothing.
            } else if ["createPost", "createPlaceNote"].contains(name) {
                // The map index (map_cells) and the density cells are written by a trigger just after
                // createPost returns. Refetching at once cached a summary without the new post for a
                // minute; wait for the index instead. Activity is unaffected by one's own new post.
                Task { @MainActor in
                    try? await Task.sleep(for: CallableClient.mapIndexDelay)
                    MapRequestCoordinator.shared.invalidate()
                    ContentUpdates.shared.contentChanged()
                }
            } else if ["deleteOwnPost", "blockPostAuthor", "submitReport"].contains(name) {
                await MapRequestCoordinator.shared.invalidate()
                await ContentUpdates.shared.changed()
            }
            try Task.checkCancellation()
            guard Auth.auth().currentUser?.uid == expectedUID else { throw AuthFlowError.notSignedIn }
            return response
        } catch let error as NSError where error.domain == FunctionsErrorDomain {
            DiagnosticsReporter.report(error, component: .callable(name))
            if let transient = BackendErrorPolicy.transient(code: error.code, userInfo: error.userInfo) { throw transient }
            throw BackendErrorPolicy.map(code: error.code, message: error.localizedDescription, userInfo: error.userInfo) ?? error
        } catch {
            DiagnosticsReporter.report(error, component: .callable(name))
            throw error
        }
    }
}

private struct EmptyPayload: Encodable, Sendable {}

/// Pings the publish callables with `{ warmup: true }` when a composer opens, so their cold start
/// (seconds on fractional CPU, minInstances 0) overlaps the writing instead of the publish tap.
/// The server answers without reading the body or writing anything (`warmInstance`,
/// functions/src/core.ts). Failures are ignored: the real call reports its own error.
actor PublishWarmup {
    enum Callable: String, CaseIterable, Sendable {
        case createPost, createPlaceNote, beginWorldMapUpload, registerCloudAnchor
    }

    static let shared = PublishWarmup()
    /// Cloud Run keeps an idle instance for several minutes; pinging more often buys nothing.
    static let interval: TimeInterval = 5 * 60

    private var callables: CallableClient?
    private var lastPing: [Callable: Date] = [:]

    func configure(callables: CallableClient) { self.callables = callables }

    nonisolated static func warm(_ names: Callable...) {
        Task.detached(priority: .utility) { await shared.ping(names) }
    }

    private func ping(_ names: [Callable]) async {
        guard let callables else { return }
        let now = Date()
        let due = names.filter { name in lastPing[name].map { now.timeIntervalSince($0) >= Self.interval } ?? true }
        for name in due { lastPing[name] = now }
        await withTaskGroup(of: Void.self) { group in
            for name in due {
                group.addTask {
                    struct Warm: Decodable, Sendable { let warm: Bool? }
                    let _: Warm? = try? await callables.call(name.rawValue, payload: ["warmup": true], timeout: 20)
                }
            }
        }
    }
}

extension CallableClient {
    nonisolated func call<Response: Decodable>(_ name: String) async throws -> Response {
        try await call(name, payload: EmptyPayload())
    }
}

// MARK: - Firestore document → Codable bridge

enum FirestoreJSON {
    // Built once: creating an ISO8601DateFormatter is expensive (ICU setup) and every date in every
    // callable response went through two new ones plus one in isoString. ISO8601DateFormatter is
    // thread-safe once configured, and these are never mutated after initialization.
    private nonisolated(unsafe) static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private nonisolated(unsafe) static let plainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Accepts ISO-8601 with or without fractional seconds (Cloud Functions write milliseconds).
    nonisolated static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = fractionalFormatter.date(from: raw) ?? plainFormatter.date(from: raw) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date \(raw)")
        }
        return decoder
    }

    nonisolated static func isoString(_ date: Date) -> String {
        fractionalFormatter.string(from: date)
    }

    /// Converts Firestore values (Timestamp, nested maps, JSON-string blobs) into JSON-safe values.
    nonisolated static func jsonSafe(_ value: Any?) -> Any {
        switch value {
        case nil, is NSNull: return NSNull()
        case let timestamp as Timestamp: return isoString(timestamp.dateValue())
        case let date as Date: return isoString(date)
        case let map as [String: Any]: return map.mapValues { jsonSafe($0) }
        case let array as [Any]: return array.map { jsonSafe($0) }
        case let reference as DocumentReference: return reference.path
        default: return value ?? NSNull()
        }
    }

    /// Parses a field that holds a JSON document serialised as a string (pose_json, edit_data_json, ...).
    nonisolated static func parseEmbedded(_ value: Any?) -> Any {
        guard let raw = value as? String, let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return NSNull() }
        return object
    }

    nonisolated static func decode<T: Decodable>(_ type: T.Type, from object: [String: Any]) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try decoder().decode(T.self, from: data)
    }

    nonisolated static func date(_ value: Any?) -> Date? {
        (value as? Timestamp)?.dateValue()
    }
}

// MARK: - Post documents

enum FirestorePostMapper {
    /// Builds the same row shape the Supabase REST API returned, so BackendPostRow stays the
    /// single decoding path for posts.
    nonisolated static func row(id: String, data: [String: Any]) throws -> BackendPostRow {
        let createdAt = FirestoreJSON.date(data["created_at"]) ?? Date()
        let object: [String: Any] = [
            "id": id,
            "creator_id": data["creator_id"] ?? NSNull(),
            "creator_handle": data["creator_handle"] ?? NSNull(),
            // Own-post lists read Firestore directly; keep the author's avatar like readPublicContent rows.
            "creator_avatar_url": data["creator_avatar_url"] ?? NSNull(),
            "is_anonymous": data["is_anonymous"] ?? false,
            "sponsorship": data["sponsorship"] ?? NSNull(),
            "note_kind": data["note_kind"] ?? NSNull(),
            "dense_spot": data["dense_spot"] ?? NSNull(),
            "created_at": FirestoreJSON.isoString(createdAt),
            "pose": FirestoreJSON.parseEmbedded(data["pose_json"]),
            "edit_data": FirestoreJSON.parseEmbedded(data["edit_data_json"]),
            "content_source": FirestoreJSON.parseEmbedded(data["content_source_json"]),
            "anchor_bundle": FirestoreJSON.parseEmbedded(data["anchor_bundle_json"]),
            "caption": data["caption"] ?? "",
            "status": data["status"] ?? "pending_review",
            "visibility": data["visibility"] ?? "public",
            "age_rating": data["age_rating"] ?? "all",
            "views_count": data["views_count"] ?? 0,
            "likes_count": data["likes_count"] ?? 0,
            "comments_count": data["comments_count"] ?? 0,
            "admin_managed": data["admin_managed"] as? Bool ?? false,
        ]
        return try FirestoreJSON.decode(BackendPostRow.self, from: object)
    }

    nonisolated static func isPubliclyListed(_ data: [String: Any]) -> Bool {
        (data["status"] as? String) == "active"
            && (data["visibility"] as? String) == "public"
            && (data["age_rating"] as? String) != "18_plus"
            && (data["deleted_at"] == nil || data["deleted_at"] is NSNull)
    }
}
