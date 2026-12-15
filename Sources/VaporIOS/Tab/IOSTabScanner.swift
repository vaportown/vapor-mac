// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import SwiftUI
import VisionKit

/// Read only a code the user taps. No still photo, clipboard data, or QR URL leaves the scanner.
struct IOSTabScanner: UIViewControllerRepresentable {
    let scanned: (String) -> Void
    let unavailable: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
                                                isGuidanceEnabled: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        context.coordinator.start(scanner)
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        coordinator.stop(scanner)
    }

    @MainActor final class Coordinator: DataScannerViewControllerDelegate {
        private let owner: IOSTabScanner
        private var camera: Task<Void, Never>?

        init(_ owner: IOSTabScanner) { self.owner = owner }

        func start(_ scanner: DataScannerViewController) {
            camera = Task {
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                guard !Task.isCancelled else { return }
                guard allowed, DataScannerViewController.isAvailable else { owner.unavailable(); return }
                do { try scanner.startScanning() }
                catch { owner.unavailable() }
            }
        }

        func stop(_ scanner: DataScannerViewController) {
            camera?.cancel()
            camera = nil
            scanner.delegate = nil
            scanner.stopScanning()
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            guard case let .barcode(barcode) = item, let qr = barcode.payloadStringValue else { return }
            stop(dataScanner)
            owner.scanned(qr)
        }

        func dataScanner(_ dataScanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            stop(dataScanner)
            owner.unavailable()
        }
    }
}
