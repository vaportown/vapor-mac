# Vapor for iOS: App Store submission

Vapor for iOS is a free, login-required companion to Vapor for Mac. It sells nothing in the app and has no StoreKit purchase. A person signs in with a vapor.town account, and that vapor.town account needs an active Vapor Pro entitlement for Cloud Relay. This page holds the App Review notes, the owner work that must happen before submission, and where each compliance rule lives in the code.

## App Review notes (paste into App Store Connect)

> Vapor for iOS is a companion to the Vapor app on macOS. It shows the AI coding sessions and usage quotas of the person's own Macs, and lets them start a session on a Mac, through the vapor.town relay. The app requires an existing vapor.town account, created on the vapor.town website rather than in the app, and the app offers no purchase.
>
> Demo sign-in: sign in with the button on the first screen. The app shows a short code and opens vapor.town/device. Sign in there with the demo email below (a one-time link is sent to that inbox, which the reviewer can read at the address below), then approve the code. The demo vapor.town account has Cloud Relay and a demo Mac that stays online, so Sessions, Pool, and Forum show live data.
>
> - Demo email: `<owner fills in>`
> - Demo inbox or sign-in instructions: `<owner fills in>`
>
> Deleting the vapor.town account: open Settings and tap the delete button at the bottom. The person types their email to confirm; the app calls vapor.town, which deletes the vapor.town account and its data, ends any subscription, and signs out every device.
>
> Vapor for iOS is a free companion to a paid service people use on their Mac (guideline 3.1.3(f), free stand-alone apps, and 3.1.3(b), multiplatform services). Outside the United States storefront the app shows no prices, no purchase wording, and no link to buy. In the United States storefront it shows a "Subscribe on vapor.town" button that opens Safari, as allowed for that storefront.

## Owner work before the first submission

- Do not submit until vaportown#184 is merged and deployed. The app depends on its deletion endpoint accepting the device token, `client=ios` on the device page, and `iosPurchaseLinkEnabled` on the vapor-ios update check.
- Create the demo vapor.town account with an active (comped) Vapor Pro entitlement, and keep a demo Mac running `vapord` paired to it so the relay has a reachable host. The entitlement must stay active through review; a trial that ends mid-review gets the app rejected.
- Give App Review a way to finish the magic-link or passkey sign-in on vapor.town (a shared inbox, or a demo sign-in path the vaportown side provides). Fill both placeholders above.
- Create the App Store Connect record for `town.vapor.ios`, then set `CompanionAppStore.appID` in `Sources/VaporMacCore/CompanionAppStore.swift` so the update-required screen links to the listing. Until then that screen names the App Store without a button.
- Confirm the App ID has Push Notifications and the App Group `group.com.hraness.models` enabled, matching `ios/VaporIOS.entitlements`.
- Fill the App Privacy questionnaire to match `ios/PrivacyInfo.xcprivacy`: Email Address, User ID, and Other User Content for app functionality; Crash Data, Performance Data, Product Interaction, and User ID for analytics. All are linked to the user only while signed in, and none are used for tracking. The analytics types assume the iOS telemetry work (contracts C1 and C2) ships in the same build; if it does not, remove Crash Data, Performance Data, and Product Interaction, and drop Analytics from User ID, before submitting.
- Never raise `minSupported` for `vapor-ios` in vaportown's `update-policy.json` above the version live on the App Store. A higher value blocks every installed copy with no update to install.
- Confirm the export compliance answers. `ITSAppUsesNonExemptEncryption` is `false` in `ios/project.yml`. The app bundles encryption beyond what iOS provides: rustls with ring in the Rust core for TLS, swift-crypto (BoringSSL) through a dependency, and CryptoKit for data stored on the device. All of it implements standard algorithms for HTTPS, authentication, and local data protection, which qualifies for the mass-market exemption (EAR 740.17(b)(1)) with no proprietary protocol. The owner confirms this before the first upload, and revisits it if the app adds its own encryption protocol or ships to France.
- Add `"iosPurchaseLinkEnabled": true` to the `vapor-ios` entry of `apps/web/src/data/update-policy.json` in vaportown (contract C4). Setting it to `false` removes the United States link-out from every installed copy within one update check.

## Where each rule lives

| Rule | Code |
| --- | --- |
| Storefront decides the link-out (StoreKit `Storefront.current`, never locale or IP) | `CompanionStorePolicy.purchaseLink` and `IOSPoolStore.refreshStorePolicy` |
| Link-out opens Safari through `UIApplication.open`, not an in-app browser | `IOSPurchaseLinkButton` |
| No price in relay errors (`402` text from vapor.town names a price) | `Error.companionDescription`, `VaporClientError.subscriptionRequired` default text |
| Device sign-in page asks vapor.town to hide pricing (`client=ios`) | `CompanionStorePolicy.deviceSignInURL` |
| Deletion of the vapor.town account (guideline 5.1.1(v)) | The deletion flow in `CompanionAppStore.swift`, its screen in `IOSAccessViews.swift`, and the vapor.town account endpoint from contract C7 |
| Expired device token (`401 DEVICE_TOKEN_EXPIRED`) returns to sign-in | `IOSPoolStore.handleSignInExpired`; the Mac treats every relay `401` the same way |
| Minimum supported version blocks the app | `CompanionUpdatePolicy.requiresUpdate`, `IOSUpdateRequiredView` |
| Privacy manifest and export compliance ship in the bundle | `ios/PrivacyInfo.xcprivacy`, checked by `scripts/check-ios.sh` |

## Returning from Safari

The app rechecks billing whenever it returns to the foreground, so a person who subscribes in Safari and switches back sees Cloud Relay without signing in again. A universal link back into the app would need two more pieces, which this build does not have: an `applinks:vapor.town` Associated Domains entitlement on the App ID and in `ios/VaporIOS.entitlements`, and an `apple-app-site-association` file served by vapor.town at `/.well-known/apple-app-site-association` naming `8AAP53VTW3.town.vapor.ios` and the return path.
