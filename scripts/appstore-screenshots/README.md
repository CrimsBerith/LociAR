# App Store screenshots

Store images for the 6.9" iPhone size (1320 × 2868), built from real app screens.

1. **Capture** real screens on a 6.9" iPhone simulator, once per language:
   - CI: run the **App Store screenshots** workflow (Actions → Run workflow). It also runs on pull requests that
     touch this folder, `AppStoreScreenshotUITests.swift` or `UITestFixtures.swift`. Raw images are in the
     `appstore-screenshots-raw` artifact.
   - Mac: `bash scripts/appstore-screenshots/capture.sh` (or `LOCIAR_SHOT_LANGS="tr en de" bash …`).
     Images land in `build/appstore-shots/raw/<lang>/`.

   The app runs with `UITEST_SHOWCASE`: 13 sample notes around Galata in the app language (Debug builds only,
   `LociAR/Domain/UITestFixtures.swift`). The simulator walks a one-metre route at Galata so the
   location-note composer has a live position. Nothing is published and no backend is used.
2. **Compose** the store images: `python3 -m pip install pillow` once, then
   `python3 scripts/appstore-screenshots/compose.py --raw build/appstore-shots/raw --out build/appstore-shots/final`.
   Slides, headlines and backgrounds are in `slides.json`; backgrounds come from
   `docs/release/screenshots/backgrounds/`. Inter Display is used when installed, otherwise SF Pro, otherwise
   DejaVu Sans (`LOCIAR_SHOT_FONT_BOLD` / `LOCIAR_SHOT_FONT_REGULAR` override).
3. **Upload** the PNGs in `final/<lang>/` to App Store Connect yourself (iPhone 6.9" Display). Apple scales them
   for the smaller iPhone sizes.

## Another language

Add the language's `eyebrow`, `title` and `subtitle` to each slide in `slides.json`, add the sample note texts for
that language in `UITestFixtures.showcaseNotes` (today Turkish, everything else English), and capture with
`LOCIAR_SHOT_LANGS` including its code (`de`, `fr`, `ja`, …). A slide without text for a language is skipped.

## Claims on the slides

Keep the headlines true to the product (see AGENTS.md): notes are text and/or one KLIPY GIF, location notes are
written at the author's measured position, members read notes from any distance, new notes start anonymous and
the author can show their username, sign-in is Apple, Google or email. Do not call the product "anonymous chat".
