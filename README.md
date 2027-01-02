# Vapor for iPhone and iPad

Use Vapor on your phone to read a session, reply to a question, or send a draft to a connected computer. Open **Sessions** to pick up your work. Check the computer and project before sending.

For a Mac on the same network, open **Nearby sessions**. If your Mac has **Vapor > Nearby Sessions**, choose **Pair a device**. Scan the code, compare the numbers on both screens, and allow access only if they match. Use **Stop sharing** on the Mac to end access.

You can also [open your Vapor pane in Rex](https://vapor.town/docs#remote). Signing in here shows sessions from computers already connected to Cloud Relay.

[Get Vapor for Mac](https://vapor.town/#install) · [Switch from the menu bar companion](https://vapor.town/docs/mac-app#switch) · [Desktop source](https://github.com/vaportown/vapor)

## Run the iOS app

With Xcode and XcodeGen installed, build for the simulator from this checkout.

```sh
bash scripts/check-ios.sh Debug simulator --for-testing
```

The iOS 17+ app lives in [Sources/VaporIOS](Sources/VaporIOS). The [share extension](ios/Share) lets you review a shared item before adding it to a draft. [VaporUI](Sources/VaporUI) provides the shared Apple views. [VaporMacCore](Sources/VaporMacCore) contains the client, draft storage, and session logic used by the app.

## Releases

<!-- claim[desktop.channel] -->
TestFlight takes an `ios-vX.Y.Z` tag on the reviewed main branch. Uploads start on request. The [Mac signing workflow](.github/workflows/sign-vapor-desktop.yml) builds the reviewed source from [vaportown/vapor](https://github.com/vaportown/vapor). The desktop download requires Apple silicon and macOS 15 or later.

Read the [release instructions](AGENTS.md#releases) for the checks before tagging. A [companion reference](COMPANION.md) remains for people with an existing installation. The Swift package keeps a test host for the shared Apple controls and their recorded interactions.

## License

[MIT](LICENSE)
