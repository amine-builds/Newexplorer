import AVFoundation
import XCTest
@testable import Newexplorer

/// Build 75 review (FIX-10, FIX-11, FIX-12): a streamed video keeps playing full screen, a page loaded
/// beside the one on screen doesn't start reading, and only a format the player can't decode is called
/// unsupported.
final class Build75ViewerTests: XCTestCase {

    // FIX-12: a changed file, a server or network failure and a format problem are told apart.
    func testStreamErrorsAreToldApart() {
        // The proxy's 409, as an HTTP status or in the error log's comment.
        XCTAssertEqual(StreamProblem.classify(status: 409, comment: nil, error: nil), .changed)
        XCTAssertEqual(StreamProblem.classify(status: -12938, comment: "HTTP 409: Conflict", error: nil), .changed)
        // 502 and 503 from the proxy, and network errors, can be tried again.
        XCTAssertEqual(StreamProblem.classify(status: 502, comment: nil, error: nil), .retry)
        XCTAssertEqual(StreamProblem.classify(status: -12938, comment: "HTTP 503: Service Unavailable", error: nil), .retry)
        XCTAssertEqual(StreamProblem.classify(status: nil, comment: nil, error: URLError(.networkConnectionLost)), .retry)
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)])
        XCTAssertEqual(StreamProblem.classify(status: nil, comment: nil, error: wrapped), .retry)
        // A format the player can't decode is the only "unsupported".
        let format = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.fileFormatNotRecognized.rawValue)
        XCTAssertEqual(StreamProblem.classify(status: nil, comment: nil, error: format), .unsupported)
        let decoder = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.decoderNotFound.rawValue)
        XCTAssertEqual(StreamProblem.classify(status: nil, comment: nil, error: decoder), .unsupported)
        // Anything unknown is not latched as unsupported.
        XCTAssertEqual(StreamProblem.classify(status: nil, comment: nil, error: nil), .retry)
    }

    func testFormatsThePlayerCantOpenAreKnownBeforeDownloading() {
        for ext in ["mkv", "dts", "avi", "wmv", "flv", "webm"] {
            XCTAssertTrue(StreamProblem.unplayableExtensions.contains(ext), ext)
        }
        for ext in ["mp4", "mov", "m4a", "mp3"] {
            XCTAssertFalse(StreamProblem.unplayableExtensions.contains(ext), ext)
        }
    }

    // FIX-10: going full screen keeps the item; leaving the page lets it go.
    func testFullScreenKeepsTheStreamAndLeavingLetsItGo() {
        var state = StreamPageState()
        state.appeared()
        XCTAssertTrue(state.attachesNow)
        state.beginFullScreen()
        XCTAssertFalse(state.disappeared(), "full screen must not detach the player's item")
        XCTAssertTrue(state.attachesNow)
        state.endFullScreen()
        state.appeared()
        XCTAssertTrue(state.disappeared(), "swiping away or closing lets the item go")
        XCTAssertFalse(state.attachesNow)
    }

    // FIX-11: a page the pager loads ahead makes no item until it is on screen.
    func testAPageLoadedAheadDoesNotStartReading() {
        var state = StreamPageState()
        XCTAssertFalse(state.attachesNow)
        state.appeared()
        XCTAssertTrue(state.attachesNow)
    }

    // FIX-10: only a real time is sought to.
    func testOnlyARealTimeIsSoughtTo() {
        XCTAssertNil(StreamProblem.resumePoint(nil))
        XCTAssertNil(StreamProblem.resumePoint(.invalid))
        XCTAssertNil(StreamProblem.resumePoint(.indefinite))
        XCTAssertNil(StreamProblem.resumePoint(.zero))
        let at = CMTime(seconds: 12.5, preferredTimescale: 600)
        XCTAssertEqual(StreamProblem.resumePoint(at), at)
    }
}
