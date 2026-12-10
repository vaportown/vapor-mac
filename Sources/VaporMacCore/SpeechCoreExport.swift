// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Speech is compiled as its own module (`VaporSpeechCore`, from Sources/VaporMacCore/Speech) so
// that the speech service links it alone. Everything that imports VaporMacCore sees it as before.
@_exported import VaporSpeechCore
