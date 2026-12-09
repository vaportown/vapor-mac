// The speech service's executable, Contents/XPCServices/VaporSpeech.xpc in Vapor.app. Its first
// and only act is to hand the process to xpc_main (in Sources/VaporSpeechXPC).
extern void vapor_speech_service_main(void) __attribute__((noreturn));

int main(void) {
    vapor_speech_service_main();
}
