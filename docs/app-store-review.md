# Vapor for iOS: App Store submission

Vapor for iOS includes local Apps, which work without sign-in. Cloud Relay requires a vapor.town account and an active Vapor Pro entitlement. The app offers no in-app purchases. Where the US storefront and the vapor.town update policy both permit it, one link opens the billing portal in the browser.

## App Review notes (paste into App Store Connect)

> To try Apps without signing in, tap Open Apps, choose New app, and name a reading list. Tap Add item, enter a title, and tap Save. Edit app changes the layout and fields. Share lets you review a signed design file before sending it. The file contains no entries or executable code. Open app previews a design from Files before adding an empty copy.

> Vapor for iOS shows coding sessions and quotas from your own Macs. You can start sessions on a Mac through Cloud Relay. Install Vapor on your Mac and sign in there first. The first screen explains how to pair the phone.
>
> Demo sign-in: tap "Sign in with vapor.town" on the first screen. The app shows a short pairing code and opens the vapor.town device page in a Safari sheet with that code filled in. On that page, open "Have a review code?" below the email field, enter the demo email and the review code below, and tap "Sign in with review code". No email is sent. Then tap "Approve device"; the app finishes pairing by itself within a few seconds. The demo vapor.town account has Vapor Pro and an always-online host named "Demo Mac", so Sessions, Pool, and Forum show live data, and starting a session, holding a harness, or answering in the Forum works against it.
>
> - Demo email: `appreview@vapor.town`
> - Review code: entered in App Store Connect's review notes by the owner (also in the password field of App Review information)
>
> Deleting the vapor.town account: open Settings and tap the delete button at the bottom. The person types their email to confirm; the app calls vapor.town, which deletes the vapor.town account and its data, ends any subscription, and signs out every device.
>
> In the United States storefront, the sign-in screen or Settings can show one link to the billing portal on vapor.town. It opens the website in the browser under guideline 3.1.1(a). The app checks the App Store storefront through StoreKit and the vapor.town update policy. An unknown storefront, a policy failure, or a storefront outside the United States hides the link. The app shows no checkout or pricing.
>
> To test background audio, open New session and tap Record. Switch apps or lock the phone. Return to the composer and tap Stop to finish. Hold to dictate ends on release or when you leave the app. Speech recognition runs on the device. The audio mode also supports playback of audio and video selected from Files. Native playback controls remain available outside Vapor. Starting a recording stops playback.

> In New session, choose a photo, take a picture, or select one text file or PDF. The app copies only the selection. A photo becomes a JPEG without its original metadata. For phone context, choose a location, contact name, or calendar availability and review the result. Location uses When In Use access. Calendar access computes busy time on the phone. You can decline each request and type a prompt.
>
> Dispatch shows the destination and potential AI providers before sending an attachment or phone context. The paired host retains imported files even when session launch fails. File delivery requires a compatible paired host. Demo Mac does not import files.
>
> In Settings, allow a Mission action for Shortcuts. Set an arrival or departure reminder under Places. iOS monitors the region and asks you to confirm the action. The command carries no coordinates. Revoke the action in Settings. Quiet during car trips uses motion on the phone while Vapor is open.

## Owner work before the first submission

- Done: vaportown#184 (vapor.town account deletion with the device token and `client=ios`, trials, and the annual plan) and vaportown#192 (review-code sign-in) are merged and deployed to vapor.town.
- Done: the review sign-in is configured in vaportown's `production` environment. `APP_REVIEW_EMAIL` is `appreview@vapor.town`, and `APP_REVIEW_CODE_SHA256` holds the digest of the review code. That address gets Vapor Pro from this setting alone, with no Stripe subscription that could lapse mid-review, and the relay shows it a built-in "Demo Mac" host, so no real Mac has to stay online. vaportown's `docs/app-review-demo.md` describes the demo data and how to rotate or turn off the code.
- In App Store Connect, under App Review information, turn on "Sign-in required", enter `appreview@vapor.town` as the user name, and enter the review code as the password. The review code is entered in App Store Connect's review notes by the owner; it is never written in this repository. Paste the notes above into the Notes field.
- Before each submission, sign in once with the review code on vapor.town/device (or `/auth`) to confirm the code matches its digest. Five wrong attempts from one network address lock that address out for 15 minutes.
- The App Store Connect record exists ("Vapor for iOS", app 6845132635). Set `CompanionAppStore.appID` in `Sources/VaporMacCore/CompanionAppStore.swift` to `6845132635` once the listing is live, so the update-required screen links to it. Until then that screen names the App Store without a button.
- Run the export-only **Qualify iOS share profiles** workflow before the first build that includes the share extension. The app needs production push, `group.com.hraness.models` and `group.town.vapor.prompt-share`. The extension `town.vapor.ios.share` needs only `group.town.vapor.prompt-share`. The workflow checks both App Store distribution profiles and their signed entitlements.
- Fill the App Privacy questionnaire to match `ios/PrivacyInfo.xcprivacy`: Email Address, User ID, Name, Contacts, Photos or Videos, Coarse Location, Precise Location, and Other User Content for app functionality; Crash Data, Performance Data, Product Interaction, and User ID for analytics. All are linked to the user only while signed in, and none are used for tracking. The analytics types assume the iOS telemetry work (contracts C1 and C2) ships in the same build; if it does not, remove Crash Data, Performance Data, and Product Interaction, and drop Analytics from User ID, before submitting.
- Never raise `minSupported` for `vapor-ios` in vaportown's `update-policy.json` above the version live on the App Store. A higher value blocks every installed copy with no update to install.
- Confirm the export compliance answers. `ITSAppUsesNonExemptEncryption` is `false` in `ios/project.yml`. The app bundles encryption beyond what iOS provides: rustls with ring in the Rust core for TLS, swift-crypto (BoringSSL) through a dependency, and CryptoKit for data stored on the device. All of it implements standard algorithms for HTTPS, authentication, and local data protection, which qualifies for the mass-market exemption (EAR 740.17(b)(1)) with no proprietary protocol. The owner confirms this before the first upload, and revisits it if the app adds its own encryption protocol or ships to France.

## Where each rule lives

| Rule | Code |
| --- | --- |
| One external link only for the US storefront with permission from vapor.town | `CompanionUpdatePolicy.portalURL(storefront:)`, `testPortalNeedsBothPositivePolicyAndUnitedStatesStorefront`, and `testNeutralCopyNamesNoPriceOrPurchase` |
| The app explains it needs Vapor on a Mac | The setup steps on `OnboardingSignInView`, `CompanionStorePolicy.noMacs*` empty states |
| No price in relay errors (`402` text from vapor.town names a price) | `Error.companionDescription`, `VaporClientError.subscriptionRequired` default text |
| Device sign-in page asks vapor.town to hide pricing (`client=ios`) | `CompanionStorePolicy.deviceSignInURL` |
| Deletion of the vapor.town account (guideline 5.1.1(v)) | The deletion flow in `CompanionAppStore.swift`, its screen in `IOSAccessViews.swift`, and the vapor.town account endpoint from contract C7 |
| Expired device token (`401 DEVICE_TOKEN_EXPIRED`) returns to sign-in | `IOSPoolStore.handleSignInExpired`; the Mac treats every relay `401` the same way |
| Minimum supported version blocks the app | `CompanionUpdatePolicy.requiresUpdate`, `IOSUpdateRequiredView` |
| Privacy manifest and export compliance ship in the bundle | `ios/PrivacyInfo.xcprivacy`, checked by `scripts/check-ios.sh` |
