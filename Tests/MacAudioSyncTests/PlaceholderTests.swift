import XCTest
@testable import MacAudioSyncKit

final class PlaceholderTests: XCTestCase {
    func testWireRoundTrip() throws {
        var framer = WireFramer()
        let msg = WireMessage.timeline(TimelineMsg(segments: [SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: 5, anchorFrame: 0, framesPerSecond: 44100)]))
        XCTAssertEqual(try framer.push(WireCodec.encode(msg)), [msg])
    }
}
