import Foundation
import UIKit

enum UITestFixtures {
#if DEBUG
    static var signedOutSessionEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_SIGNED_OUT") }
    static var authenticatedSessionEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_AUTHENTICATED") }
    static var authenticatedUser: LociUser {
        var user = ProcessInfo.processInfo.arguments.contains("UITEST_OTHER_USER")
            ? LociUser(id: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!, handle: "not_okuru", email: nil)
            : creator
        if ProcessInfo.processInfo.arguments.contains("UITEST_GUEST_ACCOUNT") { user.role = "anonymous" }
        return user
    }
    static var sampleContentEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_SAMPLE_CONTENT") }
    static var discoverPaginationEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_DISCOVER_PAGINATION") }
    static var discoverFailureEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_DISCOVER_ERROR") }
    static var socialARPreviewEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_SOCIAL_AR_PREVIEW") }
    static var editorPreviewEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_EDITOR_PREVIEW") }
    static var openEditorDirectly: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_OPEN_EDITOR_DIRECTLY") }
    static var openPostDirectly: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_OPEN_POST_DIRECTLY") }
    static var officialContentEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_OFFICIAL_CONTENT") }
    static var translationUnavailableEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_TRANSLATION_UNAVAILABLE") }
    static var cameraPermissionDenied: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_CAMERA_DENIED") }
    static var locationPermissionDenied: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_LOCATION_DENIED") }
    static var attachSampleImageEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_ATTACH_SAMPLE_IMAGE") }
    /// App Store screenshot fixture: a dozen notes around Galata in the app's language (Turkish or English).
    static var showcaseEnabled: Bool { ProcessInfo.processInfo.arguments.contains("UITEST_SHOWCASE") }
    /// A syntactically valid, unusable Google client so UI tests can check the button (CI has no real one).
    static var googleButtonClientID: String? {
        ProcessInfo.processInfo.arguments.contains("UITEST_GOOGLE_BUTTON") ? "000000000000-uitest.apps.googleusercontent.com" : nil
    }
#else
    static let googleButtonClientID: String? = nil
    static let signedOutSessionEnabled = false
    static let authenticatedSessionEnabled = false
    static let sampleContentEnabled = false
    static let discoverPaginationEnabled = false
    static let discoverFailureEnabled = false
    static let socialARPreviewEnabled = false
    static let editorPreviewEnabled = false
    static let openEditorDirectly = false
    static let openPostDirectly = false
    static let officialContentEnabled = false
    static let translationUnavailableEnabled = false
    static let cameraPermissionDenied = false
    static let locationPermissionDenied = false
    static let attachSampleImageEnabled = false
    static let showcaseEnabled = false
#endif

    static let creator = LociUser(
        id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
        handle: "mekan_kasifi",
        email: nil
    )

    static let anchor = SurfaceAnchor(
        id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
        transform: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -0.8, 1],
        pinQuality: .planeGeometry,
        hitSource: .planeGeometry,
        surfaceAlignment: .vertical,
        trackingQuality: .normal,
        worldMappingStatus: .mapped,
        surfaceNormal: Vector3(x: 0, y: 0, z: 1),
        physicalRectMeters: PhysicalRectMeters(width: 0.34, height: 0.60),
        geoPose: GeoPose(latitude: 41.0082, longitude: 28.9784, altitude: 35, heading: 90, accuracy: 5)
    )

#if DEBUG
    /// Debug-only: renders a legacy photo layer for UI tests of old posts. Never compiled into Release.
    static var samplePhotoURL: URL {
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("loci_sample_wall_photo.jpg")
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            let size = CGSize(width: 800, height: 600)
            let renderer = UIGraphicsImageRenderer(size: size)
            let image = renderer.image { context in
                let cgContext = context.cgContext
                let colors = [
                    UIColor(red: 0.10, green: 0.65, blue: 0.85, alpha: 1.0).cgColor,
                    UIColor(red: 0.20, green: 0.88, blue: 0.60, alpha: 1.0).cgColor
                ] as CFArray
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
                    cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
                }
                let badgeRect = CGRect(x: 100, y: 160, width: 600, height: 280)
                UIColor.black.withAlphaComponent(0.45).setFill()
                UIBezierPath(roundedRect: badgeRect, cornerRadius: 28).fill()
                
                let text = "LociDrop\nDuvar Fotoğrafı"
                let paragraphStyle = NSMutableParagraphStyle()
                paragraphStyle.alignment = .center
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 48, weight: .bold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraphStyle
                ]
                (text as NSString).draw(in: CGRect(x: 120, y: 220, width: 560, height: 160), withAttributes: attrs)
            }
            if let data = image.jpegData(compressionQuality: 0.9) {
                try? data.write(to: fileURL)
            }
        }
        return fileURL
    }
#endif

    static var post: LociPost {
        if showcaseEnabled, let hero = showcasePosts.first { return hero }
#if DEBUG
        let platformKey = ProcessInfo.processInfo.environment["UITEST_FIXTURE_PLATFORM"]?.lowercased()
#else
        let platformKey: String? = nil
#endif
        let source: ContentSource
        let caption: String
        var layers: [EditLayer] = []

        if let platformKey {
            switch platformKey {
            case "text":
                caption = "Bu tarihi taş duvar, mahallenin hafızasını taşıyor."
                source = .text(caption)
                layers = [
                    EditLayer(id: UUID(), kind: .text, text: caption, assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
                ]
#if DEBUG
            case "photo":
                caption = "Tarihi taş duvarın özel anı fotoğrafı."
                let photoURL = samplePhotoURL
                source = .image(photoURL)
                layers = [
                    EditLayer(id: UUID(), kind: .image, text: nil, assetURL: photoURL, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
                ]
#endif
            default:
                // Social media links were removed (9 Oct 2026); any other key falls back to a text post.
                caption = "Bu tarihi taş duvar, mahallenin hafızasını taşıyor."
                source = .text(caption)
            }
        } else {
            source = .text("Buradaydık.")
            caption = "Bu duvar, mahallenin yıllardır değişmeyen buluşma noktası."
            layers = [
                EditLayer(id: UUID(), kind: .text, text: "Buradaydık.", assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
            ]
        }

        return LociPost(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            creatorID: creator.id,
            creatorHandle: creator.handle,
            createdAt: Date().addingTimeInterval(-1_800),
            caption: caption,
            status: .active,
            visibility: .public,
            ageRating: .all,
            anchorBundle: AnchorBundle(anchor: anchor),
            editData: EditData(layers: layers.isEmpty ? [
                EditLayer(id: UUID(), kind: .text, text: caption, assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
            ] : layers),
            contentSource: source,
            counts: PostCounts(views: 128, likes: 24, comments: 2),
            adminManaged: officialContentEnabled ? true : nil
        )
    }

    /// Computed like `post`, so relative timestamps stay relative to now.
    static var comments: [LociComment] {
        if showcaseEnabled { return showcaseComments }
        return [
        LociComment(id: UUID(), postID: post.id, userID: UUID(), username: "deniz", text: "Bu hikâyeyi bilmiyordum.", createdAt: Date().addingTimeInterval(-900)),
        LociComment(id: UUID(), postID: post.id, userID: UUID(), username: "arda", text: "Bir sonraki gelişimde AR’da bakacağım.", createdAt: Date().addingTimeInterval(-420))
    ]
    }

    /// Posts that list screens show for sample content: the showcase set, or the single sample post.
    static var samplePosts: [LociPost] { showcaseEnabled ? showcasePosts : [post] }

    static var sampleProfileBio: String {
        showcaseText("Şehrin unutulan hikâyelerini bulunduğu yere bırakıyorum.",
                     "I leave the city's forgotten stories right where they happened.")
    }
}

// MARK: - App Store showcase (UITEST_SHOWCASE)

extension UITestFixtures {
    private static var showcaseUsesTurkish: Bool {
        (Locale.preferredLanguages.first ?? "en").hasPrefix("tr")
    }

    private static func showcaseText(_ turkish: String, _ english: String) -> String {
        showcaseUsesTurkish ? turkish : english
    }

    private struct ShowcaseNote {
        let id: String
        let tr: String
        let en: String
        let latitude: Double
        let longitude: Double
        let location: Bool
        let handle: String?
        let likes: Int
        let comments: Int
        let minutesAgo: Double
        var official = false
    }

    /// Around Galata Tower (41.0256, 28.9742). Personal, place-bound notes; no business reviews.
    private static let showcaseNotes: [ShowcaseNote] = [
        ShowcaseNote(id: "33333333-3333-3333-3333-333333333333",
                     tr: "Gün batımında kulenin gölgesi tam bu basamaklara düşüyor. Beş dakika bekle, değer.",
                     en: "At sunset the tower's shadow lands right on these steps. Wait five minutes, it's worth it.",
                     latitude: 41.02548, longitude: 28.97405, location: true, handle: "mekan_kasifi",
                     likes: 248, comments: 3, minutesAgo: 192),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000001",
                     tr: "Galata Kulesi 1348’de Cenevizliler tarafından inşa edildi.",
                     en: "Galata Tower was built by the Genoese in 1348.",
                     latitude: 41.02562, longitude: 28.97435, location: false, handle: "loci.guide",
                     likes: 191, comments: 12, minutesAgo: 60 * 26, official: true),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000002",
                     tr: "Merdivenin ortasındaki kedi herkesin dostu. Adı Pamuk.",
                     en: "The cat halfway up the stairs is everyone's friend. Her name is Pamuk.",
                     latitude: 41.02492, longitude: 28.97361, location: true, handle: nil,
                     likes: 163, comments: 9, minutesAgo: 247),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000003",
                     tr: "İlk buluşmamız bu köşedeydi. On iki yıl oldu, hâlâ buradayız.",
                     en: "Our first date was on this corner. Twelve years later, we're still here.",
                     latitude: 41.02631, longitude: 28.97302, location: true, handle: nil,
                     likes: 142, comments: 18, minutesAgo: 60 * 5),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000004",
                     tr: "Bu duvardaki eski tabelayı fark eden çok az kişi var. Yukarı bak.",
                     en: "Very few people notice the old sign on this wall. Look up.",
                     latitude: 41.02455, longitude: 28.97512, location: false, handle: "selin.yurur",
                     likes: 118, comments: 6, minutesAgo: 60 * 9),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000005",
                     tr: "Sabah yedide vapur düdükleri en güzel buradan duyuluyor.",
                     en: "At 7 a.m. this is the best spot to hear the ferry horns.",
                     latitude: 41.02368, longitude: 28.97589, location: true, handle: "deniz.k",
                     likes: 97, comments: 4, minutesAgo: 60 * 14),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000006",
                     tr: "Yağmurdan sonra taşlar ayna gibi parlıyor. Kamerayı hazırla.",
                     en: "After the rain these stones shine like mirrors. Get your camera ready.",
                     latitude: 41.02697, longitude: 28.97461, location: true, handle: nil,
                     likes: 84, comments: 2, minutesAgo: 60 * 20),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000007",
                     tr: "Bu yokuşu bisikletle çıkan herkese saygılar.",
                     en: "Respect to anyone who rides a bike up this hill.",
                     latitude: 41.02421, longitude: 28.97263, location: true, handle: "arda",
                     likes: 76, comments: 7, minutesAgo: 60 * 30),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000008",
                     tr: "Rüzgârlı günlerde martılar tam bu çatıda toplanıyor.",
                     en: "On windy days the gulls gather right on this roof.",
                     latitude: 41.02588, longitude: 28.97628, location: false, handle: nil,
                     likes: 61, comments: 1, minutesAgo: 60 * 40),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000009",
                     tr: "Haliç’e bakan bu pencere şehrin en sakin köşesi.",
                     en: "This window over the Golden Horn is the calmest corner in town.",
                     latitude: 41.02735, longitude: 28.97188, location: true, handle: "nehir",
                     likes: 55, comments: 3, minutesAgo: 60 * 52),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000010",
                     tr: "Burada sokak müzisyenleri cuma akşamları çalıyor.",
                     en: "Street musicians play here on Friday evenings.",
                     latitude: 41.02512, longitude: 28.97668, location: true, handle: nil,
                     likes: 47, comments: 5, minutesAgo: 60 * 70),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000011",
                     tr: "Bu basamakta oturup simit yemeyen İstanbul’u tam görmemiştir.",
                     en: "You haven't seen Istanbul until you've had a simit on this step.",
                     latitude: 41.02598, longitude: 28.97351, location: true, handle: "ece",
                     likes: 39, comments: 2, minutesAgo: 60 * 90),
        ShowcaseNote(id: "5a000000-0000-4000-8000-000000000012",
                     tr: "Duvardaki mavi kapıyı bul, arkasındaki avlu bir sürpriz.",
                     en: "Find the blue door in the wall. The courtyard behind it is a surprise.",
                     latitude: 41.02318, longitude: 28.97402, location: false, handle: nil,
                     likes: 33, comments: 1, minutesAgo: 60 * 120)
    ]

    static var showcasePosts: [LociPost] {
        showcaseNotes.map { note in
            let text = showcaseText(note.tr, note.en)
            let anchor = SurfaceAnchor(
                id: UUID(),
                transform: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -0.8, 1],
                pinQuality: note.location ? .freeSpaceApproximate : .planeGeometry,
                hitSource: note.location ? .frontOfCamera : .planeGeometry,
                surfaceAlignment: note.location ? .freeSpace : .vertical,
                trackingQuality: .normal,
                worldMappingStatus: .mapped,
                surfaceNormal: note.location ? nil : Vector3(x: 0, y: 0, z: 1),
                physicalRectMeters: note.location ? nil : PhysicalRectMeters(width: 0.34, height: 0.60),
                geoPose: GeoPose(latitude: note.latitude, longitude: note.longitude, altitude: 35, heading: 90, accuracy: 5)
            )
            return LociPost(
                id: UUID(uuidString: note.id)!,
                creatorID: note.handle == creator.handle ? creator.id : UUID(),
                creatorHandle: note.handle,
                createdAt: Date().addingTimeInterval(-note.minutesAgo * 60),
                caption: text,
                status: .active,
                visibility: .public,
                ageRating: .all,
                anchorBundle: AnchorBundle(anchor: anchor),
                editData: EditData(layers: [
                    EditLayer(id: UUID(), kind: .text, text: text, assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0)
                ]),
                contentSource: .text(text),
                counts: PostCounts(views: note.likes * 9, likes: note.likes, comments: note.comments),
                anonymous: note.handle == nil ? true : nil,
                noteKind: note.location ? "location" : nil,
                adminManaged: note.official ? true : nil
            )
        }
    }

    private static var showcaseComments: [LociComment] {
        let postID = UUID(uuidString: showcaseNotes[0].id)!
        return [
            (name: "deniz.k", tr: "Dün denedim, gerçekten öyle. Işık inanılmazdı.", en: "Tried it yesterday. The light was unreal.", minutes: 141.0),
            (name: "arda", tr: "Hafta sonu arkadaşlarla geliyoruz.", en: "Bringing friends this weekend.", minutes: 95.0),
            (name: "selin.yurur", tr: "Bu notu okumasam hiç fark etmeyecektim.", en: "I'd never have noticed without this note.", minutes: 64.0)
        ].map {
            LociComment(id: UUID(), postID: postID, userID: UUID(), username: $0.name,
                        text: showcaseText($0.tr, $0.en), createdAt: Date().addingTimeInterval(-$0.minutes * 60))
        }
    }
}
