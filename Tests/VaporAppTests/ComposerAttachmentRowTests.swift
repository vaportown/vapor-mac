import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

final class ComposerAttachmentRowTests: XCTestCase {
    /// Chips used to wrap to a second line the field had not made room for, over the controls below it.
    @MainActor
    func testTheFieldKeepsItsHeightAsImagesAreAdded() {
        let width: CGFloat = 310
        let host = NSHostingView(rootView: composer(images: 0, width: width))
        host.frame = CGRect(x: 0, y: 0, width: width, height: 400)
        host.layoutSubtreeIfNeeded()
        let empty = host.fittingSize
        for count in [1, 2, 3, 6, 9, 14, 120] {
            host.rootView = composer(images: count, width: width)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.height, empty.height, accuracy: 0.5, "\(count) images")
        }
    }

    /// The border around the prompt used to give way in a short panel while its contents did not.
    @MainActor
    func testAShortPanelDoesNotSqueezeThePrompt() {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_000, page: .pool, tasks: [], dispatchPrompt: "Match these")
        store.composerAttachments = [ComposerAttachment(kind: .image, path: "/tmp/a.png", displayName: "Pasted image")]
        let host = NSHostingController(rootView: DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator()))
        let roomy = host.sizeThatFits(in: CGSize(width: 396, height: 1_000)).height
        let tight = host.sizeThatFits(in: CGSize(width: 396, height: 60)).height
        XCTAssertGreaterThan(roomy, 80)
        XCTAssertEqual(tight, roomy, accuracy: 0.5)
    }

    @MainActor
    private func composer(images: Int, width: CGFloat) -> some View {
        VaporComposer(
            text: .constant("Match these"),
            attachments: .constant((0..<images).map {
                ComposerAttachment(id: "\($0)", kind: .image, path: "/tmp/\($0).png", displayName: "Pasted image")
            }),
            placeholder: "",
            isEnabled: true,
            canSubmit: true,
            focusRequest: 0,
            onFocusChange: { _ in },
            onSubmit: {},
            onNotice: { _ in }
        )
        .frame(width: width)
    }
}
