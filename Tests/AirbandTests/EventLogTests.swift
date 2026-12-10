import Synchronization
import Testing
@testable import Airband

struct EventLogMessageTests {
    @Test func `user-chosen text is redacted only in the persisted rendering`() {
        let name = "Alex's AirPods Pro"
        let message: EventLogMessage = "Auto-enabling High Stereo for \(name) on device \(200)"
        #expect(message.verbatim == "Auto-enabling High Stereo for Alex's AirPods Pro on device 200")
        #expect(message.redacted == "Auto-enabling High Stereo for <redacted> on device 200")
    }

    @Test func `opted-in app text, numbers and booleans stay readable`() {
        let reason = "screen locked"
        let status: Int32 = -10851
        let message: EventLogMessage = "Releasing (\(public: reason)) status \(status) idle \(true) rate \(24_000.0)"
        #expect(message.redacted == "Releasing (screen locked) status -10851 idle true rate 24000.0")
        #expect(message.redacted == message.verbatim)
    }

    @Test func `concatenated messages keep both renderings`() {
        let name = "Kitchen Keyboard"
        let message: EventLogMessage = "HID: \(name)" + "; recovery used"
        #expect(message.verbatim == "HID: Kitchen Keyboard; recovery used")
        #expect(message.redacted == "HID: <redacted>; recovery used")
    }

    @Test func `only the redacted rendering is persisted`() {
        let persisted = Mutex<[String]>([])
        let log = EventLog(persist: { line in persisted.withLock { $0.append(line) } })
        let name = "Alex's AirPods Pro"
        log.log("Connected \(name) on device \(200)")
        #expect(persisted.withLock { $0 } == ["Connected <redacted> on device 200"])
    }

    @Test func `the in-memory log keeps the verbatim text`() {
        let log = EventLog(persist: { _ in })
        let name = "Alex's AirPods Pro"
        log.log("Connected \(name)")
        #expect(log.snapshot().map(\.message) == ["Connected Alex's AirPods Pro"])
    }
}
