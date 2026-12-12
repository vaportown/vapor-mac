# Vapor for iOS: App Store submission

Vapor for iOS is a free, login-required companion to Vapor for Mac. It sells nothing, has no StoreKit purchase, and links to no purchase page in any storefront. A person signs in with a vapor.town account, and that vapor.town account needs an active Vapor Pro entitlement for Cloud Relay. This page holds the App Review notes, the owner work that must happen before submission, and where each compliance rule lives in the code.

## App Review notes (paste into App Store Connect)

> Vapor for iOS is a companion to the Vapor app on macOS: it needs Vapor installed and signed in on a Mac, and its first screen says so. It shows the AI coding sessions and usage quotas of the person's own Macs, and lets them start a session on a Mac, through the vapor.town relay. The app requires an existing vapor.town account, created on the vapor.town website rather than in the app, and the app offers no purchase.
>
> Demo sign-in: tap "Sign in with vapor.town" on the first screen. The app shows a short pairing code and opens the vapor.town device page in a Safari sheet with that code filled in. On that page, open "Have a review code?" below the email field, enter the demo email and the review code below, and tap "Sign in with review code". No email is sent. Then tap "Approve device"; the app finishes pairing by itself within a few seconds. The demo vapor.town account has Vapor Pro and an always-online host named "Demo Mac", so Sessions, Pool, and Forum show live data, and starting a session, holding a harness, or answering in the Forum works against it.
>
> - Demo email: `appreview@vapor.town`
> - Review code: entered in App Store Connect's review notes by the owner (also in the password field of App Review information)
>
> Deleting the vapor.town account: open Settings and tap the delete button at the bottom. The person types their email to confirm; the app calls vapor.town, which deletes the vapor.town account and its data, ends any subscription, and signs out every device.
>
> Vapor for iOS is a free companion to a paid service people use on their Mac (guideline 3.1.3(f), free stand-alone apps, and 3.1.3(b), multiplatform services). In every storefront it shows no prices, no purchase wording, and no link to buy. A vapor.town account without Cloud Relay sees only "This vapor.town account doesn't include Cloud Relay."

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
| No purchase link, price, or plan pitch anywhere in the app | `CompanionStorePolicy` copy, locked by `testNeutralCopyNamesNoPriceOrPurchase` |
| The app explains it needs Vapor on a Mac | The setup steps on `OnboardingSignInView`, `CompanionStorePolicy.noMacs*` empty states |
| No price in relay errors (`402` text from vapor.town names a price) | `Error.companionDescription`, `VaporClientError.subscriptionRequired` default text |
| Device sign-in page asks vapor.town to hide pricing (`client=ios`) | `CompanionStorePolicy.deviceSignInURL` |
| Deletion of the vapor.town account (guideline 5.1.1(v)) | The deletion flow in `CompanionAppStore.swift`, its screen in `IOSAccessViews.swift`, and the vapor.town account endpoint from contract C7 |
| Expired device token (`401 DEVICE_TOKEN_EXPIRED`) returns to sign-in | `IOSPoolStore.handleSignInExpired`; the Mac treats every relay `401` the same way |
| Minimum supported version blocks the app | `CompanionUpdatePolicy.requiresUpdate`, `IOSUpdateRequiredView` |
| Privacy manifest and export compliance ship in the bundle | `ios/PrivacyInfo.xcprivacy`, checked by `scripts/check-ios.sh` |
