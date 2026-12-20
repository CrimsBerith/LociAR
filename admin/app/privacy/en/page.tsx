import Link from 'next/link';
import LegalLayout from '../../legal-layout';
import { LEGAL_ENTITY as E } from '../../legal-entity';

export const metadata = {
  title: 'LociDrop Privacy Policy',
  description: 'How LociDrop processes location, camera, account, notification, crash and user-generated content data.',
};

export default function PrivacyPageEn() {
  return (
    <LegalLayout title="Privacy policy" updated={E.privacyUpdatedEn} lang="en">
      <p>
        LociDrop is an iOS app for sharing short text notes anchored to real-world surfaces. This
        policy explains which personal data we process. <Link href="/privacy">Türkçe sürüm</Link>
      </p>

      <h2>Data controller</h2>
      <p>
        {E.controllerName}, {E.controllerAddress}. Contact: <a href={`mailto:${E.contactEmail}`}>{E.contactEmail}</a>
      </p>

      <h2>Data we process</h2>
      <ul>
        <li><strong>Identity:</strong> Sign in with Apple or Sign in with Google identifier, or email address, username, display name, profile photo. With Google we receive only your account identifier, name and email address; we never see your Google password.</li>
        <li><strong>Location:</strong> while the app is in use, to show nearby content and store where you place a post (precise
          location; iOS asks for temporary precise location when AR positioning needs it).</li>
        <li><strong>Camera:</strong> used only for AR placement; the camera feed is not recorded. Posts are text
          and/or one GIF chosen from KLIPY; there are no photo, video or link posts. When you pin content, an AR map file for that surface (a feature map, not a
          photo) may be stored.</li>
        <li><strong>Profile photo:</strong> a photo you upload is screened automatically before it is shown (see &quot;Google Cloud Vision&quot;).</li>
        <li><strong>User content:</strong> posts, captions, comments, likes, saves, collections, follows, blocks and reports.</li>
        <li><strong>Notification token:</strong> if you allow notifications, your device&apos;s Apple Push / Firebase Cloud Messaging token.</li>
        <li><strong>Crash and diagnostic data:</strong> when the app crashes, the device model, iOS version, app version, stack trace and a
          random installation ID (Firebase Crashlytics); and at most once a day a performance summary that Apple computes on
          the device (launch time, hangs, memory and CPU use, number of unexpected terminations; Apple MetricKit, sent through
          Firebase Crashlytics). Turning off Settings → &quot;Crash reports&quot; stops both.</li>
        <li><strong>Security:</strong> session tokens, device attestation (Apple App Attest / Firebase App Check), IP address
          processed by our infrastructure provider, and abuse-prevention records.</li>
      </ul>

      <h2>Optional administrator data sharing</h2>
      <p>Two separate options in Profile → Settings are off by default. Technical sharing sends device type,
        iOS and app version, language, time zone, a random installation ID, connection IP address and app usage times
        to authorized administrators. Separate location sharing sends your last coordinates, accuracy and measurement time
        while the app is in the foreground. Anonymous posts can be associated with your account on the server.
        This administrator location snapshot is not updated in the background; iOS location permission and a post&apos;s location are separate.</p>
      <p>Administrator access requires a specific permission, MFA and a reason; reads are audited.
        Location reports become inaccessible after 24 hours and device reports after 30 days, then enter automatic deletion.
        Usage events are kept for at most {E.analyticsRetentionDays} days. Turning an option off deletes its last location/device report;
        if offline, deletion completes when connectivity returns. Account deletion also removes these records and usage events.</p>

      <h2>Purposes and legal bases</h2>
      <ul>
        <li>Account creation, sign-in, publishing and displaying content — performance of our contract with you.</li>
        <li>Social notifications, location-note reminders and administrator messages — enabled with your consent in Profile → Settings → Notifications; brand campaigns and offers need a separate, off-by-default “Campaigns and offers” consent. iOS notification permission is also required.</li>
        <li>Moderation, protected-zone and 18+ blocks, profile photo screening, spam and abuse prevention, security — legitimate
          interests and legal obligations.</li>
        <li>Crash reports to keep the app stable — legitimate interests; you can turn them off in Profile → Settings.</li>
        <li>Handling legal claims — establishing, exercising or defending legal rights.</li>
      </ul>
      <p>We do not sell your data or track you across other companies&apos; apps and websites. With Notifications enabled, your voluntarily shared last location and approved-post performance may help select suitable brand discounts. Brands cannot access your personal location or recipient lists.</p>

      <h2>Service providers and international transfers</h2>
      <p>
        Our infrastructure is provided by Google Firebase (Google Cloud); data is stored in Google data centers in the
        {' '}<strong>United States</strong> under Google&apos;s data processing terms and appropriate safeguards. Google services we use:
      </p>
      <ul>
        <li><strong>Firebase Authentication, Cloud Firestore, Cloud Storage, Cloud Functions, App Check:</strong> accounts, content and security.</li>
        <li><strong>Firebase Cloud Messaging:</strong> delivering notifications (via the Apple Push Notification service).</li>
        <li><strong>Firebase Crashlytics:</strong> crash reports and daily performance summaries, kept for {E.crashRetentionDays} days.</li>
        <li><strong>Google Cloud Vision:</strong> automatic screening of profile photos for nudity, violence and similar content. The photo
          is sent only for this check; rejected photos are deleted.</li>
        <li><strong>Google ARCore:</strong> AR positioning (below).</li>
        <li><strong>KLIPY:</strong> GIF search and GIF display (below).</li>
      </ul>
      <p>Public posts are visible to other users. New notes are anonymous by default; choosing to show your username makes your name and profile visible with the note. Anonymous posts hide the author&apos;s name and profile. We may disclose data in response to lawful requests.</p>

      <h2>Google ARCore (AR positioning)</h2>
      <p>
        To show posts on the exact surface and place where they were left, we use Google ARCore Cloud Anchors and the
        Geospatial API. To power these sessions, Google will process sensor data (e.g., camera and location): visual
        features derived from the camera image and approximate location are sent to Google; we do not store photos or
        videos. A post&apos;s Cloud Anchor is kept for at most 365 days and is deleted when the post or the account is
        deleted. Learn more:{' '}
        <a href="https://support.google.com/ar?p=how-google-play-services-for-ar-handles-your-data">How Google handles AR data</a>,{' '}
        <a href="https://policies.google.com/privacy">Google Privacy Policy</a>.
      </p>

      <h2>KLIPY (GIFs)</h2>
      <p>
        GIFs are provided by KLIPY. When you search for a GIF, the search words, your device&apos;s country code and a
        pseudonymous identifier derived from your account (which does not identify you) are sent from your device directly
        to KLIPY; your name, email address and account ID are not sent. GIF images and videos are also loaded by your
        device directly from KLIPY&apos;s servers, which therefore receive your IP address and standard device information.
        A post stores only the KLIPY ID of the GIF you chose. Learn more: <a href="https://klipy.com">klipy.com</a>.
      </p>

      <h2>Notifications and location reminders</h2>
      <p>The off-by-default Notifications switch in Profile → Settings covers likes, comments, follows, location notes and
        administrator messages. Brand campaigns and offers need a separate, also off-by-default “Campaigns and offers” switch,
        which you can turn off at any time. Each notice explains its scope before you enable it.
        Administrator location and technical sharing remain separate. You also need iOS notification permission;
        approved text may appear on your lock screen. Disabling Notifications stops monitoring on this device,
        token registration and new notification admission. Existing in-app activities can remain.</p>
      <p>Offers contain text, discount terms and expiry and are labelled sponsored. Targeted offers are visible only
        to assigned recipients. Your voluntarily shared recent location and approved-post performance may help select offers.
        Brands cannot read your personal location or recipient lists. Send attempts record FCM acceptance, which
        does not guarantee device delivery or reading. Custom administrator text is not automatically translated.</p>
      <p>For nearby reminders, iOS monitors up to 20 areas: approved location-note clusters (at most 15) and assigned-offer
        areas. The list is synchronized with a coarse location while the app is open and, in the background, after you move
        about 500 m. A larger GPS area wakes a precise location check: for location notes until a reminder is sent, you
        leave the area, or at most 10 minutes; for offer arrivals at most two minutes. Lower accuracy is used while notes
        are still far away. Location-note entry uses a 15–100 m radius: your reported uncertainty may touch the area (at most
        20 m tolerance; fixes worse than 35 m are ignored), at walking speed, with two agreeing fixes at least ten seconds apart.
        Offer arrivals use the same rule with a 15–100 m radius; walking or driving past the shop counts. Offer selection may use
        your last voluntarily shared location up to the campaign&apos;s age limit (at most 24 hours); no place is labelled home. Background use requires Always location
        permission and Precise Location and displays the iOS location indicator. Internet and current server approval are
        required. Phone GPS is usually 5–30 m off; it cannot guarantee doorway entry and visits may be missed. Wake-ups can
        be delayed or suppressed, especially after force-quitting.</p>
      <p>Foreground discovery and entry/exit fixes are transient and do not update the administrator location snapshot.
        A leaving-area campaign can retain your voluntarily shared starting coordinates privately for no more than 24 hours
        or campaign expiry. We do not infer or label this area home. Revocation immediately invalidates these areas;
        account deletion removes them. The phone must synchronize and observe itself inside before an exit reminder is armed.</p>
      <p>Brand campaigns can run in steps: for example an invitation when you leave the place where you usually stay, then a discount
        code when you enter or stay in the campaign area. Your phone learns where you usually spend the night from iOS visit records,
        on the device only; that place is never sent to us and never labelled home. When you leave it, the phone itself checks whether
        the campaign area covers it; only your current position is sent once to verify the step and is not stored. Campaign progress and
        codes issued to you are deleted 30 days after the campaign ends. When a campaign or note goes live in your area, a silent
        notification on an area channel of about 39 × 20 km tells the phone to refresh its list.</p>
      <p>You can leave an anonymous location note where you are; it passes an automatic content filter and is published at once. The note is saved at the
        position your phone measured, or at a pin you place by hand within 12 m of it; the measured accuracy and the pin
        distance are stored too. Attendance is not verified. Authorized administrators see the note and author association
        privately. Notes are ordered by likes. A note liked by enough accounts older than a day is sent as a reminder to people
        who come there; each note reaches each person at most once. Notes reported by enough different people are hidden automatically. Notes do not expire on their own; administrators
        can set an end date or remove a note. Signed-in members can read the text of public notes in Map and
        Discover from any distance; reading needs no location. Anonymous notes do not show their author. Liking, saving,
        adding to a collection and commenting require server verification of a fresh GPS or Geospatial location fix taken
        where the note is, so when you open a group the app also sends your latest location fix if it has one. Reading from
        a distance does not grant these. The threshold of more than 30 notes in a crowded spot (administrator setting)
        controls only the density reminder: entering the spot sends at most one text-free “many notes here” reminder per
        30 days.
        Campaigns share a separate three-per-day promotional limit and at most one
        reminder per assigned campaign.</p>

      <h2>Retention</h2>
      <p>Targeted offer assignments become inaccessible at campaign expiry and enter automatic deletion. Notification attempt
        and campaign-view receipts are kept for 30 days. A record that a location note was sent to you is kept until you
        delete your account, so the same note is never sent twice. Account deletion removes these personal records. Deleting
        a note author&apos;s account also removes retained note text in other recipients&apos; activity records.</p>
      <ul>
        <li>Account data and content: until you delete your account.</li>
        <li>On account deletion your profile, posts, comments, likes, follows, collections, notification tokens, AR files, profile
          photos and your sign-in account enter permanent deletion immediately. Temporary service errors are retried in the background until deletion completes. Reports you filed are kept de-identified; a record
          of the deletion itself (pseudonymous ID and counts) is kept for security.</li>
        <li>Usage and security events (including approximate location): at most {E.analyticsRetentionDays} days, then deleted automatically.</li>
        <li>Crash reports: {E.crashRetentionDays} days.</li>
      </ul>

      <h2>Your rights</h2>
      <p>
        You can request access to, correction or deletion of your personal data, restrict or object to processing, ask for a
        portable copy, and ask which third parties received it. Contact <a href={`mailto:${E.contactEmail}`}>{E.contactEmail}</a>;
        we respond within 30 days, free of charge. You may also lodge a complaint with your data protection authority (in
        Türkiye: KVKK Kurumu; in the EEA/UK: your local supervisory authority).
      </p>

      <h2>Your controls</h2>
      <ul>
        <li>Delete your account permanently from Profile → Delete account permanently.</li>
        <li>Report posts, comments and users, and block users.</li>
        <li>Revoke camera, location and notification permissions in iOS Settings.</li>
        <li>Turn off crash reports in Profile → Settings → Crash reports.</li>
        <li>Support: <Link href="/support/en">support page</Link>.</li>
      </ul>

      <h2>Children</h2>
      <p>LociDrop is not directed to children; users under 13 must not create an account.</p>

      <h2>Changes</h2>
      <p>When this policy changes, the date above is updated; material changes are announced in the app.</p>
    </LegalLayout>
  );
}
