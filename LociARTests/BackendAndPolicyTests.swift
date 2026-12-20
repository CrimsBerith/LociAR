import CoreLocation
import UIKit
import XCTest
@testable import LociAR

final class CampaignRegionPolicyTests: XCTestCase {
    func testCampaignEntryUsesGPSTolerantRadiusAndRejectsUncertainOrStaleGPS() {
        let now = Date()
        var region = CampaignRegion(id: UUID(), lat: 39.92, lng: 32.85, radius: 150, expiresAt: now.timeIntervalSince1970 * 1000 + 60000)
        region.triggerRadius = 30
        func fix(_ accuracy: Double, _ age: Double = 0, _ offset: Double = 0, speed: Double = -1) -> CLLocation {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 39.92 + offset, longitude: 32.85), altitude: 0,
                horizontalAccuracy: accuracy, verticalAccuracy: -1, course: -1, courseAccuracy: -1,
                speed: speed, speedAccuracy: speed >= 0 ? 0.5 : -1, timestamp: now.addingTimeInterval(-age))
        }
        XCTAssertTrue(region.permitsPreciseEntry(fix(8, 0, 0.00032), at: now), "~35 m away with 8 m GPS")
        XCTAssertTrue(region.permitsPreciseEntry(fix(8, 0, 0.00032, speed: 12), at: now), "driving past still counts for campaigns")
        XCTAssertFalse(region.permitsPreciseEntry(fix(40), at: now), "worse than 35 m")
        XCTAssertFalse(region.permitsPreciseEntry(fix(5, 20), at: now), "stale")
        XCTAssertFalse(region.permitsPreciseEntry(fix(8, 0, 0.0006), at: now), "~67 m away")
        region.triggerRadius = 2.5
        XCTAssertFalse(region.isUsable(at: now), "the old 2-5 m diameter is no longer accepted")
    }
    func testDepartureRegionsDecodeTheirDirectionAndUnknownDirectionsAreRejected() throws {
        let data = Data("[{\"id\":\"123e4567-e89b-12d3-a456-426614174000\",\"lat\":39.92,\"lng\":32.85,\"radius\":150,\"expiresAt\":2000000,\"transition\":\"exit\"}]".utf8)
        let decoded = try JSONDecoder().decode([CampaignRegion].self, from: data)
        XCTAssertTrue(decoded[0].isExit)
        XCTAssertTrue(decoded[0].isUsable(at: Date(timeIntervalSince1970: 1000)))
        var invalid = decoded[0]; invalid.transition = "unknown"
        XCTAssertFalse(invalid.isUsable(at: Date(timeIntervalSince1970: 1000)))
    }
    func testOnlyNearestEighteenValidUnexpiredRegionsAreMonitored() {
        let now = Date(timeIntervalSince1970: 1000)
        let valid = (0..<25).map { i in
            CampaignRegion(id: UUID(), lat: 39.92 + Double(i) / 1000, lng: 32.85, radius: 150, expiresAt: 2_000_000)
        }
        let expired = CampaignRegion(id: UUID(), lat: 39.92, lng: 32.85, radius: 150, expiresAt: 1_000_000)
        let invalid = CampaignRegion(id: UUID(), lat: 39.92, lng: 32.85, radius: 5, expiresAt: 2_000_000)
        let selected = CampaignRegion.nearest(Array(valid.reversed()) + [expired, invalid], to: CLLocationCoordinate2D(latitude: 39.92, longitude: 32.85), at: now)
        XCTAssertEqual(selected.count, 18, "two slots stay free for the usual place and the refresh boundary")
        XCTAssertEqual(selected.map(\.id), Array(valid.prefix(18)).map(\.id))
    }

    func testCachedRegionsDecodeAndCannotUseInvalidCoordinatesOrExpiry() throws {
        let data = Data("[{\"id\":\"123e4567-e89b-12d3-a456-426614174000\",\"lat\":39.92,\"lng\":32.85,\"radius\":150,\"expiresAt\":2000000}]".utf8)
        let decoded = try JSONDecoder().decode([CampaignRegion].self, from: data)
        XCTAssertTrue(decoded[0].isUsable(at: Date(timeIntervalSince1970: 1000)))
        XCTAssertFalse(decoded[0].isUsable(at: Date(timeIntervalSince1970: 2000)))
        XCTAssertFalse(CampaignRegion(id: UUID(), lat: .nan, lng: 32.85, radius: 150, expiresAt: 2_000_000).isUsable(at: Date(timeIntervalSince1970: 1000)))
    }
}

final class BackendAndPolicyTests: XCTestCase {
    func testPostCaptionLimitUsesUTF16CodeUnits() {
        XCTAssertEqual(PostContentPolicy.maxCaptionUTF16Length, 140)
        XCTAssertEqual(String(repeating: "😀", count: 70).utf16.count, PostContentPolicy.maxCaptionUTF16Length)
        XCTAssertEqual(String(repeating: "e\u{301}", count: 70).utf16.count, PostContentPolicy.maxCaptionUTF16Length)
        XCTAssertEqual(String(repeating: "a", count: 141).utf16.count, PostContentPolicy.maxCaptionUTF16Length + 1)
    }

    func testV2AnchorEncoderPreservesLegacyTopLevelShape() throws {
        let anchor = SurfaceAnchor(
            transform: Array(repeating: 0, count: 16), pinQuality: .estimatedPlane,
            hitSource: .estimatedPlane, surfaceAlignment: .horizontal,
            trackingQuality: .normal, worldMappingStatus: .mapped,
            geoPose: GeoPose(latitude: 41, longitude: 29, heading: 15)
        )
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(AnchorBundle(anchor: anchor))) as? [String: Any])
        XCTAssertEqual(json["schemaVersion"] as? Int, 2)
        XCTAssertNotNil(json["nativeAnchorId"])
        XCTAssertNotNil(json["planeTransform"])
        XCTAssertEqual(json["pinQuality"] as? String, "estimatedPlane")
        XCTAssertNotNil(json["geoPose"])
        XCTAssertNil(json["anchor"], "v2 must remain additive to the deployed JSONB shape")
    }

    func testEditDataMatchesBackendCanvasAndLayerContract() throws {
        let layer = EditLayer(id: UUID(), kind: .text, text: "Merhaba", assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(EditData(layers: [layer]))) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertNotNil(json["canvas"] as? [String: Any])
        let layers = try XCTUnwrap(json["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.first?["type"] as? String, "text")
    }

    func testNormalPinNeverSilentlyFallsBackToApproximate() {
        XCTAssertEqual(PinPlacementPolicy.decide(trackingNormal: true, candidateStable: true, hasPlaneGeometry: false, hasEstimatedPlane: false, approximateExplicitlyConfirmed: false), .offerApproximate)
        XCTAssertEqual(PinPlacementPolicy.decide(trackingNormal: false, candidateStable: false, hasPlaneGeometry: false, hasEstimatedPlane: false, approximateExplicitlyConfirmed: true), .freeSpaceApproximate)
    }

    func testApproximatePublishContractCannotClaimARKitWorldLock() {
        let approximate = BackendPlacementContract(quality: .freeSpaceApproximate, hasRemotePersistence: true)
        XCTAssertEqual(approximate.coordinateSpace, "camera_free_space")
        XCTAssertEqual(approximate.state, "free_space_approximate")
        XCTAssertEqual(approximate.resolverStrategy, ["geo_pose"])
        XCTAssertNil(approximate.nativeProvider)

        let anchor = SurfaceAnchor(
            transform: Array(repeating: 0, count: 16), pinQuality: .freeSpaceApproximate,
            hitSource: .frontOfCamera, surfaceAlignment: .freeSpace,
            trackingQuality: .normal, worldMappingStatus: .mapped
        )
        let bundle = AnchorBundle(anchor: anchor)
        XCTAssertEqual(bundle.coordinateSpace, "camera_free_space")
        XCTAssertEqual(bundle.provider, "native_ios_camera")
    }

    func testGeoHeadingRejectsUnavailableSensorValues() {
        XCTAssertNil(GeoPoseCaptureService.validHeading(-1))
        XCTAssertNil(GeoPoseCaptureService.validHeading(.nan))
        XCTAssertEqual(GeoPoseCaptureService.validHeading(360), 0)
        XCTAssertEqual(GeoPoseCaptureService.validHeading(725), 5)
    }

    func testSignedHeadingDeltaTurnsTheShortWay() {
        XCTAssertEqual(ProximityPolicy.signedHeadingDelta(from: 0, to: 90), 90, accuracy: 0.01)
        XCTAssertEqual(ProximityPolicy.signedHeadingDelta(from: 0, to: 270), -90, accuracy: 0.01)
        XCTAssertEqual(ProximityPolicy.signedHeadingDelta(from: 350, to: 10), 20, accuracy: 0.01)
        XCTAssertEqual(ProximityPolicy.signedHeadingDelta(from: 10, to: 350), -20, accuracy: 0.01)
    }

    func testCorruptGeoValuesFailClosedWithoutIntegerConversionCrash() {
        var post = makePost(quality: .planeGeometry, heading: 0)
        post.anchorBundle.anchor.geoPose = GeoPose(latitude: .nan, longitude: 29, heading: .infinity)
        let viewer = CLLocation(latitude: 41, longitude: 29)

        let decision = ProximityPolicy.evaluate(post: post, viewer: viewer, viewerHeading: .nan, targeted: true)
        let guidance = ProximityPolicy.viewAim(post: post, viewer: viewer, viewerHeading: .infinity, cameraPitchDegrees: 0)

        XCTAssertFalse(decision.allowed)
        XCTAssertNil(ProximityPolicy.roundedMeters(decision.distanceMeters))
        XCTAssertFalse(guidance.readyToReveal)
        XCTAssertEqual(ProximityPolicy.signedHeadingDelta(from: .nan, to: .infinity), 0)
    }

    func testViewAimGuidesTurnThenLooksForSurface() {
        let atPin = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 41, longitude: 29),
            altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 4, timestamp: Date()
        )
        var wall = makePost(quality: .planeGeometry, heading: 90)
        wall.anchorBundle.anchor.surfaceAlignment = .vertical
        let turnRight = ProximityPolicy.viewAim(post: wall, viewer: atPin, viewerHeading: 0, cameraPitchDegrees: 0)
        XCTAssertFalse(turnRight.headingAligned)
        XCTAssertEqual(turnRight.title, String(localized: "Sağa dön"))
        XCTAssertGreaterThan(turnRight.signedHeadingDelta, 0)

        let aligned = ProximityPolicy.viewAim(post: wall, viewer: atPin, viewerHeading: 90, cameraPitchDegrees: 0)
        XCTAssertTrue(aligned.readyToReveal)
        XCTAssertEqual(aligned.title, String(localized: "Nokta atışı"))

        var floor = makePost(quality: .planeGeometry, heading: 0)
        floor.anchorBundle.anchor.surfaceAlignment = .horizontal
        let lookDown = ProximityPolicy.viewAim(post: floor, viewer: atPin, viewerHeading: 0, cameraPitchDegrees: 10)
        XCTAssertTrue(lookDown.headingAligned)
        XCTAssertFalse(lookDown.pitchAligned)
        XCTAssertEqual(lookDown.title, String(localized: "Kamerayı eğ"))

        let waitingCompass = ProximityPolicy.viewAim(post: wall, viewer: atPin, viewerHeading: nil, cameraPitchDegrees: 0)
        XCTAssertFalse(waitingCompass.headingAligned)
        XCTAssertFalse(waitingCompass.readyToReveal)
        XCTAssertEqual(waitingCompass.title, String(localized: "Yön kilitleniyor"))
    }

    func testViewAimIgnoresGPSBearingForSamePlacePosts() {
        let viewer = CLLocation(latitude: 41.0, longitude: 29.0)
        var post = makePost(quality: .planeGeometry, heading: 90)
        post.anchorBundle.anchor.surfaceAlignment = .vertical
        post.anchorBundle.anchor.geoPose = GeoPose(latitude: 41.0, longitude: 29.0002, heading: 90)
        let aim = ProximityPolicy.viewAim(post: post, viewer: viewer, viewerHeading: 90, cameraPitchDegrees: 0)
        XCTAssertTrue(aim.headingAligned)
        XCTAssertEqual(aim.title, String(localized: "Nokta atışı"))
    }

    func testPinpointHeadingRejectsLooseAlignment() {
        let atPin = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 41, longitude: 29),
            altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 4, timestamp: Date()
        )
        var wall = makePost(quality: .planeGeometry, heading: 0)
        wall.anchorBundle.anchor.surfaceAlignment = .vertical
        let loose = ProximityPolicy.viewAim(post: wall, viewer: atPin, viewerHeading: 40, cameraPitchDegrees: 0)
        XCTAssertFalse(loose.headingAligned)
        let tight = ProximityPolicy.viewAim(post: wall, viewer: atPin, viewerHeading: 5, cameraPitchDegrees: 0)
        XCTAssertTrue(tight.headingAligned)
    }

    func testProximityWorldMapIgnoresHeadingButApproximateDoesNot() {
        let viewer = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 41, longitude: 29),
                                altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 4, timestamp: Date())
        let physical = makePost(quality: .planeGeometry, heading: 180)
        let approximate = makePost(quality: .freeSpaceApproximate, heading: 180)
        XCTAssertTrue(ProximityPolicy.evaluate(post: physical, viewer: viewer, viewerHeading: 0, targeted: false).allowed)
        XCTAssertFalse(ProximityPolicy.evaluate(post: approximate, viewer: viewer, viewerHeading: 0, targeted: false).allowed)
    }

    func testOpenedPostSurvivesLookingAroundButNotWalkingAwayOrStaleLocation() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let approximate = makePost(quality: .freeSpaceApproximate, heading: 180)
        let atPin = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 41, longitude: 29),
                               altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 4, timestamp: now.addingTimeInterval(-20))
        // Entry still requires the direction; sustaining does not.
        XCTAssertFalse(ProximityPolicy.evaluate(post: approximate, viewer: atPin, viewerHeading: 0, targeted: true, at: now).allowed)
        XCTAssertTrue(ProximityPolicy.sustains(post: approximate, viewer: atPin, at: now))
        // 0.0007° latitude ≈ 78 m: inside the 90 m hysteresis, outside the 60 m entry radius.
        let drifted = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 41.0007, longitude: 29),
                                 altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 4, timestamp: now)
        XCTAssertTrue(ProximityPolicy.sustains(post: approximate, viewer: drifted, at: now))
        let walkedAway = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 41.001, longitude: 29),
                                    altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 4, timestamp: now)
        XCTAssertFalse(ProximityPolicy.sustains(post: approximate, viewer: walkedAway, at: now))
        let stale = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 41, longitude: 29),
                               altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 4, timestamp: now.addingTimeInterval(-31))
        XCTAssertFalse(ProximityPolicy.sustains(post: approximate, viewer: stale, at: now))
        let coarse = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 41, longitude: 29),
                                altitude: 0, horizontalAccuracy: 80, verticalAccuracy: 4, timestamp: now)
        XCTAssertFalse(ProximityPolicy.sustains(post: approximate, viewer: coarse, at: now))
    }

    func testNearbyARDiscoveryReturnsOnlyViewablePostsNearestFirst() {
        let viewer = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 41, longitude: 29),
                                altitude: 0, horizontalAccuracy: 4, verticalAccuracy: 4, timestamp: Date())
        var near = makePost(quality: .planeGeometry, heading: 0)
        near.anchorBundle.anchor.geoPose = GeoPose(latitude: 41.00005, longitude: 29.0, heading: 0)
        var farther = makePost(quality: .planeGeometry, heading: 0)
        farther.anchorBundle.anchor.geoPose = GeoPose(latitude: 41.0003, longitude: 29.0, heading: 0)
        var outside = makePost(quality: .planeGeometry, heading: 0)
        outside.anchorBundle.anchor.geoPose = GeoPose(latitude: 41.002, longitude: 29.0, heading: 0)

        let results = ProximityPolicy.viewablePosts([outside, farther, near], viewer: viewer, viewerHeading: 0)

        XCTAssertEqual(results.map(\.id), [near.id, farther.id])
    }

    func testARAccessRejectsStaleCoarseFutureSimulatedAndBoundaryFixes() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let post = makePost(quality: .planeGeometry, heading: 0)
        func fix(age: Double = 0, accuracy: Double = 4, latitude: Double = 41, simulated: Bool = false) -> CLLocation {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: 29), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: -1, course: -1, courseAccuracy: -1,
                       speed: -1, speedAccuracy: -1, timestamp: now.addingTimeInterval(-age),
                       sourceInfo: CLLocationSourceInformation(softwareSimulationState: simulated, andExternalAccessoryState: false))
        }
        func allowed(_ location: CLLocation) -> Bool {
            ProximityPolicy.evaluate(post: post, viewer: location, viewerHeading: 0, targeted: true, at: now).allowed
        }
        XCTAssertTrue(allowed(fix()))
        XCTAssertTrue(allowed(fix(age: 9.999, accuracy: 34.999)))
        XCTAssertFalse(allowed(fix(age: 3_600)))
        XCTAssertFalse(allowed(fix(age: 10)), "exact age boundary fails closed")
        XCTAssertFalse(allowed(fix(age: -0.001)), "future fix")
        XCTAssertFalse(allowed(fix(accuracy: 3_000)))
        XCTAssertFalse(allowed(fix(accuracy: 35)), "exact accuracy boundary fails closed")
        XCTAssertFalse(allowed(fix(accuracy: -1)))
        XCTAssertFalse(allowed(fix(accuracy: .nan)))
        XCTAssertFalse(allowed(fix(accuracy: .infinity)))
        XCTAssertFalse(allowed(fix(latitude: .nan)))
        XCTAssertFalse(allowed(fix(simulated: true)))
        XCTAssertFalse(allowed(fix(latitude: 41.0006)), "targeting cannot widen 60 m access")
        XCTAssertTrue(allowed(fix(latitude: 41.0005)))

        let metersPerStep = fix().distance(from: fix(latitude: 41.001))
        XCTAssertTrue(allowed(fix(latitude: 41 + 0.001 * 59.9 / metersPerStep)))
        XCTAssertFalse(allowed(fix(latitude: 41 + 0.001 * 60.1 / metersPerStep)))
        XCTAssertFalse(ProximityPolicy.evaluate(post: post, viewer: fix(), viewerHeading: 0,
                                               targeted: true, at: now.addingTimeInterval(10)).allowed,
                       "resolver completion must re-evaluate the retained fix")
    }

    @MainActor
    func testPlaceNotePendingIntentSurvivesRetryAndReopenWithoutTextOrDigestOnDisk() throws {
        let suite = "PlaceNotePendingIntentTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaceNotePendingIntentStore(defaults: defaults)
        let owner = UUID(), other = UUID(), first = UUID(), next = UUID()
        XCTAssertNil(store.pending(for: owner))
        store.save(first, for: owner)
        XCTAssertEqual(store.pending(for: owner), first, "lost response retries the same mutation")
        let reopened = PlaceNotePendingIntentStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(reopened.pending(for: owner), first)
        XCTAssertNil(store.pending(for: other), "a different account must not reuse this intent")
        store.save(next, for: owner)
        store.clear(first, for: owner)
        XCTAssertEqual(store.pending(for: owner), next, "late receipt cannot clear the replacement intent")
        let disk = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertTrue(disk.values.allSatisfy { ($0 as? String).flatMap(UUID.init(uuidString:)) != nil },
                      "only an opaque UUID is persisted; no note, translation, caption or text hash")
        XCTAssertEqual(Set(disk.keys), ["place-note.pending-intent.\(owner.uuidString.lowercased())"])
        XCTAssertEqual(disk.values.compactMap { $0 as? String }, [next.uuidString.lowercased()])
        store.clear(next, for: owner)
        XCTAssertNil(store.pending(for: owner))
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
    }

    func testRetryPolicyCapsAndDeadLetters() {
        XCTAssertEqual(RetryPolicy.delay(afterAttempt: 1), 30)
        XCTAssertLessThanOrEqual(RetryPolicy.delay(afterAttempt: 99), 3_600)
        XCTAssertFalse(RetryPolicy.shouldDeadLetter(afterAttempt: 4))
        XCTAssertTrue(RetryPolicy.shouldDeadLetter(afterAttempt: 5))
        XCTAssertEqual(ARPinningEngine.relocalizationTimeoutSeconds, 45)
    }

    func testOfflineFailuresKeepRetryingLongerThanServerFailures() {
        let offline = URLError(.notConnectedToInternet)
        XCTAssertTrue(RetryPolicy.isConnectivity(offline))
        XCTAssertTrue(RetryPolicy.isConnectivity(NSError(domain: NSURLErrorDomain, code: URLError.timedOut.rawValue)))
        XCTAssertFalse(RetryPolicy.isConnectivity(NSError(domain: "other", code: 1)))
        XCTAssertFalse(RetryPolicy.shouldDeadLetter(afterAttempt: 5, error: offline))
        XCTAssertTrue(RetryPolicy.shouldDeadLetter(afterAttempt: RetryPolicy.maximumOfflineAttempts, error: offline))
        XCTAssertTrue(RetryPolicy.shouldDeadLetter(afterAttempt: 5, error: NSError(domain: "other", code: 1)))
        XCTAssertEqual(RetryPolicy.jittered(100, unit: 0), 80, accuracy: 0.001)
        XCTAssertEqual(RetryPolicy.jittered(100, unit: 1), 120, accuracy: 0.001)
    }

    func testCandidateSamplingCanSpanRequiredStabilityWindowAtHighRaycastRate() {
        let start = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(ARPinningEngine.shouldAppendCandidateSample(last: nil, now: start))
        XCTAssertFalse(ARPinningEngine.shouldAppendCandidateSample(last: start, now: start.addingTimeInterval(0.04)))
        XCTAssertTrue(ARPinningEngine.shouldAppendCandidateSample(last: start, now: start.addingTimeInterval(0.081)))
        XCTAssertGreaterThanOrEqual(ARPinningEngine.candidateSampleMinimumInterval * 4, ARPinningEngine.estimatedStabilityDuration)
        XCTAssertEqual(ARPinningEngine.approximateDistanceMeters, 0.8)
    }

    func testBackendRowMapsPoseIntoV2Anchor() throws {
        let id = UUID(), creator = UUID(), anchor = UUID(), layer = UUID()
        let fixture: [String: Any] = [
            "id": id.uuidString, "creator_id": creator.uuidString, "created_at": "2026-08-21T12:00:00Z",
            "pose": ["latitude": 41.0, "longitude": 29.0, "heading": 90.0],
            "edit_data": ["version": 1, "canvas": ["width": 1080, "height": 1920], "layers": [[
                "id": layer.uuidString, "type": "text", "text": "Loci", "color": "#FFFFFF", "opacity": 1, "scale": 1, "rotation": 0
            ]]],
            "caption": "Test", "status": "active", "visibility": "public", "age_rating": "all",
            "anchor_bundle": [
                "schemaVersion": 2, "provider": "arkit", "coordinateSpace": "arkit_world", "nativeAnchorId": anchor.uuidString,
                "planeTransform": Array(repeating: 0, count: 16), "trackingQuality": "normal", "surfaceAlignment": "vertical",
                "pinQuality": "planeGeometry", "hitSource": "planeGeometry", "worldMappingStatus": "mapped", "capturedAt": "2026-08-21T12:00:00Z"
            ],
            "views_count": 1, "likes_count": 2, "comments_count": 3
        ]
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let post = try decoder.decode(BackendPostRow.self, from: JSONSerialization.data(withJSONObject: fixture)).domainPost()
        XCTAssertEqual(post.anchorBundle.anchor.geoPose?.latitude, 41)
        XCTAssertEqual(post.counts.likes, 2)
    }

    func testSpatialRendererProducesTextureImage() async {
        let layer = EditLayer(id: UUID(), kind: .text, text: "LociAR", assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
        let image = await SpatialContentRenderer().render(EditData(layers: [layer], canvasWidth: 320, canvasHeight: 480))
        XCTAssertEqual(image?.width, 320)
        XCTAssertEqual(image?.height, 480)
    }

    func testTextPostRendersAsCompactPostSizedCard() async throws {
        let caption = "Fiziksel pin cihaz testi"
        let layer = EditLayer(id: UUID(), kind: .text, text: caption, assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
        let post = LociPost(
            id: UUID(), creatorID: UUID(), createdAt: Date(), caption: caption, status: .active,
            visibility: .public, ageRating: .all,
            anchorBundle: AnchorBundle(anchor: SurfaceAnchor(
                transform: Array(repeating: 0, count: 16), pinQuality: .planeGeometry,
                hitSource: .planeGeometry, surfaceAlignment: .vertical,
                trackingQuality: .normal, worldMappingStatus: .mapped,
                physicalRectMeters: PhysicalRectMeters(width: 0.34, height: 0.60)
            )),
            editData: EditData(layers: [layer]), contentSource: nil, counts: PostCounts()
        )
        let rendered = await SpatialContentRenderer().render(post)
        let image = try XCTUnwrap(rendered)
        let size = SpatialContentRenderer.physicalSize(
            for: post,
            renderedPixelSize: CGSize(width: image.width, height: image.height)
        )
        XCTAssertLessThan(image.width, 720)
        XCTAssertLessThan(image.height, 140)
        XCTAssertLessThanOrEqual(size.width, PhysicalRectMeters.textMaximum.width)
        XCTAssertLessThanOrEqual(size.height, PhysicalRectMeters.textMaximum.height)
        XCTAssertGreaterThan(size.width / size.height, 2)
        let attachment = XCTAttachment(image: UIImage(cgImage: image))
        attachment.name = "compact-text-post-texture"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMediaSurfacePreservesPostAspectWithinARBounds() {
        let post = LociPost(
            id: UUID(), creatorID: UUID(), createdAt: Date(), caption: "Yatay görsel", status: .active,
            visibility: .public, ageRating: .all,
            anchorBundle: AnchorBundle(anchor: SurfaceAnchor(
                transform: Array(repeating: 0, count: 16), pinQuality: .planeGeometry,
                hitSource: .planeGeometry, surfaceAlignment: .vertical,
                trackingQuality: .normal, worldMappingStatus: .mapped,
                physicalRectMeters: PhysicalRectMeters(width: 0.34, height: 0.60)
            )),
            editData: EditData(layers: [
                EditLayer(id: UUID(), kind: .image, text: nil, assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
            ]),
            contentSource: nil, counts: PostCounts()
        )
        let size = SpatialContentRenderer.physicalSize(for: post, renderedPixelSize: CGSize(width: 1_200, height: 600))
        XCTAssertLessThanOrEqual(size.width, PhysicalRectMeters.default.width)
        XCTAssertLessThanOrEqual(size.height, PhysicalRectMeters.default.height)
        XCTAssertEqual(size.width / size.height, 2, accuracy: 0.05)
    }

    func testDiscoverMergeKeepsServerOrderAndReplacesDuplicates() {
        // The server ranks the first discover page by engagement; the client must not re-sort it by date.
        var older = UITestFixtures.post
        older.id = UUID()
        older.createdAt = Date(timeIntervalSince1970: 100)
        var newer = UITestFixtures.post
        newer.id = UUID()
        newer.createdAt = Date(timeIntervalSince1970: 200)
        var refreshed = older
        refreshed.caption = "updated"
        let merged = DiscoverView.orderPreservingMerge([older, newer, refreshed])
        XCTAssertEqual(merged.map(\.id), [older.id, newer.id])
        XCTAssertEqual(merged.first?.caption, "updated")
    }

    func testLegacySocialLinksDecodeAsTextAndAreNeverReEncoded() throws {
        // Social media links were removed on 9 Oct 2026. Older posts and queued drafts may still
        // carry one: it must decode without throwing, and the link must not survive a round trip.
        for platform in ["spotify", "youtube", "tiktok", "instagram", "x", "facebook", "other"] {
            let legacy = try JSONSerialization.data(withJSONObject: [
                "platform": platform, "url": "https://example.com/\(platform)/1", "mediaKind": "embed", "title": "Eski",
            ])
            let decoded = try JSONDecoder().decode(ContentSource.self, from: legacy)
            XCTAssertEqual(decoded, .text("Eski"), platform)
            let reencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
            XCTAssertNil(reencoded["url"], platform)
        }
        let malformed = try JSONSerialization.data(withJSONObject: ["platform": "youtube", "url": "not a url ::", "title": "T"])
        XCTAssertEqual(try JSONDecoder().decode(ContentSource.self, from: malformed), .text("T"))
        let video = try JSONSerialization.data(withJSONObject: ["platform": "own_video", "url": "file:///tmp/v.mov", "mediaKind": "video"])
        XCTAssertEqual(try JSONDecoder().decode(ContentSource.self, from: video), .video(URL(string: "file:///tmp/v.mov")!))
    }

    func testLocalWorldMapStoreReadsOnlyItsProtectedDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lociar-world-map-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let anchorID = UUID()
        let mapURL = root.appendingPathComponent("\(anchorID.uuidString).lociarmap")
        let referenceURL = root.appendingPathComponent("\(anchorID.uuidString).jpg")
        let mapData = Data(repeating: 0x5A, count: 128)
        let referenceData = Data(repeating: 0xA5, count: 32)
        try mapData.write(to: mapURL)
        try referenceData.write(to: referenceURL)
        let persistence = WorldLockPersistence(
            originalNativeAnchorId: anchorID,
            assetURI: mapURL.absoluteString,
            referenceImageURI: referenceURL.absoluteString,
            hostedAt: Date()
        )
        let store = LocalWorldMapStore(allowedDirectory: root)

        let loadedMap = try await store.download(persistence)
        let loadedReference = try await store.downloadReference(persistence)
        XCTAssertEqual(loadedMap, mapData)
        XCTAssertEqual(loadedReference, referenceData)

        var escaped = persistence
        escaped.assetURI = FileManager.default.temporaryDirectory
            .appendingPathComponent(anchorID.uuidString + ".lociarmap").absoluteString
        do {
            _ = try await store.download(escaped)
            XCTFail("İzin verilen klasör dışındaki world-map reddedilmeliydi.")
        } catch {
            XCTAssertTrue(error is LocalWorldMapStore.LocalStoreError)
        }

        var movedContainer = persistence
        movedContainer.assetURI = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/OLD/Library/Application Support/LociARWorldMaps")
            .appendingPathComponent(anchorID.uuidString + ".lociarmap").absoluteString
        movedContainer.referenceImageURI = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/OLD/Library/Application Support/LociARWorldMaps")
            .appendingPathComponent(anchorID.uuidString + ".jpg").absoluteString
        let reboundMap = try await store.download(movedContainer)
        let reboundReference = try await store.downloadReference(movedContainer)
        XCTAssertEqual(reboundMap, mapData)
        XCTAssertEqual(reboundReference, referenceData)
    }

    func testStorageOwnerFolderMatchesFirebaseLUIDTextContract() {
        let id = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")!
        XCTAssertEqual(StorageObjectPath.ownerFolder(id), "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        XCTAssertEqual(
            StorageObjectPath.anchorFileName(id, fileExtension: "lociarmap"),
            "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee.lociarmap"
        )
    }

    func testPrivateStorageReferencesRoundTripWithoutPublicURL() throws {
        let path = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee/33333333-3333-3333-3333-333333333333/layers/image.jpg"
        let url = MediaAssetStore.storageURL(bucket: "post-layer-assets", path: path)
        let reference = try XCTUnwrap(StorageAssetReference(url: url))
        XCTAssertEqual(reference.bucket, "post-layer-assets")
        XCTAssertEqual(reference.path, path)
        XCTAssertNil(StorageAssetReference(url: URL(string: "https://example.com/image.jpg")!))
    }

    func testDrawingCoordinatesScaleAcrossCanvasSizes() {
        let normalized = SpatialContentRenderer.drawingPoints([0.25, 0.75], width: 400, height: 800)
        XCTAssertEqual(normalized.first?.x, 100)
        XCTAssertEqual(normalized.first?.y, 200)

        let legacy = SpatialContentRenderer.drawingPoints([100, 600], width: 400, height: 800)
        XCTAssertEqual(legacy.first?.x, 100)
        XCTAssertEqual(legacy.first?.y, 200)
    }

    private func makePost(quality: PinQuality, heading: Double) -> LociPost {
        let anchor = SurfaceAnchor(
            transform: Array(repeating: 0, count: 16), pinQuality: quality,
            hitSource: quality == .freeSpaceApproximate ? .frontOfCamera : .planeGeometry,
            surfaceAlignment: quality == .freeSpaceApproximate ? .freeSpace : .vertical,
            trackingQuality: .normal, worldMappingStatus: .mapped,
            geoPose: GeoPose(latitude: 41, longitude: 29, heading: heading)
        )
        return LociPost(
            id: UUID(), creatorID: UUID(), createdAt: Date(), caption: "Test", status: .active,
            visibility: .public, ageRating: .all, anchorBundle: AnchorBundle(anchor: anchor),
            editData: EditData(), counts: PostCounts()
        )
    }

    func testServerRejectionsUseLocalizedMessages() {
        XCTAssertEqual(FirestorePostRepository.serverMessage("Creation is blocked in protected zone: Ayasofya"), String(localized: "Bu korumalı bölgede post yayınlanamaz."))
        let textOnly = String(localized: "Postlar yalnızca metin ve GIF içerebilir; fotoğraf, video, çizim ve bağlantı desteklenmiyor.")
        XCTAssertEqual(FirestorePostRepository.serverMessage("Only text and GIF posts are allowed"), textOnly)
        XCTAssertEqual(FirestorePostRepository.serverMessage("Only text posts are allowed"), textOnly)
        let noLinks = String(localized: "Notlarda bağlantı paylaşılamıyor. Bağlantıyı kaldırıp tekrar dene.")
        XCTAssertEqual(FirestorePostRepository.serverMessage("Links are not allowed"), noLinks)
        XCTAssertEqual(FirestorePostRepository.serverMessage("Only moderated text without links is allowed"), noLinks)
        XCTAssertEqual(FirestorePostRepository.serverMessage("wording may change", reason: "links_not_allowed"), noLinks)
        XCTAssertEqual(FirestorePostRepository.serverMessage("wording may change", reason: "content_not_allowed"),
                       String(localized: "Metin uygunsuz ifadeler içeriyor. Düzenleyip tekrar dene."))
        XCTAssertEqual(FirestorePostRepository.serverMessage("wording may change", reason: "invalid_caption"),
                       String(localized: "Caption boş olamaz ve 140 karakteri geçemez."))
        XCTAssertEqual(FirestorePostRepository.serverMessage("wording may change", reason: "location_inaccurate"),
                       String(localized: "Konum doğruluğu yayın için yeterli değil. Açık bir alanda tekrar deneyin."))
        // Older servers still answer with the social-link wording.
        XCTAssertEqual(FirestorePostRepository.serverMessage("Only text posts and social media links are allowed"), textOnly)
        XCTAssertEqual(FirestorePostRepository.serverMessage("Invalid social media link"), textOnly)
        XCTAssertEqual(FirestorePostRepository.serverMessage("At least one edit layer is required"), String(localized: "Yayınlamak için bir mesaj yaz veya GIF ekle."))
        XCTAssertEqual(FirestorePostRepository.serverMessage("GIF not available", reason: "gif_invalid"), String(localized: "Bu GIF artık kullanılamıyor. Başka bir GIF seç."))
        XCTAssertEqual(FirestorePostRepository.serverMessage("Only one GIF is allowed"), String(localized: "Bir posta en fazla bir GIF eklenebilir."))
        XCTAssertEqual(
            FirestorePostRepository.serverMessage("An invite code is required to publish", reason: "invite_required"),
            String(localized: "Paylaşmak için davet kodu gerekiyor. Profil > Davet kodu bölümünden sana verilen kodu gir.")
        )
        XCTAssertNotEqual(InviteFlowError.invalid.errorDescription, InviteFlowError.rateLimited.errorDescription)
    }

    @MainActor
    func testLocationNoteReplayDoesNotClaimRemovedOrReviewedContentIsVisible() throws {
        let published = String(localized: "Notun yayınlandı. Haritada görünüyor.")
        for status in [PostStatus.active, .pendingReview, .removed, .flagged, .blockedProtectedZone, .draft] {
            let json = Data("{\"publishStatus\":\"\(status.rawValue)\"}".utf8)
            let response = try JSONDecoder().decode(PlaceNoteClient.Response.self, from: json)
            XCTAssertEqual(response.confirmationMessage == published, status == .active)
            if status == .pendingReview {
                XCTAssertEqual(response.confirmationMessage,
                               String(localized: "Post gönderildi ve incelemeye alındı. Durumu Profil > Postlarım'dan takip edebilirsin."))
            }
        }
    }

    func testQueuedDeviceMediaPostsAreDetected() {
        var post = UITestFixtures.post
        post.contentSource = .text("Merhaba")
        post.editData = EditData(layers: [])
        XCTAssertFalse(post.containsDeviceMedia)
        post.contentSource = .video(URL(fileURLWithPath: "/tmp/v.mov"))
        XCTAssertTrue(post.containsDeviceMedia)
        post.contentSource = nil
        post.editData = EditData(layers: [
            EditLayer(id: UUID(), kind: .image, text: nil, assetURL: URL(fileURLWithPath: "/tmp/a.jpg"), points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
        ])
        XCTAssertTrue(post.containsDeviceMedia)
    }

    func testAvatarPresetsRoundTripAndMatchRules() throws {
        for name in AvatarReference.presets {
            XCTAssertEqual(AvatarReference.presetName(AvatarReference.presetURL(name)), name)
        }
        XCTAssertNil(AvatarReference.presetURL("https://example.org/a.jpg"))
        XCTAssertNil(AvatarReference.presetName(URL(string: "https://example.org/a.jpg")))
    }

    func testAvatarReferenceResolvesAdminWebAndStorageAndPresetURLs() async {
        let httpsURL = "https://firebasestorage.googleapis.com/v0/b/lociar.appspot.com/o/admin_avatar.jpg?alt=media"
        let resolvedHttps = await AvatarReference.resolve(avatarURL: httpsURL, preset: nil)
        XCTAssertEqual(resolvedHttps?.absoluteString, httpsURL)

        let storageURL = "storage://avatars/00000000-0000-0000-0000-000000000001/current/avatar.jpg"
        let resolvedStorage = await AvatarReference.resolve(avatarURL: storageURL, preset: nil)
        XCTAssertEqual(resolvedStorage?.absoluteString, storageURL)

        let presetDirect = await AvatarReference.resolve(avatarURL: "cat", preset: nil)
        XCTAssertEqual(presetDirect, AvatarReference.presetURL("cat"))

        let presetScheme = await AvatarReference.resolve(avatarURL: "avatar-preset:dog", preset: nil)
        XCTAssertEqual(presetScheme, AvatarReference.presetURL("dog"))

        let presetParam = await AvatarReference.resolve(avatarURL: nil, preset: "star")
        XCTAssertEqual(presetParam, AvatarReference.presetURL("star"))

        let invalid = await AvatarReference.resolve(avatarURL: "invalid://scheme/test", preset: nil)
        XCTAssertNil(invalid)
    }

    func testLociUserCarriesAndEncodesBio() throws {
        var user = LociUser(id: UUID(), handle: "admin_user", avatarURL: URL(string: "https://example.com/avatar.jpg"), email: "admin@loci.app")
        XCTAssertNil(user.bio)
        user.bio = "Official LociAR Administrator Account"
        let data = try JSONEncoder().encode(user)
        let decoded = try JSONDecoder().decode(LociUser.self, from: data)
        XCTAssertEqual(decoded.bio, "Official LociAR Administrator Account")
        XCTAssertEqual(decoded.handle, "admin_user")
        XCTAssertEqual(decoded.avatarURL?.absoluteString, "https://example.com/avatar.jpg")
    }

    // gRPC status codes used by FunctionsErrorCode: invalidArgument 3, notFound 5, alreadyExists 6,
    // permissionDenied 7, resourceExhausted 8, failedPrecondition 9, aborted 10, unavailable 14, unauthenticated 16.
    func testPermanentFunctionsErrorsMapToRejectedWithServerReason() throws {
        let details: [String: Any] = ["details": ["reason": "profile_missing"]]
        let mapped = try XCTUnwrap(BackendErrorPolicy.map(code: 9, message: "Profile missing; call ensureProfile first", userInfo: details))
        XCTAssertEqual(mapped.reason, "profile_missing")
        XCTAssertEqual(mapped.errorDescription, "Profile missing; call ensureProfile first")

        let noReason = try XCTUnwrap(BackendErrorPolicy.map(code: 7, message: "denied", userInfo: [:]))
        XCTAssertNil(noReason.reason)
        for code in [3, 5, 6, 7, 8, 9] {
            XCTAssertNotNil(BackendErrorPolicy.map(code: code, message: "x", userInfo: [:]), "code \(code) is permanent")
        }
    }

    func testTransientFunctionsErrorsAreNotMapped() {
        // aborted, unavailable, deadline exceeded, internal and unauthenticated must stay retryable.
        for code in [4, 10, 13, 14, 16] {
            XCTAssertNil(BackendErrorPolicy.map(code: code, message: "x", userInfo: [:]), "code \(code) is retryable")
        }
    }

    func testExpiredWorldMapDraftIsAPermanentLocalizedPublishRejection() throws {
        let failure = try XCTUnwrap(BackendErrorPolicy.map(
            code: 9,
            message: "World map draft expired; create a new draft",
            userInfo: ["details": ["reason": "draft_expired"]]
        ))
        XCTAssertEqual(failure.reason, "draft_expired")
        let message = FirestorePostRepository.serverMessage("server wording may change", reason: failure.reason)
        XCTAssertEqual(message, String(localized: "Fiziksel AR yüzey kaydı eksik. Yüzeyi yeniden tarayıp kesin kilit oluşturun."))
        XCTAssertEqual(PostPublishError.rejected(message).localizedDescription, message)
    }

    func testServerReasonBeatsMessageText() {
        XCTAssertEqual(
            FirestorePostRepository.serverMessage("Creation limit reached for this area or account", reason: "rate_limited"),
            "Bu bölge veya hesap için yayın sınırına ulaşıldı. Daha sonra tekrar deneyin."
        )
        XCTAssertEqual(
            FirestorePostRepository.serverMessage("anything", reason: "protected_zone"),
            "Bu korumalı bölgede post yayınlanamaz."
        )
        // Old servers send no reason: the text fallback still works.
        XCTAssertEqual(
            FirestorePostRepository.serverMessage("Creation is blocked in protected zone: X"),
            "Bu korumalı bölgede post yayınlanamaz."
        )
    }

    func testHiddenPostStoreIsScopedPerAccount() async throws {
        let suite = "test.hidden.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = HiddenPostStore(defaults: defaults)
        let post = UUID()
        await store.hide(post, owner: "alice")
        await store.hide(post, owner: "alice") // idempotent
        let alice = await store.hiddenIDs(owner: "alice")
        let bob = await store.hiddenIDs(owner: "bob")
        XCTAssertEqual(alice, [post.uuidString.lowercased()])
        XCTAssertTrue(bob.isEmpty)
    }

    func testWorldMapDecoderBoundsCompressedExpansionAndLegacyFiles() throws {
        let oversized = Data(repeating: 0, count: WorldMapCodec.maximumDecodedBytes + 1)
        XCTAssertThrowsError(try WorldMapCodec.decode(oversized))
        let compressed = try (oversized as NSData).compressed(using: .lzfse) as Data
        XCTAssertLessThan(compressed.count, WorldMapCodec.maximumUploadBytes)
        XCTAssertThrowsError(try WorldMapCodec.decode(WorldMapCodec.magic + compressed))
        XCTAssertThrowsError(try WorldMapCodec.encode(oversized))
    }

    func testWorldMapCodecRoundTripsAndReadsLegacyUncompressedMaps() throws {
        let raw = Data((0..<200_000).map { UInt8($0 % 17) })
        let encoded = try WorldMapCodec.encode(raw)
        XCTAssertTrue(encoded.starts(with: WorldMapCodec.magic))
        XCTAssertLessThan(encoded.count, raw.count)
        XCTAssertEqual(try WorldMapCodec.decode(encoded), raw)
        // Pre-compression uploads (NSKeyedArchiver binary plists) come back unchanged.
        let legacy = Data("bplist00".utf8) + raw
        XCTAssertEqual(try WorldMapCodec.decode(legacy), legacy)
        XCTAssertThrowsError(try WorldMapCodec.decode(WorldMapCodec.magic + Data([1, 2, 3])))
    }

    func testWorldMapDownloadCacheIsKeyedByLocatorAndPrunesOldestFirst() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wm-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = WorldMapDownloadCache(directory: dir)
        let a = "storage://post-world-maps/u/p1/a.lociarmap"
        let b = "storage://post-world-maps/u/p2/b.lociarmap"
        XCTAssertNotEqual(WorldMapDownloadCache.fileName(for: a), WorldMapDownloadCache.fileName(for: b))
        XCTAssertNil(cache.read(a))
        cache.write(Data(repeating: 1, count: 1_000), for: a)
        let old = dir.appendingPathComponent(WorldMapDownloadCache.fileName(for: a))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3_600)], ofItemAtPath: old.path)
        cache.write(Data(repeating: 2, count: 1_000), for: b)
        cache.prune(limit: 1_500)
        XCTAssertNil(cache.read(a), "least recently used entry is pruned")
        XCTAssertEqual(cache.read(b)?.count, 1_000)
    }

    func testDeletedWorldMapCacheRejectsCapturedAndNewDownloadHandles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wm-delete-\(UUID().uuidString)")
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("wm-other-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: other) }
        let cache = WorldMapDownloadCache(directory: dir), unrelated = WorldMapDownloadCache(directory: other)
        let locator = "storage://post-world-maps/u/p/a.lociarmap", data = Data(repeating: 1, count: 128)
        XCTAssertTrue(cache.write(data, for: locator))
        try WorldMapDownloadCache(directory: dir).removeAll()
        XCTAssertFalse(cache.write(data, for: locator), "late completion must not recreate deleted geometry")
        XCTAssertFalse(WorldMapDownloadCache(directory: dir).write(data, for: locator))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertTrue(unrelated.write(data, for: locator))
        XCTAssertEqual(unrelated.read(locator), data)
    }

    func testCancelledWorldMapDownloadCannotCommitAfterItsAwait() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wm-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = WorldMapDownloadCache(directory: dir)
        let task = Task {
            try? await Task.sleep(for: .seconds(30))
            return cache.write(Data(repeating: 1, count: 128), for: "storage://post-world-maps/u/p/a.lociarmap")
        }
        task.cancel()
        let committed = await task.value
        XCTAssertFalse(committed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    @MainActor
    func testSDKRegistrationIsSingleFlightAndDrainWaitsForCompletion() async throws {
        let gate = PushSDKRegistrationFlight()
        let started = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        var calls = 0, completed = false, drained = false
        let first = Task { try await gate.register {
            calls += 1; started.continuation.yield(()); started.continuation.finish()
            for await _ in release.stream { break }
            completed = true
        } }
        for await _ in started.stream { break }
        let joined = AsyncStream<Void>.makeStream()
        let second = Task {
            joined.continuation.yield(()); joined.continuation.finish()
            try await gate.register { calls += 1 }
        }
        for await _ in joined.stream { break }
        let draining = AsyncStream<Void>.makeStream()
        let drain = Task {
            draining.continuation.yield(()); draining.continuation.finish()
            await gate.drain(); drained = true
        }
        for await _ in draining.stream { break }
        XCTAssertEqual(calls, 1); XCTAssertFalse(drained)
        release.continuation.yield(()); release.continuation.finish()
        try await first.value; try await second.value; await drain.value
        XCTAssertTrue(completed); XCTAssertTrue(drained); XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testSDKRegistrationFailureDoesNotPreventRetry() async throws {
        let gate = PushSDKRegistrationFlight()
        do { try await gate.register { throw URLError(.notConnectedToInternet) }; XCTFail("Expected failure") }
        catch { XCTAssertTrue(error is URLError) }
        var calls = 0
        try await gate.register { calls += 1 }
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testPushRegistrationWaitsForSessionAndDeduplicatesSuccessfulRegistration() async {
        let client = RecordingPushClient()
        let coordinator = PushTokenCoordinator(client: client, installationID: UUID(), locale: { "tr-TR" })
        let user = UUID()
        coordinator.updateToken("first-token")
        await coordinator.finishPendingRegistration()
        XCTAssertTrue(client.calls.isEmpty)
        coordinator.updateUser(user)
        await coordinator.finishPendingRegistration()
        coordinator.updateUser(user)
        coordinator.updateToken("first-token")
        await coordinator.finishPendingRegistration()
        XCTAssertEqual(client.calls, [.register(user, "first-token", "tr-TR")])
    }

    @MainActor
    func testPushRotationAndLocaleChangeRefreshRegistration() async {
        let client = RecordingPushClient()
        var locale = "tr"
        let coordinator = PushTokenCoordinator(client: client, installationID: UUID(), locale: { locale })
        let user = UUID()
        coordinator.updateUser(user)
        coordinator.updateToken("first-token")
        await coordinator.finishPendingRegistration()
        coordinator.updateToken("rotated-token")
        await coordinator.finishPendingRegistration()
        locale = "en"
        coordinator.updateUser(user)
        await coordinator.finishPendingRegistration()
        XCTAssertEqual(client.calls, [
            .register(user, "first-token", "tr"), .register(user, "rotated-token", "tr"),
            .register(user, "rotated-token", "en")
        ])
    }

    @MainActor
    func testFailedPushRegistrationCanRetryWithoutTokenChange() async {
        let client = RecordingPushClient()
        client.failNextRegistration = true
        let coordinator = PushTokenCoordinator(client: client, installationID: UUID(), locale: { "en" })
        let user = UUID()
        var failures = 0
        coordinator.onFailure = { _ in failures += 1 }
        coordinator.updateUser(user)
        coordinator.updateToken("token")
        await coordinator.finishPendingRegistration()
        coordinator.updateUser(user)
        await coordinator.finishPendingRegistration()
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(client.calls, [.register(user, "token", "en"), .register(user, "token", "en")])
    }

    @MainActor
    func testPushSignOutDrainsInFlightRegistrationBeforeUnregistering() async {
        let client = RecordingPushClient()
        client.pauseNextRegistration = true
        let coordinator = PushTokenCoordinator(client: client, installationID: UUID(), locale: { "en" })
        let user = UUID()
        coordinator.updateUser(user)
        coordinator.updateToken("old-token")
        await client.waitForRegistrationStart()
        coordinator.updateToken("queued-token")
        let disconnectStarted = AsyncStream<Void>.makeStream()
        let disconnect = Task {
            coordinator.updateUser(nil)
            disconnectStarted.continuation.yield(())
            disconnectStarted.continuation.finish()
            await coordinator.disconnect(userID: user)
        }
        for await _ in disconnectStarted.stream { break }
        XCTAssertEqual(client.calls, [.register(user, "old-token", "en")])
        client.releaseRegistration()
        await disconnect.value
        XCTAssertNil(coordinator.userID)
        XCTAssertFalse(client.unregisteredWhileRegistering)
        XCTAssertEqual(client.calls, [.register(user, "old-token", "en"), .unregister(user)])
    }

    @MainActor
    func testPushRegistrationIsRemovedOnceUntilANewRegistrationSucceeds() async {
        let client = RecordingPushClient()
        let coordinator = PushTokenCoordinator(client: client, installationID: UUID(), locale: { "en" })
        let user = UUID()
        XCTAssertFalse(coordinator.isUnregistered(user))
        client.failNextUnregister = true
        await coordinator.disconnect(userID: user)
        XCTAssertFalse(coordinator.isUnregistered(user), "a failed removal is retried on the next transition")
        await coordinator.disconnect(userID: user)
        XCTAssertTrue(coordinator.isUnregistered(user))
        XCTAssertFalse(coordinator.isUnregistered(UUID()))
        coordinator.updateUser(user)
        coordinator.updateToken("token")
        await coordinator.finishPendingRegistration()
        XCTAssertFalse(coordinator.isUnregistered(user), "a new registration must be removed again")
        XCTAssertEqual(client.calls, [.unregister(user), .unregister(user), .register(user, "token", "en")])
    }

    @MainActor
    func testQueuedPushRegistrationCannotBindAnObsoleteSession() async {
        let client = RecordingPushClient()
        let coordinator = PushTokenCoordinator(client: client, installationID: UUID(), locale: { "en" })
        let oldUser = UUID(), newUser = UUID()
        coordinator.updateUser(oldUser)
        coordinator.updateToken("token")
        coordinator.updateUser(newUser)
        await coordinator.finishPendingRegistration()
        XCTAssertEqual(client.calls, [.register(newUser, "token", "en")])
    }

    func testPushTargetsRequireRecipientAndValidateOptionalPost() {
        let recipient = UUID(), post = UUID()
        XCTAssertNil(PushNotificationTarget(recipient: nil, post: post.uuidString))
        XCTAssertNil(PushNotificationTarget(recipient: "invalid", post: nil))
        XCTAssertNil(PushNotificationTarget(recipient: recipient.uuidString, post: "invalid"))
        XCTAssertEqual(PushNotificationTarget(recipient: recipient.uuidString, post: post.uuidString)?.postID, post)
        XCTAssertNil(PushNotificationTarget(recipient: recipient.uuidString, post: "")?.postID)
        XCTAssertEqual(PushNotificationTarget(recipient: recipient.uuidString, post: nil)?.recipientID, recipient)
        let activity = "act_123e4567-e89b-12d3-a456-426614174000"
        XCTAssertEqual(PushNotificationTarget(recipient: recipient.uuidString, post: nil, activity: activity)?.activityID, activity)
        XCTAssertNil(PushNotificationTarget(recipient: recipient.uuidString, post: nil, activity: "a/b"))
        XCTAssertNil(PushNotificationTarget(recipient: recipient.uuidString, post: nil, activity: "a\n"))
    }

    func testActivityDecodesServerOpaqueAndLegacyIDsWithoutActorAttribution() throws {
        let recipient = UUID()
        for id in ["act_123e4567-e89b-12d3-a456-426614174000", String(repeating: "a", count: 64),
                   "legacy_opaque-123", "comment_existing-id", "A", String(repeating: "Z", count: 200)] {
            let fixture: [String: Any] = ["id": id, "kind": "follow", "actor_id": NSNull(),
                                        "recipient_id": recipient.uuidString, "body": "fixture",
                                        "created_at": "2026-10-04T12:00:00.000Z"]
            let item = try FirestoreJSON.decoder().decode(SocialActivity.self, from: JSONSerialization.data(withJSONObject: fixture))
            XCTAssertEqual(item.id, id)
            XCTAssertEqual(item.recipientID, recipient)
            XCTAssertNil(item.actorID)
            XCTAssertNil(item.readAt)
            XCTAssertEqual(SocialActivity.unreadIDs(in: [item]), [id])
            XCTAssertEqual(PushNotificationTarget(recipient: recipient.uuidString, post: nil, activity: id)?.activityID, id)
        }
    }

    func testMalformedActivityIDsRejectDecodingAndPushWithoutCrashing() throws {
        let recipient = UUID()
        for id in ["", "a/b", "a.b", " a", "a ", "a\n", "a\r\n", "é", "💬", String(repeating: "a", count: 201)] {
            let fixture: [String: Any] = ["id": id, "kind": "follow", "recipient_id": recipient.uuidString,
                                        "body": "fixture", "created_at": "2026-10-04T12:00:00.000Z"]
            XCTAssertThrowsError(try FirestoreJSON.decoder().decode(SocialActivity.self, from: JSONSerialization.data(withJSONObject: fixture)))
            XCTAssertNil(PushNotificationTarget(recipient: recipient.uuidString, post: nil, activity: id))
            XCTAssertFalse(SocialActivity.isValidID(id))
        }
        for id: Any in [NSNull(), 42, ["act_invalid-type"]] {
            let fixture: [String: Any] = ["id": id, "kind": "follow", "recipient_id": recipient.uuidString,
                                        "body": "fixture", "created_at": "2026-10-04T12:00:00.000Z"]
            XCTAssertThrowsError(try FirestoreJSON.decoder().decode(SocialActivity.self, from: JSONSerialization.data(withJSONObject: fixture)))
        }
    }

    func testActivityReadIDsComeFromUnreadRowsAndSkipMalformedIDs() {
        let now = Date(timeIntervalSince1970: 10)
        let item = SocialActivity(id: "act_123e4567-e89b-12d3-a456-426614174000", kind: "like", actorID: nil,
                                  recipientID: UUID(), postID: UUID(), body: "", createdAt: now, readAt: nil)
        let invalid = SocialActivity(id: "a/b", kind: "like", actorID: nil, recipientID: item.recipientID,
                                     postID: item.postID, body: "", createdAt: now, readAt: nil)
        XCTAssertEqual(SocialActivity.unreadIDs(in: [item, invalid, item]), [item.id])
        XCTAssertTrue(SocialActivity.unreadIDs(in: [item.markingRead(at: now), invalid]).isEmpty)
    }

    func testActivityReadAcknowledgementPreservesIdentityAndFirstReadTime() {
        let item = SocialActivity(id: "act_123e4567-e89b-12d3-a456-426614174000", kind: "like", actorID: nil, recipientID: UUID(), postID: nil,
                                  body: "fixture", createdAt: Date(timeIntervalSince1970: 10), readAt: nil)
        let first = item.markingRead(at: Date(timeIntervalSince1970: 20))
        XCTAssertEqual(first.id, item.id)
        XCTAssertNil(first.actorID)
        XCTAssertEqual(first.readAt, Date(timeIntervalSince1970: 20))
        XCTAssertEqual(first.markingRead(at: Date(timeIntervalSince1970: 30)), first)
    }

    func testAccountDeletionProviderSelectionRequiresAppleRevocationForLinkedAccounts() throws {
        XCTAssertEqual(try AccountDeletionMethod.resolve(providerIDs: ["password"], email: "ci@example.test"), .password)
        XCTAssertEqual(try AccountDeletionMethod.resolve(providerIDs: ["apple.com"], email: nil), .apple)
        XCTAssertEqual(try AccountDeletionMethod.resolve(providerIDs: ["password", "apple.com"], email: "ci@example.test"), .apple)
        XCTAssertThrowsError(try AccountDeletionMethod.resolve(providerIDs: ["password"], email: nil))
        XCTAssertThrowsError(try AccountDeletionMethod.resolve(providerIDs: ["google.com"], email: "ci@example.test", googleAvailable: false))
        XCTAssertEqual(try AccountDeletionMethod.resolve(providerIDs: ["google.com"], email: "ci@example.test", googleAvailable: true), .google)
        XCTAssertEqual(try AccountDeletionMethod.resolve(providerIDs: ["google.com", "apple.com"], email: nil, googleAvailable: true), .apple)
        XCTAssertEqual(try AccountDeletionMethod.resolve(providerIDs: ["password", "google.com"], email: "ci@example.test", googleAvailable: false), .password)
    }

    func testAppleReauthenticationUsesFreshNonceAndSHA256Hash() {
        let values = (0..<128).map { _ in AppleAuthorizationNonce.make() }
        XCTAssertEqual(Set(values).count, values.count)
        XCTAssertTrue(values.allSatisfy { $0.count == 32 })
        XCTAssertEqual(AppleAuthorizationNonce.hash("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @MainActor
    func testPasswordDeletionReauthenticatesAndRefreshesBeforeDelete() async throws {
        let client = RecordingDeletionClient(method: .password)
        try await AccountDeletionFlow.run(client: client, password: "ci-placeholder")
        XCTAssertEqual(client.calls, ["reauthenticate", "refresh", "delete"])
        XCTAssertEqual(client.receivedPassword, "ci-placeholder")
        XCTAssertNil(client.receivedAppleCode)
    }

    @MainActor
    func testAppleDeletionCarriesTheCodeAfterFirebaseReauthentication() async throws {
        let client = RecordingDeletionClient(method: .apple)
        try await AccountDeletionFlow.run(client: client, password: nil)
        XCTAssertEqual(client.calls, ["reauthenticate", "refresh", "delete"])
        XCTAssertEqual(client.receivedAppleCode, "synthetic-authorization-code")
    }

    @MainActor
    func testPasswordDeletionWithoutCredentialDoesNotStartReauthentication() async {
        for password in [nil, ""] as [String?] {
            let client = RecordingDeletionClient(method: .password)
            do { try await AccountDeletionFlow.run(client: client, password: password); XCTFail("Missing password must stop deletion") }
            catch { XCTAssertTrue(client.calls.isEmpty) }
        }
    }

    @MainActor
    func testReauthenticationFailureNeverRefreshesOrDeletes() async {
        let client = RecordingDeletionClient(method: .apple)
        client.reauthenticationError = AuthFlowError.reauthenticationCancelled
        do { try await AccountDeletionFlow.run(client: client, password: nil); XCTFail("Cancellation must stop deletion") }
        catch { XCTAssertEqual(client.calls, ["reauthenticate"]) }
    }

    @MainActor
    func testTokenRefreshFailureNeverDeletes() async {
        let client = RecordingDeletionClient(method: .apple)
        client.refreshError = RecordingDeletionClient.SyntheticFailure.unavailable
        do { try await AccountDeletionFlow.run(client: client, password: nil); XCTFail("Refresh failure must stop deletion") }
        catch { XCTAssertEqual(client.calls, ["reauthenticate", "refresh"]) }
    }

    @MainActor
    func testSessionChangeDuringReauthenticationNeverDeletes() async {
        let client = RecordingDeletionClient(method: .apple)
        client.changeSessionAfterReauthentication = true
        do { try await AccountDeletionFlow.run(client: client, password: nil); XCTFail("Changed session must stop deletion") }
        catch { XCTAssertEqual(client.calls, ["reauthenticate"]) }
    }

    @MainActor
    func testSessionChangeDuringRefreshNeverDeletes() async {
        let client = RecordingDeletionClient(method: .apple)
        client.changeSessionAfterRefresh = true
        do { try await AccountDeletionFlow.run(client: client, password: nil); XCTFail("Changed session must stop deletion") }
        catch { XCTAssertEqual(client.calls, ["reauthenticate", "refresh"]) }
    }

    @MainActor
    func testCancelledDeletionTaskMakesNoAuthenticationOrDeleteRequest() async {
        let client = RecordingDeletionClient(method: .apple)
        let task = Task { try await AccountDeletionFlow.run(client: client, password: nil) }
        task.cancel()
        do { try await task.value; XCTFail("Cancelled task must stop deletion") }
        catch { XCTAssertTrue(error is CancellationError); XCTAssertTrue(client.calls.isEmpty) }
    }

    @MainActor
    func testAppleRevocationFailurePropagatesFromDelete() async {
        let client = RecordingDeletionClient(method: .apple)
        client.deletionError = AuthFlowError.appleRevocationFailed
        do { try await AccountDeletionFlow.run(client: client, password: nil); XCTFail("Revocation failure must surface") }
        catch let error as AuthFlowError {
            if case .appleRevocationFailed = error {} else { XCTFail("Unexpected auth error") }
            XCTAssertEqual(client.calls, ["reauthenticate", "refresh", "delete"])
        } catch { XCTFail("Unexpected error type") }
    }
}

@MainActor
private final class RecordingDeletionClient: AccountDeletionClient {
    enum SyntheticFailure: Error { case unavailable }
    let method: AccountDeletionMethod
    private(set) var calls: [String] = []
    private(set) var receivedPassword: String?
    private(set) var receivedAppleCode: String?
    var reauthenticationError: Error?
    var refreshError: Error?
    var deletionError: Error?
    var changeSessionAfterReauthentication = false
    var changeSessionAfterRefresh = false
    private var sessionMatches = true
    init(method: AccountDeletionMethod) { self.method = method }
    func assertCurrentSession() throws { if !sessionMatches { throw AuthFlowError.notSignedIn } }
    func reauthenticate(password: String?) async throws -> String? {
        calls.append("reauthenticate")
        receivedPassword = password
        if let reauthenticationError { throw reauthenticationError }
        if changeSessionAfterReauthentication { sessionMatches = false }
        return method == .apple ? "synthetic-authorization-code" : nil
    }
    func refreshSession() async throws {
        calls.append("refresh")
        if let refreshError { throw refreshError }
        if changeSessionAfterRefresh { sessionMatches = false }
    }
    func delete(appleAuthorizationCode: String?) async throws {
        calls.append("delete")
        receivedAppleCode = appleAuthorizationCode
        if let deletionError { throw deletionError }
    }
}

@MainActor
private final class RecordingPushClient: PushRegistrationClient {
    enum Call: Equatable {
        case register(UUID, String, String)
        case unregister(UUID)
    }
    enum SyntheticFailure: Error { case unavailable }
    private(set) var calls: [Call] = []
    var failNextRegistration = false
    var pauseNextRegistration = false
    private var registrationStarted = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var registrationInFlight = false
    private(set) var unregisteredWhileRegistering = false

    func register(token: String, installationID: UUID, userID: UUID, locale: String) async throws {
        calls.append(.register(userID, token, locale))
        registrationInFlight = true
        defer { registrationInFlight = false }
        registrationStarted = true
        if pauseNextRegistration {
            pauseNextRegistration = false
            await withCheckedContinuation { continuation in
                releaseWaiter = continuation
                startWaiter?.resume()
                startWaiter = nil
            }
        }
        if failNextRegistration {
            failNextRegistration = false
            throw SyntheticFailure.unavailable
        }
    }

    var failNextUnregister = false

    func unregister(installationID: UUID, userID: UUID) async throws {
        unregisteredWhileRegistering = registrationInFlight
        calls.append(.unregister(userID))
        if failNextUnregister {
            failNextUnregister = false
            throw SyntheticFailure.unavailable
        }
    }
    func waitForRegistrationStart() async {
        guard !registrationStarted else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }
    func releaseRegistration() { releaseWaiter?.resume(); releaseWaiter = nil }
}

final class LocalizationBundleTests: XCTestCase {
    func testAllSupportedLanguagesShipCompiledUITranslations() throws {
        for locale in ["tr", "en", "zh-Hans", "hi", "es", "fr", "ar", "bn", "pt", "ru", "de", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: locale, ofType: "lproj"), "Missing compiled locale: \(locale)")
            let bundle = try XCTUnwrap(Bundle(path: path))
            let value = bundle.localizedString(forKey: "Hesabı sil", value: nil, table: "Localizable")
            XCTAssertFalse(value.isEmpty)
            if locale != "tr" { XCTAssertNotEqual(value, "Hesabı sil", "Locale \(locale) fell back to the key") }
        }
    }

    func testCompiledEnglishMessagesRetainTypedArgumentsAndARTerminology() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj"))
        let bundle = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(bundle.localizedString(forKey: "Yön kilitleniyor", value: nil, table: "Localizable"), "Aligning direction")
        let format = bundle.localizedString(forKey: "Paylaşırken baktığın yöne %lld° sağa dön.", value: nil, table: "Localizable")
        XCTAssertEqual(String(format: format, 15), "Turn 15° right toward the direction you faced when posting.")
    }

    func testPermissionsShipLocalizedCameraLocationAndPreciseLocationPurpose() throws {
        for locale in ["tr", "en", "zh-Hans", "hi", "es", "fr", "ar", "bn", "pt", "ru", "de", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: locale, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in ["NSCameraUsageDescription", "NSLocationWhenInUseUsageDescription", "GeospatialAccuracy"] {
                let value = bundle.localizedString(forKey: key, value: nil, table: "InfoPlist")
                XCTAssertNotEqual(value, key, "Permission \(key) is missing for \(locale)")
                XCTAssertFalse(value.isEmpty)
            }
        }
    }
}

final class AcceptedDeletionErrorPolicyTests: XCTestCase {
    func testAcceptedDeletionReachesDedicatedUIWhileOtherUnavailableErrorsRemainRetryable() throws {
        let pending = try XCTUnwrap(BackendErrorPolicy.map(code: 14, message: "pending", userInfo: ["details": ["reason": "deletion_pending"]]))
        XCTAssertEqual(pending.reason, "deletion_pending")
        for reason in ["busy_retry", "service_paused"] {
            XCTAssertNil(BackendErrorPolicy.map(code: 14, message: "retry", userInfo: ["details": ["reason": reason]]))
        }
    }
}

final class AdminContentDecodingTests: XCTestCase {
    func testAnonymousPostFlagSurvivesLocalStorageAndLegacyDraftsRemainReadable() throws {
        var post = UITestFixtures.post
        post.anonymous = true
        let data = try JSONEncoder().encode(post)
        XCTAssertTrue(try JSONDecoder().decode(LociPost.self, from: data).isAnonymous)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "anonymous")
        XCTAssertFalse(try JSONDecoder().decode(LociPost.self, from: JSONSerialization.data(withJSONObject: legacy)).isAnonymous)
    }

    func testPanelPostRemainsApproximateWhenDecodedByTheNativeReader() throws {
        let postID = UUID(), authorID = UUID(), anchorID = UUID(), layerID = UUID()
        let geo: [String: Any] = ["latitude": 41.0, "longitude": 29.0, "altitude": 0, "heading": 0]
        let anchor: [String: Any] = [
            "id": anchorID.uuidString, "transform": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -1.5, 1],
            "pinQuality": "freeSpaceApproximate", "hitSource": "frontOfCamera", "surfaceAlignment": "free_space",
            "trackingQuality": "unknown", "worldMappingStatus": "notAvailable", "geoPose": geo,
            "physicalRectMeters": ["width": 0.45, "height": 0.51], "capturedAt": "2026-10-05T00:00:00Z"
        ]
        let row: [String: Any] = [
            "id": postID.uuidString, "creator_id": authorID.uuidString, "creator_handle": "panel_author",
            "created_at": "2026-10-05T00:00:00.123Z", "pose": geo, "caption": "Panel post",
            "status": "active", "visibility": "public", "age_rating": "all",
            "anchor_bundle": ["schemaVersion": 2, "provider": "admin", "coordinateSpace": "admin_geo_estimate", "anchor": anchor],
            "edit_data": ["version": 1, "canvas": ["width": 1080, "height": 1920], "layers": [[
                "id": layerID.uuidString, "type": "text", "text": "AR text", "color": "#00FF00", "opacity": 0.8, "scale": 1.2, "rotation": 15
            ]]], "content_source": ["platform": "other", "title": "AR text"]
        ]
        let post = try FirestoreJSON.decoder().decode(BackendPostRow.self, from: JSONSerialization.data(withJSONObject: row)).domainPost()
        XCTAssertEqual(post.creatorID, authorID)
        XCTAssertEqual(post.anchorBundle.provider, "admin")
        XCTAssertEqual(post.anchorBundle.coordinateSpace, "admin_geo_estimate")
        XCTAssertEqual(post.anchorBundle.anchor.pinQuality, .freeSpaceApproximate)
        XCTAssertNil(post.anchorBundle.anchor.persistence)
        XCTAssertEqual(post.editData.layers.first?.colorHex, "#00FF00")
        XCTAssertEqual(post.contentSource, ContentSource.text("AR text"))
        var noteRow = row
        noteRow["note_kind"] = "location"
        noteRow["is_anonymous"] = true
        let note = try FirestoreJSON.decoder().decode(BackendPostRow.self, from: JSONSerialization.data(withJSONObject: noteRow)).domainPost()
        XCTAssertTrue(note.isLocationNote)
        XCTAssertTrue(note.isAnonymous)
        XCTAssertEqual(try JSONDecoder().decode(LociPost.self, from: JSONEncoder().encode(note)).noteKind, "location")
        var targetedRow = row
        targetedRow["visibility"] = "private"
        targetedRow["sponsorship"] = ["brand_name": "Coffee Brand", "terms": "Use LOCI20 before expiry.", "expires_at": "2026-11-01T00:00:00Z"]
        let offer = try FirestoreJSON.decoder().decode(BackendPostRow.self, from: JSONSerialization.data(withJSONObject: targetedRow)).domainPost()
        XCTAssertEqual(offer.sponsorship?.brandName, "Coffee Brand")
        XCTAssertEqual(offer.sponsorship?.terms, "Use LOCI20 before expiry.")
        XCTAssertFalse(PublicSafetyPolicy.isListedInPublicDiscover(offer), "A private offer must not enter public discovery")
        let stored = try JSONEncoder().encode(offer)
        XCTAssertEqual(try JSONDecoder().decode(LociPost.self, from: stored).sponsorship, offer.sponsorship)
        let pageJSON: [String: Any] = ["posts": [["invalid_legacy_row": true], row], "next": "raw-page-cursor"]
        let page = try FirestoreJSON.decoder().decode(BackendPostPageResponse.self, from: JSONSerialization.data(withJSONObject: pageJSON))
        XCTAssertEqual(page.posts.map(\.id), [postID])
        XCTAssertEqual(page.next, "raw-page-cursor", "A discarded row must not stop pagination")
    }

    func testAdminManagedPostDecodesAvatarAndOfficialBadge() throws {
        let postID = UUID(), authorID = UUID()
        let geo: [String: Any] = ["latitude": 41.0, "longitude": 29.0, "altitude": 0, "heading": 0]
        let row: [String: Any] = [
            "id": postID.uuidString, "creator_id": authorID.uuidString, "creator_handle": "admin_team",
            "creator_avatar_url": "https://example.com/admin_avatar.png",
            "created_at": "2026-10-05T00:00:00.123Z", "pose": geo, "caption": "Official Announcement",
            "status": "active", "visibility": "public", "age_rating": "all",
            "admin_managed": true,
            "anchor_bundle": ["schemaVersion": 2, "provider": "admin", "coordinateSpace": "admin_geo_estimate", "anchor": [
                "id": UUID().uuidString, "transform": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -1.5, 1],
                "pinQuality": "freeSpaceApproximate", "hitSource": "frontOfCamera", "surfaceAlignment": "free_space",
                "trackingQuality": "unknown", "worldMappingStatus": "notAvailable", "geoPose": geo,
                "physicalRectMeters": ["width": 0.45, "height": 0.51], "capturedAt": "2026-10-05T00:00:00Z"
            ]],
            "edit_data": ["version": 1, "canvas": ["width": 1080, "height": 1920], "layers": []]
        ]
        let post = try FirestoreJSON.decoder().decode(BackendPostRow.self, from: JSONSerialization.data(withJSONObject: row)).domainPost()
        XCTAssertTrue(post.isOfficialContent)
        XCTAssertEqual(post.creatorAvatarURL?.absoluteString, "https://example.com/admin_avatar.png")
        XCTAssertEqual(post.creatorHandle, "admin_team")
    }
}

final class ProfileTextPolicyTests: XCTestCase {
    func testBioCountsUTF16LikeFirestoreRules() {
        // firestore.rules `bio.size() <= 300` counts UTF-16 code units (verified against the emulator).
        XCTAssertEqual(ProfileTextPolicy.length(String(repeating: "ı", count: 300)), 300)
        XCTAssertEqual(ProfileTextPolicy.length(String(repeating: "😀", count: 150)), 300)
        XCTAssertEqual(ProfileTextPolicy.length("👨‍👩‍👧"), 8)
    }

    func testClampingNeverSplitsACharacterAndStaysWithinTheRuleLimit() {
        let limit = ProfileTextPolicy.bioLimit
        let emoji = ProfileTextPolicy.clamped(String(repeating: "😀", count: 151), limit: limit)
        XCTAssertEqual(emoji, String(repeating: "😀", count: 150))
        let families = ProfileTextPolicy.clamped(String(repeating: "👨‍👩‍👧", count: 40), limit: limit)
        XCTAssertEqual(families.count, 37, "37 × 8 = 296; a 38th family would exceed 300")
        XCTAssertLessThanOrEqual(ProfileTextPolicy.length(families), limit)
        let mixed = String(repeating: "a", count: 299) + "😀"
        XCTAssertEqual(ProfileTextPolicy.clamped(mixed, limit: limit), String(repeating: "a", count: 299))
        XCTAssertEqual(ProfileTextPolicy.clamped("merhaba", limit: limit), "merhaba")
    }
}

private actor CallbackAuthRepository: AuthRepository {
    let user: LociUser
    init(user: LociUser) { self.user = user }
    private var unsupported: Error { AuthFlowError.unsupported }
    func currentUser() async -> LociUser? { user }
    func sessionChanges() async -> AsyncStream<LociUser?> { AsyncStream { $0.finish() } }
    func signIn(email: String, password: String) async throws -> LociUser { user }
    func signUp(email: String, password: String, redirectTo: URL) async throws -> AuthSignUpResult { throw unsupported }
    func requestPasswordReset(email: String, redirectTo: URL) async throws { throw unsupported }
    func updatePassword(_ password: String) async throws -> LociUser { throw unsupported }
    func updateProfile(handle: String, avatar: AvatarChoice, bio: String?) async throws -> LociUser { throw unsupported }
    func resendVerificationEmail(email: String) async throws { throw unsupported }
    func sendMagicLink(email: String, redirectTo: URL) async throws { throw unsupported }
    func verifyEmailOTP(email: String, code: String) async throws -> LociUser { throw unsupported }
    func completeAuthCallback(_ url: URL) async throws -> LociUser? { user }
    func signInWithApple(identityToken: String, nonce: String?, fullName: String?) async throws -> LociUser { throw unsupported }
    func signOut() async {}
    func accountDeletionMethod() async throws -> AccountDeletionMethod { throw unsupported }
    func deleteAccount(password _: String?, expectedUserID _: UUID) async throws { throw unsupported }
}

/// Holds `currentUser()` until the test answers, like a sleeping backend at launch.
private actor DeferredAuthRepository: AuthRepository {
    let cached: LociUser?
    private var pending: CheckedContinuation<LociUser?, Never>?
    init(cached: LociUser?) { self.cached = cached }
    var isValidating: Bool { pending != nil }
    func answer(_ user: LociUser?) { pending?.resume(returning: user); pending = nil }
    private var unsupported: Error { AuthFlowError.unsupported }
    func cachedSessionUser() async -> LociUser? { cached }
    func currentUser() async -> LociUser? { await withCheckedContinuation { pending = $0 } }
    func sessionChanges() async -> AsyncStream<LociUser?> { AsyncStream { $0.finish() } }
    func signIn(email: String, password: String) async throws -> LociUser { throw unsupported }
    func signUp(email: String, password: String, redirectTo: URL) async throws -> AuthSignUpResult { throw unsupported }
    func requestPasswordReset(email: String, redirectTo: URL) async throws { throw unsupported }
    func updatePassword(_ password: String) async throws -> LociUser { throw unsupported }
    func updateProfile(handle: String, avatar: AvatarChoice, bio: String?) async throws -> LociUser { throw unsupported }
    func resendVerificationEmail(email: String) async throws { throw unsupported }
    func sendMagicLink(email: String, redirectTo: URL) async throws { throw unsupported }
    func verifyEmailOTP(email: String, code: String) async throws -> LociUser { throw unsupported }
    func completeAuthCallback(_ url: URL) async throws -> LociUser? { nil }
    func signInWithApple(identityToken: String, nonce: String?, fullName: String?) async throws -> LociUser { throw unsupported }
    func signOut() async {}
    func accountDeletionMethod() async throws -> AccountDeletionMethod { throw unsupported }
    func deleteAccount(password _: String?, expectedUserID _: UUID) async throws { throw unsupported }
}

final class FastLaunchTests: XCTestCase {
    @MainActor
    private func launch(_ repository: DeferredAuthRepository, answer: LociUser?) async throws -> (opened: AppSession.Phase, settled: AppSession.Phase) {
        let session = AppSession(authRepository: repository, backendConfigured: false)
        let bootstrap = Task { await session.bootstrap() }
        var validating = false
        for _ in 0..<500 {
            if await repository.isValidating { validating = true; break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(validating, "launch re-validates over the network")
        let opened = session.phase
        await repository.answer(answer)
        await bootstrap.value
        return (opened, session.phase)
    }

    @MainActor
    func testReturningMemberOpensBeforeTheNetworkCheck() async throws {
        let cached = LociUser(id: UUID(), handle: "kans")
        let hydrated = LociUser(id: cached.id, handle: "kans_live")
        let phases = try await launch(DeferredAuthRepository(cached: cached), answer: hydrated)
        XCTAssertEqual(phases.opened, .signedIn(cached))
        XCTAssertEqual(phases.settled, .signedIn(hydrated))
    }

    @MainActor
    func testRevokedSessionStillEndsSignedOut() async throws {
        let phases = try await launch(DeferredAuthRepository(cached: LociUser(id: UUID(), handle: "kans")), answer: nil)
        XCTAssertEqual(phases.settled, .signedOut)
    }

    @MainActor
    func testFirstLaunchWithoutAnEstablishedSessionWaits() async throws {
        let user = LociUser(id: UUID(), handle: "kans")
        let phases = try await launch(DeferredAuthRepository(cached: nil), answer: user)
        XCTAssertEqual(phases.opened, .loading)
        XCTAssertEqual(phases.settled, .signedIn(user))
    }
}

final class PasswordResetLinkTests: XCTestCase {
    @MainActor
    func testResetLinkCannotPushASignedInAccountIntoRecovery() async throws {
        let user = LociUser(id: UUID(), handle: "kans")
        let session = AppSession(authRepository: CallbackAuthRepository(user: user), backendConfigured: false)
        try await session.signIn(email: "a@example.test", password: UUID().uuidString) // the fake accepts any value
        XCTAssertEqual(session.phase, .signedIn(user))
        await session.handleOpenURL(try XCTUnwrap(URL(string: "lociar://password-reset")))
        XCTAssertEqual(session.phase, .signedIn(user), "an unsolicited reset link leaves the session as it was")
        await session.handleOpenURL(try XCTUnwrap(URL(string: "lociar://auth-callback")))
        XCTAssertEqual(session.phase, .signedIn(user))
    }
}

/// The composer's mirror of the createPost text filter and link ban. The cases are shared with
/// functions/test/client-text-policy.test.mjs, which checks them against the server code.
final class PostTextPolicyTests: XCTestCase {
    private struct Case: Decodable { let text: String; let blocked: Bool; let link: Bool }

    private func cases() throws -> [Case] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../functions/test/fixtures/text-policy-cases.json").standardizedFileURL
        return try JSONDecoder().decode([Case].self, from: Data(contentsOf: url))
    }

    func testBlockedTermsMatchTheServerFilter() throws {
        for item in try cases() {
            XCTAssertEqual(PostTextPolicy.containsBlockedTerm(item.text), item.blocked, item.text)
        }
    }

    func testLinkCheckNeverRefusesTextTheServerAccepts() throws {
        let all = try cases()
        for item in all where PostTextPolicy.containsLink(item.text) {
            XCTAssertTrue(item.link, "the server accepts \(item.text)")
        }
        for text in ["https://example.com", "ornek.com", "bit.ly/abc", "www.ornek", "192.168.1.1", "ornek[.]com", "ornek (nokta) com", "yandex.рф"] {
            XCTAssertTrue(PostTextPolicy.containsLink(text), text)
        }
        XCTAssertNil(PostTextPolicy.refusal(for: "Harika bir yer, tekrar geleceğim!"))
        XCTAssertNotNil(PostTextPolicy.refusal(for: "siktir git"))
    }

    func testBackgroundPublishNoticeKeepsRefusalsVisible() {
        let receipt = PostPublishReceipt(postID: UUID(), status: .active, placementState: nil, idempotentReplay: false)
        XCTAssertEqual(CreatePostView.backgroundNotice(for: .published(receipt))?.isSuccess, true)
        XCTAssertEqual(CreatePostView.backgroundNotice(for: .rejected("x"))?.isSuccess, false)
        XCTAssertEqual(CreatePostView.backgroundNotice(for: .queued(.backendUnavailable))?.isSuccess, false)
    }
}

final class AppVersionGateTests: XCTestCase {
    func testMinimumVersionComparesNumbersAndFailsOpen() {
        XCTAssertTrue(AppVersionGate.isOutdated(current: "1.0.1", minimum: "1.0.2"))
        XCTAssertFalse(AppVersionGate.isOutdated(current: "1.0.2", minimum: "1.0.2"))
        XCTAssertFalse(AppVersionGate.isOutdated(current: "1.0.10", minimum: "1.0.9"))
        XCTAssertTrue(AppVersionGate.isOutdated(current: "1.0", minimum: "1.0.1"))
        XCTAssertFalse(AppVersionGate.isOutdated(current: "1.1", minimum: "1.1.0"))
        XCTAssertFalse(AppVersionGate.isOutdated(current: "1.0.0", minimum: nil))
        XCTAssertFalse(AppVersionGate.isOutdated(current: "1.0.0", minimum: "garbage"))
        XCTAssertFalse(AppVersionGate.isOutdated(current: "1.0.0", minimum: ""))
        XCTAssertFalse(AppVersionGate.isOutdated(current: "unknown", minimum: "9.0"))
    }
}

final class CommentLimitTests: XCTestCase {
    func testCommentLedgerWindowsMatchTheServer() {
        let now = Date(timeIntervalSince1970: 5 * 86_400 + 30)
        let day = Int64(5), minute = Int64((now.timeIntervalSince1970 / 60).rounded(.down))
        XCTAssertNil(SocialLimitError.commentLimit(ledger: nil, now: now))
        XCTAssertEqual(SocialLimitError.commentLimit(ledger: ["minute": ["window": minute, "count": 10]], now: now), .commentsPerMinute)
        XCTAssertNil(SocialLimitError.commentLimit(ledger: ["minute": ["window": minute - 1, "count": 10]], now: now), "an old minute is over")
        XCTAssertEqual(SocialLimitError.commentLimit(ledger: ["day": ["window": day, "count": 200], "minute": ["window": minute, "count": 1]], now: now), .commentsPerDay)
        XCTAssertNil(SocialLimitError.commentLimit(ledger: ["day": ["window": day - 1, "count": 200]], now: now), "yesterday does not count")
        XCTAssertNil(SocialLimitError.commentLimit(ledger: ["day": ["window": day, "count": 199]], now: now))
    }
}
