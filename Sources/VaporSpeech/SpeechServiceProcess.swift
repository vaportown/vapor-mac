// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import VaporSpeechCore
import VaporSpeechXPC
import XPC

// The speech service's process, in its own executable target, so the app links none of it.
// `main.swift`'s one statement calls `vaporSpeechServiceMain`, which turns core dumps off and
// then calls `xpc_main`: no other top-level code, static initialiser, logging, or model setup
// runs first, so a direct launch (which launch constraints already refuse) runs nothing else of
// ours. A core file would hold the recording key and plain audio, so `RLIMIT_CORE` is 0, soft
// and hard, before anything else happens; if it cannot be, the process exits at once. The service is made on the first peer connection: it reads its
// build from its own bundle, and nothing from the arguments or the environment. `SIGTERM`'s
// default disposition is ignored and a dispatch source handles it instead, so the service
// pauses, closes, and lets go before it exits.
//
// The recorder comes from `SpeechServiceRecorders` with the switch every shipped build has,
// `.off`, and no key store or folder: it is `SwitchedOffRecorder`, and this build captures
// nothing. The recogniser is none for the same reason. Switching capture on gives both, with
// the real key store.

func vaporSpeechServiceMain() -> Never {
    guard disableCoreDumps() else { _exit(71) }
    xpc_main { peer in SpeechServiceProcess.accept(peer) }
}

/// Sets `RLIMIT_CORE` to 0, soft and hard. True when the limit reads back as 0 for both.
func disableCoreDumps() -> Bool {
    var limit = rlimit(rlim_cur: 0, rlim_max: 0)
    guard setrlimit(RLIMIT_CORE, &limit) == 0, getrlimit(RLIMIT_CORE, &limit) == 0 else { return false }
    return limit.rlim_cur == 0 && limit.rlim_max == 0
}

enum SpeechServiceProcess {
    private static let service: SpeechXPCService = {
        let queue = DispatchQueue(label: "town.vapor.mac.speech.service")
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let service = SpeechXPCService(build: build, recorder: SpeechServiceRecorders.make(switch: .off, parts: nil),
                                       recognizer: NoSpeechRecognizer(), requirement: SpeechServiceRequirement.app,
                                       queue: queue, identity: SpeechProcessIdentity.service()) { _ in
            // Every connection is cancelled and the recording let go by now; `_exit` runs no
            // atexit handler on the service's queue.
            _exit(0)
        }
        terminationSource = service.handleSIGTERM()
        return service
    }()

    nonisolated(unsafe) private static var terminationSource: DispatchSourceSignal?

    static func accept(_ peer: xpc_connection_t) {
        service.accept(peer)
    }
}
