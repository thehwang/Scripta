import XCTest
@testable import ScriptaServices

final class AudioMonoMixerTests: XCTestCase {
    func testMixAveragesAlignedSamples() {
        let primary: [Float] = [1, 0.5, -1]
        let secondary: [Float] = [1, -0.5, 1]
        let mixed = AudioMonoMixer.mix(primary: primary, secondary: secondary)
        XCTAssertEqual(mixed.count, 3)
        XCTAssertEqual(mixed[0], 1, accuracy: 0.0001)
        XCTAssertEqual(mixed[1], 0, accuracy: 0.0001)
        XCTAssertEqual(mixed[2], 0, accuracy: 0.0001)
    }

    func testMixPadsShorterStreamWithSilence() {
        let primary: [Float] = [0.5]
        let secondary: [Float] = [0.5, 1.0]
        let mixed = AudioMonoMixer.mix(primary: primary, secondary: secondary)
        XCTAssertEqual(mixed.count, 2)
        XCTAssertEqual(mixed[0], 0.5, accuracy: 0.0001)
        XCTAssertEqual(mixed[1], 0.5, accuracy: 0.0001)
    }

    func testEmptySecondaryReturnsPrimary() {
        let primary: [Float] = [0.25, -0.25]
        XCTAssertEqual(AudioMonoMixer.mix(primary: primary, secondary: []), primary)
    }
}
