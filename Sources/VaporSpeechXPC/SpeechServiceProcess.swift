import Foundation
import VaporSpeechCore
import XPC

// The speech service's process. Its executable's C `main` calls `vapor_speech_service_main`,
// which calls `xpc_main` before anything else: no Swift top-level code, static initialiser,
// logging, or model setup runs first, so a direct launch (which launch constraints already
// refuse) runs nothing of ours. The service is made on the first peer connection: it reads its
// build from its own bundle, and nothing from the arguments or the environment. `SIGTERM`'s
// default disposition is ignored and a dispatch source handles it instead, so the service
// pauses, closes, and lets go before it exits.
//
// The recorder is `SwitchedOffRecorder`: this build captures nothing.

@_cdecl("vapor_speech_service_main")
public func vaporSpeechServiceMain() -> Never {
    xpc_main { peer in SpeechServiceProcess.accept(peer) }
}

enum SpeechServiceProcess {
    private static let service: SpeechXPCService = {
        let queue = DispatchQueue(label: "town.vapor.mac.speech.service")
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let service = SpeechXPCService(build: build, recorder: SwitchedOffRecorder(), requirement: SpeechServiceRequirement.app,
                                       queue: queue) { _ in exit(0) }
        terminationSource = service.handleSIGTERM()
        return service
    }()

    nonisolated(unsafe) private static var terminationSource: DispatchSourceSignal?

    static func accept(_ peer: xpc_connection_t) {
        service.accept(peer)
    }
}
