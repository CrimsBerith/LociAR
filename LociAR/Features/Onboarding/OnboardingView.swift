import SwiftUI

struct OnboardingView: View {
    let onComplete: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentStep = 0
    /// Page changes and completion animate only when the user has not asked for reduced motion.
    private var transition: Animation? { reduceMotion ? nil : .easeInOut }

    private struct OnboardingStep {
        let title: String
        let description: String
        let symbol: String
        let accentColor: Color
        let preview: Preview

        enum Preview { case tip, notification, explore, writePrivacy }
    }

    private let steps: [OnboardingStep] = [
        OnboardingStep(
            title: String(localized: "Mekândaki küçük ipucu, işini çözer."),
            description: String(localized: "Örnek not: “Wi-Fi şifresi kasada yazıyor.” Harita ve Keşfet’te notları her yerden oku."),
            symbol: "wifi",
            accentColor: LociTheme.accent,
            preview: .tip
        ),
        OnboardingStep(
            title: String(localized: "Yakınındaki notu kaçırma."),
            description: String(localized: "Yakındaki not bildirimi için Bildirimler ve Yakındaki notlar’ı aç. Konum ve bildirim izinlerini Ayarlar’dan seç; yalnız uygun, onaylanmış notlar haber verir."),
            symbol: "bell.badge.fill",
            accentColor: LociTheme.discoveryAccent,
            preview: .notification
        ),
        OnboardingStep(
            title: String(localized: "Notları her yerden keşfet."),
            description: String(localized: "Haritada ve Keşfet’te oku. Konum izni gerekmez."),
            symbol: "map.fill",
            accentColor: LociTheme.discoveryAccent,
            preview: .explore
        ),
        OnboardingStep(
            title: String(localized: "Notu bulunduğun yere bırak; kimliğini sen seç."),
            description: String(localized: "Notların ölçülen konumunda yayınlanır. Üyeliğinle gir; notlar anonim başlar, istersen kullanıcı adını göster."),
            symbol: "shield.checkered",
            accentColor: LociTheme.identityAccent,
            preview: .writePrivacy
        )
    ]

    var body: some View {
        ZStack {
            LociTheme.spatialGradient.ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button("Atla") {
                        withAnimation(transition) { onComplete() }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LociTheme.secondaryText)
                    .padding(.horizontal, LociTheme.Spacing.xl)
                    .padding(.top, LociTheme.Spacing.l)
                    .opacity(currentStep < steps.count - 1 ? 1 : 0)
                    .disabled(currentStep >= steps.count - 1)
                    // Invisible on the last page: VoiceOver must not land on it either.
                    .accessibilityHidden(currentStep >= steps.count - 1)
                }
                .frame(minHeight: 44)

                TabView(selection: $currentStep) {
                    ForEach(0..<steps.count, id: \.self) { index in
                        stepView(steps[index])
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))

                pageDots
                    .padding(.bottom, LociTheme.Spacing.l)

                bottomControlBar
                    .padding(.horizontal, LociTheme.Spacing.xl)
                    .padding(.bottom, LociTheme.Spacing.xxxl)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen-onboarding")
    }

    /// At large Dynamic Type sizes on compact phones the page scrolls instead of clipping its text.
    private func stepView(_ step: OnboardingStep) -> some View {
        ViewThatFits(in: .vertical) {
            stepContent(step)
            ScrollView { stepContent(step) }
        }
    }

    private func stepContent(_ step: OnboardingStep) -> some View {
        VStack(spacing: LociTheme.Spacing.xxl) {
            Spacer()

            previewCard(step)

            VStack(spacing: LociTheme.Spacing.m) {
                Text(step.title.localizedUI)
                    .font(.title.bold())
                    .foregroundStyle(LociTheme.textPrimary)
                    .multilineTextAlignment(.center)

                Text(step.description.localizedUI)
                    .font(.body)
                    .foregroundStyle(LociTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                    .padding(.horizontal, LociTheme.Spacing.l)
            }
            // Top-aligned in a shared minimum height so the icon sits at the same place on every page.
            .frame(minHeight: 190, alignment: .top)

            Spacer()
        }
        .padding(.horizontal, LociTheme.Spacing.xl2)
    }

    private func previewCard(_ step: OnboardingStep) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: LociTheme.Radius.large, style: .continuous)
                .fill(LociTheme.surface)
            switch step.preview {
            case .tip:
                mapBackdrop(accent: step.accentColor)
                    .overlay {
                        VStack(alignment: .leading, spacing: LociTheme.Spacing.s) {
                            Label("Mekân notu · örnek", systemImage: "mappin.and.ellipse")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(step.accentColor)
                            Text("Wi-Fi şifresi kasada yazıyor.")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(LociTheme.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(LociTheme.Spacing.l)
                        .background(LociTheme.surface, in: RoundedRectangle(cornerRadius: LociTheme.Radius.medium, style: .continuous))
                        .padding(LociTheme.Spacing.m)
                    }
            case .notification:
                mapBackdrop(accent: step.accentColor)
                    .overlay {
                        HStack(alignment: .top, spacing: LociTheme.Spacing.m) {
                            Image(systemName: "bell.badge.fill")
                                .font(.title3)
                                .foregroundStyle(step.accentColor)
                                .frame(width: 30)
                            VStack(alignment: .leading, spacing: LociTheme.Spacing.xs) {
                                HStack {
                                    Text("LociDrop")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(LociTheme.textPrimary)
                                    Spacer()
                                    Text("Örnek")
                                        .font(.caption2)
                                        .foregroundStyle(LociTheme.tertiaryText)
                                }
                                Text("Yakınında bir not var")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(LociTheme.textPrimary)
                                Text("Wi-Fi şifresi kasada yazıyor.")
                                    .font(.caption)
                                    .foregroundStyle(LociTheme.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(LociTheme.Spacing.l)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LociTheme.surface, in: RoundedRectangle(cornerRadius: LociTheme.Radius.medium, style: .continuous))
                        .padding(LociTheme.Spacing.m)
                    }
            case .explore:
                mapBackdrop(accent: step.accentColor)
                    .overlay(alignment: .topLeading) {
                        Label("Harita", systemImage: "map.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(LociTheme.textPrimary)
                            .padding(.horizontal, LociTheme.Spacing.m)
                            .frame(height: 34)
                            .background(LociTheme.surface, in: Capsule())
                            .padding(LociTheme.Spacing.m)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        HStack(spacing: LociTheme.Spacing.s) {
                            Image(systemName: "text.bubble.fill")
                                .foregroundStyle(step.accentColor)
                            VStack(alignment: .leading, spacing: LociTheme.Spacing.xs) {
                                Text("Keşfet")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(LociTheme.textPrimary)
                                HStack(spacing: 4) {
                                    Capsule().fill(LociTheme.secondaryText.opacity(0.35)).frame(width: 82, height: 4)
                                    Capsule().fill(LociTheme.secondaryText.opacity(0.2)).frame(width: 36, height: 4)
                                }
                            }
                            Image(systemName: "heart.fill")
                                .font(.caption2)
                                .foregroundStyle(LociTheme.danger)
                        }
                        .padding(LociTheme.Spacing.m)
                        .background(LociTheme.surface, in: RoundedRectangle(cornerRadius: LociTheme.Radius.medium, style: .continuous))
                        .padding(LociTheme.Spacing.m)
                    }
            case .writePrivacy:
                VStack(alignment: .leading, spacing: LociTheme.Spacing.m) {
                    Label("Anonim paylaş", systemImage: "eye.slash.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LociTheme.textPrimary)
                    attributionChoice(String(localized: "Anonim"), symbol: "eye.slash.fill", selected: true)
                    attributionChoice(String(localized: "Kullanıcı adı"), symbol: "person.crop.circle", selected: false)
                }
                .padding(LociTheme.Spacing.l)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: 360)
        .frame(height: 188)
        .clipShape(RoundedRectangle(cornerRadius: LociTheme.Radius.large, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: LociTheme.Radius.large, style: .continuous).stroke(LociTheme.hairline))
        .shadow(color: LociTheme.scrim.opacity(0.08), radius: LociTheme.Depth.mediumRadius, y: LociTheme.Depth.smallRadius)
        .accessibilityHidden(true)
    }

    private func mapBackdrop(accent: Color) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                LociTheme.surfaceStrong
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LociTheme.mapLocation.opacity(0.12))
                    .frame(width: size.width * 0.3, height: size.height * 0.27)
                    .position(x: size.width * 0.78, y: size.height * 0.28)
                Capsule().fill(LociTheme.surface).frame(width: size.width * 1.2, height: 13)
                    .rotationEffect(.degrees(-13)).position(x: size.width * 0.48, y: size.height * 0.3)
                Capsule().fill(LociTheme.surface).frame(width: size.width * 1.2, height: 12)
                    .rotationEffect(.degrees(17)).position(x: size.width * 0.54, y: size.height * 0.68)
                Capsule().fill(LociTheme.surface).frame(width: 12, height: size.height * 1.2)
                    .rotationEffect(.degrees(9)).position(x: size.width * 0.28, y: size.height * 0.48)
                Capsule().fill(LociTheme.surface).frame(width: 12, height: size.height * 1.2)
                    .rotationEffect(.degrees(-15)).position(x: size.width * 0.72, y: size.height * 0.46)
                mapPin(accent).position(x: size.width * 0.48, y: size.height * 0.48)
                mapPin(LociTheme.mapLocation).scaleEffect(0.74).position(x: size.width * 0.2, y: size.height * 0.69)
                mapPin(LociTheme.mapAR).scaleEffect(0.74).position(x: size.width * 0.82, y: size.height * 0.68)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: LociTheme.Radius.large, style: .continuous))
    }

    private func mapPin(_ color: Color) -> some View {
        Image(systemName: "mappin.circle.fill")
            .font(.system(size: 29, weight: .semibold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(color, LociTheme.surface)
            .shadow(color: LociTheme.scrim.opacity(0.18), radius: 3, y: 2)
    }

    private func attributionChoice(_ title: String, symbol: String, selected: Bool) -> some View {
        HStack(spacing: LociTheme.Spacing.m) {
            Image(systemName: symbol)
                .foregroundStyle(selected ? LociTheme.identityAccent : LociTheme.secondaryText)
                .frame(width: 22)
            Text(title)
                .font(.subheadline)
                .foregroundStyle(LociTheme.textPrimary)
            Spacer()
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? LociTheme.identityAccent : LociTheme.tertiaryText)
        }
        .padding(.horizontal, LociTheme.Spacing.m)
        .frame(minHeight: 42)
        .background(LociTheme.surfaceStrong, in: RoundedRectangle(cornerRadius: LociTheme.Radius.medium, style: .continuous))
    }

    /// Own page dots: the system ones are pale grey on the light background and nearly invisible.
    private var pageDots: some View {
        HStack(spacing: LociTheme.Spacing.s) {
            ForEach(0..<steps.count, id: \.self) { index in
                Capsule()
                    .fill(index == currentStep ? LociTheme.accent : LociTheme.tertiaryText.opacity(0.4))
                    .frame(width: index == currentStep ? 22 : 8, height: 8)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: currentStep)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(currentStep + 1) / \(steps.count)"))
    }

    private var bottomControlBar: some View {
        VStack(spacing: LociTheme.Spacing.m) {
            if currentStep == steps.count - 1 {
                Button {
                    requestPermissionsAndFinish()
                } label: {
                    Label("Başlayalım", systemImage: "arrow.right.circle.fill")
                }
                .buttonStyle(LociPrimaryButtonStyle())
                .accessibilityIdentifier("onboarding-finish")
            } else {
                Button {
                    withAnimation(transition) {
                        currentStep += 1
                    }
                } label: {
                    Text("Devam et")
                }
                .buttonStyle(LociPrimaryButtonStyle())
                .accessibilityIdentifier("onboarding-next")
            }
        }
    }

    /// Camera and location are requested in context (AR screen, map, publish), where the system
    /// prompt makes sense to the user; asking here out of context invites a denial.
    private func requestPermissionsAndFinish() {
        withAnimation(transition) {
            onComplete()
        }
    }
}
